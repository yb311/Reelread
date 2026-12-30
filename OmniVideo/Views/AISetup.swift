import SwiftUI

// Building blocks for choosing who does what. The settings and the guide at the first start are
// made of the same ones.

extension Job {
    var title: String {
        switch self {
        case .notes: L("笔记")
        case .questions: L("提问")
        case .translation: L("翻译")
        case .subtitles: L("字幕")
        }
    }
    var explanation: String {
        switch self {
        case .notes: L("写笔记、挑截图、画图表")
        case .questions: L("回答你关于视频的问题")
        case .translation: L("把字幕翻译成你的语言")
        case .subtitles: L("把声音变成文字")
        }
    }
}

/// Where a key goes in. It is tried out before it is saved.
struct KeyField: View {
    let owner: AppSettings.KeyOwner
    var saved: () -> Void = {}
    @Environment(AppSettings.self) private var settings
    @Environment(Processor.self) private var processor
    @State private var key = ""
    @State private var message: (text: String, good: Bool)?
    @State private var isChecking = false

    private var link: (title: String, url: String)? {
        switch owner {
        case .gemini: (L("去 Google AI Studio 获取"), "https://aistudio.google.com/apikey")
        case .openAI: (L("去 OpenAI 获取"), "https://platform.openai.com/api-keys")
        case .service: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SecureField("API Key", text: $key, prompt: Text(settings.key(owner) == nil ? L("把 Key 粘贴到这里") : L("粘贴新的 Key"))).onSubmit(save)
                    .labelsHidden().textFieldStyle(.roundedBorder)
                if isChecking { ProgressView().controlSize(.small) }
                Button(L("保存")) { save() }.disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || isChecking)
            }
            if let message { Text(message.text).font(.system(size: 12)).foregroundStyle(message.good ? Theme.good : Theme.bad).fixedSize(horizontal: false, vertical: true) }
            if let link { Link(link.title, destination: URL(string: link.url)!).font(.system(size: 12)) }
        }
    }

    private func save() {
        let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, !isChecking else { return }
        isChecking = true
        message = nil
        Task {
            defer { isChecking = false }
            do { try await processor.checkKey(candidate, of: owner) } catch let error as AIError where error.kind == .invalidKey {
                message = (error.localizedDescription, false)
                return
            } catch {
                // Offline or busy: keep the key, since it may well be right.
                message = (L("已保存，但暂时没能验证：%@", error.localizedDescription), false)
            }
            guard settings.setKey(candidate, for: owner) else { message = (L("无法写入钥匙串，请重试。"), false); return }
            key = ""
            if case .service(let id) = owner, let service = processor.connections.service(id) {
                await processor.connections.look(at: service)
                if processor.connections.states[id] == .needsKey { message = (L("%@ API Key 无效或没有权限，请在设置里检查。", service.name), false) }
            }
            if message == nil { message = (L("Key 可用，已保存。"), true); saved() }
            processor.setupChanged()
        }
    }
}

/// One job and who does it.
struct JobRow: View {
    let job: Job
    /// The guide chooses for several at once.
    var others: [Job] = []
    /// Only the models of one source.
    var source: String?
    @Environment(AppSettings.self) private var settings
    @Environment(Processor.self) private var processor
    @State private var searched: Service?

    private var connections: Connections { processor.connections }
    private var choice: ModelChoice { settings.choice(job) }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title)
                Text(job.explanation).font(.system(size: 12)).foregroundStyle(Theme.muted)
                if let notice {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(notice.text).font(.system(size: 12)).foregroundStyle(notice.isBad ? Theme.bad : Theme.muted).fixedSize(horizontal: false, vertical: true)
                        if case .failed = connections.trials[choice] { Button(L("重试")) { connections.tryOut(choice) }.buttonStyle(.plain).underline().font(.system(size: 12, weight: .medium)) }
                        if let pack = missing { Button(processor.models.hasPart(pack) ? L("继续下载") : L("下载")) { processor.models.download(pack) }.buttonStyle(.plain).underline().font(.system(size: 12, weight: .medium)) }
                    }
                }
            }
            Spacer(minLength: 0)
            Menu {
                ForEach(options, id: \.name) { group in
                    Section(group.name) {
                        ForEach(group.choices, id: \.self) { option in
                            Toggle(modelName(option), isOn: Binding(get: { choice == option }, set: { _ in choose(option) }))
                        }
                        if let service = group.searched { Button(L("搜索 %d 个模型…", candidates(service).count)) { searched = service } }
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.muted)
                }
            }
                .flatMenu(.soft, height: 28).frame(maxWidth: 270, alignment: .trailing)
                .accessibilityLabel(job.title).accessibilityValue(title)
        }
        .padding(.vertical, 2)
        .sheet(item: $searched) { service in ModelSearch(service: service, models: candidates(service).map(\.id)) { choose(ModelChoice(source: service.id, model: $0)) } }
    }

    private func choose(_ new: ModelChoice) { for job in [job] + others { connections.choose(new, for: job) } }

    // MARK: What there is

    private struct Group { var name: String; var choices: [ModelChoice]; var searched: Service? }

    private func candidates(_ service: Service) -> [ServiceModel] { connections.models(service).filter { $0.can(job) } }

    private var options: [Group] {
        var groups: [Group] = []
        func add(_ id: String, _ name: String, _ isThere: Bool, _ choices: [ModelChoice], _ searched: Service? = nil) {
            guard source == nil || source == id else { return }
            var choices = isThere ? choices : []
            // What is chosen stays visible, even while it cannot be used.
            if choice.source == id, !choices.contains(choice) { choices.insert(choice, at: 0) }
            if !choices.isEmpty || isThere && searched != nil { groups.append(Group(name: name, choices: choices, searched: searched)) }
        }
        add(ModelChoice.gemini, "Gemini", settings.apiKey != nil, GeminiModel.allCases.map { .gemini($0) })
        add(ModelChoice.openAI, "OpenAI", settings.openAIKey != nil, job == .subtitles ? [.openAISpeech] : OpenAIModel.allCases.map { .openAI($0) })
        add(ModelChoice.mac, L("这台 Mac"), job == .subtitles || processor.models.machine.writer != nil, [.here])
        for service in connections.listed {
            let models = candidates(service), isMany = models.count > 25
            add(service.id, service.name, !models.isEmpty, isMany ? [] : models.map { ModelChoice(source: service.id, model: $0.id) }, isMany ? service : nil)
        }
        return groups
    }

    private func modelName(_ choice: ModelChoice) -> String {
        switch choice.source {
        case ModelChoice.gemini: GeminiModel(rawValue: choice.model)?.title ?? choice.model
        case ModelChoice.openAI: OpenAIModel(rawValue: choice.model)?.title ?? (choice == .openAISpeech ? "GPT Transcribe" : choice.model)
        case ModelChoice.mac: (job == .subtitles ? processor.models.models(.speech).first : processor.models.machine.writer)?.title ?? L("这台 Mac")
        default: Service.short(choice.model)
        }
    }

    private var title: String {
        switch choice.source {
        case ModelChoice.gemini, ModelChoice.openAI: modelName(choice)
        case ModelChoice.mac: L("这台 Mac") + " · " + modelName(choice)
        default: (connections.service(choice.source)?.name ?? choice.source) + " · " + modelName(choice)
        }
    }

    /// The download this Mac still needs for the job.
    private var missing: ModelPack? {
        let pack = job == .subtitles ? ModelPack.speech : .writing
        guard choice.source == ModelChoice.mac, pack == .speech || processor.models.machine.writer != nil, !processor.models.isReady(pack), processor.models.states[pack]?.isBusy != true else { return nil }
        return pack
    }

    /// What stands in the way, or is worth knowing.
    private var notice: (text: String, isBad: Bool)? {
        let hasSpeech = processor.models.isReady(.speech)
        switch choice.source {
        case ModelChoice.gemini, ModelChoice.openAI:
            let isGemini = choice.source == ModelChoice.gemini
            if settings.key(isGemini ? .gemini : .openAI) == nil {
                if job == .subtitles, hasSpeech { return (L("还没填 Key，先由这台 Mac 识别。"), false) }
                return (L("还没填 %@ 的 Key。", isGemini ? "Gemini" : "OpenAI"), true)
            }
            return !isGemini && job == .subtitles ? (elsewhere(hasSpeech), false) : nil
        case ModelChoice.mac:
            if job != .subtitles, processor.models.machine.writer == nil { return (L("这台 Mac 内存不够，写不了。"), true) }
            switch processor.models.states[job == .subtitles ? .speech : .writing] ?? .missing {
            case .ready: return nil
            case .loading(let part): return (L("正在下载模型，%d%%", Int(part * 100)), false)
            case .preparing: return (L("模型已下载，正在做准备。"), false)
            case .missing, .failed: return (L("还没下载模型。"), true)
            }
        default:
            let name = connections.service(choice.source)?.name ?? choice.source
            if let obstacle = connections.obstacle(job, choice) { return (obstacle, connections.trials[choice] != .running) }
            switch connections.states[choice.source] {
            case .absent: return (L("%@ 没有运行，用之前请先打开它。", name), true)
            case .needsKey: return (L("还没填 %@ 的 Key。", name), true)
            case .failed(let text): return (text, true)
            case .ready(let models) where !models.contains(where: { $0.id == choice.model }): return (L("%@ 里找不到这个模型了。", name), true)
            default: break
            }
            let abilities = settings.abilities(choice)
            var notes: [String] = []
            if abilities?.isRemote == true { notes.append(L("这个模型在 %@ 的服务器上运行，内容会发过去。", name)) }
            if job == .subtitles { notes.append(elsewhere(hasSpeech)) }
            if job == .notes, abilities?.seesPictures == false { notes.append(L("看不了图：笔记只根据字幕和画面文字来写。")) }
            return notes.isEmpty ? nil : (notes.joined(separator: "\n"), false)
        }
    }

    private func elsewhere(_ hasSpeech: Bool) -> String {
        hasSpeech ? L("它识别文字，时间和说话人由这台 Mac 来对。") : L("时间按停顿推算，会略粗。下载下面的字幕模型后，时间更准，还能区分说话人。")
    }
}

/// For services that offer hundreds.
private struct ModelSearch: View {
    let service: Service
    let models: [String]
    let choose: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let shown = text.isEmpty ? models : models.filter { $0.localizedCaseInsensitiveContains(text) }
        VStack(alignment: .leading, spacing: 12) {
            Text(service.name).font(.system(size: 15, weight: .semibold))
            TextField(L("搜索模型"), text: $text).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(shown, id: \.self) { model in
                        Button { choose(model); dismiss() } label: { Text(model).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6).padding(.horizontal, 8).contentShape(.rect) }
                            .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 300)
            HStack { Spacer(); Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.soft) }
        }
        .padding(20).frame(width: 420).background(Theme.surface)
    }
}

/// An AI that can be chosen above, with what is needed to use it.
private struct SourceRow<Trailing: View, Details: View>: View {
    let title: String
    let detail: String
    var isBad = false
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var details: Details

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    Text(detail).font(.system(size: 12)).foregroundStyle(isBad ? Theme.bad : Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                trailing
            }
            details
        }
        .padding(.vertical, 2)
    }
}

/// Gemini or OpenAI.
private struct CloudRow: View {
    let owner: AppSettings.KeyOwner
    let title: String
    let detail: String
    @Environment(AppSettings.self) private var settings
    @Environment(Processor.self) private var processor
    var startsOpen = false
    @State private var isOpen = false

    var body: some View {
        let hasKey = settings.key(owner) != nil
        SourceRow(title: title, detail: detail) {
            if hasKey {
                Connected()
                Menu {
                    Button(L("换 Key")) { isOpen = true }
                    Button(L("移除 Key"), role: .destructive) { _ = settings.setKey(nil, for: owner); isOpen = false; processor.setupChanged() }
                } label: { Image(systemName: "ellipsis") }.flatMenu(.soft, height: 24).accessibilityLabel(L("更多"))
            } else if !isOpen { Button(L("填 Key")) { isOpen = true } }
        } details: { if isOpen { KeyField(owner: owner) { isOpen = false } } }
            .onAppear { if startsOpen, !hasKey { isOpen = true } }
    }
}

private struct Connected: View {
    var body: some View { Label(L("已连接"), systemImage: "checkmark.circle").font(.system(size: 12)).foregroundStyle(Theme.good) }
}

/// A program on this Mac, or a service that was added.
private struct ServiceRow: View {
    let service: Service
    @Environment(Processor.self) private var processor

    private var site: String? { service.id == "ollama" ? "https://ollama.com/download" : service.id == "lmStudio" ? "https://lmstudio.ai/download" : nil }

    var body: some View {
        let connections = processor.connections, state = connections.states[service.id] ?? .looking
        SourceRow(title: service.name, detail: detail(state), isBad: isBad(state)) {
            switch state {
            case .looking: ProgressView().controlSize(.small)
            case .ready(let models): if !models.isEmpty { Connected() }
            case .absent: if let site { Link(L("下载"), destination: URL(string: site)!).font(.system(size: 12)) }
            case .needsKey, .failed: EmptyView()
            }
            if connections.isAdded(service) {
                Menu { Button(L("移除"), role: .destructive) { connections.remove(service) } } label: { Image(systemName: "ellipsis") }.flatMenu(.soft, height: 24).accessibilityLabel(L("更多"))
            }
        } details: { if state == .needsKey { KeyField(owner: .service(service.id)) } }
    }

    private func isBad(_ state: Connections.State) -> Bool { if case .failed = state { true } else { false } }

    private func detail(_ state: Connections.State) -> String {
        switch state {
        case .looking: L("正在查找…")
        case .ready(let models): models.isEmpty ? L("正在运行，但里面还没有模型。") : service.isLocal ? L("本地运行，有 %d 个模型", models.count) : L("云端，有 %d 个模型", models.count)
        case .absent: service.kind == .lmStudio ? L("没有运行。打开它，并在 Developer 里启动服务，这里会自动连上。") : L("没有运行。打开它，这里会自动连上。")
        case .needsKey: L("正在运行，需要 Key 才能用。")
        case .failed(let text): text
        }
    }
}

private struct AddService: View {
    @Environment(Processor.self) private var processor
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var key = ""
    @State private var model = ""
    @State private var needsModel = false
    @State private var problem: String?
    @State private var isChecking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("添加其他服务")).font(.system(size: 17, weight: .semibold))
                Text(L("填它的接口地址，也就是文档里写的 Base URL。只要兼容 OpenAI 的格式就能用，模型会自动列出来。")).font(.system(size: 12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 10) {
                field(L("接口地址")) { TextField("", text: $address, prompt: Text(verbatim: "https://api.example.com/v1")) }
                field("API Key") { SecureField("", text: $key, prompt: Text(L("没有就留空"))) }
                if needsModel {
                    field(L("模型名称")) { TextField("", text: $model, prompt: Text(verbatim: "model-name")) }
                    Text(L("连上了，但它没有列出模型，请自己填一个名称。")).font(.system(size: 12)).foregroundStyle(Theme.muted)
                }
                if let problem { Text(problem).font(.system(size: 12)).foregroundStyle(Theme.bad).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            }
            HStack {
                Spacer()
                if isChecking { ProgressView().controlSize(.small) }
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("添加")) { add() }.keyboardShortcut(.defaultAction).buttonStyle(.main).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || isChecking || needsModel && model.isEmpty)
            }
        }
        .buttonStyle(.soft).padding(24).frame(width: 440).background(Theme.surface)
    }

    private func field(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.muted)
            content().labelsHidden().textFieldStyle(.roundedBorder).accessibilityLabel(title)
        }
    }

    private func add() {
        isChecking = true
        problem = nil
        Task {
            defer { isChecking = false }
            do {
                _ = try await processor.connections.add(address: address, key: key.trimmingCharacters(in: .whitespacesAndNewlines), model: model)
                dismiss()
            } catch is Connections.NeedsModelName { needsModel = true } catch { problem = error.localizedDescription }
        }
    }
}

extension View {
    /// Programs that are opened meanwhile appear by themselves.
    func looksForServices(_ connections: Connections) -> some View {
        task {
            await connections.look()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { await connections.look(onlyMissing: true) }
            }
        }
    }
}

/// One download, with what it is for. Which model it is, the app decides.
struct ModelRow: View {
    let pack: ModelPack
    /// The guide has one button for everything.
    var isInGuide = false
    @Environment(Processor.self) private var processor

    var body: some View {
        let store = processor.models, state = store.states[pack] ?? .missing
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("这台 Mac") + " · " + (pack == .speech ? L("字幕模型") : L("笔记模型")))
                Text(detail(store, state)).font(.system(size: 12)).foregroundStyle(isBad(state) ? Theme.bad : Theme.muted).fixedSize(horizontal: false, vertical: true)
                if case .loading(let part) = state { ProgressLine(fraction: part).padding(.top, 5) }
            }
            Spacer(minLength: 8)
            switch state {
            case .missing, .failed: if !isInGuide { Button(store.hasPart(pack) ? L("继续下载") : L("下载")) { store.download(pack) } }
            case .loading: Button(L("暂停")) { store.cancel(pack) }
            case .preparing: ProgressView().controlSize(.small)
            case .ready:
                Label(L("可以使用"), systemImage: "checkmark.circle").font(.system(size: 12)).foregroundStyle(Theme.good)
                Button(L("移除"), role: .destructive) { store.remove(pack) }
            }
        }
    }

    private func isBad(_ state: ModelStore.State) -> Bool { if case .failed = state { true } else { false } }

    private func detail(_ store: ModelStore, _ state: ModelStore.State) -> String {
        let size = Int64(store.size(pack)).formatted(.byteCount(style: .file))
        return switch state {
        case .missing, .ready: L("%@，占 %@，免费。", store.models(pack).first?.title ?? "", size)
        case .loading(let part): L("正在下载 %d%%，共 %@", Int(part * 100), size)
        case .preparing: L("正在为这台 Mac 做准备，只需要一次，大约一两分钟。")
        case .failed(let text): text
        }
    }
}

/// Said where a Mac cannot write notes itself.
struct TooSmallNotice: View {
    @Environment(Processor.self) private var processor
    var body: some View {
        Text(L("这台 Mac 有 %d GB 内存，不够运行能写好笔记的模型（至少 16 GB）。可以在这里做字幕，笔记用 Key 来写。", processor.models.machine.memory))
            .font(.system(size: 12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Settings

struct AISettings: View {
    @Environment(Processor.self) private var processor
    @State private var isAdding = false

    var body: some View {
        Form {
            Section { ForEach(Job.allCases) { JobRow(job: $0) } } header: { Text(L("每件事用哪个 AI")) }
            Section {
                CloudRow(owner: .gemini, title: "Gemini", detail: L("云端，按用量付费。只有它能看整段视频。"))
                CloudRow(owner: .openAI, title: "OpenAI", detail: L("云端，按用量付费。"))
                if processor.models.machine.writer == nil { TooSmallNotice() } else { ModelRow(pack: .writing) }
                ModelRow(pack: .speech)
                ForEach(processor.connections.listed) { ServiceRow(service: $0) }
                Button(L("添加其他服务…")) { isAdding = true }
            } header: { Text(L("可以选的 AI")) } footer: {
                Text(L("用云端的 AI 时，字幕和选出的截图会直接发给它，由它做字幕时还会发送声音；用这台 Mac 或本地 App 时，内容不离开你的电脑。Key 只存在这台 Mac 的钥匙串里。"))
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped).frame(height: 700)
        .looksForServices(processor.connections)
        .sheet(isPresented: $isAdding) { AddService() }
    }
}

// MARK: - Guide

/// Shown at the first start: looks at the Mac, and asks for the one thing it cannot decide itself.
struct SetupGuide: View {
    @Environment(AppSettings.self) private var settings
    @Environment(Processor.self) private var processor
    @Environment(\.dismiss) private var dismiss
    @State private var choice: String?
    @State private var isChosen = false

    private var store: ModelStore { processor.models }
    private var canWriteHere: Bool { store.machine.writer != nil }
    /// Downloads the choice needs that have not begun.
    private var missing: [ModelPack] {
        let needed: [ModelPack] = switch picked { case ModelChoice.gemini: []; case ModelChoice.mac: [.speech, .writing]; default: [.speech] }
        return needed.filter { !store.isReady($0) && store.states[$0]?.isBusy != true }
    }
    private var picked: String { choice ?? (canWriteHere ? ModelChoice.mac : ModelChoice.gemini) }
    /// Programs that are running and have a model that can write.
    private var running: [Service] { processor.connections.listed.filter { service in service.id == choice || processor.connections.models(service).contains { $0.can(.notes) } } }

    private func title(_ source: String) -> String {
        switch source {
        case ModelChoice.gemini: "Gemini"
        case ModelChoice.openAI: "OpenAI"
        case ModelChoice.mac: L("这台 Mac")
        default: processor.connections.service(source)?.name ?? source
        }
    }
    private func symbol(_ source: String) -> String {
        switch source { case ModelChoice.gemini: "sparkle"; case ModelChoice.openAI: "hexagon"; case ModelChoice.mac: "laptopcomputer"; default: "shippingbox" }
    }
    private func pitch(_ source: String) -> String {
        switch source {
        case ModelChoice.gemini: L("能看整段视频，也能做字幕。需要 Google 的 Key，按用量付费。")
        case ModelChoice.openAI: L("用 GPT 写笔记，字幕在这台 Mac 上识别。需要 Key，按用量付费。")
        case ModelChoice.mac: L("免费，内容不离开这台 Mac。更慢，笔记也比云端简单。")
        default: L("已经连上。用你在里面装好的模型写笔记。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(isChosen ? title(picked) : L("谁来写笔记？")).font(.system(size: 20, weight: .semibold))
                Text(isChosen ? instructions : L("已识别这台 Mac：%@，%d GB 内存。随时可以在设置里换。", store.machine.chip, store.machine.memory))
                    .font(.system(size: 13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 16)
            if isChosen { details } else { choices }
            HStack {
                if isChosen {
                    Button(L("返回")) { isChosen = false }
                    if !missing.isEmpty { Button(L("以后再说")) { finish() } }
                } else { Button(L("以后再说")) { finish() } }
                Spacer()
                if isChosen, !missing.isEmpty {
                    Button(missing.count > 1 ? L("全部下载") : L("下载")) { missing.forEach(store.download) }.keyboardShortcut(.defaultAction).buttonStyle(.main)
                } else if isChosen {
                    Button(L("完成")) { finish() }.keyboardShortcut(.defaultAction).buttonStyle(.main)
                } else {
                    Button(L("继续")) { choose() }.keyboardShortcut(.defaultAction).buttonStyle(.main)
                }
            }
            .buttonStyle(.soft)
            .padding(.horizontal, 24).padding(.vertical, 18)
        }
        .buttonStyle(.smallSoft)
        .frame(width: 540)
        .background(Theme.canvas)
        .onAppear { if settings.isSetUp { choice = settings.choice(.notes).source } }
        .looksForServices(processor.connections)
    }

    private var choices: some View {
        VStack(spacing: 8) {
            ForEach([ModelChoice.mac] + running.map(\.id) + [ModelChoice.gemini, ModelChoice.openAI], id: \.self) { provider in
                let works = provider != ModelChoice.mac || canWriteHere
                Button { choice = provider } label: {
                    HStack(spacing: 14) {
                        Image(systemName: symbol(provider)).font(.system(size: 17)).foregroundStyle(Theme.muted).frame(width: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title(provider)).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.ink)
                            Text(works ? pitch(provider) : L("需要至少 16 GB 内存。这台 Mac 仍然可以做字幕。")).font(.system(size: 12.5)).foregroundStyle(Theme.muted)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: picked == provider ? "largecircle.fill.circle" : "circle").font(.system(size: 15)).foregroundStyle(picked == provider ? Theme.ink : Theme.muted)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(Theme.surface, in: .rect(cornerRadius: Theme.radius))
                    .overlay { RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(picked == provider ? Theme.ink : Theme.line, lineWidth: picked == provider ? 1.5 : 1) }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain).disabled(!works).opacity(works ? 1 : 0.55)
                .accessibilityAddTraits(picked == provider ? .isSelected : [])
            }
        }
        .padding(.horizontal, 24)
    }

    private var instructions: String {
        switch picked {
        case ModelChoice.mac: L("需要下载两个模型，型号已经按这台 Mac 选好。可以先关掉这个窗口，下载会继续。")
        case ModelChoice.gemini: L("填好 Key 就能用，字幕也由它来做。")
        default: L("笔记由它来写。字幕在这台 Mac 上识别，需要下载一个模型。")
        }
    }

    private var details: some View {
        Form {
            Section {
                switch picked {
                case ModelChoice.gemini: CloudRow(owner: .gemini, title: "Gemini API Key", detail: L("只存在这台 Mac 的钥匙串里"), startsOpen: true)
                case ModelChoice.openAI: CloudRow(owner: .openAI, title: "OpenAI API Key", detail: L("只存在这台 Mac 的钥匙串里"), startsOpen: true)
                case ModelChoice.mac: ModelRow(pack: .writing, isInGuide: true)
                default: JobRow(job: .notes, others: [.questions, .translation], source: picked)
                }
            } header: { if picked != ModelChoice.gemini { Text(L("笔记")) } }
            if picked != ModelChoice.gemini { Section(L("字幕")) { ModelRow(pack: .speech, isInGuide: true) } }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
    }

    private func choose() {
        // Looking in again changes nothing that was set one by one.
        if settings.isSetUp, settings.choice(.notes).source == picked { isChosen = true; return }
        if [ModelChoice.gemini, ModelChoice.openAI, ModelChoice.mac].contains(picked) {
            for job in [Job.notes, .questions, .translation] { settings.choose(.usual(picked, for: job), for: job) }
        } else if let service = processor.connections.service(picked) {
            // Pictures matter most.
            let models = processor.connections.models(service).filter { $0.can(.notes) }
            if let model = models.first(where: { $0.abilities?.seesPictures == true }) ?? models.first {
                for job in [Job.notes, .questions, .translation] { processor.connections.choose(ModelChoice(source: picked, model: model.id), for: job) }
            }
        }
        // Someone with a Gemini key keeps the better subtitles.
        settings.choose(picked == ModelChoice.gemini || picked != ModelChoice.mac && settings.apiKey != nil ? .usual(ModelChoice.gemini, for: .subtitles) : .here, for: .subtitles)
        isChosen = true
        processor.setupChanged()
    }

    private func finish() {
        settings.isSetUp = true
        dismiss()
    }
}

/// Says what is still missing before notes can be made.
struct SetupNotice: View {
    @Environment(AppModel.self) private var model
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let loading = ModelPack.allCases.contains { processor.models.states[$0]?.isBusy == true }
        HStack(spacing: 12) {
            Image(systemName: loading ? "arrow.down.circle" : "wand.and.rays").foregroundStyle(Theme.muted)
            Text(text(loading)).font(.system(size: 12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(loading ? L("查看") : L("去设置")) { model.showsSetup = true }.buttonStyle(.smallSoft)
        }
        .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 10)
        .background(Theme.soft, in: .rect(cornerRadius: Theme.panel))
    }

    private func text(_ loading: Bool) -> String {
        if loading { return L("正在下载模型，好了会自动继续生成字幕和笔记。") }
        return processor.ai(.notes) == nil ? L("选好写笔记的 AI 后才能生成笔记。截图不需要。") : L("还差做字幕的模型，下载后就能开始。")
    }
}

/// Downloads that go on while the app is used.
struct DownloadPanel: View {
    @Environment(Processor.self) private var processor

    var body: some View {
        let busy = ModelPack.allCases.filter { processor.models.states[$0]?.isBusy == true }
        if !busy.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(busy) { pack in
                    let state = processor.models.states[pack] ?? .missing
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 2) {
                            Text(pack == .speech ? L("字幕模型") : L("笔记模型")).font(.label).foregroundStyle(Theme.ink)
                            Spacer()
                            if case .loading(let part) = state { Text("\(Int(part * 100))%").font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.muted) }
                        }
                        if case .loading(let part) = state { ProgressLine(fraction: part) } else { Text(L("准备中")).font(.system(size: 11)).foregroundStyle(Theme.muted) }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(Theme.soft, in: .rect(cornerRadius: Theme.panel))
        }
    }
}
