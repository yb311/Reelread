import Foundation
import Observation

/// Knows which AIs are there to choose from: finds programs that run models on this Mac, asks
/// services for their models, and tries out those that do not say what they can do.
@MainActor @Observable
final class Connections {
    enum State: Equatable {
        case looking, absent, needsKey
        case ready([ServiceModel])
        case failed(String)
    }
    enum Trial: Equatable { case running, failed(String) }

    private(set) var states: [String: State] = [:]
    private(set) var trials: [ModelChoice: Trial] = [:]
    /// A choice was made, or became usable.
    @ObservationIgnored var changed: () -> Void = {}

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let transport: (_ name: String, _ isLocal: Bool) -> AITransport
    /// As they described themselves when last asked.
    private var found: [String: Service] = [:]

    init(settings: AppSettings, transport: @escaping (String, Bool) -> AITransport) {
        self.settings = settings
        self.transport = transport
    }

    // MARK: Services

    /// Those that were added or used, and programs that are usually looked for.
    private var all: [Service] {
        let kept = settings.services
        return Service.known.map { known in kept.first { $0.id == known.id } ?? known }.filter { known in !kept.contains { $0.id != known.id && $0.address == known.address } }
            + kept.filter { service in !Service.known.contains { $0.id == service.id } }
    }

    /// The two best known are always listed, so that it is clear they can be used.
    var listed: [Service] {
        all.filter { service in
            if ["ollama", "lmStudio"].contains(service.id) || settings.services.contains(where: { $0.id == service.id }) { return true }
            switch states[service.id] { case .ready, .needsKey: return true; default: return false }
        }.map { found[$0.id] ?? $0 }
    }

    func isAdded(_ service: Service) -> Bool { !Service.known.contains { $0.id == service.id } }

    func models(_ service: Service) -> [ServiceModel] { if case .ready(let models) = states[service.id] { models } else { [] } }

    func service(_ id: String) -> Service? { found[id] ?? settings.service(id) }

    /// Asks all of them, or only those that did not answer last time.
    func look(onlyMissing: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            for service in all {
                if onlyMissing { if case .ready = states[service.id] { continue }; if !service.isLocal { continue } }
                group.addTask { @MainActor in await self.look(at: service) }
            }
        }
    }

    func look(at service: Service) async {
        if states[service.id] == nil { states[service.id] = .looking }
        let state: State
        do { state = .ready(accept(try await directory(service, settings.key(.service(service.id)) ?? "").look(at: service))) } catch let error as AIError {
            state = switch error.kind {
            case .invalidKey: .needsKey
            case .network: service.isLocal ? .absent : .failed(error.localizedDescription)
            // Something else is using the address.
            default: isAdded(service) ? (service.models.isEmpty ? .failed(error.localizedDescription) : .ready(service.models.map { ServiceModel(id: $0) })) : .absent
            }
        } catch { return }
        if states[service.id] != state { states[service.id] = state }
    }

    private func directory(_ service: Service, _ key: String) -> ServiceDirectory { ServiceDirectory(key: key, transport: transport(service.name, service.isLocal)) }

    private func accept(_ answer: ServiceDirectory.Found) -> [ServiceModel] {
        let service = answer.service
        found[service.id] = service
        if settings.services.contains(where: { $0.id == service.id }) { settings.keep(service) }
        var wasUnusable = false
        // What a program says now counts, for instance after it was started again with more room.
        for model in answer.models {
            let choice = ModelChoice(source: service.id, model: model.id)
            guard let new = model.abilities, let old = settings.abilities(choice), old != new else { continue }
            settings.setAbilities(new, of: choice)
            wasUnusable = true
        }
        if wasUnusable { changed() }
        return answer.models + service.models.filter { name in !answer.models.contains { $0.id == name } }.map { ServiceModel(id: $0) }
    }

    /// Raised when a service answers but does not say which models it has.
    struct NeedsModelName: Error {}

    func add(address: String, key: String, model: String = "") async throws -> Service {
        let address = Service.tidied(address), model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        var service = Service(name: URL(string: address)?.host() ?? address, address: address)
        guard service.url != nil else { throw AIError(kind: .server, detail: L("地址写得不对"), provider: address) }
        if service.isLocal, let port = service.url?.port { service.name += ":\(port)" }
        if let same = all.first(where: { $0.address == address }) { (service.id, service.name, service.kind) = (same.id, same.name, same.kind) }
        if !model.isEmpty { service.models = [model] }
        var models: [ServiceModel] = []
        do {
            let answer = try await directory(service, key).look(at: service)
            service = answer.service
            models = answer.models
        } catch let error as AIError where [.server, .badOutput].contains(error.kind) { if model.isEmpty { throw NeedsModelName() } }
        if models.isEmpty, model.isEmpty { throw NeedsModelName() }
        settings.keep(service)
        guard settings.setKey(key, for: .service(service.id)) else { throw AIError(kind: .server, detail: L("无法写入钥匙串，请重试。"), provider: service.name) }
        found[service.id] = settings.service(service.id)
        states[service.id] = .ready(models + service.models.filter { name in !models.contains { $0.id == name } }.map { ServiceModel(id: $0) })
        return service
    }

    func remove(_ service: Service) {
        settings.remove(service.id)
        (found[service.id], states[service.id]) = (nil, nil)
        for choice in trials.keys where choice.source == service.id { trials[choice] = nil }
        changed()
    }

    // MARK: Choosing

    func choose(_ choice: ModelChoice, for job: Job) {
        if let service = service(choice.source) {
            settings.keep(service)
            if let known = models(service).first(where: { $0.id == choice.model })?.abilities { settings.setAbilities(known, of: choice) }
            else if settings.abilities(choice) == nil { tryOut(choice) }
        }
        settings.choose(choice, for: job)
        changed()
    }

    /// Finds out with a few tiny requests what a model can do.
    func tryOut(_ choice: ModelChoice) {
        guard trials[choice] != .running, let service = service(choice.source), let url = service.url else { return }
        trials[choice] = .running
        let key = settings.key(.service(service.id)) ?? "", transport = transport(service.name, service.isLocal)
        Task {
            do {
                settings.setAbilities(try await ChatClient.probe(.init(base: url, key: key), model: choice.model, transport: transport), of: choice)
                trials[choice] = nil
                changed()
            } catch { trials[choice] = .failed(error.localizedDescription) }
        }
    }

    /// Why a model of a service cannot do the job. Nil if it can.
    func obstacle(_ job: Job, _ choice: ModelChoice) -> String? {
        guard let abilities = settings.abilities(choice) else {
            return switch trials[choice] {
            case .failed(let text): text
            case .running: L("正在试用这个模型…")
            case nil: L("还没有试过这个模型。")
            }
        }
        if job == .subtitles { return abilities.hears == true ? nil : L("这个模型听不了声音。") }
        if abilities.writes == false { return L("这个模型只能识别声音。") }
        guard let context = abilities.context, context < (job == .notes ? 12_000 : 7_000) else { return nil }
        return L("这个模型一次最多读 %d 个词元，不够用。请换一个，或在运行它的 App 里调大上下文长度。", context)
    }
}
