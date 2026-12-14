import Foundation
import RemoraCore

/// A DM's editor port (TCP 50368), for the selected channel alone, read-only.
///
/// DM3 Editor's protocol is unpublished; what this does was captured from a DM3 (V3.00) on
/// 2026-12-14 (docs/PROTOCOL.md). The desk sends events (`EEVT`) and the other end acks each
/// one by sending it back with one byte changed; it sends a `KeepAlive` event about once a
/// second. Remora skips the Editor's 3.3 MB sync: it connects, asks once with
/// `RequestSelectedCH`, and from then on acks what the desk sends. The desk answers with the
/// selection at once and sends `ChangeSelectedCH` for every SEL, on the surface or the screen.
/// The only frames Remora sends are that one request and acks.
public final class YamahaDMEditorLink {
    /// Up once the desk has answered; down when the link drops.
    public var onState: ((Bool) -> Void)?
    /// A selection, as the desk's strip ID (`CHINFO`).
    public var onSelected: ((UInt32) -> Void)?
    /// Why the link failed, once for each new reason (it keeps trying).
    public var onFailed: ((String) -> Void)?
    private var lastFailure: String?

    private let queue = DispatchQueue(label: "remora.yamaha.dm.editor")
    private let tcp: TCPStream
    private var buffer: [UInt8] = []
    private var timer: DispatchSourceTimer?
    private var lastHeard = Date()
    private var up = false

    public init(host: String, port: UInt16 = 50368, platform: Platform) {
        tcp = platform.tcp(host: host, port: port, queue: queue)
        tcp.onState = { [weak self] st in self?.linkState(st) }
        tcp.onData = { [weak self] bytes in self?.received(bytes) }
    }

    public func start() {
        queue.async {
            self.tcp.start()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
        }
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            tcp.stop()
        }
    }

    /// For tests: bytes as the desk would send them.
    func receiveForTesting(_ bytes: [UInt8]) { queue.sync { received(bytes) } }

    private func send(_ frame: [UInt8]) {
        // The one rule: never a change. Only the request and acks go to the desk.
        precondition(YamahaDMEditor.isAllowed(frame), "Remora sends a DM only RequestSelectedCH and acks")
        tcp.send(frame)
    }

    private func linkState(_ st: StreamState) {
        switch st {
        case .connected:
            buffer = []
            lastHeard = Date()
            send(YamahaDMEditor.event("RequestSelectedCH"))
        case .stopped, .connecting:
            setUp(false)
        case .failed(let why):
            setUp(false)
            if why != lastFailure { lastFailure = why; onFailed?(why) }
        }
    }

    private func setUp(_ u: Bool) {
        guard u != up else { return }
        up = u
        onState?(u)
    }

    private func received(_ bytes: [UInt8]) {
        buffer += bytes
        if buffer.count > 1 << 24 { buffer.removeAll() }
        while let f = YamahaDMEditor.nextFrame(&buffer) {
            lastHeard = Date()
            guard let e = YamahaDMEditor.parseEvent(f) else { continue }
            if e.fromDesk {
                send(YamahaDMEditor.ack(f))
                if e.name == "ChangeSelectedCH", let id = YamahaDMEditor.chinfo(e.argument) {
                    setUp(true)
                    lastFailure = nil
                    onSelected?(id)
                } else if e.name == "KeepAlive" {
                    setUp(true)
                }
            }
        }
    }

    private func tick() {
        guard tcp.state == .connected else { return }
        if Date().timeIntervalSince(lastHeard) > 5 {
            tcp.reconnect(reason: "no keepalive from the desk's editor port")
        }
    }
}

/// The DM editor port's framing and the strip IDs, as captured on a DM3.
public enum YamahaDMEditor {
    /// One event: its name, its one argument, and whether the desk started it (rather than
    /// acking ours).
    public struct Event: Equatable {
        public var name: String
        public var argument: String
        public var fromDesk: Bool
    }

    /// The next whole frame (`tag[4] | u32 length | body`), taken off the front of `buffer`.
    /// A buffer that does not start with a frame tag is dropped.
    public static func nextFrame(_ buffer: inout [UInt8]) -> [UInt8]? {
        guard buffer.count >= 8 else { return nil }
        let tagOK = buffer[0..<3].allSatisfy { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F || ($0 >= 0x61 && $0 <= 0x7A) }
        guard tagOK else { buffer.removeAll(); return nil }
        let n = Int(buffer[4]) << 24 | Int(buffer[5]) << 16 | Int(buffer[6]) << 8 | Int(buffer[7])
        guard n < 1 << 24 else { buffer.removeAll(); return nil }
        guard buffer.count >= 8 + n else { return nil }
        let f = Array(buffer[0..<(8 + n)])
        buffer.removeFirst(8 + n)
        return f
    }

    private static let eevt = Array("EEVT".utf8)
    private static let fromDeskOp: [UInt8] = [3, 1, 1, 4]
    private static let ackOp: [UInt8] = [3, 1, 0x10, 4]

    /// `"EEVT" u32 | 0x11 u32 | 03 01 01 04 (an event; 03 01 10 04 its ack) | (0x14 u32 1 u32 0)×2 |
    /// 0x31 u32 name\0 | 0x31 u32 argument\0`.
    public static func parseEvent(_ f: [UInt8]) -> Event? {
        guard f.count >= 17, Array(f[0..<4]) == eevt, f[8] == 0x11 else { return nil }
        let op = Array(f[13..<17])
        guard op == fromDeskOp || op == ackOp else { return nil }
        var strings: [String] = []
        var i = 17
        while i + 5 <= f.count {
            let n = Int(f[i + 1]) << 24 | Int(f[i + 2]) << 16 | Int(f[i + 3]) << 8 | Int(f[i + 4])
            guard i + 5 + n <= f.count else { return nil }
            if f[i] == 0x31 {
                let s = f[(i + 5)..<(i + 5 + n)]
                strings.append(String(decoding: s.prefix { $0 != 0 }, as: UTF8.self))
            } else if f[i] == 0x14 {
                // a count, then that many u32s: n here is the count
                let len = n * 4
                guard i + 5 + len <= f.count else { return nil }
                i += 5 + len
                continue
            }
            i += 5 + n
        }
        guard let name = strings.first else { return nil }
        return Event(name: name, argument: strings.count > 1 ? strings[1] : "", fromDesk: op == fromDeskOp)
    }

    /// An event as the Editor sends it.
    public static func event(_ name: String, _ argument: String = "", ack: Bool = false) -> [UInt8] {
        func str(_ s: String) -> [UInt8] {
            let b = Array(s.utf8) + [0]
            return [0x31] + be32(b.count) + b
        }
        let body = (ack ? ackOp : fromDeskOp) + [0x14, 0, 0, 0, 1, 0, 0, 0, 0] + [0x14, 0, 0, 0, 1, 0, 0, 0, 0]
            + str(name) + str(argument)
        let inner = [0x11] + be32(body.count) + body
        return eevt + be32(inner.count) + inner
    }

    /// The ack for an event from the desk: the same frame, marked as an ack.
    public static func ack(_ f: [UInt8]) -> [UInt8] {
        var a = f
        a[15] = 0x10
        return a
    }

    /// What Remora may send: `RequestSelectedCH`, or an ack.
    public static func isAllowed(_ f: [UInt8]) -> Bool {
        guard let e = parseEvent(f) else { return false }
        return !e.fromDesk || (e.name == "RequestSelectedCH" && e.argument.isEmpty)
    }

    /// `CHINFO:<decimal>` as a strip ID.
    public static func chinfo(_ argument: String) -> UInt32? {
        guard argument.hasPrefix("CHINFO:") else { return nil }
        return UInt32(argument.dropFirst("CHINFO:".count))
    }

    private static func be32(_ n: Int) -> [UInt8] {
        [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]
    }

    /// A DM3's strip IDs: a base for each kind of strip plus the strip's index (from 0) times
    /// 2^20. FX returns are counted as RCP counts them, L and R, so a stereo return's strip is
    /// 0 or 2. Captured on a DM3 by pressing SEL on every strip; a DM7's are not known.
    public static let dm3Strips: [(base: UInt32, count: Int, channel: (Int) -> ConsoleChannel)] = [
        (0x0C03_16C9, 16, { .input($0) }),
        (0x140F_7609, 2, { .stereo($0) }),
        (0x180B_110C, 4, { .fxReturn($0) }),
        (0x2402_80BC, 6, { .mix($0) }),
        (0x3806_800C, 2, { .matrix($0) }),
        (0x340A_80B8, 1, { .main($0) }),
    ]

    /// The channel a DM3 strip ID names, or nil for one Remora can't place.
    public static func dm3Channel(_ id: UInt32) -> ConsoleChannel? {
        for s in dm3Strips where id >= s.base {
            let d = id - s.base
            if d & 0xFFFFF == 0, Int(d >> 20) < s.count { return s.channel(Int(d >> 20) + 1) }
        }
        return nil
    }
}
