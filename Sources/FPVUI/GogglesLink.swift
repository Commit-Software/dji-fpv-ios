import FPVKit
import Foundation
#if canImport(ExternalAccessory) && os(iOS)
import ExternalAccessory
#endif

/// Pulls the live video out of the DJI goggles over USB, the way DJI Fly does.
///
/// The goggles speak an 8-byte "LogicLink" framing over the MFi accessory stream: magic 55 CC,
/// a little-endian port, a little-endian payload length, then 00 00. Port 0x574A carries the raw
/// H.264 video; 0x7530 and 0x4957 carry DJI's DUML control messages. To make an N3/O4-class device
/// start sending video the host must send two fixed DUML commands and resend them every ~5 s, or the
/// feed stops after about 11 seconds. This first version proves the pipe: it starts the feed and
/// writes the H.264 to Documents/goggles.h264 so it can be checked off the phone. (Bytes from the
/// reverse-engineering in samuelsadok/dji_protocol; unverified on Goggles 3.)
@MainActor
final class GogglesLink: NSObject, ObservableObject {
    enum State: Equatable { case idle, opening, running, stopped(String) }

    @Published var state: State = .idle
    @Published var videoBytes = 0
    @Published var controlBytes = 0
    @Published var frames = 0
    /// Each video payload, for the decoder. Set before start().
    var onVideo: ((Data) -> Void)?
    /// Also write the raw H.264 to Documents/goggles.h264 (for debugging). Off by default.
    var saveFile = false

    static let protocolString = "com.dji.logiclink"
    private static let videoPort: UInt16 = 0x574A

    // The two "start video" commands, each with its LogicLink header, from dji_protocol.
    private static let startPackets: [[UInt8]] = [
        [0x55,0xcc,0x49,0x57,0x2d,0x00,0x00,0x00,0x55,0x2d,0x04,0xf2,0x02,0x28,0xf3,0xfe,0x40,0x00,0x99,0x02,
         0x02,0x00,0x00,0xd5,0x07,0x00,0x00,0x00,0x00,0x00,0x13,0x00,0x0d,0x00,0x63,0x61,0x6d,0x63,0x61,0x70,
         0x5f,0x63,0x6f,0x6d,0x6d,0x6f,0x6e,0x00,0x00,0x00,0x00,0xd0,0x93,0x92,0x3a],
        [0x55,0xcc,0x49,0x57,0x1b,0x00,0x00,0x00,0x55,0x1b,0x04,0x75,0x02,0x3c,0xf4,0xfe,0x40,0x00,0x88,0x17,
         0x00,0x00,0x23,0x00,0x41,0x50,0x50,0x00,0x00,0x00,0x00,0x00,0x02,0x58,0xa6,0x34,0x18],
    ]

    #if canImport(ExternalAccessory) && os(iOS)
    private var session: EASession?
    #endif
    private var keepAlive: Timer?
    private var report: Timer?
    private var inBuffer = Data()
    private var outBuffer = Data()
    private var file: FileHandle?

    var fileURL: URL { Store.documents.appendingPathComponent("goggles.h264") }

    func start() {
        #if canImport(ExternalAccessory) && os(iOS)
        if case .running = state { return }
        if case .opening = state { return }
        guard let accessory = EAAccessoryManager.shared().connectedAccessories.first(where: {
            $0.protocolStrings.contains(Self.protocolString)
        }) else {
            finish("The goggles are not plugged in."); return
        }
        guard let session = EASession(accessory: accessory, forProtocol: Self.protocolString),
              let input = session.inputStream, let output = session.outputStream else {
            finish("Could not open the goggles. DJI Fly may be using them; close it and unplug or replug."); return
        }
        self.session = session
        (state, videoBytes, controlBytes, frames) = (.opening, 0, 0, 0)
        inBuffer.removeAll(); outBuffer.removeAll()
        if saveFile {
            try? FileManager.default.removeItem(at: fileURL)
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            file = try? FileHandle(forWritingTo: fileURL)
        }

        for stream in [input, output] {
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        enqueueStart()
        keepAlive = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.enqueueStart() }
        }
        report = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.logStats() }
        }
        Store.log("goggles: opening session on \(Self.protocolString)")
        #else
        finish("USB accessories are only available on iPhone.")
        #endif
    }

    func stop() { finish("Stopped.") }

    private func finish(_ why: String) {
        keepAlive?.invalidate(); keepAlive = nil
        report?.invalidate(); report = nil
        #if canImport(ExternalAccessory) && os(iOS)
        if let session {
            for stream in [session.inputStream, session.outputStream].compactMap({ $0 }) {
                stream.close(); stream.remove(from: .main, forMode: .common); stream.delegate = nil
            }
        }
        session = nil
        #endif
        try? file?.close(); file = nil
        logStats()
        state = .stopped(why)
        Store.log("goggles: \(why) video=\(videoBytes) control=\(controlBytes) frames=\(frames)")
    }

    private func enqueueStart() {
        for packet in Self.startPackets { outBuffer.append(contentsOf: packet) }
        #if canImport(ExternalAccessory) && os(iOS)
        pump()
        #endif
    }

    private func logStats() {
        Store.log("goggles: video=\(videoBytes)B control=\(controlBytes)B frames=\(frames)")
    }

    // MARK: Framing

    /// Pull whole LogicLink frames out of the input buffer and route each by its port.
    private func drain() {
        while inBuffer.count >= 8 {
            // Resync to the magic bytes if we have drifted.
            guard inBuffer[inBuffer.startIndex] == 0x55, inBuffer[inBuffer.startIndex + 1] == 0xCC else {
                inBuffer.removeFirst()
                continue
            }
            let port = UInt16(inBuffer[inBuffer.startIndex + 2]) | (UInt16(inBuffer[inBuffer.startIndex + 3]) << 8)
            let len = Int(inBuffer[inBuffer.startIndex + 4]) | (Int(inBuffer[inBuffer.startIndex + 5]) << 8)
            let total = 8 + len
            guard inBuffer.count >= total else { break }
            let payload = inBuffer.subdata(in: inBuffer.startIndex + 8 ..< inBuffer.startIndex + total)
            inBuffer.removeFirst(total)
            frames += 1
            if port == Self.videoPort {
                videoBytes += payload.count
                if saveFile { file?.write(payload) }
                onVideo?(payload)
                if case .opening = state { state = .running }
            } else {
                controlBytes += payload.count
            }
        }
    }

    #if canImport(ExternalAccessory) && os(iOS)
    private func pump() {
        guard let output = session?.outputStream, output.hasSpaceAvailable, !outBuffer.isEmpty else { return }
        let n = outBuffer.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: outBuffer.count) }
        if n > 0 { outBuffer.removeFirst(n) }
    }

    private func read(_ input: InputStream) {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while input.hasBytesAvailable {
            let n = input.read(&chunk, maxLength: chunk.count)
            if n > 0 { inBuffer.append(contentsOf: chunk[0..<n]) } else { break }
        }
        drain()
    }
    #endif
}

#if canImport(ExternalAccessory) && os(iOS)
extension GogglesLink: StreamDelegate {
    nonisolated func stream(_ stream: Stream, handle event: Stream.Event) {
        MainActor.assumeIsolated {
            switch event {
            case .hasBytesAvailable: if let input = stream as? InputStream { read(input) }
            case .hasSpaceAvailable: pump()
            case .errorOccurred: finish("The connection reported an error.")
            case .endEncountered: finish("The goggles were unplugged.")
            default: break
            }
        }
    }
}
#endif
