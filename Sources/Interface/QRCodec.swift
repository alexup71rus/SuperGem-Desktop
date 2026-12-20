import CoreImage.CIFilterBuiltins
import SwiftUI
import Vision

enum QRCodec {
    private static let context = CIContext()

    static func wifi(name: String, password: String, open: Bool) -> String {
        func escaped(_ value: String) -> String {
            value.map { "\\;,:\"".contains($0) ? "\\" + String($0) : String($0) }.joined()
        }
        let credentials = open ? "" : "P:" + escaped(password) + ";"
        return "WIFI:T:" + (open ? "nopass" : "WPA") + ";S:" + escaped(name) + ";" + credentials + "H:false;;"
    }

    static func contact(name: String, phone: String, email: String) -> String {
        func field(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: ";", with: "\\;")
                .replacingOccurrences(of: ",", with: "\\,")
                .components(separatedBy: .newlines).joined(separator: "\\n")
        }
        var lines = ["BEGIN:VCARD", "VERSION:3.0", "N:" + field(name) + ";;;;", "FN:" + field(name)]
        if !phone.isEmpty { lines.append("TEL;TYPE=CELL:" + field(phone)) }
        if !email.isEmpty { lines.append("EMAIL:" + field(email)) }
        lines.append("END:VCARD")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func image(_ text: String) -> NSImage? {
        guard !text.isEmpty, text.utf8.count <= 2000 else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let padded = output.extent.insetBy(dx: -4, dy: -4)
        let white = CIImage(color: .white).cropped(to: padded)
        let code = output.composited(over: white).transformed(by: CGAffineTransform(scaleX: 9, y: 9))
        guard let image = context.createCGImage(code, from: code.extent) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    static func read(_ photo: Data) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        if (try? VNImageRequestHandler(data: photo).perform([request])) != nil,
           let results = request.results?.compactMap(\.payloadStringValue), !results.isEmpty {
            return results
        }
        // Vision can fail to create an inference context on some devices.
        if let source = CIImage(data: photo, options: [.applyOrientationProperty: true]),
           let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                     options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) {
            let results = detector.features(in: source).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            if !results.isEmpty { return results }
        }
        throw SuperGemError("QR-код не найден. Попробуйте другое фото.")
    }
}
