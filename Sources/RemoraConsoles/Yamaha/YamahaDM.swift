import Foundation
import RemoraCore

/// A Yamaha DM7 or DM3: RCP (TCP 49280) for names and cue and, on a DM3, the editor port
/// (TCP 50368) for the selected channel. Both read-only.
///
/// RCP has no selected-channel parameter on a DM (the DM3's own `prminfo` list has none), but
/// it carries cue, and the desk can tie SEL to cue (Preferences, "[CUE] > [SEL] Link"), so the
/// channel last put on cue is one way to follow. On a DM3 there is a better one: the editor port
/// reports every SEL (`YamahaDMEditorLink`), and while it does, cue is not followed. If the port
/// is not there (the desk shares it with DM3 Editor and StageMix, three connections in all) or
/// drops, Remora follows cue again. A DM7's editor port and strip IDs are not known, so a DM7 is
/// followed by cue alone.
public final class YamahaDMConsole: ConsoleLink {
    public var onState: ((ConsoleState) -> Void)?
    public var onNamesLink: ((Bool) -> Void)?
    public var onModel: ((String) -> Void)?
    public var onSelected: ((ConsoleChannel) -> Void)?
    public var onNames: (([ConsoleChannel: String]) -> Void)?
    public var onControl: ((ControlSource, Int32) -> Void)?

    let rcp: YamahaRCPNames
    let editor: YamahaDMEditorLink
    private let lock = NSLock()
    private var editorStarted = false
    private var running = false
    /// Whether SEL is being followed (the editor port has placed a selection since it came up).
    private var followingSEL = false

    public init(host: String, port: UInt16 = 49280, editorPort: UInt16 = 50368, platform: Platform) {
        rcp = YamahaRCPNames(host: host, port: port, platform: platform, tableForModel: YamahaDM.channels(model:),
                             cue: YamahaDM.cue)
        editor = YamahaDMEditorLink(host: host, port: editorPort, platform: platform)
        rcp.onLink = { [weak self] st in
            switch st {
            case .stopped: self?.onState?(.stopped)
            case .connecting: self?.onState?(.connecting)
            case .connected: self?.onState?(.live)
            case .failed(let why): self?.onState?(.failed(why))
            }
        }
        rcp.onState = { [weak self] up in self?.onNamesLink?(up) }
        rcp.onModel = { [weak self] m in
            self?.onModel?(m)
            if m.uppercased().hasPrefix("DM3") { self?.startEditor() }
        }
        rcp.onNames = { [weak self] n in self?.onNames?(n) }
        rcp.onCue = { [weak self] ch in
            guard let self, !self.isFollowingSEL else { return }
            self.onSelected?(ch)
        }
        editor.onState = { [weak self] up in
            guard let self, !up else { return }
            if self.setFollowingSEL(false) {
                Log.line("Console: the DM3's editor port dropped; following cue until it is back")
            }
        }
        editor.onFailed = { why in
            Log.line("Console: no SEL from the DM3's editor port (TCP 50368: \(why)); following cue")
        }
        editor.onSelected = { [weak self] id in
            guard let self else { return }
            guard let ch = YamahaDMEditor.dm3Channel(id) else {
                Log.line("Console: the DM3 selected a strip Remora can't place yet (CHINFO \(id))")
                return
            }
            if self.setFollowingSEL(true) {
                Log.line("Console: following SEL on the DM3's editor port (TCP 50368)")
            }
            self.onSelected?(ch)
        }
    }

    public func start() {
        lock.lock(); running = true; lock.unlock()
        rcp.start()
    }

    public func stop() {
        lock.lock()
        running = false
        let started = editorStarted
        editorStarted = false
        followingSEL = false
        lock.unlock()
        rcp.stop()
        if started { editor.stop() }
    }

    private var isFollowingSEL: Bool { lock.lock(); defer { lock.unlock() }; return followingSEL }

    /// Sets the flag; true if it changed.
    private func setFollowingSEL(_ f: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard followingSEL != f else { return false }
        followingSEL = f
        return true
    }

    private func startEditor() {
        lock.lock()
        let go = running && !editorStarted
        if go { editorStarted = true }
        lock.unlock()
        if go { editor.start() }
    }

    /// For tests: one RCP line as the desk would send it.
    public func receiveForTesting(_ line: String) { rcp.receiveForTesting(line) }

    /// For tests: editor-port bytes as the desk would send them.
    public func receiveEditorForTesting(_ bytes: [UInt8]) { editor.receiveForTesting(bytes) }
}

/// The DM series' channels as RCP numbers them (from 0), from Yamaha's RCP parameter lists.
public enum YamahaDM {
    private static func run(_ n: Int, _ make: (Int) -> ConsoleChannel) -> [Int: ConsoleChannel] {
        Dictionary(uniqueKeysWithValues: (0..<n).map { ($0, make($0 + 1)) })
    }

    /// The stereo buses. RCP lists `St` by side, as on a CL/QL: a DM3's two entries are taken
    /// to be the stereo bus's L and R, a DM7's four Stereo A's and B's. Not confirmed on a desk.
    private static func stereoBuses(_ n: Int, bothSides: Bool) -> [Int: ConsoleChannel] {
        var m: [Int: ConsoleChannel] = [:]
        for bus in 0..<n {
            m[bus * 2] = .main(bus + 1)
            if bothSides { m[bus * 2 + 1] = .main(bus + 1) }
        }
        return m
    }

    /// Names to read. A DM3 has 16 inputs, 2 stereo inputs, 4 FX returns, 6 mixes, 2
    /// matrices and the stereo bus; a DM7 120 inputs (72 on the Compact, which answers the rest
    /// with errors), 48 mixes, 12 matrices and Stereo A and B. A stereo bus's name is read from
    /// its L side alone. Anything that is not a DM3 is read as a DM7.
    public static func channels(model: String) -> YamahaRCPNames.Table {
        if model.uppercased().hasPrefix("DM3") {
            return [
                "MIXER:Current/InCh/Label/Name": run(16, ConsoleChannel.input),
                "MIXER:Current/StInCh/Label/Name": run(2, ConsoleChannel.stereo),
                "MIXER:Current/FxRtnCh/Label/Name": run(4, ConsoleChannel.fxReturn),
                "MIXER:Current/Mix/Label/Name": run(6, ConsoleChannel.mix),
                "MIXER:Current/Mtrx/Label/Name": run(2, ConsoleChannel.matrix),
                "MIXER:Current/St/Label/Name": stereoBuses(1, bothSides: false),
            ]
        }
        return [
            "MIXER:Current/InCh/Label/Name": run(120, ConsoleChannel.input),
            "MIXER:Current/Mix/Label/Name": run(48, ConsoleChannel.mix),
            "MIXER:Current/Mtrx/Label/Name": run(12, ConsoleChannel.matrix),
            "MIXER:Current/St/Label/Name": stereoBuses(2, bothSides: false),
        ]
    }

    /// Cue switches to follow. The DM7's second index is Cue A or B; either counts, and so does
    /// either side of a stereo bus.
    public static let cue: YamahaRCPNames.Table = [
        "MIXER:Current/Cue/InCh/On": run(120, ConsoleChannel.input),
        "MIXER:Current/Cue/StInCh/On": run(2, ConsoleChannel.stereo),
        "MIXER:Current/Cue/FxRtnCh/On": run(4, ConsoleChannel.fxReturn),
        "MIXER:Current/Cue/Mix/On": run(48, ConsoleChannel.mix),
        "MIXER:Current/Cue/Mtrx/On": run(12, ConsoleChannel.matrix),
        "MIXER:Current/Cue/St/On": stereoBuses(2, bothSides: true),
    ]
}
