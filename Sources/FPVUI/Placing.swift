import FPVKit
import SwiftUI

/// The custom layout, over the video while the Layout tool is open. Tap a picture to choose it, drag it to move
/// it, and drag the dot at one of its corners to size it. It settles on the edges and the middle of the frame,
/// which light up while it does, and the video is drawn with it where the finger has it.
struct Placing: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: Playhead
    @State private var chosen: Role?
    /// What the finger took hold of, and the picture as it was then.
    @State private var grip: Grip?
    /// The picture being moved or sized, where the finger has it now.
    @State private var held: Placed?
    /// True while a finger is on the video. It goes back to false however the drag ends, also when it is called off
    /// and `onEnded` never comes.
    @GestureState private var touching = false
    @State private var drawn = Date.distantPast

    private enum Grip { case nothing, move(Placed), corner(Corner, Placed) }

    /// The pictures on screen now, back to front, each where the edit puts it, or where the finger has it.
    private var pictures: [Placed] {
        guard let built = model.built, built.mark(at: playhead.time)?.outro != true else { return [] }
        let custom = model.session.custom ?? []
        return built.placed(at: playhead.time).map { p -> Placed in
            if let held, held.role == p.role { return held }
            return custom.first { $0.role == p.role } ?? p
        }.sorted { $0.order < $1.order }
    }

    var body: some View {
        GeometryReader { area in
            let (size, shown) = (area.size, pictures)
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in draw(&context, shown, size) }
                    .contentShape(Rectangle())
                    .gesture(drag(shown, size))
                if held == nil, let p = shown.first(where: { $0.role == chosen }), p.role != shown.last?.role {
                    let r = box(p.rect, size)
                    Button { model.edit { $0.bringToFront(p) } } label: {
                        Label("Bring to front", systemImage: "square.3.layers.3d.top.filled")
                            .font(.caption.weight(.semibold)).foregroundStyle(.black)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.yellow, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .position(x: min(max(r.midX, 70), size.width - 70),
                              y: r.minY >= 30 ? r.minY - 15 : r.maxY + 30 <= size.height ? r.maxY + 15 : r.midY)
                }
            }
        }
        // The video may already be drawn with the picture where the finger left it, so that is where it stays.
        .onChange(of: touching) { _, now in if !now { finish() } }
        .onDisappear { finish() }
        #if DEBUG
        // For looking at a picture being moved in the simulator, where nothing can drag: FPV_PLACEVIEW=1 holds the
        // goggle display near the middle of the frame, where it settles on the middle line.
        .task(id: model.built.map { ObjectIdentifier($0.composition) }) {
            guard ProcessInfo.processInfo.environment["FPV_PLACEVIEW"] != nil else { return }
            if held == nil, var p = pictures.first(where: { $0.role == .osd }) {
                p.rect = settle(CGRect(x: 0.5 - p.rect.width / 2 + 0.006, y: 0.45, width: p.rect.width, height: p.rect.height), reach: CGSize(width: 0.02, height: 0.02))
                (chosen, held) = (p.role, p)
            }
            if let held { model.dragging(held) }
        }
        #endif
    }

    private func box(_ rect: CGRect, _ size: CGSize) -> CGRect {
        CGRect(x: rect.minX * size.width, y: rect.minY * size.height, width: rect.width * size.width, height: rect.height * size.height)
    }

    private func corners(_ r: CGRect) -> [(Corner, CGPoint)] {
        [(.tl, CGPoint(x: r.minX, y: r.minY)), (.tr, CGPoint(x: r.maxX, y: r.minY)), (.bl, CGPoint(x: r.minX, y: r.maxY)), (.br, CGPoint(x: r.maxX, y: r.maxY))]
    }

    private func draw(_ context: inout GraphicsContext, _ shown: [Placed], _ size: CGSize) {
        for p in shown where p.role != chosen {
            context.stroke(Path(box(p.rect, size).insetBy(dx: 0.5, dy: 0.5)), with: .color(.white.opacity(0.75)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
        // The lines of the frame the picture being moved has settled on.
        if let held {
            for line in [0.0, 0.5, 1.0] {
                let x = min(max(line * size.width, 1), size.width - 1), y = min(max(line * size.height, 1), size.height - 1)
                if [held.rect.minX, held.rect.midX, held.rect.maxX].contains(where: { abs($0 - line) < 0.0005 }) {
                    context.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(.yellow))
                }
                if [held.rect.minY, held.rect.midY, held.rect.maxY].contains(where: { abs($0 - line) < 0.0005 }) {
                    context.fill(Path(CGRect(x: 0, y: y - 0.75, width: size.width, height: 1.5)), with: .color(.yellow))
                }
            }
        }
        guard let p = shown.first(where: { $0.role == chosen }) else { return }
        let r = box(p.rect, size)
        context.stroke(Path(r.insetBy(dx: 1, dy: 1)), with: .color(.yellow), lineWidth: 2)
        for (_, at) in corners(r) {
            let dot = CGRect(x: at.x - 7, y: at.y - 7, width: 14, height: 14)
            context.fill(Path(ellipseIn: dot), with: .color(.white))
            context.stroke(Path(ellipseIn: dot), with: .color(.yellow), lineWidth: 2)
        }
        let name = context.resolve(Text(p.role.name).font(.caption2.weight(.semibold)).foregroundStyle(.black))
        let wide = name.measure(in: size).width + 10
        let tag = CGRect(x: min(max(r.minX + 10, 2), size.width - wide - 2), y: min(max(r.minY + 6, 2), size.height - 18), width: wide, height: 16)
        context.fill(Path(roundedRect: tag, cornerRadius: 4), with: .color(.yellow))
        context.draw(name, at: CGPoint(x: tag.midX, y: tag.midY))
    }

    /// Keep the picture being moved where the finger left it, and let go of it.
    private func finish() {
        if let held { model.edit { $0.place(held) } }
        (grip, held) = (nil, nil)
    }

    private func drag(_ shown: [Placed], _ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($touching) { _, state, _ in state = true }
            .onChanged { value in
                if grip == nil {
                    // A dot of the chosen picture sizes it; anywhere else takes the picture on top there.
                    let at = value.startLocation
                    if let p = shown.first(where: { $0.role == chosen }),
                       let corner = corners(box(p.rect, size)).first(where: { hypot($0.1.x - at.x, $0.1.y - at.y) <= 22 })?.0 {
                        grip = .corner(corner, p)
                    } else if let p = shown.last(where: { box($0.rect, size).contains(at) }) {
                        (chosen, grip) = (p.role, .move(p))
                    } else {
                        (chosen, grip) = (nil, .nothing)
                    }
                    model.player.pause()
                }
                guard hypot(value.translation.width, value.translation.height) > 3 || held != nil else { return }
                let reach = CGSize(width: 8 / size.width, height: 8 / size.height)
                var next: Placed
                switch grip {
                case .move(let p):
                    next = p
                    next.rect = settle(p.rect.offsetBy(dx: value.translation.width / size.width, dy: value.translation.height / size.height), reach: reach)
                case .corner(let corner, let p):
                    next = p
                    next.rect = resized(p.rect, corner: corner, to: CGPoint(x: value.location.x / size.width, y: value.location.y / size.height), reach: reach)
                case .nothing, nil: return
                }
                held = next
                // The video is drawn again with it there, often enough to follow the finger.
                if Date().timeIntervalSince(drawn) > 0.05 {
                    drawn = Date()
                    model.dragging(next)
                }
            }
            .onEnded { _ in finish() }
    }
}
