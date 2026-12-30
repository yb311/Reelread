import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Lets the user choose what to make from each file.
struct ImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(AppSettings.self) private var settings
    @Environment(Processor.self) private var processor
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [Row]
    @State private var chosen: Set<URL> = []

    struct Row: Identifiable {
        var url: URL
        var mode: ProcessingMode?
        var watches = false
        var duration: Double?
        var isVideo: Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) != true }
        var id: URL { url }
    }

    init(urls: [URL]) { _rows = State(initialValue: urls.map { Row(url: $0, mode: .both) }) }

    var body: some View {
        @Bindable var settings = settings
        VStack(alignment: .leading, spacing: 14) {
            Text(L("导入 %d 个文件", rows.count)).font(.system(size: 20, weight: .bold))
            HStack(spacing: 8) {
                Text(chosen.isEmpty ? L("全部设为") : L("所选设为")).font(.system(size: 12.5)).foregroundStyle(Theme.muted)
                ForEach(ProcessingMode.allCases) { mode in Button(mode.title) { apply(mode) } }
                Button(L("跳过")) { apply(nil) }
            }
            .buttonStyle(.smallSoft)
            Table($rows, selection: $chosen) {
                TableColumn(L("文件")) { $row in Text(row.url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(row.url.path) }
                TableColumn(L("大小")) { $row in
                    Text(((try? row.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0).formatted(.byteCount(style: .file))).monospacedDigit().foregroundStyle(Theme.muted)
                }.width(80)
                TableColumn(L("处理方式")) { $row in
                    Picker("", selection: $row.mode) {
                        ForEach(ProcessingMode.allCases) { Text($0.title).tag(Optional($0)) }
                        Text(L("跳过")).tag(ProcessingMode?.none)
                    }.labelsHidden()
                }.width(140)
                TableColumn(L("看完整视频")) { $row in
                    Toggle("", isOn: $row.watches).labelsHidden().disabled(!row.isVideo || row.mode?.wantsNotes != true)
                        .accessibilityLabel(L("看完整视频"))
                }.width(80)
            }
            .alternatingRowBackgrounds(.disabled)
            .frame(height: 270)
            Text(price).font(.system(size: 12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                .help(L("按视频长度和现在选的模型估算，不含翻译。AI 写多写少会让实际花费上下浮动。"))
            HStack {
                Toggle(L("每次导入都询问"), isOn: $settings.askOnImport)
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("开始处理")) {
                    model.add(rows.compactMap { row in row.mode.map { (row.url, $0, row.watches && row.isVideo) } })
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.main).disabled(rows.allSatisfy { $0.mode == nil })
            }
        }
        .buttonStyle(.soft)
        .padding(24).frame(width: 700).background(Theme.surface)
        .onAppear { for i in rows.indices { rows[i].mode = settings.defaultMode; rows[i].watches = settings.watchesVideos && rows[i].isVideo } }
        .task {
            for i in rows.indices {
                let length = try? await AVURLAsset(url: rows[i].url).load(.duration).seconds
                if Task.isCancelled { return }
                rows[i].duration = length.flatMap { $0.isFinite ? $0 : nil } ?? 0
            }
        }
    }

    /// What it will cost, before anything is sent.
    private var price: String {
        let chosen = rows.filter { $0.mode != nil }
        guard !chosen.isEmpty else { return " " }
        guard chosen.allSatisfy({ $0.duration != nil }) else { return L("正在估算花费…") }
        let total = chosen.reduce(CostEstimate()) { $0 + processor.estimate($1.duration ?? 0, hasVideo: $1.isVideo, mode: $1.mode!, watches: $1.watches) }
        var parts: [String] = []
        if total.dollars > 0 { parts.append(L("预计约花 %@", Price.text(total.dollars))) }
        if !total.unknown.isEmpty { parts.append(L("%@ 按它自己的价格收费", total.unknown.sorted().joined(separator: ", "))) }
        if parts.isEmpty { parts.append(L("都在这台 Mac 上处理，不花钱")) }
        // Formats only converted later do not tell their length yet.
        let silent = chosen.count { $0.duration == 0 }
        if silent > 0 { parts.append(L("有 %d 个读不出时长，没算在内", silent)) }
        return parts.joined(separator: " · ")
    }

    private func apply(_ mode: ProcessingMode?) {
        for i in rows.indices where chosen.isEmpty || chosen.contains(rows[i].url) { rows[i].mode = mode }
    }
}

struct ExportSheet: View {
    let ids: [String]
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [String: Set<ExportOutput>] = [:]
    @State private var available: [String: Set<ExportOutput>] = [:]
    @State private var speakers = true
    @State private var content = Subtitles.Content.both
    @State private var isTranslated = false
    @State private var perFile = false
    @State private var showsPreview = false
    @State private var isExporting = false
    @State private var error: String?

    private var items: [MediaItem] { ids.compactMap(library.item) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(items.count == 1 ? L("导出“%@”", items[0].title) : L("导出 %d 个视频", items.count)).font(.system(size: 20, weight: .bold)).lineLimit(2)
            VStack(alignment: .leading, spacing: 9) {
                ForEach(ExportOutput.allCases) { output in
                    let able = items.filter { available[$0.id]?.contains(output) == true }
                    HStack {
                        Toggle(output.title, isOn: all(output, able)).disabled(able.isEmpty)
                        if able.count < items.count { Text(able.isEmpty ? L("没有内容") : L("%d 个可用", able.count)).font(.system(size: 11.5)).foregroundStyle(Theme.muted) }
                    }
                }
                Toggle(L("字幕里写上说话人"), isOn: $speakers).padding(.top, 5)
                if isTranslated {
                    HStack(spacing: 10) {
                        Text(L("字幕语言"))
                        Segments(L("字幕语言"), selection: $content, Subtitles.Content.allCases.map { ($0, $0.title) })
                    }
                }
            }
            if items.count > 1 {
                DisclosureGroup(L("按文件调整"), isExpanded: $perFile) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(items) { item in
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(item.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                                    FlowLayout(spacing: 12) {
                                        ForEach(ExportOutput.allCases) { output in
                                            Toggle(output.title, isOn: one(output, item.id)).disabled(available[item.id]?.contains(output) != true)
                                        }
                                    }
                                    .controlSize(.small).font(.system(size: 11.5))
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                    }
                    .frame(height: 190)
                }
            }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Theme.bad) }
            HStack {
                Button(L("将生成 %d 个文件", fileCount)) { showsPreview = true }
                    .buttonStyle(.quiet).padding(.leading, -14).disabled(fileCount == 0)
                    .popover(isPresented: $showsPreview, arrowEdge: .top) {
                        ScrollView { Text(preview).font(.system(size: 12)).lineSpacing(4).textSelection(.enabled).padding(14).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(width: 340).frame(maxHeight: 260)
                    }
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isExporting ? L("正在导出…") : L("选择位置并导出…")) { export() }.keyboardShortcut(.defaultAction).buttonStyle(.main).disabled(fileCount == 0 || isExporting)
            }
        }
        .buttonStyle(.soft)
        .padding(24).frame(width: 540).background(Theme.surface)
        .onAppear {
            for item in items {
                var set = Set<ExportOutput>()
                if (try? library.db.note(item.id)) != nil { set.formUnion(ExportOutput.allCases.filter(\.needsNotes)) }
                if let lines = try? library.db.lines(item.id), !lines.isEmpty {
                    set.formUnion([.subtitles, .text])
                    if lines.contains(where: { !$0.translation.isEmpty }) { isTranslated = true }
                }
                available[item.id] = set
                choices[item.id] = set.intersection([.notesPDF, .subtitles])
            }
        }
    }

    private func all(_ output: ExportOutput, _ able: [MediaItem]) -> Binding<Bool> {
        Binding { !able.isEmpty && able.allSatisfy { choices[$0.id]?.contains(output) == true } } set: { on in
            for item in able { if on { choices[item.id, default: []].insert(output) } else { choices[item.id]?.remove(output) } }
        }
    }

    private func one(_ output: ExportOutput, _ id: String) -> Binding<Bool> {
        Binding { choices[id]?.contains(output) == true } set: { on in if on { choices[id, default: []].insert(output) } else { choices[id]?.remove(output) } }
    }

    private var files: [String] {
        items.flatMap { item in ExportOutput.allCases.filter { choices[item.id]?.contains($0) == true }.flatMap { $0.fileNames(Exporter.safeName(item.title)) } }
    }
    private var fileCount: Int { files.count }
    private var preview: String { files.joined(separator: "\n") }

    private func export() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("导出到这里")
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        isExporting = true
        Task {
            // Lets the button update before the work starts.
            await Task.yield()
            do {
                var written: [URL] = []
                for item in items { written += try Exporter.export(item, choices[item.id] ?? [], speakers: speakers, content: isTranslated ? content : .original, from: library, to: directory) }
                NSWorkspace.shared.activateFileViewerSelecting(written)
                dismiss()
            } catch { self.error = error.localizedDescription }
            isExporting = false
        }
    }
}

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(Updater.self) private var updater

    var body: some View {
        TabView {
            Tab("AI", systemImage: "sparkle") { AISettings() }
            Tab(L("生成"), systemImage: "wand.and.rays") { generation }
            Tab(L("外观"), systemImage: "circle.lefthalf.filled") { appearance }
            Tab(L("花费"), systemImage: "dollarsign.circle") { CostSettings() }
            Tab(L("备份"), systemImage: "icloud") { BackupSettings() }
        }
        .buttonStyle(.smallSoft)
        .frame(width: 560)
    }

    private var generation: some View {
        @Bindable var settings = settings
        return Form {
            Section(L("笔记")) {
                Picker(L("详细程度"), selection: $settings.length) { ForEach(SummaryLength.allCases) { Text($0.title).tag($0) } }
                Picker(L("笔记语言"), selection: $settings.noteLanguage) {
                    Text(L("与界面相同")).tag("auto")
                    ForEach(AppSettings.noteLanguages, id: \.self) { Text(AppSettings.name($0)).tag($0) }
                }
                Toggle(L("在截图上标出重要的地方"), isOn: $settings.marksStills)
            }
            Section(L("字幕翻译")) {
                Toggle(L("自动翻译其他语言的字幕"), isOn: $settings.translatesSubtitles)
                Picker(L("翻译成"), selection: $settings.subtitleLanguage) {
                    Text(L("与笔记相同")).tag("auto")
                    ForEach(AppSettings.noteLanguages, id: \.self) { Text(AppSettings.name($0)).tag($0) }
                }
            }
            Section {
                Picker(L("默认处理方式"), selection: $settings.defaultMode) { ForEach(ProcessingMode.allCases) { Text($0.title).tag($0) } }
                Toggle(L("让 AI 看完整视频"), isOn: $settings.watchesVideos).disabled(settings.apiKey == nil)
                Toggle(L("每次导入都询问"), isOn: $settings.askOnImport)
            } header: { Text(L("导入")) } footer: {
                Text(settings.apiKey == nil ? L("看完整视频只有 Gemini 支持，需要先在 AI 一栏填写它的 Key。") : L("看完整视频：除了截图、字幕和画面文字，还会上传一份缩小的视频，用完就请求删除。适合动作和操作过程，更慢；每小时视频约多花 %@。", watchingPrice))
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    private var watchingPrice: String {
        (Double(WatchPlan(0...3600, hasSpeech: true).tokens) / 1_000_000 * settings.watchingModel.inputPrice).formatted(.currency(code: "USD").precision(.fractionLength(2)))
    }

    private var appearance: some View {
        @Bindable var settings = settings
        @Bindable var updater = updater
        return Form {
            Section {
                Picker(L("主题"), selection: $settings.theme) { ForEach(ThemeSetting.allCases) { Text($0.title).tag($0) } }
                Picker(L("界面语言"), selection: $settings.language) { ForEach(AppLanguage.allCases) { Text($0.title).tag($0) } }
                Toggle(L("播放时显示字幕"), isOn: $settings.showCaptions)
                Picker(L("有译文时显示"), selection: $settings.captionContent) { ForEach(Subtitles.Content.allCases) { Text($0.title).tag($0) } }
                LabeledContent(L("字幕大小")) { Slider(value: $settings.captionSize, in: 13...32, step: 1).frame(width: 200) }
            }
            if Updater.isPossible {
                Section(L("更新")) {
                    Toggle(L("自动更新"), isOn: $updater.isAutomatic)
                    HStack(spacing: 10) {
                        Text(L("版本 %@", Updater.version))
                        Spacer()
                        if let version = updater.ready {
                            Text(L("%@ 已下载好，退出后换上", version)).foregroundStyle(Theme.muted)
                            Button(L("重新打开")) { updater.reopen() }
                        } else {
                            Button(L("检查更新…")) { updater.check() }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
