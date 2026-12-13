import CryptoKit
import Foundation
import IPCamsCore
import XCTest
@testable import IPCamsNetwork

final class ONVIFXMLTests: XCTestCase {
    func testBuildProbeSOAPContainsNetworkVideoTransmitter() {
        let messageID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let data = ONVIFDiscoveryService.buildProbeSOAP(messageID: messageID)
        let xml = String(decoding: data, as: UTF8.self)

        XCTAssertTrue(xml.contains("uuid:11111111-2222-3333-4444-555555555555"))
        XCTAssertTrue(xml.contains("<d:Types>dn:NetworkVideoTransmitter</d:Types>"))
        XCTAssertTrue(xml.contains("http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe"))
    }

    func testParseWSDiscoveryProbeMatchesXML() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope"
                           xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing"
                           xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery"
                           xmlns:dn="http://www.onvif.org/ver10/network/wsdl">
          <SOAP-ENV:Body>
            <d:ProbeMatches>
              <d:ProbeMatch>
                <wsa:EndpointReference>
                  <wsa:Address>urn:uuid:a1b2c3d4-0000-1111-2222-333344445555</wsa:Address>
                </wsa:EndpointReference>
                <d:Types>dn:NetworkVideoTransmitter tds:Device</d:Types>
                <d:Scopes>
                  onvif://www.onvif.org/type/video_encoder
                  onvif://www.onvif.org/hardware/IPC-HDW5442T
                  onvif://www.onvif.org/name/Front%20Door%20Camera
                  onvif://www.onvif.org/manufacturer/Dahua
                  onvif://www.onvif.org/location/Entrance
                </d:Scopes>
                <d:XAddrs>http://[fe80::1]:80/onvif/device_service http://192.168.1.64:8080/onvif/device_service</d:XAddrs>
                <d:MetadataVersion>1</d:MetadataVersion>
              </d:ProbeMatch>
            </d:ProbeMatches>
          </SOAP-ENV:Body>
        </SOAP-ENV:Envelope>
        """

        let devices = try ONVIFDiscoveryService.parseProbeMatches(xmlData: Data(xml.utf8))
        XCTAssertEqual(devices.count, 1)

        let device = devices[0]
        XCTAssertEqual(device.endpointReference, "urn:uuid:a1b2c3d4-0000-1111-2222-333344445555")
        XCTAssertEqual(device.hardware, "IPC-HDW5442T")
        XCTAssertEqual(device.name, "Front Door Camera")
        XCTAssertEqual(device.manufacturer, "Dahua")
        XCTAssertEqual(device.location, "Entrance")
        XCTAssertEqual(device.metadataVersion, 1)
        XCTAssertEqual(device.xAddrs.count, 2)
        XCTAssertEqual(device.primaryServiceURL?.absoluteString, "http://192.168.1.64:8080/onvif/device_service")
        XCTAssertEqual(device.host, "192.168.1.64")
        XCTAssertEqual(device.port, 8080)
    }

    func testWSUsernameTokenPasswordDigestGeneration() {
        let nonce = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let created = "2026-12-13T05:00:00.000Z"
        let password = "CameraPassword!"

        var raw = Data()
        raw.append(nonce)
        raw.append(Data(created.utf8))
        raw.append(Data(password.utf8))
        let expectedDigest = Data(Insecure.SHA1.hash(data: raw)).base64EncodedString()

        let header = ONVIFClient.makeUsernameTokenHeader(
            username: "admin",
            password: password,
            nonce: nonce,
            created: created
        )

        XCTAssertTrue(header.contains("<wsse:Username>admin</wsse:Username>"))
        XCTAssertTrue(header.contains(">\(expectedDigest)</wsse:Password>"))
        XCTAssertTrue(header.contains(">\(nonce.base64EncodedString())</wsse:Nonce>"))
        XCTAssertTrue(header.contains("<wsu:Created>\(created)</wsu:Created>"))
    }

    func testParseGetProfilesAndGetStreamUriXML() throws {
        let profilesXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"
                    xmlns:trt="http://www.onvif.org/ver10/media/wsdl"
                    xmlns:tt="http://www.onvif.org/ver10/schema">
          <s:Body>
            <trt:GetProfilesResponse>
              <trt:Profiles token="Profile_1" fixed="true">
                <tt:Name>MainStream</tt:Name>
                <tt:VideoSourceConfiguration token="VSC_1">
                  <tt:SourceToken>VideoSource_1</tt:SourceToken>
                </tt:VideoSourceConfiguration>
                <tt:AudioSourceConfiguration token="ASC_1"/>
                <tt:VideoEncoderConfiguration token="VEC_1">
                  <tt:Encoding>H265</tt:Encoding>
                  <tt:Resolution>
                    <tt:Width>2560</tt:Width>
                    <tt:Height>1440</tt:Height>
                  </tt:Resolution>
                  <tt:RateControl>
                    <tt:FrameRateLimit>25</tt:FrameRateLimit>
                    <tt:BitrateLimit>4096</tt:BitrateLimit>
                  </tt:RateControl>
                </tt:VideoEncoderConfiguration>
                <tt:PTZConfiguration token="PTZ_1">
                  <tt:NodeToken>PTZNode_1</tt:NodeToken>
                </tt:PTZConfiguration>
              </trt:Profiles>
              <trt:Profiles token="Profile_2">
                <tt:Name>SubStream</tt:Name>
                <tt:VideoEncoderConfiguration token="VEC_2">
                  <tt:Encoding>H264</tt:Encoding>
                  <tt:Resolution>
                    <tt:Width>640</tt:Width>
                    <tt:Height>360</tt:Height>
                  </tt:Resolution>
                </tt:VideoEncoderConfiguration>
              </trt:Profiles>
            </trt:GetProfilesResponse>
          </s:Body>
        </s:Envelope>
        """

        let profiles = try ONVIFXMLParser.parseProfiles(Data(profilesXML.utf8))
        XCTAssertEqual(profiles.count, 2)
        XCTAssertEqual(profiles[0].token, "Profile_1")
        XCTAssertEqual(profiles[0].name, "MainStream")
        XCTAssertEqual(profiles[0].videoEncoding, .h265)
        XCTAssertEqual(profiles[0].width, 2560)
        XCTAssertEqual(profiles[0].height, 1440)
        XCTAssertEqual(profiles[0].frameRateLimit, 25)
        XCTAssertEqual(profiles[0].bitrateLimit, 4096)
        XCTAssertEqual(profiles[0].ptzNodeToken, "PTZNode_1")
        XCTAssertEqual(profiles[0].videoSourceToken, "VideoSource_1")
        XCTAssertTrue(profiles[0].hasAudio)

        XCTAssertEqual(profiles[1].token, "Profile_2")
        XCTAssertEqual(profiles[1].videoEncoding, .h264)
        XCTAssertFalse(profiles[1].hasAudio)

        let streamUriXML = """
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"
                    xmlns:trt="http://www.onvif.org/ver10/media/wsdl"
                    xmlns:tt="http://www.onvif.org/ver10/schema">
          <s:Body>
            <trt:GetStreamUriResponse>
              <trt:MediaUri>
                <tt:Uri>rtsp://192.168.1.64:554/h265Preview_01_main</tt:Uri>
                <tt:InvalidAfterConnect>false</tt:InvalidAfterConnect>
                <tt:InvalidAfterReboot>true</tt:InvalidAfterReboot>
                <tt:Timeout>PT60S</tt:Timeout>
              </trt:MediaUri>
            </trt:GetStreamUriResponse>
          </s:Body>
        </s:Envelope>
        """
        let mediaURI = try ONVIFXMLParser.parseMediaURI(Data(streamUriXML.utf8))
        XCTAssertEqual(mediaURI.uri.absoluteString, "rtsp://192.168.1.64:554/h265Preview_01_main")
        XCTAssertFalse(mediaURI.invalidAfterConnect)
        XCTAssertTrue(mediaURI.invalidAfterReboot)
        XCTAssertEqual(mediaURI.timeout, "PT60S")
    }

    func testParseReplayUriFindRecordingsAndPresetsXML() throws {
        let replayXML = """
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"
                    xmlns:trp="http://www.onvif.org/ver10/replay/wsdl">
          <s:Body>
            <trp:GetReplayUriResponse>
              <trp:Uri>rtsp://192.168.1.64:554/onvif_replay/rec_001</trp:Uri>
            </trp:GetReplayUriResponse>
          </s:Body>
        </s:Envelope>
        """
        let replayURI = try ONVIFXMLParser.parseMediaURI(Data(replayXML.utf8))
        XCTAssertEqual(replayURI.uri.absoluteString, "rtsp://192.168.1.64:554/onvif_replay/rec_001")

        let searchResultsXML = """
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"
                    xmlns:tse="http://www.onvif.org/ver10/search/wsdl"
                    xmlns:tt="http://www.onvif.org/ver10/schema">
          <s:Body>
            <tse:GetRecordingSearchResultsResponse>
              <tse:ResultList>
                <tt:RecordingInformation>
                  <tt:RecordingToken>REC_20261213_01</tt:RecordingToken>
                  <tt:Source>
                    <tt:SourceId>CAM_1</tt:SourceId>
                  </tt:Source>
                  <tt:EarliestRecording>2026-12-13T01:00:00Z</tt:EarliestRecording>
                  <tt:LatestRecording>2026-12-13T02:30:00Z</tt:LatestRecording>
                  <tt:Content>Motion Clip</tt:Content>
                  <tt:Track>
                    <tt:TrackToken>VIDEO001</tt:TrackToken>
                    <tt:TrackType>Video</tt:TrackType>
                    <tt:Description>H264</tt:Description>
                  </tt:Track>
                </tt:RecordingInformation>
              </tse:ResultList>
            </tse:GetRecordingSearchResultsResponse>
          </s:Body>
        </s:Envelope>
        """
        let recordings = try ONVIFXMLParser.parseRecordingSearchResults(Data(searchResultsXML.utf8))
        XCTAssertEqual(recordings.count, 1)
        XCTAssertEqual(recordings[0].recordingToken, "REC_20261213_01")
        XCTAssertEqual(recordings[0].sourceId, "CAM_1")
        XCTAssertEqual(recordings[0].content, "Motion Clip")
        XCTAssertEqual(recordings[0].eventSource, .onvifProfileG)
        XCTAssertEqual(recordings[0].tracks.count, 1)
        XCTAssertEqual(recordings[0].tracks[0].trackToken, "VIDEO001")

        let presetsXML = """
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope"
                    xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl"
                    xmlns:tt="http://www.onvif.org/ver10/schema">
          <s:Body>
            <tptz:GetPresetsResponse>
              <tptz:Preset token="1">
                <tt:Name>Front Gate</tt:Name>
              </tptz:Preset>
              <tptz:Preset token="2">
                <tt:Name>Driveway</tt:Name>
              </tptz:Preset>
            </tptz:GetPresetsResponse>
          </s:Body>
        </s:Envelope>
        """
        let presets = try ONVIFXMLParser.parsePresets(Data(presetsXML.utf8))
        XCTAssertEqual(presets, [
            ONVIFPTZPreset(token: "1", name: "Front Gate"),
            ONVIFPTZPreset(token: "2", name: "Driveway")
        ])
    }

    func testParseSOAPFault() {
        let faultXML = """
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
          <s:Body>
            <s:Fault>
              <s:Code>
                <s:Value>s:Sender</s:Value>
                <s:Subcode>
                  <s:Value>ter:NotAuthorized</s:Value>
                </s:Subcode>
              </s:Code>
              <s:Reason>
                <s:Text xml:lang="en">Sender not Authorized</s:Text>
              </s:Reason>
            </s:Fault>
          </s:Body>
        </s:Envelope>
        """
        let error = ONVIFXMLParser.parseSOAPFaultIfPresent(Data(faultXML.utf8))
        XCTAssertEqual(
            error,
            .soapFault(code: "s:Sender", subcode: "ter:NotAuthorized", reason: "Sender not Authorized")
        )
    }
}
