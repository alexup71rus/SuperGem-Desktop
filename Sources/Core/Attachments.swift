import Foundation
import AppKit
import PDFKit
import Vision
import ImageIO
import ZIPFoundation
import UniformTypeIdentifiers

struct Attachment: Identifiable, Codable {
    private(set) var id = UUID()
    let name: String
    let text: String
    var jpeg: Data?
    var labels: [String] = []
    var usedOCR = false
    var omittedPDFPages = 0
    var recognized: String {
        guard !labels.isEmpty else { return text }
        return text + "\nВозможное содержимое фото (предположение Vision): " + labels.joined(separator: ", ")
    }
    var summary: String {
        if jpeg != nil {
            if !usedOCR { return "Фото" }
            return text.isEmpty ? (labels.isEmpty ? "Фото без текста" : "Фото · Объекты") : "Фото · OCR"
        }
        return "\(text.count.formatted()) симв."
    }

    static func read(_ url: URL) throws -> Self {
        try read(url, recognizeScannedPDF: true)
    }

    static func read(_ url: URL, recognizeScannedPDF: Bool) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .contentTypeKey])
        guard info.isRegularFile == true, (info.fileSize ?? Int.max) <= 32_000_000 else {
            throw SuperGemError("Выберите файл размером до 32 МБ.")
        }
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        if info.contentType?.conforms(to: .image) == true {
            return try photo(Data(contentsOf: url), name: name)
        }
        let content: String
        var omittedPDFPages = 0
        switch ext {
        case "xlsx": content = try Workbook.read(url)
        case "pdf": (content, omittedPDFPages) = try pdf(url, recognizeScans: recognizeScannedPDF)
        case "rtf": content = try NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil).string
        default:
            guard info.contentType?.conforms(to: .text) == true || ["md","txt","csv","tsv","json","yml","yaml","log","xml","swift","py","js","ts","html","css","sql"].contains(ext) else {
                throw SuperGemError("Выберите текст, PDF, CSV, TSV, XLSX или изображение.")
            }
            let bytes = try Data(contentsOf: url)
            let encoding: String.Encoding = bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
            guard let text = String(data: bytes, encoding: encoding), !text.contains("\0") else {
                throw SuperGemError("Текст должен быть в UTF-8 или UTF-16.")
            }
            content = text
        }
        let value = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty || omittedPDFPages > 0 else { throw SuperGemError("В файле не найден текст.") }
        guard value.count <= 100_000 else { throw SuperGemError("В файле больше 100 000 символов. Прикрепите нужный фрагмент.") }
        return .init(name: name, text: value, omittedPDFPages: omittedPDFPages)
    }

    static func photo(_ data: Data, name: String) throws -> Self {
        guard data.count <= 32_000_000, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1800
              ] as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw SuperGemError("Не удалось открыть изображение до 32 МБ.")
        }
        return .init(name: name, text: "", jpeg: jpeg)
    }

    // Decide at send time, after the user has finished choosing a model.
    // The multimodal path never runs Vision or sends its guesses to the model.
    func recognizingPhoto() throws -> Self {
        guard let jpeg, !usedOCR else { return self }
        guard let image = NSBitmapImageRep(data: jpeg)?.cgImage else { throw SuperGemError("Не удалось открыть фото.") }
        let text = try Self.recognize(image)
        let classifier = VNClassifyImageRequest()
        try? VNImageRequestHandler(cgImage: image).perform([classifier])
        let labels = (classifier.results ?? []).filter { $0.confidence >= 0.3 }.prefix(6).map(\.identifier)
        var recognized = Self(name: name, text: text, jpeg: jpeg, labels: labels, usedOCR: true)
        recognized.id = id
        return recognized
    }

    private static func recognize(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ru-RU", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private static func pdf(_ url: URL, recognizeScans: Bool) throws -> (text: String, omittedPages: Int) {
        guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount <= 60 else {
            throw SuperGemError("Нужен PDF без пароля объёмом до 60 страниц.")
        }
        var result = ""
        var omittedPages = 0
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            let text = try autoreleasepool { () throws -> String in
                let existing = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !existing.isEmpty { return existing }
                guard recognizeScans else {
                    omittedPages += 1
                    return ""
                }
                guard let image = page.thumbnail(of: CGSize(width: 1600, height: 1900), for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil) else { return "" }
                return try recognize(image)
            }
            if !text.isEmpty { result += "\n[Страница \(index + 1)]\n" + text }
            if result.utf8.count > 400_000 { throw SuperGemError("Слишком много текста в PDF.") }
        }
        return (result, omittedPages)
    }
}

// Read only cell content. Formulas use Excel's cached value and are never evaluated.
private final class Workbook: NSObject, XMLParserDelegate {
    private var shared: [String] = []
    private var rows = ""
    private var stringTable = false
    private var value = ""
    private var kind = ""
    private var capturing = false
    private var column = 0
    private var currentColumn = 0
    private var didOverflow = false

    static func read(_ url: URL) throws -> String {
        let archive = try Archive(url: url, accessMode: .read)
        let workbook = Workbook()
        var budget = 32_000_000
        func parse(_ entry: Entry) throws {
            guard entry.uncompressedSize <= UInt64(budget) else { throw SuperGemError("Слишком большая таблица.") }
            var buffer = Data()
            _ = try archive.extract(entry) { part in
                budget -= part.count
                guard budget >= 0 else { throw SuperGemError("Слишком большая таблица.") }
                buffer.append(part)
            }
            let parser = XMLParser(data: buffer)
            parser.delegate = workbook
            parser.shouldResolveExternalEntities = false
            guard parser.parse(), !workbook.didOverflow else { throw SuperGemError("Не удалось прочитать лист XLSX или в нём слишком много ячеек.") }
        }
        if let strings = archive["xl/sharedStrings.xml"] {
            workbook.stringTable = true
            try parse(strings)
            workbook.stringTable = false
        }
        let sheets = archive.filter { $0.path.hasPrefix("xl/worksheets/sheet") && $0.path.hasSuffix(".xml") }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        guard !sheets.isEmpty else { throw SuperGemError("Листы XLSX не найдены.") }
        for sheet in sheets {
            try Task.checkCancellation()
            workbook.rows += "\n[\((sheet.path as NSString).lastPathComponent)]\n"
            try parse(sheet)
        }
        return workbook.rows
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes attr: [String: String] = [:]) {
        switch name {
        case "row": column = 0
        case "si": value = ""
        case "c":
            value = ""
            kind = attr["t"] ?? ""
            currentColumn = (attr["r"] ?? "").utf8.prefix(3).prefix { 65...90 ~= $0 }.reduce(0) { $0 * 26 + Int($1) - 64 }
        case "v", "t": capturing = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if capturing { value += string } }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "v", "t": capturing = false
        case "si" where stringTable: shared.append(value)
        case "row": rows += "\n"
        case "c" where !stringTable:
            let position = max(column + 1, currentColumn)
            rows += String(repeating: "\t", count: max(0, position - max(1, column)))
            column = position
            if kind == "s", let index = Int(value), shared.indices.contains(index) { rows += shared[index] }
            else { rows += value }
        default: break
        }
        if rows.utf8.count > 400_000 || shared.count > 200_000 { didOverflow = true; parser.abortParsing() }
    }
}
