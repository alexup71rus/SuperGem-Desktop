import SwiftUI

struct Transcript: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var chat: ChatSession
    let quick: Bool
    @State private var follow = true
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var nearEnd = true

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: quick ? 17 : 23) {
                ForEach(chat.items) { item in
                    MessageRow(item: item, responding: chat.busy && chat.approval == nil && chat.items.last?.id == item.id,
                               awaitingApproval: chat.approval != nil && chat.items.last?.id == item.id, quick: quick)
                        .frame(maxWidth: 706, alignment: item.user ? .trailing : .leading)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, quick ? 7 : 28)
            .padding(.vertical, quick ? 8 : 18)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if quick { app.fitTranscript(height) }
            }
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
            if !nearEnd && !follow {
                Button { follow = true; position.scrollTo(edge: .bottom) } label: {
                    Image(systemName: "arrow.down").frame(width: 29, height: 29)
                }
                .buttonStyle(.plain)
                .background(.regularMaterial, in: Circle()).shadow(color: .black.opacity(0.13), radius: 4)
                .help("К последнему ответу")
                .padding(.bottom, 6)
            }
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
                    .background(Color.accentColor.opacity(0.105), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .contextMenu { Button("Скопировать", action: copy) }
                    .padding(.leading, quick ? 14 : 70)
            } else {
                if !item.reasoning.isEmpty {
                    DisclosureGroup(item.isReasoning ? "Размышляю…" : "Рассуждения") {
                        Text(verbatim: item.reasoning).font(.callout).foregroundStyle(.secondary)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.callout)
                }
                ForEach(item.activities.dropLast(awaitingApproval ? 1 : 0)) { activity in
                    ToolTrace(activity: activity)
                }
                if !item.text.isEmpty {
                    if responding {
                        Text(verbatim: item.text).textSelection(.enabled)
                            .font(.system(size: quick ? 14 : 15)).lineSpacing(3)
                    } else {
                        AnswerText(text: item.text, quick: quick)
                    }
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
                if responding && (item.text.isEmpty || item.status != nil) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(item.status ?? "Готовлю ответ…").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let problem = item.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !responding && !item.text.isEmpty {
                    RoundButton(copied ? "checkmark" : "doc.on.doc", copied ? "Скопировано" : "Скопировать ответ",
                                diameter: 24, action: copy).foregroundStyle(.secondary)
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
