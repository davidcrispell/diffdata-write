import AppKit

// Only these application identities can be selected for a call. The browser
// path also requires a top-level Meet URL. Never use a window title as proof.
enum CallApp: String, CaseIterable, Codable {
    case safari, chrome, edge, brave, arc, firefox
    case zoom, teams, slack, discord, signal, faceTime

    static let primary: [Self] = [.chrome, .safari]
    // Other clients remain available for manual sessions only.
    static let automatic = primary
    var name: String {
        switch self {
        case .safari: return "Safari"
        case .chrome: return "Chrome"
        case .edge: return "Edge"
        case .brave: return "Brave"
        case .arc: return "Arc"
        case .firefox: return "Firefox"
        case .zoom: return "Zoom"
        case .teams: return "Teams"
        case .slack: return "Slack"
        case .discord: return "Discord"
        case .signal: return "Signal"
        case .faceTime: return "FaceTime"
        }
    }
    var bundleID: String {
        switch self {
        case .safari: return "com.apple.Safari"
        case .chrome: return "com.google.Chrome"
        case .edge: return "com.microsoft.edgemac"
        case .brave: return "com.brave.Browser"
        case .arc: return "company.thebrowser.Browser"
        case .firefox: return "org.mozilla.firefox"
        case .zoom: return "us.zoom.xos"
        case .teams: return "com.microsoft.teams2"
        case .slack: return Policy.slackID
        case .discord: return "com.hnc.Discord"
        case .signal: return Policy.signalID
        case .faceTime: return "com.apple.FaceTime"
        }
    }
    var browser: Bool { Policy.browsers.contains(bundleID) }
    var callName: String { browser ? "Meet in " + name : name }
    var track: AudioOrigin.Track { self == .safari ? .safari : .application }

    @MainActor var running: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier:bundleID).filter { !$0.isTerminated && $0.processIdentifier > 0 }
    }

    // Labels are actions. "Unmute" means the user is currently muted.
    func action(_ label: String) -> MeetState.Action? {
        if browser { return MeetState.action(label) }
        let text = label.lowercased().components(separatedBy:"(")[0].trimmingCharacters(in:.whitespacesAndNewlines)
        switch text {
        case "leave call", "leave meeting", "end call", "hang up", "leave the call": return .leave
        case "leave", "end": return [.zoom,.teams,.faceTime].contains(self) ? .leave : nil
        case "leave huddle", "leave the huddle": return self == .slack ? .leave : nil
        case "disconnect", "disconnect from voice": return self == .discord ? .leave : nil
        case "mute", "mute my audio", "mute audio", "mute mic", "turn off mic": return .mute
        case "unmute", "unmute my audio", "unmute audio", "unmute mic", "turn on mic": return .unmute
        default: return MeetState.action(label)
        }
    }
}

// This identity never enters the project or the export.
struct CallKey: Hashable {
    let app: CallApp
    let pid: pid_t
    let call: String
}

enum CallScan: Equatable {
    case none, multiple, joined(MeetState)
    var single: MeetState? {
        if case .joined(let state) = self { return state }
        return nil
    }
}

// Debounce joining. A user-finished call must not restart on the next poll,
// including after a temporary loss of browser controls.
struct CallTrigger {
    private var candidate: CallKey?
    private(set) var skipped: Set<CallKey> = []
    // Recheck a possible join promptly without accepting a single observation.
    var pollDelay: Duration { .milliseconds(candidate == nil ? 500 : 120) }
    mutating func ignore(_ call: CallKey) {
        candidate = nil
        skipped.insert(call)
    }
    mutating func resetCandidate() { candidate = nil }
    mutating func consider(_ found: [CallKey], ambiguous: Bool) -> CallKey? {
        guard !ambiguous, found.count == 1, let call = found.first, !skipped.contains(call) else {
            candidate = nil
            return nil
        }
        guard candidate == call else { candidate = call; return nil }
        candidate = nil
        return call
    }
}

// Only read window/document identities and call-control actions. No captions,
// messages, participant names, keystrokes, screenshots or microphone probing.
actor CallReader {
    private let app: AXUIElement
    private let client: CallApp
    private var discovery: CallWindows<AXUIElement>
    private var prepared = false

    init(_ client: CallApp, pid: pid_t) {
        self.client = client
        discovery = CallWindows(client)
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.10)
    }

    func read(following room: String? = nil) -> CallScan {
        guard AXIsProcessTrusted(), !Task.isCancelled else { return .none }
        if !prepared {
            if [.chrome,.brave,.edge,.arc,.slack,.discord,.signal,.teams].contains(client) {
                if app.attr("AXManualAccessibility") as? Bool != true {
                    AXUIElementSetAttributeValue(app,"AXManualAccessibility" as CFString,kCFBooleanTrue)
                }
            }
            prepared = true
        }
        var windows = app.attr("AXWindows") as? [AXUIElement] ?? []
        if let main = app.child("AXMainWindow") ?? app.child("AXFocusedWindow"),
           !windows.contains(where:{ CFEqual($0,main) }) { windows.insert(main,at:0) }
        return discovery.scan(windows,following:room)
    }
}

// Keep discovery separate from AX access so fixtures exercise the same
// traversal, window selection, cache invalidation and mute logic as the app.
protocol CallNode: AnyObject {
    func attr(_ name: String) -> CFTypeRef?
    func string(_ name: String) -> String?
    func url(_ key: String) -> URL?
}
extension AXUIElement: CallNode {}

struct CallWindows<Node: CallNode> {
    private let client: CallApp
    init(_ client: CallApp) { self.client = client }
    private struct Controls {
        let window: Node
        let page: Node?
        let call: String
        let leave: Node
        let mic: Node
    }
    private var cached: [Controls] = []
    // Only an already verified Chrome call may be followed across tabs.
    // Keep its top-level page, never a title, tab index or remembered mute state.
    private struct ChromePage {
        let window: Node
        let page: Node
        let call: String
    }
    private var background: ChromePage?
    private func button(_ item: Node) -> MeetState.Action? {
        guard item.attr("AXEnabled") as? Bool != false, item.attr("AXHidden") as? Bool != true else { return nil }
        for key in ["AXDescription","AXTitle","AXHelp"] {
            if let label = item.string(key), let action = client.action(label) { return action }
        }
        return nil
    }

    mutating func scan(_ input: [Node], following room: String? = nil) -> CallScan {
        var windows = input
        if client == .chrome, let room {
            if let prior = cached.first(where:{ $0.call == room }), let page = prior.page {
                background = ChromePage(window:prior.window,page:page,call:room)
            }
            if let prior = background,
               prior.call != room || !input.contains(where:{ CFEqual($0,prior.window) }) {
                background = nil
            }
        } else { background = nil }
        // Refresh the verified window first, even when another app is in front.
        if let last = cached.first, let i = windows.firstIndex(where:{ CFEqual($0,last.window) }) {
            windows.swapAt(0,i)
        }
        var next = [Controls]()
        var result = CallScan.none
        defer { cached = next }
        let deadline = DispatchTime.now() + .milliseconds(650)
        for window in windows {
            guard !Task.isCancelled, DispatchTime.now() < deadline else { return .none }
            if window.attr("AXHidden") as? Bool == true { continue }
            let url = client.browser ? window.url("AXDocument") : nil
            let expected = MeetState.callID(url)
            let anchor = background.flatMap { CFEqual($0.window,window) ? $0 : nil }
            if url != nil && expected == nil && anchor == nil { continue }
            let old = cached.first { CFEqual($0.window,window) }
            var selected: Node?
            let controls: Controls
            if let old, (!client.browser || client != .chrome && old.call == expected &&
                    old.page?.attr("AXHidden") as? Bool != true &&
                    MeetState.callID(old.page?.url("AXURL")) == old.call),
               button(old.leave) == .leave, let mic = button(old.mic), mic != .leave {
                controls = old
            } else if let found = find(in:window, expected:expected, previous:old, deadline:deadline,
                                       selected:&selected), url == nil || expected != nil {
                controls = found
            } else if let anchor, let selected, !CFEqual(selected,anchor.page),
                      let activeURL = selected.url("AXURL") ?? url, MeetState.callID(activeURL) == nil,
                      expected == nil, anchor.page.string("AXRole") == "AXWebArea",
                      anchor.page.attr("AXHidden") as? Bool != true,
                      MeetState.callID(anchor.page.url("AXURL")) == anchor.call,
                      let verified = rescan(anchor,deadline:deadline) {
                controls = verified
            } else {
                if DispatchTime.now() >= deadline { return .none }
                continue
            }
            guard let change = button(controls.mic), change != .leave else { continue }
            if result != .none { return .multiple }
            next.append(controls)
            result = .joined(MeetState(call:controls.call,unmuted:change == .mute))
        }
        return result
    }

    private func rescan(_ anchor: ChromePage, deadline: DispatchTime) -> Controls? {
        // Chrome can detach a background page from the window's children.
        // Read its current subtree again, including rebuilt buttons. Do not
        // fall back to old button objects if the page stops answering.
        var selected: Node?
        return find(in:anchor.window,root:anchor.page,expected:anchor.call,previous:nil,
                    deadline:deadline,selected:&selected)
    }

    private func find(in window: Node, root: Node? = nil, expected: String?, previous: Controls?,
                      deadline: DispatchTime, selected: inout Node?) -> Controls? {
        var queue = [root ?? window], index = 0
        var page: Node?, leave: Node?, mic: Node?
        var call: String? = client.browser ? nil : "window-\(CFHash(window))"
        while index < queue.count && index < 1500 && DispatchTime.now() < deadline && !Task.isCancelled {
            let node = queue[index]
            index += 1
            guard let role = node.string("AXRole") else { continue }
            if role == "AXWebArea" {
                if page != nil || node.attr("AXHidden") as? Bool == true { continue }
                if client.browser {
                    selected = node
                    guard let id = MeetState.callID(node.url("AXURL")), expected == nil || id == expected else { return nil }
                    // Chromium can omit AXDocument. Re-find the selected top-level
                    // page before reusing its controls, even when it is cached.
                    if let previous, let last = previous.page, CFEqual(last,node), previous.call == id,
                       button(previous.leave) == .leave, let state = button(previous.mic), state != .leave {
                        return previous
                    }
                    call = id
                    queue = []; index = 0
                }
                page = node
            } else if ["AXButton","AXCheckBox","AXToggleButton","AXMenuButton"].contains(role), let call {
                if let action = button(node) {
                    if action == .leave { leave = node } else { mic = node }
                    if let leave, let mic, !CFEqual(leave,mic) {
                        return Controls(window:window,page:page,call:call,leave:leave,mic:mic)
                    }
                }
                continue
            } else if ["AXRadioButton","AXTab","AXStaticText","AXTextArea","AXTextField","AXMenu",
                       "AXLink","AXImage","AXList","AXTable","AXOutline"].contains(role) ||
                        (role == "AXToolbar" && client.browser && page == nil) {
                continue
            }
            if let children = node.attr("AXChildren") as? [Node] {
                queue.append(contentsOf:children.prefix(max(0,1500-queue.count)))
            }
        }
        return nil
    }
}
