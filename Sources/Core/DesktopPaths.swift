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

enum DesktopCompute {
    enum Mode: String, CaseIterable, Sendable {
        case cpu = "CPU"
        case gpu = "GPU"

        var usesGPU: Bool { self == .gpu }
    }

    private static let modePreferencePrefix = "local.compute."

    static func mode(for modelID: String, defaults: UserDefaults = .standard) -> Mode {
        defaults.string(forKey: modePreferencePrefix + modelID).flatMap(Mode.init(rawValue:)) ?? .cpu
    }

    static func setMode(_ mode: Mode, for modelID: String, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: modePreferencePrefix + modelID)
    }

    static let maximum = max(1, ProcessInfo.processInfo.activeProcessorCount)
    static let defaultThreads = min(8, maximum)
    static let preference = "local.cpuThreads"

    static var threads: Int32 {
        let value = UserDefaults.standard.integer(forKey: preference)
        return Int32((1...maximum).contains(value) ? value : defaultThreads)
    }
}
