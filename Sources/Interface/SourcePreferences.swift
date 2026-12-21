import SwiftUI
import UniformTypeIdentifiers

struct SourcesPreferences: View {
    @ObservedObject var hub: ToolHub
    @ObservedObject var sources: DocumentSources
    @State private var choosing = false
    @State private var kind = DocumentSource.Kind.file
    @State private var problem: String?
    @State private var adding = false

    var body: some View {
        Form {
            Section {
                Toggle("Чтение документов", isOn: $hub.libraryEnabled)
            } footer: {
                Text("SuperGem ищет и читает файлы только в подключённых источниках. Отключение источника сохраняет файлы на диске.")
            }
            Section("Источники") {
                ForEach(sources.sources) { source in
                    HStack {
                        Toggle(isOn: Binding(get: { source.enabled }, set: {
                            do { try sources.setEnabled($0, id: source.id) }
                            catch { problem = error.localizedDescription }
                        })) {
                            Label {
                                Text(source.isLocal ? "Папка SuperGem" : source.name)
                                    .lineLimit(1).truncationMode(.middle)
                            } icon: {
                                Image(systemName: source.kind == .folder ? "folder" : "doc.text")
                                    .foregroundStyle(Color.accentForeground)
                            }
                        }.toggleStyle(.checkbox)
                        if sources.unavailable.contains(source.id) {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help("Источник недоступен")
                        }
                        Spacer()
                        if source.isLocal {
                            Button("Показать в Finder") {
                                do {
                                    try ReadOnlyLibrary.createDefault()
                                    NSWorkspace.shared.open(ReadOnlyLibrary.defaultURL)
                                } catch { problem = error.localizedDescription }
                            }
                        } else {
                            RoundButton("minus.circle", "Отключить источник") {
                                do { try sources.remove(source.id) } catch { problem = error.localizedDescription }
                            }
                        }
                    }
                }
                HStack {
                    Button("Добавить папку…") { kind = .folder; choosing = true }
                    Button("Добавить файлы…") { kind = .file; choosing = true }
                    if adding { ProgressView().controlSize(.small) }
                }.disabled(adding)
                if let problem { Text(problem).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .task { await sources.refresh() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: kind == .folder ? [.folder] : [.data],
                      allowsMultipleSelection: true) { response in
            adding = true
            problem = nil
            Task {
                defer { adding = false }
                do { try await sources.add(response.get(), kind: kind) }
                catch { problem = error.localizedDescription }
            }
        }
    }
}

struct KnowledgePreferences: View {
    @ObservedObject var hub: ToolHub
    @ObservedObject var store: KiwixStore
    @State private var choosing = false
    @State private var browsing = false
    @State private var deleting: KiwixArchive?

    var body: some View {
        Form {
            Section {
                Toggle("Поиск по архивам Kiwix", isOn: $hub.kiwixEnabled)
            } footer: {
                Text("Добавьте энциклопедию или другой архив ZIM, чтобы искать информацию без интернета. При импорте SuperGem создаст свою копию.")
            }
            Section("Архивы на Mac") {
                ForEach(store.archives) { archive in
                    HStack {
                        Toggle(isOn: Binding(get: { archive.enabled }, set: { store.setEnabled($0, for: archive.id) })) {
                            VStack(alignment: .leading) {
                                Text(archive.source)
                                Text(ModelFile.format(archive.size)).foregroundStyle(.secondary).font(.caption)
                            }
                        }.toggleStyle(.checkbox)
                        Spacer()
                        RemoveButton("Удалить архив") { deleting = archive }
                    }
                }
                if store.busy {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(store.currentTitle)
                        ProgressView(value: store.progress) { Text(store.status).foregroundStyle(.secondary) }
                        if let note = store.transferNote { Text(note).font(.caption) }
                        HStack {
                            if store.canPause { Button("Пауза") { store.pause() } }
                            if store.canContinue { Button("Продолжить") { store.continueDownload() } }
                            if store.canCancel { Button("Отменить") { store.cancel() } }
                        }
                    }
                }
                if let error = store.error { Text(error).foregroundStyle(.red) }
                HStack {
                    Button("Импорт ZIM…") { choosing = true }
                    Button("Каталог Kiwix…") { browsing = true }
                }.disabled(store.busy)
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [UTType(filenameExtension: "zim") ?? .data]) { result in
            do { store.importArchive(try result.get()) }
            catch { store.error = error.localizedDescription }
        }
        .sheet(isPresented: $browsing) { ArchiveBrowser(store: store) }
        .alert("Удалить копию с Mac?", isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { archive in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { store.remove(archive) }
        } message: { archive in Text(archive.source) }
    }
}

private struct ArchiveBrowser: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: KiwixStore
    @State private var language = "rus"
    @State private var search = ""
    @State private var submitted = ""
    @State private var start = 0
    @State private var page: KiwixPage?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Каталог Kiwix").font(.title2.bold())
                Spacer()
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                TextField("Название или тема", text: $search)
                    .onSubmit { submitted = search; start = 0 }
                Picker("Язык", selection: $language) {
                    Text("Русский").tag("rus")
                    Text("Английский").tag("eng")
                    Text("Все языки").tag("")
                }.labelsHidden().frame(width: 142).onChange(of: language) { _, _ in start = 0 }
                Button("Найти") { submitted = search; start = 0 }
            }
            if let page {
                if page.books.isEmpty {
                    ContentUnavailableView("Архивы не найдены", systemImage: "books.vertical")
                } else {
                    List(page.books.sorted { $0.priority < $1.priority }) { book in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(book.label).fontWeight(.medium)
                                Text(book.issue + " · " + ModelFile.format(book.size))
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(book.summary).lineLimit(2).font(.caption)
                            }
                            Spacer()
                            if store.archives.contains(where: { $0.book?.id == book.id }) {
                                Image(systemName: "checkmark")
                            } else {
                                Button("Скачать") { store.download(book); dismiss() }.buttonStyle(.bordered)
                            }
                        }.padding(.vertical, 6)
                    }.listStyle(.bordered)
                    HStack {
                        if start > 0 { Button("Назад") { start = max(start - 500, 0) } }
                        Spacer()
                        Text("Всего \(page.total)").foregroundStyle(.secondary)
                        if page.next > start && page.next < page.total { Button("Дальше") { start = page.next } }
                    }
                }
            } else if let problem {
                Text(problem).frame(maxHeight: .infinity)
            } else { ProgressView().frame(maxHeight: .infinity) }
        }
        .padding(22).frame(width: 580, height: 465)
        .task(id: "\(language).\(start).\(submitted)") {
            problem = nil
            page = nil
            do {
                let found = try await KiwixCatalog.page(language: language, query: submitted, start: start)
                try Task.checkCancellation()
                page = found
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
