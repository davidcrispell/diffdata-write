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
    var canStart: Bool { needsAccess || !tools.isEmpty || manualAudio == true }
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
    private var groupCache: [WritingRecord.ReviewGroup]?
    @Published private(set) var entries: [Entry] = [] { didSet { recordCache = nil; groupCache = nil } }
    @Published private(set) var excluded = Set<UUID>()
    @Published private(set) var interrupted = false
    @Published var configuring = true
    @Published var reviewing = false
    @Published var reviewingTranscripts = false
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
    @Published var showingAudioSetup = false
    @Published private(set) var audio: AudioSession?
    @Published private(set) var audioStatus: String?
    @Published private(set) var audioPreview: String?

    private var vault: Vault?
    private var tails = [HistoryTail]()
    private var sessions = [SessionFiles]()
    private var codexHooks: CodexHookInbox?
    @Published private(set) var codexHookNote: String?
    private var historyMatches = HistoryMatches()
    @Published private(set) var lastDesktopNote: String?
    @Published private(set) var historyNote: String?
    @Published private(set) var importingHistory = false
    private var historyImport: Task<Void,Never>?
    private var visitTask: Task<Void,Never>?
    @Published private(set) var pagingChat: UUID?
    private var pagingDeadline = Date.distantPast
    private var pagingActive = false
    private var lastVisit = Date.distantPast
    private var lastPage: WorkPageMark?
    private var replyOutcomes = [String:DesktopReplyHistory]()
    private var activeBaseline: (key: FieldID, chat: ChatBaseline)?
    private var baselineAttempts = 0
    private var baselineRevision = -1
    private var baselineIssue: (key: FieldID, status: DesktopReplyStatus)?
    private var watches = [String:DesktopReplyWatch]()
    // ChatGPT and Claude can finish in an open background window. Preserve each
    // submitted prompt independently of the editor that currently has focus.
    private var windowWatches = [UUID:DesktopReplyWatch]()
    private var windowReads = [UUID:Date]()
    private var latestDesktopPrompt: UUID?
    private var latestLayout: [String]?
    private var replyEpoch = UUID()
    private var removedReplyParents = Set<UUID>()
    private var readingReply = false
    private var readingWindowReply = false
    private var lastReplyRead = Date.distantPast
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
    private var checkpointAt = Date.distantPast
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
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "46"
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
                if mode == .finished { policy.replyScope = .off }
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
    var reviewGroups: [WritingRecord.ReviewGroup] {
        if let groupCache { return groupCache }
        let groups = WritingRecord.reviewGroups(reviewRecords)
        groupCache = groups
        return groups
    }
    var transcripts: [WritingRecord.Transcript] { WritingRecord.transcripts(reviewRecords) }
    var exportRecords: [WritingRecord] { WritingRecord.group(entries,excluding:excluded) }
    func isIncluded(_ entry: Entry) -> Bool {
        !excluded.contains(entry.id) && !(entry.replyTo.map(excluded.contains) ?? false) &&
            !(entry.history.map { excluded.contains($0.before) } ?? false)
    }
    var included: [Entry] { entries.filter(isIncluded) }
    var live: Bool { mode == .live && !interrupted }
    var activeProject: Bool { project != nil && mode != .finished }
    var setupMissing: Bool {
        if policy.needsAccess && !access { return repairSetup || activeProject || policy.tools.isEmpty }
        return policy.needsScreen && (!screens || docsCheck != .ready)
    }
    var mayStart: Bool { store != nil && policy.canStart && (access || !policy.needsAccess || !policy.tools.isEmpty) && !interrupted && !setupMissing && !restarting && !refreshingAccess }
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
    var canExport: Bool { audio == nil && project != nil && (live || !included.isEmpty) }
    var canTranscribe: Bool {
        live && !diagnosticMode && !configuring && project?.policy.manualAudio == true && audio == nil
    }
    func startAudio(_ mode: AudioMode, consent: Bool) {
        guard canTranscribe, consent, let projectID = project?.id else { return }
        let session = AudioSession(mode)
        audio = session
        audioStatus = nil
        audioPreview = nil
        showingAudioSetup = false
        session.changed = { [weak self, weak session] status in
            guard let self, let session, audio === session else { return }
            if audioStatus != status { audioStatus = status }
        }
        session.preview = { [weak self, weak session] text in
            guard let self, let session, audio === session else { return }
            audioPreview = text
        }
        session.store = { [weak self, weak session] entry in
            guard let self, let session, audio === session, live, project?.id == projectID,
                  entry.method == .speech, entry.audio?.session == session.id else { return false }
            return save(entry,delayed:true) != nil
        }
        session.ended = { [weak self, weak session] message in
            guard let self, let session, audio === session else { return }
            audio = nil
            audioStatus = message
            audioPreview = nil
        }
        if !simulated { session.start() }
    }
    private func stopAudio() {
        showingAudioSetup = false
        audio?.cancel()
    }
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
        if policy.collectReplies { names.append("Agent replies") }
        if policy.manualAudio == true { names.append("Manual transcripts") }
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
        policy.normalizeReplies()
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
        if mode == .finished { policy.replyScope = .off }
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
        policy.normalizeReplies()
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
        if new { entries.removeAll(); excluded.removeAll(); audioStatus = nil; historyNote = nil }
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
        clearDesktopReads()
        lastDesktopNote = nil
        removedReplyParents.removeAll()
        let now = Date()
        if !diagnosticMode && policy.readChatGPT && (!simulated || fixturePath != nil) {
            codexHooks = try? CodexHookInbox(base:fixturePath ?? Vault.base,now:now)
            codexHookNote = codexHooks == nil ? "Codex hooks: inbox unavailable" : "Codex hooks: waiting for a local turn"
        } else { codexHookNote = nil }
        tails = Tool.allCases.filter(policy.tools.contains).map { tool in
            HistoryTail(tool, at: fixturePath?.appendingPathComponent(tool.folder + ".jsonl"), now: now)
        }
        if !diagnosticMode && (policy.useEvents || (policy.collectReplies && (policy.chats || policy.tools.contains(.codex)))) {
            let dir = (fixturePath ?? Tool.codex.path.deletingLastPathComponent()).appendingPathComponent("sessions",isDirectory:true)
            sessions.append(SessionFiles(.codex,root:dir,policy:policy,now:now))
        }
        if !diagnosticMode && policy.collectReplies && (policy.claudeDesktop || policy.tools.contains(.claude)) {
            let dir = (fixturePath ?? Tool.claude.path.deletingLastPathComponent()).appendingPathComponent("projects",isDirectory:true)
            sessions.append(SessionFiles(.claude,root:dir,policy:policy,now:now))
        }
        status = policy.needsAccess ? "Waiting for a writing app" :
            policy.tools.isEmpty ? "Ready for a manual transcript" :
            policy.collectReplies ? "Listening for new prompts and replies" : "Listening for new prompts"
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
        stopAudio()
        timer?.invalidate(); timer = nil
        flush()
        codexHooks?.close(); codexHooks = nil
        codexHookNote = nil
        cancelPendingChecks()
        clearDesktopReads()
        tails.removeAll(); sessions.removeAll(); pairs.clear(); historyMatches = HistoryMatches(); connected.removeAll()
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
    private func receive(_ item: StreamMessage) {
        var entry = item.entry
        guard !diagnosticMode, policy.collectReplies else {
            if !entry.method.isReply { save(entry) }
            return
        }
        if entry.method.isReply {
            guard let link = item.link else { return }
            guard let id = link.saved else { historyMatches.waitForHistory(entry,link:link); return }
            entry.replyTo = id
            save(entry,delayed:true)
            return
        }
        switch historyMatches.match(item) {
        case .wait: break
        case .reuse(let id): item.link?.saved = id
        case .save:
            let id = save(entry,delayed:true)
            item.link?.saved = id
        case .confirm(let link, let answer):
            guard let id = save(entry,delayed:true) else { return }
            link.saved = id
            if var reply = answer {
                reply.replyTo = id
                save(reply,delayed:true)
            }
        }
    }

    func pollHistories(drain: Bool = false) {
        guard live else { return }
        lastPoll = Date()
        historyMatches.expire(at:lastPoll)
        var active = Set<Tool>()
        for i in tails.indices {
            let changes = tails[i].messages(policy:policy,drain:drain)
            if tails[i].available && !tails[i].warning { active.insert(tails[i].tool) }
            for item in changes { receive(item); if !live { return } }
        }
        for i in sessions.indices {
            let items = sessions[i].poll(allowTerminal:policy.tools.contains(.codex) && !active.contains(.codex),drain:drain)
            for item in items { receive(item); if !live { return } }
        }
        pollCodexHooks()
        active.formUnion(sessions.compactMap(\.confirmedCLI))
        if connected != active { connected = active }
    }

    private func pollCodexHooks() {
        guard live, policy.readChatGPT, var inbox = codexHooks else { return }
        inbox.refresh()
        codexHooks = inbox
        for (path,completion) in inbox.completions() {
            guard let id = completion.parent(in:entries,since:inbox.since) else {
                codexHookNote = "Codex hooks: completed reply received; waiting for matching prompt"
                continue
            }
            let reply = Entry(id:UUID(),source:Policy.chatName,method:.response,startedAt:completion.at,
                              updatedAt:completion.at,fragments:[completion.text],replyTo:id)
            let saved = save(reply,delayed:true)
            try? FileManager.default.removeItem(at:path)
            if saved != nil || entries.contains(where:{ $0.replyTo == id && $0.method == .response }) {
                codexHookNote = "Codex hooks: completed reply received"
            }
            if !live { return }
        }
        if inbox.pending() && codexHookNote == "Codex hooks: waiting for a local turn" {
            codexHookNote = "Codex hooks: prompt received; awaiting completion"
        }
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
        // Long writing runs deserve a checkpoint even without a pause.
        // The draft ID is stable, so a correction replaces the checkpoint.
        if dirty, let last = field?.last,
           now.timeIntervalSince(last) >= 0.85 ||
            (!diagnosticMode && now.timeIntervalSince(max(field?.start ?? last,checkpointAt)) >= 3) {
            persistField()
        }
        pollWindowReplies(at:now)
        pollOpenChat(at:now)
        guard live, policy.needsAccess, !reading else { return }
        guard access else { if field != nil || document != nil { changeFocus() }; setStatus(policy.tools.isEmpty ? "Waiting for Accessibility" : policy.collectReplies ? "CLI prompts and replies" : "CLI prompts only"); return }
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
                self.checkDesktopReply()
                // The editor may still be getting focus on activation. Give
                // it one early recheck before the next regular poll.
                if trigger == .activation, case .unavailable = r {
                    self.requestComposerRead(.retry)
                }
            }
        }
    }
    private func replySource(_ key: FieldID) -> String? {
        guard live, !diagnosticMode, access, policy.collectReplies, key.composer != nil else { return nil }
        if key.context == Policy.codexID && policy.readChatGPT { return Policy.chatName }
        if key.context == Policy.claudeID && policy.claudeDesktop { return "Claude" }
        return nil
    }
    private func noteReply(_ status: DesktopReplyStatus, source: String, newTurn: Bool = false) {
        guard live, !diagnosticMode, policy.collectReplies, let vault else { return }
        let name = source == Policy.chatName ? "ChatGPT" : "Claude"
        let note = name + " · " + status.label
        guard newTurn || note != lastDesktopNote else { return }
        lastDesktopNote = note
        let project = vault.directory.deletingLastPathComponent()
        let recent = project.appendingPathComponent("Recent\(name)Replies.json")
        var history = replyOutcomes[name] ?? DesktopReplyHistory.read(recent)
        history.record(status,newTurn:newTurn)
        replyOutcomes[name] = history
        func write<T: Encodable>(_ value: T, at path: URL) {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to:path,options:.atomic)
            try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
        }
        write(history,at:recent)
        write(status,at:project.appendingPathComponent("Last\(name)Reply.json"))
    }
    private func clearDesktopReads() {
        visitTask?.cancel()
        visitTask = nil
        pagingChat = nil
        pagingActive = false
        lastVisit = .distantPast
        lastPage = nil
        historyImport?.cancel()
        historyImport = nil
        if importingHistory { historyNote = "Import canceled" }
        importingHistory = false
        activeBaseline = nil
        baselineIssue = nil
        baselineAttempts = 0
        baselineRevision = -1
        watches.removeAll()
        windowWatches.removeAll()
        windowReads.removeAll()
        readingWindowReply = false
        latestDesktopPrompt = nil
        latestLayout = nil
        replyEpoch = UUID()
        replyOutcomes.removeAll()
        lastReplyRead = .distantPast
    }
    private func prepareReply(_ reason: EditSummary.End, interrupted: Bool) {
        defer { activeBaseline = nil; baselineIssue = nil; baselineAttempts = 0; baselineRevision = -1 }
        guard let key = fieldID, let draft = field, let source = replySource(key),
              source == draft.source else { return }
        // A renderer can briefly remove the empty editor while it finishes
        // a response. Discard provisional text and require a fresh stable
        // match in the same chat. A gap must never turn a draft into a send.
        let pendingHere = windowWatches.values.filter { $0.key == key }
        if reason == .focus || (reason == .gap && draft.old.value.isEmpty) {
            for pending in pendingHere { windowWatches[pending.prompt.id]?.suspend() }
        }
        let emptyGap = reason == .gap && !interrupted && draft.old.value.isEmpty &&
            draft.revisions == 0 && !draft.blocked && watches[source]?.key == key
        if reason == .focus || emptyGap {
            if let status = watches[source]?.status, emptyGap || [.waiting,.streaming,.checking,.noAnswer].contains(status) {
                noteReply(emptyGap ? .notFocused : .left,source:source)
            }
            watches[source]?.suspend()
            return
        }
        if watches[source] != nil && (reason == .change || reason == .gap) {
            noteReply(.changed,source:source)
        }
        watches[source] = nil
        guard reason == .cleared, !interrupted,
              let saved = entries.first(where:{ $0.id == draft.id }), saved.method == .field,
              !excluded.contains(saved.id) else { return }
        if source == Policy.chatName {
            latestDesktopPrompt = saved.id
            latestLayout = nil
        }
        guard let entry = saved.canHaveReply ? saved : draft.candidateForVisibleMatch(saved) else {
            noteReply(.partialPrompt,source:source,newTurn:true)
            return
        }
        let problem = baselineIssue.flatMap { $0.key == key ? $0.status : nil }
        var base = activeBaseline.flatMap { $0.key == key ? $0.chat : nil }
        if source == Policy.chatName, let window = key.composer?.window,
           base == nil || (base?.tail.isEmpty == true && base?.rendered == nil),
           ![.unsafePage,.rejected,.ambiguous].contains(problem) {
            // A new chat often has no transcript until the first send.
            // A verified composer clear can start a watch, but a completed
            // answer alone can never satisfy this kind of watch.
            base = ChatBaseline(page:window,route:base?.route,tail:[],windowOnly:true,workColumn:true)
        }
        guard let base, var watch = DesktopReplyWatch(key:key,before:base,prompt:entry,at:Date()) else {
            noteReply(problem ?? .noBaseline,source:source,newTurn:true)
            return
        }
        if base.followsWindow {
            // A witnessed generation plus a distinctive, previously unseen
            // sent prompt can be rechecked after a background completion.
            if base.workColumn {
                let words = entry.text.split(whereSeparator:\.isWhitespace)
                func matchesPrompt(_ other: Entry) -> Bool {
                    other.id != entry.id && !other.method.isReply && !other.method.isEarlier && other.source == entry.source &&
                        other.text.split(whereSeparator:\.isWhitespace) == words
                }
                watch.distinctPrompt = !entries.contains(where:matchesPrompt)
                for (id,older) in windowWatches where matchesPrompt(older.prompt) {
                    watch.distinctPrompt = false
                    if let a = older.key.composer, let b = key.composer, CFEqual(a.window,b.window),
                       older.readBaseline.route == nil || base.route == nil || older.readBaseline.route == base.route {
                        // A repeated prompt in the same window could otherwise
                        // claim the same answer twice. Keep the earlier draft.
                        windowWatches[id] = nil
                        windowReads[id] = nil
                    } else { windowWatches[id]?.distinctPrompt = false }
                }
            }
            windowWatches[entry.id] = watch
            windowReads[entry.id] = .distantPast
        } else { watches[source] = watch }
        lastReplyRead = .distantPast
        noteReply(base.windowOnly ? .awaitingEcho : saved.canHaveReply ? .waiting : .verifyingPrompt,source:source,newTurn:true)
    }
    // An editor can mount before its conversation. Give the pane more
    // chances on actual changes to the draft. No continuous scans at idle.
    func needsDesktopBaseline(_ key: FieldID, draft: FieldDraft) -> Bool {
        guard let base = activeBaseline, base.key == key else {
            if key.context == Policy.codexID && baselineIssue?.key == key {
                if baselineAttempts >= 2 && draft.revisions == baselineRevision { return false }
            }
            if draft.entry == nil, windowWatches.values.contains(where:{ $0.key == key }) { return false }
            return watches[draft.source] == nil || draft.entry != nil
        }
        return key.context == Policy.codexID && base.chat.rendered == nil &&
            (!base.chat.workColumn || base.chat.tail.isEmpty) &&
            baselineAttempts < 5 && draft.revisions > baselineRevision && draft.entry != nil
    }
    private func checkDesktopReply() {
        // Launch the very first check at send time, even if an older draft's
        // baseline is still in flight. Subsequent checks have their own clock.
        pollWindowReplies(at:Date())
        guard !readingReply else { return }
        let now = Date()
        // New sends need their pre-send baseline. Between edits, check the
        // outstanding window-backed turns even if another application has focus.
        if !missedField, let key = fieldID, let field, !field.blocked,
           let source = replySource(key), field.source == source {
            if var watch = watches[source] {
                if !watch.active(at:now) || !watch.resume(in:key) {
                    watches[source] = nil
                    noteReply(watch.active(at:now) ? .changed : .expired,source:source)
                } else { watches[source] = watch }
            }
            let needBase = needsDesktopBaseline(key,draft:field)
            let watch = needBase ? nil : watches[source]
            let firstRead = needBase && baselineAttempts == 0
            if (needBase || watch != nil), firstRead ||
                now.timeIntervalSince(lastReplyRead) >= (needBase ? 0.3 : 0.75),
               (field.entry != nil || watch != nil || !windowWatches.values.contains(where:{ $0.key == key })) {
                if needBase { baselineRevision = field.revisions; baselineAttempts += 1 }
                readDesktop(key,watch:watch,at:now)
                return
            }
        }
    }

    // Don't wait for a foreground field read. It can block for seconds in an
    // unrelated app, including exactly when a background response finishes.
    private func pollWindowReplies(at now: Date) {
        guard live, access, policy.collectReplies, !readingWindowReply, !windowWatches.isEmpty else { return }
        for (id,pending) in windowWatches where !pending.active(at:now) || excluded.contains(id) || replySource(pending.key) == nil {
            windowWatches[id] = nil
            windowReads[id] = nil
        }
        // Round-robin rather than dropping old watches on a tab switch.
        // Each read stays rooted in the original application's own window.
        let ordered = windowWatches.keys.sorted {
            (windowReads[$0] ?? .distantPast) < (windowReads[$1] ?? .distantPast)
        }
        for id in ordered {
            guard var watch = windowWatches[id] else { continue }
            let away = [.left,.disconnected,.notFocused,.noPrompt,.noColumn].contains(watch.status)
            guard now.timeIntervalSince(windowReads[id] ?? .distantPast) >= (away ? 2.0 : 0.65) else { continue }
            if !watch.before.workColumn, let key = fieldID, key.context == watch.key.context, key != watch.key,
               watch.key.matchesReturningEditor(key,allowRedraw:true),
               watch.resume(in:key) { windowWatches[id] = watch }
            windowReads[id] = now
            readDesktop(watch.key,watch:watch,at:now)
            return
        }
    }
    private func readDesktop(_ key: FieldID, watch: DesktopReplyWatch?, at now: Date) {
        let background = watch?.before.followsWindow == true
        if background { readingWindowReply = true }
        else { lastReplyRead = now; readingReply = true }
        let returning = watch?.before.workColumn == true && !missedField ? fieldID : nil
        let session = epoch, interval = replyEpoch, version = field?.id
        DispatchQueue.global(qos:.utility).async {
            let sample = DesktopChatReader.read(key,before:watch?.readBaseline,prompt:watch?.prompt.text,
                                                sawStop:watch?.sawStop == true,returning:returning)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if background, let watch {
                    guard self.replyEpoch == interval else { return }
                    self.readingWindowReply = false
                    self.acceptPendingReply(sample,key:key,expected:watch.prompt.id,now:Date())
                } else {
                    self.readingReply = false
                    guard self.epoch == session, self.field?.id == version else { return }
                    self.acceptDesktopSample(sample,key:key,expected:watch?.prompt.id,now:Date())
                }
            }
        }
    }

    // Same entry point for the asynchronous AX reader and synthetic test trees.
    func acceptDesktopSample(_ sample: DesktopReplySample, key: FieldID, expected: UUID?, now: Date) {
        guard !missedField, fieldID == key, let source = replySource(key),
              let field, !field.blocked, field.source == source else { return }
        guard let expected else {
            if let base = sample.baseline {
                if let old = activeBaseline, old.key == key, !old.chat.matches(base.page,route:base.route) {
                    activeBaseline = nil
                    baselineIssue = (key,.changed)
                    return
                }
                activeBaseline = (key,base)
                baselineIssue = nil
            } else {
                if [.changed,.unsafePage,.rejected,.ambiguous].contains(sample.status) { activeBaseline = nil }
                baselineIssue = (key,sample.status)
            }
            return
        }
        acceptPendingReply(sample,key:key,expected:expected,now:now)
    }
    func acceptPendingReply(_ sample: DesktopReplySample, key: FieldID, expected: UUID, now: Date) {
        guard let source = replySource(key), var watch = windowWatches[expected] ?? watches[source],
              watch.prompt.id == expected, watch.key == key, !excluded.contains(expected),
              !removedReplyParents.contains(expected) else { return }
        // Older pending reads can continue in the background. They must
        // not overwrite the latest prompt's structural diagnostic.
        let current = source != Policy.chatName || latestDesktopPrompt == nil || latestDesktopPrompt == expected
        if current, source == Policy.chatName, let layout = sample.layout, layout != latestLayout, let vault {
            let url = vault.directory.deletingLastPathComponent().appendingPathComponent("ChatGPTReplyLayout.json")
            if let data = try? JSONEncoder().encode(layout) {
                if (try? data.write(to:url,options:.atomic)) != nil { latestLayout = layout }
                try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
            }
        }
        let previousPreview = watch.preview, previousStatus = watch.status
        if let reply = watch.observe(sample,at:now) {
            if watch.before.followsWindow {
                windowWatches[expected] = nil
                windowReads[expected] = nil
            } else { watches[source] = nil }
            if watch.prompt.edit?.verifiedInsertion == true {
                // Confirm the same stored insertion after two complete reads.
                // Never recreate deleted, replaced or excluded observations.
                let id = watch.prompt.id
                let recorded = watch.prompt.edit?.visibleInitial == true ?
                    String(watch.prompt.text.dropFirst()) : watch.prompt.text
                guard !excluded.contains(id), !removedReplyParents.contains(id),
                      let existing = entries.first(where:{ $0.id == id }), existing.method == .field,
                      existing.edit?.basis == .insertion, !existing.canHaveReply,
                      existing.text == recorded, existing.edit?.end == .cleared,
                      existing.edit?.interruption == nil, existing.fragments.count == 1,
                      !entries.contains(where:{ $0.replyTo == id }),
                      save(watch.prompt) == id else { noteReply(.unsaved,source:source); return }
            }
            guard save(reply) != nil else { noteReply(.unsaved,source:source); return }
            noteReply(.saved,source:source)
            if policy.readEarlierChatGPT, source == Policy.chatName, !simulated,
               let link = watch.readBaseline.transcript {
                let anchor = RecordedChat(prompt:watch.prompt,answer:reply)
                let interval = replyEpoch, route = watch.readBaseline.route
                DispatchQueue.global(qos:.utility).async {
                    let turns = WorkConversation.earlier(key:key,anchor:link,prompt:anchor.prompt.text,route:route)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.replyEpoch == interval, self.live, self.access,
                              self.policy.readEarlierChatGPT else { return }
                        let n = self.acceptHistory(ChatHistoryBatch(anchor:anchor,turns:turns,via:.desktop))
                        if n > 0 { self.historyNote = "\(n) earlier messages added for review" }
                        else if self.historyNote == nil { self.historyNote = "No new earlier messages available on desktop" }
                    }
                }
            }
        } else {
            if watch.before.followsWindow {
                if watch.status == .expired {
                    windowWatches[expected] = nil
                    windowReads[expected] = nil
                } else { windowWatches[expected] = watch }
            } else { watches[source] = [.changed,.expired].contains(watch.status) ? nil : watch }
            if previousPreview != watch.preview || previousStatus != watch.status { objectWillChange.send() }
            if current { noteReply(watch.status,source:source) }
        }
    }

    func pendingChatPreview(_ id: UUID) -> String? {
        guard live, policy.readChatGPT, !excluded.contains(id), !removedReplyParents.contains(id) else { return nil }
        return windowWatches[id]?.preview
    }

    func requestOlderPages(_ chat: UUID) {
        guard live, !diagnosticMode, policy.readEarlierChatGPT, access, !importingHistory, !pagingActive else { return }
        let eligible = RecordedChat.pairs(entries,excluding:excluded.union(removedReplyParents))
        guard eligible.contains(where:{ $0.prompt.conversationId == chat && $0.answer != nil }) else {
            historyNote = "A selected prompt and reply are needed to verify the chat before scrolling."
            return
        }
        visitTask?.cancel()
        visitTask = nil
        pagingChat = chat
        pagingDeadline = Date().addingTimeInterval(45)
        historyNote = "Return to the selected ChatGPT chat within 45 seconds. Write will scroll it up. Switch apps to stop."
    }
    func cancelOlderPages() {
        guard pagingChat != nil else { return }
        pagingChat = nil
        pagingActive = false
        visitTask?.cancel()
        visitTask = nil
        historyNote = "Page scan canceled."
    }

    // This trigger is independent of editing, submission and reply completion.
    // It also runs when focus remains on a sidebar button after navigation.
    private func pollOpenChat(at now: Date) {
        guard live, !diagnosticMode, access, policy.readEarlierChatGPT, !importingHistory,
              visitTask == nil, now.timeIntervalSince(lastVisit) >= 1.6 else { return }
        lastVisit = now
        if pagingChat != nil, now >= pagingDeadline { cancelOlderPages() }
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == Policy.codexID else {
            // Keep a recent overlap while the participant is looking at
            // Review. A new read must still verify the page and exchange.
            if let mark = lastPage, now.timeIntervalSince(mark.at) > 120 { lastPage = nil }
            return
        }
        let blocked = excluded.union(windowWatches.keys).union(removedReplyParents)
        let requested = pagingChat
        let pairs = RecordedChat.pairs(entries,excluding:blocked,allowMissing:requested == nil).filter {
            requested == nil || $0.prompt.conversationId == requested
        }
        guard !pairs.isEmpty else { cancelOlderPages(); return }
        let pid = front.processIdentifier, interval = replyEpoch, prior = lastPage
        let editor = fieldID?.context == Policy.codexID && !missedField ? fieldID : nil
        if requested != nil {
            pagingActive = true
            historyNote = "Checking older pages in the selected chat…"
        }
        visitTask = Task.detached(priority:.utility) { [weak self] in
            let result: WorkVisit
            if requested != nil {
                result = await WorkConversation.olderPages(pid:pid,pairs:pairs,previous:prior)
            } else {
                result = WorkConversation.openHistory(pid:pid,editor:editor,pairs:pairs,previous:prior)
            }
            guard !Task.isCancelled else { return }
            await self?.finishVisit(result,interval:interval)
        }
    }

    private func finishVisit(_ result: WorkVisit, interval: UUID) {
        guard replyEpoch == interval, !Task.isCancelled else { return }
        visitTask = nil
        let requested = pagingChat != nil
        pagingChat = nil
        pagingActive = false
        guard live, !diagnosticMode, access, policy.readEarlierChatGPT, !importingHistory else { return }
        if result.outcome != .unavailable { lastPage = result.mark }
        guard result.outcome != .unchanged && result.outcome != .unavailable else {
            if requested { historyNote = result.notice ?? "Couldn't verify the selected chat for scrolling." }
            return
        }
        let n = result.batch.map { acceptHistory($0) } ?? 0
        switch result.outcome {
        case .matched:
            historyNote = "Last scan · \(result.speakers) prompts in view · \(result.completed) replies · \(result.linked) turns linked · \(n) added" +
                (result.limited ? " · partial scan" : "")
        case .unmatched: historyNote = "No unique recorded exchange matched this chat"
        case .empty: historyNote = "No completed turns available in the open chat"
        default: break
        }
        if let note = result.notice { historyNote = "\(n) added. " + note }
        // Content-free evidence for distinguishing a missing trigger, an
        // unreadable pane and a deduplicated match on the actual machine.
        if let vault, let data = try? JSONEncoder().encode([
            "result":result.outcome.rawValue,"users":String(result.speakers),"complete":String(result.completed),
            "linked":String(result.linked),"generating":String(result.generating),
            "limited":String(result.limited),"added":String(n)]) {
            let path = vault.directory.deletingLastPathComponent().appendingPathComponent("LastChatHistoryScan.json")
            try? data.write(to:path,options:.atomic)
            try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
        }
    }

    // Only a verified, still-selected pair in this project can anchor older
    // messages. Persist the exclusion before any new text can reach the vault.
    @discardableResult
    func acceptHistory(_ batch: ChatHistoryBatch, now: Date = Date()) -> Int {
        guard live, !diagnosticMode, policy.readEarlierChatGPT, let project, let vault,
              batch.via != .desktop || access else { return 0 }
        let blocked = batch.via == .desktop ? excluded.union(windowWatches.keys).union(removedReplyParents) : excluded
        let plan = ChatHistoryPlan(batch,project:project,entries:entries,excluding:blocked,now:now)
        guard !plan.revised.isEmpty || !plan.added.isEmpty else { return 0 }
        let additions = plan.added.filter(\.valid)
        guard additions.count == plan.added.count, plan.revised.allSatisfy(\.valid) else { return 0 }
        let recovered = plan.revised.compactMap { $0.recoveredUpdates?.id }
        if !additions.isEmpty || !recovered.isEmpty {
            excluded.formUnion(additions.map(\.id))
            excluded.formUnion(recovered)
            guard saveState() else { return 0 }
        }
        do {
            var changed = [UUID:Entry]()
            for row in plan.revised { try vault.put(row); changed[row.id] = row }
            for row in additions {
                try vault.put(row)
                if let parent = row.replyTo {
                    windowWatches[parent] = nil
                    windowReads[parent] = nil
                }
            }
            entries = entries.map { changed[$0.id] ?? $0 } + additions
            return additions.count + recovered.count
        } catch { diskError(); return 0 }
    }

    func chooseChatExport() {
        guard policy.readEarlierChatGPT, live, !diagnosticMode, !importingHistory, pagingChat == nil else { return }
        let pairs = RecordedChat.pairs(entries,excluding:excluded,allowMissing:true)
        guard !pairs.isEmpty else {
            historyNote = "Select a recorded ChatGPT exchange or a distinctive submitted prompt first."
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip,.json]
        panel.allowsMultipleSelection = true
        panel.prompt = "Read earlier messages"
        panel.message = "Choose a ChatGPT export ZIP or conversations JSON files. Only conversations matching a selected exchange are added. Review them before including them in your project export."
        guard panel.runModal() == .OK, live, policy.readEarlierChatGPT else { return }
        let files = panel.urls, interval = replyEpoch
        importingHistory = true
        historyNote = "Looking for recorded exchanges in the local export…"
        historyImport = Task.detached(priority:.userInitiated) { [weak self] in
            let result = Result { try ChatGPTArchive.read(files,pairs:pairs,canceled:{ Task.isCancelled }) }
            guard !Task.isCancelled else { return }
            await self?.finishHistoryImport(result,interval:interval)
        }
    }

    private func finishHistoryImport(_ result: Result<[ChatHistoryBatch],Error>, interval: UUID) {
        guard interval == replyEpoch else { return }
        importingHistory = false
        historyImport = nil
        guard live, policy.readEarlierChatGPT else { return }
        switch result {
        case .success(let batches):
            let added = batches.reduce(0) { $0 + acceptHistory($1) }
            historyNote = batches.isEmpty ? "No unique matching ChatGPT exchanges found." :
                "\(batches.count) matched chats · \(added) earlier messages added for review"
        case .failure(let error):
            historyNote = error as? ChatGPTArchive.Issue == .size ? "Export too large. Try individual conversations JSON files." :
                "Couldn’t read that export. Choose the original ZIP or conversations JSON files."
        }
    }

    func pendingChatStatus(_ id: UUID) -> String? {
        guard live, policy.readChatGPT, let watch = windowWatches[id] ?? watches[Policy.chatName],
              watch.prompt.id == id, !excluded.contains(id) else { return nil }
        if watch.before.workColumn && [.left,.disconnected,.notFocused].contains(watch.status) {
            return "Waiting for this chat to reopen"
        }
        return watch.status.label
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
            let verifiable = fieldID?.composer != nil && field?.basis.wholeComposer == true &&
                field?.blocked == false && field?.entry != nil
            let limit = verifiable ? 2.0 : 1.2
            if composerRetry != nil || fieldID?.pid != pid || now.timeIntervalSince(fieldSeen) > limit { finishField(.gap) }
            else { missedField = true }
            setStatus(reason)
        case let .field(key, source, snap, activityRecent):
            finishDocument()
            trace?.beginField()
            let newField = fieldID != key || field?.source != source
            // Both the editor value and its real selection can move before
            // macOS updates its coarse activity age. Count this once, only
            // on the identical focused editor and an exact caret-bound edit.
            let notified = !newField && !missedField && composerRetry == nil &&
                composerObserver.consumePair(for:key,since:fieldSeen,at:now) &&
                (0...1.55).contains(snap.activityAge ?? .infinity) &&
                field?.matchesNotifiedEdit(snap) == true
            let recent = activityRecent || notified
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
            if missedField && now.timeIntervalSince(fieldSeen) > 1.2 {
                // An editor can briefly stop exposing an editable role while
                // the user moves the caret. After a longer gap, only resume on
                // the same element, same window and an identical full value.
                let exactReturn = now.timeIntervalSince(fieldSeen) <= 2 && !newField &&
                    fieldID?.matchesReturningEditor(key,allowRedraw:false) == true &&
                    field?.basis.wholeComposer == true && field?.blocked == false &&
                    field?.matches(snap) == true
                if !exactReturn { finishField(.gap) }
            }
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
                        if draft.basis.wholeComposer {
                            // There was no observed clear. Keep the prior
                            // draft for review and never label it as sent.
                            finishField(.change)
                            guard live else { return }
                            fieldID = key
                            field = FieldDraft(pending.sample,source:source)
                        }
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
            if recent, Policy.tracksEdits(source),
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
                   Policy.tracksEdits(source),
                   now.timeIntervalSince(fieldSeen) <= 1.2, oldKey.sameComposer(as:key) {
                    let anchored = key.composer?.identifier?.isEmpty == false &&
                        key.composer?.bounds != nil && now.timeIntervalSince(fieldSeen) <= 0.4
                    if Policy.isDocumentEditor(source) {
                        // Native controls can be rebuilt when Pages reflows.
                        // Keep an exact value, or require one local edit to
                        // an already observed document in the same window.
                        continued = old.matches(snap) || (recent && !old.old.value.isEmpty &&
                            old.measuredChange(snap) != nil)
                    } else {
                        continued = old.canRebind(to:snap,recent:recent,allowFirst:anchored)
                    }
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
            if !simulated, live, Policy.tracksEdits(source) {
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
        checkpointAt = Date()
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
        prepareReply(reason,interrupted:cause != nil)
        if cause == nil, let key = fieldID, key.composer != nil,
           reason == .focus || (reason == .gap && key.context == Policy.codexID && policy.readChatGPT),
           let draft = field,
           draft.entry?.edit?.basis.wholeComposer == true, !excluded.contains(draft.id) {
            returnDrafts[draft.source] = (key,draft)
        }
        field = nil; fieldID = nil; missedField = false
    }

    private func diskError() {
        stopAudio()
        timer?.invalidate(); timer = nil
        epoch = UUID(); reading = false
        mode = .stopped
        codexHooks?.close(); codexHooks = nil
        codexHookNote = nil
        cancelPendingChecks()
        discardFrames()
        pendingEdit?.cancel(); pendingEdit = nil; composerObserver.stop()
        returnDrafts.removeAll()
        clearDesktopReads()
        field = nil; fieldID = nil; composerRetry = nil; document = nil; dirty = false; tails.removeAll(); sessions.removeAll(); pairs.clear(); historyMatches = HistoryMatches()
        if var saved = project {
            saved.mode = .stopped
            try? store?.write(saved)
        }
        status = "Recording stopped"
        error = "Couldn’t write to the local folder. Check storage and permissions."
    }
    @discardableResult
    private func save(_ candidate: Entry, delayed: Bool = false) -> UUID? {
        if diagnosticMode {
            if live && !candidate.method.isReply { trace?.output(candidate) }
            return nil
        }
        guard live, candidate.valid, let vault else { return nil }
        var entry = candidate
        if candidate.method.isReply {
            if candidate.method == .visibleResponse {
                guard (candidate.source == Policy.chatName && policy.readChatGPT) ||
                      (candidate.source == "Claude" && policy.claudeDesktop) else { return nil }
            }
            guard policy.collectReplies, let id = candidate.replyTo, !removedReplyParents.contains(id),
                  entries.contains(where:{ $0.id == id && $0.source == candidate.source && $0.canHaveReply }) else { return nil }
            if let seen = entries.first(where:{ $0.replyTo == id }) {
                // A direct session confirmation supersedes a visible estimate,
                // preserving the participant's review decision.
                guard seen.userAttached != true && seen.method == .visibleResponse && candidate.method == .response else { return nil }
                entry = Entry(id:seen.id,source:candidate.source,method:.response,startedAt:candidate.startedAt,
                              updatedAt:candidate.updatedAt,fragments:candidate.fragments,replyTo:id,
                              conversationId:seen.conversationId,progressMessages:seen.progressMessages,
                              recoveredUpdates:seen.recoveredUpdates)
            }
        }
        switch pairs.match(candidate) {
        case .store: break
        case .skip: return nil
        case let .confirm(id):
            // Promote the matching draft, retaining its ID and the user's
            // exclusion. A removed draft must never come back on confirmation.
            guard let original = entries.first(where:{ $0.id == id && $0.method == .field }) else { return nil }
            entry = Entry(id:id,source:candidate.source,method:candidate.method,startedAt:original.startedAt,
                          updatedAt:max(original.updatedAt,candidate.updatedAt),fragments:candidate.fragments,edit:original.edit)
        }
        do {
            // Commit exclusion first. A crash between the two writes must not
            // make an unreviewed call eligible for export after a relaunch.
            if entry.method == .speech {
                excluded.insert(entry.id)
                guard saveState() else { return nil }
            }
            try vault.put(entry)
            if entry.method == .response, let id = entry.replyTo {
                if watches[entry.source]?.prompt.id == id {
                    watches[entry.source] = nil
                    noteReply(.session,source:entry.source)
                }
                if windowWatches.removeValue(forKey:id) != nil {
                    windowReads[id] = nil
                    noteReply(.session,source:entry.source)
                }
            }
            if entry.method == .docs && !includeEstimates { excluded.insert(entry.id); _ = saveState() }
            if let i = entries.firstIndex(where: { $0.id == entry.id }) { entries.remove(at: i) }
            let index = delayed ? (entries.firstIndex { $0.updatedAt <= entry.updatedAt } ?? entries.endIndex) : 0
            entries.insert(entry, at:index)
            return entry.id
        } catch { diskError(); return nil }
    }
    func remove(_ id: UUID) {
        if diagnosticMode { trace?.remove(id); return }
        watches = watches.filter { $0.value.prompt.id != id }
        windowWatches[id] = nil
        windowReads[id] = nil
        guard let entry = entries.first(where: { $0.id == id }), let vault else { return }
        do {
            let children = entries.filter { $0.replyTo == id || $0.history?.before == id }.map(\.id)
            if entry.source == Policy.chatName, policy.readEarlierChatGPT || entry.conversationId != nil,
               var current = project, let store {
                var deleted = current.removedChatMessages ?? []
                for item in entries where item.id == id || item.replyTo == id || item.history?.before == id {
                    deleted.insert(ChatHistoryTurn.fingerprint(item.text,project:current.id))
                }
                current.removedChatMessages = deleted
                try store.write(current)
                project = current
            }
            for child in children { try vault.remove(child) }
            try vault.remove(id)
            if entry.method == .speech { audioPreview = nil }
            if let parent = entry.replyTo { removedReplyParents.insert(parent) }
            returnDrafts = returnDrafts.filter { $0.value.1.id != id }
            var removed = Set(children+[id])
            removed.formUnion(entries.filter { removed.contains($0.id) }.compactMap { $0.recoveredUpdates?.id })
            entries.removeAll { $0.id == id || $0.replyTo == id || $0.history?.before == id }
            if !excluded.isDisjoint(with:removed) { excluded.subtract(removed); _ = saveState() }
        } catch { diskError() }
    }
    // The save panel is optional in tests. A cancellation or a failed write leaves
    // the current project and recording intent intact, including any unexported drafts.
    @discardableResult
    func finishExport(to url: URL?) -> Bool {
        guard audio == nil, let url, let store, let vault, var final = project else { return false }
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
        clearDesktopReads()
        tails.removeAll(); sessions.removeAll(); pairs.clear(); historyMatches = HistoryMatches(); connected.removeAll()
        cancelPendingChecks()
        mode = .finished; project = final
        openAtLogin = false; configuring = false; reviewing = false
        status = "Project exported"; error = nil
        notice = "Saved \(selected.count) \(selected.count == 1 ? "record" : "records") to \(url.lastPathComponent)"
        loginWarning = removeLogin ? login.apply(false) : nil
        return true
    }
    func export() {
        guard let project, !simulated, audio == nil else { return }
        if live { flush(.export); guard live else { return } }
        let selected = exportRecords
        guard !selected.isEmpty else { error = "No entries selected for export."; return }
        let p = NSSavePanel()
        p.nameFieldStringValue = project.filename
        p.title = mode == .finished ? "Export again" : "Export and finish project"
        p.prompt = "Export"
        let estimates = selected.filter { $0.kind == .estimate }.count
        let replies = selected.filter { $0.kind == .response }.count
        var summary = estimates == 0 ? "" : " Includes \(estimates) Google Docs visual estimates."
        if replies > 0 { summary += " Includes \(replies) agent \(replies == 1 ? "reply" : "replies")." }
        let speech = selected.filter { $0.kind == .speech }.count
        if speech > 0 { summary += " Includes \(speech) transcript segments." }
        p.message = "Save selected records as local JSONL.\(summary)" + (mode == .finished ? "" : " Saving ends recording for this project.")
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

extension Recorder {
    func allowsReviewReply(_ prompt: Entry) -> Bool {
        live && !diagnosticMode && policy.readChatGPT && prompt.source == Policy.chatName &&
            prompt.method == .field && prompt.canHaveReply && !excluded.contains(prompt.id) &&
            !removedReplyParents.contains(prompt.id) &&
            !entries.contains { $0.replyTo == prompt.id }
    }

    // A deliberate action in the review window, never an automatic pasteboard read.
    // Validate the prompt again here because the project can change under a sheet.
    func attachReviewReply(_ text: String, to prompt: Entry) -> String? {
        guard allowsReviewReply(prompt), entries.contains(prompt) else {
            return "That prompt is no longer available for a reply. Check the recording and review settings."
        }
        let now = Date()
        var entry = Entry(id:UUID(), source:prompt.source, method:.visibleResponse, startedAt:now,
                          updatedAt:now, fragments:[text], replyTo:prompt.id)
        entry.userAttached = true
        guard entry.valid else {
            return "Check that the reply contains text, fits the size limit and has no sensitive values."
        }
        guard save(entry) != nil else { return "Write could not save this reply. The draft is still here." }
        if windowWatches.removeValue(forKey:prompt.id) != nil {
            windowReads[prompt.id] = nil
            noteReply(.attached,source:prompt.source)
        }
        if watches[prompt.source]?.prompt.id == prompt.id {
            watches[prompt.source] = nil
            noteReply(.attached,source:prompt.source)
        }
        return nil
    }
}
