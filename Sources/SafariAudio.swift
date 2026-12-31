import AppKit
import AVFoundation
import ScreenCaptureKit

enum AudioMode: String, CaseIterable {
    case safari = "Safari playback"
    case meet = "Google Meet in Safari"
    case voice = "Mic only"
    var usesSafari: Bool { self != .voice }
    var usesMic: Bool { self != .safari }
    func accepts(_ track: AudioOrigin.Track) -> Bool { track == .safari ? usesSafari : usesMic }
}

// Keep the call identifier in memory only. A change of tab or meeting ends
// the session. The labels are actions, so "Turn on" means currently muted.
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

// Only inspect the selected Safari window, its top-level URL and button
// labels on a verified Meet page. Never request text, participants or captions.
private actor MeetReader {
    private let app: AXUIElement
    private var cached: (window:AXUIElement, page:AXUIElement, leave:AXUIElement, mic:AXUIElement)?
    init(pid: pid_t) {
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.10)
    }
    private func button(_ item: AXUIElement) -> MeetState.Action? {
        guard item.attr("AXEnabled") as? Bool != false, item.attr("AXHidden") as? Bool != true else { return nil }
        for key in ["AXDescription","AXTitle","AXHelp"] {
            if let label = item.string(key), let action = MeetState.action(label) { return action }
        }
        return nil
    }
    func read() -> MeetState? {
        guard AXIsProcessTrusted(), let window = app.child("AXMainWindow") ?? app.child("AXFocusedWindow") else { return nil }
        let document = window.url("AXDocument")
        let expected = MeetState.callID(document)
        if document != nil && expected == nil { return nil }
        if let cached, let expected, CFEqual(cached.window,window),
           MeetState.callID(cached.page.url("AXURL")) == expected,
           button(cached.leave) == .leave, let mic = button(cached.mic), mic != .leave {
            return MeetState(call:expected,unmuted:mic == .mute)
        }
        cached = nil
        let limit = DispatchTime.now() + .milliseconds(800)
        var queue = [window], index = 0
        var page: AXUIElement?, leave: AXUIElement?, mic: AXUIElement?
        var call: String?
        while index < queue.count && index < 1200 && DispatchTime.now() < limit {
            let node = queue[index]
            index += 1
            guard let role = node.string("AXRole") else { continue }
            if role == "AXWebArea" {
                if page != nil { continue } // never descend into embedded frames
                guard let id = MeetState.callID(node.url("AXURL")), expected == nil || id == expected else { return nil }
                call = id
                page = node
                queue = []; index = 0
            } else if role == "AXButton", page != nil {
                if let action = button(node) {
                    if action == .leave { leave = node } else { mic = node }
                    if let call, let page, let leave, let mic, let action = button(mic), action != .leave {
                        cached = (window,page,leave,mic)
                        return MeetState(call:call,unmuted:action == .mute)
                    }
                }
                continue
            } else if !Self.shouldDescend(role) {
                continue
            }
            if let children = node.attr("AXChildren") as? [AXUIElement] {
                queue.append(contentsOf:children.prefix(max(0,1200-queue.count)))
            }
        }
        return nil
    }
    // In Safari the selected web area lives *inside* an AXTabGroup.
    // A different group contains the tab bar. Skip individual tab buttons.
    static func shouldDescend(_ role: String) -> Bool {
        !["AXToolbar","AXRadioButton","AXTab","AXStaticText","AXTextArea","AXTextField","AXMenu","AXLink","AXImage"].contains(role)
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
            throw AudioIssue("Meet controls or the call changed. Transcription ended. Keep the joined Meet tab selected in Safari.")
        }
        if next.unmuted && !state.unmuted { micOpenSince = time }
        state = next
        since = time
        return held.filter { $0.track == .safari || next.unmuted }
    }
}

// Both paths convert on the serial queue. Never hand the main actor a
// framework-owned buffer, or let microphone callbacks wait for decoding.
private final class AudioInput: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label:"org.diffdata.write.pcm",qos:.userInitiated)
    private let safari = SpeechPCM(), mic = SpeechPCM()
    private let slots = DispatchSemaphore(value:100)
    private var failed = false
    private var microphone: AVAudioEngine?
    private var deviceSession: AVCaptureSession?
    private var silentFrames = 0
    private var sawSignal = false
    private let micSlots = DispatchSemaphore(value:12)
    let event: @MainActor (Result<AudioBlock,AudioIssue>) -> Void
    init(_ event: @escaping @MainActor (Result<AudioBlock,AudioIssue>) -> Void) { self.event = event }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, sampleBuffer.dataReadiness == .ready,
              sampleBuffer.numSamples > 0 else { return }
        receive(.safari,at:Date()) { try safari.read(sampleBuffer) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.event(.failure(AudioIssue("Safari audio stopped. Check Screen & System Audio Recording access."))) }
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
            let label = track == .safari ? "Safari" : "Microphone"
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
    private var phase = Phase.preparing
    private var startup: Task<Void,Never>?
    private var monitor: Task<Void,Never>?
    private var input: AudioInput?
    private var stream: SCStream?
    private var safari: NSRunningApplication?
    private var reader: MeetReader?
    private var gate: MeetGate?
    private var safariCuts = SpeechCuts(.safari), micCuts = SpeechCuts(.microphone)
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

    init(_ mode: AudioMode) { self.mode = mode }
    func start() {
        changed?("Checking on-device English recognition…")
        startup = Task { [weak self] in
            guard let self else { return }
            do { try await open() }
            catch is CancellationError { return }
            catch let issue as AudioIssue { cancel(issue.message) }
            catch { cancel("Unable to start Safari audio. Check Screen & System Audio Recording and reopen the app.") }
        }
    }

    private func open() async throws {
        try await speech.prepare()
        try Task.checkCancellation()
        if mode.usesSafari {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.Safari").first(where:{ !$0.isTerminated }) else {
                throw AudioIssue("Open Safari and the video or call, then try again.")
            }
            safari = app
            if mode == .meet {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary
                guard AXIsProcessTrustedWithOptions(options) else {
                    throw AudioIssue("Allow Accessibility for DiffData Write to check Meet’s mute and leave controls.")
                }
                reader = MeetReader(pid:app.processIdentifier)
            }
            guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
                throw AudioIssue("Allow Screen & System Audio Recording for DiffData Write. Reopen if requested, then start again.")
            }
        }
        try Task.checkCancellation()
        if mode.usesMic {
            changed?("Checking microphone access…")
            if AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for:.audio)
            }
            try Task.checkCancellation()
            guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
                throw AudioIssue("Allow Microphone for DiffData Write in Privacy & Security.")
            }
        }
        let source = AudioInput { [weak self] result in
            guard let self, phase == .listening || phase == .preparing else { return }
            switch result {
            case .failure(let issue): cancel(issue.message)
            case .success(let block): receive(block)
            }
        }
        input = source
        if let safari {
            changed?("Connecting to Safari audio…")
            let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:false)
            try Task.checkCancellation()
            guard let app = content.applications.first(where:{
                $0.bundleIdentifier == "com.apple.Safari" && $0.processID == safari.processIdentifier
            }), let display = content.displays.first else { throw AudioIssue("No Safari audio source found. Open a Safari window and retry.") }
            if let reader {
                let initial = await reader.read()
                try Task.checkCancellation()
                guard let initial else {
                    throw AudioIssue("Couldn’t verify Meet controls. Select the joined call in Safari with English controls, or use Safari playback without the mic.")
                }
                gate = MeetGate(initial,at:Date())
            }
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
        if mode.usesMic {
            try await source.startMicrophone()
            if Task.isCancelled { source.stopMicrophone(); throw CancellationError() }
        }
        if let reader {
            let state = await reader.read()
            try Task.checkCancellation()
            guard let state, let gate, gate.sameCall(state) else { throw AudioIssue("The Meet call changed during setup. Start again.") }
            self.gate = MeetGate(state,at:Date())
        }
        listen()
    }

    private func listen() {
        began = Date()
        phase = .listening
        update()
        monitor = Task { [weak self] in
            while let self, !Task.isCancelled, phase == .listening {
                do { try await Task.sleep(for:.milliseconds(mode == .meet ? 300 : 700)) } catch { return }
                guard phase == .listening else { return }
                if safari?.isTerminated == true { finish("Safari closed."); return }
                if let reader {
                    let next = await reader.read()
                    guard phase == .listening else { return }
                    confirmMeet(next,at:Date())
                }
                let now = Date()
                guard phase == .listening else { return }
                if mode.usesMic && now.timeIntervalSince(lastBlock[.microphone] ?? began) > 5 {
                    finish("The microphone stopped delivering audio."); return
                }
                for (track,at) in lastBlock where now.timeIntervalSince(at) > 1 {
                    flush(track)
                }
                update()
            }
        }
    }

    func receive(_ block: AudioBlock) {
        guard phase == .listening, mode.accepts(block.track), block.time >= began else { return }
        lastBlock[block.track] = block.time
        if mode == .meet { gate?.hold(block) } else { accept(block) }
    }
    func confirmMeet(_ next: MeetState?, at time: Date) {
        guard phase == .listening, mode == .meet else { return }
        do {
            let open = gate?.unmuted == true
            let blocks = try gate?.confirm(next,at:time) ?? []
            if open && gate?.unmuted != true { flush(.microphone) }
            for block in blocks { accept(block) }
        } catch { finish(error.localizedDescription) }
    }
    private func accept(_ block: AudioBlock) {
        guard phase == .listening || phase == .finishing else { return }
        if block.track == .microphone {
            let peak = block.samples.reduce(Float(0)) { max($0,abs($1)) }
            micPeak = max(micPeak ?? 0,peak)
            recentPeak = max(recentPeak,peak)
            if peak > 0.0004 { heard[block.track] = block.time }
        } else if block.samples.contains(where:{ abs($0) > 0.008 }) { heard[block.track] = block.time }
        let clips = block.track == .safari ? safariCuts.add(block.samples,at:block.time) : micCuts.add(block.samples,at:block.time)
        for clip in clips { enqueue(clip) }
    }
    private func flush(_ track: AudioOrigin.Track) {
        let clip = track == .safari ? safariCuts.finish() : micCuts.finish()
        if let clip { enqueue(clip) }
    }
    private func enqueue(_ clip: SpeechClip) {
        guard phase != .ended else { return }
        guard pending.count < 12 else { cancel("The recognizer fell behind. Transcription stopped. Try local Whisper."); return }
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
            decoding = false
            switch result {
            case .failure(let issue): cancel(issue.message); return
            case .success(let text):
                if let entry = clip.entry(text,session:id,engine:speech.engine), store?(entry) == true {
                    saved += 1
                    preview?("\(entry.source) · \(entry.text.prefix(150))")
                }
            }
            pump()
        }
        #if TESTING
        if let simulatedDecoder { simulatedDecoder(clip,done); return }
        #endif
        speech.decode(clip,done:done)
    }
    private func update() {
        guard phase == .listening else { return }
        func level(_ track: AudioOrigin.Track) -> String {
            if track == .microphone && mode == .meet && gate?.unmuted != true { return "muted in Meet" }
            if Date().timeIntervalSince(heard[track] ?? .distantPast) < 1.6 { return "hearing audio" }
            if Date().timeIntervalSince(lastBlock[track] ?? .distantPast) > 2 { return "waiting for input" }
            return "quiet"
        }
        var parts = [String]()
        if mode.usesSafari { parts.append("Safari \(level(.safari))") }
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
        stream = nil; safari = nil; reader = nil; gate = nil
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
            // if Safari still confirms the call and mute state at Finish.
            monitor = Task { [weak self] in
                let next = await finalReader.read()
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
        flush(.safari); flush(.microphone)
        draining = true
        pump()
    }
    func cancel(_ message: String = "Transcription stopped. Pending audio was discarded.") {
        guard phase != .ended else { return }
        phase = .ended
        disconnect()
        speech.cancel()
        pending.removeAll()
        safariCuts = SpeechCuts(.safari); micCuts = SpeechCuts(.microphone)
        preview?(nil)
        ended?(message)
    }
    #if TESTING
    func useTestEngine(_ folder: URL) { speech.useTestEngine(folder) }
    var simulatedDecoder: ((SpeechClip, @escaping (Result<String,AudioIssue>) -> Void) -> Void)?
    func simulate(at time: Date, meeting: MeetState? = nil) {
        began = time; phase = .listening
        gate = meeting.map { MeetGate($0,at:time) }
        update()
    }
    #endif
}
