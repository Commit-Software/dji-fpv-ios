import AVFoundation
import Foundation

// Copying recordings off a card or a device plugged into the phone. Only ever reads the card:
// nothing on it is changed or removed.

private let copySuffixes: Set<String> = ["mp4", "mov", "osv", "lrf"]
private let stamp = try! NSRegularExpression(pattern: #"(?<!\d)(20\d{2})(\d{2})(\d{2})\d{6}(?!\d)"#)

/// One recording on a card, and where its copy goes on the phone.
public struct CardFile: Sendable, Hashable {
    public var from: URL
    public var to: URL
    public var bytes: Int64
    public var copied: Bool
}

/// A day's recordings on a card.
public struct CardDay: Sendable, Identifiable, Hashable {
    public var day: String
    public var files: [CardFile]
    public var id: String { day }
    public var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    public var missing: [CardFile] { files.filter { !$0.copied } }
    public var missingBytes: Int64 { missing.reduce(0) { $0 + $1.bytes } }
}

/// The day a recording was made: from the time in its name when it has one (the cameras write it there),
/// otherwise from when the file was last written. A pure function, so it can be tested.
public func fileDay(name: String, modified: Date?) -> String? {
    let range = NSRange(name.startIndex..., in: name)
    if let m = stamp.firstMatch(in: name, range: range) {
        let part = { (i: Int) in (name as NSString).substring(with: m.range(at: i)) }
        if let month = Int(part(2)), let d = Int(part(3)), (1...12).contains(month), (1...31).contains(d) {
            return "\(part(1))-\(part(2))-\(part(3))"
        }
    }
    return modified.map(day)
}

/// The day a recording was made, reading the recording itself when its name does not say. The goggles name
/// theirs DJI_0001.MOV, and the date on the file is no guide: copying a file to another drive resets it.
public func mediaDay(_ url: URL, modified: Date?) async -> String? {
    if let named = fileDay(name: url.lastPathComponent, modified: nil) { return named }
    if let made = try? await asset(url).load(.creationDate)?.load(.dateValue) { return day(made) }
    return modified.map(day)
}

/// Move copies that were filed under the wrong day (by the date on the file) to the day they were recorded.
/// Returns how many were moved.
@discardableResult
public func refile(_ library: URL) async -> Int {
    let manager = FileManager.default
    guard let walker = manager.enumerator(at: library, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return 0 }
    var files: [URL] = []
    while let url = walker.nextObject() as? URL { files.append(url) }
    var moved = 0
    for url in files where copySuffixes.contains(url.pathExtension.lowercased()) && fileDay(name: url.lastPathComponent, modified: nil) == nil {
        let device = url.deletingLastPathComponent()
        let name = device.deletingLastPathComponent().lastPathComponent
        // Only folders still named for a day are put right; one renamed away from its date is left as it is.
        guard datePrefix.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil else { continue }
        guard let right = await mediaDay(url, modified: nil), right != String(name.prefix(10)) else { continue }
        let to = dayFolder(library, day: right).appendingPathComponent(device.lastPathComponent).appendingPathComponent(url.lastPathComponent)
        guard !manager.fileExists(atPath: to.path) else { continue }
        try? manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? manager.moveItem(at: url, to: to)) != nil { moved += 1 }
    }
    // Folders left empty by the move.
    for day in (try? manager.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? [] {
        for device in (try? manager.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []
        where ((try? manager.contentsOfDirectory(atPath: device.path)) ?? ["x"]).filter({ !$0.hasPrefix(".") }).isEmpty {
            try? manager.removeItem(at: device)
        }
        if ((try? manager.contentsOfDirectory(atPath: day.path)) ?? ["x"]).filter({ !$0.hasPrefix(".") }).isEmpty { try? manager.removeItem(at: day) }
    }
    return moved
}

private let datePrefix = try! NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}"#)

/// The day a folder of copies holds. A folder is named for its day and may carry a label after it
/// ("2026-11-15 Back yard"), so it can be renamed and still be found. A folder renamed in Files to
/// something with no date in it is recognised by the recordings inside.
public func day(ofFolder folder: URL) -> String? {
    let name = folder.lastPathComponent
    if datePrefix.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil { return String(name.prefix(10)) }
    guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
    while let url = walker.nextObject() as? URL {
        if copySuffixes.contains(url.pathExtension.lowercased()), let found = fileDay(name: url.lastPathComponent, modified: nil) { return found }
    }
    return nil
}

/// The folder holding a day's copies: the one already there for that day, whatever its label, or a new plain one.
public func dayFolder(_ library: URL, day wanted: String) -> URL {
    let folders = (try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    let named = folders.sorted { $0.lastPathComponent < $1.lastPathComponent }
    return named.first { $0.lastPathComponent.hasPrefix(wanted) } ?? named.first { day(ofFolder: $0) == wanted }
        ?? library.appendingPathComponent(wanted)
}

/// Give a day's folder a label, or take it away with an empty one. The date stays at the front.
@discardableResult
public func renameDayFolder(_ folder: URL, label: String) throws -> URL {
    guard let day = day(ofFolder: folder) else { throw FPVError("That folder cannot be renamed.") }
    let clean = folderName(label.trimmingCharacters(in: .whitespacesAndNewlines))
    let name = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? day : "\(day) \(clean)"
    let to = folder.deletingLastPathComponent().appendingPathComponent(name)
    guard to.lastPathComponent != folder.lastPathComponent else { return folder }
    guard !FileManager.default.fileExists(atPath: to.path) else { throw FPVError("There is already a folder called \(name).") }
    try FileManager.default.moveItem(at: folder, to: to)
    return to
}

/// The label after the date in a day folder's name, if it has one.
public func label(ofFolder folder: URL) -> String {
    let name = folder.lastPathComponent
    guard name.count > 10, day(ofFolder: folder).map(name.hasPrefix) == true else { return "" }
    return String(name.dropFirst(10)).trimmingCharacters(in: .whitespaces)
}

/// A name that is safe as a folder name.
public func folderName(_ name: String) -> String {
    let clean = name.map { $0.isLetter || $0.isNumber || "-_ .".contains($0) ? $0 : "-" }
    let text = String(clean).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    return text.isEmpty ? "Card" : text
}

/// What is on a card, by day, newest first, with what is already on the phone marked.
/// Copies go to `library/<day>/<device>/<file name>`.
public func inventory(_ root: URL, library: URL, device: String) async -> [CardDay] {
    guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                      options: [.skipsHiddenFiles]) else { return [] }
    var days: [String: [CardFile]] = [:]
    // What is already on the phone for each day, by file name, wherever in the day's folder it sits:
    // the day folder and the device folders inside it can be renamed without anything being copied twice.
    var folders: [String: URL] = [:]
    var have: [String: [String: Int]] = [:]
    func known(_ day: String) -> (URL, [String: Int]) {
        if let folder = folders[day] { return (folder, have[day] ?? [:]) }
        let folder = dayFolder(library, day: day)
        var sizes: [String: Int] = [:]
        if let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
            while let url = walker.nextObject() as? URL {
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { sizes[url.lastPathComponent] = size }
            }
        }
        (folders[day], have[day]) = (folder, sizes)
        return (folder, sizes)
    }
    var found: [URL] = []
    while let url = walker.nextObject() as? URL { found.append(url) }
    for url in found {
        guard copySuffixes.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, size > 0,
              let day = await mediaDay(url, modified: values.contentModificationDate) else { continue }
        let (folder, sizes) = known(day)
        let to = folder.appendingPathComponent(folderName(device)).appendingPathComponent(url.lastPathComponent)
        days[day, default: []].append(CardFile(from: url, to: to, bytes: Int64(size), copied: sizes[url.lastPathComponent] == size))
    }
    return days.map { CardDay(day: $0.key, files: $0.value.sorted { $0.from.lastPathComponent < $1.from.lastPathComponent }) }
        .sorted { $0.day > $1.day }
}

public struct CopyProgress: Sendable {
    public var name: String
    public var index: Int
    public var count: Int
    public var done: Int64
    public var total: Int64
    public var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
}

/// Room left where the library is, in bytes.
public func freeSpace(at url: URL) -> Int64 {
    var folder = url
    while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" { folder.deleteLastPathComponent() }
    let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    return max(values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeAvailableCapacity ?? 0))
}

public func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

/// Copy the files that are not on the phone yet. Each lands under a temporary name and is only given
/// its real name once whole, so a copy that is stopped or unplugged never leaves half a recording.
/// Returns how many were copied.
@discardableResult
public func copy(_ files: [CardFile], spare: Int64 = 2_000_000_000,
                 progress: @escaping @Sendable (CopyProgress) -> Void = { _ in }) async throws -> Int {
    let todo = files.filter { !$0.copied }
    guard let first = todo.first else { return 0 }
    let total = todo.reduce(0) { $0 + $1.bytes }
    let free = freeSpace(at: first.to)
    guard free >= total + spare else {
        throw FPVError("These recordings take \(size(total)) and the phone has \(size(free)) free. Pick fewer days, or make room first.")
    }
    var done: Int64 = 0
    for (index, file) in todo.enumerated() {
        try Task.checkCancellation()
        let manager = FileManager.default
        try manager.createDirectory(at: file.to.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = file.to.appendingPathExtension("part")
        try? manager.removeItem(at: part)
        manager.createFile(atPath: part.path, contents: nil)
        do {
            let (reader, writer) = (try FileHandle(forReadingFrom: file.from), try FileHandle(forWritingTo: part))
            defer { try? reader.close(); try? writer.close() }
            var written: Int64 = 0
            while true {
                try Task.checkCancellation()
                let more: Bool = try autoreleasepool {
                    guard let chunk = try reader.read(upToCount: 8 << 20), !chunk.isEmpty else { return false }
                    try writer.write(contentsOf: chunk)
                    written += Int64(chunk.count)
                    return true
                }
                if !more { break }
                progress(CopyProgress(name: file.from.lastPathComponent, index: index, count: todo.count, done: done + written, total: total))
            }
            guard written == file.bytes else { throw FPVError("\(file.from.lastPathComponent) could not be read whole. Is the device still plugged in?") }
        } catch {
            try? manager.removeItem(at: part)
            throw error
        }
        if let dates = try? manager.attributesOfItem(atPath: file.from.path) {
            let keep = dates.filter { $0.key == .creationDate || $0.key == .modificationDate }
            try? manager.setAttributes(keep, ofItemAtPath: part.path)
        }
        try? manager.removeItem(at: file.to)
        try manager.moveItem(at: part, to: file.to)
        done += file.bytes
    }
    return todo.count
}

/// The days of recordings kept on the phone, newest first.
public struct LibraryDay: Identifiable, Sendable {
    public var day: String
    public var folder: URL
    public var bytes: Int64
    public var files: Int
    public var id: String { folder.lastPathComponent }
    /// The folder's name: the day, and its label when it has one.
    public var name: String { folder.lastPathComponent }
}

public func libraryDays(_ library: URL) -> [LibraryDay] {
    let folders = (try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    return folders.compactMap { folder -> LibraryDay? in
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return nil }
        var (bytes, files) = (Int64(0), 0)
        while let url = walker.nextObject() as? URL {
            guard copySuffixes.contains(url.pathExtension.lowercased()), let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { continue }
            bytes += Int64(size)
            if url.pathExtension.lowercased() != "lrf" { files += 1 }
        }
        guard files > 0, let day = day(ofFolder: folder) else { return nil }
        return LibraryDay(day: day, folder: folder, bytes: bytes, files: files)
    }.sorted { ($0.day, $0.name) > ($1.day, $1.name) }
}

/// The folders to read for one day's edit: that day and the days either side, because a camera whose
/// clock is set to another time zone files its recordings under the day before or after.
public func libraryRoots(_ library: URL, day: String) -> [URL] {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    guard let date = f.date(from: day) else { return [dayFolder(library, day: day)] }
    return [0, -1, 1].map { dayFolder(library, day: f.string(from: date.addingTimeInterval(Double($0) * 86400))) }
        .filter { FileManager.default.fileExists(atPath: $0.path) }
}

/// Rename a device's folder inside every day ("Ventoy" to "Quad"). A day that already has a folder
/// with the new name is left alone. Returns how many folders were renamed.
@discardableResult
public func renameDeviceFolders(_ library: URL, from old: String, to new: String) -> Int {
    guard old != new else { return 0 }
    let manager = FileManager.default
    var done = 0
    for day in (try? manager.contentsOfDirectory(at: library, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] {
        let (from, to) = (day.appendingPathComponent(old), day.appendingPathComponent(new))
        guard manager.fileExists(atPath: from.path), !manager.fileExists(atPath: to.path) else { continue }
        if (try? manager.moveItem(at: from, to: to)) != nil { done += 1 }
    }
    return done
}

extension Session {
    /// Find recordings again after a folder they sit in was renamed. Each recording that is no longer
    /// where the edit expects it is looked for by its file name inside the same picked folder, and
    /// everything in the edit that points at it is moved over. Returns whether anything changed.
    @discardableResult
    public mutating func relocate() -> Bool {
        var moved: [String: String] = [:]
        var index: [Int: [String: String]] = [:] // per root: file name to its path inside
        for i in clips.indices {
            let clip = clips[i]
            guard clip.root < roots.count, !FileManager.default.fileExists(atPath: url(clip).path) else { continue }
            if index[clip.root] == nil {
                let base = roots[clip.root].standardizedFileURL.path
                var found: [String: String] = [:]
                if let walker = FileManager.default.enumerator(at: roots[clip.root], includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    while let url = walker.nextObject() as? URL {
                        let path = url.standardizedFileURL.path
                        guard path.hasPrefix(base) else { continue }
                        found[url.lastPathComponent] = String(path.dropFirst(base.count).drop { $0 == "/" })
                    }
                }
                index[clip.root] = found
            }
            guard let rel = index[clip.root]?[clip.name] else { continue }
            clips[i].rel = rel
            if let proxy = clip.proxy { clips[i].proxy = index[clip.root]?[(proxy as NSString).lastPathComponent] ?? proxy }
            moved[clip.id] = clips[i].id
        }
        guard !moved.isEmpty else { return false }
        let new = { (id: String) in moved[id] ?? id }
        for i in flights.indices {
            flights[i].clip = new(flights[i].clip)
            if let osd = flights[i].osd { flights[i].osd?.clip = new(osd.clip) }
        }
        if var pilot {
            for i in pilot.shots.indices { pilot.shots[i].clip = new(pilot.shots[i].clip) }
            for key in pilot.views.keys {
                guard var view = pilot.views[key] else { continue }
                for i in view.frames.indices { view.frames[i].clip = new(view.frames[i].clip) }
                pilot.views[key] = view
            }
            self.pilot = pilot
        }
        return true
    }
}

extension Session {
    /// Repair an edit that holds the same recording twice. The second copy is dropped, anything that
    /// pointed at it is moved to the first, and a camera recording placed twice is placed once.
    /// Returns whether anything changed.
    @discardableResult
    public mutating func dedupe() -> Bool {
        var first: [String: String] = [:], moved: [String: String] = [:]
        for clip in clips {
            let key = sameRecording(clip)
            if let kept = first[key] { moved[clip.id] = kept } else { first[key] = clip.id }
        }
        var changed = !moved.isEmpty
        let new = { (id: String) in moved[id] ?? id }
        clips.removeAll { moved[$0.id] != nil }
        var flown: Set<String> = []
        flights = flights.compactMap { flight in
            var flight = flight
            flight.clip = new(flight.clip)
            if let osd = flight.osd { flight.osd?.clip = new(osd.clip) }
            return flown.insert(flight.clip).inserted ? flight : nil
        }
        if var pilot {
            var placed: Set<String> = []
            let before = pilot.shots.count
            pilot.shots = pilot.shots.compactMap { shot in
                var shot = shot
                shot.clip = new(shot.clip)
                return placed.insert(shot.clip).inserted ? shot : nil
            }
            changed = changed || pilot.shots.count != before
            for key in pilot.views.keys {
                guard var view = pilot.views[key] else { continue }
                for i in view.frames.indices { view.frames[i].clip = new(view.frames[i].clip) }
                pilot.views[key] = view
            }
            self.pilot = pilot
        }
        return changed
    }
}

// MARK: Storage

/// One device's folder inside a day, and the recordings in it.
public struct StoredFolder: Identifiable, Sendable {
    public var url: URL
    public var files: [StoredFile]
    public var id: String { url.path }
    public var name: String { url.lastPathComponent }
    public var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
}

public struct StoredFile: Identifiable, Sendable {
    public var url: URL
    public var bytes: Int64
    public var id: String { url.path }
    public var name: String { url.lastPathComponent }
    public init(url: URL, bytes: Int64) { (self.url, self.bytes) = (url, bytes) }
}

/// What a day's folder holds, device folder by device folder.
public func stored(in day: URL) -> [StoredFolder] {
    let manager = FileManager.default
    let inside = (try? manager.contentsOfDirectory(at: day, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
    func files(_ folder: URL) -> [StoredFile] {
        guard let walker = manager.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
        var found: [StoredFile] = []
        while let url = walker.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
            found.append(StoredFile(url: url, bytes: Int64(values.fileSize ?? 0)))
        }
        return found.sorted { $0.name < $1.name }
    }
    var folders = inside.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        .map { StoredFolder(url: $0, files: files($0)) }
    // Recordings lying loose in the day's folder are shown as one group too.
    let loose = inside.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true }
        .compactMap { url in (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { StoredFile(url: url, bytes: Int64($0)) } }
    if !loose.isEmpty { folders.append(StoredFolder(url: day, files: loose.sorted { $0.name < $1.name })) }
    return folders.filter { !$0.files.isEmpty }.sorted { $0.name < $1.name }
}

/// The copies that are not needed: within one day, a file with the same name and size as one already
/// seen. The first of each, in path order, is the one kept.
public func extraCopies(_ library: URL) -> [StoredFile] {
    var extra: [StoredFile] = []
    for day in libraryDays(library) {
        var seen: Set<String> = []
        for file in stored(in: day.folder).flatMap(\.files).sorted(by: { $0.url.path < $1.url.path }) {
            if !seen.insert("\(file.name.lowercased())|\(file.bytes)").inserted { extra.append(file) }
        }
    }
    return extra
}

/// Delete files or folders on the phone, then any folder that is left empty. Returns the bytes freed.
@discardableResult
public func removeStored(_ urls: [URL], library: URL) -> Int64 {
    let manager = FileManager.default
    var freed: Int64 = 0
    for url in urls {
        if let walker = manager.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            while let inside = walker.nextObject() as? URL { freed += Int64((try? inside.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        }
        freed += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        try? manager.removeItem(at: url)
    }
    for day in (try? manager.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? [] {
        for folder in (try? manager.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []
        where ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? ["x"]).filter({ !$0.hasPrefix(".") }).isEmpty {
            try? manager.removeItem(at: folder)
        }
        if ((try? manager.contentsOfDirectory(atPath: day.path)) ?? ["x"]).filter({ !$0.hasPrefix(".") }).isEmpty { try? manager.removeItem(at: day) }
    }
    return freed
}
