import AudioToolbox
import AVFoundation
import Foundation
import os

/// Pure-Swift ITU-T G.711 u-Law and a-Law codec with precomputed 256-entry decode tables.
public enum G711Codec: Sendable {
    private static let uLawDecodeTable: [Int16] = (0..<256).map { raw in
        let u = UInt8(raw) ^ 0xFF
        let sign = (u & 0x80) != 0
        let exponent = Int((u >> 4) & 0x07)
        let mantissa = Int(u & 0x0F)
        let sample = (((mantissa << 3) + 0x84) << exponent) - 0x84
        return Int16(sign ? -sample : sample)
    }

    private static let aLawDecodeTable: [Int16] = (0..<256).map { raw in
        let a = UInt8(raw) ^ 0x55
        var t = Int((a & 0x0F) << 4)
        let seg = Int((a & 0x70) >> 4)
        switch seg {
        case 0:
            t += 8
        case 1:
            t += 0x108
        default:
            t += 0x108
            t <<= (seg - 1)
        }
        return Int16((a & 0x80) != 0 ? t : -t)
    }

    public static func decodeULaw(_ byte: UInt8) -> Int16 {
        uLawDecodeTable[Int(byte)]
    }

    public static func decodeALaw(_ byte: UInt8) -> Int16 {
        aLawDecodeTable[Int(byte)]
    }

    public static func decodeULawToFloat(_ data: Data) -> [Float] {
        guard !data.isEmpty else { return [] }
        var output = [Float](repeating: 0, count: data.count)
        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<data.count {
                output[i] = Float(uLawDecodeTable[Int(ptr[i])]) * scale
            }
        }
        return output
    }

    public static func decodeALawToFloat(_ data: Data) -> [Float] {
        guard !data.isEmpty else { return [] }
        var output = [Float](repeating: 0, count: data.count)
        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<data.count {
                output[i] = Float(aLawDecodeTable[Int(ptr[i])]) * scale
            }
        }
        return output
    }

    public static func decodePCM16ToFloat(_ data: Data) -> [Float] {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return [] }
        var output = [Float](repeating: 0, count: sampleCount)
        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<sampleCount {
                let lo = UInt16(base.load(fromByteOffset: i * 2, as: UInt8.self))
                let hi = UInt16(base.load(fromByteOffset: i * 2 + 1, as: UInt8.self))
                let pcm = Int16(bitPattern: (hi << 8) | lo)
                output[i] = Float(pcm) * scale
            }
        }
        return output
    }

    /// Encodes a 16-bit linear PCM sample into ITU-T G.711 u-Law (for 2-way PTT camera backchannel).
    public static func encodeULaw(_ sample: Int16) -> UInt8 {
        let bias = 0x84
        let clip = 32635
        var pcm = Int(sample)
        let sign: UInt8
        if pcm < 0 {
            pcm = pcm == Int(Int16.min) ? clip : -pcm
            sign = 0x80
        } else {
            sign = 0x00
        }
        if pcm > clip { pcm = clip }
        pcm += bias

        var exponent: UInt8 = 7
        var expMask = 0x4000
        while exponent > 0 && (pcm & expMask) == 0 {
            exponent -= 1
            expMask >>= 1
        }
        let mantissa = UInt8((pcm >> (Int(exponent) + 3)) & 0x0F)
        return ~(sign | (exponent << 4) | mantissa)
    }

    /// Encodes a 16-bit linear PCM sample into ITU-T G.711 a-Law.
    public static func encodeALaw(_ sample: Int16) -> UInt8 {
        var pcm = Int(sample)
        let sign: UInt8
        if pcm >= 0 {
            sign = 0x80
        } else {
            pcm = pcm == Int(Int16.min) ? Int(Int16.max) : -pcm
            sign = 0x00
        }

        let segEnd: [Int] = [0x1F, 0x3F, 0x7F, 0xFF, 0x1FF, 0x3FF, 0x7FF, 0xFFF]
        var scaled = pcm >> 3
        var seg = 0
        while seg < 8 && scaled > segEnd[seg] {
            seg += 1
        }

        let aval: UInt8
        if seg >= 8 {
            aval = 0x7F | sign
        } else {
            let mant = (seg < 2) ? ((scaled >> 1) & 0x0F) : ((scaled >> seg) & 0x0F)
            aval = sign | UInt8(seg << 4) | UInt8(mant)
        }
        return aval ^ 0x55
    }

    public static func encodeFloatToULaw(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let intSample = Int16(clamped * 32767.0)
            data.append(encodeULaw(intSample))
        }
        return data
    }
}

/// Hardware/AudioToolbox AAC-LC decoder (`AudioConverterRef`) turning raw AAC frames into Float32 PCM.
public final class AACAudioDecoder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var converter: AudioConverterRef?
    private var configuredSampleRate: Double = 0
    private var configuredChannels: Int = 0

    public init() {}

    deinit {
        dispose()
    }

    public func dispose() {
        lock.lock()
        disposeLocked()
        lock.unlock()
    }

    private func disposeLocked() {
        if let converter {
            AudioConverterDispose(converter)
            self.converter = nil
        }
        configuredSampleRate = 0
        configuredChannels = 0
    }

    public func decode(frameData: Data, sampleRate: Double, channels: Int) -> [Float]? {
        guard !frameData.isEmpty else { return nil }
        let safeRate = max(8000, sampleRate)
        let safeChannels = max(1, min(2, channels))

        lock.lock()
        defer { lock.unlock() }

        if converter == nil || configuredSampleRate != safeRate || configuredChannels != safeChannels {
            guard setupConverterLocked(sampleRate: safeRate, channels: safeChannels) else {
                return nil
            }
        }
        guard let converter else { return nil }

        let maxFramesPerPacket: UInt32 = 1024
        var outSamples = [Float](repeating: 0, count: Int(maxFramesPerPacket) * safeChannels)
        var ioOutputDataPacketSize = maxFramesPerPacket

        final class InputState {
            let bufferPtr: UnsafeMutableRawPointer
            let byteCount: Int
            var consumed = false
            let packetDescPtr: UnsafeMutablePointer<AudioStreamPacketDescription>

            init(data: Data) {
                let count = data.count
                self.byteCount = count
                let ptr = UnsafeMutableRawPointer.allocate(byteCount: max(1, count), alignment: 1)
                if count > 0 {
                    data.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            ptr.copyMemory(from: base, byteCount: count)
                        }
                    }
                }
                self.bufferPtr = ptr
                self.packetDescPtr = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
                self.packetDescPtr.initialize(
                    to: AudioStreamPacketDescription(
                        mStartOffset: 0,
                        mVariableFramesInPacket: 0,
                        mDataByteSize: UInt32(count)
                    )
                )
            }

            deinit {
                packetDescPtr.deinitialize(count: 1)
                packetDescPtr.deallocate()
                bufferPtr.deallocate()
            }
        }

        let state = InputState(data: frameData)
        let status: OSStatus = withExtendedLifetime(state) {
            let userData = Unmanaged.passUnretained(state).toOpaque()
            return outSamples.withUnsafeMutableBytes { outRaw in
                var outputBufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(safeChannels),
                        mDataByteSize: UInt32(outRaw.count),
                        mData: outRaw.baseAddress
                    )
                )

                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                        guard let inUserData else { return -50 }
                        let st = Unmanaged<InputState>.fromOpaque(inUserData).takeUnretainedValue()
                        if st.consumed {
                            ioNumberDataPackets.pointee = 0
                            return -1
                        }
                        st.consumed = true
                        ioNumberDataPackets.pointee = 1
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = 1
                        ioData.pointee.mBuffers.mDataByteSize = UInt32(st.byteCount)
                        ioData.pointee.mBuffers.mData = st.bufferPtr
                        if let outDesc = outDataPacketDescription {
                            outDesc.pointee = st.packetDescPtr
                        }
                        return noErr
                    },
                    userData,
                    &ioOutputDataPacketSize,
                    &outputBufferList,
                    nil
                )
            }
        }

        guard (status == noErr || status == -1), ioOutputDataPacketSize > 0 else {
            return nil
        }
        let validCount = Int(ioOutputDataPacketSize) * safeChannels
        return Array(outSamples.prefix(validCount))
    }

    private func setupConverterLocked(sampleRate: Double, channels: Int) -> Bool {
        disposeLocked()

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var newConverter: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &newConverter)
        guard status == noErr, let created = newConverter else {
            return false
        }
        converter = created
        configuredSampleRate = sampleRate
        configuredChannels = channels
        return true
    }
}

/// Manages 1-way camera audio playback (`AVAudioEngine`), software gain (`1x...4x`),
/// squelch silence gating, `AudioPCMFrame` emission, background audio session setup,
/// and 2-way Push-to-Talk microphone capture with hardware `VoiceProcessingIO` AEC.
public final class CameraAudioEngine: @unchecked Sendable {
    public let cameraID: UUID

    private let lock = OSAllocatedUnfairLock()
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let aacDecoder = AACAudioDecoder()

    private var playerFormat: AVAudioFormat?
    private var isEngineRunning = false
    private var isSpeakerMuted = false
    private var isPushToTalkActive = false
    private var autoMuteSpeakerDuringPTT = true
    private var softwareGain: Float = 1.0
    private var squelchEnabled = false
    private var squelchThresholdDB: Float = -48.0
    private var backgroundAudioEnabled = false

    private var interruptionObserver: NSObjectProtocol?

    public var onAudioPCMFrame: (@Sendable (AudioPCMFrame) -> Void)?
    public var onMicrophoneCapturedPCM: (@Sendable (AudioPCMFrame) -> Void)?
    public var onMicrophoneEncodedULaw: (@Sendable (Data) -> Void)?

    public init(cameraID: UUID) {
        self.cameraID = cameraID
        engine.attach(playerNode)
        installInterruptionObserver()
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        stop()
    }

    // MARK: - Controls

    public func setSoftwareGain(_ gain: Float) {
        lock.lock()
        softwareGain = min(4.0, max(1.0, gain))
        lock.unlock()
    }

    public func setSquelch(enabled: Bool, thresholdDB: Float = -48.0) {
        lock.lock()
        squelchEnabled = enabled
        squelchThresholdDB = min(0.0, max(-96.0, thresholdDB))
        lock.unlock()
    }

    public func setMuted(_ muted: Bool) {
        lock.lock()
        isSpeakerMuted = muted
        lock.unlock()
    }

    public func setAutoMuteSpeakerDuringPTT(_ autoMute: Bool) {
        lock.lock()
        autoMuteSpeakerDuringPTT = autoMute
        lock.unlock()
    }

    public func configureBackgroundAudioSession(enabled: Bool) {
        lock.lock()
        backgroundAudioEnabled = enabled
        lock.unlock()

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            if enabled {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
            }
        } catch {
            // Audio session activation may fail if backgrounded without audio entitlement; ignore safely.
        }
        #endif
    }

    // MARK: - Playback Ingest

    /// Decodes an incoming `EncodedAudioPacket` (G.711 uLaw/aLaw, PCM, AAC),
    /// applies software gain (`1x..4x`), emits `AudioPCMFrame`, and plays if squelch gate passes.
    public func ingestAudioPacket(_ packet: EncodedAudioPacket) {
        lock.lock()
        let gain = softwareGain
        let squelchOn = squelchEnabled
        let thresholdDB = squelchThresholdDB
        let muted = isSpeakerMuted || (isPushToTalkActive && autoMuteSpeakerDuringPTT)
        let pcmCallback = onAudioPCMFrame
        lock.unlock()

        if muted && pcmCallback == nil {
            return
        }

        let decodedSamples: [Float]
        switch packet.codec {
        case .g711uLaw:
            decodedSamples = G711Codec.decodeULawToFloat(packet.data)
        case .g711aLaw:
            decodedSamples = G711Codec.decodeALawToFloat(packet.data)
        case .pcm:
            decodedSamples = G711Codec.decodePCM16ToFloat(packet.data)
        case .aac:
            decodedSamples = aacDecoder.decode(
                frameData: packet.data,
                sampleRate: packet.sampleRate,
                channels: packet.channelCount
            ) ?? []
        case .opus, .unknown:
            return
        }

        guard !decodedSamples.isEmpty else { return }

        let amplifiedSamples: [Float]
        if gain > 1.001 {
            amplifiedSamples = decodedSamples.map { max(-1.0, min(1.0, $0 * gain)) }
        } else {
            amplifiedSamples = decodedSamples
        }

        let pcmFrame = AudioPCMFrame(
            cameraID: cameraID,
            timestamp: packet.pts,
            sampleRate: packet.sampleRate,
            channelCount: packet.channelCount,
            samples: amplifiedSamples
        )
        pcmCallback?(pcmFrame)

        guard !muted else { return }
        if squelchOn && pcmFrame.decibels < thresholdDB {
            return
        }

        schedulePlayback(samples: amplifiedSamples, sampleRate: packet.sampleRate, channels: packet.channelCount)
    }

    private func schedulePlayback(samples: [Float], sampleRate: Double, channels: Int) {
        let safeRate = max(8000, sampleRate)
        let safeChannels = AVAudioChannelCount(max(1, min(2, channels)))

        lock.lock()
        defer { lock.unlock() }

        let needsReconnect = playerFormat == nil
            || playerFormat?.sampleRate != safeRate
            || playerFormat?.channelCount != safeChannels

        if needsReconnect {
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: safeRate,
                channels: safeChannels,
                interleaved: false
            ) else {
                return
            }
            if engine.isRunning {
                playerNode.stop()
                engine.disconnectNodeOutput(playerNode)
            }
            engine.connect(playerNode, to: engine.mainMixerNode, format: format)
            playerFormat = format
        }

        guard let format = playerFormat else { return }

        if !engine.isRunning {
            do {
                try engine.start()
                isEngineRunning = true
            } catch {
                return
            }
        }

        if !playerNode.isPlaying {
            playerNode.play()
        }

        let frameCount = AVAudioFrameCount(samples.count / Int(safeChannels))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return
        }
        buffer.frameLength = frameCount

        if let channelData = buffer.floatChannelData {
            if safeChannels == 1 {
                samples.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        channelData[0].update(from: base, count: Int(frameCount))
                    }
                }
            } else {
                for frameIdx in 0..<Int(frameCount) {
                    channelData[0][frameIdx] = samples[frameIdx * 2]
                    channelData[1][frameIdx] = samples[frameIdx * 2 + 1]
                }
            }
        }

        playerNode.scheduleBuffer(buffer, completionHandler: nil)
    }

    // MARK: - 2-Way Push-to-Talk (VoiceProcessingIO AEC)

    public func startPushToTalk() throws {
        lock.lock()
        guard !isPushToTalkActive else {
            lock.unlock()
            return
        }
        isPushToTalkActive = true
        lock.unlock()

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetooth]
        )
        try session.setActive(true)
        #endif

        let inputNode = engine.inputNode
        try inputNode.setVoiceProcessingEnabled(true)

        let hwFormat = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        let camID = cameraID

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self, let channelData = buffer.floatChannelData else { return }
            let frameLen = Int(buffer.frameLength)
            guard frameLen > 0 else { return }

            let monoSamples = Array(UnsafeBufferPointer(start: channelData[0], count: frameLen))
            let frame = AudioPCMFrame(
                cameraID: camID,
                timestamp: Date().timeIntervalSince1970,
                sampleRate: hwFormat.sampleRate,
                channelCount: 1,
                samples: monoSamples
            )

            self.lock.lock()
            let pcmHandler = self.onMicrophoneCapturedPCM
            let ulawHandler = self.onMicrophoneEncodedULaw
            self.lock.unlock()

            pcmHandler?(frame)
            if let ulawHandler {
                let downsampled = Self.downsampleTo8kHz(monoSamples, sourceSampleRate: hwFormat.sampleRate)
                ulawHandler(G711Codec.encodeFloatToULaw(downsampled))
            }
        }

        if !engine.isRunning {
            try engine.start()
            lock.lock()
            isEngineRunning = true
            lock.unlock()
        }
    }

    public func stopPushToTalk() {
        lock.lock()
        let wasActive = isPushToTalkActive
        isPushToTalkActive = false
        let keepBackground = backgroundAudioEnabled
        lock.unlock()

        guard wasActive else { return }
        engine.inputNode.removeTap(onBus: 0)
        try? engine.inputNode.setVoiceProcessingEnabled(false)

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = keepBackground ? [.mixWithOthers] : []
        try? session.setCategory(.playback, mode: .default, options: options)
        #endif
    }

    public func stop() {
        stopPushToTalk()
        lock.lock()
        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
        isEngineRunning = false
        aacDecoder.dispose()
        lock.unlock()
    }

    // MARK: - Helpers

    private static func downsampleTo8kHz(_ samples: [Float], sourceSampleRate: Double) -> [Float] {
        guard sourceSampleRate > 8001, !samples.isEmpty else { return samples }
        let ratio = sourceSampleRate / 8000.0
        let outCount = max(1, Int(Double(samples.count) / ratio))
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let srcIdx = min(samples.count - 1, Int(Double(i) * ratio))
            out[i] = samples[srcIdx]
        }
        return out
    }

    private func installInterruptionObserver() {
        #if os(iOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
                return
            }
            if type == .began {
                self.stopPushToTalk()
                self.lock.lock()
                self.playerNode.pause()
                self.lock.unlock()
            } else if type == .ended {
                self.lock.lock()
                if self.isEngineRunning && !self.engine.isRunning {
                    try? self.engine.start()
                    self.playerNode.play()
                }
                self.lock.unlock()
            }
        }
        #endif
    }
}
