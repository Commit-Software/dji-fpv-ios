import FPVKit
import Foundation
import SwiftUI

/// A session as it is kept on the phone: the edit, and a way back to the folders it reads from.
struct Saved: Codable {
    var session: Session
    var bookmarks: [Data]
    /// For a folder inside the app's own Documents, its path there (the bookmark is then empty).
    /// The app's folder moves when the app is updated, so a bookmark to it would not last.
    var local: [String?]?
}

/// The sessions on this device. The recordings themselves stay where they were picked from
/// (a card, a drive, a folder in Files); only the edit is stored.
@MainActor
public final class Store: ObservableObject {
    @Published public var sessions: [Session] = []
    @Published public var busy: String?
    @Published public var problem: String?
    private let folder: URL
    private var open: Set<URL> = []
    private var working = false

    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    /// Where recordings copied off cards and devices are kept. It shows in Files under the app's name.
    static let library = documents.appendingPathComponent("Recordings")

    /// Add a line to Documents/fpv-log.txt (kept short: it starts again past 200 KB).
    static func log(_ line: String) {
        let file = documents.appendingPathComponent("fpv-log.txt")
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if size == 0 || size > 200_000 { try? Data().write(to: file) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    private static func local(_ root: URL) -> String? {
        let (path, base) = (root.standardizedFileURL.path, documents.standardizedFileURL.path + "/")
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : nil
    }

    public init() {
        folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("sessions")
        // Sound files added to videos are kept here, so an edit still has its sound when the original is gone.
        Places.music = Store.documents.appendingPathComponent("Music")
        if let music = Places.music { try? FileManager.default.createDirectory(at: music, withIntermediateDirectories: true) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
    }

    private func file(_ id: String) -> URL { folder.appendingPathComponent(id + ".json") }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        sessions = files.filter { $0.pathExtension == "json" }.compactMap { load($0) }.sorted { $0.created > $1.created }
    }

    private func load(_ url: URL) -> Session? {
        guard let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        var session = saved.session
        session.roots = saved.bookmarks.enumerated().compactMap { index, bookmark in
            if let local = saved.local?[index] {
                let root = Store.documents.appendingPathComponent(local)
                if FileManager.default.fileExists(atPath: root.path) { return root }
                // The day's folder may have been renamed since: look for it by its date.
                let parts = local.split(separator: "/").map(String.init)
                guard parts.count >= 2, parts[0] == Store.library.lastPathComponent, parts[1].count >= 10 else { return root }
                return parts.dropFirst(2).reduce(dayFolder(Store.library, day: String(parts[1].prefix(10)))) { $0.appendingPathComponent($1) }
            }
            var stale = false
            guard let root = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale) else { return nil }
            if open.insert(root).inserted { _ = root.startAccessingSecurityScopedResource() }
            return root
        }
        guard session.roots.count == saved.bookmarks.count else { return nil }
        session.relocate() // a folder inside may have been renamed since
        session.dedupe()   // and the same recording may have been copied to the phone twice
        return session
    }

    /// Whether the session's recordings can be read now: a card or drive may have been unplugged.
    func reachable(_ session: Session) -> Bool {
        session.flights.contains { f in session.clip(f.clip).map { FileManager.default.isReadableFile(atPath: session.url($0).path) } ?? false }
    }

    func save(_ session: Session) {
        let local = session.roots.map(Store.local)
        let bookmarks = session.roots.enumerated().compactMap { index, root in local[index] != nil ? Data() : try? root.bookmarkData() }
        guard bookmarks.count == session.roots.count,
              let data = try? JSONEncoder().encode(Saved(session: session, bookmarks: bookmarks, local: local)) else { return }
        try? data.write(to: file(session.id), options: .atomic)
        if let i = sessions.firstIndex(where: { $0.id == session.id }) { sessions[i] = session } else { sessions.insert(session, at: 0) }
    }

    func delete(_ session: Session) {
        try? FileManager.default.removeItem(at: file(session.id))
        sessions.removeAll { $0.id == session.id }
    }

    /// An id no session has yet, so a second edit of the same day does not replace the first.
    func freeID(_ wanted: String) -> String {
        var id = wanted, n = 2
        while sessions.contains(where: { $0.id == id }) { (id, n) = ("\(wanted)-\(n)", n + 1) }
        return id
    }

    func access(_ roots: [URL]) {
        for root in roots where open.insert(root).inserted { _ = root.startAccessingSecurityScopedResource() }
    }

    /// Run a long job, showing what it is doing and any problem it ends with.
    func work<T: Sendable>(_ start: String, _ job: @escaping @Sendable (@escaping @Sendable (String) -> Void) async throws -> T) async -> T? {
        (busy, working) = (start, true)
        defer { (busy, working) = (nil, false) }
        do {
            return try await Task.detached(priority: .userInitiated) {
                try await job { line in Task { @MainActor in if self.working { self.busy = line } } }
            }.value
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }
}
