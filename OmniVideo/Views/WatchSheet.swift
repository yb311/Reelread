import AVFoundation
import SwiftUI

/// Asks which part of a video the AI should really watch, and says what that costs.
struct WatchSheet: View {
    let request: AppModel.WatchRequest
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var isWhole = false
    @State private var from = ""
    @State private var to = ""
    @State private var sections: [NoteSection] = []
    @State private var hasSpeech = false
    @State private var pictures: [CGImage?] = [nil, nil]

    private var item: MediaItem? { library.item(request.item) }
    private var range: ClosedRange<Double>? {
        let duration = item?.duration ?? 0
        if isWhole { return 0...duration }
        guard let start = Timecode.parse(from), let end = Timecode.parse(to), start >= 0, end - start >= 1, start < duration else { return nil }
        return start...min(end, duration)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("深度看视频")).font(.system(size: 20, weight: .bold))
                Text(L("平时 AI 只看截图。这里会把视频本身发给它，适合动作、手法和连续操作这些截图说不清的内容。"))
                    .font(.system(size: 13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            Segments(L("范围"), selection: $isWhole, [(false, L("选一段")), (true, L("整个视频"))])
            if !isWhole { part }
            VStack(alignment: .leading, spacing: 5) {
                Text(isWhole ? L("会按视频重新写一遍笔记，覆盖你的修改。") : L("看到的内容会作为新的段落加进笔记，不改动已有内容。"))
                if let cost { Text(cost).foregroundStyle(Theme.ink) }
                Text(L("只上传缩小后的副本，用完就请求 Google 删除。"))
            }
            .font(.system(size: 12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                if settings.apiKey == nil { Text(L("看视频只有 Gemini 支持，先在设置里填写它的 Key。")).font(.system(size: 12)).foregroundStyle(Theme.bad) }
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("开始看")) {
                    if let range { processor.watch(request.item, range, isWhole: isWhole) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.main).disabled(range == nil || settings.apiKey == nil)
            }
        }
        .buttonStyle(.soft)
        .padding(24).frame(width: 520).background(Theme.surface)
        .onAppear {
            sections = (try? library.db.note(request.item))?.sections ?? []
            hasSpeech = (try? library.db.lines(request.item).isEmpty) == false
            isWhole = request.section == nil && sections.isEmpty
            choose(sections.first { $0.id == request.section } ?? sections.first)
        }
        .task(id: "\(from) \(to)") { await loadPictures() }
    }

    private var part: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TextField(L("开始"), text: $from).frame(width: 84)
                Text("–").foregroundStyle(Theme.muted)
                TextField(L("结束"), text: $to).frame(width: 84)
                if !sections.isEmpty {
                    Menu(L("按笔记段落选")) { ForEach(sections) { section in Button("\(Timecode.string(section.start))  \(section.title)") { choose(section) } } }.flatMenu(.soft, height: 28)
                }
            }
            .textFieldStyle(.roundedBorder).monospacedDigit()
            HStack(spacing: 10) {
                ForEach(0..<2, id: \.self) { n in
                    Theme.raised.overlay { if let image = pictures[n] { Image(decorative: image, scale: 1).resizable().scaledToFill() } }
                        .aspectRatio(16 / 9, contentMode: .fit).clipShape(.rect(cornerRadius: Theme.radius))
                        .overlay(alignment: .bottomLeading) {
                            Text(n == 0 ? L("开始") : L("结束")).font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 3).background(.black.opacity(0.7), in: .rect(cornerRadius: 4)).padding(6)
                        }
                }
            }
            if range == nil { Text(L("时间写成 3:47 这样，结束要晚于开始。")).font(.system(size: 12)).foregroundStyle(Theme.bad) }
        }
    }

    private var cost: String? {
        guard let range else { return nil }
        let tokens = WatchPlan(range, hasSpeech: hasSpeech).tokens
        let count = tokens.formatted(.number.notation(.compactName).precision(.significantDigits(1...2)).locale(Locale(identifier: Localizer.language.rawValue)))
        let price = max(0.01, Double(tokens) / 1_000_000 * settings.watchingModel.inputPrice).formatted(.currency(code: "USD").precision(.fractionLength(2)))
        return L("看这部分画面约用 %@ tokens，按 Google 公布的价格约 %@；AI 写笔记另外计费。", count, price)
    }

    private func choose(_ section: NoteSection?) {
        let start = section?.start ?? 0, end = item?.duration ?? 0
        from = Timecode.string(start)
        to = Timecode.string(sections.first { $0.start > start }?.start ?? end)
    }

    private func loadPictures() async {
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled, let item, let range, let url = library.playbackURL(item) else { return }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        for (n, time) in [range.lowerBound, max(range.lowerBound, min(range.upperBound, item.duration - 0.5))].enumerated() {
            let image = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
            if Task.isCancelled { return }
            pictures[n] = image
        }
    }
}
