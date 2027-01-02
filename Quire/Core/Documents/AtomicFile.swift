import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Replaces a file in one step: readers see the old file or the new one, never half of either, even after a crash.
enum AtomicFile {
    static let draftPrefix = ".draft-"

    static func write(_ data: Data, to target: URL) throws {
        try replace(target) { draft in try data.write(to: draft) }
    }

    static func copy(_ source: URL, to target: URL) throws {
        try replace(target) { draft in
            try FileManager.default.copyItem(at: source, to: draft)
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: draft.path)
        }
    }

    /// Within one folder.
    static func move(_ source: URL, to target: URL) throws {
        guard rename(source.path, target.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
    }

    private static func replace(_ target: URL, writing write: (URL) throws -> Void) throws {
        // Same folder, because a rename is only atomic within one volume.
        let draft = target.deletingLastPathComponent().appendingPathComponent(draftPrefix + UUID().uuidString)
        do {
            try write(draft)
            let handle = try FileHandle(forUpdating: draft)
            try handle.synchronize()
            try handle.close()
            try move(draft, to: target)
        } catch {
            try? FileManager.default.removeItem(at: draft)
            throw error
        }
    }
}
