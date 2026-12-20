import SwiftUI

struct DesktopSkillEditor: View {
    @ObservedObject var skills: SkillLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SkillDraft
    @State private var problem: String?
    @State private var confirmDiscard = false
    @State private var confirmDelete = false
    @State private var showTools = false

    private let original: SkillDraft
    private let onSave: ((String) -> Void)?

    init(skills: SkillLibrary, draft: SkillDraft, onSave: ((String) -> Void)? = nil) {
        self.skills = skills
        self.original = draft
        self.onSave = onSave
        _draft = State(initialValue: draft)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(original.skillID == nil ? "Новый навык" : "Редактирование навыка")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 8)
            Form {
                Section("В каталоге") {
                    TextField("Название", text: $draft.title, prompt: Text("Разбор покупки"))
                    TextField("Описание", text: $draft.summary, prompt: Text("Когда использовать навык"), axis: .vertical)
                        .lineLimit(1...3)
                }

                Section("Инструкции") {
                    TextEditor(text: $draft.instructions)
                        .font(.body)
                        .padding(3)
                        .frame(minHeight: 128)
                        .accessibilityLabel("Инструкции навыка")
                }

                Section("Инструменты") {
                    Picker("Карточка", selection: $draft.cardSkillID) {
                        Text("Без карточки").tag(nil as String?)
                        ForEach(skills.reusableCards) { card in
                            Text(skills.isEnabled(card.id) ? card.title : "\(card.title) · выключена")
                                .tag(Optional(card.id))
                        }
                        if let id = draft.cardSkillID, !skills.reusableCards.contains(where: { $0.id == id }) {
                            Text("\(id) · недоступна").tag(Optional(id))
                        }
                    }
                    DisclosureGroup("Источники и инструменты", isExpanded: $showTools) {
                        ForEach(choices) { choice in
                            Toggle(isOn: Binding(
                                get: { !selectedToolNames.isDisjoint(with: choice.tools) },
                                set: { update(choice, enabled: $0) }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(choice.title)
                                    if let note = choice.note {
                                        Text(note).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let validation = draft.validationMessage, draft != original {
                    Text(validation).font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    if draft.skillID != nil {
                        Button("Удалить…", role: .destructive) { confirmDelete = true }
                    }
                    Spacer()
                    Button("Отмена", role: .cancel) {
                        if draft == original { dismiss() }
                        else { confirmDiscard = true }
                    }
                    .keyboardShortcut(.cancelAction)
                    Button("Сохранить") {
                        do {
                            let id = try skills.save(draft)
                            onSave?(id)
                            dismiss()
                        } catch {
                            problem = error.localizedDescription
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.validationMessage != nil)
                }
            }
            .padding(16)
        }
        .frame(width: 560, height: 535)
        .interactiveDismissDisabled(draft != original)
        .alert("Не удалось сохранить изменение", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        )) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .alert("Удалить навык «\(original.title)»?", isPresented: $confirmDelete) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do {
                    try skills.delete(original)
                    dismiss()
                } catch {
                    problem = error.localizedDescription
                }
            }
        }
        .alert("Закрыть черновик?", isPresented: $confirmDiscard) {
            Button("Продолжить редактирование", role: .cancel) {}
            Button("Закрыть", role: .destructive) { dismiss() }
        } message: {
            Text("Несохранённые изменения будут потеряны.")
        }
    }

    private struct ToolChoice: Identifiable {
        let id: String
        let title: String
        let tools: [String]
        var note: String?
    }

    private var selectedToolNames: Set<String> {
        Set(draft.uses).union(draft.source?.toolNames ?? [])
    }

    private var choices: [ToolChoice] {
        let groups = ToolGroup.allCases.map {
            ToolChoice(id: "group:\($0.rawValue)", title: $0.rawValue, tools: $0.toolNames)
        }
        let native = skills.skills.compactMap { skill -> ToolChoice? in
            let names = skill.tools.filter {
                $0.native && NativeSkillTools.definitions[$0.name]?.owner == skill.id
            }.map(\.name)
            guard !names.isEmpty else { return nil }
            return ToolChoice(id: "skill:\(skill.id)", title: skill.title, tools: names,
                              note: skills.isEnabled(skill.id) ? nil : "Навык выключен")
        }
        let knownNames = (groups + native).flatMap(\.tools)
        let originalNames = Set(original.uses).union(original.source?.toolNames ?? [])
        let unavailable = selectedToolNames.union(originalNames).subtracting(knownNames).sorted().map {
            ToolChoice(id: "tool:\($0)", title: $0, tools: [$0], note: "Инструмент недоступен")
        }
        return groups + native + unavailable
    }

    private func update(_ choice: ToolChoice, enabled: Bool) {
        if enabled {
            draft.uses += choice.tools.filter { !draft.uses.contains($0) }
        } else {
            draft.uses.removeAll { choice.tools.contains($0) }
            if let source = draft.source, !Set(source.toolNames).isDisjoint(with: choice.tools) {
                draft.uses += source.toolNames.filter { !choice.tools.contains($0) && !draft.uses.contains($0) }
                draft.source = nil
            }
        }
    }
}
