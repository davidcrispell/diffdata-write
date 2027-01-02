import AppKit

// A choice identifies both the service and the app. Existing browser choices
// remain Meet-only. Teams desktop and each Teams web choice are independent.
enum CallApp: String, CaseIterable, Codable {
    case safari, chrome, teamsSafari, teamsChrome, edge, brave, arc, firefox
    case zoom, teams, slack, discord, signal, faceTime

    static let primary: [Self] = [.chrome, .safari]
    // Other clients remain available for manual sessions only.
    static let automatic = primary + [.teamsChrome, .teamsSafari]
    static let playback = allCases.filter { !$0.teamsWeb }
    var teamsWeb: Bool { self == .teamsChrome || self == .teamsSafari }
    var application: Self {
        switch self {
        case .teamsChrome: return .chrome
        case .teamsSafari: return .safari
        default: return self
        }
    }
    func accepts(call: String) -> Bool { teamsWeb == call.hasPrefix("teams:") }
    var name: String {
        switch self {
        case .safari, .teamsSafari: return "Safari"
        case .chrome, .teamsChrome: return "Chrome"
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
        case .safari, .teamsSafari: return "com.apple.Safari"
        case .chrome, .teamsChrome: return "com.google.Chrome"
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
    var callName: String { browser ? (teamsWeb ? "Teams in " : "Meet in ") + name : name }
    var track: AudioOrigin.Track { application == .safari ? .safari : .application }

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

// Compare the top-level document and web area without retaining invite
// parameters, passcodes or tenant data. These keys never leave the watcher.
private enum BrowserRoom: Equatable {
    case meet(String), teams(String), teamsClient(String)

    var isTeams: Bool {
        if case .meet = self { return false }
        return true
    }

    init?(_ url: URL?) {
        if let id = MeetState.callID(url) { self = .meet(id); return }
        guard let url, url.scheme == "https", let host = url.host?.lowercased(),
              ["teams.microsoft.com","teams.cloud.microsoft","teams.live.com"].contains(host),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let parts = URLComponents(url:url,resolvingAgainstBaseURL:false) else { return nil }
        var path = parts.path
        // Chrome's personal Teams client can stay on Meet now throughout
        // the call. This route has no room ID. Require both live button IDs.
        if host == "teams.live.com", path == "/v2/meet/meet-now" || path == "/v2/meet/meet-now/" {
            self = .teamsClient(host + "/v2/meet/meet-now")
            return
        }
        if path == "/v2/" || path == "/v2" || path == "/_" {
            if let fragment = parts.fragment, !fragment.isEmpty {
                path = String(fragment.prefix { $0 != "?" })
                if path.hasPrefix("//meetup-join/") { path.removeFirst() }
            } else {
                // The signed-in client sometimes removes the meeting link.
                // Require both Teams control identifiers below in that case.
                guard path != "/_" else { return nil }
                self = .teamsClient(host)
                return
            }
        } else if path == "/light-meetings/launch" {
            guard let code = Self.guestCode(parts) else { return nil }
            path = "/meet/" + code
        }
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasPrefix("/meetup-join/") { path = "/l" + path }
        guard path.range(of:#"^/meet/[0-9]{8,20}\z"#,options:.regularExpression) != nil ||
              path.range(of:#"^/l/meetup-join/19:meeting_[A-Za-z0-9_+=-]{1,256}@thread\.v2/[0-9]{1,20}\z"#,
                         options:.regularExpression) != nil else { return nil }
        self = .teams(host + path)
    }

    private static func guestCode(_ parts: URLComponents) -> String? {
        struct Coordinates: Decodable { let meetingCode: String }
        let coords = parts.queryItems?.filter { $0.name == "coords" } ?? []
        guard coords.count == 1, let raw = coords[0].value, raw.utf8.count <= 16_384 else { return nil }
        var encoded = raw.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        encoded += String(repeating:"=",count:(4 - encoded.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded:encoded) else { return nil }
        return try? JSONDecoder().decode(Coordinates.self,from:data).meetingCode
    }

    static func teamsAction(_ label: String) -> MeetState.Action? {
        // Accept shortcut hints, but not a participant name after "Mute".
        var value = label.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        if let start = value.firstIndex(of:"("), value.hasSuffix(")") {
            let hint = value[start...]
            guard ["⌘","command","ctrl","control","shift"].contains(where:hint.contains) else { return nil }
            value = value[..<start].trimmingCharacters(in:.whitespacesAndNewlines)
        }
        switch value {
        case "leave", "leave meeting", "leave call", "hang up", "hang up call": return .leave
        case "mute", "mute mic", "mute microphone", "mute your microphone", "turn off microphone": return .mute
        case "unmute", "unmute mic", "unmute microphone", "unmute your microphone", "turn on microphone": return .unmute
        default: return nil
        }
    }
}

// This identity never enters the project or the export.
struct CallKey: Hashable {
    let app: CallApp
    let pid: pid_t
    let call: String

    // Without a meeting ID, a rebuilt hang-up control must end the old
    // session, but Finish stays in effect for this page until Retry.
    var suppressionKey: Self {
        guard call.hasPrefix("teams:client:"), let end = call.lastIndex(of:":") else { return self }
        return Self(app:app,pid:pid,call:String(call[..<end]))
    }
}

enum CallScan: Equatable {
    case none, multiple, joined(MeetState)
    var single: MeetState? {
        if case .joined(let state) = self { return state }
        return nil
    }
    func single(for choice: CallApp) -> MeetState? {
        guard let single, choice.accepts(call:single.call) else { return nil }
        return single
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
        skipped.insert(call.suppressionKey)
    }
    mutating func resetCandidate() { candidate = nil }
    mutating func consider(_ found: [CallKey], ambiguous: Bool) -> CallKey? {
        guard !ambiguous, found.count == 1, let call = found.first, !skipped.contains(call.suppressionKey) else {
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
        self.client = client.application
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
    init(_ client: CallApp) { self.client = client.application }
    private struct Controls {
        let window: Node
        let page: Node?
        let room: BrowserRoom?
        let call: String
        let leave: Node
        let mic: Node
    }
    private var cached: [Controls] = []
    // Only an already verified Safari or Chrome call may be followed across tabs.
    // Keep its top-level page, never a title, tab index or remembered mute state.
    private struct JoinedPage {
        let window: Node
        let page: Node
        let room: BrowserRoom
        let call: String
        let safariTab: Node?
    }
    private var background: JoinedPage?
    private func button(_ item: Node, in room: BrowserRoom?) -> MeetState.Action? {
        guard item.attr("AXEnabled") as? Bool != false, item.attr("AXHidden") as? Bool != true else { return nil }
        for key in ["AXDescription","AXTitle","AXHelp"] {
            guard let label = item.string(key) else { continue }
            if let action = room?.isTeams == true ? BrowserRoom.teamsAction(label) : client.action(label) { return action }
        }
        return nil
    }

    mutating func scan(_ input: [Node], following room: String? = nil) -> CallScan {
        var windows = input
        if let prior = background, prior.call != room || !input.contains(where:{ CFEqual($0,prior.window) }) {
            background = nil
        }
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
            let expected = BrowserRoom(url)
            let anchor = background.flatMap { CFEqual($0.window,window) ? $0 : nil }
            if url != nil && expected == nil && anchor == nil { continue }
            // A remembered Safari document can still answer while the tab
            // changes. Always walk from the window to its current web area.
            let old = client == .safari ? nil : cached.first { CFEqual($0.window,window) }
            var selected: Node?
            let controls: Controls
            // Teams replaces its toolbar in place. Detached controls can still
            // answer AX queries, so always rediscover them from the live page.
            if let old, (!client.browser || client != .chrome && old.room?.isTeams == false && old.room == expected &&
                    old.page?.attr("AXHidden") as? Bool != true &&
                    BrowserRoom(old.page?.url("AXURL")) == old.room),
               button(old.leave,in:old.room) == .leave, let mic = button(old.mic,in:old.room), mic != .leave {
                controls = old
            } else if let found = find(in:window, expected:expected, previous:old, deadline:deadline,
                                       selected:&selected), url == nil || expected != nil {
                controls = found
            } else if let anchor, expected == nil,
                      let verified = rescan(anchor,selected:selected,document:url,deadline:deadline) {
                controls = verified
            } else {
                if DispatchTime.now() >= deadline { return .none }
                continue
            }
            guard let change = button(controls.mic,in:controls.room), change != .leave else { continue }
            if result != .none { return .multiple }
            if let prior = background, controls.call == prior.call, let page = controls.page,
               !CFEqual(page,prior.page) || !CFEqual(window,prior.window) {
                // Another tab showing the same invite cannot take over.
                return .multiple
            }
            next.append(controls)
            result = .joined(MeetState(call:controls.call,unmuted:change == .mute))
        }
        if background == nil, CallApp.primary.contains(client), let found = next.first,
           let page = found.page, let route = found.room, room == nil || room == found.call {
            let tab = client == .safari ? selectedTab(in:found.window,deadline:deadline) : nil
            background = JoinedPage(window:found.window,page:page,room:route,call:found.call,safariTab:tab)
        }
        return result
    }

    // Safari's Start Page can have neither AXDocument nor AXWebArea.
    // Use only the tab buttons outside web content. A selection change
    // counts only if the original tab is still in that same tab bar.
    private func selectedTab(in window: Node, alongside original: Node? = nil, deadline: DispatchTime) -> Node? {
        guard let children = window.attr("AXChildren") as? [Node] else { return nil }
        for group in children.prefix(32) {
            guard DispatchTime.now() < deadline, !Task.isCancelled else { return nil }
            guard let role = group.string("AXRole"), ["AXOpaqueProviderGroup","AXTabGroup"].contains(role),
                  let tabs = group.attr("AXChildren") as? [Node], tabs.count <= 128 else { continue }
            if let original, !tabs.contains(where:{ CFEqual($0,original) }) { continue }
            for tab in tabs {
                guard DispatchTime.now() < deadline, !Task.isCancelled else { return nil }
                if tab.string("AXSubrole") == "AXTabButton", (tab.attr("AXValue") as? NSNumber)?.intValue == 1 {
                    return tab
                }
            }
        }
        return nil
    }

    private func rescan(_ anchor: JoinedPage, selected: Node?, document: URL?, deadline: DispatchTime) -> Controls? {
        // Safari can expose the new tab's document before its web area.
        // Never interpret navigation of the original page as a tab switch.
        if let selected, CFEqual(selected,anchor.page) { return nil }
        if let activeURL = selected?.url("AXURL") ?? document {
            guard (selected != nil || client == .safari), BrowserRoom(activeURL) == nil else { return nil }
        } else if anchor.safariTab == nil { return nil }
        if let original = anchor.safariTab {
            guard (original.attr("AXValue") as? NSNumber)?.intValue == 0,
                  let current = selectedTab(in:anchor.window,alongside:original,deadline:deadline),
                  !CFEqual(current,original) else { return nil }
        }

        // Browsers can detach the joined web area from the window's children.
        // Read that exact page again, without reusing cached buttons or mute.
        var verifiedPage: Node?
        guard anchor.page.string("AXRole") == "AXWebArea",
              let controls = find(in:anchor.window,root:anchor.page,expected:anchor.room,previous:nil,
                                  deadline:deadline,selected:&verifiedPage),
              controls.call == anchor.call, let verifiedPage, CFEqual(verifiedPage,anchor.page) else { return nil }
        return controls
    }

    private func find(in window: Node, root: Node? = nil, expected: BrowserRoom?, previous: Controls?,
                      deadline: DispatchTime, selected: inout Node?) -> Controls? {
        var queue = [root ?? window], index = 0
        var page: Node?, leave: Node?, mic: Node?
        var room: BrowserRoom?
        var unidentifiedMic: Node?, ambiguousMic = false
        func controls(_ mic: Node?) -> Controls? {
            guard let leave, let mic, !CFEqual(leave,mic) else { return nil }
            let call: String
            switch room {
            case .meet(let id): call = id
            case .teams(let id): call = "teams:" + id
            case .teamsClient(let host):
                guard let page else { return nil }
                call = "teams:client:\(host):\(CFHash(page)):\(CFHash(leave))"
            case nil: call = "window-\(CFHash(window))"
            }
            return Controls(window:window,page:page,room:room,call:call,leave:leave,mic:mic)
        }
        while index < queue.count && index < 1500 && DispatchTime.now() < deadline && !Task.isCancelled {
            let node = queue[index]
            index += 1
            guard let role = node.string("AXRole") else { continue }
            if room?.isTeams == true && node.attr("AXHidden") as? Bool == true { continue }
            if role == "AXWebArea" {
                if page != nil || node.attr("AXHidden") as? Bool == true { continue }
                if client.browser {
                    selected = node
                    guard let route = BrowserRoom(node.url("AXURL")), expected == nil || route == expected,
                          !route.isTeams || CallApp.primary.contains(client) else { return nil }
                    // Chromium can omit AXDocument. Re-find the selected top-level
                    // page before reusing its controls, even when it is cached.
                    if !route.isTeams, let previous, let last = previous.page, CFEqual(last,node), previous.room == route,
                       button(previous.leave,in:route) == .leave, let state = button(previous.mic,in:route), state != .leave {
                        return previous
                    }
                    room = route
                    queue = []; index = 0
                }
                page = node
            } else if ["AXButton","AXCheckBox","AXToggleButton","AXMenuButton"].contains(role), !client.browser || room != nil {
                if room?.isTeams == true {
                    // On the signed-in shell, skip all unrelated buttons
                    // before reading labels. Prefer the local mic over any
                    // participant's Mute action, even if it appears later.
                    let id = node.string("AXDOMIdentifier") ?? node.string("AXIdentifier")
                    if let id, !id.isEmpty {
                        guard id == "microphone-button" || id == "hangup-button" else { continue }
                        guard let action = button(node,in:room), (action == .leave) == (id == "hangup-button") else { return nil }
                        if action == .leave { leave = node } else { mic = node }
                    } else {
                        guard case .teams = room, let action = button(node,in:room) else { continue }
                        if action == .leave { leave = node }
                        else if unidentifiedMic != nil { ambiguousMic = true }
                        else { unidentifiedMic = node }
                    }
                } else if let action = button(node,in:room) {
                    if action == .leave { leave = node } else { mic = node }
                }
                if let found = controls(mic) { return found }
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
        // A meeting-specific page without DOM IDs needs one unambiguous
        // mic action and a complete scan before its labels can be trusted.
        guard !ambiguousMic, index == queue.count, index < 1500, !Task.isCancelled,
              DispatchTime.now() < deadline else { return nil }
        return controls(unidentifiedMic)
    }
}
