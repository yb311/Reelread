import Foundation

/// For work that waits: for Apple's recognizers, for another program or for a decoder. Swift has only one
/// thread for tasks per core, and those recognizers use the same threads inside. Were all of them held by
/// tasks waiting for a result, nothing could ever go on. This work therefore gets threads of its own.
enum Waiting {
    private static let queue = DispatchQueue(label: "waiting", attributes: .concurrent)

    static func run<T: Sendable>(_ quality: DispatchQoS = .userInitiated, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in queue.async(qos: quality) { done.resume(with: Result(catching: work)) } }
    }

    static func run<T: Sendable>(_ quality: DispatchQoS = .userInitiated, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in queue.async(qos: quality) { done.resume(returning: work()) } }
    }
}
