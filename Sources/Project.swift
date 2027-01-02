import Foundation
import ServiceManagement

// Only the current project is ever opened for capture or export.
enum ProjectMode: String, Codable {
    case stopped = "Stopped", live = "Recording", paused = "Paused", finished = "Exported"
}

struct Project: Codable, Equatable {
    let id: UUID
    let created: Date
    let legacy: Bool
    var policy: Policy
    var setupFile: SetupFile?
    var audioPreparation: String?
    var mode: ProjectMode = .stopped
    var openAtLogin = false
    var includeEstimates = false
    var excluded: Set<UUID> = []
    // Project-scoped fingerprints only. A later scan must not recreate text
    // the participant deliberately removed.
    var removedChatMessages: Set<String>?
    var completed: Date?

    init(policy: Policy, legacy: Bool = false) {
        self.id = UUID()
        self.created = Date()
        self.legacy = legacy
        self.policy = policy
    }

    var filename: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "DiffData-\(formatter.string(from: created))-\(id.uuidString.prefix(6)).jsonl"
    }
}

struct ProjectStore {
    let root: URL
    private var manifest: URL { root.appendingPathComponent("Current.json") }
    private var folders: URL { root.appendingPathComponent("Projects", isDirectory: true) }

    init(root: URL) throws {
        self.root = root
        try Vault.makePrivate(root)
        try Vault.makePrivate(folders)
    }
    func vault(for project: Project) throws -> Vault {
        try Vault(base: project.legacy ? root : folders.appendingPathComponent(project.id.uuidString, isDirectory: true))
    }
    func load() throws -> Project? {
        if FileManager.default.fileExists(atPath: manifest.path) {
            let attrs = try manifest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
            return try JSONDecoder().decode(Project.self, from: Data(contentsOf: manifest))
        }
        // v0.1 kept a single Entries folder. Leave it in place and never start it silently.
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("Entries").path) {
            var first = Project(policy: Policy(), legacy: true)
            let old = try vault(for: first).all()
            if !old.isEmpty {
                first.excluded = Set(old.filter { $0.method == .docs }.map(\.id))
                try write(first)
                return first
            }
        }
        return nil
    }
    func write(_ project: Project) throws {
        let data = try JSONEncoder().encode(project)
        try data.write(to: manifest, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifest.path)
    }
    func canExport(to url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        return path != base && !path.hasPrefix(base + "/")
    }
    // Check archived projects too, without opening their records. Never
    // follow links or apply Focus expiry to ordinary Write observations.
    func expireFocus(now: Date = Date()) throws -> Set<UUID> {
        let fm = FileManager.default
        var removed = Set<UUID>()
        let projects = try fm.contentsOfDirectory(at:folders,includingPropertiesForKeys:nil)
            .filter { UUID(uuidString:$0.lastPathComponent) != nil }
        for project in projects + [root] {
            let folder = project.appendingPathComponent("Entries")
            guard (try? fm.attributesOfItem(atPath:project.path)[.type] as? FileAttributeType) == .typeDirectory,
                  (try? fm.attributesOfItem(atPath:folder.path)[.type] as? FileAttributeType) == .typeDirectory else { continue }
            for file in try fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil) {
                guard let id = Vault.focusID(file) else { continue }
                let info = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.contentModificationDateKey])
                guard info.isRegularFile == true, info.isSymbolicLink == false,
                      let written = info.contentModificationDate, now.timeIntervalSince(written) >= 7*86400 else { continue }
                try fm.removeItem(at:file)
                removed.insert(id)
            }
        }
        return removed
    }
}

// Only called after the user selects the visible login option in setup, or to remove it.
@MainActor
struct LoginItem {
    let simulated: Bool
    static var approved: Bool { SMAppService.mainApp.status == .enabled }
    private(set) var activeInTests = false

    mutating func apply(_ wanted: Bool) -> String? {
        if simulated { activeInTests = wanted; return nil }
        let service = SMAppService.mainApp
        do {
            if wanted {
                if service.status == .notRegistered { try service.register() }
                if service.status == .requiresApproval { return "Allow DiffData Write in Login Items to resume after a restart." }
                if service.status != .enabled { return "Open at login is unavailable. You can reopen the app manually." }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
            return nil
        } catch {
            return wanted ? "Couldn’t enable Open at Login. Reopen the app after a restart." : "Remove DiffData Write from Login Items in System Settings. Recording is off."
        }
    }
}

// Setup asks only for missing permissions, one at a time. Pure logic so tests never
// present real system prompts or mutate system authorization.
struct PermissionPlan {
    enum Step: String, Hashable, CaseIterable {
        case accessibility, screen
        var service: String { self == .screen ? "ScreenCapture" : "Accessibility" }
        var title: String { self == .screen ? "Screen Recording" : "Accessibility" }
        var resetArguments: [String] { ["reset",service,"org.diffdata.write"] }
        func requestKey(identity: String) -> String { "WriteSetup." + identity + "." + rawValue }
    }
    var requested = Set<Step>()
    func missing(policy: Policy, access: Bool, screens: Bool, preparing: AudioMode? = nil) -> [Step] {
        Step.allCases.filter {
            canRequest($0,policy:policy,access:access,screens:screens,automatic:false,preparing:preparing)
        }
    }
    func canRequest(_ step: Step, policy: Policy, access: Bool, screens: Bool,
                    automatic: Bool, preparing: AudioMode? = nil) -> Bool {
        guard !automatic || !requested.contains(step) else { return false }
        let needs = SetupAccess.requirements(policy,preparing:preparing,whisper:true)
        switch step {
        case .accessibility: return needs.contains(.accessibility) && !access
        case .screen: return needs.contains(.screen) && !screens && (!automatic || access || !needs.contains(.accessibility))
        }
    }
    func next(policy: Policy, access: Bool, screens: Bool, setup: Bool) -> Step? {
        guard setup else { return nil }
        return Step.allCases.first {
            canRequest($0,policy:policy,access:access,screens:screens,automatic:true)
        }
    }
}

// macOS can terminate the app from the permission dialog. Keep unconfirmed setup
// apart from Current.json so a relaunch cannot authorize new sources or recording.
struct PendingSetup: Codable, Equatable {
    let projectID: UUID?
    let policy: Policy
    let openAtLogin: Bool
    let includeEstimates: Bool
    let requireGrants: Bool
    let requestOnInstall: Bool
    var identityChanged: Bool? = nil
    // Scope excluded at reinstall. Only a later user selection can check it.
    var screenNotSelectedAtReinstall: Bool? = nil
    var testKind: TestKind? = nil
    var setupFile: SetupFile? = nil
    var audioPreparation: String? = nil
    var remainingPermissions: [SetupAccess.Kind]? = nil
    var reviewedAgentGroup: Bool? = nil
}

extension ProjectStore {
    private var pendingURL: URL { root.appendingPathComponent("PendingSetup.json") }
    func savePending(_ draft: PendingSetup) throws {
        try JSONEncoder().encode(draft).write(to:pendingURL,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:pendingURL.path)
    }
    func pending(for project: Project?) -> PendingSetup? {
        guard project?.mode != .live,
              let a = try? pendingURL.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
              a.isRegularFile == true, a.isSymbolicLink != true,
              let data = try? Data(contentsOf:pendingURL),
              let draft = try? JSONDecoder().decode(PendingSetup.self,from:data),
              draft.projectID == project?.id else { return nil }
        return draft
    }
    func clearPending() { try? FileManager.default.removeItem(at:pendingURL) }
}
