import FPVKit
import SwiftUI

/// The ways the pictures can share the frame, each drawn as a small diagram. Custom is drawn as it has been arranged.
struct LayoutPicker: View {
    let layout: FPVKit.Layout
    let custom: [Placed]
    let choose: (FPVKit.Layout) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(FPVKit.Layout.allCases) { option in
                Button { choose(option) } label: {
                    VStack(spacing: 6) {
                        diagram(option)
                            .aspectRatio(option == .corners ? 4 / 3 : 16 / 9, contentMode: .fit)
                            .frame(height: 44)
                        Text(option.name).font(.caption).foregroundStyle(.primary).lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 10).stroke(layout == option ? Color.accentColor : .secondary.opacity(0.3), lineWidth: layout == option ? 2.5 : 1))
                }
                .buttonStyle(.plain)
            }
        }
        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
    }

    /// The same arrangement the video uses, with stand-in pictures: the flight, the goggle display, two cameras.
    private func diagram(_ option: FPVKit.Layout) -> some View {
        let (_, placed) = arrange(option, flight: 4.0 / 3, osd: Inset(role: .osd, aspect: 16.0 / 9, corner: .tr, size: 0.4),
                                  cameras: [Inset(role: .camera(.action4), aspect: 4.0 / 3, corner: .bl, size: 0.3),
                                            Inset(role: .camera(.osmo360), aspect: 4.0 / 3, corner: .br, size: 0.3)], custom: custom)
        return GeometryReader { area in
            ZStack(alignment: .topLeading) {
                Color.black
                ForEach(placed.sorted { $0.order < $1.order }, id: \.self) { p in
                    Rectangle()
                        .fill(p.role == .flight ? Color.blue : p.role == .osd ? Color.green : Color.orange)
                        .border(.black, width: 0.5)
                        .frame(width: p.rect.width * area.size.width, height: p.rect.height * area.size.height)
                        .offset(x: p.rect.minX * area.size.width, y: p.rect.minY * area.size.height)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

/// One flight: whether it is used, where it starts and ends, and the talking after it.
struct FlightRow: View {
    @Binding var flight: Flight
    let clip: Clip
    @ObservedObject var model: EditorModel
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle(isOn: $flight.keep) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(clip.created.map { $0.formatted(date: .omitted, time: .shortened) } ?? clip.name).font(.headline)
                        Text(flight.note.isEmpty ? "\(clock(flight.end - flight.start)) of \(clock(clip.duration))" : "\(clock(clip.duration)), \(flight.note)")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            if flight.keep {
                HStack {
                    Button("Show") { model.show(flight) }.buttonStyle(.bordered)
                    Spacer()
                    Button(open ? "Done" : "Trim and outro") { withAnimation { open.toggle() } }.buttonStyle(.borderless)
                }
                if open { controls }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var controls: some View {
        LabeledSlider(name: "Starts", value: Binding(get: { flight.start }, set: { flight.start = min($0, flight.end - 1) }),
                      range: 0...clip.duration, step: 0.1) { String(format: "%.1f s", $0) }
        LabeledSlider(name: "Ends", value: Binding(get: { flight.end }, set: { flight.end = max($0, flight.start + 1) }),
                      range: 0...clip.duration, step: 0.1) { String(format: "%.1f s", $0) }
        HStack {
            Button("Play the start") { model.show(flight); model.player.play() }
            Spacer()
            Button("Play the last 3 s") { model.show(flight, at: max(flight.start, flight.end - 3)); model.player.play() }
        }
        .buttonStyle(.bordered).font(.footnote)

        if let outro = Binding($flight.outro) {
            let cameras = model.session.cameras(for: flight, at: outro.wrappedValue.start)
            Divider()
            Toggle("Then cut to you talking", isOn: outro.enabled)
            if outro.wrappedValue.auto && !outro.wrappedValue.enabled {
                Text("Sound was found here after the flight. Play it to check it is you talking.").font(.footnote).foregroundStyle(.secondary)
            }
            LabeledSlider(name: "Length", value: Binding(
                get: { outro.wrappedValue.end - outro.wrappedValue.start },
                set: { outro.wrappedValue.end = outro.wrappedValue.start + $0; outro.wrappedValue.auto = false }),
                range: Tune.minOutro...120, step: 1) { clock($0) }
            LabeledSlider(name: "Starts after the flight ends", value: Binding(
                get: { outro.wrappedValue.start - clip.duration },
                set: { now in
                    let length = outro.wrappedValue.end - outro.wrappedValue.start
                    (outro.wrappedValue.start, outro.wrappedValue.end, outro.wrappedValue.auto) = (clip.duration + now, clip.duration + now + length, false)
                }), range: 0...120, step: 0.5) { String(format: "%.1f s", $0) }
            if cameras.count > 1 {
                Picker("Camera", selection: outro.source) { ForEach(cameras) { Text($0.name).tag($0) } }
            } else if cameras.isEmpty {
                Text("No camera with sound was recording then, so there is nothing to show. Move the start earlier.").font(.footnote).foregroundStyle(.orange)
            }
            HStack {
                Button("Play it") {
                    if !outro.wrappedValue.enabled { outro.wrappedValue.enabled = true }
                    Task {
                        try? await Task.sleep(nanoseconds: 900_000_000) // until the change is in the picture
                        model.show(flight, at: flight.outro?.start)
                        model.player.play()
                    }
                }
                Spacer()
                Button("Remove", role: .destructive) { flight.outro = nil }
            }
            .buttonStyle(.bordered).font(.footnote)
        } else if let camera = model.session.cameras(for: flight, at: clip.duration).first {
            Divider()
            Button("Add you talking after this flight") {
                flight.outro = Outro(start: clip.duration, end: clip.duration + Tune.newOutro, enabled: true, source: camera, auto: false)
            }
        }
    }
}

/// Choose what the Osmo 360's picture shows. Its two lenses together see everything around it, shown
/// here unrolled into one panorama; the user puts a box on it and sees the flat picture that box
/// gives. A box can be set for the whole video, or at several moments as key frames that the view
/// moves between.
struct FramingView: View {
    @ObservedObject var model: EditorModel
    let source: Source
    @Environment(\.dismiss) private var dismiss
    @State private var shotClip = ""
    @State private var time = 0.0
    @State private var moment: Sphere?
    @State private var panorama: CGImage?
    @State private var draft: CGRect?
    /// Where a drag started, and the box it is moving when it started inside one.
    @State private var grab: (from: CGPoint, box: CGRect?)?

    private var session: Session { model.session }
    private var shots: [Shot] { session.pilot?.shots.filter { $0.source == source } ?? [] }
    private var clip: Clip? { session.clip(shotClip) ?? shots.first.flatMap { session.clip($0.clip) } }

    var body: some View {
        if let view = session.pilot?.view(source), let clip {
            let shape = session.shape(of: source)
            let settled = shape != nil || !view.frames.isEmpty
            let fixed = shape ?? view.aspect
            let current = session.framing(source, clip: clip.id, at: time)
            let drawn = draft.map { boxToFraming($0, shape: settled ? fixed : nil) }
            let box = draft ?? framingToBox(current, aspect: fixed)
            let look = drawn?.0 ?? current
            let aspect = drawn?.1 ?? fixed
            Form {
                Section {
                    panoramaPicture(box: box)
                    if let flat = moment?.picture(.flat(look), width: 480, aspect: aspect) {
                        Image(decorative: flat, scale: 1).resizable().aspectRatio(aspect, contentMode: .fit)
                            .frame(maxHeight: 200).frame(maxWidth: .infinity)
                    }
                    LabeledSlider(name: "Width", value: Binding(get: { look.fov }, set: { fov in
                        draft = framingToBox(Framing(yaw: look.yaw, pitch: look.pitch, fov: fov), aspect: aspect)
                    }), range: fovRange, step: 1) { "\(Int($0))°" }
                } header: {
                    Text("Put the box around what to show")
                } footer: {
                    Text("This is everything around the camera, from both lenses. Drag the box to move it, drag anywhere else to draw a new one, or tap to put it there. The picture below it is what goes in the video.")
                }
                Section {
                    if shots.count > 1 {
                        Picker("Recording", selection: Binding(get: { clip.id }, set: { shotClip = $0; time = 0; draft = nil })) {
                            ForEach(Array(shots.enumerated()), id: \.element.clip) { i, shot in
                                Text("\(i + 1) (\(clock(session.clip(shot.clip)?.duration ?? 0)))").tag(shot.clip)
                            }
                        }
                    }
                    LabeledSlider(name: "Moment in the recording", value: $time, range: 0...max(1, clip.duration.rounded(.down)), step: 1) { clock($0) }
                    if draft != nil, let drawn {
                        if view.frames.count < 2 {
                            Button("Use this for the whole video") { apply(drawn, clip: clip, whole: true, settled: settled) }.font(.headline)
                        }
                        if !view.frames.isEmpty {
                            Button("\(view.frames.count < 2 ? "Add" : "Set") as a key frame at \(clock(time))") { apply(drawn, clip: clip, whole: false, settled: settled) }
                        }
                        Button("Cancel", role: .cancel) { draft = nil }
                    }
                } footer: {
                    Text(view.frames.isEmpty ? "Nothing chosen yet, so it looks straight out of the front lens."
                        : view.frames.count == 1 ? "One framing, used for the whole video. If you move during the session, go to that moment and move the box again to add a key frame; the view then moves smoothly from one to the next."
                        : "The view moves smoothly from each key frame to the next, and holds before the first and after the last.")
                }
                if !view.frames.isEmpty {
                    Section("Key frames") {
                        ForEach(view.frames.sorted { ($0.clip, $0.t) < ($1.clip, $1.t) }) { frame in
                            Button("\(shots.count > 1 ? "\((shots.firstIndex { $0.clip == frame.clip } ?? 0) + 1), " : "")\(clock(frame.t))") {
                                (shotClip, time, draft) = (frame.clip, frame.t.rounded(), nil)
                            }
                        }
                        .onDelete { rows in
                            let sorted = view.frames.sorted { ($0.clip, $0.t) < ($1.clip, $1.t) }
                            let gone = Set(rows.map { sorted[$0] })
                            model.session.pilot?.views[source.rawValue]?.frames.removeAll { gone.contains($0) }
                        }
                        Button("Start again", role: .destructive) { draft = nil; model.session.pilot?.views[source.rawValue]?.frames = [] }
                    }
                }
            }
            .navigationTitle(source.name)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") {
                // A box moved but not yet used is what the user means to keep.
                if let drawn { apply(drawn, clip: clip, whole: view.frames.count < 2, settled: settled) }
                dismiss()
            } } }
            .task(id: "\(clip.id)|\(Int(time))") {
                try? await Task.sleep(nanoseconds: 200_000_000) // let the slider come to rest
                if Task.isCancelled { return }
                if let found = await sphere(session.proxyURL(clip) ?? session.url(clip), at: time, rig: clip.rig ?? .ideal, color: clip.color) {
                    (moment, panorama) = (found, found.picture(.panorama, width: 1024, aspect: 2))
                }
            }
        } else {
            Text("This camera has nothing to frame.").padding()
        }
    }

    private func apply(_ drawn: (Framing, Double), clip: Clip, whole: Bool, settled: Bool) {
        let frame = KeyFrame(clip: clip.id, t: time, yaw: drawn.0.yaw, pitch: drawn.0.pitch, fov: drawn.0.fov)
        model.session.setFrame(source, frame, whole: whole, aspect: settled ? nil : drawn.1)
        draft = nil
    }

    private func panoramaPicture(box: CGRect) -> some View {
        GeometryReader { area in
            let (wide, tall) = (area.size.width, area.size.width / 2)
            ZStack(alignment: .topLeading) {
                Color.black
                if let panorama { Image(decorative: panorama, scale: 1).resizable() } else { ProgressView().frame(width: wide, height: tall) }
                // The panorama goes on round from one side to the other, and so does the box.
                ForEach([-1.0, 0, 1], id: \.self) { turn in
                    Rectangle().stroke(draft == nil ? Color.cyan : .yellow, lineWidth: 2)
                        .frame(width: box.width * wide, height: box.height * tall)
                        .offset(x: (box.minX + turn) * wide, y: box.minY * tall)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let at = CGPoint(x: drag.location.x / wide, y: drag.location.y / tall)
                if grab == nil {
                    let from = CGPoint(x: drag.startLocation.x / wide, y: drag.startLocation.y / tall)
                    let held = [-1.0, 0, 1].contains { box.offsetBy(dx: $0, dy: 0).contains(from) }
                    grab = (from, held ? box : nil)
                }
                guard let grab else { return }
                if let held = grab.box {
                    draft = settle(held.offsetBy(dx: at.x - grab.from.x, dy: at.y - grab.from.y))
                } else {
                    let rect = CGRect(x: min(grab.from.x, at.x), y: min(grab.from.y, at.y), width: abs(at.x - grab.from.x), height: abs(at.y - grab.from.y))
                    if rect.width > 0.015 || rect.height > 0.03 { draft = rect }
                }
            }.onEnded { drag in
                defer { grab = nil }
                let at = CGPoint(x: drag.location.x / wide, y: drag.location.y / tall)
                if hypot(drag.translation.width, drag.translation.height) / wide <= 0.015 { // a tap: the same box, centred there
                    draft = settle(CGRect(x: at.x - box.width / 2, y: at.y - box.height / 2, width: box.width, height: box.height))
                } else if grab?.box == nil, let rect = draft { // keep a drawn box within what can be shown, and from being a sliver
                    let w = max(fovRange.lowerBound / 360, min(fovRange.upperBound / 360, rect.width))
                    let h = max(w, min(4 * w, rect.height, 1))
                    draft = settle(CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
                }
            })
        }
        .aspectRatio(2, contentMode: .fit)
        .clipped()
    }

    /// A box with its middle on the panorama: brought round from the far side, and no higher or lower than straight up or down.
    private func settle(_ box: CGRect) -> CGRect {
        box.offsetBy(dx: -floor(box.midX), dy: min(max(box.midY, 0), 1) - box.midY)
    }
}
