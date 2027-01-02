import SwiftUI
import AppKit
import Darwin

@main
struct WriteApp: App {
    @StateObject private var session: WriteSession
    private var recorder: Recorder { session.current }
    @Environment(\.openWindow) private var openWindow
    init() {
        umask(0o077)
        if CommandLine.arguments.dropFirst().first == "--codex-reply-hook" {
            CodexHookInbox.run()
            exit(0)
        }
        if let flag = CommandLine.arguments.dropFirst().first, ["--install-codex-hooks","--remove-codex-hooks"].contains(flag) {
            let root = Tool.codex.path.deletingLastPathComponent()
            do {
                try CodexHookInbox.install(executable:Bundle.main.executablePath ?? CommandLine.arguments[0],
                                           config:root.appendingPathComponent("hooks.json"),remove:flag == "--remove-codex-hooks")
                print(flag == "--install-codex-hooks" ? "Codex hooks registered. Review and trust DiffData’s commands in /hooks." : "DiffData Codex hooks removed.")
                exit(0)
            } catch {
                print("Unable to update Codex hooks; existing configuration was not replaced.")
                exit(1)
            }
        }
        if let command = CommandLine.arguments.dropFirst().first, ["--report","--replay"].contains(command) {
            guard CommandLine.arguments.count == 2 else { exit(2) }
            let reports = CaptureTest.reports(base:Vault.base)
            guard !reports.isEmpty else {
                print("No usable capture test. Run ./start --diagnose and complete a test first.")
                exit(1)
            }
            var succeeded = true
            for (i,report) in reports.enumerated() {
                if i > 0 { print() }
                print(report.text)
                if command == "--replay" {
                    do { print(try report.replayText()) }
                    catch {
                        print("Replay failed while validating the test data or writing the temporary export.")
                        succeeded = false
                    }
                }
            }
            exit(succeeded ? 0 : 1)
        }
        if CommandLine.arguments.contains("--prepare-update") {
            exit(Self.prepareUpdate() ? 0 : 1)
        }
        if CommandLine.arguments.contains("--check") {
            let standard = checkBundle()
            let retry = checkVisionRetry()
            if standard && retry { print("CHECK PASSED"); exit(0) }
            print("CHECK FAILED")
            exit(1)
        }
        let options = Options(Array(CommandLine.arguments.dropFirst()))
        let model = Recorder(options: options)
        // A login launch can restore only the menu bar. Don't rely on window appearance.
        DispatchQueue.main.async { model.appear() }
        _session = StateObject(wrappedValue: WriteSession(model))
    }
    // Only the installed, paused copy of this app can be closed for its update.
    private static func prepareUpdate() -> Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/DiffData Write.app")
        let targets = NSRunningApplication.runningApplications(withBundleIdentifier:"org.diffdata.write").filter {
            $0.processIdentifier != getpid() && !$0.isTerminated
        }
        if targets.isEmpty { return true }
        guard targets.count == 1, let old = targets.first,
              old.bundleURL?.standardizedFileURL.path == path.standardizedFileURL.path else { return false }
        let manifest = Vault.base.appendingPathComponent("Current.json")
        // A first-run setup might not have created a project yet.
        if FileManager.default.fileExists(atPath:manifest.path) {
            guard let data = try? Data(contentsOf:manifest), let state = try? JSONDecoder().decode(Project.self,from:data),
                  state.mode != .live else { return false }
        }
        guard old.terminate() else { return false }
        let limit = Date().addingTimeInterval(6)
        while !old.isTerminated && Date() < limit {
            RunLoop.current.run(until:Date().addingTimeInterval(0.1))
        }
        return old.isTerminated
    }
    var body: some Scene {
        Window("DiffData Write", id: "writing") {
            Dashboard(r: recorder, navigate: navigate)
                .id(ObjectIdentifier(recorder))
        }.defaultSize(width: 600, height: 625)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Show DiffData Write") { show() }.keyboardShortcut("0")
                Button(recorder.navigationTitle, action: navigate).disabled(!recorder.canNavigate)
                if recorder.activeProject {
                    Button("Export project…") { export() }.keyboardShortcut("e")
                        .disabled(!recorder.canExport || recorder.configuring)
                }
            }
            CommandGroup(replacing: .appTermination) {
                Button("Quit DiffData Write") { quit() }.keyboardShortcut("q")
            }
        }
        MenuBarExtra {
            Text("DiffData Write · " + (recorder.interrupted ? "Suspended" : recorder.modeLabel))
            Text(InstalledBuild.label)
            if recorder.diagnosticMode && recorder.live { Button("Stop test") { recorder.stop(); show() } }
            if recorder.activeProject {
                Text("\(recorder.reviewRecords.count) saved on this Mac")
                if recorder.live && recorder.partial { Text(recorder.status) }
                if let shared = recorder.shared {
                    Text(recorder.sharedStatus ?? "Shared capture")
                    if !shared.started {
                        Button("Start here · " + shared.source.rawValue) { recorder.startSharedHere() }
                            .disabled(shared.task != nil)
                    }
                    Button(shared.started ? "Stop shared capture" : "Cancel shared capture") { recorder.stopShared() }
                } else if !recorder.sharedChoices.isEmpty {
                    if let status = recorder.sharedStatus { Text(status) }
                    Button("Shared capture…") { show(); recorder.showingSharedSetup = true }
                }
                if let audio = recorder.audio {
                    Text(recorder.audioStatus ?? audio.title)
                    Button("Finish transcription") { recorder.finishAudio() }.disabled(audio.finishing)
                } else if recorder.canTranscribe {
                    if let status = recorder.callStatus { Text(status) }
                    if recorder.canRetryCall { Button("Retry automatic calls") { recorder.retryCalls() } }
                    Button("Transcribe audio…") { show(); recorder.showingAudioSetup = true }
                }
                Divider()
                Button("Export project…") { export() }.disabled(!recorder.canExport || recorder.configuring)
                if !recorder.configuring {
                    Button(recorder.live ? "Pause" : "Resume") {
                        if recorder.live { recorder.pause() } else { recorder.start() }
                    }.disabled(recorder.interrupted)
                    if recorder.mode != .stopped { Button("Stop") { recorder.stop() } }
                }
            }
            Button("Open DiffData Write…") { show() }
            Button(recorder.navigationTitle, action: navigate).disabled(!recorder.canNavigate)
            Divider()
            Button(recorder.live ? (recorder.diagnosticMode ? "Stop test and quit" : "Pause and Quit") : "Quit DiffData Write") { quit() }
        } label: {
            if let shared = recorder.shared {
                Label((recorder.audio == nil ? "Write · " : "Transcribing + ") +
                      (shared.started ? "Capturing " : "Choose ") + shared.source.rawValue,
                      systemImage:shared.started ? "record.circle.fill" : "scope").labelStyle(.titleAndIcon)
            } else if let audio = recorder.audio {
                Label("Transcribing · " + audio.title, systemImage:"record.circle.fill").labelStyle(.titleAndIcon)
            } else {
                Label("DiffData · " + recorder.modeLabel, systemImage: recorder.live ? "record.circle.fill" : recorder.mode == .paused ? "pause.circle" : "pencil.circle")
            }
        }
    }
    private func navigate() {
        session.navigate()
        show()
    }
    private func export() {
        recorder.export()
        if recorder.error != nil || recorder.mode == .finished { show() }
    }
    private func quit() {
        if recorder.mode == .live { recorder.pause() }
        NSApp.terminate(nil)
    }
    private func show() {
        openWindow(id: "writing")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
