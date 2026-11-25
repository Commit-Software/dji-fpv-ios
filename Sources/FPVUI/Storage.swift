import FPVKit
import SwiftUI

/// Everything the app keeps on the phone, with what can be cleared: the days copied from devices, the
/// folders and recordings inside each, copies stored twice, and finished videos still waiting in the app.
/// "1 file" or "N files".
func files(_ n: Int) -> String { "\(n) \(n == 1 ? "file" : "files")" }

struct StorageScreen: View {
    @ObservedObject var devices: Devices
    @State private var days: [(day: LibraryDay, folders: [StoredFolder])] = []
    @State private var extra: [StoredFile] = []
    @State private var finished: [StoredFile] = []
    @State private var open: Set<String> = []
    @State private var removing: Removal?
    @State private var loaded = false

    /// Something about to be deleted, waiting for a yes.
    struct Removal: Identifiable {
        var title: String
        var detail: String
        var urls: [URL]
        var id: String { title }
    }

    private var used: Int64 { days.reduce(0) { $0 + $1.day.bytes } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Card {
                    HStack(alignment: .firstTextBaseline) {
                        Text(size(used)).font(.system(size: 30, weight: .bold, design: .rounded))
                        Text("of recordings on this phone").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text("\(size(devices.free)) free on the phone.").font(.footnote).foregroundStyle(.secondary)
                }
                if !extra.isEmpty {
                    Card {
                        Label("\(size(extra.reduce(0) { $0 + $1.bytes })) is stored twice", systemImage: "doc.on.doc.fill").font(.headline).foregroundStyle(Theme.warm)
                        Text("\(files(extra.count)) \(extra.count == 1 ? "is a second copy" : "are second copies") of recordings already on the phone, usually from copying the same card under two device names. One copy of each is kept.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button("Remove the extra copies") {
                            removing = Removal(title: "Remove \(extra.count) extra copies?", detail: "One copy of every recording stays on the phone, and your edits keep working.", urls: extra.map(\.url))
                        }
                        .buttonStyle(BigButtonStyle(color: Theme.warm))
                    }
                }
                if !finished.isEmpty {
                    Card {
                        Label("Finished videos: \(size(finished.reduce(0) { $0 + $1.bytes }))", systemImage: "film").font(.headline)
                        Text("Videos you made are kept in the app until you save or share them. If you have saved them to Photos already, these can go.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        ForEach(finished) { file in fileRow(file) }
                        Button("Clear the finished videos") {
                            removing = Removal(title: "Clear \(finished.count) finished videos?", detail: "Copies you saved to Photos or shared are not affected.", urls: finished.map(\.url))
                        }
                        .buttonStyle(SoftButtonStyle(color: .red))
                    }
                }
                if days.isEmpty, loaded {
                    EmptyNote(icon: "internaldrive", title: "Nothing stored yet", text: "Recordings you copy from your devices appear here.") { EmptyView() }
                }
                ForEach(days, id: \.day.id) { entry in
                    Heading(title: entry.day.name, detail: size(entry.day.bytes))
                    ForEach(entry.folders) { folder in folderCard(folder) }
                    Button("Remove this whole day") {
                        removing = Removal(title: "Remove \(entry.day.name) from the phone?",
                                           detail: "All its recordings on the phone go. The cards and devices they came from are not touched. Its video can no longer be edited.",
                                           urls: [entry.day.folder])
                    }
                    .buttonStyle(SoftButtonStyle(color: .red))
                }
                Text("You can also see these in the Files app, under On My iPhone, FPV Studio, Recordings. Removing anything here only removes the copy on the phone, never what is on a card or device.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 6)
            }
            .padding(.horizontal, 16).padding(.bottom, 24)
        }
        .navigationTitle("Storage")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await load() }
        .confirmationDialog(removing?.title ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let removing {
                    removeStored(removing.urls, library: devices.library)
                    devices.refresh()
                    devices.onMoved?()
                    Task { await load() }
                }
            }
        } message: {
            Text(removing?.detail ?? "")
        }
    }

    private func folderCard(_ folder: StoredFolder) -> some View {
        let shown = open.contains(folder.id)
        return Card(padding: 12) {
            HStack(spacing: 12) {
                Button {
                    if shown { open.remove(folder.id) } else { open.insert(folder.id) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "folder.fill").foregroundStyle(Theme.accent).frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(folder.name).font(.subheadline.weight(.semibold))
                            Text("\(files(folder.files.count)) · \(size(folder.bytes))").font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: shown ? "chevron.up" : "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button {
                    removing = Removal(title: "Remove the folder \(folder.name)?", detail: "\(files(folder.files.count)), \(size(folder.bytes)), go from the phone.", urls: [folder.url])
                } label: { Image(systemName: "trash").frame(width: 36, height: 36) }
                    .foregroundStyle(.red)
            }
            if shown {
                Divider()
                ForEach(folder.files) { file in fileRow(file) }
            }
        }
    }

    private func fileRow(_ file: StoredFile) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(.footnote.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(size(file.bytes)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                removing = Removal(title: "Remove \(file.name)?", detail: "\(size(file.bytes)) goes from the phone.", urls: [file.url])
            } label: { Image(systemName: "trash").font(.footnote).frame(width: 32, height: 28) }
                .foregroundStyle(.red.opacity(0.8))
        }
    }

    private func load() async {
        let library = devices.library
        let found = await Task.detached(priority: .userInitiated) { () -> ([(LibraryDay, [StoredFolder])], [StoredFile], [StoredFile]) in
            let days = libraryDays(library).map { ($0, stored(in: $0.folder)) }
            let temp = FileManager.default.temporaryDirectory
            let made = ((try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .filter { $0.pathExtension.lowercased() == "mp4" }
                .map { StoredFile(url: $0, bytes: Int64((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)) }
            return (days, extraCopies(library), made)
        }.value
        days = found.0.map { (day: $0.0, folders: $0.1) }
        (extra, finished, loaded) = (found.1, found.2, true)
    }
}
