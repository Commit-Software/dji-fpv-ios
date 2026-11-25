import AVFoundation
import FPVKit
import Foundation

// A way to run the phone app's engine on the Mac against real footage:
//   fpvcli plan <out.json> <folder>...           scan and make the automatic edit
//   fpvcli export <session.json> <out.mp4> [preview] [layout] [from to]   <folder>... are read from the plan
func run() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    // MUSIC_DIR names the folder that sound files added to an edit are kept in.
    if let folder = ProcessInfo.processInfo.environment["MUSIC_DIR"] { Places.music = URL(fileURLWithPath: folder) }
    let coder = JSONEncoder()
    coder.outputFormatting = [.prettyPrinted, .sortedKeys]
    switch args.first {
    case "plan":
        let roots = args.dropFirst(2).map { URL(fileURLWithPath: $0) }
        let began = Date()
        let session = try await makeSession(roots: roots, day: ProcessInfo.processInfo.environment["DAY"]) { print("  \($0)") }
        try coder.encode(Stored(session: session, roots: roots.map(\.path))).write(to: URL(fileURLWithPath: args[1]))
        for f in session.flights {
            print(f.keep ? "keep" : "drop", session.clip(f.clip)!.name, String(format: "%.1f-%.1f", f.start, f.end), f.note,
                  f.osd.map { String(format: "osd %+.3f (%.2f)", $0.offset, $0.score) } ?? "",
                  f.outro.map { String(format: "outro %.1f-%.1f %@", $0.start, $0.end, $0.source.rawValue) } ?? "")
        }
        if let p = session.pilot {
            print("pilot shift", p.shift, p.placed, "slack", p.slack)
            for s in p.shots { print("  ", s.source.rawValue, session.clip(s.clip)!.name, String(format: "%.1f", s.begin), s.sync) }
        }
        print(String(format: "took %.1fs", Date().timeIntervalSince(began)))
    case "export":
        let stored = try JSONDecoder().decode(Stored.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        var session = stored.session
        session.roots = stored.roots.map { URL(fileURLWithPath: $0) }
        let rest = args.dropFirst(3)
        if let layout = rest.compactMap(Layout.init(rawValue:)).first { session.layout = layout }
        let numbers = rest.compactMap(Double.init)
        let built = try await build(session, quality: rest.contains("preview") ? .preview : .final)
        print("built", built.seconds, "s", built.video.renderSize, built.marks.count, "stretches")
        var out = built
        if numbers.count == 2 { out = try trimmed(built, from: numbers[0], to: numbers[1]) }
        let began = Date()
        try await export(out, to: URL(fileURLWithPath: args[2])) { _ in }
        print(String(format: "exported in %.1fs", Date().timeIntervalSince(began)))
    case "copy":
        // fpvcli copy <card folder> <library folder> [day]: what the phone does when a card is plugged in.
        let (card, library) = (URL(fileURLWithPath: args[1]), URL(fileURLWithPath: args[2]))
        let days = await inventory(card, library: library, device: card.lastPathComponent).filter { args.count < 4 || $0.day == args[3] }
        for d in days { print(d.day, d.files.count, "files", size(d.bytes), "to copy:", size(d.missingBytes)) }
        let n = try await copy(days.flatMap(\.files), spare: 0) { p in print("  \(p.index + 1)/\(p.count) \(p.name) \(Int(p.fraction * 100))%") }
        print("copied", n)
        for d in libraryDays(library) { print("on the phone:", d.name, d.files, "recordings", size(d.bytes), libraryRoots(library, day: d.day).map(\.lastPathComponent)) }
    case "convert":
        // fpvcli convert <in.mp4> <out.mp4> <full264|hevc1080|p1080|p720|p540>: save a finished video at another size.
        guard let size = CopySize(rawValue: args[3]) else { print("sizes:", CopySize.allCases.map(\.rawValue)); return }
        try await convert(URL(fileURLWithPath: args[1]), to: URL(fileURLWithPath: args[2]), as: size) { _ in }
        print("wrote", args[2])
    case "refile":
        // fpvcli refile <library folder>: move copies filed under the wrong day to the day they were recorded.
        print("moved", await refile(URL(fileURLWithPath: args[1])))
    default:
        print("usage: fpvcli plan <out.json> <folder>... | fpvcli export <session.json> <out.mp4> [preview] [corners|column|pilot] [from to]")
    }
}

struct Stored: Codable {
    var session: Session
    var roots: [String]
}

let done = DispatchSemaphore(value: 0)
Task {
    do { try await run() } catch { print("error:", error) }
    done.signal()
}
done.wait()
