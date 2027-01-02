import AppKit
import AVFoundation
import Speech

// This checklist describes the user's chosen preparation on this Mac.
// Audio-only access is optional for writing and never enters the reinstall reset list.
struct SetupAccess: Equatable {
    enum Kind: String, Codable, CaseIterable {
        case accessibility, screen, microphone, speech
        var pane: String {
            switch self {
            case .accessibility: return "Accessibility"
            case .screen: return "ScreenCapture"
            case .microphone: return "Microphone"
            case .speech: return "SpeechRecognition"
            }
        }
    }
    enum State: Equatable { case available, needed, denied, restricted }
    var microphone: State = .needed
    var speech: State = .needed
    var whisper = true

    static func requirements(_ policy: Policy, preparing: AudioMode, whisper: Bool) -> [Kind] {
        let audio = policy.manualAudio == true
        let preparing: AudioMode = policy.callApps.isEmpty ? preparing : .meet
        var steps = [Kind]()
        if policy.needsAccess || (audio && preparing == .meet) { steps.append(.accessibility) }
        if policy.needsScreen || (audio && preparing.usesApp) { steps.append(.screen) }
        if audio && preparing.usesMic { steps.append(.microphone) }
        if audio && !whisper { steps.append(.speech) }
        return steps
    }

    static func check(preparing: AudioMode, whisper: Bool) -> Self {
        var result = Self(whisper:whisper)
        if preparing.usesMic {
            switch AVCaptureDevice.authorizationStatus(for:.audio) {
            case .authorized: result.microphone = .available
            case .notDetermined: break
            case .denied: result.microphone = .denied
            default: result.microphone = .restricted
            }
        }
        if !whisper {
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: result.speech = .available
            case .notDetermined: break
            case .denied: result.speech = .denied
            default: result.speech = .restricted
            }
        }
        return result
    }

    @MainActor static func request(_ kind: Kind) async {
        switch kind {
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case .screen:
            _ = CGRequestScreenCaptureAccess()
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for:.audio)
            }
        case .speech:
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                await withCheckedContinuation { (done: CheckedContinuation<Void,Never>) in
                    SFSpeechRecognizer.requestAuthorization { _ in done.resume() }
                }
            }
        }
    }
}
