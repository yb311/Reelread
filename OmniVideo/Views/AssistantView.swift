import SwiftUI

struct AssistantView: View {
    @Bindable var assistant: Assistant
    let items: [MediaItem]
    /// The video's id (nil for the open one) and the time.
    let onSeek: (String?, Double) -> Void
    @Environment(Library.self) private var library

    private var isLibrary: Bool { assistant.scope == Assistant.libraryScope }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isLibrary ? L("依据 %d 个视频回答", items.count) : L("依据这个视频回答")).font(.system(size: 12)).foregroundStyle(Theme.muted)
                Spacer()
                if !assistant.messages.isEmpty { Button(L("清空对话")) { assistant.clear() }.buttonStyle(.smallQuiet) }
            }
            .padding(.leading, 18).padding(.trailing, 12).frame(height: 30)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if assistant.messages.isEmpty { suggestions }
                        ForEach(assistant.messages) { message($0).id($0.id) }
                        if assistant.isAnswering {
                            HStack(spacing: 7) { ProgressView().controlSize(.mini); Text(L("正在查找答案…")).font(.system(size: 12.5)).foregroundStyle(Theme.muted) }.id("busy")
                        }
                        if let error = assistant.error {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(error).font(.system(size: 13)).foregroundStyle(Theme.bad)
                                if assistant.messages.last?.fromUser == true { Button(L("重试")) { assistant.retry(about: items) }.buttonStyle(.smallSoft) }
                            }
                        }
                    }
                    .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 100)
                }
                .onChange(of: assistant.messages.last?.id, initial: true) { _, id in if let id { proxy.scrollTo(id, anchor: .top) } }
            }
        }
        .overlay(alignment: .bottom) { AskField(assistant: assistant, items: items, prompt: L("问点什么…"), takesFocus: true) }
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "omni", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return .systemAction }
            let time = parts.first { $0.name == "t" }?.value.flatMap(Double.init) ?? 0
            onSeek(parts.first { $0.name == "id" }?.value, time)
            return .handled
        })
    }

    @ViewBuilder private var suggestions: some View {
        if items.isEmpty {
            EmptyHint(symbol: "bubble.left.and.text.bubble.right", title: L("还没有可以提问的视频"), detail: L("处理完成的视频会自动加入。"))
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(isLibrary ? [L("这些视频分别讲了什么？"), L("它们有哪些共同的观点或分歧？"), L("列出所有待办事项")]
                        : [L("用三句话讲清楚重点"), L("有哪些关键数据？分别出现在哪里？"), L("哪些地方最值得回看？")], id: \.self) { question in
                    Button { assistant.draft = question; assistant.ask(about: items) } label: {
                        Text(question).font(.system(size: 14)).foregroundStyle(Theme.ink).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 11).background(Theme.soft, in: .rect(cornerRadius: Theme.radius)).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private func message(_ message: ChatMessage) -> some View {
        if message.fromUser {
            MarkdownText(text: message.text, size: 15).padding(.horizontal, 15).padding(.vertical, 9)
                .background(Theme.soft, in: .rect(cornerRadius: Theme.panel)).frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 40)
        } else {
            MarkdownText(text: Self.linked(message.text) { library.item($0)?.title }, size: 15).frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu { Button(L("复制")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(message.text, forType: .string) } }
        }
    }

    /// Turns `[12:34]` and `[<video id> 12:34]` into links that jump there.
    static func linked(_ text: String, title: (String) -> String?) -> String {
        text.replacing(/\[(?:([0-9A-F-]{36})\s+)?(\d{1,2}(?::\d{2}){1,2})(?:\s*[-–—]\s*[\d:]+)?\](?!\()/) { match in
            guard let time = Timecode.parse(String(match.2)) else { return String(match.0) }
            guard let id = match.1.map(String.init) else { return "[\(match.2)](omni://seek?t=\(Int(time)))" }
            let name = (title(id) ?? "?").replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
            return "[\(name.prefix(16)) \(match.2)](omni://seek?id=\(id)&t=\(Int(time)))"
        }
    }
}

/// Where a question is written. It floats over what it is about.
struct AskField: View {
    @Bindable var assistant: Assistant
    let items: [MediaItem]
    let prompt: String
    var takesFocus = false
    var asked: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !assistant.quote.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "text.quote").foregroundStyle(Theme.muted)
                    Text(assistant.quote.map(\.text).joined(separator: " ")).lineLimit(1).foregroundStyle(Theme.muted)
                    Spacer(minLength: 0)
                    IconButton(symbol: "xmark", title: L("不引用"), size: 10) { assistant.quote = [] }
                }
                .font(.system(size: 12.5)).padding(.top, 6)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(assistant.quote.isEmpty ? prompt : L("针对选中的字幕提问…"), text: $assistant.draft, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 14.5)).lineLimit(1...6).focused($focused).onSubmit(ask).padding(.vertical, 8)
                Button(action: ask) { Image(systemName: "arrow.up").font(.system(size: 15, weight: .semibold)) }
                    .buttonStyle(.flat(.main, isSquare: true)).disabled(!canSend).help(L("发送")).accessibilityLabel(L("发送"))
            }
        }
        .padding(.leading, 18).padding(.trailing, 7).padding(.vertical, 7)
        .floating()
        .contentShape(.rect).onTapGesture { focused = true }
        .frame(maxWidth: 780).padding(.horizontal, 20).padding(.bottom, 20)
        .onAppear { if takesFocus { focused = true } }
    }

    private func ask() {
        guard canSend else { return }
        assistant.ask(about: items)
        asked()
    }

    private var canSend: Bool { !assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !assistant.isAnswering && !items.isEmpty }
}
