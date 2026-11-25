import AVFoundation
import FPVKit
import SwiftUI
import UniformTypeIdentifiers

/// The first screen: the flying days on this phone, each one tap from its editor, and the devices
/// their recordings are copied from.
struct VideosScreen: View {
    @ObservedObject var store: Store
    @ObservedObject var devices: Devices
    @Binding var path: [String]

    @State private var picking = false
    @State private var mode = Pick.device
    @State private var naming: URL?
    @State private var name = ""
    @State private var found: Found?
    @State private var renaming: LibraryDay?
    @State private var removing: LibraryDay?
    @State private var label = ""
    @State private var renamingDevice: Device?
    @State private var deviceName = ""
    @State private var opened = false
    @State private var storage = false

    /// What the folder picker is open for.
    enum Pick { case folders, device }

    /// What a scan of picked folders turned up, kept while the user chooses which day to edit.
    struct Found {
        var roots: [URL]
        var clips: [Clip]
        var days: [(String, Int)]
    }

    /// Edits made straight from picked folders, not from a day copied to the phone.
    private var loose: [Session] {
        let library = devices.library.standardizedFileURL.path
        return store.sessions.filter { !($0.roots.first?.standardizedFileURL.path.hasPrefix(library) ?? false) }
    }

    /// The page itself. The alerts and sheets are added in steps below, which keeps each piece small
    /// enough for the compiler.
    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                progress
                days
                deviceList
                folders
                storageRow
            }
            .padding(.horizontal, 16).padding(.bottom, 24)
        }
        .background(Color(white: 0.5).opacity(0.001)) // lets the whole area scroll
        .navigationTitle("FPV Studio")
        .navigationDestination(isPresented: $storage) { StorageScreen(devices: devices) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { (mode, picking) = (.device, true) } label: { Label("Copy from a device or card", systemImage: "externaldrive.badge.plus") }
                    Button { (mode, picking) = (.folders, true) } label: { Label("Edit folders without copying", systemImage: "folder") }
                    Button { storage = true } label: { Label("Manage storage", systemImage: "internaldrive") }
                } label: { Image(systemName: "plus.circle.fill").font(.title3) }
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            guard case .success(let roots) = result, let first = roots.first else { return }
            if mode == .device {
                _ = first.startAccessingSecurityScopedResource()
                (name, naming) = (Devices.name(for: first), first)
            } else {
                Task { await scanned(roots) }
            }
        }
    }

    private var named: some View {
        page
        .alert("What is this?", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $name)
            Button("Save") { if let url = naming { Task { await devices.add(url, name: name) } } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Give it a name you will know it by, such as Quad, Goggles, Action 4 or Osmo 360.")
        }
        .alert("Name this day", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Such as Back yard", text: $label)
            Button("Save") { if let renaming { devices.rename(renaming, label: label) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Leave it empty to show the date alone.")
        }
        .alert("Rename this device", isPresented: Binding(get: { renamingDevice != nil }, set: { if !$0 { renamingDevice = nil } })) {
            TextField("Name", text: $deviceName)
            Button("Save") { if let renamingDevice { devices.rename(renamingDevice, name: deviceName) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its folder in every day already copied is renamed too.")
        }
    }

    private var asked: some View {
        named
        .confirmationDialog("Remove \(removing.map(title) ?? "") from the phone?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove from the phone", role: .destructive) { if let removing { devices.remove(removing) } }
        } message: {
            Text("Only the copies on the phone go. The card or device they came from is not touched. Its video can no longer be edited.")
        }
        .confirmationDialog("Which day?", isPresented: Binding(get: { found != nil }, set: { if !$0 { found = nil } }), titleVisibility: .visible) {
            ForEach(found?.days ?? [], id: \.0) { day, flights in
                Button("\(day) (\(flights) flights)") { if let found { Task { await start(found, day: day, name: day) } } }
            }
        } message: {
            Text("These folders hold flights from more than one day.")
        }
    }

    var body: some View {
        asked
        .sheet(item: $devices.choosing) { device in
            NavigationStack { ChooseDays(devices: devices, device: device) }
        }
        .alert("That did not work", isPresented: Binding(get: { store.problem != nil || devices.problem != nil },
                                                          set: { if !$0 { store.problem = nil; devices.problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(store.problem ?? devices.problem ?? "")
        }
        #if DEBUG
        .task {
            // For trying the app in the simulator, which cannot tap: FPV_ROOTS holds folders on the Mac,
            // separated by colons; FPV_OPEN opens the first day or edit.
            guard !opened else { return }
            opened = true
            let env = ProcessInfo.processInfo.environment
            if env["FPV_STORAGE"] != nil { storage = true; return }
            if let roots = env["FPV_ROOTS"], store.sessions.isEmpty {
                await scanned(roots.split(separator: ":").map { URL(fileURLWithPath: String($0)) })
            } else if env["FPV_OPEN"] != nil {
                if let first = devices.days.first { await open(first) } else if let first = store.sessions.first { path = [first.id] }
            }
        }
        #endif
    }

    // MARK: Parts

    @ViewBuilder private var progress: some View {
        if let copying = devices.copying {
            BusyCard(title: "Copying from \(copying.device)",
                     detail: copying.progress.map { "File \($0.index + 1) of \($0.count) · \(size($0.done)) of \(size($0.total))" },
                     fraction: copying.progress?.fraction ?? 0, stop: { devices.stop() })
        }
        if let busy = store.busy { BusyCard(title: busy) }
        if let note = devices.note, devices.copying == nil {
            Card {
                HStack(alignment: .top) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.good)
                    Text(note).font(.subheadline)
                    Spacer()
                    Button { devices.note = nil } label: { Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(.secondary) }
                }
            }
        }
    }

    @ViewBuilder private var days: some View {
        Heading(title: "Flying days", detail: devices.days.isEmpty ? nil : "\(size(devices.free)) free")
        if devices.days.isEmpty {
            EmptyNote(icon: "airplane.departure", title: "No recordings on this phone yet",
                      text: "Plug your quad, goggles or camera into the phone and copy the day's recordings over. Then tap the day to edit it.") {
                Button { (mode, picking) = (.device, true) } label: { Label("Copy from a device", systemImage: "externaldrive.badge.plus") }
                    .buttonStyle(BigButtonStyle())
            }
        }
        ForEach(devices.days) { day in
            Button { Task { await open(day) } } label: { dayCard(day) }
                .buttonStyle(.plain)
                .disabled(store.busy != nil)
                .contextMenu { dayMenu(day) }
        }
    }

    private func dayCard(_ day: LibraryDay) -> some View {
        let session = session(for: day)
        return HStack(spacing: 12) {
            DayThumb(folder: day.folder)
                .frame(width: 112, height: 70)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(title(day)).font(.headline).lineLimit(1)
                Text(subtitle(day)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                if let session {
                    Chip(text: session.quick == true ? "Opened" : "Edited · \(clock(session.seconds))", icon: "scissors", color: Theme.good)
                } else {
                    Chip(text: "Tap to edit", icon: "play.fill")
                }
            }
            Spacer(minLength: 0)
            Menu { dayMenu(day) } label: {
                Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.secondary).frame(width: 36, height: 44)
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: Theme.corner))
    }

    @ViewBuilder private func dayMenu(_ day: LibraryDay) -> some View {
        Button { (label, renaming) = (FPVKit.label(ofFolder: day.folder), day) } label: { Label("Rename", systemImage: "pencil") }
        Button { storage = true } label: { Label("Show what is stored", systemImage: "internaldrive") }
        Button(role: .destructive) { removing = day } label: { Label("Remove from the phone", systemImage: "trash") }
    }

    @ViewBuilder private var deviceList: some View {
        Heading(title: "Devices")
        Card(padding: 4) {
            VStack(spacing: 0) {
                ForEach(devices.known) { device in
                    deviceRow(device)
                    Divider().padding(.leading, 52)
                }
                Button { (mode, picking) = (.device, true) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus").font(.body.weight(.semibold)).frame(width: 32, height: 32)
                            .background(Theme.accent.opacity(0.15), in: Circle())
                        Text("Add a device or card").font(.subheadline.weight(.semibold))
                        Spacer()
                    }
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(devices.copying != nil)
            }
        }
        Text(devices.known.isEmpty
             ? "Plug in the quad, the goggles or a camera, add it once and pick the days to copy."
             : "Keep this screen open when you plug a device in and its new recordings are copied by themselves.")
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func deviceRow(_ device: Device) -> some View {
        let waiting = devices.plugged[device.id]?.filter { !$0.missing.isEmpty }
        let plugged = devices.plugged[device.id] != nil
        return HStack(spacing: 12) {
            Image(systemName: "externaldrive.fill").frame(width: 32, height: 32)
                .foregroundStyle(plugged ? Theme.good : .secondary)
                .background((plugged ? Theme.good : Color.secondary).opacity(0.15), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).font(.subheadline.weight(.semibold))
                Text(!plugged ? "Not plugged in"
                     : (waiting ?? []).isEmpty ? "Plugged in · everything is on the phone"
                     : "Plugged in · \(size(waiting!.reduce(0) { $0 + $1.missingBytes })) to copy")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if plugged, !(waiting ?? []).isEmpty, devices.copying == nil {
                Button("Copy") { devices.choosing = device }.buttonStyle(SoftButtonStyle())
            }
            Menu {
                if plugged { Button { devices.choosing = device } label: { Label("Choose days to copy", systemImage: "square.and.arrow.down") } }
                Button { (deviceName, renamingDevice) = (device.name, device) } label: { Label("Rename", systemImage: "pencil") }
                Button(role: .destructive) { devices.forget(device) } label: { Label("Forget this device", systemImage: "minus.circle") }
            } label: {
                Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.secondary).frame(width: 36, height: 40)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    @ViewBuilder private var folders: some View {
        if !loose.isEmpty {
            Heading(title: "Edited from folders")
            ForEach(loose) { session in
                Button { path = [session.id] } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "folder.fill").frame(width: 32, height: 32).foregroundStyle(Theme.warm)
                            .background(Theme.warm.opacity(0.15), in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.name).font(.subheadline.weight(.semibold))
                            Text("\(session.flights.filter(\.keep).count) flights, \(clock(session.seconds))"
                                 + (store.reachable(session) ? "" : " · recordings not connected"))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Menu {
                            Button(role: .destructive) { store.delete(session) } label: { Label("Remove this edit", systemImage: "trash") }
                        } label: {
                            Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.secondary).frame(width: 36, height: 40)
                        }
                    }
                    .padding(10)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// The way in to everything stored on the phone.
    private var storageRow: some View {
        Button { storage = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "internaldrive.fill").frame(width: 32, height: 32).foregroundStyle(Theme.accent)
                    .background(Theme.accent.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Storage").font(.subheadline.weight(.semibold))
                    Text("\(size(devices.days.reduce(0) { $0 + $1.bytes })) of recordings · \(size(devices.free)) free")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(10)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Theme.corner))
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
    }

    // MARK: Words

    /// The day as people say it: "Sunday 15 November", with the year when it is not this one.
    private func spoken(_ day: String, short: Bool = false) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        guard let date = f.date(from: day) else { return day }
        let thisYear = Calendar.current.component(.year, from: date) == Calendar.current.component(.year, from: Date())
        if short { return date.formatted(.dateTime.day().month(.abbreviated)) }
        return date.formatted(thisYear ? .dateTime.weekday(.wide).day().month(.wide) : .dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
    }

    private func title(_ day: LibraryDay) -> String {
        let name = FPVKit.label(ofFolder: day.folder)
        return name.isEmpty ? spoken(day.day) : name
    }

    private func subtitle(_ day: LibraryDay) -> String {
        let count = "\(day.files) \(day.files == 1 ? "recording" : "recordings") · \(size(day.bytes))"
        return FPVKit.label(ofFolder: day.folder).isEmpty ? count : "\(spoken(day.day, short: true)) · \(count)"
    }

    // MARK: Opening

    private func session(for day: LibraryDay) -> Session? {
        let folder = day.folder.standardizedFileURL.path
        return store.sessions.first { $0.roots.first?.standardizedFileURL.path == folder }
    }

    /// Go straight to the editor for a day. The first time, its recordings are read and every flight is
    /// laid out whole; the trimming and lining up is done from the editor when wanted.
    private func open(_ day: LibraryDay) async {
        if var session = session(for: day) {
            if session.name != title(day) { session.name = title(day); store.save(session) }
            path = [session.id]
            return
        }
        let roots = libraryRoots(devices.library, day: day.day)
        guard let clips = await store.work("Opening \(title(day))", { log in await scan(roots, progress: log) }) else { return }
        guard flightDays(clips).contains(where: { $0.0 == day.day }) else {
            store.problem = "There are no recordings from the quad for this day yet. Copy them from the quad, then open it again."
            return
        }
        await start(Found(roots: roots, clips: clips, days: []), day: day.day, name: title(day))
    }

    private func scanned(_ roots: [URL]) async {
        store.access(roots)
        guard let clips = await store.work("Reading the recordings", { log in await scan(roots, progress: log) }) else { return }
        let found = Found(roots: roots, clips: clips, days: flightDays(clips))
        switch found.days.count {
        case 0: store.problem = "No flight recordings were found in what you picked."
        case 1: await start(found, day: found.days[0].0, name: found.days[0].0)
        default: self.found = found
        }
    }

    private func start(_ found: Found, day: String, name: String) async {
        self.found = nil
        guard var session = await store.work("Opening \(name)", { log in
            try await makeSession(roots: found.roots, scanned: found.clips, day: day, quick: true, log: log)
        }) else { return }
        session.id = store.freeID(session.id)
        session.name = name
        store.save(session)
        path = [session.id]
    }
}

/// A picture from a day's recordings, for its card.
struct DayThumb: View {
    let folder: URL
    @State private var image: CGImage?
    private static var made: [String: CGImage] = [:]

    var body: some View {
        ZStack {
            LinearGradient(colors: [Theme.accent.opacity(0.5), Theme.accent.opacity(0.2)], startPoint: .topLeading, endPoint: .bottomTrailing)
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: "airplane").font(.title2).foregroundStyle(.white.opacity(0.8))
            }
        }
        .task(id: folder.path) {
            if let have = Self.made[folder.path] { image = have; return }
            let folder = folder
            let found = await Task.detached(priority: .utility) { () -> CGImage? in
                // The quad's recordings are named for their time and end in _D.MP4: prefer one of those.
                guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
                var videos: [URL] = []
                while let url = walker.nextObject() as? URL {
                    if ["mp4", "mov"].contains(url.pathExtension.lowercased()) { videos.append(url) }
                }
                videos.sort { ($0.pathExtension.lowercased() == "mp4" ? 0 : 1, $0.lastPathComponent) < ($1.pathExtension.lowercased() == "mp4" ? 0 : 1, $1.lastPathComponent) }
                guard let first = videos.first else { return nil }
                let maker = AVAssetImageGenerator(asset: asset(first))
                maker.appliesPreferredTrackTransform = true
                maker.maximumSize = CGSize(width: 400, height: 400)
                return try? await maker.image(at: CMTime(seconds: 3, preferredTimescale: 600)).image
            }.value
            if let found { Self.made[folder.path] = found; image = found }
        }
    }
}
