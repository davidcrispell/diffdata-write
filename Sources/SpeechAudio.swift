import AVFoundation
import Speech

struct AudioIssue: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    static let offline = AudioIssue("Offline English speech is unavailable. Use a build with Whisper or enable English dictation on this Mac.")
    static let format = AudioIssue("The audio format changed or could not be read. Check the input device and start a new session.")
    static let decode = AudioIssue("Local transcription failed. Check the speech model with ./setup-audio and try again.")
}

// The stream owns the original memory. Copy before returning from the callback.
// Keep a separate converter for each track, including its sample-rate history.
final class SpeechPCM {
    static let rate = 16_000
    static let format = AVAudioFormat(standardFormatWithSampleRate:Double(rate),channels:1)!
    private var converter: AVAudioConverter?

    func read(_ sample: CMSampleBuffer) throws -> [Float] {
        let frames = sample.numSamples
        guard frames > 0, frames <= 192_000, let description = sample.formatDescription,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              stream.pointee.mFormatID == kAudioFormatLinearPCM,
              let source = AVAudioFormat(streamDescription:stream) else { throw AudioIssue("Missing PCM format.") }
        return try sample.withAudioBufferList { buffers,_ in
            guard let first = buffers.first, first.mDataByteSize > 0 else { return [] }
            guard let buffer = AVAudioPCMBuffer(pcmFormat:source,bufferListNoCopy:buffers.unsafePointer) else {
                throw AudioIssue("Unreadable \(frames)-frame PCM buffer.")
            }
            return try read(buffer)
        }
    }

    func read(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        let source = buffer.format, frames = Int(buffer.frameLength)
        guard frames > 0, frames <= 192_000, source.sampleRate >= 8_000, source.channelCount >= 1 else {
            throw AudioIssue("Invalid sample count or rate.")
        }
        if source.sampleRate == Self.format.sampleRate, source.channelCount == 1, let data = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start:data[0],count:frames))
        }
        if converter?.inputFormat != source {
            converter = AVAudioConverter(from:source,to:Self.format)
            if source.channelCount > 1 { converter?.downmix = true }
        }
        let size = ceil(Double(frames) * Self.format.sampleRate / source.sampleRate) + 64
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat:Self.format,frameCapacity:AVAudioFrameCount(size)) else {
            throw AudioIssue("Cannot convert \(Int(source.sampleRate)) Hz, \(source.channelCount) channels.")
        }
        var sent = false
        var problem: NSError?
        let result = converter.convert(to:out,error:&problem) { _,status in
            if sent { status.pointee = .noDataNow; return nil }
            sent = true
            status.pointee = .haveData
            return buffer
        }
        guard result != .error, problem == nil, let channel = out.floatChannelData else {
            throw AudioIssue("Conversion failed (\(Int(source.sampleRate)) Hz, \(source.channelCount) channels, \(problem?.code ?? -1)).")
        }
        return Array(UnsafeBufferPointer(start:channel[0],count:Int(out.frameLength)))
    }
}

struct SpeechClip {
    let track: AudioOrigin.Track
    let start: Date
    let samples: [Float]
    var end: Date { start.addingTimeInterval(Double(samples.count)/Double(SpeechPCM.rate)) }

    func entry(_ text: String, session: UUID, engine: AudioOrigin.Engine, app: CallApp? = nil) -> Entry? {
        let clean = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !["[BLANK_AUDIO]","[SILENCE]","(silence)"].contains(clean) else { return nil }
        let browserMic = track == .microphone && app?.browser == true
        let origin = AudioOrigin(session:session,track:track,engine:engine,
                                 application:track == .application || browserMic ? app?.application : nil,
                                 provider:app?.teamsWeb == true ? .teams : nil)
        let result = Entry(id:UUID(),source:origin.label,method:.speech,startedAt:start,updatedAt:end,
                           fragments:[clean],audio:origin)
        return result.valid ? result : nil
    }

    // A complete 16 kHz mono PCM16 WAV for whisper-cli's stdin. No temporary file.
    var wave: Data {
        var data = Data()
        func word<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of:value.littleEndian) { data.append(contentsOf:$0) }
        }
        let length = UInt32(samples.count * 2)
        data.append(contentsOf:"RIFF".utf8); word(length + 36)
        data.append(contentsOf:"WAVEfmt ".utf8); word(UInt32(16)); word(UInt16(1)); word(UInt16(1))
        word(UInt32(SpeechPCM.rate)); word(UInt32(SpeechPCM.rate * 2)); word(UInt16(2)); word(UInt16(16))
        data.append(contentsOf:"data".utf8); word(length)
        let pcm = recognitionSamples.map { Int16(max(-1,min(1,$0.isFinite ? $0 : 0)) * 32767).littleEndian }
        pcm.withUnsafeBytes { data.append(contentsOf:$0) }
        return data
    }
    // Apply a single gain to the entire utterance, after silence detection.
    // Laptop input levels vary widely. Never change the system input volume.
    var recognitionSamples: [Float] {
        guard track == .microphone else { return samples }
        let peak = samples.reduce(Float(0)) { max($0,abs($1)) }
        guard peak > 0, peak < 0.25 else { return samples }
        let scale = min(256,0.25 / peak)
        return samples.map { $0 * scale }
    }
}

// Split each track independently, preferably at a pause. Keep a short lead-in
// so the first consonant isn't clipped. Never send silence to the recognizer.
struct SpeechCuts {
    let track: AudioOrigin.Track
    private var pending = [Float]()
    private var lead = [Float]()
    private var speech = [Float]()
    private var voiced = 0
    private var quiet = 0
    private var start = Date.distantPast
    private var expected: Date?
    private var floor: Float = 0.00004
    private static let frame = SpeechPCM.rate / 50
    init(_ track: AudioOrigin.Track) { self.track = track }

    mutating func add(_ samples: [Float], at time: Date) -> [SpeechClip] {
        var ready = [SpeechClip]()
        if let expected, abs(time.timeIntervalSince(expected)) > 0.35, let last = finish() { ready.append(last) }
        let rate = Double(SpeechPCM.rate)
        let base = time.addingTimeInterval(-Double(pending.count)/rate)
        expected = time.addingTimeInterval(Double(samples.count)/rate)
        pending.append(contentsOf:samples)
        let frame = Self.frame
        var index = 0
        while index + frame <= pending.count {
            let part = pending[index..<(index+frame)]
            let rms = sqrt(part.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame))
            // Adapt the microphone to the room. Track downward quickly,
            // upward slowly, without learning speech as background noise.
            let threshold: Float = track == .microphone ? min(0.003,max(0.00006,3 * floor)) : 0.003
            let loud = rms > threshold
            if track == .microphone && !loud {
                floor += (rms - floor) * (rms < floor ? 0.2 : 0.025)
            }
            if speech.isEmpty && !loud {
                lead.append(contentsOf:part)
                // Allow a soft first syllable to precede the voice threshold.
                // Only samples already admitted by the call's mute gate reach here.
                let leadFrames = track == .microphone ? 25 : 10
                if lead.count > leadFrames * frame { lead.removeFirst(frame) }
            } else {
                if speech.isEmpty {
                    start = base.addingTimeInterval(Double(index-lead.count)/rate)
                    speech = lead
                    lead.removeAll()
                }
                speech.append(contentsOf:part)
                if loud { voiced += 1; quiet = 0 } else { quiet += 1 }
                if quiet >= 32 || (speech.count >= 8 * SpeechPCM.rate && quiet >= 6) ||
                    speech.count >= 14 * SpeechPCM.rate {
                    if let clip = take() { ready.append(clip) }
                }
            }
            index += frame
        }
        pending.removeFirst(index)
        return ready
    }

    private mutating func take() -> SpeechClip? {
        defer { speech = []; voiced = 0; quiet = 0 }
        guard voiced >= 7 else { return nil }
        return SpeechClip(track:track,start:start,samples:speech)
    }
    mutating func finish() -> SpeechClip? {
        if !speech.isEmpty { speech.append(contentsOf:pending) }
        pending = []; lead = []; expected = nil
        return take()
    }
}

// Only one short request at a time, even when both people are speaking.
// Cancel invalidates the request before stopping the framework or child process.
@MainActor final class LocalSpeech {
    static var whisper: (program: URL, model: URL)? {
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
        let model = contents.appendingPathComponent("Resources/ggml-base.en.bin")
        let program = contents.appendingPathComponent("Helpers/whisper-cli")
        let fm = FileManager.default
        guard fm.isReadableFile(atPath:model.path), fm.isExecutableFile(atPath:program.path) else { return nil }
        return (program,model)
    }
    private var recognizer: SFSpeechRecognizer?
    private var cli: (program: URL, model: URL)?
    private var job: SFSpeechRecognitionTask?
    private var child: Process?
    private var timeout: Task<Void,Never>?
    private var ticket = UUID()
    private var callback: ((Result<String,AudioIssue>) -> Void)?
    var engine: AudioOrigin.Engine { cli == nil ? .apple : .whisper }
    #if TESTING
    func useTestEngine(_ folder: URL) {
        cli = (folder.appendingPathComponent("whisper-cli"),folder.appendingPathComponent("ggml-base.en.bin"))
    }
    #endif

    func prepare(allowPrompt: Bool = true) async throws {
        if let installed = Self.whisper { cli = installed; return }
        guard let recognizer = SFSpeechRecognizer(locale:Locale(identifier:"en-US")),
              recognizer.supportsOnDeviceRecognition else { throw AudioIssue.offline }
        var status = SFSpeechRecognizer.authorizationStatus()
        if allowPrompt && status == .notDetermined {
            status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning:$0) }
            }
        }
        guard status == .authorized else {
            throw AudioIssue("Allow Speech Recognition for DiffData Write in Privacy & Security, or use a build with Whisper.")
        }
        guard recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { throw AudioIssue.offline }
        self.recognizer = recognizer
    }

    func cancel() {
        ticket = UUID()
        callback = nil
        timeout?.cancel(); timeout = nil
        job?.cancel(); job = nil
        if let child, child.isRunning { child.terminate() }
        child = nil
    }
    private func complete(_ id: UUID, _ result: Result<String,AudioIssue>) {
        guard id == ticket, let done = callback else { return }
        cancel()
        done(result)
    }
    func decode(_ clip: SpeechClip, done: @escaping (Result<String,AudioIssue>) -> Void) {
        precondition(callback == nil)
        let id = ticket
        callback = done
        timeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(35)) } catch { return }
            self?.complete(id,.failure(AudioIssue("Speech recognition timed out. Start another session to retry.")))
        }
        if let cli { run(clip,program:cli.program,model:cli.model,id:id); return }
        guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition,
              SFSpeechRecognizer.authorizationStatus() == .authorized else { complete(id,.failure(.offline)); return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat:SpeechPCM.format,frameCapacity:AVAudioFrameCount(clip.samples.count)),
              let samples = buffer.floatChannelData else { complete(id,.failure(.format)); return }
        buffer.frameLength = buffer.frameCapacity
        clip.recognitionSamples.withUnsafeBufferPointer { samples[0].update(from:$0.baseAddress!,count:$0.count) }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        job = recognizer.recognitionTask(with:request) { [weak self] result,error in
            let final = result?.isFinal == true ? result?.bestTranscription.formattedString : nil
            let noSpeech = (error as NSError?)?.code == 1110
            Task { @MainActor in
                if let final { self?.complete(id,.success(final)) }
                else if noSpeech { self?.complete(id,.success("")) }
                else if error != nil { self?.complete(id,.failure(.decode)) }
            }
        }
        request.append(buffer)
        request.endAudio()
    }

    private func run(_ clip: SpeechClip, program: URL, model: URL, id: UUID) {
        let proc = Process(), input = Pipe(), output = Pipe()
        proc.executableURL = program
        // In whisper.cpp 1.9.6 stdin alone can exit successfully with empty
        // stdout. Select text and stdout explicitly, with no output files.
        proc.arguments = ["-m",model.path,"-l","en","-nt","-np","-otxt","-of","-","-f","-"]
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor,F_SETNOSIGPIPE,1)
        do { try proc.run() } catch { complete(id,.failure(.decode)); return }
        child = proc
        DispatchQueue.global(qos:.utility).async {
            defer { try? writer.close() }
            try? writer.write(contentsOf:clip.wave)
        }
        DispatchQueue.global(qos:.utility).async { [weak self] in
            let data = output.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let result = proc.terminationStatus == 0 ? String(data:data,encoding:.utf8) : nil
            Task { @MainActor in
                if let result { self?.complete(id,.success(result)) }
                else { self?.complete(id,.failure(.decode)) }
            }
        }
    }
}
