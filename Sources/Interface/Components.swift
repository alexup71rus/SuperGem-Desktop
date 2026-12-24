import SwiftUI

extension Color {
    // macOS also uses the settings tint for unfilled buttons and picker labels.
    static let accentForeground = adaptiveAccent(light: 0x0857AD, dark: 0x80C4FF)
    static let reasoningForeground = adaptiveAccent(light: 0x5743AB, dark: 0xBCB1FF)
    static let toolsForeground = adaptiveAccent(light: 0x006961, dark: 0x6CE1CF)

    private static func adaptiveAccent(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
}

// The native macOS link button can keep its system blue even with an explicit tint.
struct AccentLinkStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? Color.accentForeground : Color.secondary)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .contentShape(Rectangle())
    }
}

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

struct RemovalStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let tint = enabled ? Color.red : Color.secondary
        configuration.label
            .font(.callout.weight(.medium))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(tint)
            .tint(tint)
            .padding(.horizontal, compact ? 0 : 13)
            .frame(width: compact ? 28 : nil, height: compact ? 28 : 32)
            .background(tint.opacity(enabled ? (configuration.isPressed ? 0.21 : 0.11) : 0.055),
                        in: RoundedRectangle(cornerRadius: compact ? 14 : 9))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.66)
    }
}

struct RemoveButton: View {
    let label: String
    let action: () -> Void

    init(_ label: String, action: @escaping () -> Void) {
        self.label = label
        self.action = action
    }

    var body: some View {
        Button(role: .destructive, action: action) {
            Image(systemName: "trash").font(.system(size: 13, weight: .medium))
        }
        .buttonStyle(RemovalStyle(compact: true))
        .help(label + "…")
        .accessibilityLabel(label)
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
        case .facts: "brain.head.profile"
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

struct ModelFeatures: View {
    let vision: Bool
    let thinking: Bool
    let tools: Bool

    init(_ model: ModelFile, installed: Bool, capabilities: ModelCapabilities?) {
        if installed {
            vision = capabilities?.vision == true
            thinking = (capabilities?.thinking ?? .none) != .none
        } else {
            vision = model.projector != nil
            thinking = ModelFile.featured.contains {
                $0.id == model.id && [.lfm3, .gemma4, .qwen3, .qwen35].contains($0.family)
            }
        }
        tools = false
    }

    init(_ profile: RemoteProfile) {
        vision = profile.vision
        thinking = profile.thinkingSupport != .none
        tools = profile.tools
    }

    var body: some View {
        if vision || thinking || tools {
            HStack(spacing: 5) {
                if vision { badge("Зрение", "eye", .accentForeground) }
                if thinking { badge("Рассуждения", "brain.head.profile", .reasoningForeground) }
                if tools { badge("Инструменты", "wrench.and.screwdriver", .toolsForeground) }
            }.fixedSize()
        }
    }

    private func badge(_ title: String, _ symbol: String, _ tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 24, height: 24)
            .background(tint.opacity(0.13), in: Circle())
            .help(title).accessibilityLabel(title)
    }
}

struct CPUThreadPicker: View {
    @ObservedObject var chat: ChatSession
    let model: ModelFile

    var selection: Binding<Int> {
        Binding(get: { Int(chat.computeSettings(for: model).threads) },
                set: { chat.setCPUThreads($0, for: model) })
    }

    var body: some View {
        Picker("Потоки CPU", selection: selection) {
            ForEach(1...DesktopCompute.maximum, id: \.self) { count in
                Text("\(count)").tag(count)
            }
        }
    }
}

struct ComputeModePicker: View {
    @ObservedObject var chat: ChatSession
    let model: ModelFile

    var body: some View {
        Picker("Вычисления", selection: Binding(
            get: { chat.computeMode(for: model) },
            set: { chat.setComputeMode($0, for: model) }
        )) {
            ForEach(chat.computeModes(for: model), id: \.self) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .disabled(chat.localGenerationActive)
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
                    if let model = models.current {
                        Divider()
                        let mode = chat.computeMode(for: model)
                        Menu("Вычисления · \(mode.rawValue)") {
                            ComputeModePicker(chat: chat, model: model).pickerStyle(.inline)
                        }.disabled(chat.localGenerationActive)
                        if mode.usesCPUThreads {
                            Menu("Потоки CPU · \(chat.computeSettings(for: model).threads)") {
                                CPUThreadPicker(chat: chat, model: model).pickerStyle(.inline)
                            }
                        }
                    }
                }
            }
            if !models.providers.isEmpty {
                Section("Облако") {
                    ForEach(models.providers) { provider in
                        Menu {
                            if provider.chatModels.isEmpty {
                                Text("Список моделей пуст")
                            } else {
                                ForEach(provider.chatModels, id: \.model) { profile in
                                    let selected = models.isRemote && models.activeProviderID == provider.id
                                        && models.remoteProfile.model == profile.model
                                    Button {
                                        do { try models.selectRemote(profile, providerID: provider.id) }
                                        catch { chat.error = error.localizedDescription }
                                    } label: {
                                        Label(profile.displayName, systemImage: selected ? "checkmark" : "cloud")
                                    }
                                }
                            }
                        } label: {
                            Label(provider.name, systemImage: models.isRemote && models.activeProviderID == provider.id ? "checkmark" : "cloud")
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
                if models.hasSelection {
                    Image(systemName: models.isRemote ? "cloud" : "macbook").foregroundStyle(Color.accentForeground)
                }
                Text(models.compactName)
                    .font(.system(size: quick ? 13 : 15, weight: .semibold))
                    .truncationMode(.middle).lineLimit(1)
                if models.checkingModel {
                    ProgressView().controlSize(.mini)
                }
            }.contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .tint(.accentForeground)
        .menuIndicator(.visible)
        .fixedSize(horizontal: false, vertical: true)
        .help(models.activeName)
        .accessibilityLabel("Модель")
        .accessibilityValue(models.activeName)
    }
}
