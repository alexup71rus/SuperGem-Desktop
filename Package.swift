// swift-tools-version: 5.10
import PackageDescription
import Foundation

let kiwix = Context.packageDirectory + "/Vendor/CoreKiwix.xcframework/macos-arm64_x86_64"
let sdk = ProcessInfo.processInfo.environment["SDKROOT"] ?? "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
let xml = sdk + "/usr/include/libxml2"
let package = Package(
    name: "SuperGemDesktop",
    platforms: [.macOS("15.0")],
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.21")
    ],
    targets: [
        .binaryTarget(name: "llama", path: "Vendor/llama.xcframework"),
        .target(
            name: "KiwixBridge", path: "Bridge",
            cxxSettings: [.unsafeFlags(["-I", kiwix + "/Headers", "-I", xml, "-fobjc-arc"])],
            linkerSettings: [.unsafeFlags([kiwix + "/merged.a"]), .linkedLibrary("xml2"), .linkedLibrary("z")]
        ),
        .executableTarget(
            name: "SuperGemDesktop", dependencies: ["llama", "KiwixBridge", "ZIPFoundation"],
            path: "Sources",
            swiftSettings: [.unsafeFlags(["-Xcc", "-I" + xml])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "DesktopTests", dependencies: ["SuperGemDesktop"], path: "Tests", resources: [.copy("MCPHTTPFixture.py")],
                    swiftSettings: [.unsafeFlags(["-Xcc", "-I" + xml])])
    ],
    cxxLanguageStandard: .cxx17
)
