import Foundation
import XCTest
@testable import SuperGemDesktop

final class ModelRemovalTests: XCTestCase {
    @MainActor func testRemoveAllModelsPreservesReferencesAndOtherFiles() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("Models")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? files.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }

        let bytes = Data("GGUF".utf8) + Data(repeating: 0, count: 28)
        let projection = ModelProjector(file: "mmproj.gguf", size: Int64(bytes.count), sha256: .init(repeating: "d", count: 64))
        var managed = model("a")
        managed.projector = projection
        let protected = model("b")
        let duplicate = model("c")
        let weights = [managed, protected, duplicate].map { $0.weight.localURL(in: directory) }
        let projectorURL = try XCTUnwrap(managed.projection).localURL(in: directory)
        let external = root.appendingPathComponent("External.gguf")
        let otherFile = directory.appendingPathComponent("adapter.gguf")
        for url in weights + [projectorURL, external, otherFile] { try bytes.write(to: url) }

        var references = [protected, duplicate]
        references[0].referencedWeight = try ReferencedGGUF(weights[1])
        references[1].referencedWeight = try ReferencedGGUF(external)
        let referenceIndex = try JSONEncoder().encode(references)
        defaults.set(referenceIndex, forKey: "referencedModelIndex")
        defaults.set(try JSONEncoder().encode([managed, protected, duplicate]), forKey: "modelIndex")
        defaults.set(managed.id, forKey: "selectedModel")

        let staging = ModelDownloadStaging(modelDirectory: directory)
        let paused = model("e")
        try staging.prepare(paused)
        let partial = staging.partialURL(for: paused, sha256: paused.id)
        try bytes.prefix(6).write(to: partial)
        let orphan = model("f")
        try staging.prepare(orphan)
        let incomplete = staging.partialURL(for: orphan, sha256: orphan.id)
        try Data().write(to: incomplete)

        let credential = ProviderCredential(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected credential write") })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
        XCTAssertEqual(catalog.current?.id, managed.id)
        XCTAssertEqual(catalog.paused.map(\.id), [paused.id])

        catalog.removeAllModels()

        XCTAssertNil(catalog.error)
        XCTAssertEqual(Set(catalog.installed.map(\.id)), [protected.id, duplicate.id])
        XCTAssertTrue(catalog.installed.allSatisfy(\.isReferenced))
        XCTAssertTrue(catalog.current?.isReferenced == true)
        XCTAssertTrue(catalog.paused.isEmpty)
        for url in [weights[0], weights[2], projectorURL, partial, incomplete] {
            XCTAssertFalse(files.fileExists(atPath: url.path))
        }
        for url in [weights[1], external, otherFile] { XCTAssertEqual(try Data(contentsOf: url), bytes) }
        XCTAssertEqual(defaults.data(forKey: "referencedModelIndex"), referenceIndex)
        let reopened = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
        XCTAssertEqual(reopened.installed.map(\.id), catalog.installed.map(\.id))
        XCTAssertTrue(reopened.paused.isEmpty)
    }

    @MainActor func testRemoveAllModelsReportsBlockedPathAndCanRetry() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? files.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let entry = model("a")
        let blocked = entry.weight.localURL(in: directory)
        try files.createDirectory(at: blocked, withIntermediateDirectories: false)
        defaults.set(try JSONEncoder().encode([entry]), forKey: "modelIndex")
        let catalog = ModelCatalog(defaults: defaults, directory: directory,
                                   credential: .init(read: { _ in nil }, write: { _, _ in }))
        catalog.removeAllModels()
        XCTAssertTrue(catalog.error?.contains(blocked.lastPathComponent) == true)
        XCTAssertTrue(files.fileExists(atPath: blocked.path))
        try files.removeItem(at: blocked)
        try (Data("GGUF".utf8) + Data(repeating: 0, count: 28)).write(to: blocked)

        catalog.removeAllModels()

        XCTAssertNil(catalog.error)
        XCTAssertFalse(files.fileExists(atPath: blocked.path))
        let index = try XCTUnwrap(defaults.data(forKey: "modelIndex"))
        XCTAssertTrue(try JSONDecoder().decode([ModelFile].self, from: index).isEmpty)
    }

    @MainActor func testRemoveAllModelsWaitsForCurrentTransfer() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? files.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let managed = model("a")
        let weight = managed.weight.localURL(in: directory)
        try (Data("GGUF".utf8) + Data(repeating: 0, count: 28)).write(to: weight)
        defaults.set(try JSONEncoder().encode([managed]), forKey: "modelIndex")
        let catalog = ModelCatalog(defaults: defaults, directory: directory,
                                   credential: .init(read: { _ in nil }, write: { _, _ in }))
        let pending = model("b")
        // Cancel before yielding the main actor, so this fixture never makes a network request.
        catalog.download(pending)
        catalog.pause()
        XCTAssertEqual(catalog.downloading?.id, pending.id)
        catalog.removeAllModels()
        XCTAssertNotNil(catalog.error)
        XCTAssertTrue(files.fileExists(atPath: weight.path))
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while catalog.downloading != nil && ContinuousClock.now < limit {
            await Task.yield()
        }
        XCTAssertNil(catalog.downloading)
        catalog.removeAllModels()
        XCTAssertNil(catalog.error)
        XCTAssertFalse(files.fileExists(atPath: weight.path))
    }

    private func model(_ digit: Character) -> ModelFile {
        ModelFile(title: String(digit), repo: "fixture/models", file: "model.gguf", size: 32,
                  sha256: String(repeating: String(digit), count: 64), family: .auto)
    }
}
