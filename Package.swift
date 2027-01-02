// swift-tools-version:5.9
import Foundation
import PackageDescription

// The parts of the app that need no Apple UI framework, as a package, so `swift test` covers them on Linux.
// The app itself is built from project.yml and compiles the same files.
//
// Linux only: with QUIRE_CORE (a build of core/) and QUIRE_DEPS (its libraries, by absolute path) set, the engine's
// Swift side is built and tested as well.
let environment = ProcessInfo.processInfo.environment
let engine: (core: String, libraries: String)? = environment["QUIRE_CORE"].flatMap { core in
    environment["QUIRE_DEPS"].map { (core, $0) }
}
let engineLinking: [LinkerSetting] = engine.map { engine in
    let archives = ["qpdf", "harfbuzz-subset", "harfbuzz", "freetype", "jpeg", "z"].map { "\(engine.libraries)/lib/lib\($0).a" }
    return [
        .unsafeFlags(["\(engine.core)/libquire_core.a"] + archives + [
            "-L\(engine.libraries)/pdfium/lib", "-Xlinker", "-rpath", "-Xlinker", "\(engine.libraries)/pdfium/lib"
        ]),
        .linkedLibrary("pdfium"), .linkedLibrary("stdc++")
    ]
} ?? [.linkedLibrary("z")]

let package = Package(
    name: "QuireCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"4.0.0")
    ],
    targets: [
        .systemLibrary(name: "CZlib", path: "Tests/CZlib"),
        .systemLibrary(name: "CQuireCore", path: "core/include"),
        .target(
            name: "QuireCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .target(name: "CZlib", condition: .when(platforms: [.linux]))
            ] + (engine == nil ? [] : ["CQuireCore"]),
            path: "Quire",
            exclude: [
                "App", "Features", "Resources",
                "Core/Update/KeychainStore.swift", "Core/Update/LiveContainerRuntime.swift", "Core/Update/ReleaseNotes.swift",
                "Core/Update/UpdateDiagnostics.swift", "Core/Update/UpdateManager.swift",
                "Core/Signing/HostPermissions.swift", "Core/Signing/KeychainSignatureKeys.swift",
                "DesignSystem/AppColor.swift", "DesignSystem/Appearance.swift", "DesignSystem/AppFont.swift", "DesignSystem/Components.swift",
                "DesignSystem/FloatingSurface.swift",
                "DesignSystem/Haptics.swift", "DesignSystem/Metrics.swift", "DesignSystem/Motion.swift"
            ] + (engine == nil ? ["Core/Engine", "Core/Editor"] : []),
            sources: [
                "Core/Support",
                "Core/Documents",
                "Core/Marks",
                "Core/Forms",
                "Core/Signing",
                "Core/Update/AppVersion.swift",
                "Core/Update/AssetDownloader.swift",
                "Core/Update/BundleInstaller.swift",
                "Core/Update/FileHasher.swift",
                "Core/Update/GitHubReleaseClient.swift",
                "Core/Update/LiveContainerEnvironment.swift",
                "Core/Update/UpdateConfig.swift",
                "Core/Update/UpdateError.swift",
                "Core/Update/UpdateLog.swift",
                "Core/Update/UpdateManifest.swift",
                "Core/Update/UpdateSchedule.swift",
                "Core/Update/ZipExtractor.swift",
                "DesignSystem/Palette.swift"
            ] + (engine == nil ? [] : ["Core/Engine", "Core/Editor"]),
            linkerSettings: engineLinking
        ),
        .testTarget(name: "QuireCoreTests", dependencies: ["QuireCore"], path: "Tests/QuireCoreTests")
    ] + (engine == nil ? [] : [
        .testTarget(name: "QuireEngineTests", dependencies: ["QuireCore"], path: "Tests/QuireEngineTests", exclude: ["make_fixtures.py"])
    ]),
    swiftLanguageVersions: [.v5]
)
