import Foundation
import XCTest
@testable import SuperGemDesktop

final class SavedProviderTests: XCTestCase {
    @MainActor func testRefreshedCatalogRetiresOldSelectionAndKeepsManualIDs() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        var keys: [String: String] = [:]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
        let base = "https://fixture.example/v1"
        let connection = CloudDiscovery.inferred(base: base, model: "")
        let id = try catalog.saveProvider(connection, newKey: "fixture-first", name: "Desktop", editing: nil)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SavedProviderFixtureProtocol.self]
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        let original = try XCTUnwrap(catalog.cloudModels.first)
        try catalog.selectRemote(original, providerID: id)
        let snapshot = catalog.remoteProfile
        XCTAssertTrue(catalog.isRemote)
        configuration.protocolClasses = [SwitchedModelFixture.self]
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        XCTAssertFalse(catalog.isRemote)
        XCTAssertEqual(catalog.cloudModels.map(\.model), ["new-local-id"])
        XCTAssertEqual(catalog.cloudModels.first?.displayName, "Локальная модель")
        XCTAssertThrowsError(try catalog.selectRemote(original, providerID: id))
        XCTAssertThrowsError(try SavedProviderState.key(for: snapshot, defaults: defaults, credential: credential))

        let manual = CloudDiscovery.inferred(base: base, model: "custom-unlisted")
        try catalog.saveProvider(manual, newKey: nil, name: "Desktop", editing: id)
        try catalog.selectRemote(manual, providerID: id)
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(catalog.remoteProfile.model, manual.model)
    }

    @MainActor func testSameEndpointSeparatesKeysModelsAndStaleSnapshots() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        var keys: [String: String] = [:]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
        var profile = RemoteProfile()
        profile.base = "https://fixture.example/v1"

        let first = try catalog.saveProvider(profile, newKey: "fixture-first", name: "First", editing: nil)
        let second = try catalog.saveProvider(profile, newKey: "fixture-second", name: "Second", editing: nil)
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertFalse(catalog.isRemote)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SavedProviderFixtureProtocol.self]
        try await catalog.refreshCloudModels(for: first, configuration: configuration)
        try await catalog.refreshCloudModels(for: second, configuration: configuration)
        let firstModel = try XCTUnwrap(catalog.providers.first { $0.id == first }?.models.first)
        let secondModel = try XCTUnwrap(catalog.providers.first { $0.id == second }?.models.first)
        XCTAssertEqual(firstModel.model, "model-for-first")
        XCTAssertEqual(secondModel.model, "model-for-second")
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertFalse(catalog.isRemote)

        try catalog.selectRemote(firstModel, providerID: first)
        let firstSnapshot = catalog.remoteProfile
        XCTAssertEqual(try SavedProviderState.key(for: firstSnapshot, defaults: defaults, credential: credential), "fixture-first")
        XCTAssertThrowsError(try catalog.selectRemote(firstModel, providerID: second))
        try catalog.selectRemote(secondModel, providerID: second)
        let secondSnapshot = catalog.remoteProfile
        XCTAssertEqual(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential), "fixture-second")
        XCTAssertThrowsError(try SavedProviderState.key(for: firstSnapshot, defaults: defaults, credential: credential))

        var movedProfile = profile
        movedProfile.base = "https://other.example/v1"
        try catalog.saveProvider(movedProfile, newKey: nil, name: "First moved", editing: first)
        XCTAssertFalse(catalog.hasKey(for: first))
        XCTAssertEqual(catalog.activeProviderID, second)
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential), "fixture-second")
        try catalog.removeProvider(second)
        XCTAssertFalse(catalog.isRemote)
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertTrue(keys.isEmpty)
        XCTAssertThrowsError(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential))
    }

    @MainActor func testMigratesLegacyProfileKeyAndModelSettings() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = CloudDiscovery.inferred(base: "https://api.openai.com/v1", model: "gpt-4o")
        defaults.set(try JSONEncoder().encode(profile), forKey: "remoteProfile")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "cloudModels")
        defaults.set(ModelCatalog.remote, forKey: "selectedModel")
        var keys = [ProviderCredential.legacyAccount: "fixture-legacy"]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
        let id = try XCTUnwrap(catalog.activeProviderID)

        XCTAssertEqual(catalog.providers.map(\.name), ["OpenAI"])
        XCTAssertTrue(catalog.hasKey(for: id))
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(catalog.selectionID, GenerationSettings.key(fileID: ModelCatalog.remote, remote: profile))
        XCTAssertEqual(catalog.cloudModels.map(\.model), [profile.model])
        XCTAssertNil(keys[ProviderCredential.legacyAccount])
        XCTAssertEqual(try SavedProviderState.key(for: catalog.remoteProfile, defaults: defaults, credential: credential), "fixture-legacy")
        let reopened = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
        XCTAssertEqual(reopened.activeProviderID, id)
        XCTAssertEqual(reopened.cloudModels, catalog.cloudModels)
        XCTAssertTrue(reopened.isRemote)
    }
}

private final class SwitchedModelFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"data":[{"id":"new-local-id","owned_by":"supergem","name":"Локальная модель"}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SavedProviderFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let model: String?
        switch (url.absoluteString, request.value(forHTTPHeaderField: "Authorization")) {
        case ("https://fixture.example/v1/models", "Bearer fixture-first"): model = "model-for-first"
        case ("https://fixture.example/v1/models", "Bearer fixture-second"): model = "model-for-second"
        default: model = nil
        }
        let response = HTTPURLResponse(url: url, statusCode: model == nil ? 403 : 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let model { client?.urlProtocol(self, didLoad: Data("{\"data\":[{\"id\":\"\(model)\"}]}".utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
