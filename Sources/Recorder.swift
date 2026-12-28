import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct Options {
    var record = false
    var diagnose = false
    var policy = Policy()
    var foreground = false
    var installation = false
    var reinstall = false
    var identityChanged = false
    var fixSources = false
    var permissionSetup = false
    var overrides = false
    var promptsOnly = false
    var error: String?

    init(_ args: [String] = []) {
        var iterator = args.makeIterator()
        while let item = iterator.next() {
            if ["--no-vision", "--prompts-only", "--no-prompts", "--app", "--site"].contains(item) { overrides = true }
            switch item {
            case "--show": foreground = true
            case "--diagnose": diagnose = true; foreground = true
            case "--installed": installation = true
            case "--reinstall": installation = true; reinstall = true
            case "--identity-changed": identityChanged = true
            case "--permission-setup": permissionSetup = true; foreground = true
            case "--docs-and-codex":
                fixSources = true; foreground = true
            case "--record": record = true
            case "--no-vision": policy.vision = false
            case "--prompts-only":
                promptsOnly = true; record = true
                policy.apps = [:]; policy.vision = false; policy.docs = false; policy.slackWeb = false; policy.domains = []
            case "--no-prompts": policy.tools = []
            case "--app":
                guard let id = iterator.next(), !id.hasPrefix("-"), Guard.allowedApp(id),
                      !Policy.browsers.contains(id) else { error = "Choose a supported writing app by its bundle identifier."; return }
                let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                policy.apps[id] = app?.deletingPathExtension().lastPathComponent ?? id
            case "--site":
                guard let site = iterator.next()?.lowercased(), Policy.allowedSite(site) else { error = "Use a writing site's exact hostname."; return }
                policy.domains.insert(site)
            default:
                if item.hasPrefix("--") { error = "Unknown option “\(item)”. Recording is off."; return }
            }
        }
        if diagnose && (overrides || record || permissionSetup || fixSources) {
            error = "Run --diagnose on its own."
        }
        if (fixSources || permissionSetup) && (promptsOnly || !policy.vision || record) {
            error = "Choose either Docs and Codex setup or the restricted launch mode."
        }
    }
}

extension Policy {
    var needsAccess: Bool { !apps.isEmpty || !domains.isEmpty || docs || slackWeb }
    var canStart: Bool { needsAccess || !tools.isEmpty }
}

@MainActor
final class Recorder: ObservableObject {
    let diagnosticMode: Bool
    private(set) var trace: CaptureTest?
    @Published private(set) var diagnosticSource: TestSource = .codex
    @Published private(set) var testKind: TestKind = .free
    // Display only the same new spans that are eligible for output. A live
    // version supersedes any earlier checkpoint, including on a deletion.
    var freePreview: [Entry] {
        guard diagnosticMode, let trace, trace.kind == .free, !trace.previewCleared else { return [] }
        var items = trace.previewEntries
        if live {
            if let field {
                items.removeAll { $0.id == field.id }
                if let edit = field.entry, edit.source == trace.source.rawValue { items.append(edit) }
            }
            for stream in [closingDocument, document] {
                if let edit = stream?.draft.preview, edit.source == trace.source.rawValue { items.append(edit) }
            }
        }
        return items
    }
    var testChatReady: Bool {
        diagnosticMode && live && diagnosticSource != .docs && !missedField && composerRetry == nil &&
            field?.source == diagnosticSource.rawValue && field?.old.emptyMarker != nil
    }
    var modeLabel: String { diagnosticMode ? (live ? "Testing" : "Capture test") : mode.rawValue }

    enum Interruption: Hashable { case sleep, switched }
    @Published private(set) var mode: ProjectMode = .stopped
    @Published var policy: Policy
    @Published var openAtLogin = false
    @Published var includeEstimates = true
    @Published private(set) var project: Project?
    private var recordCache: [WritingRecord]?
    @Published private(set) var entries: [Entry] = [] { didSet { recordCache = nil } }
    @Published private(set) var excluded = Set<UUID>()
    @Published private(set) var interrupted = false
    @Published var configuring = true
    @Published var reviewing = false
    @Published private(set) var loginWarning: String?
    private(set) var quietLaunch = false
    private(set) var login: LoginItem
    private var store: ProjectStore?
    private var interruptions = Set<Interruption>()
    private var appeared = false
    private var restoreLive = false
    private var resumeOnCancel = false
    @Published private(set) var access = false
    @Published private(set) var screens = false
    @Published private(set) var docsCheck = DocsCheck.idle
    @Published private(set) var sourceChecks = [SourceKey:String]()
    private var checkedPolicy: Policy?
    private var checkedAccess = false
    private var checkedAt = Date.distantPast
    private var connectionTask: Task<Void,Never>?
    private var docsTest: Task<Void,Never>?
    @Published private(set) var connected = Set<Tool>()
    @Published private(set) var status = "Ready to start"
    @Published var error: String?
    @Published var notice: String?

    private var vault: Vault?
    private var tails = [HistoryTail]()
    private var sessions: CodexSessions?
    private var pairs = PromptPairs()
    private var timer: Timer?
    private var epoch = UUID()
    private var reading = false
    private var prepareElectron = true
    private let composerObserver = ComposerObserver()
    private var pendingEdit: DispatchWorkItem?
    private var field: FieldDraft?
    private var fieldID: FieldID?
    private var composerRetry: ComposerRetry?
    // Keep only already saved, whole drafts over a brief app switch.
    // Never carry a preexisting field baseline or infer edits made out of focus.
    private var returnDrafts = [String:(FieldID,FieldDraft)]()
    private var fieldSeen = Date.distantPast
    private var missedField = false
    private var dirty = false
    // Each OCR job belongs to one verified document, including while it
    // drains after a normal focus change. Only one old job can be retained.
    private final class DocumentRead {
        var draft: DocumentDraft
        var target: DocumentTarget { draft.target }
        var recognizing: Task<Void,Never>?
        var waiting: DocFrame?
        var missed = 0
        init(_ target: DocumentTarget) { draft = DocumentDraft(target) }
        func cancel() {
            recognizing?.cancel()
            recognizing = nil
            waiting = nil
        }
    }
    private var document: DocumentRead?
    private var closingDocument: DocumentRead?
    private var recognizeFrame: @Sendable (DocFrame) -> OCRResult = { LocalVision.read($0.image) }
    private var photo: Task<Void, Never>?
    private var lastPhoto = Date.distantPast
    private var nextPhoto = Date.distantPast
    private var lastPoll = Date.distantPast
    @Published private var grants = PermissionPlan()
    @Published private(set) var restarting = false
    @Published private var requesting = false
    private var setupTimer: Timer?
    private var requestOnInstall = false
    private var refreshOnInstall = false
    private var checkScreenOnSelection = false
    private var installRefreshTask: Task<Void,Never>?
    @Published private(set) var refreshingAccess = false
    @Published private(set) var repairSetup = false
    @Published private(set) var changedIdentity = false
    @Published private(set) var refreshWarning: String?
    private static let repairKey = "PendingDocsAndCodexSetup"
    private static func requestKey(_ step: PermissionPlan.Step) -> String {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "23"
        return "WriteSetup." + build + "." + step.rawValue
    }
    private var autoStart: Bool
    private let simulated: Bool
    private let fixturePath: URL?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(options: Options, base: URL? = nil, simulated: Bool = false) {
        self.simulated = simulated
        self.fixturePath = base
        self.login = LoginItem(simulated: simulated)
        self.diagnosticMode = options.diagnose
        self.autoStart = !options.diagnose && options.record && options.error == nil
        self.policy = options.diagnose ? TestSource.codex.policy : options.policy
        self.error = options.error
        do {
            let root = base ?? Vault.base
            let store = try ProjectStore(root: options.diagnose ? CaptureTest.folder(root) : root)
            if !options.diagnose, let saved = try store.load() {
                let vault = try store.vault(for: saved)
                entries = try vault.all()
                excluded = saved.excluded
                self.vault = vault
                project = saved
                policy = saved.policy
                includeEstimates = saved.includeEstimates
                openAtLogin = saved.openAtLogin
                mode = saved.mode == .live ? .paused : saved.mode
                status = mode == .finished ? "Project exported" : "No new writing is being collected"
                configuring = false
                // Explicit Pause, Stop and Export all survive a relaunch.
                restoreLive = saved.mode == .live && saved.openAtLogin && options.error == nil && !options.overrides
                quietLaunch = saved.openAtLogin && !options.foreground && options.error == nil && !options.overrides && mode != .finished
                autoStart = false
                if options.overrides {
                    // An explicit narrower invocation must never reactivate a broader saved selection.
                    policy = options.policy
                    configuring = true
                    if options.promptsOnly {
                        openAtLogin = false
                        autoStart = saved.mode == .live && options.error == nil
                    }
                }
            }
            self.store = store
            // Keep the existing project and all unrelated choices. Only stage the
            // requested changes in setup, never activate them on an upgrade.
            let key = project?.id.uuidString ?? "new"
            let pending = !options.diagnose && !simulated && UserDefaults.standard.string(forKey: Self.repairKey) == key
            let draft = options.overrides || options.error != nil ? nil : store.pending(for:project)
            if let draft {
                policy = draft.policy
                openAtLogin = draft.openAtLogin
                includeEstimates = draft.includeEstimates
                configuring = true; restoreLive = false; autoStart = false; quietLaunch = false
                repairSetup = draft.requireGrants
            }
            if options.diagnose {
                let selected = TestSource.allCases.first { $0.policy == self.policy } ?? .codex
                diagnosticSource = selected
                testKind = draft?.testKind ?? .free
                policy = selected.policy
                openAtLogin = false
            } else if (options.fixSources || (pending && draft == nil && !options.overrides)) && options.error == nil {
                policy.enableWritingSources()
                configuring = true; restoreLive = false; autoStart = false; quietLaunch = false
                repairSetup = true
                if !simulated { UserDefaults.standard.set(key,forKey:Self.repairKey) }
            } else if options.installation && options.error == nil && !options.promptsOnly && mode != .finished {
                configuring = true; restoreLive = false; autoStart = false; quietLaunch = false
            }
            if options.permissionSetup && options.error == nil {
                configuring = true; restoreLive = false; autoStart = false; quietLaunch = false
                repairSetup = true
            }
            requestOnInstall = (options.installation || repairSetup || draft?.requestOnInstall == true || project == nil)
                && !options.promptsOnly && options.error == nil
            // Deliberately never put this in PendingSetup or UserDefaults.
            // macOS Quit & Reopen, login and our own relaunch must not loop.
            refreshOnInstall = options.reinstall && !options.permissionSetup && !options.record &&
                requestOnInstall && configuring && mode != .finished
            // A chat-only setup hasn't checked Screen Recording yet. Remember
            // this across an Accessibility restart, without scheduling any
            // reset on reopen or when a source is already selected.
            checkScreenOnSelection = !policy.needsScreen && configuring && !options.promptsOnly &&
                !options.permissionSetup && !options.record && options.error == nil &&
                (refreshOnInstall || (!options.installation && draft?.screenNotSelectedAtReinstall == true))
            changedIdentity = !options.permissionSetup && !options.promptsOnly && options.error == nil &&
                ((options.installation && options.identityChanged) || draft?.identityChanged == true)
            if !simulated {
                for step in [PermissionPlan.Step.accessibility,.screen] {
                    let name = Self.requestKey(step)
                    if options.permissionSetup { UserDefaults.standard.removeObject(forKey:name) }
                    else if UserDefaults.standard.bool(forKey:name) { grants.requested.insert(step) }
                }
            }
        } catch {
            self.error = "Couldn’t read the local project. Recording is off."
            self.autoStart = false
        }
    }

    var reviewRecords: [WritingRecord] {
        if let recordCache { return recordCache }
        let records = WritingRecord.group(entries)
        recordCache = records
        return records
    }
    var exportRecords: [WritingRecord] { WritingRecord.group(entries,excluding:excluded) }
    var included: [Entry] { entries.filter { !excluded.contains($0.id) } }
    var live: Bool { mode == .live && !interrupted }
    var activeProject: Bool { project != nil && mode != .finished }
    var setupMissing: Bool {
        if policy.needsAccess && !access { return repairSetup || activeProject || policy.tools.isEmpty }
        return policy.needsScreen && (!screens || docsCheck != .ready)
    }
    var mayStart: Bool { store != nil && policy.canStart && (access || !policy.tools.isEmpty) && !interrupted && !setupMissing && !restarting && !refreshingAccess }
    var missingAccess: [PermissionPlan.Step] {
        grants.missing(policy:policy,access:access,screens:screens)
    }
    var showRecovery: Bool {
        !missingAccess.isEmpty && (changedIdentity || refreshWarning != nil ||
            missingAccess.contains(where:grants.requested.contains))
    }
    var accessibilityName: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        if version.majorVersion == 27 && version.minorVersion < 3 { return "Device Control and Data Access" }
        return "Accessibility"
    }
    var grantHint: String? {
        if !access && policy.needsAccess { return "Accessibility is needed for desktop chat and document fields." }
        if policy.needsScreen && !screens { return "Allow Screen Recording for the Google Docs canvas." }
        if policy.needsScreen && docsCheck.failed { return "Retry the Google Docs test or turn off OCR." }
        if policy.needsScreen && docsCheck != .ready { return "Checking Google Docs capture…" }
        return nil
    }
    var promptsOnlyNow: Bool { !policy.needsAccess || !access }
    var canExport: Bool { project != nil && (live || !included.isEmpty) }
    var partial: Bool { (policy.needsAccess && !access) || (policy.needsScreen && (!screens || docsCheck.failed)) }
    var savedSummary: String {
        let totals = reviewRecords.reduce(into:[String:Int]()) { $0[$1.source,default:0] += 1 }
        return "Saved in this project · " + totals.keys.sorted().map { $0 + " " + String(totals[$0]!) }.joined(separator:" · ")
    }
    var sourceSummary: String {
        var names = policy.apps.values.sorted()
        if policy.slackWeb && !names.contains("Slack") { names.append("Slack") }
        if policy.docs { names.append("Google Docs") }
        names += policy.domains.sorted()
        names += Tool.allCases.filter(policy.tools.contains).map(\.rawValue)
        return names.joined(separator: ", ")
    }

    func consumeQuietLaunch() -> Bool {
        defer { quietLaunch = false }
        return quietLaunch && loginWarning == nil && error == nil
    }

    func appear() {
        guard !appeared else { return }
        appeared = true
        if !simulated {
            let nc = NSWorkspace.shared.notificationCenter
            let app = NotificationCenter.default
            let events: [(Notification.Name, Interruption, Bool)] = [
                (NSWorkspace.willSleepNotification, .sleep, true),
                (NSWorkspace.didWakeNotification, .sleep, false),
                (NSWorkspace.sessionDidResignActiveNotification, .switched, true),
                (NSWorkspace.sessionDidBecomeActiveNotification, .switched, false)
            ]
            for (name, reason, on) in events {
                observers.append((nc,nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.interruption(reason, began: on) }
                }))
            }
            observers.append((nc,nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let activated = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let activated, self.fieldID?.pid == activated || self.document?.target.pid == activated { return }
                    self.changeFocus()
                    // Try to observe an empty composer before the first edit.
                    self.tick(trigger:.activation)
                }
            }))
            observers.append((app,app.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPermissions() }
            }))
            observers.append((app,app.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.closeForExit() }
            }))
        }
        refreshPermissions()
        if !simulated && project?.openAtLogin == true && !LoginItem.approved {
            loginWarning = "Open at login is off in System Settings. Reopen the app after a restart."
        }
        if configuring && !autoStart && store != nil && error == nil {
            if requestOnInstall && policy.needsAccess && !saveSetup() { return }
            let steps = missingAccess
            if refreshOnInstall && !steps.isEmpty {
                scheduleInstallRefresh(steps)
            } else {
                runSetupChecks()
            }
            refreshOnInstall = false
        }
        if restoreLive {
            restoreLive = false
            mode = .live
            beginCapture()
        } else if autoStart {
            autoStart = false
            start()
        }
    }

    var navigationTitle: String {
        diagnosticMode ? "Back to app" : live ? "Pause & test" : "Test capture"
    }
    var canNavigate: Bool {
        !interrupted && !restarting && !refreshingAccess && !requesting && !(diagnosticMode && live)
    }

    // A project and a capture test have separate stores and permissions UI.
    // Only the visible recorder should handle activation, prompts and quit.
    fileprivate func leaveScreen() -> Bool {
        guard canNavigate else { return false }
        if live {
            pause()
            guard mode == .paused, project?.mode == .paused else { return false }
        }
        if !diagnosticMode && configuring && !saveSetup() { return false }
        trace?.clearPreview()
        resumeOnCancel = false
        quietLaunch = false
        setupTimer?.invalidate()
        setupTimer = nil
        cancelPendingChecks()
        for (center,token) in observers { center.removeObserver(token) }
        observers.removeAll()
        appeared = false
        return true
    }

    fileprivate func otherRecorder() -> Recorder {
        let options = Options(diagnosticMode ? ["--show"] : ["--show","--diagnose"])
        let next = Recorder(options:options,base:fixturePath,simulated:simulated)
        // Back from a standalone test is a navigation action, never a login.
        next.restoreLive = false
        return next
    }

    func interruption(_ reason: Interruption, began: Bool) {
        if began {
            if diagnosticMode {
                if live { stop() }
                trace?.clearPreview()
            }
            if interruptions.isEmpty && live {
                endCapture()
                status = "Waiting for this session to resume"
            }
            interruptions.insert(reason)
            interrupted = true
        } else if interruptions.remove(reason) != nil && interruptions.isEmpty {
            interrupted = false
            if mode == .live { beginCapture() }
        }
    }

    func closeForExit() {
        if restarting { return }
        if diagnosticMode { stop(); trace?.clearPreview(); return }
        if configuring && !live && showRecovery { _ = saveSetup() }
        if live { endCapture() }
        if mode == .live && !openAtLogin { mode = .paused }
        if project != nil { _ = saveState() }
    }

    private func runSetupChecks() {
        guard !simulated else { return }
        setupTimer?.invalidate()
        let t = Timer(timeInterval:0.8,repeats:true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.configuring else { t.invalidate(); return }
                self.refreshPermissions()
                // Accessibility opens System Settings asynchronously. Do not spend
                // the next system prompt while another app owns the foreground.
                guard self.requestOnInstall && !self.restarting && !self.requesting && NSApp.isActive,
                      NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain && $0.attachedSheet == nil }) else { return }
                if let next = self.grants.next(policy:self.policy, access:self.access, screens:self.screens,setup:self.configuring) {
                    self.requestAccess(screen:next == .screen,automatic:true)
                }
            }
        }
        RunLoop.main.add(t,forMode:.common)
        setupTimer = t
    }
    private func endSetup() {
        setupTimer?.invalidate(); setupTimer = nil
        requestOnInstall = false
        // Test again can select Docs in the same diagnostic session.
        if !diagnosticMode { checkScreenOnSelection = false }
        store?.clearPending()
        if !diagnosticMode && !simulated { UserDefaults.standard.removeObject(forKey: Self.repairKey) }
        repairSetup = false
        changedIdentity = false
        refreshWarning = nil
    }
    func selectTestKind(_ kind: TestKind) {
        guard diagnosticMode, configuring, !live, !restarting, !refreshingAccess else { return }
        testKind = kind
        saveSetup()
    }
    func selectTestSource(_ source: TestSource) {
        guard diagnosticMode, configuring, !live, !restarting, !refreshingAccess else { return }
        cancelPendingChecks()
        invalidateDocsTest()
        diagnosticSource = source
        policy = source.policy
        requestOnInstall = true
        if saveSetup() { sourceSelectionChanged() }
    }
    // Invoked on a user change in setup, never from the periodic permission
    // poll. Spend the deferred check before a prompt or possible relaunch.
    func sourceSelectionChanged() {
        refreshPermissions()
        guard checkScreenOnSelection, configuring, policy.needsScreen, !live, !refreshingAccess,
              !restarting, !requesting, error == nil else { return }
        checkScreenOnSelection = false
        requestOnInstall = true
        guard saveSetup(), missingAccess.contains(.screen) else { return }
        scheduleInstallRefresh([.screen])
    }
    private func scheduleInstallRefresh(_ steps: [PermissionPlan.Step]) {
        guard !refreshingAccess, !restarting, !live, configuring else { return }
        refreshingAccess = true
        installRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.resetMissingAccess(steps)
            self.installRefreshTask = nil
            self.refreshingAccess = false
            if self.configuring && !self.restarting { self.runSetupChecks() }
        }
    }
    func configure() {
        resumeOnCancel = live
        if mode == .live { pause() }
        if diagnosticMode { trace?.clearPreview(); trace = nil }
        configuring = true
        reviewing = false
        refreshPermissions()
        runSetupChecks()
    }
    func cancelSetup() {
        guard let saved = project else { return }
        cancelPendingChecks()
        endSetup()
        policy = saved.policy
        openAtLogin = saved.openAtLogin
        includeEstimates = saved.includeEstimates
        configuring = false
        error = nil
        if resumeOnCancel { resumeOnCancel = false; start() }
    }

    @discardableResult
    private func saveState() -> Bool {
        guard var next = project, let store else { return false }
        next.mode = mode
        next.excluded = excluded
        do {
            try store.write(next)
            project = next
            return true
        } catch { diskError(); return false }
    }

    func select(_ ids: Set<UUID>) {
        excluded = ids
        if !saveState() { excluded = project?.excluded ?? [] }
    }
    func setIncluded(_ record: WritingRecord, _ value: Bool) {
        let ids = Set(record.observations.map(\.id))
        select(value ? excluded.subtracting(ids) : excluded.union(ids))
    }
    func setIncluded(_ id: UUID, _ value: Bool) {
        var subset = excluded
        if value { subset.remove(id) } else { subset.insert(id) }
        select(subset)
    }

    func changeFocus() {
        guard live else { return }
        if field != nil || document != nil { trace?.add(ProbeRow(event:.focusLeft)) }
        epoch = UUID()
        reading = false; prepareElectron = true
        finishField()
        finishDocument()
    }

    func confirmSetup() {
        refreshPermissions()
        guard configuring, mayStart else { return }
        // The permission-free button is a real scope choice. Granting Accessibility
        // in the future does not silently add sources to this project.
        if !access && policy.needsAccess {
            guard !policy.tools.isEmpty else { return }
            policy.apps.removeAll()
            policy.domains.removeAll()
            policy.slackWeb = false
            policy.docs = false
        }
        policy.sessionEvents = policy.chats && policy.tools.contains(.codex)
        start()
    }

    func start() {
        guard !live, !interrupted, let store, policy.canStart else { return }
        if mode == .finished && !configuring { return }
        notice = nil; error = nil; loginWarning = nil
        if diagnosticMode {
            guard configuring, mayStart, policy == diagnosticSource.policy else { return }
            do { trace = try CaptureTest(base:fixturePath ?? Vault.base,source:diagnosticSource,kind:testKind) }
            catch { self.error = "Couldn’t create a private test log. The test is off."; return }
            endSetup()
            mode = .live
            configuring = false
            beginCapture()
            return
        }
        let new = project == nil || mode == .finished
        let previousLogin = project?.openAtLogin ?? false
        var next = new ? Project(policy: policy) : project!
        next.policy = policy
        next.mode = .live
        next.openAtLogin = openAtLogin
        next.includeEstimates = includeEstimates
        if !new { next.excluded = excluded }
        do {
            let v = try store.vault(for: next)
            try store.write(next)
            vault = v; project = next
        } catch { diskError(); return }
        if new { entries.removeAll(); excluded.removeAll() }
        if openAtLogin != previousLogin { loginWarning = login.apply(openAtLogin) }
        else if openAtLogin && !simulated && !LoginItem.approved {
            loginWarning = "Open at login is off in System Settings. Reopen the app after a restart."
        }
        endSetup()
        mode = .live; configuring = false; reviewing = false; resumeOnCancel = false
        beginCapture()
    }
    private func beginCapture() {
        guard live else { return }
        epoch = UUID()
        prepareElectron = true
        let now = Date()
        tails = Tool.allCases.filter(policy.tools.contains).map { tool in
            HistoryTail(tool, at: fixturePath?.appendingPathComponent(tool.folder + ".jsonl"), now: now)
        }
        if policy.useEvents {
            let dir = (fixturePath ?? Tool.codex.path.deletingLastPathComponent()).appendingPathComponent("sessions",isDirectory:true)
            sessions = CodexSessions(root:dir,now:now)
        }
        status = policy.needsAccess ? "Waiting for a writing app" : "Listening for new prompts"
        pollHistories()
        guard !simulated, live else { return }
        refreshPermissions()
        let t = Timer(timeInterval: policy.needsAccess ? 0.14 : 0.75, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.025
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }
    private func flush(_ reason: EditSummary.End = .stopped) {
        guard live else { return }
        epoch = UUID(); reading = false
        pollHistories(drain: true)
        finishField(reason)
        returnDrafts.removeAll()
        finishDocument(drain:false)
    }
    private func endCapture() {
        timer?.invalidate(); timer = nil
        flush()
        cancelPendingChecks()
        tails.removeAll(); sessions = nil; pairs.clear(); connected.removeAll()
    }
    func pause() { stop(paused: true) }
    func stop(paused: Bool = false) {
        if diagnosticMode {
            guard live else { return }
            endCapture()
            trace?.finish()
            mode = .stopped
            status = "Test ended"
            if trace?.failed == true { error = "The test log is incomplete. Check available disk space." }
            return
        }
        guard activeProject else { return }
        if live {
            endCapture()
            if !live { return }
        }
        mode = paused ? .paused : .stopped
        status = paused ? "Paused until you resume" : "Recording is off"
        let unregister = !paused && project?.openAtLogin == true
        if unregister { project?.openAtLogin = false; openAtLogin = false }
        _ = saveState()
        if unregister { loginWarning = login.apply(false) }
    }

    // Outside setup, recapture can only check grants. It never requests privileges.
    func refreshPermissions() {
        guard !simulated else { return }
        let granted = policy.needsAccess && AXIsProcessTrusted()
        if access != granted { access = granted }
        let recording = policy.needsScreen && CGPreflightScreenCaptureAccess()
        if screens != recording { screens = recording }
        if !granted || !recording { finishDocument(drain:false) }
        updateChecks()
    }
    func checkLabel(_ key: SourceKey) -> String? {
        if key == .docs, policy.needsScreen {
            guard access, screens else { return "Needs access" }
            if docsCheck == .ready, sourceChecks[key] == "Waiting for browser" { return "OCR OK · open browser" }
            return docsCheck.label
        }
        return sourceChecks[key]
    }
    private func updateChecks() {
        guard !simulated, !restarting, error == nil, (configuring || live) else { return }
        let selected = policy, trusted = access
        if checkedPolicy != selected || checkedAccess != trusted ||
            (configuring && connectionTask == nil && Date().timeIntervalSince(checkedAt) > 5) {
            checkedAt = Date()
            checkedPolicy = selected
            checkedAccess = trusted
            connectionTask?.cancel()
            connectionTask = Task { [weak self] in
                let results = await Task.detached(priority:.utility) {
                    SourceChecks.inspect(selected,access:trusted)
                }.value
                guard !Task.isCancelled, let self else { return }
                self.connectionTask = nil
                if self.policy == selected && self.access == trusted && self.sourceChecks != results {
                    self.sourceChecks = results
                }
            }
        }
        guard policy.needsScreen, access, screens else { invalidateDocsTest(); return }
        guard docsCheck == .idle && !requesting else { return }
        let number = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && $0.windowNumber > 0 })?.windowNumber
        // A login restore may be menu-bar-only. Still initialize ScreenCaptureKit
        // immediately, and never substitute another app's window for the test.
        if configuring {
            guard NSApp.isActive, number != nil else { return }
            guard saveSetup() else { return }
        }
        let own = number.map { CGWindowID($0) }
        docsCheck = .checking
        docsTest = Task { [weak self] in
            let outcome = await LocalVision.startupCheck(ownWindow:own)
            guard !Task.isCancelled, let self else { return }
            self.docsTest = nil
            guard self.access, self.screens, self.policy.needsScreen, self.configuring || self.live else {
                self.docsCheck = .idle
                return
            }
            self.docsCheck = outcome
            if self.live && outcome.failed { self.status = "Google Docs · " + outcome.label }
        }
    }
    private func invalidateDocsTest() {
        docsTest?.cancel()
        docsTest = nil
        if docsCheck != .idle { docsCheck = .idle }
    }
    func retryDocsTest() {
        guard configuring, docsCheck.failed else { return }
        invalidateDocsTest()
        refreshPermissions()
    }
    private func cancelPendingChecks() {
        connectionTask?.cancel()
        connectionTask = nil
        checkedPolicy = nil
        if docsCheck == .checking { invalidateDocsTest() }
    }
    #if TESTING
    private(set) var simulatedResets = [PermissionPlan.Step]()
    var simulatedResetFailures = Set<PermissionPlan.Step>()
    func settleInstallRefresh() async {
        precondition(simulated)
        await installRefreshTask?.value
    }
    func simulateConnections(_ checks:[SourceKey:String]) {
        precondition(simulated)
        sourceChecks = checks
    }
    func simulateAccess(_ allowed: Bool, screen: Bool, test: DocsCheck = .ready) {
        precondition(simulated)
        access = allowed
        screens = screen
        if !allowed || !screen { finishDocument(drain:false) }
        docsCheck = allowed && screen && policy.needsScreen ? test : .idle
    }
    #endif
    // Persist only setup choices. A system "Quit & Reopen" can happen before
    // the permission API returns, so save these before showing the prompt.
    @discardableResult
    func saveSetup() -> Bool {
        guard let store, configuring, !live else { return false }
        do {
            try store.savePending(PendingSetup(projectID:project?.id,policy:policy,openAtLogin:openAtLogin,
                                               includeEstimates:includeEstimates,requireGrants:repairSetup,
                                               requestOnInstall:requestOnInstall,identityChanged:changedIdentity ? true : nil,
                                               screenNotSelectedAtReinstall:checkScreenOnSelection ? true : nil,
                                               testKind:diagnosticMode ? testKind : nil))
            return true
        } catch {
            self.error = "Couldn’t save setup. Check the project folder and try again."
            return false
        }
    }
    func requestAccess(screen: Bool, automatic: Bool = false) {
        guard configuring && !requesting && !restarting && !refreshingAccess else { return }
        refreshPermissions()
        let step: PermissionPlan.Step = screen ? .screen : .accessibility
        guard grants.canRequest(step,policy:policy,access:access,screens:screens,automatic:automatic),
              saveSetup() else { return }
        let retry = grants.requested.contains(step)
        grants.requested.insert(step)
        guard !simulated else { return }
        UserDefaults.standard.set(true,forKey:Self.requestKey(step))
        requesting = true
        defer { requesting = false }
        // Never interpret "we asked before" as an authorization result. A
        // deliberate retry calls the public API again even if the row was absent.
        if screen {
            _ = CGRequestScreenCaptureAccess()
        } else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        refreshPermissions()
        if retry && !automatic && !(screen ? screens : access) {
            let pane = screen ? "ScreenCapture" : "Accessibility"
            if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
                NSWorkspace.shared.open(url)
            }
        }
    }
    // Manual recovery stays available if a reinstall could not repair access.
    func refreshMissingAccess(confirmed: [PermissionPlan.Step]) async {
        guard showRecovery, !refreshingAccess else { return }
        await resetMissingAccess(confirmed)
    }
    private func resetMissingAccess(_ scope: [PermissionPlan.Step]) async {
        guard configuring, !live, !restarting, !requesting, !scope.isEmpty, error == nil else { return }
        refreshPermissions()
        // Scope can narrow between the initial check and the actual reset.
        // Never add a service that wasn't missing at the first check.
        let steps = missingAccess.filter(scope.contains)
        guard !steps.isEmpty else { return }
        requestOnInstall = true
        repairSetup = true
        guard saveSetup() else { return }
        refreshWarning = nil
        restarting = true
        cancelPendingChecks()
        setupTimer?.invalidate()
        var failed = [PermissionPlan.Step]()
        for step in steps {
            // Recheck after any earlier asynchronous command. Clear only this
            // request marker before macOS might terminate us during a reset.
            refreshPermissions()
            guard missingAccess.contains(step) else { continue }
            let key = Self.requestKey(step)
            if !simulated { UserDefaults.standard.removeObject(forKey:key) }
            #if TESTING
            precondition(simulated)
            simulatedResets.append(step)
            let success = !simulatedResetFailures.contains(step)
            #else
            let success = await Task.detached(priority:.userInitiated) {
                Self.resetDecision(step)
            }.value
            #endif
            if success {
                grants.requested.remove(step)
            } else {
                failed.append(step)
                // No automatic retries of a failed reset.
                grants.requested.insert(step)
                if !simulated { UserDefaults.standard.set(true,forKey:key) }
            }
        }
        guard failed.isEmpty else {
            restarting = false
            let names = failed.map(\.title).joined(separator:" and ")
            refreshWarning = "macOS couldn’t reset \(names). Remove only DiffData Write from that list in System Settings, then click Allow."
            if !refreshingAccess { runSetupChecks() }
            return
        }
        changedIdentity = false
        guard saveSetup() else {
            restarting = false
            if !refreshingAccess { runSetupChecks() }
            return
        }
        reopenSetup()
    }
    #if !TESTING
    private nonisolated static func resetDecision(_ step: PermissionPlan.Step) -> Bool {
        // Fixed executable, bundle and two typed services. This forgets a
        // decision for the current user. Only macOS can grant access again.
        guard Bundle.main.bundleIdentifier == "org.diffdata.write" else { return false }
        let task = Process()
        task.executableURL = URL(fileURLWithPath:"/usr/bin/tccutil")
        task.arguments = step.resetArguments
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        return task.terminationReason == .exit && task.terminationStatus == 0
    }
    #endif
    func restartForPermissions() {
        guard configuring, !restarting, !requesting, !live, saveSetup() else { return }
        restarting = true
        cancelPendingChecks()
        setupTimer?.invalidate()
        reopenSetup()
    }
    private func reopenSetup() {
        guard !simulated else { return }
        // Give the installed app a fresh process to check cached OS decisions.
        // Never reopen a second copy by identifier, or start writing on relaunch.
        let launch = NSWorkspace.OpenConfiguration()
        launch.createsNewApplicationInstance = true
        launch.arguments = diagnosticMode ? ["--show","--diagnose"] : ["--show"]
        launch.activates = true
        NSWorkspace.shared.openApplication(at:Bundle.main.bundleURL, configuration:launch) { app, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let app, app.processIdentifier != getpid() {
                    NSApp.terminate(nil)
                } else {
                    self.restarting = false
                    self.refreshWarning = "Quit DiffData Write and reopen it from your Applications folder to check access."
                    self.runSetupChecks()
                }
            }
        }
    }
    func pollHistories(drain: Bool = false) {
        guard live else { return }
        lastPoll = Date()
        var active = Set<Tool>()
        for i in tails.indices {
            let changes = tails[i].poll(drain: drain)
            if tails[i].available && !tails[i].warning { active.insert(tails[i].tool) }
            for item in changes { save(item); if !live { return } }
        }
        if sessions != nil {
            let items = sessions?.poll(allowTerminal:policy.tools.contains(.codex) && !active.contains(.codex),drain:drain) ?? []
            for item in items { save(item); if !live { return } }
        }
        if connected != active { connected = active }
    }

    // Coalesce bursts. Each read still must pass the normal foreground,
    // source, secure-input and edit-boundary checks.
    private func requestComposerRead(_ trigger: ProbeRow.Trigger = .notification) {
        guard live, !simulated, pendingEdit == nil else { return }
        let session = epoch
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == session, self.live else { return }
            self.pendingEdit = nil
            if self.reading { self.requestComposerRead(trigger) }
            else { self.tick(trigger:trigger) }
        }
        pendingEdit = work
        DispatchQueue.main.asyncAfter(deadline:.now()+0.015,execute:work)
    }
    func tick(trigger: ProbeRow.Trigger = .poll, now: Date = Date()) {
        guard live else { return }
        if trace?.expired(now) == true { stop(); return }
        guard !simulated else { return }
        if now.timeIntervalSince(lastPoll) > 0.65 {
            if !returnDrafts.isEmpty {
                returnDrafts = returnDrafts.filter { now.timeIntervalSince($0.value.1.last ?? .distantPast) <= 120 }
            }
            pollHistories()
            refreshPermissions()
        }
        if dirty, let last = field?.last, now.timeIntervalSince(last) >= 0.85 { persistField() }
        guard live, policy.needsAccess, !reading else { return }
        guard access else { if field != nil || document != nil { changeFocus() }; setStatus(policy.tools.isEmpty ? "Waiting for Accessibility" : "CLI prompts only"); return }
        reading = true
        let session = epoch, snapshot = policy, see = screens && docsCheck == .ready, prepare = prepareElectron
        prepareElectron = false
        let testing = diagnosticMode
        DispatchQueue.global(qos: .userInitiated).async {
            let probe = testing ? ProbeRead(trigger) : nil
            let r = FieldReader.read(snapshot, canSeeDocs: see, prepareElectron: prepare, probe:probe)
            probe?.row.readMS = ProbeRow.milliseconds(Date().timeIntervalSince(now))
            let input = probe?.row
            DispatchQueue.main.async { [weak self] in
                guard let self, self.epoch == session, self.live else { return }
                self.reading = false
                self.observe(r,input:input)
                // The editor may still be getting focus on activation. Give
                // it one early recheck before the next regular poll.
                if trigger == .activation, case .unavailable = r {
                    self.requestComposerRead(.retry)
                }
            }
        }
    }
    private func setStatus(_ message: String) {
        if status != message { status = message }
    }
    func observe(_ result: Reading, now: Date = Date(), input: ProbeRow? = nil) {
        guard live else { return }
        if trace?.expired(now) == true { stop(); return }
        switch result {
        case let .idle(reason):
            if field != nil || document != nil { trace?.add(ProbeRow(event:.focusLeft),at:now) }
            finishField(); finishDocument(); setStatus(reason)
        case let .unavailable(pid,reason):
            if let trace {
                var row = input ?? ProbeRow(event:.unreadable,failure:.unavailable)
                row.event = .unreadable
                trace.add(row,at:now)
            }
            finishDocument()
            // A failed AX read is not a send. Keep the last confirmed baseline
            // briefly, without synthesizing text from the missing sample.
            if composerRetry != nil || fieldID?.pid != pid || now.timeIntervalSince(fieldSeen) > 1.2 { finishField(.gap) }
            else { missedField = true }
            setStatus(reason)
        case let .field(key, source, snap, recent):
            finishDocument()
            trace?.beginField()
            let newField = fieldID != key || field?.source != source
            let sameComposer = diagnosticMode && newField && fieldID?.sameComposer(as:key) == true
            var carried = false
            var outcome: ProbeRow.Outcome = newField ? .baseline : .same
            var issue: EditSummary.Interruption?
            var resumed = false
            var replacement = false
            var largeEdit: Int?
            var draftReturn: ProbeRow.DraftReturn?
            defer {
                trace?.field(snap,recent:recent,changed:newField,outcome:outcome,interruption:issue,
                             resumed:resumed,continued:carried,sameComposer:sameComposer,
                             anchored:key.composer?.identifier?.isEmpty == false && key.composer?.bounds != nil,
                             subscriptions:simulated ? nil : composerObserver.subscriptionCount,
                             retryChange:outcome == .retry ? composerRetry?.change : nil,
                             largeEdit:largeEdit,draftReturn:draftReturn,
                             input:input,now:now)
            }
            if missedField && now.timeIntervalSince(fieldSeen) > 1.2 { finishField(.gap) }
            let canRetry = composerRetry == nil && !missedField && fieldID == key && field?.source == source &&
                (0...0.35).contains(now.timeIntervalSince(fieldSeen))
            if var pending = composerRetry, let draft = field {
                if fieldID != key || draft.source != source {
                    finishField(.change)
                } else {
                    switch pending.decision(snap,draft:draft,recent:recent,now:now) {
                    case .wait: composerRetry = pending; outcome = .waiting; return
                    case .resume: resumed = true; composerRetry = nil
                    case .finalAppend:
                        field?.finishTail(pending.sample,at:pending.time)
                        dirty = true
                        composerRetry = nil
                        resumed = true
                    case .replacement:
                        resumed = true
                        replacement = true
                        composerRetry = nil
                    case .split:
                        issue = pending.reason
                        finishField(.change)
                        fieldID = key
                        field = FieldDraft(pending.sample,source:source)
                    }
                }
            }
            // Autocorrect and marked text can change the value a frame before
            // the selection collapses. Ignore that provisional value entirely.
            if recent, source == Policy.chatName || source == "Slack",
               fieldID == key, let draft = field, draft.source == source, snap.valid,
               snap.selection.length > 0, !draft.matches(snap), !Guard.suspect(snap.value),
               now.timeIntervalSince(fieldSeen) <= 0.45 {
                outcome = .provisional
                missedField = true
                return
            }
            missedField = false
            if fieldID != key || field?.source != source || now.timeIntervalSince(field?.last ?? now) > 120 {
                var continued = false
                if let oldKey = fieldID, let old = field, old.source == source,
                   source == Policy.chatName || source == "Slack",
                   now.timeIntervalSince(fieldSeen) <= 1.2, oldKey.sameComposer(as:key) {
                    let anchored = key.composer?.identifier?.isEmpty == false &&
                        key.composer?.bounds != nil && now.timeIntervalSince(fieldSeen) <= 0.4
                    continued = old.canRebind(to:snap,recent:recent,allowFirst:anchored)
                    carried = continued
                }
                if !continued {
                    finishField()
                    if let (previous, draft) = returnDrafts.removeValue(forKey:source) {
                        let age = now.timeIntervalSince(draft.last ?? .distantPast)
                        if !(0...120).contains(age) || excluded.contains(draft.id) || !hasCheckpoint(draft.id) {
                            draftReturn = .unavailable
                        } else if !draft.matches(snap) {
                            draftReturn = .changedText
                        } else {
                            // An AX element may be recreated on activation.
                            // Require a short absence, distinctive text and
                            // matching window and editor anchors in that case.
                            let redraw = age <= 15 && draft.old.value.trimmingCharacters(in:.whitespacesAndNewlines).count >= 16
                            if previous.matchesReturningEditor(key,allowRedraw:redraw) {
                                draftReturn = previous == key ? .sameEditor : .rebuiltEditor
                                carried = true
                                field = draft
                            } else {
                                draftReturn = .differentEditor
                            }
                        }
                    }
                    if !carried { field = FieldDraft(snap, source: source) }
                }
            }
            // Keep the last observed frame for a growing multiline editor.
            fieldID = key
            fieldSeen = now
            if carried { outcome = .same }
            let before = trace?.kind == .free && !replacement ? field?.old.value : nil
            let result = field?.observe(snap,recentActivity:recent,now:now,confirmedReplacement:replacement)
            switch result {
            case .rejected:
                let reason: EditSummary.Interruption = !snap.valid ? .range :
                    !recent ? .activity : snap.selection.length > 0 ? .selection : .value
                if canRetry, let draft = field, let retry = ComposerRetry(snap,after:draft,reason:reason,now:now) {
                    outcome = .retry
                    issue = reason
                    composerRetry = retry
                    requestComposerRead(.retry)
                    return
                }
                outcome = .rejected
                issue = reason
                finishField(.change,interruption:reason)
                fieldID = key; fieldSeen = now; field = FieldDraft(snap, source: source)
            case .boundary:
                outcome = .cleared
                finishField(.cleared)
                fieldID = key; fieldSeen = now; field = FieldDraft(snap, source: source)
            case .changed:
                outcome = field?.blocked == true ? .blocked : .accepted
                if outcome == .accepted, let before, let after = field?.old.value {
                    largeEdit = DiagnosticReport.largeEdit(from:before,to:after)
                }
                dirty = true
                if field?.blocked == true { persistField() }
            default: break
            }
            if !simulated, live, source == Policy.chatName || source == "Slack" {
                composerObserver.watch(key) { [weak self] in self?.requestComposerRead() }
            }
            setStatus(field?.blocked == true ? "Sensitive or oversized edit skipped" : "\(source) · field active")
        case let .document(target):
            finishField()
            if document?.target != target {
                finishDocument()
                document = DocumentRead(target)
                setStatus("Google Docs · finding text")
            }
            if !simulated { sampleDocument(target) }
        }
    }
    private func sampleDocument(_ target: DocumentTarget) {
        guard let stream = document, stream.target == target else { return }
        let now = Date()
        let active = FieldReader.activityAge < 1.5 || now.timeIntervalSince(stream.draft.lastActivity) < 1.6
        guard photo == nil, now >= nextPhoto,
              now.timeIntervalSince(lastPhoto) >= (active ? 0.22 : 2.7) else { return }
        lastPhoto = now
        let session = epoch, snapshot = policy
        photo = Task { [weak self, weak stream] in
            let frame = try? await LocalVision.sample(target, policy:snapshot)
            guard let self, let stream, !Task.isCancelled, self.live, session == self.epoch,
                  self.document === stream else { return }
            self.photo = nil
            guard let frame else {
                self.trace?.add(ProbeRow(event:.imageFailed))
                self.setStatus("Docs image unavailable · retrying")
                stream.missed += 1
                // Retry brief capture failures against the same target. An
                // actual target change always starts a separate baseline.
                if stream.missed >= 3 { self.finishDocument() }
                self.lastPhoto = .distantPast
                self.nextPhoto = Date().addingTimeInterval(stream.missed >= 3 ? 1 : 0.18)
                return
            }
            stream.missed = 0
            self.readImage(frame,for:stream)
        }
    }
    private func readImage(_ frame: DocFrame, for stream: DocumentRead) {
        // Keep a baseline plus at most one pending edit. An idle frame shouldn't
        // overwrite a typing sample during the first OCR model warm-up.
        if stream.recognizing != nil {
            if stream.waiting == nil || frame.activity < 1.5 || (stream.waiting?.activity ?? 0) > 1.5 {
                stream.waiting = frame
            }
            return
        }
        let recognize = recognizeFrame
        stream.recognizing = Task { [weak self, weak stream] in
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority:.utility) { recognize(frame) }.value
            guard let self, let stream, !Task.isCancelled, self.live, self.access, self.screens,
                  self.policy.needsScreen, self.document === stream || self.closingDocument === stream else { return }
            stream.recognizing = nil
            if let page = result.page {
                self.accept(page,at:frame.time,activity:frame.activity,scroll:frame.scroll,stream:stream,
                            retriedAfter:result.retriedAfter,filteredCaret:result.filteredCaret)
                if self.document === stream { self.setStatus("Google Docs · visual estimates") }
            } else {
                self.trace?.add(ProbeRow(event:.ocrFailed,retriedAfter:result.retriedAfter,ocrIssue:result.failure),at:frame.time)
                if self.document === stream {
                    self.setStatus("Docs text recognition unavailable")
                    self.nextPhoto = Date().addingTimeInterval(0.4)
                }
            }
            if let next = stream.waiting, self.live {
                stream.waiting = nil
                self.readImage(next,for:stream)
            } else if self.closingDocument === stream {
                self.finishClosingDocument()
            }
        }
    }
    #if TESTING
    func simulateFrame(_ frame: DocFrame, recognize: @escaping @Sendable (DocFrame) -> Page?) {
        precondition(simulated)
        guard live, let stream = document else { return }
        recognizeFrame = { OCRResult(page:recognize($0)) }
        readImage(frame,for:stream)
    }
    func simulateRecognition(_ frame: DocFrame, result: OCRResult) {
        precondition(simulated)
        guard live, let stream = document else { return }
        recognizeFrame = { _ in result }
        readImage(frame,for:stream)
    }
    func settleImages() async {
        precondition(simulated)
        while let work = closingDocument?.recognizing ?? document?.recognizing { await work.value }
    }
    #endif
    func accept(_ page: Page, at time: Date, activity: TimeInterval, scroll: TimeInterval) {
        guard live, let document else { return }
        accept(page,at:time,activity:activity,scroll:scroll,stream:document)
    }
    private func accept(_ page: Page, at time: Date, activity: TimeInterval, scroll: TimeInterval,
                        stream: DocumentRead, retriedAfter: OCRIssue? = nil, filteredCaret: Bool = false) {
        let entry = stream.draft.accept(page:page,at:time,activity:activity,scroll:scroll)
        trace?.page(page,at:time,activity:activity,scroll:scroll,draft:stream.draft,retriedAfter:retriedAfter,filteredCaret:filteredCaret)
        if let entry { save(entry,delayed:closingDocument === stream) }
    }
    private func finishClosingDocument() {
        guard let stream = closingDocument else { return }
        closingDocument = nil
        stream.cancel()
        if let entry = stream.draft.finish() { save(entry,delayed:true) }
    }
    private func finishDocument(drain: Bool = true) {
        if !drain { finishClosingDocument() }
        guard let stream = document else { return }
        document = nil
        // Cancel acquisition immediately. Only images already verified before
        // and after acquisition can finish recognition on a normal switch.
        photo?.cancel(); photo = nil
        lastPhoto = .distantPast; nextPhoto = .distantPast
        if drain && stream.recognizing != nil && access && screens && policy.needsScreen {
            finishClosingDocument()
            if live { closingDocument = stream }
            else { stream.cancel() }
        } else {
            stream.cancel()
            if let entry = stream.draft.finish() { save(entry) }
        }
    }
    private func discardFrames() {
        photo?.cancel(); photo = nil
        document?.cancel(); closingDocument?.cancel(); closingDocument = nil
        lastPhoto = .distantPast; nextPhoto = .distantPast
    }
    private func hasCheckpoint(_ id: UUID) -> Bool {
        if let trace { return trace.contains(id) }
        return entries.contains { $0.id == id && $0.method == .field }
    }
    private func persistField(_ reason: EditSummary.End = .editing, interruption: EditSummary.Interruption? = nil) {
        guard let draft = field, dirty || (reason != .editing && hasCheckpoint(draft.id)) else { return }
        dirty = false
        if var entry = draft.entry {
            entry.edit?.end = reason
            entry.edit?.interruption = interruption
            save(entry)
        } else { remove(draft.id) }
    }
    private func finishField(_ reason: EditSummary.End = .focus, interruption: EditSummary.Interruption? = nil) {
        pendingEdit?.cancel(); pendingEdit = nil
        composerObserver.stop()
        let cause = composerRetry?.reason ?? interruption
        composerRetry = nil
        if field != nil { trace?.add(ProbeRow(event:.finishField,interruption:cause,end:reason)) }
        persistField(cause == nil ? reason : .change,interruption:cause)
        if cause == nil, reason == .focus, let key = fieldID, key.composer != nil, let draft = field,
           draft.entry?.edit?.basis.wholeComposer == true, !excluded.contains(draft.id) {
            returnDrafts[draft.source] = (key,draft)
        }
        field = nil; fieldID = nil; missedField = false
    }

    private func diskError() {
        timer?.invalidate(); timer = nil
        epoch = UUID(); reading = false
        mode = .stopped
        cancelPendingChecks()
        discardFrames()
        pendingEdit?.cancel(); pendingEdit = nil; composerObserver.stop()
        returnDrafts.removeAll()
        field = nil; fieldID = nil; composerRetry = nil; document = nil; dirty = false; tails.removeAll(); sessions = nil; pairs.clear()
        if var saved = project {
            saved.mode = .stopped
            try? store?.write(saved)
        }
        status = "Recording stopped"
        error = "Couldn’t write to the local folder. Check storage and permissions."
    }
    private func save(_ candidate: Entry, delayed: Bool = false) {
        if diagnosticMode {
            if live { trace?.output(candidate) }
            return
        }
        guard live, candidate.valid, let vault else { return }
        var entry = candidate
        switch pairs.match(candidate) {
        case .store: break
        case .skip: return
        case let .confirm(id):
            // Promote the matching draft, retaining its ID and the user's
            // exclusion. A removed draft must never come back on confirmation.
            guard let original = entries.first(where:{ $0.id == id && $0.method == .field }) else { return }
            entry = Entry(id:id,source:candidate.source,method:.codex,startedAt:original.startedAt,
                          updatedAt:max(original.updatedAt,candidate.updatedAt),fragments:candidate.fragments,edit:original.edit)
        }
        do {
            try vault.put(entry)
            if entry.method == .docs && !includeEstimates { excluded.insert(entry.id); _ = saveState() }
            if let i = entries.firstIndex(where: { $0.id == entry.id }) { entries.remove(at: i) }
            let index = delayed ? (entries.firstIndex { $0.updatedAt <= entry.updatedAt } ?? entries.endIndex) : 0
            entries.insert(entry, at:index)
        } catch { diskError() }
    }
    func remove(_ id: UUID) {
        if diagnosticMode { trace?.remove(id); return }
        guard entries.contains(where: { $0.id == id }), let vault else { return }
        do {
            try vault.remove(id)
            returnDrafts = returnDrafts.filter { $0.value.1.id != id }
            entries.removeAll { $0.id == id }
            if excluded.remove(id) != nil { _ = saveState() }
        } catch { diskError() }
    }
    // The save panel is optional in tests. A cancellation or a failed write leaves
    // the current project and recording intent intact, including any unexported drafts.
    @discardableResult
    func finishExport(to url: URL?) -> Bool {
        guard let url, let store, let vault, var final = project else { return false }
        guard store.canExport(to: url) else { error = "Choose a folder outside DiffData’s private storage."; return false }
        let wasLive = live
        if wasLive { flush(.export); guard live else { return false } }
        let selected = exportRecords
        guard !selected.isEmpty else { error = "No entries selected for export."; return false }
        do {
            try vault.export(records:selected,to:url)
        } catch { self.error = "Couldn’t export. Choose a writable destination."; return false }
        let removeLogin = final.openAtLogin
        final.completed = final.completed ?? Date()
        final.mode = .finished; final.openAtLogin = false; final.excluded = excluded
        do { try store.write(final) }
        catch {
            diskError()
            self.error = "The file was saved, but the project could not be marked complete. Recording stopped."
            return false
        }
        timer?.invalidate(); timer = nil
        tails.removeAll(); sessions = nil; pairs.clear(); connected.removeAll()
        cancelPendingChecks()
        mode = .finished; project = final
        openAtLogin = false; configuring = false; reviewing = false
        status = "Project exported"; error = nil
        notice = "Saved \(selected.count) \(selected.count == 1 ? "record" : "records") to \(url.lastPathComponent)"
        loginWarning = removeLogin ? login.apply(false) : nil
        return true
    }
    func export() {
        guard let project, !simulated else { return }
        if live { flush(.export); guard live else { return } }
        let count = exportRecords.count
        guard count > 0 else { error = "No entries selected for export."; return }
        let p = NSSavePanel()
        p.nameFieldStringValue = project.filename
        p.title = mode == .finished ? "Export again" : "Export and finish project"
        p.prompt = "Export"
        let estimates = included.filter { $0.method == .docs }.count
        let summary = estimates == 0 ? "" : " Includes \(estimates) Google Docs visual estimates."
        p.message = "Save selected writing as local JSONL.\(summary)" + (mode == .finished ? "" : " Saving ends recording for this project.")
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        _ = finishExport(to: url)
    }
}

// The window, app commands and menu bar always address the same recorder.
// Keep the original view and unconfirmed choices when visiting tests.
@MainActor final class WriteSession: ObservableObject {
    @Published private(set) var current: Recorder
    private var projectScreen: Recorder?
    private var changes: AnyCancellable?

    init(_ recorder: Recorder) {
        current = recorder
        observeCurrent()
    }

    private func observeCurrent() {
        changes = current.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func navigate() {
        guard current.leaveScreen() else { return }
        if current.diagnosticMode {
            current = projectScreen ?? current.otherRecorder()
            projectScreen = nil
        } else {
            projectScreen = current
            current = current.otherRecorder()
        }
        observeCurrent()
        current.appear()
    }
}
