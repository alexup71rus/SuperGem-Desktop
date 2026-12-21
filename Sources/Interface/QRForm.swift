import SwiftUI

struct QRForm: View {
    private let photo: Data?
    @State private var mode: QRSeed.Kind
    @State private var fields: [QRSeed.Kind: String]
    @State private var phone = ""
    @State private var email = ""
    @State private var password = ""
    @State private var open = false
    @State private var result = ""
    @State private var problem: String?
    @State private var importing = false

    init(seed: QRSeed, photo: Data?) {
        self.photo = photo
        _mode = State(initialValue: photo == nil ? seed.kind : .scan)
        _fields = State(initialValue: [seed.kind: seed.value])
    }

    private var code: String {
        let field = fields[mode, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        if field.isEmpty { return "" }
        switch mode {
        case .wifi:
            return open || !password.isEmpty ? QRCodec.wifi(name: field, password: password, open: open) : ""
        case .contact:
            return QRCodec.contact(name: field, phone: phone, email: email)
        default: return field
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            ChoiceBar(title: "Тип", choices: QRSeed.Kind.allCases, selection: $mode, compact: true) { kind in
                switch kind {
                case .url: Text("Ссылка")
                case .text: Text("Текст")
                case .wifi: Text("Wi-Fi")
                case .contact: Text("Контакт")
                case .scan: Text("Сканер")
                }
            }
            if mode == .scan {
                Button("Открыть изображение…") { importing = true }
                if let problem { Text(problem).foregroundStyle(.secondary) }
                if !result.isEmpty {
                    ScrollView { Text(verbatim: result).textSelection(.enabled) }.frame(maxHeight: 130)
                }
            } else {
                let field = Binding(get: { fields[mode, default: ""] }, set: { fields[mode] = $0 })
                switch mode {
                case .url: TextField("Адрес сайта", text: field)
                case .text: TextField("Текст", text: field, axis: .vertical).lineLimit(1...4)
                case .wifi:
                    TextField("Сеть Wi-Fi", text: field)
                    HStack {
                        SecureField("Пароль", text: $password).disabled(open)
                        Toggle("Без пароля", isOn: $open)
                    }
                    Text("Пароль остаётся в карточке.").font(.caption).foregroundStyle(.secondary)
                case .contact:
                    TextField("Имя", text: field)
                    HStack { TextField("Телефон", text: $phone); TextField("Почта", text: $email) }
                case .scan: EmptyView()
                }
                if let image = QRCodec.image(code) {
                    Image(nsImage: image).resizable().interpolation(.none).scaledToFit()
                        .frame(maxWidth: 188, maxHeight: 188).accessibilityLabel("QR-код")
                    Button("Скопировать QR-код") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.writeObjects([image])
                    }
                } else if !code.isEmpty {
                    Text("Слишком много данных для QR-кода.").foregroundStyle(.secondary)
                }
            }
        }
        .padding(16).frame(maxWidth: 540)
        .onChange(of: photo, initial: true) { _, value in if let value { read { value } } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            read {
                let url = try result.get()
                let file = try Attachment.read(url)
                guard let photo = file.jpeg else { throw SuperGemError("Выберите изображение.") }
                return photo
            }
        }
    }

    private func read(_ load: @escaping @Sendable () throws -> Data) {
        result = ""
        problem = nil
        Task {
            do {
                result = try await Task.detached {
                    try QRCodec.read(load()).joined(separator: "\n")
                }.value
            } catch { problem = error.localizedDescription }
        }
    }
}
