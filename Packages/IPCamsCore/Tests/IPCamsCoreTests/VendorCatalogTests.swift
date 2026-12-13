import XCTest
@testable import IPCamsCore

final class VendorCatalogTests: XCTestCase {
    func testMultiLevelBasedOnInheritanceAndOverride() throws {
        let json = """
        {
          "vendors": [
            {
              "id": "GenericVendor",
              "displayName": "Generic Vendor",
              "models": [
                {
                  "id": "BaseRTSP",
                  "defaultPort": 554,
                  "defaultProtocol": "rtspTCP",
                  "Snap": "/snapshot.jpg",
                  "RTSP": "/stream1",
                  "RTSP2": "/stream2",
                  "ptzCommands": {
                    "up": "/ptz?dir=up",
                    "down": "/ptz?dir=down",
                    "presetCall": "/ptz?preset=%PRESETNO%"
                  },
                  "imageAdjustCommands": {
                    "brightness": "/img?b=%VALUE%"
                  }
                }
              ]
            },
            {
              "id": "AcmeCam",
              "models": [
                {
                  "id": "ProSeries",
                  "basedOn": "GenericVendor:BaseRTSP",
                  "RTSP": "/h265/ch%CHANNEL%/main/av_stream",
                  "ptzCommands": {
                    "down": "/cgi-bin/ptz?action=down",
                    "home": "/cgi-bin/ptz?action=home"
                  }
                },
                {
                  "id": "Pro4K",
                  "basedOn": "ProSeries",
                  "Snap2": "/snapshot_sub.jpg",
                  "imageAdjustCommands": {
                    "contrast": "/img?c=%VALUE%"
                  }
                }
              ]
            }
          ]
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let catalog = try VendorCatalog.load(from: data)

        let resolved = try catalog.resolveModel(vendorID: "AcmeCam", modelID: "Pro4K")
        XCTAssertEqual(resolved.id, "Pro4K")
        XCTAssertEqual(resolved.defaultPort, 554)
        XCTAssertEqual(resolved.defaultProtocol, .rtspTCP)
        XCTAssertEqual(resolved.snap, "/snapshot.jpg")
        XCTAssertEqual(resolved.snap2, "/snapshot_sub.jpg")
        XCTAssertEqual(resolved.rtsp, "/h265/ch%CHANNEL%/main/av_stream")
        XCTAssertEqual(resolved.rtsp2, "/stream2")

        // Child PTZ overrides parent's "down" while inheriting "up" and "presetCall"
        XCTAssertEqual(resolved.ptzCommands["up"], "/ptz?dir=up")
        XCTAssertEqual(resolved.ptzCommands["down"], "/cgi-bin/ptz?action=down")
        XCTAssertEqual(resolved.ptzCommands["home"], "/cgi-bin/ptz?action=home")
        XCTAssertEqual(resolved.ptzCommands["presetCall"], "/ptz?preset=%PRESETNO%")

        // Image adjust commands merged across 3 levels
        XCTAssertEqual(resolved.imageAdjustCommands["brightness"], "/img?b=%VALUE%")
        XCTAssertEqual(resolved.imageAdjustCommands["contrast"], "/img?c=%VALUE%")
    }

    func testCycleDetectionThrowsInheritanceCycleError() throws {
        let vendor = VendorDefinition(
            id: "CycleVendor",
            models: [
                CameraModelTemplate(id: "ModelA", basedOn: "CycleVendor:ModelB"),
                CameraModelTemplate(id: "ModelB", basedOn: "ModelA")
            ]
        )
        let catalog = VendorCatalog(vendors: [vendor])

        XCTAssertThrowsError(try catalog.resolveModel(vendorID: "CycleVendor", modelID: "ModelA")) { error in
            guard case VendorCatalogError.inheritanceCycle(let chain) = error else {
                XCTFail("Expected inheritanceCycle, got \(error)")
                return
            }
            XCTAssertEqual(chain, ["CycleVendor:ModelA", "CycleVendor:ModelB", "CycleVendor:ModelA"])
        }
    }

    func testSelfCycleDetection() throws {
        let vendor = VendorDefinition(
            id: "SelfVendor",
            models: [
                CameraModelTemplate(id: "SelfModel", basedOn: "SelfModel")
            ]
        )
        let catalog = VendorCatalog(vendors: [vendor])

        XCTAssertThrowsError(try catalog.resolveModel(vendorID: "SelfVendor", modelID: "SelfModel")) { error in
            guard case VendorCatalogError.inheritanceCycle(let chain) = error else {
                XCTFail("Expected inheritanceCycle, got \(error)")
                return
            }
            XCTAssertEqual(chain, ["SelfVendor:SelfModel", "SelfVendor:SelfModel"])
        }
    }

    func testPlaceholderExpansion() {
        let catalog = VendorCatalog(vendors: [])
        let template = "rtsp://%USERNAME%:%PASSWORD%@%HOST%:%PORT%/ch%CHANNEL%/preset/%PRESETNO%?val=%VALUE%&tok=%TOKEN%"
        let values = VendorPlaceholderValues(
            username: "admin",
            password: "s3cr3t!",
            presetNumber: 4,
            channel: 2,
            value: "75",
            token: "abc123",
            host: "192.168.1.50",
            port: 554
        )

        let expanded = catalog.expand(template, values: values)
        XCTAssertEqual(
            expanded,
            "rtsp://admin:s3cr3t!@192.168.1.50:554/ch2/preset/4?val=75&tok=abc123"
        )

        var encodedValues = values
        encodedValues.urlEncodeCredentials = true
        let encodedExpanded = catalog.expand(template, values: encodedValues)
        XCTAssertEqual(
            encodedExpanded,
            "rtsp://admin:s3cr3t%21@192.168.1.50:554/ch2/preset/4?val=75&tok=abc123"
        )
    }

    func testMissingVendorOrModelThrows() {
        let catalog = VendorCatalog(vendors: [
            VendorDefinition(id: "OnlyVendor", models: [CameraModelTemplate(id: "OnlyModel")])
        ])

        XCTAssertThrowsError(try catalog.resolveModel(vendorID: "Unknown", modelID: "OnlyModel")) { error in
            XCTAssertEqual(error as? VendorCatalogError, .vendorNotFound("Unknown"))
        }

        XCTAssertThrowsError(try catalog.resolveModel(vendorID: "OnlyVendor", modelID: "Missing")) { error in
            XCTAssertEqual(
                error as? VendorCatalogError,
                .modelNotFound(vendorID: "OnlyVendor", modelID: "Missing")
            )
        }
    }
}
