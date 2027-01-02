import AppKit
import AVFoundation
import ScreenCaptureKit

enum AudioMode: String, CaseIterable {
    case safari = "Safari playback"
    case meet = "Google Meet in Safari"
    case voice = "Mic only"
    // Keep the serialized choices from earlier projects.
    var title: String {
        switch self {
        case .safari: return "App playback"
        case .meet: return "Voice call"
        case .voice: return rawValue
        }
    }
    var usesApp: Bool { self != .voice }
    var usesMic: Bool { self != .safari }
    func accepts(_ track: AudioOrigin.Track, app: CallApp) -> Bool {
        track == .microphone ? usesMic : usesApp && track == app.track
    }
}

// Keep the call identifier in memory only. Never derive mute state from audio activity.
// The labels are actions, so "Turn on" means currently muted.
struct MeetState: Equatable {
    let call: String
    let unmuted: Bool
    static func callID(_ url: URL?) -> String? {
        guard let url, url.scheme == "https", url.host?.lowercased() == "meet.google.com",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              url.path.range(of:#"^/[a-z]{3}-[a-z]{4}-[a-z]{3}/?$"#,options:.regularExpression) != nil else { return nil }
        return String(url.path.prefix(13))
    }
    enum Action { case leave, mute, unmute }
    static func action(_ label: String) -> Action? {
        let value = label.lowercased().components(separatedBy:"(")[0].trimmingCharacters(in:.whitespacesAndNewlines)
        switch value {
        case "leave call", "leave the call", "leave meeting": return .leave
        case "turn off microphone", "mute microphone", "mute your microphone": return .mute
        case "turn on microphone", "unmute microphone", "unmute your microphone": return .unmute
        default: return nil
        }
    }
}

struct AudioBlock {
    let track: AudioOrigin.Track
    let time: Date
    let samples: [Float]
}

// Hold at most one short polling interval. Require the same joined call at
// both ends, and a confirmed open mic at both ends for the local channel.
struct MeetGate {
    private var state: MeetState
    private var since: Date
    private let joined: Date
    private var micOpenSince: Date
    private var held = [AudioBlock]()
    private var samples = 0
    init(_ initial: MeetState, at time: Date) {
        state = initial; since = time; joined = time; micOpenSince = time
    }
    var unmuted: Bool { state.unmuted }
    func sameCall(_ other: MeetState) -> Bool { state.call == other.call }
    mutating func hold(_ block: AudioBlock) {
        // An audio packet can start before a poll but arrive just after it.
        // Keep that packet unless it straddles startup or an unmute.
        guard block.time >= joined, block.track != .microphone || (state.unmuted && block.time >= micOpenSince),
              samples + block.samples.count <= 3 * SpeechPCM.rate else { return }
        held.append(block)
        samples += block.samples.count
    }
    mutating func confirm(_ next: MeetState?, at time: Date) throws -> [AudioBlock] {
        defer { held.removeAll(keepingCapacity:true); samples = 0 }
        guard let next, next.call == state.call, (0...1.5).contains(time.timeIntervalSince(since)) else {
            throw AudioIssue("Lost the joined call or its controls. Unverified audio was discarded.")
        }
        if next.unmuted && !state.unmuted { micOpenSince = time }
        state = next
        since = time
        return held.filter { $0.track != .microphone || next.unmuted }
    }
}

// Both paths convert on the serial queue. Never hand the main actor a
// framework-owned buffer, or let microphone callbacks wait for decoding.
private final class AudioInput: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label:"org.diffdata.write.pcm",qos:.userInitiated)
    private let playback = SpeechPCM(), mic = SpeechPCM()
    private let slots = DispatchSemaphore(value:100)
    private var failed = false
    private var microphone: AVAudioEngine?
    private var deviceSession: AVCaptureSession?
    private var silentFrames = 0
    private var sawSignal = false
    private let micSlots = DispatchSemaphore(value:12)
    let event: @MainActor (Result<AudioBlock,AudioIssue>) -> Void
    let client: CallApp
    init(_ client: CallApp, _ event: @escaping @MainActor (Result<AudioBlock,AudioIssue>) -> Void) {
        self.client = client
        self.event = event
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, sampleBuffer.dataReadiness == .ready,
              sampleBuffer.numSamples > 0 else { return }
        receive(client.track,at:Date()) { try playback.read(sampleBuffer) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.event(.failure(AudioIssue("App audio stopped. Check Screen & System Audio Recording access."))) }
    }
    private func receive(_ track: AudioOrigin.Track, at end: Date, read: () throws -> [Float]) {
        guard !failed else { return }
        do {
            let pcm = try read()
            guard !pcm.isEmpty else { return }
            guard slots.wait(timeout:.now()) == .success else { throw AudioIssue("Audio processing fell behind. Transcription stopped.") }
            let time = end.addingTimeInterval(-Double(pcm.count) / Double(SpeechPCM.rate))
            let block = AudioBlock(track:track,time:time,samples:pcm)
            DispatchQueue.main.async {
                defer { self.slots.signal() }
                self.event(.success(block))
            }
        } catch {
            failed = true
            let label = track == .microphone ? "Microphone" : client.name
            let issue = AudioIssue("\(label) input stopped. \(error.localizedDescription)")
            DispatchQueue.main.async { self.event(.failure(issue)) }
        }
    }
    func startMicrophone() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void,Error>) in
            queue.async {
                do {
                    let engine = AVAudioEngine()
                    let node = engine.inputNode
                    let hardware = node.inputFormat(forBus:0), format = node.outputFormat(forBus:0)
                    guard hardware.channelCount > 0, hardware.sampleRate > 0,
                          format.channelCount > 0, format.sampleRate >= 8000 else { throw AudioIssue.format }
                    node.installTap(onBus:0,bufferSize:1024,format:format) { [weak self] buffer,_ in
                        guard let self, buffer.frameLength > 0 else { return }
                        let end = Date()
                        guard micSlots.wait(timeout:.now()) == .success else {
                            DispatchQueue.main.async { self.event(.failure(AudioIssue("Microphone processing fell behind."))) }
                            return
                        }
                        // Own the samples before the tap returns. The audio engine
                        // can recycle its storage as soon as that callback ends.
                        guard let copy = AVAudioPCMBuffer(pcmFormat:buffer.format,frameCapacity:buffer.frameLength) else {
                            micSlots.signal()
                            return
                        }
                        copy.frameLength = buffer.frameLength
                        for (dst,src) in zip(UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList),
                                             UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)) {
                            if let d = dst.mData, let s = src.mData {
                                memcpy(d,s,Int(min(dst.mDataByteSize,src.mDataByteSize)))
                            }
                        }
                        queue.async {
                            defer { self.micSlots.signal() }
                            guard self.microphone != nil else { return }
                            self.receive(.microphone,at:end) {
                                let pcm = try self.mic.read(copy)
                                if !self.sawSignal {
                                    self.sawSignal = pcm.contains { $0 != 0 }
                                    self.silentFrames += pcm.count
                                    if !self.sawSignal && self.silentFrames >= 2 * SpeechPCM.rate {
                                        try self.retryDefaultMic()
                                    }
                                }
                                return pcm
                            }
                        }
                    }
                    engine.prepare()
                    do { try engine.start() }
                    catch { node.removeTap(onBus:0); throw error }
                    self.microphone = engine
                    c.resume()
                } catch {
                    c.resume(throwing:AudioIssue("Couldn’t start the default microphone. Check your input device and microphone access."))
                }
            }
        }
    }
    // Some audio routes deliver continuous digital zero from the engine.
    // Retry the same default mic once with an explicit PCM output format.
    private func retryDefaultMic() throws {
        microphone?.inputNode.removeTap(onBus:0)
        microphone?.stop()
        microphone = nil
        let session = AVCaptureSession(), output = AVCaptureAudioDataOutput()
        guard let mic = AVCaptureDevice.default(for:.audio) else { throw AudioIssue.format }
        let input = try AVCaptureDeviceInput(device:mic)
        guard session.canAddInput(input) else { throw AudioIssue.format }
        session.addInput(input)
        output.audioSettings = [AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:Double(SpeechPCM.rate),
            AVNumberOfChannelsKey:1,AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,
            AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false]
        guard session.canAddOutput(output) else { throw AudioIssue.format }
        session.addOutput(output)
        output.setSampleBufferDelegate(self,queue:queue)
        session.startRunning()
        guard session.isRunning else { throw AudioIssue("No input. Check the default microphone in Sound settings.") }
        deviceSession = session
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard deviceSession != nil, sample.isValid, sample.dataReadiness == .ready, sample.numSamples > 0 else { return }
        receive(.microphone,at:Date()) { try mic.read(sample) }
    }
    func stopMicrophone() {
        queue.async {
            self.microphone?.inputNode.removeTap(onBus:0)
            self.microphone?.stop()
            self.microphone = nil
            self.deviceSession?.stopRunning()
            self.deviceSession = nil
        }
    }
}

@MainActor final class AudioSession {
    enum Phase { case preparing, listening, finishing, ended }
    let id = UUID()
    let mode: AudioMode
    private let speech = LocalSpeech()
    private var speakers: CallSpeakers?
    private var labeling: Task<Void,Never>?
    private var phase = Phase.preparing
    private var startup: Task<Void,Never>?
    private var monitor: Task<Void,Never>?
    private var input: AudioInput?
    private var stream: SCStream?
    private var target: NSRunningApplication?
    private var reader: CallReader?
    private var gate: MeetGate?
    private var lostControls: Date?
    private var playbackCuts: SpeechCuts
    private var micCuts = SpeechCuts(.microphone)
    let client: CallApp
    let automatic: Bool
    private(set) var callKey: CallKey?
    var title: String {
        switch mode {
        case .meet: return client.callName + (automatic ? " · Auto" : "")
        case .safari: return client.name + " playback"
        case .voice: return mode.title
        }
    }
    private var pending = [SpeechClip]()
    private var decoding = false
    private var began = Date.distantPast
    private var lastBlock = [AudioOrigin.Track:Date]()
    private var heard = [AudioOrigin.Track:Date]()
    private var micPeak: Float?
    private var recentPeak: Float = 0
    private func micLevel(_ peak: Float) -> String {
        peak > 0 ? "\(Int((20 * log10(peak)).rounded())) dBFS" : "no signal"
    }
    private var saved = 0
    private var draining = false
    private var endMessage: String?
    var changed: ((String) -> Void)?
    var preview: ((String?) -> Void)?
    var store: ((Entry) -> Bool)?
    var ended: ((String) -> Void)?
    var finishing: Bool { phase == .finishing }
    private(set) var failed = false

    init(_ mode: AudioMode, client: CallApp = .safari, detected: CallKey? = nil, reader: CallReader? = nil) {
        self.mode = mode
        self.client = client
        self.playbackCuts = SpeechCuts(client.track)
        #if !TESTING
        if mode == .meet, let url = CallSpeakers.bundled { speakers = CallSpeakers(url:url) }
        #endif
        self.automatic = detected != nil
        self.callKey = detected
        self.reader = reader
    }
    private struct CallChanged: Error {}
    func start() {
        changed?("Checking on-device English recognition…")
        startup = Task { [weak self] in
            guard let self else { return }
            do { try await open() }
            catch is CancellationError { return }
            catch is CallChanged { cancel("The call changed during setup. Watching for joined calls.") }
            catch let issue as AudioIssue { failed = true; cancel(issue.message) }
            catch { failed = true; cancel("Unable to start \(client.name) audio. Check Screen & System Audio Recording and reopen the app.") }
        }
    }

    private func open() async throws {
        try await speech.prepare(allowPrompt:!automatic)
        try Task.checkCancellation()
        if mode.usesApp {
            guard let app = client.running.first(where:{ callKey == nil || $0.processIdentifier == callKey?.pid }) else {
                throw AudioIssue("Open \(client.name) and try again.")
            }
            target = app
            if mode == .meet {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary
                guard automatic ? AXIsProcessTrusted() : AXIsProcessTrustedWithOptions(options) else {
                    throw AudioIssue("Allow Accessibility to check call controls.")
                }
                if reader == nil { reader = CallReader(client,pid:app.processIdentifier) }
            }
            guard CGPreflightScreenCaptureAccess() || (!automatic && CGRequestScreenCaptureAccess()) else {
                throw AudioIssue("Allow Screen & System Audio Recording for DiffData Write. Reopen if requested, then start again.")
            }
        }
        try Task.checkCancellation()
        if mode.usesMic {
            changed?("Checking microphone access…")
            if !automatic && AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for:.audio)
            }
            try Task.checkCancellation()
            guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
                throw AudioIssue("Allow Microphone for DiffData Write in Privacy & Security.")
            }
        }
        let source = AudioInput(client) { [weak self] result in
            guard let self, phase == .listening || phase == .preparing else { return }
            switch result {
            case .failure(let issue): failed = true; cancel(issue.message)
            case .success(let block): receive(block)
            }
        }
        input = source
        if let reader, let target {
            let initial = await reader.read(following:callKey?.call).single(for:client)
            try Task.checkCancellation()
            guard let initial, callKey == nil || callKey?.call == initial.call else {
                if automatic { throw CallChanged() }
                throw AudioIssue("Couldn’t verify one joined call for \(client.callName). Show its English mute and leave buttons, or use App playback without the mic.")
            }
            callKey = CallKey(app:client,pid:target.processIdentifier,call:initial.call)
            armMeeting(initial,at:Date())
        }
        // ScreenCaptureKit can take time to connect. Hold early mic packets
        // only after verifying the join, and recheck mute before using any.
        if mode.usesMic {
            try await source.startMicrophone()
            if Task.isCancelled { source.stopMicrophone(); throw CancellationError() }
        }
        if let target {
            changed?("Connecting to \(client.name) audio…")
            let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:false)
            try Task.checkCancellation()
            guard let app = content.applications.first(where:{
                $0.bundleIdentifier == client.bundleID && $0.processID == target.processIdentifier
            }), let display = content.displays.first else { throw AudioIssue("No audio source found. Open a \(client.name) window and retry.") }
            // This is an allowlist. Never fall back to whole-system audio.
            // Register only audio output. No screen buffers or file recorder.
            let filter = SCContentFilter(display:display,including:[app],exceptingWindows:[])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.sampleRate = SpeechPCM.rate
            config.channelCount = 1
            config.excludesCurrentProcessAudio = true
            config.width = 2; config.height = 2
            config.minimumFrameInterval = CMTime(value:1,timescale:1)
            let capture = SCStream(filter:filter,configuration:config,delegate:source)
            try capture.addStreamOutput(source,type:.audio,sampleHandlerQueue:source.queue)
            stream = capture
            try await capture.startCapture()
            if Task.isCancelled { try? await capture.stopCapture(); throw CancellationError() }
        }
        if let reader {
            let state = await reader.read(following:callKey?.call).single
            try Task.checkCancellation()
            guard confirmOpening(state,at:Date()) else {
                if automatic { throw CallChanged() }
                throw AudioIssue("The call changed during setup. Start again.")
            }
        } else {
            began = Date()
            phase = .listening
        }
        listen()
    }

    func armMeeting(_ initial: MeetState, at time: Date) {
        guard phase == .preparing, mode == .meet else { return }
        began = time
        gate = MeetGate(initial,at:time)
    }

    func confirmOpening(_ next: MeetState?, at time: Date) -> Bool {
        guard phase == .preparing, let next, gate?.sameCall(next) == true else { return false }
        // Respect the normal 1.5-second verification limit even on a cold start.
        // If it elapsed, discard the initial batch and begin at this fresh check.
        let opening = try? gate?.confirm(next,at:time)
        if opening == nil { armMeeting(next,at:time) }
        phase = .listening
        for block in opening ?? [] { accept(block) }
        return true
    }

    private func listen() {
        update()
        monitor = Task { [weak self] in
            while let self, !Task.isCancelled, phase == .listening {
                do { try await Task.sleep(for:.milliseconds(mode == .meet ? 300 : 700)) } catch { return }
                guard phase == .listening else { return }
                if target?.isTerminated == true { finish("\(client.name) closed."); return }
                if let reader {
                    guard AXIsProcessTrusted() && CGPreflightScreenCaptureAccess() &&
                          AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
                        cancel("Call access is unavailable. Audio stopped.")
                        return
                    }
                    let next = await reader.read(following:callKey?.call).single
                    guard phase == .listening else { return }
                    confirmMeet(next,at:Date())
                }
                let now = Date()
                guard phase == .listening else { return }
                if mode.usesMic && now.timeIntervalSince(lastBlock[.microphone] ?? began) > 5 {
                    failed = true; finish("The microphone stopped delivering audio."); return
                }
                for (track,at) in lastBlock where now.timeIntervalSince(at) > 1 {
                    flush(track)
                }
                update()
            }
        }
    }

    func receive(_ block: AudioBlock) {
        guard mode.accepts(block.track,app:client), block.time >= began else { return }
        if phase == .preparing {
            gate?.hold(block)
            return
        }
        guard phase == .listening else { return }
        lastBlock[block.track] = block.time
        if mode == .meet { gate?.hold(block) } else { accept(block) }
    }
    func confirmMeet(_ next: MeetState?, at time: Date) {
        guard phase == .listening, mode == .meet else { return }
        // Some browsers rebuild the toolbar on a tab change. Discard the
        // entire unverified interval. Resume only after checking the exact
        // same call again, with fresh mute and speech boundaries.
        if let since = lostControls {
            if let next, next.call == callKey?.call, (0...4).contains(time.timeIntervalSince(since)) {
                gate = MeetGate(next,at:time)
                lostControls = nil
                update()
            } else if next != nil || !(0...4).contains(time.timeIntervalSince(since)) {
                finish("Call ended or controls unavailable.")
            }
            return
        }
        do {
            let open = gate?.unmuted == true
            let blocks = try gate?.confirm(next,at:time) ?? []
            if open && gate?.unmuted != true { flush(.microphone) }
            for block in blocks { accept(block) }
        } catch {
            if automatic && next == nil {
                gate = nil
                lostControls = time
                flush(client.track); flush(.microphone)
                update()
            } else { finish(error.localizedDescription) }
        }
    }
    private func accept(_ block: AudioBlock) {
        guard phase == .listening || phase == .finishing else { return }
        if block.track == .microphone {
            let peak = block.samples.reduce(Float(0)) { max($0,abs($1)) }
            micPeak = max(micPeak ?? 0,peak)
            recentPeak = max(recentPeak,peak)
            if peak > 0.0004 { heard[block.track] = block.time }
        } else if block.samples.contains(where:{ abs($0) > 0.008 }) { heard[block.track] = block.time }
        let clips = block.track != .microphone ? playbackCuts.add(block.samples,at:block.time) : micCuts.add(block.samples,at:block.time)
        for clip in clips { enqueue(clip) }
    }
    private func flush(_ track: AudioOrigin.Track) {
        let clip = track != .microphone ? playbackCuts.finish() : micCuts.finish()
        if let clip { enqueue(clip) }
    }
    private func enqueue(_ clip: SpeechClip) {
        guard phase != .ended else { return }
        guard pending.count < 12 else { failed = true; cancel("The recognizer fell behind. Transcription stopped. Try local Whisper."); return }
        pending.append(clip)
        pump()
    }
    private func pump() {
        guard !decoding, phase != .ended else { return }
        guard !pending.isEmpty else {
            if phase == .finishing && draining {
                let result = saved == 0 ? "No speech saved." :
                    "\(saved) speech segment\(saved == 1 ? "" : "s") saved for review."
                let signal = micPeak.map { "Mic peak · \(micLevel($0))." }
                cancel([endMessage,result,signal].compactMap { $0 }.joined(separator:" "))
            }
            return
        }
        decoding = true
        let clip = pending.removeFirst()
        let done: (Result<String,AudioIssue>) -> Void = { [weak self] result in
            guard let self, phase != .ended else { return }
            switch result {
            case .failure(let issue): failed = true; cancel(issue.message); return
            case .success(let text):
                let entry = clip.entry(text,session:id,engine:speech.engine,app:mode.usesApp ? client : nil)
                if let entry, clip.track != .microphone, let speakers {
                    labeling = Task { [weak self] in
                        let speaker = await speakers.label(clip.samples)
                        guard !Task.isCancelled else { return }
                        self?.complete(entry,speaker:speaker)
                    }
                } else { complete(entry,speaker:nil) }
            }
        }
        #if TESTING
        if let simulatedDecoder { simulatedDecoder(clip,done); return }
        #endif
        speech.decode(clip,done:done)
    }
    private func complete(_ value: Entry?, speaker: Int?) {
        guard phase != .ended else { return }
        labeling = nil
        decoding = false
        if var entry = value {
            entry.audio?.speaker = speaker
            if store?(entry) == true {
                saved += 1
                let label = speaker.map { "Speaker \($0) · " } ?? ""
                preview?("\(entry.audio?.displayLabel ?? entry.source) · \(label)\(entry.text.prefix(150))")
            }
        }
        pump()
    }
    private func update() {
        guard phase == .listening else { return }
        if lostControls != nil {
            changed?(CallApp.primary.contains(client.application)
                ? "Transcription paused. Return to the call tab so Write can check mute and leave."
                : "Waiting for call controls. Discarding unverified audio…")
            return
        }
        func level(_ track: AudioOrigin.Track) -> String {
            if track == .microphone && mode == .meet && gate?.unmuted != true { return "muted in call" }
            if Date().timeIntervalSince(heard[track] ?? .distantPast) < 1.6 { return "hearing audio" }
            if Date().timeIntervalSince(lastBlock[track] ?? .distantPast) > 2 { return "waiting for input" }
            return "quiet"
        }
        var parts = [String]()
        if mode.usesApp { parts.append("\(client.name) \(level(client.track))") }
        if mode.usesMic {
            var state = level(.microphone)
            if micPeak != nil && (mode != .meet || gate?.unmuted == true) {
                state += " (\(micLevel(recentPeak)))"
            }
            parts.append("Mic \(state)")
            recentPeak = 0
        }
        parts.append(decoding ? "Transcribing…" : "\(saved) saved")
        changed?(parts.joined(separator:" · "))
    }
    private func disconnect() {
        monitor?.cancel(); monitor = nil
        startup?.cancel(); startup = nil
        input?.stopMicrophone()
        input = nil
        if let stream { stream.stopCapture(completionHandler:nil) }
        stream = nil; target = nil; reader = nil; gate = nil
    }
    // Explicit Finish drains accepted clips. A project pause, quit, interruption
    // or write failure invalidates both the queue and in-flight results instead.
    func finish(_ message: String? = nil) {
        if phase == .preparing { cancel("Transcription cancelled."); return }
        guard phase == .listening else { return }
        phase = .finishing
        endMessage = message
        let finalReader = message == nil ? reader : nil
        let finalGate = gate
        disconnect()
        changed?("Audio off · finishing the last speech segments…")
        if let finalReader, var finalGate {
            // Stop the devices first. Only release the last buffered interval
            // if the same app still confirms the call and mute state at Finish.
            let room = callKey?.call
            monitor = Task { [weak self] in
                let next = await finalReader.read(following:room).single
                guard let self, phase == .finishing, !Task.isCancelled else { return }
                if let blocks = try? finalGate.confirm(next,at:Date()) {
                    for block in blocks { accept(block) }
                }
                drain()
            }
        } else { drain() }
    }
    private func drain() {
        guard phase == .finishing else { return }
        flush(client.track); flush(.microphone)
        draining = true
        pump()
    }
    func cancel(_ message: String = "Transcription stopped. Pending audio was discarded.") {
        guard phase != .ended else { return }
        phase = .ended
        disconnect()
        labeling?.cancel()
        labeling = nil
        speakers = nil
        speech.cancel()
        pending.removeAll()
        playbackCuts = SpeechCuts(client.track); micCuts = SpeechCuts(.microphone)
        preview?(nil)
        ended?(message)
    }
    #if TESTING
    func useTestEngine(_ folder: URL) {
        speech.useTestEngine(folder)
        let url = folder.deletingLastPathComponent().appendingPathComponent("wespeaker.mlmodelc")
        if mode == .meet, FileManager.default.fileExists(atPath:url.path) { speakers = CallSpeakers(url:url) }
    }
    var simulatedDecoder: ((SpeechClip, @escaping (Result<String,AudioIssue>) -> Void) -> Void)?
    func simulate(at time: Date, meeting: MeetState? = nil) {
        began = time; phase = .listening
        gate = meeting.map { MeetGate($0,at:time) }
        update()
    }
    #endif
}
