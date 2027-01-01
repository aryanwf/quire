import XCTest
@testable import QuireCore

/// Runs the update against a copy of LiveContainer's folder layout in a temporary folder.
final class InstallerTests: TemporaryFolderTestCase {
    private let appFolder = "Documents/Applications/\(bundleID)_custom.app"
    private let dataFolder = "Documents/Data"

    override func setUpWithError() throws {
        try super.setUpWithError()
        try writePlist(info(version: "1.0.0", build: "10"), to: "\(appFolder)/Info.plist")
        try write("old binary", to: "\(appFolder)/App")
        try writePlist(["LCDataUUID": "DATA", "LCPatchRevision": 7, "customSetting": true], to: "\(appFolder)/LCAppInfo.plist")
        try write("contract", to: "\(dataFolder)/Application/DATA/Library/Application Support/Documents/1/Working/a.pdf")
        try write("settings", to: "\(dataFolder)/Application/DATA/Library/Preferences/\(bundleID).plist")
        try write("another app", to: "Documents/Applications/com.example.other.app/Other")
    }

    private func info(version: String, build: String, id: String = bundleID) -> [String: Any] {
        ["CFBundleIdentifier": id, "CFBundleExecutable": "App", "CFBundleShortVersionString": version, "CFBundleVersion": build]
    }

    private func environment(home: String? = nil, multitask: Bool = false, bundle: String? = nil, runningID: String = bundleID) -> LiveContainerEnvironment {
        LiveContainerEnvironment(
            lcHomePath: home ?? folder.path,
            lpHomePath: multitask ? "/somewhere" : nil,
            hasLCRuntime: true,
            isLiveProcessFlag: false,
            isSharedAppFlag: false,
            appGroupPath: nil,
            hostScheme: "livecontainer",
            bundleURL: folder.appendingPathComponent(bundle ?? appFolder),
            runningBundleID: runningID
        )
    }

    private func stageNewApp(_ plist: [String: Any]? = nil) throws -> URL {
        let staging = environment().stagingFolder.lastPathComponent
        let path = "Documents/Applications/\(staging)/Payload/App.app"
        try writePlist(plist ?? info(version: "2.0.0", build: "20"), to: "\(path)/Info.plist")
        try write("new binary", to: "\(path)/App")
        try write("icon", to: "\(path)/LCAppIconLight.png")
        return folder.appendingPathComponent(path)
    }

    private func install(_ newApp: URL, move: ((URL, URL) throws -> Void)? = nil) throws {
        let environment = environment()
        _ = try BundleInstaller.validate(newApp: newApp, manifest: manifest(), environment: environment, expectedID: bundleID, log: log)
        let current = try BundleInstaller.locateCurrentBundle(environment: environment, log: log)
        try BundleInstaller.prepare(newApp: newApp, current: current, environment: environment, log: log)
        try BundleInstaller.swap(newApp: newApp, current: current, backup: environment.backupFolder, log: log, move: move ?? { try FileManager.default.moveItem(at: $0, to: $1) })
    }

    private func plist(_ path: String) -> [String: Any]? {
        BundleInstaller.readPlist(folder.appendingPathComponent(path))
    }

    // MARK: Swap

    func testUpdateReplacesOnlyTheApp() throws {
        let data = try snapshot(dataFolder)
        let otherApp = try snapshot("Documents/Applications/com.example.other.app")
        try install(stageNewApp())

        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("\(appFolder)/App")), Data("new binary".utf8))
        XCTAssertEqual(plist("\(appFolder)/Info.plist")?["CFBundleVersion"] as? String, "20")
        let record = plist("\(appFolder)/LCAppInfo.plist")
        XCTAssertEqual(record?["LCPatchRevision"] as? Int, -1)
        XCTAssertEqual(record?["LCDataUUID"] as? String, "DATA")
        XCTAssertEqual(record?["customSetting"] as? Bool, true)
        XCTAssertEqual(record?.count, 3)
        XCTAssertFalse(exists("\(appFolder)/LCAppIconLight.png"))
        XCTAssertEqual(try snapshot(dataFolder), data)
        XCTAssertEqual(try snapshot("Documents/Applications/com.example.other.app"), otherApp)
        XCTAssertFalse(environment().backupFolder.lastPathComponent.hasSuffix(".app"), "LiveContainer would list it as an app")
    }

    func testNextLaunchRemovesOnlyTheLeftovers() throws {
        try install(stageNewApp())
        let data = try snapshot(dataFolder)
        let app = try snapshot(appFolder)
        BundleInstaller.cleanupLeftovers(environment: environment(), log: log)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("Documents/Applications").path)
        XCTAssertEqual(Set(names), ["\(bundleID)_custom.app", "com.example.other.app"])
        XCTAssertEqual(try snapshot(appFolder), app)
        XCTAssertEqual(try snapshot(dataFolder), data)
    }

    func testFailedSecondRenameRestoresTheOldApp() throws {
        let app = try snapshot(appFolder)
        let data = try snapshot(dataFolder)
        let newApp = try stageNewApp()
        var moves = 0
        assertUpdateError(try install(newApp) { source, target in
            moves += 1
            if moves == 2 {
                // Leave a half-moved app behind, as an interrupted move would.
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try FileManager.default.moveItem(at: source, to: target)
        }, { if case .swapFailed(_, rolledBack: true) = $0 { return true } else { return false } })
        XCTAssertEqual(moves, 3)
        XCTAssertEqual(try snapshot(appFolder), app)
        XCTAssertEqual(try snapshot(dataFolder), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: environment().backupFolder.path))
        XCTAssertNoThrow(try install(newApp), "a retry must work")
    }

    func testFailedFirstRenameChangesNothing() throws {
        let app = try snapshot(appFolder)
        assertUpdateError(try install(stageNewApp()) { _, _ in throw CocoaError(.fileWriteNoPermission) }, {
            if case .swapFailed(_, rolledBack: true) = $0 { return true } else { return false }
        })
        XCTAssertEqual(try snapshot(appFolder), app)
    }

    func testFailedRollbackIsReportedAndKeepsTheBackup() throws {
        let app = try snapshot(appFolder)
        var moves = 0
        assertUpdateError(try install(stageNewApp()) { source, target in
            moves += 1
            guard moves == 1 else { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.moveItem(at: source, to: target)
        }, { if case .swapFailed(_, rolledBack: false) = $0 { return true } else { return false } })
        XCTAssertEqual(try snapshot("Documents/Applications/\(environment().backupFolder.lastPathComponent)"), app)
    }

    func testStaleBackupIsReplaced() throws {
        try write("ancient", to: "Documents/Applications/\(environment().backupFolder.lastPathComponent)/App")
        try install(stageNewApp())
        XCTAssertEqual(try Data(contentsOf: environment().backupFolder.appendingPathComponent("App")), Data("old binary".utf8))
    }

    // MARK: Validation

    func testRefusesAnotherAppOrVersion() throws {
        assertUpdateError(try install(stageNewApp(info(version: "2.0.0", build: "20", id: "com.example.evil"))), {
            if case .bundleIDMismatch = $0 { return true } else { return false }
        })
        assertUpdateError(try install(stageNewApp(info(version: "2.0.0", build: "19"))), {
            if case .versionMismatch = $0 { return true } else { return false }
        })
        let newApp = try stageNewApp()
        assertUpdateError(try BundleInstaller.validate(newApp: newApp, manifest: manifest(bundleID: "com.example.evil"), environment: environment(), expectedID: bundleID, log: log), {
            if case .bundleIDMismatch = $0 { return true } else { return false }
        })
        try FileManager.default.removeItem(at: newApp.appendingPathComponent("App"))
        assertUpdateError(try install(newApp), { if case .invalidBundle = $0 { return true } else { return false } })
    }

    func testKeepsLiveContainersBundleIDWhenItIsInUse() throws {
        try writePlist(info(version: "1.0.0", build: "10", id: "com.kdt.livecontainer"), to: "\(appFolder)/Info.plist")
        try writePlist(["doUseLCBundleId": true, "LCOrignalBundleIdentifier": bundleID, "LCPatchRevision": 7], to: "\(appFolder)/LCAppInfo.plist")
        let environment = environment(runningID: "com.kdt.livecontainer")
        let newApp = try stageNewApp()
        XCTAssertNoThrow(try BundleInstaller.validate(newApp: newApp, manifest: manifest(), environment: environment, expectedID: bundleID, log: log))
        try BundleInstaller.prepare(newApp: newApp, current: environment.bundleURL, environment: environment, log: log)
        XCTAssertEqual(BundleInstaller.readPlist(newApp.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String, "com.kdt.livecontainer")
    }

    // MARK: Environment

    func testOnlySomeSettingsFixTheFilePicker() {
        XCTAssertFalse(LiveContainerEnvironment.lacksFilePickerFix(nil))
        XCTAssertTrue(LiveContainerEnvironment.lacksFilePickerFix([:]))
        XCTAssertTrue(LiveContainerEnvironment.lacksFilePickerFix(["fixFilePickerNew": false, "doSymlinkInbox": true]))
        XCTAssertFalse(LiveContainerEnvironment.lacksFilePickerFix(["fixFilePickerNew": true]))
        XCTAssertFalse(LiveContainerEnvironment.lacksFilePickerFix(["doUseLCBundleId": true]))
    }

    func testWhereUpdatesAreAllowed() throws {
        XCTAssertNoThrow(try environment().requireSelfUpdatable())
        assertUpdateError(try environment(home: "/elsewhere").requireSelfUpdatable(), {
            if case .unexpectedLocation = $0 { return true } else { return false }
        })
        assertUpdateError(try environment(multitask: true).requireSelfUpdatable(), { $0 == .multitaskMode })
        let outside = LiveContainerEnvironment(
            lcHomePath: nil, lpHomePath: nil, hasLCRuntime: false, isLiveProcessFlag: false, isSharedAppFlag: false,
            appGroupPath: nil, hostScheme: "", bundleURL: folder.appendingPathComponent(appFolder), runningBundleID: bundleID
        )
        assertUpdateError(try outside.requireSelfUpdatable(), { $0 == .notInLiveContainer })
    }

    func testAppWithoutALiveContainerRecordIsLeftAlone() throws {
        try FileManager.default.removeItem(at: folder.appendingPathComponent("\(appFolder)/LCAppInfo.plist"))
        let app = try snapshot(appFolder)
        assertUpdateError(try install(stageNewApp()), { if case .invalidBundle = $0 { return true } else { return false } })
        XCTAssertEqual(try snapshot(appFolder), app)
    }
}
