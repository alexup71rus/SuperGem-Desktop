import AppKit
import XCTest
import UniformTypeIdentifiers
@testable import SuperGemDesktop

@MainActor
final class MessageEditorTests: XCTestCase {
    func testImagePasteFromMenuAndControlV() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let editor = MessageEditor.Editor(frame: NSRect(x: 0, y: 0, width: 280, height: 30))
        editor.isRichText = false
        editor.importsGraphics = false
        editor.pasteboard = board
        editor.string = "Черновик"
        var images = [Data]()
        editor.pasteImage = { images.append($0) }

        let menu = NSMenu()
        let paste = menu.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        paste.target = editor
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let image = try XCTUnwrap(bitmap.cgImage)
        let commandV = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v",
            isARepeat: false, keyCode: 9))
        for type in [UTType.png, .jpeg, .gif, .bmp, .heic, .webP] {
            let data: Data
            if type == .webP {
                // ImageIO reads WebP but has no WebP encoder.
                data = try XCTUnwrap(Data(base64Encoded:
                    "UklGRjAAAABXRUJQVlA4ICQAAABwAQCdASoBAAEAAgA0JZgCdAF1AAD+771X9wfqD+IHoMONAAA="))
            } else {
                let output = NSMutableData()
                let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(destination, image, nil)
                XCTAssertTrue(CGImageDestinationFinalize(destination))
                data = output as Data
            }
            board.clearContents()
            board.setData(data, forType: .init(type.identifier))
            menu.update()
            XCTAssertTrue(paste.isEnabled, type.identifier)
            XCTAssertTrue(menu.performKeyEquivalent(with: commandV))
            XCTAssertEqual(images, [data], type.identifier)
            XCTAssertNotNil(try Attachment.photo(data, name: "Из буфера").jpeg)
            images.removeAll()
        }

        let tiff = try XCTUnwrap(bitmap.tiffRepresentation)
        board.clearContents()
        board.setData(tiff, forType: .tiff)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control,
            timestamp: 0, windowNumber: 0, context: nil, characters: "\u{16}", charactersIgnoringModifiers: "v",
            isARepeat: false, keyCode: 9))
        editor.keyDown(with: event)
        XCTAssertEqual(images, [tiff])
        XCTAssertEqual(editor.string, "Черновик")
        XCTAssertNotNil(try Attachment.photo(tiff, name: "Из буфера").jpeg)
    }
}
