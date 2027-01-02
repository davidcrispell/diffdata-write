import AppKit
import Combine
import CryptoKit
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
    var configURL: URL?
    var promptsOnly = false
    var error: String?

    init(_ args: [String] = []) {
        var iterator = args.makeIterator()
        while let item = iterator.next() {
            if ["--no-vision", "--prompts-only", "--no-prompts", "--app", "--site"].contains(item) { overrides = true }
            switch item {
            case "--config":
                guard let path = iterator.next(), !path.isEmpty, !path.hasPrefix("-"), configURL == nil else {
                    error = "Choose one setup file with --config."; return
                }
                foreground = true
                configURL = URL(fileURLWithPath:path)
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
        if configURL != nil && (record || overrides || diagnose || fixSources || permissionSetup) {
            error = "Use --config on its own to review the setup."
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
    @Published private(set) var setupFile: SetupFile?
    @Published var setupMessage: String?
    @Published var approvedSetup = false
    @Published var audioPreparation: AudioMode = .meet
    @Published private(set) var setupAccess = SetupAccess()
    @Published private(set) var permissionQueue = [SetupAccess.Kind]()
    private var promptedAudio = Set<SetupAccess.Kind>()
    private var expiryTimer: Timer?
    private let bundledWhisper = LocalSpeech.whisper != nil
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
    @Published var showingSharedSetup = false
    @Published private(set) var shared: SharedSession?
    @Published private(set) var sharedStatus: String?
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
    // Provider thread IDs stay in memory. A saved conversation gets a fresh
    // local ID scoped to the CLI and this uninterrupted recording interval.
    private var cliChats = [Tool:[UUID:UUID]]()
    @Published private(set) var claudeChatStatus: String?
    @Published private(set) var claudePreview: String?
    @Published private var sessionPreviews = [UUID:String]()
    private var claudeTask: Task<Void, Never>?
    private var claudeLocalChats = [String:UUID]()
    private var claudePositions = [String:[Int:UUID]]()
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
    private(set) var latestDesktopPrompt: UUID?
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
    // Only whole drafts can survive a brief app switch. Agent drafts stay
    // in memory until a clear. Never infer edits made out of focus.
    private var returnDrafts = [String:(FieldID,FieldDraft)]()
    private func finalPromptOnly(_ key: FieldID) -> Bool {
        !diagnosticMode && store != nil && (key.context == Policy.codexID || key.context == Policy.claudeID)
    }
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
        var sharedID: UUID?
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
    @Published private(set) var requesting = false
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
    // Two local builds can share a version but have different ad hoc signatures.
    // A request by the other executable must not suppress this one's first prompt.
    private static let permissionIdentity: String = {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf:url,options:.mappedIfSafe) else { return UUID().uuidString }
        return SHA256.hash(data:data).prefix(16).map { String(format:"%02x",$0) }.joined()
    }()
    private static func requestKey(_ step: PermissionPlan.Step) -> String {
        step.requestKey(identity:permissionIdentity)
    }
    private var autoStart: Bool
    private let simulated: Bool
    private let fixturePath: URL?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var activationObserver: (NotificationCenter, NSObjectProtocol)?

    // A disposable live test can isolate its project without substituting
    // fixtures for the client-managed input paths.
    init(options: Options, base: URL? = nil, simulated: Bool = false, projectRoot: URL? = nil) {
        self.simulated = simulated
        self.fixturePath = base
        self.login = LoginItem(simulated: simulated)
        self.diagnosticMode = options.diagnose
        self.autoStart = !options.diagnose && options.record && options.error == nil
        self.policy = options.diagnose ? TestSource.codex.policy : options.policy
        self.error = options.error
        do {
            let root = projectRoot ?? base ?? Vault.base
            let store = try ProjectStore(root: options.diagnose ? CaptureTest.folder(root) : root)
            let expired: Set<UUID> = options.diagnose ? [] : try store.expireFocus()
            if !options.diagnose, var saved = try store.load() {
                if !expired.isDisjoint(with:saved.excluded) {
                    saved.excluded.subtract(expired)
                    try store.write(saved)
                }
                let vault = try store.vault(for: saved)
                entries = try vault.all()
                excluded = saved.excluded
                self.vault = vault
                project = saved
                policy = saved.policy
                setupFile = saved.setupFile
                audioPreparation = saved.audioPreparation.flatMap(AudioMode.init(rawValue:)) ?? .meet
                includeEstimates = saved.includeEstimates
                openAtLogin = saved.openAtLogin
                mode = saved.mode == .live ? .paused : saved.mode
                if mode == .finished { policy.automaticCalls = nil; policy.replyScope = .off }
                status = mode == .finished ? "Project exported" : "No new writing is being collected"
                configuring = false
                // Explicit Pause, Stop and Export all survive a relaunch.
                restoreLive = saved.mode == .live && saved.openAtLogin && options.error == nil && !options.overrides
                quietLaunch = saved.openAtLogin && !options.foreground && options.error == nil && !options.overrides && mode != .finished
                autoStart = false
                if options.overrides {
                    // An explicit narrower invocation must never reactivate a broader saved selection.
                    policy = options.policy
                    setupFile = nil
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
                setupFile = draft.setupFile
                audioPreparation = draft.audioPreparation.flatMap(AudioMode.init(rawValue:)) ?? .meet
                permissionQueue = draft.remainingPermissions ?? []
                openAtLogin = draft.openAtLogin
                includeEstimates = draft.includeEstimates
                configuring = true; restoreLive = false; autoStart = false; quietLaunch = false
                repairSetup = draft.requireGrants
            }
            // Offer the group in the interactive wizard only. A first-run
            // draft from before the checkbox can carry over the four checked
            // clients. Never broaden a saved project or a restricted setup.
            if project == nil, setupFile == nil, !options.diagnose, !options.overrides,
               !options.record, !options.fixSources, !options.permissionSetup, !pending,
               options.configURL == nil, options.error == nil,
               (draft == nil && policy == Policy()) ||
               (options.installation && draft != nil && draft?.reviewedAgentGroup != true &&
                policy.hasFourClients && policy.agentReplies == nil && policy.visibleChatGPT == nil) {
                policy.setCodingAgents(true)
            }
            if options.diagnose {
                let selected = TestSource.allCases.first { $0.policy == self.policy } ?? .codex
                diagnosticSource = selected
                testKind = draft?.testKind ?? .free
                policy = selected.policy
                openAtLogin = false
            } else if (options.fixSources || (pending && draft == nil && !options.overrides)) && options.error == nil {
                if setupFile == nil { policy.enableWritingSources() }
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
            // Let people import a file and narrow sources before the first
            // permission prompt. Diagnostics and explicit repairs stay guided.
            requestOnInstall = (options.diagnose || options.permissionSetup || options.fixSources ||
                (pending && draft == nil) || draft?.requestOnInstall == true)
                && !options.promptsOnly && options.error == nil && setupFile == nil
                && permissionQueue.isEmpty
            // Deliberately never put this in PendingSetup or UserDefaults.
            // macOS Quit & Reopen, login and our own relaunch must not loop.
            refreshOnInstall = options.reinstall && !options.permissionSetup && !options.record &&
                !options.promptsOnly && options.error == nil && configuring && mode != .finished
                && options.configURL == nil && setupFile == nil
            // A chat-only setup hasn't checked Screen Recording yet. Remember
            // this across an Accessibility restart, without scheduling any
            // reset on reopen or when a source is already selected.
            checkScreenOnSelection = !policy.requiresScreenAccess && configuring && !options.promptsOnly &&
                !options.permissionSetup && !options.record && options.error == nil &&
                (refreshOnInstall || (!options.installation && draft?.screenNotSelectedAtReinstall == true))
            changedIdentity = !options.permissionSetup && !options.promptsOnly && options.error == nil &&
                ((options.installation && options.identityChanged) || draft?.identityChanged == true)
            if let url = options.configURL {
                configuring = true; restoreLive = false; autoStart = false; quietLaunch = false
                requestOnInstall = false; checkScreenOnSelection = false; permissionQueue = []
                if options.error == nil { importSetup(url) }
            }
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
    var hasAgentReview: Bool { policy.collectReplies || entries.contains(where:{ $0.method.isReply }) }
    var transcripts: [WritingRecord.Transcript] {
        let pending = Set(sessionPreviews.keys).union(windowWatches.keys).filter { pendingChatPreview($0) != nil }
        return WritingRecord.transcripts(reviewRecords, pending:pending)
    }
    var replySummary: String {
        let totals = reviewRecords.reduce(into:[String:Int]()) { totals, record in
            if record.kind == .response { totals[record.source,default:0] += 1 }
        }
        var clients = Tool.allCases.filter(policy.tools.contains).map(\.rawValue)
        if policy.claudeDesktop { clients.append("Claude") }
        if policy.chats { clients.append(Policy.chatName) }
        let others = totals.keys.filter { !clients.contains($0) }.sorted()
        let counts = (clients + others).map { WritingRecord.clientName($0) + " " + String(totals[$0,default:0]) }
        return counts.isEmpty ? "" : "Replies · " + counts.joined(separator:" · ")
    }
    var exportRecords: [WritingRecord] { WritingRecord.group(entries,excluding:excluded) }
    func copyFullReply(_ id: UUID, write: (String) -> Bool) -> Bool {
        // Resolve the current selection on click in case the view is stale.
        guard let entry = entries.first(where:{ $0.id == id }),
              let response = entry.fullResponse(excluding:excluded) else { return false }
        return write(response)
    }
    func isIncluded(_ entry: Entry) -> Bool {
        !excluded.contains(entry.id) && !(entry.replyTo.map(excluded.contains) ?? false) &&
            !(entry.history.map { excluded.contains($0.before) } ?? false)
    }
    var included: [Entry] { entries.filter(isIncluded) }
    var live: Bool { mode == .live && !interrupted }
    var activeProject: Bool { project != nil && mode != .finished }
    var setupMissing: Bool {
        if !policy.callApps.isEmpty && !pendingAccess.isEmpty { return true }
        if policy.needsAccess && !access { return setupFile != nil || repairSetup || activeProject || policy.tools.isEmpty }
        return policy.needsScreen && (!screens || (diagnosticMode && docsCheck != .ready))
    }
    var mayStart: Bool {
        store != nil && policy.canStart && (access || !policy.needsAccess || !policy.tools.isEmpty) &&
        !interrupted && !setupMissing && !restarting && !refreshingAccess && !requesting &&
        permissionQueue.isEmpty && (setupFile.map { $0.allows(policy) && approvedSetup } ?? true)
    }
    var missingAccess: [PermissionPlan.Step] {
        grants.missing(policy:policy,access:access,screens:screens,preparing:audioPreparation)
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
        if !policy.callApps.isEmpty && !pendingAccess.isEmpty { return "Allow access or turn off automatic calls." }
        if !access && policy.needsAccess { return "Accessibility is needed for desktop chat and document fields." }
        if policy.needsScreen && !screens { return "Allow Screen Recording for the Google Docs canvas." }
        if diagnosticMode && policy.needsScreen && docsCheck.failed { return "Retry the Google Docs test or turn off OCR." }
        if diagnosticMode && policy.needsScreen && docsCheck != .ready { return "Checking Google Docs capture…" }
        if setupFile != nil && !approvedSetup { return "Confirm permission for the selected sources." }
        return nil
    }
    var promptsOnlyNow: Bool { !policy.needsAccess || !access }
    var canExport: Bool { audio == nil && project != nil && (live || !included.isEmpty) }
    var canTranscribe: Bool {
        live && !diagnosticMode && !configuring && project?.policy.manualAudio == true && audio == nil
    }
    // This session is explicitly started in the foreground. It is never
    // configured by a setup file, the select-all shortcut, or a login item.
    var sharedChoices: [SharedSource] {
        guard live, !configuring, !diagnosticMode, let p = project, p.setupFile?.focus != true else { return [] }
        return SharedSource.allCases.filter { $0.offered(by:p.policy) }
    }
    func canWatch(_ source: SharedSource) -> Bool {
        guard sharedChoices.contains(source), source != .call, access, let p = project else { return false }
        return source != .docs || (p.policy.needsScreen && screens && docsCheck == .ready)
    }
    func addSharedExcerpt(_ text: String, from source: SharedSource, consent: Bool) -> Bool {
        guard consent, shared == nil, sharedChoices.contains(source) else { return false }
        let origin = SharedOrigin(session:UUID(),via:.paste)
        guard save(origin.entry(source,text,at:Date())) != nil else { return false }
        sharedStatus = "Excerpt saved for review · excluded from export"
        showingSharedSetup = false
        return true
    }
    func prepareShared(_ source: SharedSource, includeVisible: Bool, consent: Bool) {
        guard consent, canWatch(source), shared == nil, let p = project else { return }
        shared = SharedSession(source,project:p.id,includeVisible:includeVisible)
        sharedStatus = "Open \(source.rawValue) and choose Start here in the Write menu within two minutes."
        showingSharedSetup = false
    }
    func startSharedHere() {
        guard let s = shared, !s.started, s.task == nil else { return }
        guard canWatch(s.source), let p = project, s.project == p.id, Date() <= s.expires,
              let front = NSWorkspace.shared.frontmostApplication, let bundle = front.bundleIdentifier,
              s.source.allows(bundle,policy:p.policy) else {
            stopShared("Couldn’t verify the selected app. Open Shared capture to try again.")
            return
        }
        if s.source == .docs {
            guard let target = document?.target, target.pid == front.processIdentifier,
                  FieldReader.read(p.policy,canSeeDocs:true).documentTarget == target else {
                stopShared("Click inside the Doc and let OCR start before choosing Start here.")
                return
            }
            pinSharedDoc(target,for:s)
        } else {
            sampleShared(s,pid:front.processIdentifier)
        }
    }
    func pinSharedDoc(_ target: DocumentTarget, for s: SharedSession) {
        guard shared === s, !s.started, s.source == .docs, s.project == project?.id,
              canWatch(.docs), document?.target == target else { return }
        finishDocument(drain:false)
        guard shared === s, live else { return }
        let stream = DocumentRead(target)
        stream.sharedID = s.id
        document = stream
        s.document = target
        sharedStatus = "Watching visible Docs edits · 0 saved"
    }
    func stopShared(_ message: String? = nil) {
        showingSharedSetup = false
        guard let s = shared else { return }
        shared = nil
        s.task?.cancel()
        if document?.sharedID == s.id { finishDocument(drain:false) }
        sharedStatus = message ?? "Shared capture stopped · \(s.count) saved for review"
    }
    private func pollShared(at now: Date) {
        guard let s = shared else { return }
        guard canWatch(s.source), s.project == project?.id else { stopShared(); return }
        guard s.started else {
            if now > s.expires { stopShared("Selection expired. Open Shared capture to try again.") }
            return
        }
        guard let pid = s.pinned?.pid ?? s.document?.pid,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            stopShared("Shared capture stopped when you switched apps.")
            return
        }
        if s.pinned != nil, s.task == nil, now >= s.next { sampleShared(s,pid:pid) }
    }
    private func sampleShared(_ s: SharedSession, pid: pid_t) {
        guard let p = project else { return }
        let expected = s.pinned, source = s.source, policy = p.policy
        if expected == nil { sharedStatus = "Checking the open conversation…" }
        s.task = Task { [weak self, weak s] in
            let work = Task.detached(priority:.utility) {
                SharedReader.read(source,policy:policy,pid:pid,expected:expected)
            }
            let frame = await withTaskCancellationHandler(operation:{ await work.value },onCancel:{ work.cancel() })
            guard let self, let s, !Task.isCancelled, self.shared === s else { return }
            s.task = nil
            s.next = Date().addingTimeInterval(0.85)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                self.stopShared("Shared capture stopped when you switched apps.")
                return
            }
            self.receiveShared(frame,for:s)
        }
    }
    func receiveShared(_ frame: SharedSnapshot?, for s: SharedSession) {
        guard shared === s, live, project?.id == s.project else { return }
        guard let frame, s.source == .slack || s.source == .signal,
              s.pinned == nil || s.pinned == frame.target else {
            stopShared("Conversation changed or unreadable. Use Paste text if needed.")
            return
        }
        s.pinned = frame.target
        for text in s.timeline.advance(frame.messages,scrolling:frame.scrolling) {
            saveShared(text,for:s,via:.timeline,at:Date())
        }
        if shared === s { sharedStatus = "\(s.source.rawValue) · \(s.count) shared messages saved for review" }
    }
    private func saveShared(_ text: String, for s: SharedSession, via: SharedOrigin.Via, at date: Date) {
        guard shared === s, s.project == project?.id, sharedChoices.contains(s.source), live else { return }
        let origin = SharedOrigin(session:s.id,via:via)
        if save(origin.entry(s.source,text,at:date),delayed:true) != nil {
            s.count += 1
            sharedStatus = "\(s.source.rawValue) · \(s.count) saved for review"
        }
    }
    private var callWatch: Task<Void,Never>?
    private var callTrigger = CallTrigger()
    @Published private(set) var callStatus: String?
    var canRetryCall: Bool { audio == nil && !enabledCalls.isEmpty && callTrigger.skipped.contains { enabledCalls.contains($0.app) } }
    func retryCalls() {
        guard canRetryCall else { return }
        callTrigger = CallTrigger()
        callStatus = "Watching for joined calls"
    }
    func selectCallApp(_ app: CallApp, on: Bool) {
        guard mayEditSetup, policy.manualAudio == true, CallApp.automatic.contains(app) else { return }
        var selected = policy.callApps
        if on { selected.insert(app) } else { selected.remove(app) }
        policy.automaticCalls = selected.isEmpty ? nil : selected
        if on { audioPreparation = .meet }
        permissionQueue.removeAll()
        refreshPermissions()
        _ = saveSetup()
    }

    private var enabledCalls: Set<CallApp> {
        guard live, !configuring, !diagnosticMode, let project, project.mode == .live,
              project.setupFile?.focus != true else { return [] }
        return project.policy.callApps
    }

    // This runs independently of the typing timer. Slow browser AX requests
    // must never delay writes, UI updates, or project pause/stop.
    private func watchCalls() {
        callWatch?.cancel()
        let enabled = enabledCalls
        guard !enabled.isEmpty else { callStatus = nil; return }
        callStatus = "Watching for joined calls"
        guard !simulated else { return }
        callWatch = Task { [weak self] in
            var readers = [pid_t:CallReader]()
            while !Task.isCancelled {
                if let self, self.enabledCalls == enabled {
                    if self.canTranscribe && !self.showingAudioSetup {
                        // The regular project timer refreshes access even in audio-only projects.
                        if self.pendingAccess.isEmpty {
                            var found = [CallKey](), ambiguous = false
                            var active = [pid_t:CallReader]()
                            // ScreenCaptureKit mixes all tabs. Scan each process once
                            // so concurrent Meet and Teams calls are ambiguous.
                            for client in CallApp.primary {
                                let choices = enabled.filter { $0.application == client }
                                guard !choices.isEmpty else { continue }
                                for process in client.running {
                                    let pid = process.processIdentifier
                                    let reader = readers[pid] ?? CallReader(client,pid:pid)
                                    active[pid] = reader
                                    let observation = await reader.read()
                                    guard !Task.isCancelled else { return }
                                    switch observation {
                                    case .joined(let state):
                                        if let choice = choices.first(where:{ $0.accepts(call:state.call) }) {
                                            found.append(CallKey(app:choice,pid:pid,call:state.call))
                                        }
                                    case .multiple: ambiguous = true
                                    case .none: break
                                    }
                                }
                            }
                            readers = active
                            self.detectCalls(found,ambiguous:ambiguous,readers:active)
                        } else {
                            self.callTrigger.resetCandidate()
                            self.callStatus = "Automatic calls need access. Open Configure to check permissions."
                        }
                    } else {
                        readers.removeAll()
                        self.callTrigger.resetCandidate()
                    }
                } else { return }
                let delay = self?.callTrigger.pollDelay ?? .milliseconds(950)
                do { try await Task.sleep(for:delay) } catch { return }
            }
        }
    }

    func detectCalls(_ found: [CallKey], ambiguous: Bool = false, readers: [pid_t:CallReader] = [:]) {
        let approved = enabledCalls
        guard !approved.isEmpty, canTranscribe, !showingAudioSetup, pendingAccess.isEmpty,
              found.allSatisfy({ approved.contains($0.app) && $0.app.accepts(call:$0.call) && $0.pid > 0 }) else {
            callTrigger.resetCandidate()
            return
        }
        let start = callTrigger.consider(found,ambiguous:ambiguous)
        let message: String
        if ambiguous || found.count > 1 {
            message = "Multiple calls detected. Automatic transcription is waiting."
        } else if let first = found.first, callTrigger.skipped.contains(first.suppressionKey) {
            message = "Automatic transcription is off for this call."
        } else {
            message = found.isEmpty ? "Watching for joined calls" : "Checking call controls…"
        }
        if callStatus != message { callStatus = message }
        if let start {
            // Keep the exact page we just verified, even if the browser changes tabs during setup.
            beginAudio(.meet,client:start.app,detected:start,reader:readers[start.pid])
        }
    }

    func finishAudio() {
        guard let audio else { return }
        if let key = audio.callKey, enabledCalls.contains(key.app) { callTrigger.ignore(key) }
        audio.finish()
    }
    func startAudio(_ mode: AudioMode, consent: Bool, client: CallApp = .safari) {
        guard canTranscribe, consent else { return }
        beginAudio(mode,client:mode == .meet ? client : client.application,detected:nil)
    }
    private func beginAudio(_ mode: AudioMode, client: CallApp, detected: CallKey?, reader: CallReader? = nil) {
        guard canTranscribe, let projectID = project?.id else { return }
        callTrigger.resetCandidate()
        let session = AudioSession(mode,client:client,detected:detected,reader:reader)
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
            if session.automatic, session.failed, let key = session.callKey {
                callTrigger.ignore(key)
            }
            audio = nil
            if callStatus != nil && !enabledCalls.isEmpty { callStatus = "Watching for joined calls" }
            audioStatus = message
            audioPreview = nil
        }
        if !simulated { session.start() }
    }
    private func stopAudio() {
        callWatch?.cancel()
        callWatch = nil
        callTrigger.resetCandidate()
        callStatus = nil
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
        if policy.manualAudio == true {
            names.append(policy.callApps.isEmpty ? "Manual transcripts" :
                         "Auto calls · " + policy.callApps.map(\.callName).sorted().joined(separator:", "))
        }
        return names.joined(separator: ", ")
    }

    func consumeQuietLaunch() -> Bool {
        defer { quietLaunch = false }
        return quietLaunch && loginWarning == nil && error == nil
    }

    private func observeActivation() {
        guard !simulated, activationObserver == nil else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let token = nc.addObserver(forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main) { [weak self] note in
            let activated = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self else { return }
                if let activated, self.fieldID?.pid == activated || self.document?.target.pid == activated { return }
                self.changeFocus()
                // Try to observe an empty composer before the first edit.
                self.tick(trigger:.activation)
            }
        }
        activationObserver = (nc,token)
    }
    private func stopObservingActivation() {
        if let (center,token) = activationObserver { center.removeObserver(token) }
        activationObserver = nil
    }
    func appear() {
        guard !appeared else { return }
        appeared = true
        if !simulated {
            if !diagnosticMode {
                expiryTimer?.invalidate()
                expiryTimer = Timer.scheduledTimer(withTimeInterval:3600,repeats:true) { [weak self] timer in
                    MainActor.assumeIsolated {
                        guard let self else { timer.invalidate(); return }
                        _ = self.expireFocus()
                    }
                }
            }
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
            observeActivation()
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
            let steps = grants.missing(policy:policy,access:access,screens:screens)
            if requestOnInstall && !steps.isEmpty && !saveSetup() { return }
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
        expiryTimer?.invalidate(); expiryTimer = nil
        quietLaunch = false
        setupTimer?.invalidate()
        setupTimer = nil
        cancelPendingChecks()
        stopObservingActivation()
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
        if configuring && !live && (showRecovery || setupFile != nil || !permissionQueue.isEmpty) { _ = saveSetup() }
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
                guard !self.restarting && !self.requesting && NSApp.isActive,
                      NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain && $0.attachedSheet == nil }) else { return }
                if !self.permissionQueue.isEmpty { self.advancePermissions(); return }
                guard self.requestOnInstall else { return }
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
        permissionQueue = []; setupMessage = nil; approvedSetup = false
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
        if policy.manualAudio != true && policy.automaticCalls != nil { policy.automaticCalls = nil }
        policy.normalizeReplies()
        if configuring && !diagnosticMode && !live {
            if !permissionQueue.isEmpty { permissionQueue = [] }
            if setupFile != nil { _ = saveSetup() }
        }
        refreshPermissions()
        guard checkScreenOnSelection, configuring, policy.requiresScreenAccess, !live, !refreshingAccess,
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
        if mode == .finished {
            policy.automaticCalls = nil
            policy.earlierChatGPT = nil
            policy.setCodingAgents(true)
            setupFile = nil
        }
        approvedSetup = false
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
        setupFile = saved.setupFile
        audioPreparation = saved.audioPreparation.flatMap(AudioMode.init(rawValue:)) ?? .meet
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

    func selectWriting() {
        let writing = entries.filter { $0.method != .shared && $0.method != .speech && $0.history == nil }
        select(excluded.subtracting(writing.map(\.id)))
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
        if let file = setupFile, !file.allows(policy) || (configuring && !mayStart) { return }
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
        next.setupFile = setupFile
        next.audioPreparation = policy.manualAudio == true ? audioPreparation.rawValue : nil
        next.mode = .live
        next.openAtLogin = openAtLogin
        next.includeEstimates = includeEstimates
        if !new { next.excluded = excluded }
        do {
            let v = try store.vault(for: next)
            try store.write(next)
            vault = v; project = next
        } catch { diskError(); return }
        if new { callTrigger = CallTrigger(); claudeLocalChats.removeAll(); claudePositions.removeAll() }
        if new { entries.removeAll(); excluded.removeAll(); audioStatus = nil; sharedStatus = nil; historyNote = nil }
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
        if !diagnosticMode && !simulated && policy.claudeDesktop && policy.collectReplies {
            watchClaude()
        }
        if !diagnosticMode && policy.readChatGPT && (!simulated || fixturePath != nil), let store {
            codexHooks = try? CodexHookInbox(base:store.root,now:now)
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
            policy.tools.isEmpty ? (policy.callApps.isEmpty ? "Ready for a manual transcript" : "Watching for calls") :
            policy.collectReplies ? "Listening for new prompts and replies" : "Listening for new prompts"
        pollHistories()
        if live { watchCalls() }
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
    // Use the submitted conversation even if the desktop composer was
    // replaced, or a pasted question was sent between field samples.
    private func watchClaude() {
        claudeTask?.cancel()
        let reader = ClaudeTranscript()
        claudeChatStatus = "Checking the open Claude chat…"
        claudeTask = Task { [weak self] in
            while !Task.isCancelled {
                let frame = await reader.poll(importRoute: nil)
                // A focus change invalidates field samples but not a whole
                // capture interval. Pause cancels this task before draining.
                guard !Task.isCancelled, self?.live == true, self?.policy.claudeDesktop == true,
                      self?.policy.collectReplies == true else { return }
                self?.receiveClaude(frame)
                // Catch public checkpoints before they fold into the next
                // paragraph. Keep the slower cadence for idle conversations.
                let streaming = frame.preview != nil || frame.status == ClaudeReadIssue.streaming.rawValue
                try? await Task.sleep(nanoseconds: streaming ? 220_000_000 : 650_000_000)
            }
        }
    }
    func receiveClaude(_ frame: ClaudeFrame) {
        guard live, !diagnosticMode, store != nil, policy.claudeDesktop, policy.collectReplies else { return }
        if claudeChatStatus != frame.status { claudeChatStatus = frame.status }
        if claudePreview != frame.preview { claudePreview = frame.preview }
        guard let route = frame.route, !frame.exchanges.isEmpty else { return }
        let local = claudeLocalChats[route] ?? UUID()
        claudeLocalChats[route] = local
        for pair in frame.exchanges where live {
            guard claudePositions[route]?[pair.index] == nil,
                  ChatHistoryTurn.allowed(pair.prompt), ChatHistoryTurn.allowed(pair.answer) else { continue }
            let now = Date()
            let question = Entry(id:UUID(),source:"Claude",method:.claude,startedAt:now,updatedAt:now,
                                 fragments:[pair.prompt],conversationId:local)
            guard let saved = save(question,delayed:true) else { continue }
            claudePositions[route,default:[:]][pair.index] = saved
            let answer = Entry(id:UUID(),source:"Claude",method:.visibleResponse,startedAt:now,updatedAt:now,
                               fragments:[pair.answer],replyTo:saved,conversationId:local,
                               progressMessages:pair.progress)
            if save(answer,delayed:true) != nil || entries.contains(where: { $0.replyTo == saved }) {
                windowWatches[saved] = nil
                windowReads[saved] = nil
                if watches["Claude"]?.prompt.id == saved { watches["Claude"] = nil }
                noteReply(.saved,source:"Claude")
            }
        }
    }
    private func flush(_ reason: EditSummary.End = .stopped) {
        guard live else { return }
        stopShared()
        epoch = UUID(); reading = false
        pollHistories(drain: true)
        finishField(reason)
        returnDrafts.removeAll()
        finishDocument(drain:false)
    }
    private func endCapture() {
        claudeTask?.cancel(); claudeTask = nil; claudeChatStatus = nil
        claudePreview = nil
        stopShared()
        stopAudio()
        timer?.invalidate(); timer = nil
        flush()
        sessionPreviews.removeAll()
        cliChats.removeAll()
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
        let audioSetup = (configuring || (live && !policy.callApps.isEmpty)) && policy.manualAudio == true
        let preparation: AudioMode = policy.callApps.isEmpty ? audioPreparation : .meet
        if audioSetup {
            let snapshot = SetupAccess.check(preparing:preparation,whisper:bundledWhisper)
            if setupAccess != snapshot { setupAccess = snapshot }
        }
        let granted = (policy.needsAccess || (audioSetup && preparation == .meet)) && AXIsProcessTrusted()
        if access != granted { access = granted }
        let recording = (policy.needsScreen || (audioSetup && preparation.usesApp)) && CGPreflightScreenCaptureAccess()
        if screens != recording { screens = recording }
        if !granted || !recording { finishDocument(drain:false) }
        updateChecks()
    }
    func checkLabel(_ key: SourceKey) -> String? {
        if key == .docs, policy.needsScreen {
            guard access, screens else { return "Needs access" }
            if configuring && docsCheck == .idle { return "Access allowed" }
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
        // Don't run a capture test while a participant reviews an invitation
        // or while the OS is stepping through an access request.
        guard docsCheck == .idle && !requesting && permissionQueue.isEmpty &&
                (!configuring || diagnosticMode || setupFile == nil) else { return }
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
    private(set) var simulatedPrompts = [SetupAccess.Kind]()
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
    // A system "Quit & Reopen" can happen before the permission API returns.
    // An interrupted login session may still say "Recording" on disk. Persist
    // its pause too, or the new process would ignore the unconfirmed draft.
    private func persistSetup(_ draft: PendingSetup) throws {
        guard let store, configuring, mode != .live else { throw CocoaError(.fileWriteUnknown) }
        try store.savePending(draft)
        if var previous = project, previous.mode == .live {
            previous.mode = mode
            try store.write(previous)
            project = previous
        }
    }

    @discardableResult
    func saveSetup() -> Bool {
        guard store != nil, configuring, mode != .live else { return false }
        do {
            try persistSetup(PendingSetup(projectID:project?.id,policy:policy,openAtLogin:openAtLogin,
                                               includeEstimates:includeEstimates,requireGrants:repairSetup,
                                               requestOnInstall:requestOnInstall,identityChanged:changedIdentity ? true : nil,
                                               screenNotSelectedAtReinstall:checkScreenOnSelection ? true : nil,
                                               testKind:diagnosticMode ? testKind : nil,
                                               setupFile:setupFile,
                                               audioPreparation:policy.manualAudio == true ? audioPreparation.rawValue : nil,
                                               remainingPermissions:permissionQueue.isEmpty ? nil : permissionQueue,
                                               reviewedAgentGroup:true))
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
        guard grants.canRequest(step,policy:policy,access:access,screens:screens,automatic:automatic,preparing:automatic ? nil : audioPreparation) else { return }
        requestPermission(screen ? .screen : .accessibility,guided:automatic)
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
        // An explicit repair can also target optional playback or Meet
        // preparation. Only resume the steps the user actually selected.
        if !refreshingAccess {
            permissionQueue = steps.compactMap { SetupAccess.Kind(rawValue:$0.rawValue) }
            requestOnInstall = false
        }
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
            entry.conversationId = link.conversation
            guard let id = link.saved else { historyMatches.waitForHistory(entry,link:link); return }
            entry.replyTo = id
            save(entry,delayed:true)
            return
        }
        if let tool = Tool(rawValue:entry.source), let thread = item.thread {
            let local = cliChats[tool]?[thread] ?? UUID()
            cliChats[tool,default:[:]][thread] = local
            entry.conversationId = local
            item.link?.conversation = local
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

    // A user can spend several minutes in a CLI before finishing the
    // very same draft. Longer returns still need the same saved editor,
    // window and exact text during this uninterrupted recording.
    private func returnLimit(_ source: String) -> TimeInterval {
        source == Policy.chatName && policy.readChatGPT ? 3600 : 120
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
        if live && store != nil && policy.collectReplies {
            let progress = Dictionary(sessions.flatMap(\.progressPreviews),uniquingKeysWith:{ old,_ in old })
            if sessionPreviews != progress { sessionPreviews = progress }
        }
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
                returnDrafts = returnDrafts.filter { now.timeIntervalSince($0.value.1.last ?? .distantPast) <= returnLimit($0.key) }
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
        pollShared(at:now)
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
                } else if trigger == .activation || trigger == .notification,
                          case .idle = r, let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                          Policy.isSignal(id), snapshot.apps[id] != nil {
                    // Signal can briefly show only the window while it
                    // mounts the next composer. Retry once, never in a loop.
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
        guard live, !diagnosticMode, policy.collectReplies else { return }
        let name = source == Policy.chatName ? "ChatGPT" : "Claude"
        let note = name + " · " + status.label
        guard let vault else { return }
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
    // A transition from /new to /chat can replace Claude's focused composer
    // before the empty value is observed on the old one. Its position moves
    // too. Only the verified numbered page can corroborate such a transition.
    private func claudeRedraw(_ key: FieldID, source: String, at now: Date) -> FieldID? {
        guard source == "Claude", replySource(key) == source, let previous = fieldID, previous != key,
              previous.context == key.context, previous.pid == key.pid, let a = previous.composer,
              let b = key.composer, CFEqual(a.window,b.window), a.role == b.role,
              (a.identifier ?? "") == (b.identifier ?? ""),
              (0...1.2).contains(now.timeIntervalSince(fieldSeen)), composerRetry == nil,
              let draft = field, draft.source == source, draft.basis.wholeComposer, !draft.blocked,
              let last = draft.last, (0...120).contains(now.timeIntervalSince(last)),
              activeBaseline?.key == previous, activeBaseline?.chat.claudeCount != nil else { return nil }
        return key
    }
    private func prepareReply(_ reason: EditSummary.End, interrupted: Bool, redraw: FieldID?) {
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
        if (reason == .focus && redraw == nil) || emptyGap {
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
        guard reason == .cleared || redraw != nil, !interrupted, !excluded.contains(draft.id) else { return }
        let recorded = entries.first(where:{ $0.id == draft.id })
        // A provisional insertion or a Claude page transition is never a
        // project record. Keep a candidate just for the exact reply matcher.
        var candidate = recorded
        if recorded == nil, finalPromptOnly(key), redraw != nil || draft.basis == .insertion {
            candidate = draft.entry
            candidate?.edit?.end = redraw != nil ? .focus : .cleared
        }
        guard var saved = candidate, saved.method == .field else { return }
        if redraw != nil {
            // Keep the actual checkpoint unsent until a live, matching turn
            // and stable answer have both been verified on the original page.
            guard saved.edit?.end == .focus else { return }
            saved.edit?.end = .cleared
        }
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
        if redraw != nil { base?.windowOnly = true }
        if source == Policy.chatName, let window = key.composer?.window,
           base == nil || (base?.tail.isEmpty == true && base?.rendered == nil),
           ![.unsafePage,.rejected,.ambiguous].contains(problem) {
            // A new chat often has no transcript until the first send.
            // A verified composer clear can start a watch, but a completed
            // answer alone can never satisfy this kind of watch.
            base = ChatBaseline(page:window,route:base?.route,tail:[],windowOnly:true,workColumn:true)
        }
        guard let base, var watch = DesktopReplyWatch(key:redraw ?? key,before:base,prompt:entry,at:Date()) else {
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
            if pending.before.isClaudeRedraw && !pending.active(at:now) { noteReply(.expired,source:pending.prompt.source) }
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
            if finalPromptOnly(key) && (watch.before.isClaudeRedraw || watch.prompt.edit?.verifiedInsertion == true) {
                // A matching whole bubble and a stable, completed answer are
                // the first occasion to persist this previously partial turn.
                guard watch.prompt.canHaveReply, !entries.contains(where:{ $0.id == expected || $0.replyTo == expected }),
                      save(watch.prompt,delayed:true) == expected else { noteReply(.unsaved,source:source); return }
            } else if watch.before.isClaudeRedraw {
                var original = watch.prompt
                original.edit?.end = .focus
                guard entries.first(where:{ $0.id == expected }) == original,
                      !entries.contains(where:{ $0.replyTo == expected }),
                      save(watch.prompt) == expected else { noteReply(.unsaved,source:source); return }
            } else if watch.prompt.edit?.verifiedInsertion == true {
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
                if watch.status == .expired || watch.status == .changed {
                    windowWatches[expected] = nil
                    windowReads[expected] = nil
                } else { windowWatches[expected] = watch }
            } else { watches[source] = [.changed,.expired].contains(watch.status) ? nil : watch }
            if previousPreview != watch.preview || previousStatus != watch.status { objectWillChange.send() }
            if current { noteReply(watch.status,source:source) }
        }
    }

    func pendingChatPreview(_ id: UUID) -> String? {
        guard live, policy.collectReplies, !excluded.contains(id), !removedReplyParents.contains(id) else { return nil }
        if let preview = sessionPreviews[id] { return preview }
        return policy.readChatGPT ? windowWatches[id]?.preview : nil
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
        guard let watch = windowWatches[id] ?? watches.values.first(where:{ $0.prompt.id == id }),
              replySource(watch.key) == watch.prompt.source, !excluded.contains(id),
              !removedReplyParents.contains(id) else { return nil }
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
            let continuous = !newField && !missedField && composerRetry == nil
            let notified = continuous &&
                (0...1.55).contains(snap.activityAge ?? .infinity) &&
                field?.matchesNotifiedEdit(snap) == true &&
                composerObserver.consumePair(for:key,since:fieldSeen,at:now)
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
            var canRetry = composerRetry == nil && !missedField && fieldID == key && field?.source == source &&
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
            if fieldID != key || field?.source != source || now.timeIntervalSince(field?.last ?? now) > returnLimit(source) {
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
                    let redraw = recent && snap.emptyMarker != nil ? claudeRedraw(key,source:source,at:now) : nil
                    finishField(redraw:redraw)
                    if let (previous, draft) = returnDrafts.removeValue(forKey:source) {
                        let age = now.timeIntervalSince(draft.last ?? .distantPast)
                        if !(0...returnLimit(source)).contains(age) || excluded.contains(draft.id) ||
                            (!finalPromptOnly(previous) && !hasCheckpoint(draft.id)) {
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
                    if !carried {
                        // If Signal changed from verified empty to a first
                        // character during this read, preserve that transition.
                        // A short initial value alone is never sufficient.
                        if newField, snap.signalStartedEmpty, source == "Signal", Policy.isSignal(key.context),
                           key.signalContainer != nil, key.composer != nil, snap.valid, !snap.inferredCaret,
                           snap.value.count == 1, snap.emptyMarker == nil,
                           snap.selection == NSRange(location:snap.value.utf16.count,length:0) {
                            field = FieldDraft(Snapshot(value:"",selection:NSRange(location:0,length:0)),source:source)
                            canRetry = true
                        } else { field = FieldDraft(snap, source: source) }
                    }
                }
            }
            // Keep the last observed frame for a growing multiline editor.
            fieldID = key
            fieldSeen = now
            if carried { outcome = .same }
            let before = trace?.kind == .free && !replacement ? field?.old.value : nil
            // The activity clock can lag a caret jump or an inline paste.
            // A continuous whole prompt already has an observed start.
            let continuedPrompt = !recent && continuous && finalPromptOnly(key) &&
                field?.continuesPrompt(snap) == true
            let result = field?.observe(snap,recentActivity:recent || continuedPrompt,now:now,confirmedReplacement:replacement)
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
              now.timeIntervalSince(lastPhoto) >= (active ? 0.22 : stream.sharedID != nil ? 0.9 : 2.7) else { return }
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
    func simulateFieldCheckpoint() {
        precondition(simulated)
        persistField()
    }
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
        if let id = stream.sharedID {
            guard let s = shared, s.id == id, document === stream, s.document == stream.target else { return }
            if let insertion = s.page.advance(page,scroll:scroll) {
                saveShared(insertion,for:s,via:.ocr,at:time)
            }
            return
        }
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
        if let id = stream.sharedID {
            stream.cancel()
            if shared?.id == id { stopShared("Shared Docs capture stopped when the view changed.") }
            return
        }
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
        if let key = fieldID, finalPromptOnly(key) {
            dirty = false
            // Idle, blur, a failed read, pause and export are not submission
            // boundaries. Never checkpoint, join or export individual edits.
            guard reason == .cleared, interruption == nil, var prompt = field?.entry,
                  prompt.edit?.basis.wholeComposer == true else { return }
            prompt.edit?.end = .cleared
            if prompt.canHaveReply { save(prompt) }
            return
        }
        guard let draft = field, dirty || (reason != .editing && hasCheckpoint(draft.id)) else { return }
        dirty = false
        checkpointAt = Date()
        if var entry = draft.entry {
            entry.edit?.end = reason
            entry.edit?.interruption = interruption
            save(entry)
        } else { remove(draft.id) }
    }
    private func finishField(_ reason: EditSummary.End = .focus, interruption: EditSummary.Interruption? = nil,
                             redraw: FieldID? = nil) {
        pendingEdit?.cancel(); pendingEdit = nil
        composerObserver.stop()
        let cause = composerRetry?.reason ?? interruption
        composerRetry = nil
        if field != nil { trace?.add(ProbeRow(event:.finishField,interruption:cause,end:reason)) }
        persistField(cause == nil ? reason : .change,interruption:cause)
        prepareReply(reason,interrupted:cause != nil,redraw:redraw)
        if cause == nil, let key = fieldID, key.composer != nil,
           reason == .focus || (reason == .gap && key.context == Policy.codexID && policy.readChatGPT),
           let draft = field,
           draft.entry?.edit?.basis.wholeComposer == true, !excluded.contains(draft.id) {
            returnDrafts[draft.source] = (key,draft)
        }
        field = nil; fieldID = nil; missedField = false
    }

    private func diskError() {
        claudeTask?.cancel(); claudeTask = nil; claudeChatStatus = nil
        claudePreview = nil; sessionPreviews.removeAll()
        stopShared()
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
                              conversationId:seen.conversationId,
                              progressMessages:AssistantTimeline.merged(seen.progressMessages,candidate.progressMessages,before:candidate.text),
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
                          updatedAt:max(original.updatedAt,candidate.updatedAt),fragments:candidate.fragments,edit:original.edit,
                          conversationId:candidate.conversationId ?? original.conversationId)
        }
        do {
            // Commit exclusion first so a crash cannot include a new call,
            // shared record or Focus observation before review. Preserve edits to an
            // existing observation without undoing its review decision.
            let focus = project?.setupFile?.focus == true
            if entry.method == .speech || entry.method == .shared || (focus && !excluded.contains(entry.id) && !entries.contains(where:{ $0.id == entry.id })) {
                excluded.insert(entry.id)
                guard saveState() else { return nil }
            }
            try vault.put(entry,focus:focus)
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
        guard audio == nil, let url, let store, let vault, expireFocus(), var final = project else { return false }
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
        stopAudio()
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
        let collaborative = selected.filter { $0.kind == .shared }.count
        if collaborative > 0 { summary += " Includes \(collaborative) shared records that may contain other people’s text." }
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

extension Recorder {
    var mayEditSetup: Bool {
        configuring && !live && !diagnosticMode && !restarting && !refreshingAccess &&
            !requesting && store != nil && !interrupted
    }

    var canChooseCodingAgents: Bool {
        mayEditSetup && (setupFile?.allows(.codingAgents) ?? true)
    }

    func selectCodingAgents(_ on: Bool) {
        guard canChooseCodingAgents else { return }
        policy.setCodingAgents(on)
        permissionQueue = []
        _ = saveSetup()
    }

    @discardableResult
    func importSetup(_ url: URL) -> Bool {
        guard mayEditSetup else { return false }
        do {
            let file = try SetupFile.read(url)
            // Persist the validated selection before displaying it. A failed
            // import must leave both the current project and the draft intact.
            try persistSetup(PendingSetup(projectID:project?.id,policy:file.offered,
                openAtLogin:openAtLogin,includeEstimates:includeEstimates,requireGrants:repairSetup,
                requestOnInstall:false,identityChanged:changedIdentity ? true : nil,setupFile:file,
                audioPreparation:file.offered.manualAudio == true ? audioPreparation.rawValue : nil))
            cancelPendingChecks()
            invalidateDocsTest()
            setupFile = file
            approvedSetup = false
            autoStart = false; restoreLive = false
            requestOnInstall = false; checkScreenOnSelection = false
            permissionQueue = []
            policy = file.offered
            setupMessage = nil
            if appeared { refreshPermissions() }
            return true
        } catch {
            setupMessage = (error as? SetupFile.Issue)?.errorDescription ?? "Couldn’t save this setup on your Mac."
            return false
        }
    }

    func clearSetup() {
        guard mayEditSetup, setupFile != nil else { return }
        // Removing the invitation releases its limits without selecting
        // anything new. Cancel still restores the original project.
        permissionQueue = []; approvedSetup = false; setupMessage = nil
        setupFile = nil
        _ = saveSetup()
    }

    func writeSetup(name: String, to url: URL) throws {
        guard mayEditSetup, let store, store.canExport(to:url),
              url.isFileURL, url.pathExtension.lowercased() == "json" else { throw SetupFile.Issue.location }
        let data = try SetupFile.data(name:name,policy:policy,focus:setupFile?.focus == true)
        try data.write(to:url,options:.atomic)
    }

    @discardableResult
    func expireFocus(now: Date = Date()) -> Bool {
        guard !diagnosticMode, let store else { return false }
        do {
            let expired = try store.expireFocus(now:now)
            guard !expired.isEmpty else { return true }
            entries.removeAll { expired.contains($0.id) }
            returnDrafts = returnDrafts.filter { !expired.contains($0.value.1.id) }
            if !excluded.isDisjoint(with:expired) {
                excluded.subtract(expired)
                return saveState()
            }
            return true
        } catch {
            self.error = "Couldn’t check the seven-day Focus retention period. Check storage and permissions."
            return false
        }
    }

    var accessChecklist: [SetupAccess.Kind] {
        SetupAccess.requirements(policy,preparing:audioPreparation,whisper:setupAccess.whisper)
    }
    func accessState(_ kind: SetupAccess.Kind) -> SetupAccess.State {
        switch kind {
        case .accessibility: return access ? .available : .needed
        case .screen: return screens ? .available : .needed
        case .microphone: return setupAccess.microphone
        case .speech: return setupAccess.speech
        }
    }
    var pendingAccess: [SetupAccess.Kind] {
        accessChecklist.filter { accessState($0) != .available }
    }

    func prepareAudio(_ mode: AudioMode) {
        guard mayEditSetup, policy.manualAudio == true else { return }
        permissionQueue = []
        audioPreparation = mode
        refreshPermissions()
        _ = saveSetup()
    }

    func guidePermissions() {
        guard mayEditSetup else { return }
        refreshPermissions()
        requestOnInstall = false
        promptedAudio.removeAll()
        permissionQueue = pendingAccess.filter { accessState($0) == .needed }
        guard saveSetup() else { permissionQueue = []; return }
        if let first = permissionQueue.first, alreadyAsked(first) {
            requestPermission(first)
        } else { advancePermissions() }
    }

    func stopPermissionGuide() {
        guard mayEditSetup else { return }
        requestOnInstall = false
        permissionQueue = []
        _ = saveSetup()
    }

    func alreadyAsked(_ kind: SetupAccess.Kind) -> Bool {
        if let step = PermissionPlan.Step(rawValue:kind.rawValue) { return grants.requested.contains(step) }
        return promptedAudio.contains(kind)
    }

    func advancePermissions() {
        guard mayEditSetup, !permissionQueue.isEmpty else { return }
        let before = permissionQueue
        permissionQueue.removeAll { !accessChecklist.contains($0) || accessState($0) != .needed }
        if before != permissionQueue && !saveSetup() { permissionQueue = []; return }
        guard let next = permissionQueue.first else { return }
        // AX and Screen Recording can open Settings asynchronously. Wait for
        // an actual grant, even across Quit & Reopen. Never loop a prompt.
        if alreadyAsked(next) { return }
        requestPermission(next,guided:true)
    }

    func requestPermission(_ kind: SetupAccess.Kind, guided: Bool = false) {
        guard configuring, !live, !requesting, !refreshingAccess, !restarting,
              accessChecklist.contains(kind), !interrupted else { return }
        refreshPermissions()
        let state = accessState(kind)
        guard state != .available, state != .restricted else { return }
        if !guided && permissionQueue.first != kind { permissionQueue = [] }
        guard saveSetup() else { permissionQueue = []; return }
        let step = PermissionPlan.Step(rawValue:kind.rawValue)
        let retry = step.map { grants.requested.contains($0) } ?? false
        if let step { grants.requested.insert(step) }
        else { promptedAudio.insert(kind) }
        #if TESTING
        if simulated {
            if state == .needed { simulatedPrompts.append(kind) }
            return
        }
        #endif
        guard !simulated else { return }
        if let step { UserDefaults.standard.set(true,forKey:Self.requestKey(step)) }
        requesting = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.requesting = false }
            guard self.configuring, !self.live, !self.interrupted, self.accessChecklist.contains(kind) else { return }
            if state == .needed { await SetupAccess.request(kind,retry:retry && !guided) }
            self.refreshPermissions()
            if self.configuring && !guided && (retry || state == .denied) && self.accessState(kind) != .available,
               let pane = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_" + kind.pane) {
                NSWorkspace.shared.open(pane)
            }
        }
    }

    #if TESTING
    func simulateAudioAccess(_ state: SetupAccess) {
        precondition(simulated)
        setupAccess = state
    }
    #endif
}

// The main review and the temporary check use the same explicit copy action.
struct CopyFullReplyButton: View {
    let recorder: Recorder
    let id: UUID
    @State private var failed = false
    var body: some View {
        Button(failed ? "Copy failed · Retry" : "Copy full reply") {
            failed = !recorder.copyFullReply(id) { text in
                let board = NSPasteboard.general
                board.clearContents()
                return board.setString(text,forType:.string)
            }
        }
        .font(.caption).buttonStyle(.link)
        .help("Copy included updates and the final answer in order")
    }
}
