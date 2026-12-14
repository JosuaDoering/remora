# Remora's architecture

Remora does one thing: when a channel is selected on the desk, it shows that channel's plug-ins in
the plug-in host. It is split into a **core** and two kinds of **module**:

- A **console module** reports:
  - which channel is selected;
  - the channel names and the desk's model;
  - presses Remora can learn;
  - where each channel's audio comes from, if the desk says (stage 3).
- A **plug-in host module** takes "show this rack" and does it the host's way: counted MIDI steps
  or a ProLink command for SuperRack, an OSC message, or a web request for REAPER. It reports what
  racks the host has, and where it is and what feeds each rack when the host can tell.
- The **core** maps a channel to a rack, holds the settings, takes OSC and Companion commands, says
  what it knows back over OSC when asked to (§3.1), and runs the UI. It knows no protocol.

> **Where this stands (2026-11-07).** Stage 1 is built:
> - the module API and the registry;
> - the five targets and `PortabilityTests`;
> - today's five desks as console modules;
> - SuperRack's MIDI driver as a host module;
> - the platform protocols.
>
> Nothing a user sees changed. The rest of this document is the agreed plan, built stage by stage
> (§10). Each section says which parts exist.

**What doesn't change:**
- every rule in AGENTS.md;
- the settings file: today's files read the same;
- the OSC addresses;
- the MIDI source's name and unique ID;
- the CLI;
- what a QL1 + SuperRack Performer user sees.

Each stage keeps every test green, and the fake-desk dry run's MIDI log identical line for line
(§10).

## 1. Targets

```
Remora          macOS: the menu-bar app, SwiftUI settings, CLI                  macOS only
                Windows: Remora.exe, the engine headless, the same CLI          Sources/Remora/Windows
RemoraCLI       the command line both share: --probe, --auto-build, --headless  Foundation only
RemoraEngine    the engine (Bridge) and the registry of every module            Foundation (+ this system's platform)
RemoraApple     platform services: Network, CoreMIDI, Accessibility             macOS only
RemoraSockets   platform services: BSD sockets (Winsock on Windows)             Foundation + the C library
RemoraWindows   platform services: WinMM MIDI, staying awake, + RemoraSockets   Windows (its rules build everywhere)
RemoraConsoles  console modules, a folder per maker                             Foundation only
RemoraHosts     host modules and their drivers, a folder per host               Foundation (+ SQLite)
RemoraCore      module API, platform protocols, settings, mapping, OSC codec    Foundation only
CSQLite         SQLite's header, for a system whose SDK has no SQLite3 module   Windows (winsqlite3), Linux
```

- **One manifest, by system.** Package.swift asks `#if os(macOS)` and lists the Mac's targets
  (RemoraApple, the menu-bar app) or the others' (CSQLite, Remora.exe). Remora is built on the
  system it runs on, never cross-compiled.
- **Dependencies:**
  - RemoraConsoles and RemoraHosts depend on RemoraCore and nothing else. Consoles and hosts never
    see each other.
  - RemoraHosts links SQLite, for SuperRack's session: the SDK's on macOS, and Windows' own
    `winsqlite3` through CSQLite, so nothing is bundled.
  - RemoraApple depends on RemoraCore. It also depends on RemoraHosts, for the one protocol
    SuperRack's window guard needs (`PluginWindowPlatform`).
  - RemoraSockets depends on RemoraCore only.
  - RemoraWindows depends on RemoraCore and RemoraSockets. Its Windows calls build only on Windows;
    its rules (which port, which inputs, when 1 ms timers) are plain Swift, built on macOS too so
    their tests run there.
  - RemoraEngine depends on RemoraCore, RemoraConsoles and RemoraHosts, and on this system's
    platform: RemoraApple on macOS (`ApplePlatform`), RemoraWindows elsewhere (`WindowsPlatform`
    on Windows; RemoraSockets' `SocketPlatform`, with no MIDI, on any other system).
  - RemoraCLI depends on the engine and the module targets. Both apps run it.
  - The tests depend on all of them. On macOS they build RemoraSockets too, so its tests run there.
- **Access:** what one target uses of another is `public`. Nothing outside Remora links these
  targets.
- **Everything a module needs from the OS** comes through protocols.
  - `Platform` (RemoraCore): a TCP stream (`TCPStream`), a TCP listener, a UDP link (`UDPLink`),
    Remora's MIDI port (`MIDILink`, a `CCSink`), an OSC receiver (`OSCReceiver`), and a hold that
    keeps the computer awake while the engine runs (`stayAwake`). A platform that made no MIDI
    port says why (`midiUnavailable`), and the engine logs it.
  - `PluginWindowPlatform` (RemoraHosts): adds SuperRack's window watcher
    (`PluginWindowWatcher`). Only `ApplePlatform` has one.
  - **Who implements them:**
    - `ApplePlatform`, in RemoraApple: Network.framework, CoreMIDI and Accessibility.
    - `SocketPlatform`, in RemoraSockets: BSD sockets, the same code on Winsock and POSIX, each
      connection read by a thread of its own (§8). No MIDI.
    - `WindowsPlatform`, in RemoraWindows: `SocketPlatform`'s links, MIDI through WinMM, and
      staying awake (§8).
    - The tests' `TestPlatform`, which never connects and keeps what would have been sent.
- **A test keeps the core portable.** SwiftPM on macOS lets any target import any SDK framework,
  so the target list alone can't. `PortabilityTests` reads every source file in RemoraCore,
  RemoraConsoles, RemoraHosts, RemoraEngine and RemoraCLI. It fails on any `import` other than:
  - Foundation and Dispatch;
  - Remora's portable targets;
  - SQLite3, in `RemoraHosts/SuperRack` only.

  An import inside `#if canImport(…)` or `#if os(…)` is allowed: the engine's platform, CSQLite
  where the SDK has no SQLite3, and CoreGraphics for SuperRack's window geometry.
- **Tests:** one test target, `RemoraCoreTests`, imports every target. The tests of RemoraApple's
  own code (`TCPLinkTests`, and the ProLink-over-Network checks) are inside
  `#if canImport(RemoraApple)`; everything else runs on every system.

## 2. Modules

### 2.1 What a module says about itself

```swift
public struct ModuleInfo: Equatable {
    public enum Kind { case console, host }
    public enum Status { case supported, experimental }
    public enum Reach { case local, network }   // hosts: does Remora have to run on the host's computer?
    public enum OS { case macOS, windows, linux }
    public var id: String                // "yamaha.ql", "superrack.midi": stable, it's in settings.json
    public var legacyIDs: [String]       // "yamahaCLQL": 0.1–0.3's consoleKind values
    public var kind: Kind
    public var title: String             // the picker's "Yamaha CL / QL"
    public var product: String           // what logs and menus call it: "SuperRack"
    public var maker: String             // groups the picker
    public var status: Status
    public var about: String             // what it reads, over what, what's unproven
    public var platforms: Set<OS>
    public var reach: Reach
    public var capabilities: Capabilities  // follows, names, needsMIDIChannel, routing, showChangesSound
    public var hostDefaults: HostDefaults  // port (UDP or TCP), reply port, MIDI channel, typed racks, set-up notes
    // later (§5): options: [ModuleOption], actions: [ModuleAction]
}
```

- **`supported`** means run on the real kit, with the firmware and date in PROTOCOL.md.
- **`experimental`** means built from documents or other people's captures and never run against
  the kit. The picker marks it, and its `about` says what is unproven.

The supported modules are the Yamaha QL, SuperRack MIDI and SuperRack ProLink, which ran against
SuperRack Performer on 2026-11-07. Everything else is experimental (§9), and `RegistryTests` holds
the list to that.

### 2.2 Console modules

```swift
public protocol ConsoleModule: AnyObject {
    var onEvent: ((ConsoleEvent) -> Void)? { get set }   // set by the engine before start()
    func start()
    func stop()
}

public enum ConsoleEvent: Equatable {
    case link(ConsoleState)                   // stopped, connecting, waitingForDesk, live, failed(why)
    case namesLink(Bool)
    case model(String)
    case selected(ConsoleChannel)
    case names([ConsoleChannel: String])      // every name the desk has given
    case control(ControlSource, Int32)        // a press Learn can map
    case routes([ConsoleChannel: [AudioPort]])  // where each channel's audio comes from (stage 3)
}
```

- **Making one:** a module is made by its registry entry (§2.5), from a `ModuleContext`. The
  context holds the settings, the platform and, for hosts, the MIDI out.
- **Events:**
  - `ConsoleEvent` replaces the six callbacks of `ConsoleLink`, one for one.
  - Today's five links are wrapped by `LinkConsoleModule`, not rewritten. A new desk can be a
    `ConsoleLink` too, or a `ConsoleModule` directly.
  - Events come on the module's own queue. The engine always moves them to the main queue
    asynchronously, because a link can call back from inside its own `stop()`.
- **Later:** `Codable` comes with the remote split (§7), with channels written by their `key`.

Rules every console module keeps:

- **Read-only.**
  - Each module has one pure function that says whether an outgoing message is a read. Today these
    are `YamahaSysEx.isReadRequest`, RCP's `get`/`devinfo` rule, `AllenHeathMIDI.isReadRequest`
    and `BehringerOSC.isReadRequest`.
  - The module's transport refuses anything else.
  - A test runs every message the module can build through the function.
- **Never take another client's place by default.**
  - X32 pushes to four `/xremote` clients, and Wing to a single OSC subscription.
  - Remora polls instead (§9). Subscribing, only if the user asks and with a warning, isn't built.
- **Channel keys are stable.**
  - `ConsoleChannel` gained `main` (key `mainN`) in stage 4. An X32's aux ins are `aux` and its
    buses `mix`, so nothing else was needed. It may gain more cases (`dca`), with new keys.
  - The existing keys (`in12`, `stin1L`, `st1`, `mix3`, …) never change, because overrides are
    stored by key.

### 2.3 Plug-in host modules

```swift
public protocol HostModule: AnyObject {
    var onEvent: ((HostEvent) -> Void)? { get set }   // set straight after the module is made
    func start()
    func stop()
    func update(_ settings: Settings)                   // the module takes what is its own
    func perform(_ command: HostCommand)
}

public enum HostCommand: Equatable {
    case show(Int)                    // the rack the engine picked (0-based); the module shows it its own way
    case step(Int)                    // ±1 rack
    case stepPlugin(Int)              // ±1 plug-in
    case overview, openRack
    case resync                       // forget where the host is and find out again
    case cc(number: Int, value: Int)  // a learned control's CC, or /remora/cc, in order with the module's own MIDI
}

public enum HostEvent: Equatable {
    case racks([Rack])                // index, name, label
    case position(RackPosition?)      // where the host is and how the module knows, when it does
    case windows(PluginWindowStatus)  // SuperRack's plug-in windows, for the status lines
    case problem(String?)             // e.g. the session can't be read
    case link(HostLink)               // a host that dials in over the network
}

public struct RackPosition: Hashable {
    var index: Int                    // 0-based
    var basis: Basis                  // .reported, .seen, .counted or .sent
}

public enum HostLink: Equatable {
    case listening(UInt16)                      // waiting for the host, on this port
    case connecting(peer: String)               // it dialled in, "ip:port"
    case connected(name: String, peer: String)  // its own name for itself
    case failed(String)
}
```

- **Events:**
  - `onEvent` is set before `start()`, so a module can report racks and positions as soon as it
    is made. The screenshots and the tests rely on it.
  - Events may come on any queue. The engine runs them at once if they are already on the main
    queue, and moves them there if not.
  - **A position says how it is known** (`RackPosition.Basis`), because a Companion button shows
    it (§3.1) and a count is not a sighting:
    - `reported`: the host said so (ProLink's answer to a ShowRack straight to the rack, an OSC
      host's reply, REAPER's track list, Cantabile's current song);
    - `seen`: SuperRack's window showed the target's name when the driver landed, and no other
      rack has it;
    - `counted`: Remora counted the steps it sent (SuperRack MIDI with no window to read, one the
      window disagrees with, or a landing on a name several racks share; any single step; a
      ProLink rack reached by NavigateRack, whose answer says the step was taken, not where it
      landed);
    - `sent`: a command for that rack went to a host that hasn't answered (a MIDI host never does).
    An answer for the rack Remora already sent turns `sent` into `reported`.
- **Later:**
  - the inputs that feed each rack (routing, stage 3);
  - `closePluginWindows`, and `action(String)` for a module's own buttons (§5);
  - `Codable` (§7).

Rules every host module keeps:

- **Show, don't change the sound.** Remora's job is to show plug-ins.
  - Some hosts' only remote "select" loads something: a MainStage patch, a Gig Performer
    rackspace, a Cantabile song, a VSTHost performance, or a VST Live song or layer. Logic is
    gated too: by default its focused track is ready to record, and live MIDI goes to the selected
    track.
  - Such a module sets `capabilities.showChangesSound`, and its settings say so plainly.
  - The engine sends it nothing until the user ticks that they understand (`Bridge.hostPerform`),
    and the shared modules hold everything of their own too, questions included (`held`). Picking
    it unticked turns Follow off (`Settings.pick(host:)`), and a show of the rack it is known to be
    on sends nothing, as that could load it again.
  - It is only safe where those patches or rackspaces are views onto processing that always runs.
- **A command the host can't do is logged and dropped**, never faked. Examples: ProLink carries no
  MIDI, so a learned control's CC goes nowhere (logged once), and Logic has no plug-in steps.
- **A send whitelist.** A host module's transport sends only the commands it lists, as a console's
  read guard does. `ProLinkConsole.commands` holds ProLink's five: GetRacksInfo, ShowRack,
  NavigateRack, NavigatePlugin and SetViewMode.
- **SuperRack's window rules** (AGENTS.md) live inside the SuperRack modules and nowhere else.
  They reach the guard through `PluginWindowPlatform`, and no other module sees it.
- **`reach` says where the module can run.**
  - A `local` module needs the host's computer: a virtual MIDI source, Accessibility, or a session
    file on disk.
  - A `network` module can drive a host on another computer. ProLink is `network`, because
    SuperRack dials Remora.
- **Overrides are per host.**
  - Today's `overrides` (channel key → rack index) stay where they are. They belong to both
    SuperRack modules, which see the same rack list.
  - Other hosts keep theirs under their own options.
- **Every other host's own settings** are a `HostSettings` under `hosts` in settings.json, by
  module id (§5): address, port, reply port, MIDI channel, typed racks and the sound tick. The
  module's `HostDefaults` says which of these it has and what they start as. A host at its
  defaults leaves no entry, and a file with no `hosts` key reads as all defaults.

### 2.4 Shared drivers

Two shared modules are built (stage 5a), in `RemoraHosts/Shared`. A host on one of them is a spec:
its `ModuleInfo`, what it sends to show and step, what it asks, how it reads answers, and its
whitelist. Stage 5b put two shared transports beside them, for hosts with a module of their own:
`HTTPGet` (REAPER) and `WebSocketClient` (Cantabile).

| Driver | What it is | Used by |
|---|---|---|
| `OSCHostModule` | An `OSCHostSpec` run over UDP: `show(index, racks)`, `step(±1)` or nil, `ask` (sent when the link opens and on Resync), `read` (an answer to racks or a position) and `isAllowed`, the whitelist. Answers come back to the socket that sent, or to a reply port of Remora's own (`HostDefaults.replyPort`). | Ableton (AbletonOSC), LiveProfessor, Gig Performer, VSTHost |
| `MIDIHostModule` | A `MIDIHostSpec` run on Remora's MIDI port, on the host's channel from `HostSettings`: `show(index)` and `step(±1)` as CCs or Program Changes, and `isAllowed`. A MIDI host never answers: its racks are typed and its position is what Remora last sent. | MainStage, Logic, VST Live |
| `HTTPGet` | One GET on a `TCPStream` of its own, as HTTP/1.0 so the answer is never chunked. The answer ends at Content-Length or at the close; 3 s and 4 MB at most; then the stream is stopped, so it never dials again. | REAPER |
| `WebSocketClient` | RFC 6455 over a `TCPStream`: the upgrade with its key checked, masked text frames out, pings answered, pieces joined, 8 MB a message at most, and a server's close answered and reported. SHA-1 is Remora's own, as the core imports only Foundation. | Cantabile |
| `ProLinkConsole` | The console end of ProLink: listen, handshake, keepalive, commands one at a time, rack records. Built in stage 2, in `RemoraHosts/SuperRack`. | SuperRack ProLink |
| `SuperRackDriver` | Counted Next/Previous with a home, one message per step, re-anchored by a `RackNameReader` sighting. It stays in `RemoraHosts/SuperRack`: no other host needs counting from a home yet. | SuperRack MIDI |

What the two shared modules do alike:

- **The whitelist is a precondition.** Every message goes through the spec's `isAllowed` before it
  is sent, and anything else stops the app: it is a bug, not a run-time choice.
- **Where the host is.** A show sets the position at once, as `sent`. A host that answers corrects
  it, or confirms it as `reported`; one that doesn't is taken to have done it, and stays `sent`.
  A native step is `counted`. A step from an unknown position sends nothing (logged
  once). With no native step, a step shows the rack beside the last one.
- **What it can't do** (plug-in steps, the overview, the rack page, a learned control's CC) is
  logged once and dropped.
- **Resync** forgets the position and asks again, or, for a MIDI host, waits for the next show.
- **Typed racks** (`HostDefaults.typedRacks`) stand in for a host that can't list its own. The
  user types them in the host's order on the Plug-in Host tab, and channel names are matched
  against them.
- **The link.** An OSC host that is asked something reports `.link(.connecting)` as it asks and
  `.link(.connected)` at its first answer. One that never answers reports no link, and the tab says
  to check that it moves.

### 2.5 Registry

- **Lists:** each module target exports a list, `RemoraConsoles.all` and `RemoraHosts.all`.
- **Entries:** an entry (`ConsoleModuleEntry`, `HostModuleEntry`) is a module's `ModuleInfo` plus a
  `make` closure that builds it from a `ModuleContext`.
- **Finding a module:** `ModuleRegistry.standard`, in RemoraEngine, holds both lists and finds an
  entry by id or legacy id.
- **An id this build doesn't know** comes back nil. The engine then says "<id> is not in this
  version of Remora", in the log and the status. It never swaps in another module.
- **Nothing loads at run time**, so the app stays one signed, notarised bundle. Outside programs
  plug in over the wire instead (§7).

Built so far:

| Kind | id | Legacy id | Title |
|---|---|---|---|
| console | `yamaha.ql` | `yamahaCLQL` | Yamaha QL |
| console | `yamaha.cl` | — | Yamaha CL |
| console | `yamaha.dm` | `yamahaDM` | Yamaha DM7 / DM3 |
| console | `yamaha.pm` | — | Yamaha RIVAGE PM |
| console | `allenheath.qu` | `ahQu` | Allen & Heath Qu |
| console | `allenheath.dlive` | `ahDLive` | Allen & Heath dLive |
| console | `allenheath.avantis` | — | Allen & Heath Avantis |
| console | `allenheath.sq` | `ahSQ` | Allen & Heath SQ |
| console | `behringer.x32` | — | Behringer X32 / Midas M32 |
| console | `behringer.wing` | — | Behringer Wing |
| host | `superrack.midi` | — | SuperRack (MIDI) |
| host | `superrack.prolink` | — | SuperRack (ProLink) |
| host | `ableton` | — | Ableton Live (AbletonOSC) |
| host | `logic` | — | Logic Pro |
| host | `mainstage` | — | MainStage |
| host | `liveprofessor` | — | LiveProfessor |
| host | `gigperformer` | — | Gig Performer |
| host | `vsthost` | — | VSTHost |
| host | `vstlive` | — | VST Live |

### 2.6 Adding a module

[docs/MODULES.md](MODULES.md) is the guide, with a worked example that is built and tested with
everything else (`ModuleGuideTests`). In short:

1. **Pick an id**, such as `maker.model` or the host's name. It is stored in settings.json, so it
   never changes. An old name goes in `legacyIDs`.
2. **Write the module** in its maker's folder in RemoraConsoles or RemoraHosts. It reaches the OS
   only through `Platform`.
3. **Guard it:**
   - a console module gets one pure read guard, and its transport refuses anything else;
   - a host module gets a send whitelist, and the sound gate if showing changes the sound.
4. **Test it:**
   - run the guard on every message the module can build;
   - test its parsing on bytes from the maker's documents or from captures;
   - for a desk, add a fake in `tools/` that fails on any non-read, as `fake-ql.py` does.
5. **Register it:** add its entry to `RemoraConsoles.all` or `RemoraHosts.all`. It is
   `experimental` until it has run on the real kit.
6. **Document it:**
   - a PROTOCOL.md section, marked "experimental, from documents", with its sources;
   - a row in the README's table.

## 3. The engine

The engine is `Bridge`, in RemoraEngine. The name stayed, to save churn.
- **What it holds:**
  - One console module, made from `settings.console`, and one host module, made from
    `settings.pluginHost`.
  - A change of either setting makes a new module. Any other change of settings goes to the host
    module's `update`.
  - Running a main and a spare SuperRack at once is a later step: both would get the same show.
- **What it keeps:** Follow, the no-rack behaviour, Learn and its timing guards, controls, OSC, the
  status and the testing hooks.
- **What moved out:** the session reload timer, into SuperRack MIDI's module. That module also
  starts and stops the plug-in window guard.

```
console module ──ConsoleEvent──▶ engine ──HostCommand──▶ host module
                                 ▲    │                      │
           OSC /remora/*, menu ──┘    └─▶ status, UI ◀──HostEvent
```

The OSC addresses stay as they are, and each maps to a command:

| OSC | Command |
|---|---|
| `/remora/rack/next`, `/remora/rack/prev` (`/previous`) | `step(±1)` |
| `/remora/rack/open` | `openRack` |
| `/remora/overview` (`/remora/rack/overview`) | `overview` |
| `/remora/plugin/next`, `/remora/plugin/prev` (`/previous`) | `stepPlugin(±1)` |
| `/remora/rack/resync` (`/remora/resync`) | `resync` |
| `/remora/rack/select <n or name>` | `show(index)`, a name matched by the engine |
| `/remora/follow <0 or 1>`, `/remora/follow/toggle` | the engine |
| `/remora/cc <n> <v>` | `cc(number:value:)` |
| `/remora/state/query` | the engine: the state feed sends everything (§3.1) |

A learned control's action maps to the same commands.

### 3.1 The state feed (built 2026-11-21)

Remora only listened, so a Companion module driving it fired blind. The engine now also says what
it knows, as OSC to one target (`StateFeed`, in RemoraEngine; `Settings.stateFeedSettings`).

- **Off by default.** Nothing is sent, and no socket is made, until the user ticks it on the
  Companion tab and gives an address and a UDP port (127.0.0.1 and 9021 to start).
- **When it sends.** Everything when the target's socket opens (the engine starting, or a new
  address or port) and on `/remora/state/query`. After that, on every change of the status or of
  Follow, only the messages that differ from what was last sent. A UDP socket to a port nobody
  listens on does not fail on loopback (seen 2026-11-21), so a listener that starts after Remora
  hears only changes until it asks: the Companion side sends a query when it starts.
- **What it sends,** one message to a datagram, never a bundle:

| Address | Arguments | From |
|---|---|---|
| `/remora/state/host` | `s` module id, `s` product (empty for a host this build lacks) | `settings.pluginHost`, `hostInfo` |
| `/remora/state/host/link` | `s` `none`, `listening`, `connecting`, `connected` or `failed`; `s` the log's line for it | `status.hostLink`; `none` while it is nil |
| `/remora/state/host/problem` | `s` why, empty when none | `status.sessionError` |
| `/remora/state/racks/count` | `i` | `status.racks` |
| `/remora/state/racks/names` | `s` per rack, in index order, so the nth is rack n (a skipped index gets an empty name) | `status.racks` |
| `/remora/state/rack` | `i` number from 1 (0: unknown), `s` name (empty: unknown), `s` basis or `unknown` | `status.position` |
| `/remora/state/follow` | `i` 0 or 1 | `settings.follow` |

- **It reports, it never claims.** The rack's third argument is the position's basis (§2.3), so a
  rack the driver only counted to says `counted`, never `reported`.
- **Not sent:** the selected channel, the rack it maps to, the console's link, the sound gate, the
  plug-in windows. Each would be one more row, if a Companion module needs it.
- **Tests:** `StateFeedTests`, through the engine on `TestPlatform`'s UDP.

## 4. Mapping a channel to a rack

1. **Override** for the channel; an ST IN R half takes its L half's. Built.
2. **Routing,** while it is on (§4.1). Built in stage 3, experimental, off by default.
3. **Name:** `RackMatcher` (exact, then stem; "n/a" never matches), with ST IN halves matched
   without their L/R. Built.

`Bridge.mapping(for:)` returns a `ChannelMapping`: the rack, how it was found (`MappingSource`:
override, routing with its path, or name), and what routing and the name each say.
- **On the Channels tab,** while routing is on: routing's answer beside each channel, the path on
  hover, and a warning where routing and the name pick different racks. The picker's automatic
  entry says which won ("By routing: 5 hh 1").
- **In the status line:** ", by routing (Rio-A dante out 5 → DVS dante in 9 → host in 9)". The
  menu says "(by routing)".

### 4.1 Routing (stage 3)

The types are in `RemoraCore/Routing.swift`:

```swift
public struct AudioPort: Hashable, Codable {    // not Port: Foundation has one
    public enum Domain: String, Codable { case dante, aes67, madi, usb, aes50, adat, analog, channel, host, other }
    public enum Side: String, Codable { case input = "in", output = "out" }
    public var device: String       // "Rio3224-D2", or `desk` (the console) or `host` (its inputs)
    public var domain: Domain
    public var side: Side
    public var channel: Int         // from 1
}
```

- **`PatchLink`:** audio goes from one port to another.
- **`PortRun`:** a run the user declares, one per line, for links Remora can't read:
  `desk channel out 1-32 > desk dante out 1`, `MADI card madi in 1-64 > host in 1`.
- **`PatchGraph`:** every link, searched by `rack(from:racks:)`, which answers one rack with its
  path, none, or several (`RoutingAnswer`).
- **`DantePreset`:** the subscriptions in a Dante Controller preset, read by `DantePreset.read`
  (`XMLParser`; a DOCTYPE or entity declaration is refused before parsing, 4 MB at most). A
  subscription that names a device or label the preset lacks is listed as unresolved.
- **`RoutingSettings`:** the `routing` key (§5).

Three kinds of fact meet in a `PatchGraph`:

- **The desk** (`ConsoleEvent.routes`): each channel's own ports. The CL/QL reads
  `MIXER:Current/InCh/Patch` and `StInCh/Patch` with `get`, at connect, every 30 s and from NOTIFY
  lines, only while routing is on; `DANTE<n>` is `desk dante in n`. Every input channel also has its
  own signal, `desk channel out n`, for a direct out declared as a run.
- **The wire between:** the preset's subscriptions, and the declared runs.
  - The preset device the user names as the desk is read as `desk`.
  - The device named as the host's (Dante Virtual Soundcard, say) has its receive channel N
    joined to `host in N`.
- **The host** (`Rack.inputs`): the host inputs, from 1, that feed each rack. SuperRack MIDI reads
  them from the session's `routes` table (in the copy), SuperRack ProLink from the rack list's
  first input channel and input count.

**How a channel's rack is found:**
- The search goes back from the channel's own ports to everything that feeds them (the stage-box
  output the desk takes), then forward from all of those.
- That covers both kinds of rig: the host on a direct out, and the host fed the same stage-box
  input as the desk.
- One rack whose input is reached: mapped by routing. None, or several: the name decides, and the
  Channels tab says why.
- A patch that arrives after the selection is followed, as late names are. Turning routing on or
  off reconnects the console, so it starts or stops reading the patch.

Where the facts come from (built rows say so):

| Side | Source | Status |
|---|---|---|
| Yamaha CL/QL | RCP `MIXER:Current/InCh/Patch` and `StInCh/Patch` (read-only, e.g. `DANTE1`). Later: `DanteOutPort`, `OmniOutPort` and `SlotOut1–3Port`, for direct outs. | **built** for the input patch, `DANTE<n>` only; Companion's parameter lists; not run |
| Yamaha PM | `InCh/Patch` for banks A and B; `InCh/PatchSelect` for the live bank | Companion's list and Yamaha's OSC spec; not run |
| X32, M32 | `/ch/NN/config/source`, `/config/routing/…`, `/outputs/*/src`, `/-stat/xcardtype` | the X32 OSC document |
| Wing | `/ch/N/in/conn/grp` and `/in`; port names `/io/in/<grp>/<n>/name` | the Wing OSC document |
| A&H, Yamaha DM | nothing; the classic Qu pushes only USB, local or dSNAKE source | documents |
| Dante | an imported Dante Controller preset file, or links the user declares. Remora doesn't read Dante live. | **built**; read against a preset Dante Controller saved (docs/PROTOCOL.md) |
| AES67 | SAP announcements (RFC 2974, UDP 9875) name the streams, not who receives them | standard |
| MADI, USB, AES50, ADAT | declared once as a run, e.g. `QL1 madi out 1-64 > MGB madi in 1` | **built** |
| SuperRack | the session's `routes` table (device input channel → rack, from the copy); ProLink's `startingInputChannelIndex` and `numOfInputs` | **built**; session copy read and ProLink run, both 2026-11-07 |
| SuperRack's inputs | Performer: the Core Audio device's channels and names (`kAudioObjectPropertyElementName`). SoundGrid: the session's `device_channel_info` table, which is empty in a Performer session. | Core Audio from the SDK headers; SoundGrid not looked at |
| REAPER | web `GET/TRACK/n/I_RECINPUT` (start channel, plus stereo and multichannel bits) | REAPER's own `main.js` |
| Ableton Live | AbletonOSC `input_routing_type` and `input_routing_channel` (display names) | community |
| The other hosts | nothing readable: the user types the table | — |

Routing reads follow the read-only rule like everything else: they are `get`s.

## 5. Settings and the UI

**The file.**
- **Built:**
  - `console` and `pluginHost`: module ids, written beside the old keys.
  - `consoleKind` is still read, as a legacy id. It is still written while the console has one,
    so 0.3 reading a newer file keeps its desk. A console 0.3 doesn't have writes no
    `consoleKind`, rather than a wrong one.
  - **Reading:** `console` wins, then `consoleKind`, then the QL. An old kind name found in
    `console` is read as its module id.
  - **An id this build doesn't know**, from a newer file, is kept as it is and shown as "not in
    this version". It is never swapped for another module.
  - `superRackEdition` (`performer` or `soundGrid`) and `proLinkPort` (50002): flat keys like the
    MIDI module's, read by both SuperRack modules (stage 2).
  - `routing` (stage 3): `enabled`, `deskDante`, `hostDante`, `runs` (one line each) and `dante`, the
    last preset imported, as its devices, subscriptions and unresolved ones. Written only once it
    differs from the default, so a file that never used routing gains no key. Each field reads on
    its own: one of the wrong type is dropped, not the rest.
  - `hosts` (stage 5): every other host module's `HostSettings`, by module id (§2.3). Written
    only for a host away from its defaults, so a file that never used one gains no key. One
    host's bad entry drops that host, not the rest.
  - `stateFeed`: the state feed's `enabled`, `host` and `port` (§3.1). Written only once it differs
    from the default (off, 127.0.0.1, 9021); each field reads on its own.
- **Unchanged keys:**
  - `consoleHost` and `consoleMIDIChannel`.
  - SuperRack MIDI's flat keys (`midiChannel`, `ccBase`, `stepMilliseconds`, `mode`,
    `sessionPath`, the plug-in window switches, …), so nothing moves for anyone using it today.
    The module reads them through `Settings.driverConfig` and `pluginWindowOptions`.
- **Tests** (`ModuleSettingsTests`): a 0.3.1 file with every key away from its default reads the
  same. Saving it keeps every key and value, and adds only `console`, `pluginHost`,
  `superRackEdition` and `proLinkPort`.
- **Later:** consoles' own options, the same way, if a desk ever needs more than an address and a
  MIDI channel.

**Options** (later).
- A module lists `ModuleOption`s: text, a number with a range and unit, a toggle, a choice, an IP
  address, a port or a path. The app draws them as a form.
- A module that needs more gets a panel of its own, registered in the app by module id. Examples:
  SuperRack MIDI's Learn buttons, the plug-in window options and the mapping export.
- A web UI (§8) would draw the same list.

**Where things appear.**
- **Console tab** (built):
  - the picker lists the registry's consoles and marks the experimental ones;
  - an unknown id gets a "(not in this version)" row;
  - below it, the module's about text, its connection fields and, later, its options;
  - grouping by maker comes when the list grows (stage 4).
- **Plug-in Host tab** (built in stage 2; it was the SuperRack tab):
  - the host picker, marked as the Console tab's is, and an Edition picker for SuperRack;
  - the module's about text, then its panel: SuperRack MIDI keeps its old sections, and ProLink's
    shows the link, the port, the racks and the set-up steps;
  - the plug-in window options, shared by both SuperRack modules; showing the new rack's plug-in
    is MIDI only;
  - any other host (stage 5) gets one panel drawn from its `HostDefaults`: the link line, the
    address and ports (UDP, or TCP for REAPER and Cantabile) or the MIDI channel, the racks with
    Resync and the rack steps, a typed-racks editor, the sound tick with its warning, and the host's
    set-up steps.
- **Channels tab** (stage 3): a Routing… button opens routing's sheet: the switch, the Dante preset
  (import, forget, which device is the desk and which the host), the declared runs with their
  errors, and how many links there are. With routing on, a routing column appears (§4).
- **Companion tab:** the OSC listener and its addresses, then Remora's state (§3.1): the switch,
  the address (applied on Return or Set), the port, and the addresses it sends.
- **The menu** (built in stage 2): Go to Rack (from `HostEvent.racks`) and Resync name the host.
  Close Plug-in Windows shows only for SuperRack, and Save SuperRack Mapping only for SuperRack MIDI.
  A host held by the sound gate says so in the status lines.
- **The CLI** keeps every flag. `--probe … --console KIND` takes module ids as well as 0.3's kind
  names (built).

## 6. SuperRack: two modules, two editions

- **SuperRack — MIDI** (`superrack.midi`, built) is the code Remora has always had: the counted
  driver, the session copy, the log tail, the window guard and the mapping export.
- **SuperRack — ProLink** (`superrack.prolink`, built in stage 2, supported since 2026-11-07)
  plays the console for SuperRack's "ProLink LAWO Console Remote" controller.
  - **Sources:** interoperability only, from LAWO's mc² firmware scripts (a public download) and
    our own captures (2026-11-07). No licence bypass. AGENTS.md's ProLink line says so.
  - **Showing a rack:**
    - SuperRack dials Remora on TCP 50002 (the `proLinkPort` setting). Remora reads the rack list,
      which includes each rack's first input channel.
    - Remora shows a rack with ShowRack on that channel, as the mc²'s hot-rack key does
      (`waves_osc_api.tcl:1062`).
    - A rack with no input channel is reached with NavigateRack from the nearest rack that has one.
      That route reached Rack 12 from mains on 2026-11-07.
    - Commands go one at a time, the next when SuperRack has answered the last, as the mc² sends
      them (`waves_osc_api.tcl:1150`). A newer move drops the moves still queued.
  - **The other commands:** Next and Previous Rack are NavigateRack 0 and 1, plug-ins
    NavigatePlugin 0 and 1, and the pages SetViewMode 2 (rack) and 3 (overview). Each did that on
    SuperRack's screen on 2026-11-07 (docs/PROTOCOL.md).
  - **Where it runs:**
    - It needs no MIDI port and no session file, so SuperRack can be on another computer.
    - The plug-in window guard still works when SuperRack is on this Mac. Showing the new rack's
      plug-in stays MIDI only: it is a bounce through the overview, timed against SuperRack's MIDI.
    - SuperRack's PORT has to be a wired Ethernet interface: on Wi-Fi, SuperRack can't start its
      console client (seen 2026-11-07).
- **Each module has an Edition option** (built in stage 2), Performer or SoundGrid, which picks the
  paths. SoundGrid's come from the guide and the installed app; it hasn't been run.

| | Performer (run) | SoundGrid (from the guide and the installed app; not run) |
|---|---|---|
| App | `com.WavesAudio.SuperRack-Performer` | `com.WavesAudio.SuperRack-SoundGrid` |
| Session | `/Users/Shared/Waves/SuperRack Performer/Sessions/CurrentSPRKP.dat` + `-wal`, `-shm` | `/Users/Shared/Waves/SuperRack SoundGrid/Sessions/`; the guide says `CurrentSPRK.dat` + `-journal` |
| Log | `~/Library/Logs/Waves Audio/SuperRack PerformerApplication.log` | `~/Library/Logs/Waves Audio/SuperRack SoundGridApplication.log`, assumed from Performer's |
| Windows | `C:\Users\Public\Waves\…`; the two guides disagree on the folder | the same |

The session reader copies whichever of `-wal`, `-shm` and `-journal` exist, and reads the copy.

## 7. The remote split (design only)

Remora would run twice in three cases:
- when the desk's control network can't be reached from the host's computer;
- when one desk feeds two hosts (a main and a spare SuperRack);
- when the host runs on Windows.

```
desk side                                         host side (the host's computer)
console module ─▶ link sender ══ TCP 9021 ══▶ "Remora link" console module ─▶ engine ─▶ host module
```

- **The engine runs on the host side**, because most host modules are local: the MIDI source,
  Accessibility, the session file.
- **The desk side** runs a console module and forwards its `ConsoleEvent`s. It accepts nothing
  back, so it stays read-only by construction.
- **The wire** is TCP on port 9021, next to OSC's 9020, carrying newline-delimited JSON.
  - It opens with a hello: `{"remora":1,"role":"console","module":"yamaha.ql","model":"QL1"}`.
  - Then one event per line: `{"selected":"in12"}`, `{"names":{"in12":"Lead Vox"}}`.
  - A keepalive goes every 2 s, and the link is dropped after 6 s without one.
  - The hello carries a shared key, if one is set.
  - Several host sides can take the same desk side.
- **Over OSC**, the same events let anything be a console: Mixing Station, a Companion trigger, a
  script on a Pi.
  - The addresses: `/remora/console/selected ,s <key> [s <name>]`, `/remora/console/names …`.
  - That is also how outside code plugs in: over the wire, never loaded into Remora.
- **The network host modules need no split.** ProLink (SuperRack dials Remora), REAPER, Ableton,
  LiveProfessor, Gig Performer, VSTHost and Cantabile already work across a network.

## 8. Windows and Linux

Stages W1 and W2 of the Windows port are built (2026-11-22): the engine, every module and the
command line, headless, on Winsock (W1), and MIDI through WinMM with the computer kept awake (W2).
They have been run against the fake desks and hosts on a Windows 11 VM, never against real kit
(the README's status). W2's port has sent to a Windows MIDI Services loopback pair on that VM,
heard by a listener on the other side, not by SuperRack or VST Live. The VM's one other output,
Microsoft GS Wavetable Synth, would not open there ("Undefined external error"; the VM has no
sound device). Only the platform services and the app differ by system. Linux would take the same targets as Windows, but
nothing has been built on it.

| Service | macOS | Windows (built: W1, W2) | Windows, later | Linux |
|---|---|---|---|---|
| TCP, UDP, OSC | Network.framework (RemoraApple) | BSD sockets on Winsock (RemoraSockets) | — | the same RemoraSockets, on POSIX |
| MIDI source and inputs | CoreMIDI virtual source | W2: WinMM on a loopback port the user makes and names as Remora's port; inputs only where Windows MIDI Services shares them (RemoraWindows) | a port Remora makes itself, through Windows MIDI Services' App SDK | an ALSA sequencer port |
| Window automation (SuperRack's guard and rack name) | Accessibility | none | W5: UI Automation, with its own captures | — |
| Audio interface channel names | Core Audio `'lchn'` | none | ASIO channel info | PipeWire or JACK port names |
| Staying awake | a `ProcessInfo` activity, held by the engine (`Platform.stayAwake`) | W2: `SetThreadExecutionState` (system required), power throttling off, and 1 ms timers while MIDI goes out | — | an inhibitor lock |
| SQLite | the SDK's | Windows' own `winsqlite3` (CSQLite) | — | the system's |
| Files | `~/Library/Application Support/Remora`, `~/Library/Logs` | `%APPDATA%\Remora`, `%LOCALAPPDATA%\Remora` (`Places`) | — | XDG folders |
| UI | menu bar + SwiftUI | Remora.exe in a console window; settings.json by hand (`--settings`) | W3: a tray icon and a local web page | the same web page |

- **RemoraSockets** is one file of BSD calls (`Sock`) worded for Winsock and for POSIX, and the
  links on top of it, shared by both:
  - **One thread per connection** (`SocketPump`) reads with `poll`/`WSAPoll` a fifth of a second
    at a time, so it notices a stop without the handle being closed under it. Only that thread
    closes the handle, so a number the system hands out again is never touched by mistake.
  - **Connects** are non-blocking, 4 s per address, IPv4 first, and stop at once when asked.
  - **The links behave as RemoraApple's do:** the same reconnect delays (3 s after a refusal, 2 s
    otherwise), "closed by the desk" when the peer closes, errors in the same words ("connection
    refused"), and a listener that retries a port in use quietly four times, then says another
    program has it.
  - **SIGPIPE** is off on every send (`SO_NOSIGPIPE`, `MSG_NOSIGNAL`); Winsock has none.
  - **`SO_REUSEADDR`** is set on POSIX only. On Windows it would let another program take a port
    Remora holds.
  - The tests run it on macOS too (`SocketPlatformTests`, and ProLink over its listener in
    `TCPServerTests`), so a change to it is tested on both systems.
- **MIDI on Windows (W2) is a loopback port the user makes, opened through WinMM** (decided
  2026-11-22), rather than a port Remora makes itself through Windows MIDI Services:
  - **A port of Remora's own**, as the Mac's virtual source, needs Windows MIDI Services' API
    (`Windows.Devices.Midi2`, a virtual device). It is still a preview NuGet package, not part of
    Windows. The Tools carry a copy for their own apps only, and Swift would reach it only through
    a WinRT projection Remora doesn't have.
  - **Windows MIDI Services itself** is in Windows 11 24H2 and later only, switched on in phases
    through 2026. Windows 10 and older Windows 11 have only the classic stack.
  - **WinMM is in every Windows,** a C API Swift calls through WinSDK, and every host that reads
    MIDI on Windows can read its ports, whichever stack is underneath. A loopback made in loopMIDI,
    or in Windows MIDI Services (its Loopback Setup, or the `midi` console), is a WinMM port.
  - **Windows MIDI Services' loopback is a pair,** not one port. `midi loopback create
    --root-name "Remora"` makes "Remora (A)" and "Remora (B)", and WinMM shows each as an input
    and an output: what goes out on A comes in on B.
    - Seen on winlab, 2026-11-22: Windows MIDI Services Tools 0.99.103-preview.14, from
      Microsoft's GitHub release. Their installer also brings the .NET 10 Desktop Runtime and
      the Visual C++ runtime, and needs Windows 11 25H2 or later.
    - There the console made the pair, but answered "Saved to Config: No" to `--save-to-config`,
      so the pair goes when the MIDI service restarts.
  - **The cost:** the user makes the port once, named as `midiPortName` ("Remora"), or a pair
    from that name, and it doesn't come and go with Remora. If it isn't there at launch, the log says what to make and lists the
    outputs there are, and nothing is sent until Remora restarts.
  - **Later:** once the App SDK comes with Windows, a port Remora makes itself.
- **The port (`WinMMPort`, RemoraWindows):**
  - **Out:** the first output named as `midiPortName`, ignoring case and surrounding spaces, and
    cut to WinMM's 31 characters. With none, the A side of a pair made from that name ("Remora
    (A)"), so the host listens to B. It is opened once, at launch. A send that fails is logged once,
    since what Remora counted may then be wrong (Resync). Closing never calls `midiOutReset`,
    which would send note-offs on every channel.
  - **In:** every other input, for learned controls, read as the Mac's are (CC, note on, note
    off). Its own port's input is never opened, nor either side of its pair: a loopback hands
    back what Remora sends. The first build opened "Remora (B)" and heard its own CCs (winlab,
    2026-11-22).
  - **Only where inputs are shared.** Windows MIDI Services lets every program open every port,
    and puts its own WinMM driver, `wdmaud2.drv`, among Drivers32's `midi` values (seen on winlab,
    2026-11-22). Without it, a Windows MIDI input belongs to the first program that opens it, and
    Remora would take a controller from the plug-in host. So without it Remora opens no input,
    and says so.
  - New inputs are looked for every 5 s, and ones that went away are closed.
- **Staying awake (`WindowsAwake`):** the engine holds it from start to stop, on its own thread,
  because `SetThreadExecutionState` belongs to the thread that set it.
  - `ES_CONTINUOUS | ES_SYSTEM_REQUIRED`: Windows doesn't go to sleep while the engine runs; the
    display still may.
  - Power throttling off for the process: no EcoQoS, and its 1 ms timer requests honoured with no
    window showing, which Windows 11 doesn't otherwise promise.
  - The Mac's activity leaves idle sleep to the user's settings. Windows holds it off, because a
    show PC nobody touches during the show would otherwise sleep.
  - On winlab `powercfg /requests` listed Remora.exe under SYSTEM while it ran, and nothing once
    it had quit (2026-11-22).
- **Modules run where their `platforms` says** (MODULES.md §6). The engine refuses any other, and
  says why in the log and the status: "Logic Pro runs only on macOS, not Windows". On Windows that
  leaves every desk; SuperRack over ProLink, REAPER, Ableton, LiveProfessor, Gig Performer, VSTHost
  and Cantabile; and, with a MIDI port, SuperRack's MIDI module and VST Live, which run on Windows
  too. Logic and MainStage are macOS apps.
- **SuperRack's MIDI module on Windows is experimental** (`untried`), though it is supported on
  macOS. Nobody has captured whether SuperRack's MIDI Controller on Windows hears a loopback port,
  or whether it steps one rack a message there as it does on macOS. Nobody has captured where it
  keeps its session either, so `sessionPath` has to be typed. With no window guard (W5) it reads
  neither the rack's name nor its plug-in windows: it only counts. A dry run (`--dry-run`, or a
  test's sink) still makes a host module, because its MIDI goes to the stand-in, so the engine's
  tests and the fake QL's dry run run on Windows as they do on the Mac.
- **Timers:** Windows rounds a short sleep up to its ~15.6 ms tick unless a program asks for 1 ms
  (`timeBeginPeriod`). On winlab (2026-11-22, its CPU busy, at AboveNormal priority) a 2 ms sleep
  took 18 ms by default and 8.4 ms with 1 ms timers. SuperRack's rack steps are 2 ms apart, so a
  15-rack move would take a quarter of a second instead of 30 ms. So the MIDI port asks for 1 ms
  timers (`timeBeginPeriod(1)`) with its first message, and lets them go 2 s after its last
  (`BusyHold`); the log says so the first time. The two tests that time those steps ask for 1 ms
  timers on Windows too (`PreciseTimers`), as they send to a stand-in, not the port.
  - **Measured on winlab** (2026-11-22, Arena holding the CPU): 15 sleeps of 2 ms took
    346–783 ms by default and 123–249 ms with the port's 1 ms timers, over five runs
    (`testThePortsTimersKeepTwoMillisecondSteps`).
  - **On the real port** (winlab, 2026-11-22, Arena holding the CPU): a listener on "Remora
    (B)" heard a rack move's 2 ms steps with a median gap of 2.7–3.9 ms over three runs. The
    longest gap was 33 ms, and an 18-step move took 44–92 ms.
  - **A dry run keeps Windows' tick:** it has no port, so nothing asks for 1 ms timers. The fake
    QL's dry run logged a rack move's 2 ms steps 13–21 ms apart.
- **Remora.exe** is `Sources/Remora/Windows/main.swift`: the shared command line (RemoraCLI), with
  the engine run headless when no read command is given. The Mac's app-only flags (`--screenshots`,
  `--film`, `--plugin-windows`, `--through-app`) are refused with a reason.
- **Building:** `swift build` and `swift test` with the Swift for Windows toolchain and Visual
  Studio's build tools, from a Developer Command Prompt (or after `vcvars64.bat`).
- **Not yet:** a release build, packaging (W4: the Swift runtime beside the exe, or static; an
  installer; unsigned, as the rest of the fleet's Windows builds are), and SuperRack's Windows
  paths, which have not been captured (§6).
- **Later stages:** W3 the tray and the web page, which would also serve the Mac; W4 packaging;
  W5 SuperRack's window guard over UI Automation, which needs captures of SuperRack on Windows
  first.

## 9. The modules

### Consoles

| Module | id | Status | Built | Follows | Names | Routing | Transport |
|---|---|---|---|---|---|---|---|
| Yamaha QL | `yamaha.ql` | **supported** (QL1, live show) | yes | the selected channel, editor port | RCP | `InCh/Patch`, `StInCh/Patch`, while routing is on (built, not run) | TCP 50000 + 49280 |
| Yamaha CL | `yamaha.cl` | experimental | yes (stage 4), the QL's code | as the QL (one Yamaha spec covers both) | RCP | as the QL | TCP 50000 + 49280 |
| Yamaha DM7, DM3 | `yamaha.dm` | **supported** (DM3; DM7 not tried) | yes | DM3: SEL on the editor port (`ChangeSelectedCH`); otherwise the channel on cue, with [CUE] > [SEL] Link on | RCP | none | TCP 49280 + 50368 (DM3) |
| Yamaha RIVAGE PM | `yamaha.pm` | experimental | yes (stage 4) | the channel on cue A or B | RCP, 288 inputs | not built (`InCh/Patch` A/B, `PatchSelect`) | TCP 49280 |
| A&H Qu-16/24/32/Pac/SB | `allenheath.qu` | experimental | yes | the channel on PAFL, with Sel follows PAFL on | SysEx | source push only | TCP 51325 |
| A&H SQ, Qu-5/6/7 | `allenheath.sq` | **supported** (SQ-5, live show; its MIDI and the Qu-5/6/7 not tried) | yes | the selected channel, remote port (`F7 … 09 0C`); learned controls over MIDI | the state's names section, and live renames | no | TCP 51326 + 51325, UDP 51320 for the model |
| A&H Avantis | `allenheath.avantis` | experimental | yes (stage 4), the dLive's code | no: names + learned controls | SysEx, inputs 1–64 | no | TCP 51325 |
| A&H dLive | `allenheath.dlive` | experimental | yes | no: names + learned controls | SysEx, inputs 1–128 | no | TCP 51325, no TLS |
| Behringer X32, Midas M32 | `behringer.x32` | **supported** (users' reports) | yes (stage 4) | `/-stat/selidx` (0–71), polled | `/ch/NN/config/name` and the like (12 characters) | not built (`config/source`, `/config/routing`, `/outputs/*/src`) | UDP 10023 |
| Behringer Wing | `behringer.wing` | experimental | yes (stage 4) | `/$ctl/$stat/selidx` (0–75), polled | `/ch/N/name` and the like | not built (`/ch/N/in/conn/*`, `/io/in/*/name`) | UDP 2223 |

- **Shared code.**
  - CL and QL are one implementation listed twice. A CL is labelled as untried without changing a
    QL user's code path. When the desk reports a CL model under the QL entry, or a QL under the CL
    entry, the status line says so.
  - Avantis and dLive share code the same way. Learned controls keep 0.3's source name, "dLive /
    Avantis", under both.
  - A 0.1–0.3 settings file can't name the new entries, so `consoleKind` is written as the older
    kind that runs the same code: `yamahaCLQL` for the CL, `ahDLive` for Avantis.
- **Qu-5/6/7** speaks the SQ's protocol (NRPN, with no SysEx, names or selection), not the classic
  Qu's. The Qu module's about text points there. Whether it has the SQ's remote port hasn't been
  seen; without it, the SQ entry stays live on MIDI alone, as before.
- **SQ** is two links in one (`AllenHeathSQConsole`): `SQRemoteLink` on the remote port for the
  selection, names and model, and the MIDI `AllenHeathConsole(.sq)` for learned controls. The
  module is live when the remote port is, or on MIDI when the remote port isn't answering.
- **Avantis V2.0** has 96 inputs, but its channel ranges are in a document not yet read. Until
  then, Remora reads 1–64.
- **PM.** It has no selected-channel parameter, and its screens can show up to three selected
  channels. So it follows cue, like the DM.
  - RCP on TCP 49280 is evidenced only by Companion's module; Yamaha documents OSC on UDP 49900.
  - PM's answer to `devinfo productname` hasn't been seen.
- **X32 sends** (`BehringerOSC.isReadRequest`):
  - `/info`, `/-stat/selidx` and the 72 name addresses, each with no arguments, and nothing else;
  - the selection five times a second, the names eight per tick at connect and every 30 s, and
    only `/info`, every two seconds, while the desk is silent;
  - **never** anything with an argument: `/` with a string sets any node;
  - **never** `/-action/*` or `/-prefs/*`;
  - `/xremote` and `/renew`, only if the user opts in: not built.
- **Wing sends:**
  - gets (an address with no arguments) on the same plan, and `/?`;
  - **never** blobs;
  - `/*s`, only if the user opts in: not built. Wing keeps a single subscription and the newest
    wins, so it would knock Companion off.
  - The order of `selidx` is inferred from the channel counts, not documented.

### Plug-in hosts

| Module | id | Status | Built | Show a rack | Steps | Rack list | Knows where it is | Routing | Reach | Changes sound |
|---|---|---|---|---|---|---|---|---|---|---|
| SuperRack — MIDI (Performer, SoundGrid) | `superrack.midi` | **supported** (Performer 15.15; SoundGrid not run) | yes, with the Edition option | counted Next/Previous | yes | session copy | window title, log | session routes | local | no |
| SuperRack — ProLink (Performer, SoundGrid) | `superrack.prolink` | **supported** (Performer 15.15.12.13, 2026-11-07; SoundGrid not run) | yes (stage 2) | ShowRack by input channel | NavigateRack, NavigatePlugin | rack records + change pushes | from its own commands | first input channel + count | network (TCP 50002, SuperRack dials) | no |
| REAPER | `reaper` | experimental | yes (stage 5b) | web `/_/40297;SET/TRACK/n/SEL/1;TRACK`: none selected, then n, then the list | by showing ±1 | web `/_/TRACK`, every second | track flags (2: selected) | later: `I_RECINPUT` | network (TCP 8080, the web interface) | no, unless a track arms when selected |
| Ableton Live | `ableton` | experimental; needs the AbletonOSC script (MIT, third party) | yes (stage 5a) | `/live/view/set/selected_track` | by showing ±1 | `track_names` | a listener, asked again every 5 s | later: input routing names | network (UDP 11000, answers on 11001) | no |
| Logic Pro | `logic` | experimental | yes (stage 5a) | counted steps over learned Select Next/Previous Track key commands (CC 22/20, 127) | yes | typed | no; Resync steps back once per typed track | no | local (MIDI) | **can**: a selected track may be ready to record, so gated |
| MainStage | `mainstage` | experimental | yes (stage 5a) | Program Change, typed patches only (128 at most) | by showing ±1 | typed | no | no | local (MIDI) | **yes**: loads the patch |
| LiveProfessor 2 | `liveprofessor` | experimental | yes (stage 5a) | `/Chains/Select n` (from 1) | `/Chains/Select/Next`, `/Previous` | typed (View Sets not used) | no | no | network (UDP, from 8000) | no; Global Snapshots never used |
| Gig Performer | `gigperformer` | experimental | yes (stage 5a) | `/GigPerformer/SwitchToRackSpace i` (from 0) | Next/Prev RackSpace | typed (`ListAllRackspaces`' reply undocumented) | no | no | network (OSC, Pro licence, from 54344) | **yes**: switches rackspace |
| VSTHost | `vsthost` | experimental | yes (stage 5a) | `/performance/num n` | by showing ±1 | typed | `/performance/num`, asked every 2 s | later: channel count only | network (OSC UDP 7701; Windows) | **yes**: loads a performance |
| Cantabile | `cantabile` | experimental | yes (stage 5b) | `/api/setlist` `loadSongByIndex`, the item's index (breaks count) | `loadNextSong` ±1, never wrapping | the set list's songs, without its breaks | `currentSongChanged`, and the item events | no | network (WebSocket, TCP 35007; Windows) | **yes**: loads a song, so gated |
| Steinberg VST Live | `vstlive` | experimental | yes (stage 5a) | MIDI action Select Song, CC 102 = the index from 0 (128 songs at most) | Next/Previous Song, CC 103/104 | typed | no | no | local (MIDI) | **yes** |

**Not built, because there is nothing to drive:**
- **Yamaha VST Rack Pro.**
  - Its remote is one MIDI port: CC maps to plug-in parameters, and Program Change recalls scenes,
    which are parameters.
  - Nothing selects a rack or says which rack is shown.
  - Its link to the desk is audio only, over Dante.
- **HOST LIVE.**
  - MIDI recalls snapshots, which are parameters.
  - Its "follow the console" recalls a DiGiCo console's snapshots by list position.
  - No strip select is documented. Whether Remora could play that console needs a capture.

**Later routes, each needing a capture:**
- Logic as a Mackie Control surface: bank and select, with names on the scribble strip.
- Gig Performer through a GPScript that opens a block's editor without switching rackspace.
- Cantabile's binding points (`availableBindingPoints`), for a show-editor command.
- VST Live's Select Layer, which may select a layer only for editing and so show without changing
  the sound.

## 10. Stages

Each stage lands on main by itself with every test green.
- **The check:** `Remora --headless --dry-run --host 127.0.0.1` against `tools/fake-ql.py`. The
  MIDI log was recorded before stage 1 and is diffed after each stage.
- `--probe`, `--racks`, `--mapping` and `--screenshots` are checked the same way.

1. **Seams, no change in behaviour.** Built 2026-11-07:
   - the module API types (§2), the registry and `ModuleContext`;
   - today's five desks wrapped as console modules, with legacy ids, and settings read and written
     as before;
   - SuperRack MIDI behind `HostModule`, so the engine speaks only commands and events;
   - the platform protocols, with the Apple code behind them;
   - the five targets and `PortabilityTests`.

   Checked against the build before it:
   - 87 tests pass: 74 before, and 13 new;
   - the fake QL's dry run sent the same 130 MIDI lines;
   - `--racks`, `--mapping` and `--probe` printed the same;
   - `--screenshots` drew the same six PNGs, byte for byte.

   The one change in the log: SuperRack's "reading its rack from its window" line now comes
   straight after the rack list, because the module starts the guard with the session.
2. **SuperRack editions and ProLink.** Built 2026-11-07:
   - the Edition option, with SoundGrid's paths, for both SuperRack modules and the window guard;
   - `superrack.prolink`: `ProLinkWire`, `ProLinkRack`, `ProLinkConsole` (with its send whitelist)
     and the module, over a `TCPListener` from `Platform` (`TCPServer` in RemoraApple);
   - `HostEvent.link`, for the status line;
   - the host picker on the renamed Plug-in Host tab, and the menu following the host.

   Checked against stage 1:
   - 124 tests pass: 87 before, and 37 new, with an in-process fake SuperRack and a loopback TCP
     test;
   - the fake QL's dry run sent the same MIDI as 0.3.1's build in the same conditions: 130 lines
     with SuperRack open (partway through the stage), and 67 with it closed, counting only (the
     final build);
   - `--racks`, `--mapping` and `--probe` printed the same;
   - `--screenshots`: the other tabs differ only in the tab bar; the Plug-in Host tab has its new
     pickers, and there is a picture of ProLink's.

   Run since: the ProLink module against SuperRack Performer, 2026-11-07. SuperRack answered all 27
   commands the module sent, and each did what it should on screen (docs/PROTOCOL.md), so the
   module is supported. Not run: SoundGrid.
3. **Routing**, off by default. Built 2026-11-07 (§4.1):
   - the model and the resolver (`AudioPort`, `PortRun`, `PatchGraph`), and `Bridge.mapping(for:)`;
   - SuperRack's racks' inputs, from the session's `routes` table and from ProLink's rack list;
   - the CL/QL's input patch, read only while routing is on;
   - the Dante Controller preset reader, and declared runs;
   - the routing sheet and the Channels tab's routing column.

   Checked against stage 2:
   - 138 tests pass: 124 before, and 14 new;
   - with routing off, the fake QL's dry run sent the same 67 MIDI messages as 0.3.1's build in the
     same conditions (SuperRack closed, counting only). The one change in the log is Resync's line,
     which now says where it goes;
   - `--racks` and `--mapping` printed the same. `--probe` printed the same lines, though the two desk
     links' lines interleave differently from run to run;
   - `--screenshots`: only the Channels tab changed (its Routing… button), and there are pictures of
     the routing sheet and of the Channels tab with routing on;
   - with routing on, the fake QL got 88 patch reads, all `get`s, and the probe reported 32 channels'
     patches;
   - DanteArchitect's example preset read as 9 devices and 17 subscriptions.

   Not run yet: a real desk's answer to the patch reads, and routing in the menu-bar app.
4. **Experimental desks.** Built 2026-11-07:
   - the CL and Avantis entries, on the QL's and the dLive's code;
   - `yamaha.pm`, on the RCP link the DM uses, with the PM's tables;
   - `behringer.x32` and `behringer.wing`: `BehringerConsole` and `BehringerOSC`, with its read
     guard, over a `UDPLink` from `Platform` (`UDPSocket` in RemoraApple);
   - `ConsoleChannel.main`;
   - fake desks: `tools/fake-rcp.py` (PM, DM7, DM3), `fake-behringer.py` (X32, Wing) and
     `fake-allenheath.py` (Avantis, dLive), each failing on any non-read, and `fake-ql.py --model`;
   - `--probe --midi-channel`, for an Avantis on its default channel 12.

   Checked against stage 3:
   - 146 tests pass: 138 before, and 8 new;
   - each new entry ran through `--probe` against its fake. All followed the scripted selections
     (cue A and B on the PM) and read every name, and no fake saw anything but reads. The X32 fake
     got 1 `/info`, 45 selection polls and 72 names in ten seconds. Gone quiet, it got only
     `/info`, every two seconds, once Remora had reported it gone after five;
   - the fake QL's dry run sent the same 67 MIDI messages as 0.3.1's build in the same conditions;
   - `--racks` and `--mapping` printed the same; `--probe` the same but for the desk's title, now
     "Yamaha QL";
   - `--screenshots`: only the Console tab changed (the title and its note).

   Not run: any of these desks.
5. **Experimental hosts:** REAPER, Ableton, LiveProfessor, Gig Performer, VSTHost, Cantabile,
   MainStage, Logic and VST Live.
   - Each comes with an in-process fake, a send whitelist, and the sound gate where it applies.
   - REAPER, Live Lite, Logic and MainStage are installed on the development Mac and could be tried
     for real. They stay experimental either way.
   - **5a, built 2026-11-07:** the shared OSC and MIDI host modules (§2.4), every other host's
     settings and panel (§2.3, §5), and Ableton, Logic, MainStage, LiveProfessor, Gig Performer,
     VSTHost and VST Live. Logic is gated too, which §11's list didn't have: by default its focused
     track is ready to record, and live MIDI goes to the selected track.

     Checked against stage 4:
     - 177 tests pass: 146 before, and 31 new;
     - with the fake QL's scripted selections every host followed to the right rack: the four OSC
       hosts against `tools/fake-host.py`, which heard nothing off their lists, and the three MIDI
       hosts in dry runs. Unticked, Gig Performer and VSTHost heard nothing, not even VSTHost's
       query, and MainStage got no MIDI;
     - with SuperRack, the fake QL's dry run sent the same 67 MIDI messages as 0.3.1's build;
       `--racks` and `--mapping` printed the same, and `--probe` as at stage 4;
     - `--screenshots`: every PNG the same, plus the Plug-in Host tab with Gig Performer picked.

     Not run: any of these hosts.
   - **5b, built 2026-11-07:** REAPER, through its web interface, and Cantabile, over its network
     server's WebSocket, on the two shared transports (§2.4). REAPER is built on the web interface
     alone: one request lists every track and the selection, with nothing to set up but the
     interface. Both read their own racks. Cantabile is gated, and isn't even connected to until
     ticked. The log now says when a host's link changes, as it does for the desk's.

     Checked against 5a:
     - 204 tests pass: 177 before, and 27 new;
     - with the fake QL's scripted selections both followed to the right rack over TCP, against
       `tools/fake-reaper.py` and `tools/fake-cantabile.py`, which heard nothing off their lists.
       Unticked, the Cantabile fake saw no connection; with a password set, the REAPER fake was
       asked only for the track list, and the log said why;
     - with SuperRack, the fake QL's dry run sent the same 67 MIDI messages as 0.3.1's build, with
       the whole log as at stage 3; `--racks` and `--mapping` printed the same, and `--probe` as at
       stage 4;
     - `--screenshots`: every PNG the same.

     Not run: REAPER or Cantabile.
6. **Auto build** (§12). Stage A built 2026-11-21: the plan, the picker, the patch sheet and
   `--auto-build`. It plans and writes only the user's own files; no SuperRack session yet.
7. **Docs, with each stage:** AGENTS.md, the README status block and table, PROTOCOL.md and
   USER-GUIDE.md. Each new module's PROTOCOL.md section is marked "experimental, from documents",
   with its sources.

**Design only until asked:** the remote split, Linux, the web UI, and reading Dante live. Windows
is being built in stages (§8).

## 11. Decided (2026-11-07)

1. **The shape** in §1–§5.
2. **ProLink** is in this public repo as interoperability only. It uses only what LAWO's mc² scripts
   and our captures show (§6).
3. **Hosts whose only remote select changes the sound** are built: MainStage, Gig Performer,
   VSTHost, Cantabile and VST Live. They send nothing until the user ticks that they understand
   (§2.3). Logic was gated as well when it was built (§10, 5a).
4. **VST Rack Pro and HOST LIVE** are listed as looked at, with nothing to drive (§9).
5. **Dante routing** comes from an imported Dante Controller preset file. Remora doesn't read Dante
   live.
6. **SoundGrid** is an edition of both SuperRack modules, with the guide's paths. It hasn't been
   run (§6).
7. **X32 and Wing** are polled. They never take one of the desk's push slots unless the user asks
   (§9).

## 12. Auto build (designed 2026-11-21; stage A built)

Auto build turns the desk's channels and buses into a SuperRack session. Each channel the user
picks gets a rack of its own, on its own SuperRack inputs and outputs, starting from a template
rack's plug-ins. A patch sheet says what to patch on the desk.

**Why it builds offline instead of being a live mode:**
- Every rule in AGENTS.md still holds: the desk, SuperRack's files and ProLink stay read-only.
- ProLink can't build a session anyway. The mc² scripts' whole command set (`waveslib.tcl`) edits
  only rack names (SetRackName), sessions (LoadSession, SaveSession, DeleteSession, RenameSession)
  and snapshots. Nothing creates a rack, inserts a plug-in or routes.
- So plug-ins and SuperRack's routing can only come from a session file Remora writes. The user
  opens it in SuperRack, when SuperRack isn't in a show.

**The flow:**
1. **Pick** (Settings › Channels › Auto Build…). The sheet lists every strip the console module
   names (`AutoBuild.strips`), each with an include tick, mono or stereo, and a template.
2. **Templates** are the racks of a session the user saved in SuperRack: one rack called "Vocal"
   with its plug-ins, one called "Kick", and so on. Remora reads them from a copy
   (`SuperRackSession.templates`); a rack with no plug-ins, or named "n/a", is no template.
   - A channel gets the first template whose words its name has (`AutoBuild.pick`). A template's
     words are its own name's, plus any the user adds ("vox", "bv", "mc" for "Vocal").
   - The user can pick a template for a channel instead, or an empty rack.
3. **The plan** (`AutoBuild.plan`) takes the racks in the desk's order.
   - Each rack is named for its channel, made unique in the session, so the name still finds it.
   - Each takes the next SuperRack input and output (two for a stereo strip) and the desk's next
     port.
   - A session has 64 racks at most; any past that are left out, and the plan says so.
4. **The patch sheet** (CSV and text) has a row per rack: the desk's insert send or direct out,
   SuperRack's in and out, and the return. The user patches the desk.
5. **The build** (stage C, not built) writes a new session file.

A built session's racks are named after their channels and fed by the inputs the plan gave them, so
Follow finds each channel's rack both by name and by routing.

**What stage A reads and writes:**
- **Reads:** the console module's names, as everything else does, and a template session, from a
  copy.
- **Writes:** only files the user names: the patch sheet, or `--auto-build`'s three files. Never
  anything in Waves' folder (`AutoBuild.isWavesFolder`).
- **Settings:** the `autoBuild` key (`AutoBuildSettings`), written only once it differs from the
  default. Each field reads on its own.
- **Gaps:**
  - A desk lists only the channels it names: the SQ's state drops empty names.
  - No desk reports its stereo links. Strips are mono unless the user ticks Stereo, except a Yamaha
    ST IN pair or a Qu's ST.
  - The SQ's strips 105–122 are raw channels until they are numbered (docs/PROTOCOL.md).
  - A desk event that lists every strip with its width would close the first two gaps.

**Stages:**
- **A, built 2026-11-21:** the plan, the picker, the patch sheet, `--auto-build` and the `autoBuild`
  settings key.
- **B, a capture,** on a SuperRack that isn't in a show:
  - save sessions that differ by one rack, one plug-in and one route, and compare them;
  - check that SuperRack opens a copy Remora has edited.

  Unknowns: the plug-in state blobs, ids shared across tables, snapshots, any checksum, and a saved
  session's file name.
- **C, the writer,** in RemoraHosts/SuperRack (the only target allowed SQLite):
  - it copies the template session to a new path the user names: never a `Current*` file, never in
    Waves' folder, never over an existing file;
  - it sets the rack count, the names, the chains (copied from the template racks' rows, never
    made-up plug-in state) and `routes`.
- **D, patching the desk,** only if AGENTS.md's read-only rule is changed for it: per desk, opt-in,
  and showing what it will change first. X32 and Wing patching is documented; the SQ's patch
  messages have never been captured.
- **Not decided:** a Dante Controller preset of the desk-to-SuperRack subscriptions, for the user
  to apply.

**Checked, stage A:**
- 232 tests pass: 216 before, and 16 new (`AutoBuildTests`).
- `--auto-build 127.0.0.1 --console allenheath.sq` against `tools/fake-sq.py`: 8 named strips gave
  8 racks. With a choices file, a stereo override, an empty-rack pick and a template's added words
  each did what they should. The fake heard only reads, by its own check.
- `--screenshots`: the Channels tab has an Auto Build… button, and there is a picture of the sheet.

Not run: a real desk, or the sheet in the menu-bar app.
