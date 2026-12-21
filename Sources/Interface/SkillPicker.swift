import SwiftUI

struct SkillPicker: View {
    @EnvironmentObject private var app: ApplicationController
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var chat: ChatSession
    @ObservedObject var skills: SkillLibrary
    @ObservedObject var hub: ToolHub
    @State private var query = ""

    var body: some View {
        let options = skills.enabledSkills.filter {
            query.isEmpty || $0.title.localizedStandardContains(query) || $0.summary.localizedStandardContains(query)
        }
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Найти навык", text: $query).textFieldStyle(.plain)
                if !query.isEmpty { RoundButton("xmark.circle.fill", "Очистить", diameter: 20) { query = "" } }
                Text("\(options.count)").foregroundStyle(.secondary).monospacedDigit()
            }.padding(13).frame(height: 44)
            Divider()
            if options.isEmpty {
                ContentUnavailableView(skills.enabledSkills.isEmpty && !skills.skills.isEmpty
                                       ? "Все навыки отключены" : "Нет подходящих навыков", systemImage: "square.grid.2x2")
                    .frame(height: 146)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(options) { skill in
                            let available = chat.isSkillAvailable(skill.id)
                            HStack(spacing: 4) {
                                Button {
                                    chat.selectedSkill = skill.id
                                    chat.selectedGroup = nil
                                    dismiss()
                                    app.workspace.focus += 1
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: skill.icon).font(.system(size: 16)).frame(width: 20)
                                            .foregroundStyle(Color.accentForeground)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(skill.title).fontWeight(.medium)
                                            Text(available ? skill.summary : "Требуется доступ к серверу MCP")
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                        if chat.selectedSkill == skill.id { Image(systemName: "checkmark") }
                                    }
                                    .padding(.horizontal, 7).frame(height: 55).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).disabled(!available)
                                .help("Выбрать для следующего сообщения")
                                if skills.canOpenCard(skill.id) {
                                    RoundButton("arrow.up.right.square", "Открыть без запроса") {
                                        dismiss()
                                        app.openCard(skill.id)
                                    }
                                } else if !available {
                                    RoundButton("lock", "Разрешения MCP") { dismiss(); app.openSettings(.mcp) }
                                }
                            }.padding(.trailing, 4)
                        }
                    }.padding(6)
                }.frame(height: min(358, CGFloat(options.count * 56 + 12)))
            }
            Divider()
            HStack {
                Button("Настроить навыки…") { dismiss(); app.openSettings(.skills) }
                    .buttonStyle(AccentLinkStyle())
                Spacer()
                if !skills.skills.isEmpty {
                    SkillSwitch(skills: skills)
                }
            }.padding(12)
            SkillGroupSwitches(skills: skills)
                .padding(.horizontal, 12).padding(.bottom, 12)
        }.frame(width: 348)
    }
}
