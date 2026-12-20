import XCTest
@testable import SuperGemDesktop
import Foundation

@MainActor
func runDesktopSkillTests() throws {
    let files = FileManager.default
    let scratch = files.temporaryDirectory.appending(path: "SuperGemSkillTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try files.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: scratch) }

    let suite = "SuperGemSkillTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { throw SuperGemError("Missing test defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }

    func directory(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appending(path: name, directoryHint: .isDirectory)
        try files.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    func expect(_ condition: @autoclosure () throws -> Bool, _ failure: String) throws {
        if try !condition() { throw SuperGemError(failure) }
    }

    func expectError(_ name: String, _ operation: () throws -> Void) throws {
        do { try operation() }
        catch { return }
        throw SuperGemError("Expected failure for \(name)")
    }

    func skill(_ name: String, in parent: URL, tool: String? = nil, mcp: Bool = false) throws -> URL {
        let folder = try directory(name, in: parent)
        var manifest: [String: Any] = ["title": "Synthetic \(name)", "description": "Fixture description"]
        if let tool {
            manifest["artifact"] = ["tool": tool, "template": "card.html", "schema": ["type": "object"]]
            try "<main>Synthetic card</main>".write(to: folder.appending(path: "card.html"), atomically: true, encoding: .utf8)
        }
        if mcp {
            manifest["servers"] = [["name": "fixture", "url": "https://example.invalid/mcp"]]
        }
        let data = try JSONSerialization.data(withJSONObject: manifest)
        try data.write(to: folder.appending(path: "manifest.json"))
        try "Synthetic instructions".write(to: folder.appending(path: "skill.md"), atomically: true, encoding: .utf8)
        return folder
    }

    let bundle = try directory("Bundled", in: scratch)
    _ = try skill("builtin", in: bundle, tool: "render_builtin")
    let defaultRoot = scratch.appending(path: "Default", directoryHint: .isDirectory)
    let selectedRoot = try directory("External", in: scratch)
    let intake = try directory("Collection", in: scratch)
    let export = try directory("Export", in: scratch)
    let card = try skill("sample", in: intake, tool: "render_sample", mcp: true)
    _ = try skill("notes", in: intake)
    try "# fixture".write(to: card.appending(path: "script.sh"), atomically: true, encoding: .utf8)

    let library = SkillLibrary(directory: defaultRoot, bundledDirectory: bundle, defaults: defaults)
    try expect(library.isBundled("builtin"), "Bundle catalog missing")
    try expect(!files.fileExists(atPath: defaultRoot.appending(path: "builtin").path), "Bundle was copied to default root")

    library.setEnabled(false, for: "builtin")
    try library.selectDirectory(selectedRoot)
    try expect(!library.isEnabled("builtin"), "Switching folders enabled an unwanted built-in skill")
    try expect(!library.usesDefaultDirectory && library.isBundled("builtin"), "Folder selection lost bundled skills")
    try expect(try files.contentsOfDirectory(atPath: selectedRoot.path).isEmpty, "Folder selection seeded a user directory")

    let preview = try library.previewImport(from: intake)
    try expect(preview.skills.map(\.id) == ["notes", "sample"], "Collection preview differs")
    try expect(preview.skills.last?.servers.first?.name == "fixture", "MCP declaration missing in preview")
    try expect(!library.isEnabled("sample"), "Preview installed a skill")
    try "Modified after preview".write(to: card.appending(path: "skill.md"), atomically: true, encoding: .utf8)
    try expect(try library.install(preview) == ["notes", "sample"], "Installation IDs differ")
    try expect(!library.isEnabled("sample"), "Imported skill is enabled without an explicit choice")
    try expect(!files.fileExists(atPath: selectedRoot.appending(path: "sample/script.sh").path), "Unrelated executable was copied")
    try expectError("duplicate import") { _ = try library.previewImport(from: card) }

    library.setEnabled(true, for: "sample")
    let active = try library.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": "sample"]))
    try expect(active.instructions == "Synthetic instructions", "Application used content different from the preview")
    try expect(try active.render([:]).html.contains("Synthetic card"), "Imported card does not render")
    try library.export("sample", to: export)
    try expect(files.fileExists(atPath: export.appending(path: "sample/card.html").path), "Card export did not include its template")

    let authoredID = try library.save(SkillDraft(title: "Mine", summary: "Fixture", instructions: "Procedure"))
    try expect(library.skills.contains(where: { $0.id == authoredID }), "Saved draft missing: \(library.errors)")
    var draft = try library.draft(for: authoredID)
    draft.instructions = "Revised procedure"
    _ = try library.save(draft)
    try library.export(authoredID, to: export)
    let authoredFile = export.appending(path: authoredID + ".json")
    let exportedDraft = try library.previewImport(from: authoredFile)

    let reopened = SkillLibrary(directory: defaultRoot, bundledDirectory: bundle, defaults: defaults)
    try expect(reopened.isEnabled("sample"), "Folder or enablement did not persist")
    try expect(reopened.skills.contains(where: { $0.id == authoredID }), "Reopened draft missing: \(reopened.errors)")
    try expect(try reopened.draft(for: authoredID).instructions == "Revised procedure", "Edit did not persist")

    try expect(!reopened.isEnabled("builtin"), "A disabled built-in did not survive restart")
    library.setEnabled(true, for: "builtin")
    library.resetDirectory()
    try expect(library.isEnabled("builtin"), "Built-ins should keep their setting across directories")
    try expect(library.usesDefaultDirectory && library.isBundled("builtin"), "Reset did not restore default directory")
    let collection = try library.previewImport(from: selectedRoot)
    try expect(collection.skills.count == 3 && collection.skills.contains(where: \.isAuthored),
               "An iPhone folder should include drafts inside .authored")
    try expectError("render after folder change") { _ = try active.render([:]) }
    try expectError("stale import preview") { _ = try library.install(exportedDraft) }
    let imported = try library.install(library.previewImport(from: authoredFile))
    try expect(imported.count == 1 && imported[0] != authoredID, "Authored import did not receive a fresh ID")
    try expect(library.skills.contains(where: { $0.id == imported[0] }), "Imported draft missing: \(library.errors)")
    try expect(try library.draft(for: imported[0]).instructions == "Revised procedure", "Authored export lost data")
    try expect(!library.isEnabled(imported[0]), "Imported authored skill is enabled")

    let bad = try skill("linked", in: scratch)
    let instruction = bad.appending(path: "skill.md")
    try files.removeItem(at: instruction)
    try files.createSymbolicLink(at: instruction, withDestinationURL: card.appending(path: "skill.md"))
    try expectError("symlinked instructions") { _ = try library.previewImport(from: bad) }
    let directoryLink = scratch.appending(path: "link")
    try files.createSymbolicLink(at: directoryLink, withDestinationURL: selectedRoot)
    try expectError("symlinked root") { try library.selectDirectory(directoryLink) }
    try expect(library.usesDefaultDirectory, "Rejected folder changed the selected root")

    let brokenCollection = try directory("Broken", in: scratch)
    _ = try skill("one", in: brokenCollection, tool: "render_duplicate")
    _ = try skill("two", in: brokenCollection, tool: "render_duplicate")
    try expectError("colliding collection") { _ = try library.previewImport(from: brokenCollection) }
    try expect(!files.fileExists(atPath: defaultRoot.appending(path: "one").path), "Failed preview installed part of a collection")
    try expect(library.errors.isEmpty, "Synthetic catalog errors: \(library.errors)")
}

final class SkillDesktopTests: XCTestCase {
    @MainActor func testCatalog() async throws {
        try runDesktopSkillTests()
    }
}
