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
    static let maximum = max(1, ProcessInfo.processInfo.activeProcessorCount)
    static let defaultThreads = min(8, maximum)
    static let preference = "local.cpuThreads"

    static var threads: Int32 {
        let value = UserDefaults.standard.integer(forKey: preference)
        return Int32((1...maximum).contains(value) ? value : defaultThreads)
    }
}
