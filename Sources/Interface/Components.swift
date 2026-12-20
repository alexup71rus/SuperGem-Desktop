import SwiftUI

struct MaterialBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = material
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct Prism: View {
    var size: CGFloat
    private static let image = Bundle.main.url(forResource: "Prism", withExtension: "png").flatMap(NSImage.init(contentsOf:))

    var body: some View {
        Group {
            if let icon = Self.image { Image(nsImage: icon).resizable() }
            else { Image(systemName: "hexagon.fill").resizable().foregroundStyle(Color.accentColor.gradient) }
        }
        .aspectRatio(contentMode: .fit)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct RoundButton: View {
    let icon: String
    let label: String
    var diameter: CGFloat = 30
    var action: () -> Void
    @State private var hovered = false

    init(_ icon: String, _ label: String, diameter: CGFloat = 30, action: @escaping () -> Void) {
        self.icon = icon
        self.label = label
        self.diameter = diameter
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: diameter * 0.48, weight: .medium))
                .frame(width: diameter, height: diameter)
                .background(.primary.opacity(hovered ? 0.085 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

extension ModelCatalog {
    var activeName: String {
        if isRemote { return remoteProfile.displayName }
        return current?.displayName ?? "Выбрать модель"
    }

    var compactName: String {
        guard !isRemote, let current else { return activeName }
        if current.family == .gigachat, let suffix = current.displayName.range(of: " · Q") {
            return String(current.displayName[..<suffix.lowerBound])
        }
        return current.displayName
    }

    var hasSelection: Bool { isRemote || current != nil }
}

extension ToolGroup {
    var icon: String {
        switch self {
        case .kiwix: "books.vertical"
        case .web: "globe"
        case .files: "folder"
        case .facts: "brain"
        case .mcp: "cable.connector"
        }
    }
}

extension SkillInfo {
    var icon: String {
        switch id {
        case "astronomy": "moon.stars"
        case "beacons": "light.beacon.max"
        case "converter": "arrow.left.arrow.right"
        case "currency": "banknote"
        case "diagram": "point.3.connected.trianglepath.dotted"
        case "expenses": "wallet.bifold"
        case "chart": "chart.xyaxis.line"
        case "quiz": "questionmark.bubble"
        case "game": "gamecontroller"
        case "qr": "qrcode"
        case "trip": "map"
        case "recipes": "fork.knife"
        case "weather": "cloud.sun"
        case "loom": "square.grid.3x3"
        case "reminders": "checklist"
        case "randomizer": "dice"
        default: "puzzlepiece.extension"
        }
    }
}

struct ModelMenu: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var models: ModelCatalog
    @ObservedObject var chat: ChatSession
    var quick = false

    var body: some View {
        Menu {
            if !models.installed.isEmpty {
                Section("На Mac") {
                    ForEach(models.installed) { model in
                        Button {
                            models.selectLocal(model)
                        } label: {
                            Label(model.displayName, systemImage: models.selection == model.id ? "checkmark" : "cpu")
                        }
                        .disabled(!models.canUse(model) || chat.busy)
                    }
                }
            }
            if models.providerConfigured {
                Section("Сервер") {
                    let profiles = models.cloudModels.isEmpty ? [models.remoteProfile] : models.cloudModels
                    ForEach(profiles, id: \.model) { profile in
                        Button {
                            do { try models.selectRemote(profile) }
                            catch { chat.error = error.localizedDescription }
                        } label: {
                            Label(profile.displayName, systemImage: models.isRemote && models.remoteProfile.model == profile.model ? "checkmark" : "cloud")
                        }
                        .disabled(chat.busy)
                    }
                }
            }
            if !chat.studioAdapters.isEmpty {
                Menu("Адаптер LoRA") {
                    Button(chat.selectedStudioAdapter == nil ? "✓ Без адаптера" : "Без адаптера") { chat.selectStudioAdapter(nil) }
                    ForEach(chat.studioAdapters) { adapter in
                        Button((adapter.id == chat.selectedStudioAdapter?.id ? "✓ " : "") + adapter.title) {
                            chat.selectStudioAdapter(adapter.id)
                        }
                    }
                }
                .disabled(chat.studioAdapterControlsDisabled)
            }
            Divider()
            Button("Управление моделями…") { app.openSettings(.models) }
            Button("Параметры ответа…") { app.openSettings(.generation) }
        } label: {
            HStack(spacing: 6) {
                if models.isRemote { Image(systemName: "cloud") }
                Text(models.compactName)
                    .font(.system(size: quick ? 13 : 15, weight: .semibold))
                    .truncationMode(.middle).lineLimit(1)
                if models.checkingModel {
                    ProgressView().controlSize(.mini)
                }
            }.contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize(horizontal: false, vertical: true)
        .help(models.activeName)
        .accessibilityLabel("Модель")
        .accessibilityValue(models.activeName)
    }
}
