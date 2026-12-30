import SwiftUI

/// What was really used, by month, model and video.
struct CostSettings: View {
    @Environment(Library.self) private var library
    @State private var entries: [(item: String, usage: Usage, day: Date)] = []
    @State private var month = Date.now

    private struct Line: Identifiable { var id: String, title: String, detail: String, cost: Double? }

    private var months: [Date] {
        let calendar = Calendar.current, all = entries.map(\.day) + [.now]
        return Set(all.compactMap { calendar.dateInterval(of: .month, for: $0)?.start }).sorted(by: >)
    }
    private var chosen: [(item: String, usage: Usage, day: Date)] { entries.filter { Calendar.current.isDate($0.day, equalTo: month, toGranularity: .month) } }

    var body: some View {
        Form {
            Section {
                Picker(L("月份"), selection: $month) { ForEach(months, id: \.self) { Text($0.formatted(.dateTime.year().month().locale(Locale(identifier: Localizer.language.rawValue)))).tag($0) } }
                LabeledContent(L("合计")) { Text(L("约 %@", Price.text(sum(chosen) ?? 0))).font(.system(size: 17, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.ink) }
            } footer: {
                Text(L("按每次请求实际用掉的量和 Google、OpenAI 公布的价格计算，可能和账单略有出入。这台 Mac 上的模型不花钱；其他服务只列出用量。")).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            if !chosen.isEmpty {
                Section(L("按模型")) { ForEach(models) { row($0) } }
                Section(L("按视频")) { ForEach(videos) { row($0) } }
            }
        }
        .formStyle(.grouped).frame(minHeight: 420)
        .onAppear {
            entries = (try? library.db.usage()) ?? []
            month = months.first ?? .now
        }
    }

    private func row(_ line: Line) -> some View {
        LabeledContent {
            Text(line.cost.map(Price.text) ?? L("价格未知")).monospacedDigit()
        } label: {
            Text(line.title).lineLimit(1).truncationMode(.middle)
            if !line.detail.isEmpty { Text(line.detail) }
        }
    }

    /// Nil where not a single price is known.
    private func sum(_ list: [(item: String, usage: Usage, day: Date)]) -> Double? {
        let known = list.compactMap { $0.usage.cost(on: $0.day) }
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    private var models: [Line] {
        Dictionary(grouping: chosen) { $0.usage.provider + " · " + ServiceModelName.of($0.usage.model) }.map { name, list in
            let input = list.reduce(0) { $0 + $1.usage.input }, output = list.reduce(0) { $0 + $1.usage.output }, seconds = list.reduce(0) { $0 + $1.usage.seconds }
            func count(_ n: Int) -> String { n.formatted(.number.notation(.compactName).locale(Locale(identifier: Localizer.language.rawValue))) }
            return Line(id: name, title: name, detail: seconds > 0 ? L("%d 分钟声音", Int((seconds / 60).rounded(.up))) : L("读 %@、写 %@ tokens", count(input), count(output)), cost: sum(list))
        }.sorted { ($0.cost ?? -1, $1.title) > ($1.cost ?? -1, $0.title) }
    }

    private var videos: [Line] {
        Dictionary(grouping: chosen, by: \.item).map { id, list in
            Line(id: id, title: id.isEmpty ? L("向整个资料库提问") : library.item(id)?.title ?? L("已移除的视频"), detail: "", cost: sum(list))
        }.sorted { ($0.cost ?? -1, $1.title) > ($1.cost ?? -1, $0.title) }
    }
}

private enum ServiceModelName {
    static func of(_ model: String) -> String { GeminiModel(rawValue: model)?.title ?? OpenAIModel(rawValue: model)?.title ?? model }
}

struct BackupSettings: View {
    @Environment(Backup.self) private var backup
    @State private var restoring: Backup.Snapshot?

    var body: some View {
        @Bindable var backup = backup
        Form {
            Section {
                Toggle(L("每天自动备份到 iCloud 云盘"), isOn: $backup.isOn).disabled(!backup.isAvailable)
                HStack(spacing: 10) {
                    Text(L("上次备份"))
                    Spacer()
                    Group {
                        if backup.isWorking { ProgressView().controlSize(.small) } else { Text(backup.snapshots.first { $0.mac == Backup.mac }.map { day($0) } ?? L("还没有")).foregroundStyle(Theme.muted) }
                        Button(L("现在备份")) { Task { await backup.run() } }.disabled(backup.isWorking || !backup.isAvailable)
                    }
                }
                if let error = backup.error { Text(error).foregroundStyle(Theme.bad) }
            } footer: {
                Text(backup.isAvailable ? L("笔记、字幕、截图、卡片和设置过的分类都会备份，保留最近 7 份。原视频文件太大，不包含在内。") : L("这台 Mac 没有打开 iCloud 云盘。在系统设置里打开后再试。"))
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            if backup.isPrepared {
                Section(L("恢复")) {
                    Text(L("备份已经取回。重新打开 Reelread 后，它会换下现在的资料库；现在的资料库会留一份在旁边。"))
                    HStack { Spacer(); Button(L("先不恢复")) { backup.cancelRestoring() }; Button(L("重新打开")) { backup.reopen() }.buttonStyle(.flat(.main, height: 28)) }
                }
            } else if !backup.snapshots.isEmpty {
                Section(L("恢复")) {
                    ForEach(backup.snapshots) { snapshot in HStack { Text(title(snapshot)); Spacer(); Button(L("恢复…")) { restoring = snapshot }.disabled(backup.isWorking) } }
                }
            }
        }
        .formStyle(.grouped).frame(minHeight: 420)
        .task { await backup.look() }
        .alert(L("恢复到这份备份？"), isPresented: Binding { restoring != nil } set: { if !$0 { restoring = nil } }, presenting: restoring) { snapshot in
            Button(L("恢复")) { Task { await backup.prepare(snapshot) } }
            Button(L("取消"), role: .cancel) {}
        } message: { Text(L("资料库会回到 %@ 的样子。之后做的改动不会丢，会留在旁边的一份里。", day($0))) }
    }

    /// With the name of the Mac, if it was another one.
    private func title(_ snapshot: Backup.Snapshot) -> String { day(snapshot) + (snapshot.mac.isEmpty || snapshot.mac == Backup.mac ? "" : " · " + snapshot.mac) }
    private func day(_ snapshot: Backup.Snapshot) -> String { snapshot.day.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: Localizer.language.rawValue))) }
}
