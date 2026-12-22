import SwiftUI

struct Transcript: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var chat: ChatSession
    let quick: Bool
    @State private var follow = true
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var nearEnd = true
    @State private var scrolling = false
    @Namespace private var end

    var body: some View {
        if quick {
            quickHistory
        } else {
            mainHistory
        }
    }

    private func row(_ item: ChatItem) -> some View {
        MessageRow(item: item, responding: chat.busy && chat.approval == nil && chat.items.last?.id == item.id,
                   awaitingApproval: chat.approval != nil && chat.items.last?.id == item.id, quick: quick)
            .frame(maxWidth: 706, alignment: item.user ? .trailing : .leading)
            .frame(maxWidth: .infinity)
    }

    private var quickHistory: some View {
        ScrollViewReader { reader in
            ScrollView {
                // Panel height must come from measured rows, never a lazy estimate
                // that changes when a long reply or a tool trace enters the viewport.
                VStack(alignment: .leading, spacing: 13) {
                    let items = chat.items
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index == 0 || item.createdAt.timeIntervalSince(items[index - 1].createdAt) > 1800 {
                            Text(item.createdAt, format: .dateTime.day().month().hour().minute())
                                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                        }
                        row(item)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 8)
                .id(end)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    app.fitTranscript(height)
                }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .onScrollPhaseChange { _, phase in
                scrolling = phase == .tracking || phase == .interacting || phase == .decelerating
                if scrolling { follow = false }
                if phase == .idle { follow = nearEnd }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY <= 1
            } action: { _, atEnd in
                nearEnd = atEnd
                if atEnd && !scrolling { follow = true }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, _ in
                if chat.busy && follow && !scrolling { reader.scrollTo(end, anchor: .bottom) }
            }
            .onChange(of: chat.items.count) { _, _ in
                follow = true
                reader.scrollTo(end, anchor: .bottom)
            }
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 8)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 8)
                }
            }
            .overlay(alignment: .bottom) {
                jumpButton { reader.scrollTo(end, anchor: .bottom) }
            }
        }
    }

    private var mainHistory: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 23) {
                ForEach(chat.items) { row($0) }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 18)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.top, for: .alignment)
        .onScrollGeometryChange(for: Bool.self) { g in
            g.contentSize.height - g.visibleRect.maxY < 48
        } action: { _, close in
            nearEnd = close
            if close { follow = true }
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting || phase == .decelerating { follow = false }
            if phase == .idle { follow = nearEnd }
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, _ in
            guard follow, chat.busy else { return }
            position.scrollTo(edge: .bottom)
        }
        .onChange(of: chat.items.count, initial: true) { _, _ in
            follow = true
            position.scrollTo(edge: .bottom)
        }
        .overlay(alignment: .bottom) {
            jumpButton { position.scrollTo(edge: .bottom) }
        }
    }

    @ViewBuilder private func jumpButton(_ scroll: @escaping () -> Void) -> some View {
        if !nearEnd && !follow {
            Button { follow = true; scroll() } label: {
                Image(systemName: "arrow.down").frame(width: 29, height: 29)
            }
            .buttonStyle(.plain)
            .background(quick ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.regularMaterial),
                        in: Circle())
            .overlay(Circle().strokeBorder(.primary.opacity(quick ? 0.14 : 0)).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.13), radius: 4)
            .help("К последнему ответу")
            .padding(.bottom, 6)
        }
    }
}

private struct MessageRow: View {
    @EnvironmentObject private var app: ApplicationController
    let item: ChatItem
    let responding: Bool
    let awaitingApproval: Bool
    let quick: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: item.user ? .trailing : .leading, spacing: 9) {
            if item.user {
                ForEach(item.attachments) { file in
                    if let data = file.jpeg, let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().scaledToFit()
                            .frame(maxWidth: 200, maxHeight: 140).clipShape(RoundedRectangle(cornerRadius: 14))
                            .accessibilityLabel(file.name)
                    } else {
                        Label(file.name, systemImage: "doc.text").font(.callout).lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: item.text)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .font(.system(size: quick ? 14 : 15)).lineSpacing(2)
                    .padding(.horizontal, 15).padding(.vertical, 10)
                    .background(Color.accentColor.opacity(quick ? 0.21 : 0.105), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .contextMenu { Button("Скопировать", action: copy) }
                    .padding(.leading, quick ? 14 : 70)
            } else {
                if item.isReasoning || !item.reasoning.isEmpty {
                    ReasoningPanel(text: item.reasoning, duration: item.reasoningDuration, running: item.isReasoning)
                }
                let activities = item.activities.dropLast(awaitingApproval ? 1 : 0)
                if !activities.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        if activities.count > 1 {
                            Label("Ход работы", systemImage: "list.number")
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        ForEach(activities) { activity in ToolTrace(activity: activity) }
                    }
                    .padding(.horizontal, 11).padding(.vertical, 8)
                    .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                }
                if !item.text.isEmpty {
                    Group {
                        if responding {
                            Text(verbatim: item.text).textSelection(.enabled)
                                .font(.system(size: quick ? 14 : 15)).lineSpacing(3)
                        } else {
                            AnswerText(text: item.text, quick: quick)
                                .tint(.accentForeground)
                        }
                    }
                    .padding(.horizontal, quick ? 13 : 0)
                    .padding(.vertical, quick ? 10 : 0)
                    .background(.primary.opacity(quick ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .padding(.trailing, quick ? 12 : 0)
                }
                ForEach(item.artifacts) { card in
                    if quick {
                        Button { app.present(card) } label: {
                            Label(card.title, systemImage: "arrow.up.right.square")
                        }
                    } else { ArtifactCard(card: card, expanded: false) }
                }
                if !item.sources.isEmpty || !item.references.isEmpty {
                    DisclosureGroup("Источники") {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(item.sources) { source in
                                if ["https", "http"].contains(source.url.scheme?.lowercased()) {
                                    Link(source.title, destination: source.url).help(source.url.absoluteString)
                                        .tint(.accentForeground)
                                }
                            }
                            ForEach(item.references) { reference in
                                DisclosureGroup(reference.title + " · " + reference.archive) {
                                    Text(reference.text).textSelection(.enabled)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.callout)
                }
                if responding && !item.isReasoning && !awaitingApproval &&
                    !activities.contains(where: { !$0.failed && $0.result.isEmpty }) &&
                    ((item.text.isEmpty && item.artifacts.isEmpty) || item.status != nil) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(item.status ?? "Готовлю ответ…").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let problem = item.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !awaitingApproval && (item.decode?.rate != nil || (!responding && !item.text.isEmpty)) {
                    HStack(spacing: 8) {
                        if !responding && !item.text.isEmpty {
                            RoundButton(copied ? "checkmark" : "doc.on.doc", copied ? "Скопировано" : "Скопировать ответ",
                                        diameter: 24, action: copy)
                        }
                        if let rate = item.decode?.rate {
                            Text("\(rate.formatted(.number.precision(.fractionLength(1)))) ток/с")
                                .font(.caption.monospacedDigit())
                                .help("Средняя скорость генерации без загрузки модели, чтения запроса и ожидания инструментов")
                        }
                    }.foregroundStyle(.secondary)
                }
            }
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

private struct ReasoningPanel: View {
    let text: String
    let duration: TimeInterval?
    let running: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 7) {
                    if running {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "sparkle.magnifyingglass").foregroundStyle(Color.reasoningForeground)
                    }
                    Text(running ? "Размышляю" : "Ход рассуждения").font(.callout.weight(.semibold))
                    if !running, let elapsed {
                        Text(elapsed).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 11).frame(height: 30)
                .background(.indigo.opacity(0.09), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(text.isEmpty)
            .accessibilityValue(expanded ? "Развёрнуто" : "Свёрнуто")
            .accessibilityIdentifier("ReasoningPanel")
            if expanded && !text.isEmpty {
                Text(verbatim: text).font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 11).padding(.bottom, 5)
            } else if running && !text.isEmpty {
                Text(verbatim: String(text.suffix(160)).replacingOccurrences(of: "\n", with: " "))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
        }
    }

    private var elapsed: String? {
        guard let duration, duration.isFinite, duration >= 0 else { return nil }
        if duration < 1 { return "< 1 с" }
        let seconds = Int(min(duration, 86_400).rounded())
        return seconds < 60 ? "\(seconds) с" : "\(seconds / 60) мин \(seconds % 60) с"
    }
}

private struct AnswerText: View {
    let text: String
    let quick: Bool

    var body: some View {
        let sections = text.components(separatedBy: "```")
        VStack(alignment: .leading, spacing: 8) {
            ForEach(sections.indices, id: \.self) { i in
                let block = sections[i].trimmingCharacters(in: .newlines)
                if i.isMultiple(of: 2), !block.isEmpty {
                    let parsed = try? AttributedString(markdown: block, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                    Text(parsed ?? AttributedString(block)).font(.system(size: quick ? 14 : 15)).lineSpacing(3)
                } else if !i.isMultiple(of: 2) {
                    ScrollView(.horizontal) {
                        Text(verbatim: block).font(.system(size: 13, design: .monospaced)).padding(12)
                    }.background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            ["https", "http"].contains(url.scheme?.lowercased()) ? .systemAction : .discarded
        })
    }
}

private struct ToolTrace: View {
    let activity: ToolActivity

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                if !activity.detail.isEmpty { Text(activity.detail) }
                if !activity.result.isEmpty {
                    ScrollView {
                        Text(verbatim: activity.result).font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 176)
                }
            }.textSelection(.enabled).padding(.top, 5)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: activity.failed ? "exclamationmark.circle" :
                    (activity.result.isEmpty ? "ellipsis.circle" : "checkmark.circle"))
                Text(activity.name).lineLimit(1)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
    }
}
