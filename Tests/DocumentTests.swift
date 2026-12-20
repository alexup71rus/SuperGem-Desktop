import XCTest
@testable import SuperGemDesktop

final class DocumentTests: XCTestCase {
    func testArticleWithPageLayoutClasses() throws {
        let html = """
        <html><body class="theme-has-breadcrumb-mobile-hidden">
        <main class="has-sidebar"><article><h1>Первая глава</h1>
        <p>Содержимое статьи.</p><div class="sidebar">Лишний текст</div>
        <p hidden>Скрытая подсказка</p></article></main></body></html>
        """
        let article = try ArticleText.extract(html)
        XCTAssertEqual(article.title, "Первая глава")
        XCTAssertTrue(article.text.contains("Содержимое статьи."))
        XCTAssertFalse(article.text.contains("Лишний"))
        XCTAssertFalse(article.text.contains("Скрытая"))
    }

    func testArticleAddressesRequireExplicitPublicLinks() throws {
        let url = "https://example.org/article"
        XCTAssertEqual(try ArticleLinks("Что в статье \(url)").resolve(url).absoluteString, url)
        XCTAssertThrowsError(try ArticleLinks("Не открывай \(url)").resolve(url))
        XCTAssertThrowsError(try ArticleLinks("Прочитай \(url)").resolve("https://example.org/other"))
        for value in ["https://198.18.1.25", "https://127.0.0.1", "https://host.local/a", "http://example.org"] {
            XCTAssertThrowsError(try WebArticle.publicHost(XCTUnwrap(URL(string: value))))
        }
        XCTAssertFalse(WebArticle.isPublicIPv4(198, 18))
        XCTAssertTrue(WebArticle.syntheticIPv4(0xC612_0101))
        XCTAssertTrue(WebArticle.syntheticIPv4(0xC613_FFFF))
        for value: UInt32 in [0xC611_FFFF, 0xC614_0000, 0x7F00_0001, 0xC0A8_0001, 0x0A00_0001] {
            XCTAssertFalse(WebArticle.syntheticIPv4(value))
        }
    }

    @MainActor func testFolderSelectionIsPersistentAndReadOnly() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let folder = data.root.appending(path: "Выбранная папка")
        let nested = folder.appending(path: "Смета")
        let outside = data.root.appending(path: "skip.txt")
        let file = nested.appending(path: "май.txt")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try "Видимый текст".write(to: file, atomically: true, encoding: .utf8)
        try "За пределами папки".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "link.txt"), withDestinationURL: outside)

        try await data.hub.documents.add([folder], kind: .folder)
        let sources = DocumentSources(defaults: data.defaults, localURL: data.root.appending(path: "Library"))
        let source = try XCTUnwrap(sources.sources.first(where: { !$0.isLocal }))
        let path = source.id + "/Смета/май.txt"
        let found = try await sources.execute(name: "library_search", path: "", query: "видимый", offset: 0)
        XCTAssertTrue(found.contains("Видимый текст"))
        let contents = try await sources.execute(name: "library_read", path: path, query: "", offset: 0)
        XCTAssertTrue(contents.contains("Видимый текст"))
        for other in [source.id + "/link.txt", source.id + "/../skip.txt", outside.path] {
            do {
                _ = try await sources.execute(name: "library_read", path: other, query: "", offset: 0)
                XCTFail("Read outside the selected source")
            } catch {}
        }
        try sources.setEnabled(false, id: source.id)
        do {
            _ = try await sources.execute(name: "library_read", path: path, query: "", offset: 0)
            XCTFail("Read a disabled source")
        } catch {}
        try sources.remove(source.id)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Видимый текст")
    }

    @MainActor func testQRSurvivesAttachmentConversion() throws {
        let message = "SuperGem | Москва 42"
        let image = try XCTUnwrap(QRCodec.image(message))
        let input = try XCTUnwrap(image.tiffRepresentation)
        let photo = try Attachment.photo(input, name: "test.tiff")
        let decoded = try QRCodec.read(XCTUnwrap(photo.jpeg))
        XCTAssertEqual(decoded, [message])
    }
}
