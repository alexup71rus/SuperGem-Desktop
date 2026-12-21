import CoreImage.CIFilterBuiltins
import SwiftUI

struct LocalServerSettings: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var server: LocalModelServer
    @ObservedObject var catalog: ModelCatalog
    @State private var showCode = false
    @State private var replacing = false
    @State private var copied = ""

    var body: some View {
        Form {
            Section {
                HStack(spacing: 9) {
                    if server.phase == .starting { ProgressView().controlSize(.small) }
                    else { Circle().fill(server.base != nil ? Color.green : Color.secondary).frame(width: 8, height: 8) }
                    Text(status).fontWeight(.medium)
                    Spacer()
                    if server.enabled {
                        Button("Остановить") { server.stop() }
                            .accessibilityIdentifier("StopLocalServer")
                    } else {
                        Button("Запустить") { server.start() }
                            .buttonStyle(.borderedProminent).disabled(!server.canStart)
                            .accessibilityIdentifier("StartLocalServer")
                    }
                }
                Toggle("Включать при запуске SuperGem", isOn: $server.automatic)
                    .toggleStyle(.checkbox)
                    .disabled(!server.automatic && !server.canStart && !server.enabled)
                    .accessibilityIdentifier("AutoLocalServer")
                if case .error(let error) = server.phase {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }

            Section {
                if catalog.installed.isEmpty {
                    Button("Добавить локальную модель…") { app.openSettings(.models) }
                } else {
                    Picker("Модель", selection: $server.modelID) {
                        if server.model == nil { Text("Выберите модель").tag(server.modelID) }
                        ForEach(catalog.installed.filter(catalog.canUse)) { model in
                            Text(model.displayName + " · " + DesktopCompute.mode(for: model.id).rawValue).tag(model.id)
                        }
                    }
                    .accessibilityIdentifier("ServerModel")
                }
                Picker("Доступ", selection: $server.interface) {
                    if server.address == nil { Text("Сеть недоступна").tag(server.interface) }
                    ForEach(server.addresses) { address in
                        Text(address.isLoopback ? "Только этот Mac" : "Локальная сеть · " + address.ip).tag(address.id)
                    }
                }
                .accessibilityIdentifier("ServerAddress")
                HStack {
                    Text("Порт")
                    Spacer()
                    TextField("Порт", text: $server.portText)
                        .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                        .multilineTextAlignment(.leading).frame(width: 88)
                        .accessibilityIdentifier("ServerPort")
                }
                if server.port == nil {
                    Text("Укажите порт от 1024 до 65535.").font(.callout).foregroundStyle(.red)
                }
            } footer: {
                if server.address?.isLoopback == true {
                    Text("Подключиться могут только приложения на этом Mac.")
                } else {
                    Text("iPhone и Mac должны быть в одной сети. HTTP передаёт запросы и ключ без шифрования. Включайте сервер только в доверенной сети.")
                }
            }
            .disabled(server.enabled)

            if let base = server.base {
                Section(server.address?.isLoopback == true ? "Подключение на Mac" : "Подключить iPhone") {
                    if server.address?.isLoopback == false {
                        Text("На iPhone откройте «Модели» → «Облако» → «Добавить провайдера». Отсканируйте код или вставьте подключение.")
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            Button { showCode = true } label: { Label("Показать QR-код", systemImage: "qrcode") }
                                .accessibilityIdentifier("ServerQRCode")
                            Button("Скопировать подключение") { copy(server.connectionCode(), title: "Подключение") }
                                .accessibilityIdentifier("CopyServerConnection")
                        }
                    }
                    LabeledContent("Адрес API") {
                        Text(base).textSelection(.enabled).font(.body.monospaced())
                        RoundButton("doc.on.doc", "Скопировать адрес", diameter: 24) { copy(base, title: "Адрес", secret: false) }
                    }
                    if let id = server.modelName {
                        LabeledContent("Модель") { Text(id).textSelection(.enabled).font(.callout.monospaced()) }
                    }
                    HStack {
                        Button("Скопировать ключ") { copy(server.currentKey(), title: "Ключ") }
                        Button("Сменить ключ…") { replacing = true }
                        Spacer()
                        if !copied.isEmpty { Text(copied).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: server.base) { _, _ in
            showCode = false
            copied = ""
        }
        .alert("Сменить ключ подключения?", isPresented: $replacing) {
            Button("Отмена", role: .cancel) {}
            Button("Сменить ключ", role: .destructive) { server.regenerateKey() }
        } message: { Text("Текущие запросы остановятся. На подключённых устройствах потребуется ввести новый ключ.") }
        .sheet(isPresented: $showCode) {
            VStack(spacing: 17) {
                Text("Подключить iPhone").font(.title2.weight(.semibold))
                if let payload = server.connectionCode(), let image = Self.qrCode(payload) {
                    Image(decorative: image, scale: 1)
                        .interpolation(.none).resizable().frame(width: 260, height: 260)
                        .padding(17).background(.white, in: RoundedRectangle(cornerRadius: 13))
                } else {
                    Text("Код недоступен. Скопируйте подключение.")
                }
                Text("Код содержит ключ доступа. Показывайте его только тем, кому доверяете.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Готово") { showCode = false }.keyboardShortcut(.defaultAction)
            }
            .padding(24).frame(width: 366)
        }
    }

    private var status: String {
        switch server.phase {
        case .running: "Сервер работает"
        case .waiting: "Ожидаю подключения к сети"
        case .starting: "Запускаю сервер…"
        case .off, .error: "Сервер выключен"
        }
    }

    private func copy(_ string: String?, title: String, secret: Bool = true) {
        guard let string else { return }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(string, forType: .string) else { copied = "Не удалось скопировать"; return }
        let revision = board.changeCount
        copied = title + " в буфере"
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            if copied == title + " в буфере" { copied = "" }
        }
        if secret {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(90))
                if board.changeCount == revision { board.clearContents() }
            }
        }
    }

    static func qrCode(_ value: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(output, from: output.extent)
    }
}
