// swift-tools-version:5.9
import PackageDescription

// The parts of the app that need no Apple UI framework, as a package, so `swift test` covers them on Linux.
// The app itself is built from project.yml and compiles the same files.
let package = Package(
    name: "QuireCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"4.0.0")
    ],
    targets: [
        .systemLibrary(name: "CZlib", path: "Tests/CZlib"),
        .target(
            name: "QuireCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .target(name: "CZlib", condition: .when(platforms: [.linux]))
            ],
            path: "Quire",
            exclude: [
                "App", "Core/Engine", "Features", "Resources",
                "Core/Update/KeychainStore.swift", "Core/Update/LiveContainerRuntime.swift", "Core/Update/ReleaseNotes.swift",
                "Core/Update/UpdateDiagnostics.swift", "Core/Update/UpdateManager.swift",
                "DesignSystem/AppColor.swift", "DesignSystem/Appearance.swift", "DesignSystem/AppFont.swift", "DesignSystem/Components.swift",
                "DesignSystem/FloatingSurface.swift",
                "DesignSystem/Haptics.swift", "DesignSystem/Metrics.swift", "DesignSystem/Motion.swift"
            ],
            sources: [
                "Core/Support",
                "Core/Documents",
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
            ],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .testTarget(name: "QuireCoreTests", dependencies: ["QuireCore"], path: "Tests/QuireCoreTests")
    ],
    swiftLanguageVersions: [.v5]
)
