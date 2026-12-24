import SwiftUI
import UniformTypeIdentifiers

enum PreferencesPage: String, CaseIterable, Identifiable {
    case models = "Модели"
    case server = "Локальный сервер"
    case generation = "Генерация"
    case skills = "Навыки"
    case mcp = "Серверы MCP"
    case tools = "Инструменты"
    case facts = "Память"
    case documents = "Документы"
    case kiwix = "Знания"
    case about = "О программе"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .models: "cpu"
        case .server: "server.rack"
        case .generation: "slider.horizontal.3"
        case .skills: "square.stack.3d.up"
        case .mcp: "cable.connector"
        case .tools: "wrench.and.screwdriver"
        case .facts: "brain.head.profile"
        case .documents: "folder"
        case .kiwix: "books.vertical"
        case .about: "info.circle"
        }
    }
}

struct DesktopPreferences: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace

    var body: some View {
        NavigationSplitView {
            List(selection: $app.preferences) {
                ForEach(PreferencesPage.allCases) { page in
                    Label {
                        Text(page.rawValue).foregroundStyle(Color(nsColor: .labelColor))
                    } icon: {
                        Image(systemName: page.icon).foregroundStyle(Color.accentForeground)
                    }
                    .padding(.vertical, 4)
                    .tag(page)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 186, ideal: 204, max: 258)
            .navigationTitle("Настройки")
        } detail: {
            VStack(spacing: 0) {
                if workspace.generating && app.preferences == .models {
                    Text("Менять модели можно после завершения ответа.").foregroundStyle(.secondary).padding(.top, 8)
                }
                Group {
                    switch app.preferences {
                    case .models:
                        DesktopModelsSettings(catalog: workspace.models).disabled(workspace.generating)
                    case .server:
                        LocalServerSettings(server: app.localServer, catalog: workspace.models)
                    case .generation:
                        GenerationPreferences(chat: workspace.chat, models: workspace.models)
                    case .skills: DesktopSkillsSettings(skills: workspace.skills)
                    case .mcp: DesktopMCPSettings(mcp: workspace.hub.mcp, hub: workspace.hub)
                    case .tools: ToolsPreferences(chat: workspace.chat, hub: workspace.hub)
                    case .facts: FactsPreferences(hub: workspace.hub)
                    case .documents: SourcesPreferences(hub: workspace.hub, sources: workspace.hub.documents)
                    case .kiwix: KnowledgePreferences(hub: workspace.hub, store: workspace.hub.kiwix)
                    case .about: AboutPreferences()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(app.preferences)
            }
            .navigationTitle(app.preferences.rawValue)
        }
        .navigationSplitViewStyle(.balanced)
        .tint(.accentForeground)
    }
}

private struct GenerationPreferences: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var models: ModelCatalog
    @State private var adapterImport = false
    @State private var busy = false
    @State private var info: String?
    @State private var removal: ModelStudioAdapter?
    @State private var released = false

    var body: some View {
        Form {
            Section {
                Picker("Окно контекста", selection: $chat.settings.contextLimit) {
                    ForEach(GenerationSettings.windows, id: \.self) { limit in
                        Text("\(limit) токенов").tag(limit)
                    }
                }
                Toggle("Сжимать длинные диалоги", isOn: $chat.settings.autoCompact)
                switch chat.capabilities.thinking {
                case .toggle: Toggle("Рассуждения", isOn: $chat.settings.thinking)
                case .always: LabeledContent("Рассуждения", value: "Всегда")
                case .effort:
                    Picker("Рассуждения", selection: $chat.settings.effort) {
                        ForEach(models.remoteProfile.reasoningLevels, id: \.self) { Text($0.title).tag($0) }
                    }
                default: EmptyView()
                }
                if chat.supportsTemperature {
                    Toggle("Задать температуру", isOn: Binding(get: { chat.settings.temperature != nil }, set: {
                        chat.settings.temperature = $0 ? chat.capabilities.defaultTemperature ?? 0.7 : nil
                    }))
                    if let temperature = chat.settings.temperature {
                        HStack {
                            Slider(value: Binding(get: { chat.settings.temperature ?? temperature }, set: { chat.settings.temperature = $0 }),
                                   in: 0...2, step: 0.05)
                            Text(temperature.formatted(.number.precision(.fractionLength(2)))).monospacedDigit()
                        }
                    }
                }
                if !chat.capabilities.details.isEmpty {
                    Text(chat.capabilities.details).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } header: {
                Text(models.activeName)
            } footer: {
                if models.hasSelection {
                    Text("Параметры ответа сохраняются отдельно для каждой модели.")
                }
            }
            .disabled(!models.hasSelection)
            if let model = models.current {
                let mode = chat.computeMode(for: model)
                Section {
                    ComputeModePicker(chat: chat, model: model)
                    if mode.usesCPUThreads {
                        CPUThreadPicker(chat: chat, model: model)
                    }
                    HStack {
                        Button("Выгрузить модель") {
                            Task {
                                await chat.engine.unload()
                                released = true
                            }
                        }.disabled(chat.busy)
                        if released { Text("Выгружена").foregroundStyle(.secondary) }
                    }
                } header: {
                    Text("Локальная генерация")
                } footer: {
                    if mode == .hybrid {
                        Text("CPU обрабатывает экспертов, GPU ускоряет остальные слои. macOS может освобождать память, занятую весами экспертов.")
                    } else if mode == .cpu {
                        Text("Число потоков сохраняется для этой модели и меняется со следующего запроса.")
                    } else {
                        Text("Веса загружаются при первом запросе.")
                    }
                }
                if models.current?.family.supportsStudioAdapter == true {
                    adapterControls
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: models.selectionID) { _, _ in released = false; info = nil }
        .onChange(of: chat.busy) { _, _ in released = false }
        .fileImporter(isPresented: $adapterImport, allowedContentTypes: [.item], allowsMultipleSelection: true) { response in
            busy = true
            Task {
                defer { busy = false }
                do { info = try await chat.importAdapter(response.get()) }
                catch { info = error.localizedDescription }
            }
        }
        .alert("Удалить адаптер с Mac?", isPresented: .init(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { adapter in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do { try chat.removeStudioAdapter(adapter); info = nil }
                catch { info = error.localizedDescription }
            }
        } message: { adapter in Text(adapter.title) }
    }

    private var adapterControls: some View {
        Section("Адаптеры LoRA") {
            if !chat.studioAdapters.isEmpty {
                Picker("Адаптер", selection: Binding(get: { chat.selectedStudioAdapter?.id }, set: chat.selectStudioAdapter)) {
                    Text("Без адаптера").tag(nil as String?)
                    ForEach(chat.studioAdapters) { Text($0.title).tag(Optional($0.id)) }
                }
                if let adapter = chat.selectedStudioAdapter {
                    let strength = Binding(get: { chat.studioAdapterStrength(adapter.id) },
                                           set: { chat.updateStudioAdapter(adapter.id, strength: $0) })
                    HStack {
                        Text("Влияние")
                        Slider(value: strength, in: 0...2, step: 0.05)
                        Text(strength.wrappedValue.formatted(.number.precision(.fractionLength(2)))).monospacedDigit()
                    }
                    Button("Удалить «\(adapter.title)»…", role: .destructive) { removal = adapter }
                }
            }
            HStack {
                Button("Импортировать LoRA…") { adapterImport = true }
                if busy { ProgressView().controlSize(.small) }
            }
            if let info { Text(info).font(.callout).foregroundStyle(.secondary) }
        }.disabled(chat.studioAdapterControlsDisabled || busy)
    }
}

private struct AboutPreferences: View {
    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Prism(size: 52)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SuperGem Desktop").font(.headline)
                        Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Сборка для разработки")
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Нажмите на кристалл в строке меню для быстрого чата. Правая кнопка открывает меню приложения. Для новой строки нажмите Shift + Return.")
                Button("Показать данные в Finder") { NSWorkspace.shared.open(DesktopPaths.root) }
                if let url = Bundle.main.url(forResource: "Licenses", withExtension: nil) {
                    Button("Лицензии компонентов") { NSWorkspace.shared.open(url) }
                }
            }
        }.formStyle(.grouped)
    }
}
