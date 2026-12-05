import FPVKit
import SwiftUI

/// A card or device the app has been shown once, so it is known again when plugged in.
struct Device: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var bookmark: Data
    /// The newest day copied from it. Days from then on are copied without asking.
    var lastDay: String?
}

/// The cards and devices the app knows, which are plugged in now, and the copying.
@MainActor
final class Devices: ObservableObject {
    struct Copying { var device: String; var progress: CopyProgress? }

    @Published var known: [Device] = []
    @Published var plugged: [String: [CardDay]] = [:]
    @Published var copying: Copying?
    @Published var choosing: Device?
    @Published var note: String?
    @Published var problem: String?
    @Published var days: [LibraryDay] = []
    @Published var free: Int64 = 0
    /// Told when folders on the phone were renamed, so open edits can find their recordings again.
    var onMoved: (() -> Void)?
    let library: URL
    private let file: URL
    private var urls: [String: URL] = [:]
    private var job: Task<Void, Never>?

    init() {
        library = Store.library
        file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("devices.json")
        known = (try? JSONDecoder().decode([Device].self, from: Data(contentsOf: file))) ?? []
        refresh()
        // Earlier versions filed goggle recordings by the date on the file; put those right.
        let library = library
        Task { if await Task.detached(operation: { await refile(library) }).value > 0 { refresh() } }
        #if DEBUG
        // For trying the copy screens in the simulator, which has no USB: FPV_FAKE_DEVICE is a folder
        // treated as a plugged-in card.
        if let path = ProcessInfo.processInfo.environment["FPV_FAKE_DEVICE"] {
            let url = URL(fileURLWithPath: path)
            let device = Device(id: "fake", name: "Test card", bookmark: Data())
            known = [device]; urls["fake"] = url
            Task {
                await look(device)
                if ProcessInfo.processInfo.environment["FPV_FAKE_COPY"] != nil {
                    copy(device, days: plugged[device.id] ?? [])
                } else { arrived(device) }
            }
        }
        #endif
    }

    private func keep() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(known).write(to: file, options: .atomic)
    }

    func refresh() {
        days = libraryDays(library)
        free = freeSpace(at: library)
    }

    /// The name to offer for a folder that was picked: the card's own name when it has one.
    static func name(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeIsInternalKey])
        if values?.volumeIsInternal != true, let name = values?.volumeLocalizedName, !name.isEmpty { return name }
        return url.lastPathComponent
    }

    /// Remember a folder that was just picked and offer what is on it.
    func add(_ url: URL, name: String) async {
        _ = url.startAccessingSecurityScopedResource()
        guard let bookmark = try? url.bookmarkData() else {
            problem = "That folder could not be remembered. You can still pick it each time."
            return
        }
        let device = Device(id: UUID().uuidString, name: folderName(name), bookmark: bookmark)
        known.append(device)
        urls[device.id] = url
        keep()
        await look(device)
        choosing = device
    }

    /// Rename a device, and its folder in every day already copied.
    func rename(_ device: Device, name: String) {
        let new = folderName(name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let i = known.firstIndex(where: { $0.id == device.id }), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, new != device.name else { return }
        renameDeviceFolders(library, from: device.name, to: new)
        known[i].name = new
        keep()
        refresh()
        onMoved?()
        Task { await look(known[i]) }
    }

    func forget(_ device: Device) {
        urls.removeValue(forKey: device.id)?.stopAccessingSecurityScopedResource()
        plugged[device.id] = nil
        known.removeAll { $0.id == device.id }
        keep()
    }

    private func look(_ device: Device) async {
        guard let url = urls[device.id] else { return }
        let (library, name) = (library, device.name)
        plugged[device.id] = await Task.detached { await inventory(url, library: library, device: name) }.value
    }

    /// See which known devices are plugged in. Called every few seconds while the first screen shows.
    func check() async {
        guard copying == nil else { return }
        for device in known {
            if let url = urls[device.id] {
                if (try? url.checkResourceIsReachable()) != true {
                    url.stopAccessingSecurityScopedResource()
                    urls[device.id] = nil
                    plugged[device.id] = nil
                }
                continue
            }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: device.bookmark, bookmarkDataIsStale: &stale) else { continue }
            let open = url.startAccessingSecurityScopedResource()
            guard (try? url.checkResourceIsReachable()) == true else {
                if open { url.stopAccessingSecurityScopedResource() }
                continue
            }
            urls[device.id] = url
            if stale, let fresh = try? url.bookmarkData(), let i = known.firstIndex(where: { $0.id == device.id }) {
                known[i].bookmark = fresh
                keep()
            }
            await look(device)
            arrived(device)
        }
    }

    /// A known device was just plugged in: copy what is new, or ask the first time.
    private func arrived(_ device: Device) {
        guard copying == nil, let found = plugged[device.id] else { return }
        if let last = device.lastDay {
            let new = found.filter { $0.day >= last && !$0.missing.isEmpty }
            if !new.isEmpty { copy(device, days: new) }
        } else if choosing == nil, found.contains(where: { !$0.missing.isEmpty }) {
            choosing = device
        }
    }

    /// `label`, when given, names the folders of the days copied ("2026-11-15 Back yard").
    func copy(_ device: Device, days chosen: [CardDay], label: String = "") {
        let files = chosen.flatMap(\.missing)
        guard copying == nil, !files.isEmpty else { return }
        Store.log("copy: starting \(files.count) files, \(size(files.reduce(0) { $0 + $1.bytes }))")
        (copying, note, problem) = (Copying(device: device.name), nil, nil)
        awake(true)
        job = Task {
            defer { copying = nil; awake(false); refresh() }
            do {
                // A detached task is not cancelled with the one that waits on it, so Stop passes it on.
                let work = Task.detached(priority: .userInitiated) {
                    try await FPVKit.copy(files) { p in Task { @MainActor in if self.copying != nil { self.copying?.progress = p } } }
                }
                let n = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                if let i = known.firstIndex(where: { $0.id == device.id }), let newest = chosen.map(\.day).max() {
                    known[i].lastDay = max(newest, known[i].lastDay ?? "")
                    keep()
                }
                if !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    for day in chosen { _ = try? renameDayFolder(dayFolder(library, day: day.day), label: label) }
                    onMoved?()
                }
                Store.log("copy: done \(n) files")
                note = "Copied \(n) files from \(device.name). You can unplug it now."
            } catch is CancellationError {
                note = "Stopped. What was copied whole is kept; the rest is copied next time."
            } catch {
                Store.log("copy: error \(error)")
                problem = error.localizedDescription
            }
            await look(device)
        }
    }

    func stop() { job?.cancel() }

    /// Remove a day's copies from the phone. The cards and devices they came from are not touched.
    /// Give a day's folder a label. Edits already made from it find it again by its date.
    func rename(_ day: LibraryDay, label: String) {
        do { try renameDayFolder(day.folder, label: label) } catch { problem = error.localizedDescription }
        refresh()
        onMoved?()
    }

    func remove(_ day: LibraryDay) {
        try? FileManager.default.removeItem(at: day.folder)
        refresh()
        Task { for device in known { await look(device) } }
    }

    private func awake(_ on: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = on
        #endif
    }
}

/// Choose which days to copy from a device.
struct ChooseDays: View {
    @ObservedObject var devices: Devices
    let device: Device
    @State private var chosen: Set<String> = []
    @State private var ready = false
    @State private var label = ""
    @Environment(\.dismiss) private var dismiss

    private var found: [CardDay] { devices.plugged[device.id] ?? [] }
    private var picked: [CardDay] { found.filter { chosen.contains($0.day) } }
    private var need: Int64 { picked.reduce(0) { $0 + $1.missingBytes } }

    var body: some View {
        List {
            if found.isEmpty {
                Text("No recordings were found on it.")
            }
            Section {
                TextField("Name for the folder (optional)", text: $label)
            } footer: {
                Text("The folder is named for its day. A name here is added after the date, such as \"Back yard\". You can also name it later.")
            }
            Section {
                ForEach(found) { day in
                    if day.missing.isEmpty {
                        HStack {
                            Text(day.day)
                            Spacer()
                            Text("on the phone").foregroundStyle(.secondary)
                        }
                    } else {
                        Toggle(isOn: Binding(get: { chosen.contains(day.day) },
                                             set: { on in if on { chosen.insert(day.day) } else { chosen.remove(day.day) } })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(day.day)
                                Text("\(day.missing.count) files to copy, \(size(day.missingBytes))").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } footer: {
                Text("Chosen: \(size(need)). Free on the phone: \(size(devices.free)). Nothing on \(device.name) is changed or removed. From now on, newer days are copied by themselves when you plug it in.")
            }
        }
        .navigationTitle(device.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Not now") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Copy") { devices.copy(device, days: picked, label: label); dismiss() }.disabled(need == 0)
            }
        }
        .onAppear {
            guard !ready else { return }
            ready = true
            // The newest day is ticked the first time; after that, everything newer than what was copied.
            let waiting = found.filter { !$0.missing.isEmpty }
            if let last = device.lastDay { chosen = Set(waiting.filter { $0.day >= last }.map(\.day)) }
            else if let newest = waiting.first { chosen = [newest.day] }
        }
    }
}
