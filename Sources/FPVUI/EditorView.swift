import AVKit
import FPVKit
import SwiftUI
import UniformTypeIdentifiers

/// The editing screen: the video on top, the strip to move and cut it, and under that one tool at a time.
/// Each tool is a short panel, so nothing needs hunting for in a long page.
struct EditorView: View {
    @StateObject private var model: EditorModel
    @ObservedObject private var store: Store
    @State private var tool = Tool.flights
    @State private var framing: Source?
    @State private var together = true
    @State private var asking = false
    @State private var pickingSound = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var wide
    #endif

    enum Tool: String, CaseIterable, Identifiable {
        case flights, layout, sync, pictures, sound, export
        var id: String { rawValue }
        var name: String {
            switch self {
            case .flights: "Flights"
            case .layout: "Layout"
            case .sync: "Line up"
            case .pictures: "Pictures"
            case .sound: "Sound"
            case .export: "Export"
            }
        }
        var icon: String {
            switch self {
            case .flights: "airplane"
            case .layout: "rectangle.3.group"
            case .sync: "arrow.left.arrow.right"
            case .pictures: "pip"
            case .sound: "music.note"
            case .export: "square.and.arrow.up"
            }
        }
    }

    init(session: Session, store: Store) {
        _model = StateObject(wrappedValue: EditorModel(session: session, store: store))
        self.store = store
        #if DEBUG
        // For looking at one tool in the simulator, where nothing can tap.
        if let wanted = ProcessInfo.processInfo.environment["FPV_TAB"].flatMap(Tool.init(rawValue:)) { _tool = State(initialValue: wanted) }
        _framing = State(initialValue: ProcessInfo.processInfo.environment["FPV_FRAMING"].flatMap(Source.init(rawValue:)))
        #endif
    }

    private var session: Session { model.session }

    /// On an iPad, or an iPhone in landscape, the picture and the strip sit side by side and the
    /// video gets as tall as the half it is given.
    private var sideBySide: Bool {
        #if os(iOS)
        wide == .regular
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            if sideBySide {
                HStack(spacing: 0) {
                    VStack(spacing: 0) { preview; strip }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    VStack(spacing: 0) { toolBar; panel }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    preview
                    strip
                    toolBar
                    panel
                }
            }
        }
        .background(Theme.stage.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .navigationTitle(session.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbarBackground(Theme.stage, for: .navigationBar)
        #endif
        .confirmationDialog("Trim and line up again?", isPresented: $asking, titleVisibility: .visible) {
            Button("Yes, do it again") { Task { await model.editAgain() } }
        } message: {
            Text("Trims you changed by hand are replaced. Your ticks, layout and picture choices are kept. This takes a minute or two.")
        }
.fileImporter(isPresented: $pickingSound, allowedContentTypes: [.audio, .movie]) { result in
            if case .success(let url) = result { Task { await model.addMusic(from: url) } }
        }
        .sheet(item: $framing) { source in
            NavigationStack { FramingView(model: model, source: source) }.preferredColorScheme(.dark)
        }
        .onDisappear { model.player.pause() }
    }

    private var preview: some View {
        PlayerSurface(player: model.player)
            .aspectRatio(session.widescreen ? 16 / 9 : 4 / 3, contentMode: .fit)
            .overlay {
                if tool == .layout, session.layout == .custom, model.built != nil { Placing(model: model, playhead: model.playhead) }
            }
            .frame(maxHeight: sideBySide ? .infinity : 215)
            .frame(maxWidth: .infinity)
            .background(.black)
            .overlay {
                if let problem = model.problem, model.built == nil {
                    Text(problem).font(.footnote).multilineTextAlignment(.center).padding().foregroundStyle(.white)
                } else if model.built == nil {
                    ProgressView().tint(.white)
                }
            }
            .onTapGesture { model.togglePlay() }
    }

    private var strip: some View {
        TimeStrip(model: model, playhead: model.playhead, thumbs: model.thumbs, waves: model.waves)
    }

    private var panel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                switch tool {
                case .flights: flights
                case .layout: layout
                case .sync: lineUp
                case .pictures: pictures
                case .sound: sound
                case .export: export
                }
            }
            .padding(14)
            .frame(maxWidth: sideBySide ? 560 : .infinity)
            .frame(maxWidth: .infinity)
        }
    }

    private var toolBar: some View {
        HStack(spacing: 0) {
            ForEach(Tool.allCases) { item in
                Button { tool = item } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.icon).font(.system(size: 17, weight: .medium)).frame(height: 20)
                        Text(item.name).font(.caption2.weight(.medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .foregroundStyle(tool == item ? Theme.accent : Color(white: 0.62))
                    .background(tool == item ? Theme.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Theme.panel)
    }

    // MARK: Flights

    @ViewBuilder private var flights: some View {
        if let busy = store.busy {
            Panel {
                HStack(spacing: 12) { ProgressView(); Text(busy).font(.subheadline) }
                Text("Keep the app open. This takes a minute or two.").font(.footnote).foregroundStyle(.secondary)
            }
        } else if session.quick == true {
            Panel {
                Label("Let the app do the first cut", systemImage: "wand.and.stars").font(.headline)
                Text("Right now every flight is used whole. The app can find the flying in each one and trim the waiting at both ends, line the goggle display and your cameras up with the flight, and look for you talking afterwards.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Trim and line up for me") { Task { await model.editAgain() } }.buttonStyle(BigButtonStyle())
            }
        }
        ForEach($model.session.flights) { $flight in
            if let clip = session.clip(flight.clip) {
                Panel { FlightRow(flight: $flight, clip: clip, model: model) }
            }
        }
        Text("The video is \(clock(session.seconds)) long. To cut inside a flight, move the line on the strip and use Split, Trim or Delete.")
            .font(.footnote).foregroundStyle(.secondary)
        if session.quick != true, store.busy == nil {
            Button("Trim and line up automatically again") { asking = true }.buttonStyle(SoftButtonStyle())
        }
    }

    // MARK: Layout

    @ViewBuilder private var layout: some View {
        Panel {
            Text("How the pictures share the screen").font(.headline)
            LayoutPicker(layout: session.layout, custom: session.custom ?? []) { option in
                // Custom starts as the layout that was showing; after that it keeps where things were put. Each choice is
                // its own step to undo.
                model.edit { s in if option == .custom, s.custom == nil { s.customise(from: s.layout) } else { s.layout = option } }
            }
            Text("Blue is the flight, green the goggle display, orange the cameras filming you.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if session.layout == .custom {
            Panel {
                Text("Drag a picture on the video to move it, and the dot at one of its corners to size it. It settles on the edges and the middle of the screen.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Menu {
                    ForEach(FPVKit.Layout.allCases.filter { $0 != .custom }) { preset in
                        Button(preset.name) { model.edit { $0.customise(from: preset) } }
                    }
                } label: {
                    Label("Reset to a preset", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                }
                .buttonStyle(SoftButtonStyle())
            }
        } else {
            Text(session.layout == .corners ? "In Corners, each small picture can be moved and sized under Pictures. Choose Custom to put each picture anywhere."
                 : "Choose Custom to put each picture anywhere, or Corners to move and size the small ones under Pictures.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    // MARK: Line up

    @ViewBuilder private var lineUp: some View {
        let flight = model.here.flatMap { here in session.flights.first { $0.clip == here.flight } }
        let sources = session.pilot?.sources ?? []
        if flight?.osd == nil && sources.isEmpty {
            Panel { Text("There is only the flight picture here, so there is nothing to line up.").font(.subheadline).foregroundStyle(.secondary) }
        } else {
            Text("Play the video and watch for one moment you can see in every picture, such as the take-off or a crash. If a picture shows it late, move it earlier; if it shows it early, move it later.")
                .font(.footnote).foregroundStyle(.secondary)
            if let flight, flight.osd != nil {
                Panel {
                    NudgeRow(name: "Goggle display", note: "this flight only", moved: session.moved(osdOf: flight)) { later in
                        model.session.nudge(osdOf: flight.clip, later: later)
                    } reset: {
                        if let moved = session.moved(osdOf: flight) { model.session.nudge(osdOf: flight.clip, later: -moved) }
                    }
                }
            }
            ForEach(sources) { source in
                Panel {
                    NudgeRow(name: source.name, note: nil, moved: session.moved(source)) { later in
                        model.session.nudge(source, later: later, together: together && sources.count > 1)
                    } reset: {
                        guard var pilot = session.pilot else { return }
                        if together || sources.count == 1 {
                            pilot.shift = pilot.autoShift
                            for key in pilot.views.keys { pilot.views[key]?.shift = 0 }
                        } else if let moved = session.moved(source) {
                            pilot.views[source.rawValue]?.shift -= moved
                        }
                        model.session.pilot = pilot
                    }
                }
            }
            if sources.count > 1 {
                Panel { Toggle("Move the two cameras together", isOn: $together) }
            }
        }
    }

    // MARK: Pictures

    @ViewBuilder private var pictures: some View {
        let hasOsd = session.flights.contains { $0.osd != nil }
        if !hasOsd && session.pilot == nil {
            Panel { Text("There is only the flight picture here. Copy the goggles' or a camera's recordings from the same day to add them.").font(.subheadline).foregroundStyle(.secondary) }
        }
        if hasOsd {
            Panel {
                Toggle(isOn: Binding(
                    get: { session.flights.contains { $0.osd?.enabled == true } },
                    set: { on in for i in model.session.flights.indices { model.session.flights[i].osd?.enabled = on } })) {
                    Label("Goggle display", systemImage: "eyeglasses").font(.headline)
                }
                if session.layout == .corners, session.flights.contains(where: { $0.osd?.enabled == true }) {
                    Picker("Corner", selection: Binding(
                        get: { session.flights.compactMap(\.osd).first?.corner ?? .tr },
                        set: { corner in for i in model.session.flights.indices { model.session.flights[i].osd?.corner = corner } })) {
                        ForEach(Corner.allCases) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    LabeledSlider(name: "Size", value: Binding(
                        get: { session.flights.compactMap(\.osd).first?.size ?? 0.4 },
                        set: { size in for i in model.session.flights.indices { model.session.flights[i].osd?.size = size } }),
                        range: 0.2...0.6, step: 0.05) { "\(Int($0 * 100))%" }
                }
            }
        }
        if let pilot = session.pilot {
            ForEach(pilot.sources) { source in
                if let view = Binding($model.session.pilot)?.views[source.rawValue], let shown = Binding(view) {
                    Panel {
                        Toggle(isOn: shown.enabled) { Label(source.name, systemImage: "video").font(.headline) }
                        if shown.wrappedValue.enabled {
                            if session.layout == .corners {
                                Picker("Corner", selection: shown.corner) { ForEach(Corner.allCases) { Text($0.name).tag($0) } }
                                    .pickerStyle(.segmented)
                                LabeledSlider(name: "Size", value: shown.size, range: 0.15...0.5, step: 0.05) { "\(Int($0 * 100))%" }
                            }
                            if source == .osmo360 {
                                Button { model.player.pause(); framing = source } label: {
                                    Label("Choose what it shows", systemImage: "viewfinder")
                                }
                                .buttonStyle(SoftButtonStyle())
                            }
                        }
                    }
                }
            }
        }
        if hasOsd || session.pilot != nil {
            Text("To leave a picture out for part of a flight, tap its track on the timeline, Split it at the line, and Hide that part.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    // MARK: Sound

    @ViewBuilder private var sound: some View {
        if let music = Binding($model.session.music) {
            Panel {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(music.wrappedValue.name, systemImage: "music.note").font(.headline).lineLimit(1)
                        Text("\(clock(music.wrappedValue.duration)) long, starts at \(clock(music.wrappedValue.at))" + (session.musicURL == nil ? " · the file is missing" : ""))
                            .font(.footnote).foregroundStyle(session.musicURL == nil ? .orange : .secondary)
                    }
                    Spacer(minLength: 4)
                    Menu {
                        Button { pickingSound = true } label: { Label("Use another file", systemImage: "arrow.triangle.2.circlepath") }
                        Button(role: .destructive) { model.removeMusic() } label: { Label("Remove it", systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis").frame(width: 36, height: 30) }
                }
                LabeledSlider(name: "How loud", value: music.volume, range: 0...1, step: 0.05) { "\(Int(($0 * 100).rounded()))%" }
                Toggle("Play it again when it runs out", isOn: music.loop)
                Text("To move where it starts, tap its track on the timeline and drag it. With its track selected, Trim start and Trim end cut it at the line.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            Panel {
                Label("Add your own sound", systemImage: "music.note").font(.headline)
                Text("Pick a music or sound file from Files and it plays under the whole video. It is copied into the app, so the video keeps it.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button { pickingSound = true } label: { Label("Add a sound file", systemImage: "plus") }.buttonStyle(BigButtonStyle())
            }
        }
        Panel {
            Label("Sound from the recordings", systemImage: "waveform").font(.headline)
            LabeledSlider(name: "How loud", value: Binding(get: { session.soundVolume ?? 1 }, set: { model.session.soundVolume = $0 >= 0.999 ? nil : $0 }),
                          range: 0...1, step: 0.05) { "\(Int(($0 * 100).rounded()))%" }
            Text("Turn this down to hear your own sound over the motors, or to nothing to have only your own. To silence parts, select the Sound track on the timeline.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if let problem = model.problem, model.built != nil { Text(problem).font(.footnote).foregroundStyle(.red) }
    }

    // MARK: Export

    @ViewBuilder private var export: some View {
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Text(clock(session.seconds)).font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                Text("long, \(session.flights.filter(\.keep).count) flights").font(.subheadline).foregroundStyle(.secondary)
            }
            if let done = model.exporting {
                ProgressView(value: done).tint(Theme.accent)
                HStack {
                    Text("Making the video: \(Int(done * 100))%").font(.subheadline)
                    Spacer()
                    Button("Stop") { model.stopMaking() }.buttonStyle(SoftButtonStyle(color: .red))
                }
            } else {
                Button { model.makeVideo() } label: { Label(model.made == nil ? "Make the video" : "Make it again", systemImage: "film") }
                    .buttonStyle(BigButtonStyle())
                    .disabled(model.built == nil)
            }
            if let made = model.made {
                if model.saved {
                    Label("Saved to Photos", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good).frame(maxWidth: .infinity)
                } else {
                    Button { model.saveToPhotos() } label: { Label("Save to Photos", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity) }
                        .buttonStyle(BigButtonStyle(color: Theme.good))
                }
                ShareLink(item: made) { Label("Share the video", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity).font(.subheadline.weight(.semibold)) }
                    .padding(.top, 2)
            }
            if let problem = model.problem, model.built != nil { Text(problem).font(.footnote).foregroundStyle(.red) }
        }
        if let made = model.made {
            Panel {
                Text("Other sizes").font(.headline)
                Text("Save the finished video again smaller, or as a kind of file that plays on anything. The one above stays as it is\(fileSize(made).map { " (\($0))" } ?? "").")
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(model.copies) { copy in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(copy.size.name).font(.subheadline.weight(.semibold))
                            Text(size(copy.bytes)).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if model.savedCopies.contains(copy.id) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.good)
                        } else {
                            Button { model.saveToPhotos(copy) } label: { Image(systemName: "square.and.arrow.down") }.buttonStyle(SoftButtonStyle(color: Theme.good))
                        }
                        ShareLink(item: copy.url) { Image(systemName: "square.and.arrow.up") }.buttonStyle(SoftButtonStyle())
                    }
                }
                if let copying = model.copying {
                    ProgressView(value: copying.done).tint(Theme.accent)
                    HStack {
                        Text("Making \(copying.size.name): \(Int(copying.done * 100))%").font(.footnote)
                        Spacer()
                        Button("Stop") { model.stopCopy() }.buttonStyle(SoftButtonStyle(color: .red))
                    }
                } else {
                    Menu {
                        ForEach(CopySize.allCases) { option in Button(option.name) { model.makeCopy(option) } }
                    } label: {
                        Label("Save another size", systemImage: "rectangle.compress.vertical").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(BigButtonStyle(color: Theme.raised))
                }
            }
        }
        Text("Keep the app open while it works. When it is done, save it to Photos or send it anywhere with the share button.")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

/// A dark box holding one group of controls in the editor.
struct Panel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// The video picture alone, with no controls laid over it: the strip underneath does the moving.
#if os(iOS)
struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        return view
    }
    func updateUIView(_ view: Surface, context: Context) { view.playerLayer.player = player }

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
#else
struct PlayerSurface: View {
    let player: AVPlayer
    var body: some View { VideoPlayer(player: player) }
}
#endif

/// How big a file is, in words, if it can be read.
func fileSize(_ url: URL) -> String? {
    ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize).map { size(Int64($0)) }
}
