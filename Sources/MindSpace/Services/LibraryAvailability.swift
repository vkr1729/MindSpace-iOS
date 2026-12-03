import Foundation
import Observation

/// Snapshot of which media files are on disk and how much space they use, so
/// views never touch the file system while rendering. The Library alone used
/// to stat every session of every course on each render, and Today walked the
/// whole multi-GB library to show one notice.
///
/// Refreshed off the main thread on launch/foreground (files can arrive via
/// Finder or the Files app while the app is backgrounded), after downloads,
/// and on manual rescans. Playback and sync still check the disk directly.
@MainActor
@Observable
public final class LibraryAvailability {
    public static let shared = LibraryAvailability()

    public private(set) var availablePaths: Set<String> = []
    public private(set) var totalSizeBytes: Int64 = 0
    /// False until the first scan finishes, so "library is empty" UI doesn't
    /// flash on launch for users who do have content.
    public private(set) var hasScanned = false

    @ObservationIgnored private var scanTask: Task<Void, Never>?

    public init() {}

    public func isAvailable(_ relativePath: String) -> Bool {
        availablePaths.contains(relativePath)
    }

    /// Whether every session, attached video, and intro video is on disk.
    public func isCourseAvailable(_ course: CatalogCourse) -> Bool {
        if let intro = course.introVideo, !isAvailable(intro.relativePath) {
            return false
        }
        return course.sessions.allSatisfy { session in
            isAvailable(session.relativePath)
                && (session.videoAttachments ?? []).allSatisfy { isAvailable($0.relativePath) }
        }
    }

    /// Records a file installed by a download without rescanning the library.
    public func markAvailable(_ relativePath: String, sizeBytes: Int64) {
        guard !availablePaths.contains(relativePath) else { return }
        availablePaths.insert(relativePath)
        totalSizeBytes += max(0, sizeBytes)
    }

    /// Rescans the library directory in the background.
    public func refresh() {
        scanTask?.cancel()
        let root = LibraryPathResolver.shared.libraryDirectoryURL
        scanTask = Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                Self.scan(root: root)
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.availablePaths != snapshot.paths {
                self.availablePaths = snapshot.paths
            }
            if self.totalSizeBytes != snapshot.bytes {
                self.totalSizeBytes = snapshot.bytes
            }
            if !self.hasScanned {
                self.hasScanned = true
            }
        }
    }

    /// Relative paths (as used in the catalog) of every regular file under
    /// `root`, plus their total size.
    nonisolated static func scan(root: URL) -> (paths: Set<String>, bytes: Int64) {
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else {
            return ([], 0)
        }
        var paths = Set<String>()
        var bytes: Int64 = 0
        while let relativePath = enumerator.nextObject() as? String {
            guard let attributes = enumerator.fileAttributes,
                  attributes[.type] as? FileAttributeType == .typeRegular else { continue }
            paths.insert(relativePath)
            bytes += (attributes[.size] as? NSNumber)?.int64Value ?? 0
        }
        return (paths, bytes)
    }
}
