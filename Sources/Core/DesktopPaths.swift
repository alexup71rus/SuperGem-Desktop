import Foundation

enum DesktopPaths {
    static let root: URL = {
        #if DEBUG
        let name = "SuperGem Desktop Debug"
        #else
        let name = "SuperGem Desktop"
        #endif
        return URL.applicationSupportDirectory.appendingPathComponent(name, isDirectory: true)
    }()
}

struct DesktopCompute: Sendable {
    enum Mode: String, CaseIterable, Sendable {
        case cpu = "CPU"
        case gpu = "GPU"
        case hybrid = "CPU + GPU"

        var usesGPU: Bool { self != .cpu }
        var usesCPUThreads: Bool { self != .gpu }
    }

    private static let modePreferencePrefix = "local.compute."

    static func mode(for modelID: String, defaults: UserDefaults = .standard) -> Mode {
        defaults.string(forKey: modePreferencePrefix + modelID).flatMap(Mode.init(rawValue:)) ?? .gpu
    }

    static func setMode(_ mode: Mode, for modelID: String, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: modePreferencePrefix + modelID)
    }

    static let maximum = max(1, ProcessInfo.processInfo.activeProcessorCount)
    static let defaultThreads = min(8, maximum)
    private static let preference = "local.cpuThreads"

    let mode: Mode
    let threads: Int32

    init(mode: Mode = .gpu, threads: Int = defaultThreads) {
        self.mode = mode
        self.threads = Int32(min(max(1, threads), Self.maximum))
    }

    static func load(for modelID: String, defaults: UserDefaults = .standard) -> Self {
        let mode = mode(for: modelID, defaults: defaults)
        // Keep the old global setting as the fallback, including for Metal's CPU work.
        let legacy = defaults.integer(forKey: preference)
        let fallback = (1...maximum).contains(legacy) ? legacy : defaultThreads
        let value = defaults.integer(forKey: preference + "." + modelID)
        return Self(mode: mode, threads: mode.usesCPUThreads && value > 0 ? value : fallback)
    }

    static func setThreads(_ count: Int, for modelID: String, defaults: UserDefaults = .standard) {
        guard (1...maximum).contains(count) else { return }
        defaults.set(count, forKey: preference + "." + modelID)
    }
}
