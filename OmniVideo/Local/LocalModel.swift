import Foundation

/// The models that can run on this Mac. Their files are listed in ModelFiles.swift.
enum LocalModel: String, CaseIterable, Sendable {
    /// Whisper, turns speech into text.
    case speech
    /// Tells voices apart.
    case speakers
    /// Write notes and answer questions, from small to large.
    case gemmaE4B, gemma12B, gemma26B

    struct File: Sendable {
        let repository: String, revision: String, path: String, name: String, size: Int, sha256: String
        init(_ repository: String, _ revision: String, _ path: String, as name: String, _ size: Int, _ sha256: String) {
            (self.repository, self.revision, self.path, self.name, self.size, self.sha256) = (repository, revision, path, name, size, sha256)
        }
    }

    var title: String {
        switch self {
        case .speech: "Whisper large-v3"
        case .speakers: "SpeakerKit"
        case .gemmaE4B: "Gemma 4 E4B"
        case .gemma12B: "Gemma 4 12B"
        case .gemma26B: "Gemma 4 26B"
        }
    }

    var files: [File] { Self.files[self] ?? [] }
    var size: Int { files.reduce(0) { $0 + $1.size } }
}

/// What this Mac has, and which models suit it. The choice is not up to the user: a model that is
/// too large makes the whole Mac crawl, and a smaller one than necessary writes worse notes.
struct Machine: Sendable, Equatable {
    var chip: String
    /// In GB.
    var memory: Int

    static let current = Machine(chip: read("machdep.cpu.brand_string"), memory: Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded()))

    private static func read(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        guard size > 1 else { return "Mac" }
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname(name, &bytes, &size, nil, 0)
        return String(cString: bytes)
    }

    /// The model that writes notes, or nil where none that is good enough fits beside other apps.
    var writer: LocalModel? {
        switch memory {
        case ..<16: nil
        case ..<24: .gemmaE4B
        case ..<32: .gemma12B
        default: .gemma26B
        }
    }
}
