import CoreImage
import XCTest
import Vision
@testable import SuperGemDesktop

final class LocalModelServerTests: XCTestCase {
    @MainActor func testLaunchAndKeyRotationStayOnSelectedInterface() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        var saved: String?
        let credential = ServerCredential(read: { saved }, write: { saved = $0 })
        let first = LocalModelServer(workspace: workspace, defaults: data.defaults, credential: credential,
                                     addresses: [.loopback])
        XCTAssertFalse(first.automatic)
        XCTAssertEqual(first.phase, .off)
        XCTAssertNil(saved)
        first.portText = "1023"
        XCTAssertFalse(first.canStart)
        first.portText = String(UInt16.random(in: 20000...47000))
        XCTAssertTrue(first.canStart)
        first.automatic = true
        XCTAssertFalse(first.enabled)
        let model = try XCTUnwrap(first.model)
        let other = LocalAddress(interface: "fixture", ip: "192.168.10.10", mask: 0xffffff00)
        let server = LocalModelServer(workspace: workspace, defaults: data.defaults, credential: credential,
                                      addresses: [other, .loopback])
        defer { server.shutdown() }
        XCTAssertEqual(server.modelID, model.id)
        XCTAssertEqual(server.address, .loopback)
        XCTAssertTrue(server.automatic)
        guard server.address == .loopback else { return }
        server.launch()
        try await data.wait { server.base != nil }
        XCTAssertNil(server.connectionCode())
        let endpoint = try XCTUnwrap(server.base)
        XCTAssertEqual(endpoint, "http://127.0.0.1:\(first.portText)/v1")
        let initialKey = try XCTUnwrap(server.currentKey())
        XCTAssertEqual(initialKey.count, 64)
        let models = try await CloudDiscovery.list(base: endpoint, key: initialKey)
        XCTAssertEqual(models.first?.displayName, model.displayName)
        server.regenerateKey()
        try await data.wait { server.base != nil }
        let updatedKey = try XCTUnwrap(server.currentKey())
        XCTAssertTrue(updatedKey != initialKey)
        do {
            _ = try await CloudDiscovery.list(base: endpoint, key: initialKey)
            XCTFail("The previous server key was accepted")
        } catch { }
        let refreshed = try await CloudDiscovery.list(base: endpoint, key: updatedKey)
        XCTAssertEqual(refreshed.count, 1)
        server.automatic = false
        XCTAssertTrue(server.enabled)
        data.models.remove(model)
        try await data.wait { !server.enabled }
        XCTAssertNil(server.base)
        XCTAssertNil(server.currentKey())
        XCTAssertFalse(server.canStart)
        let nextLaunch = LocalModelServer(workspace: workspace, defaults: data.defaults, credential: credential,
                                          addresses: [.loopback])
        XCTAssertFalse(nextLaunch.automatic)
    }

    @MainActor func testDisconnectDoesNotPublishOnAnotherNetwork() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        let server = LocalModelServer(workspace: workspace, defaults: data.defaults,
                                      credential: .init(read: { nil }, write: { _ in }),
                                      addresses: [.loopback])
        defer { server.shutdown() }
        server.portText = String(UInt16.random(in: 20000...47000))
        server.start()
        try await data.wait { server.base != nil }
        server.updateAddresses([LocalAddress(interface: "fixture", ip: "192.168.20.21", mask: 0xffffff00)])
        XCTAssertEqual(server.phase, .waiting)
        XCTAssertNil(server.base)
        XCTAssertNil(server.currentKey())
        server.stop()
        server.updateAddresses([.loopback])
        XCTAssertEqual(server.phase, .off)
        XCTAssertTrue(server.canStart)
    }

    @MainActor func testPhoneConnectionQRCanBeRead() throws {
        let payload = try XCTUnwrap(String(data: JSONEncoder().encode([
            "format": "supergem.provider.v1", "key": String(repeating: "1", count: 64),
            "base": "http://192.168.10.31:12478/v1", "name": "SuperGem Desktop",
            "model": "qwen-3-5-4b-12345678"
        ]), encoding: .utf8))
        let code = try XCTUnwrap(LocalServerSettings.qrCode(payload))
        let context = try XCTUnwrap(CGContext(data: nil, width: 588, height: 588, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 588, height: 588))
        context.interpolationQuality = .none
        context.draw(code, in: CGRect(x: 34, y: 34, width: 520, height: 520))
        let detect = VNDetectBarcodesRequest()
        detect.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: XCTUnwrap(context.makeImage())).perform([detect])
        XCTAssertEqual(detect.results?.first?.payloadStringValue, payload)
    }
}
