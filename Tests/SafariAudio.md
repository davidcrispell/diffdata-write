# Transcribing Safari, Google Meet and the microphone

1. Choose **Configure** and check **Safari and voice transcripts**. For
   audio alone, clear the writing sources first. Choose a mode under
   **Prepare access for**, click **Set up permissions…**, then start or
   resume the project. The guide does not open an audio input.
2. Choose **Transcribe audio…** in the project or menu bar. Pick a source,
   check that everyone agrees, then choose **Start transcription**.
3. Allow the requested macOS permissions for DiffData Write. If macOS asks
   for a relaunch, reopen Write and start a new transcription.
4. Check the input indicators and the latest words. Choose **Finish
   transcription** to keep the final phrase. Pausing or stopping the project,
   quitting or suspending capture discards unfinished audio. Resuming the
   project never restarts a microphone or Safari session.
5. **Review records** shows timestamped transcript segments. They start
   excluded from JSONL. Select individual segments or **Include transcripts**
   after checking the text. **Select all** also includes transcripts.

| Source | Captured audio | Required access |
| --- | --- | --- |
| Safari playback | All audible Safari tabs and windows. Finish manually. | Screen & System Audio Recording |
| Google Meet in Safari | Safari playback and the Mac’s default mic on separate tracks | Screen & System Audio Recording, Microphone and Accessibility |
| Mic only | Default mic only, independent of call mute buttons | Microphone |

**Mute other Safari tabs and use headphones.** Apple’s
[ScreenCaptureKit filter](https://developer.apple.com/videos/play/wwdc2022/10155/?time=276)
selects the Safari application. Write registers only an audio output. The
two tracks identify audio sources. They do not identify individual speakers. The Mac’s default input
can differ from the microphone selected in Meet. Speakers can echo into the mic.

For Meet, join a call with English controls first and keep that tab selected
in Safari. You can switch apps. Write checks the meeting address and the
microphone and leave buttons through Accessibility. It discards mic audio
while Meet reports muted and ends the session if it loses the call. This
is a periodic check. Very quick mute changes can be missed. The mic device
remains open during mute. Finish before speaking privately.

The mic meter shows the strongest recent signal in dBFS. Values closer to
zero are louder. On an unmuted input, **no signal** means the last interval
was silent. If the audio engine delivers only zeros for two seconds, Write
tries the same default input once through an AVFoundation capture session.
Quiet phrases get a volume boost before recognition. No system volume
settings change. The peak for the whole session is visible on Finish.

Speech runs locally in English. Short pauses produce segments, with a
14-second limit during continuous speech. Audio buffers are transient.
Write saves text, approximate times, a random session ID, source track and
engine. It saves no audio file, meeting URL or participant list. Review
names, numbers and overlapping voices carefully.

## Build and test offline transcription

Run `./start` in a fresh checkout. No separate audio command is required.
If CMake is missing, setup extracts a checksum-verified universal Mac build
of CMake in a temporary directory. It checks the [whisper.cpp source](https://github.com/ggml-org/whisper.cpp/tree/v1.9.6),
the [base.en model](https://huggingface.co/ggerganov/whisper.cpp) and a public
speech sample, then builds and tests the local executable. Installation
also checks the signed helper and bundled model together before replacing
the previous app. Later builds reuse the local audio cache.
There is no cloud fallback. The separate audio tracks follow the approach
used in [Corder](https://github.com/halinskiy/Corder).

- `./setup-audio --check` verifies the local model and transcribes public
  sample speech. `./test.sh` also checks conversion, mute handling, review
  and export. With Whisper installed, it exercises both tracks with speech.
- For a playback check, open `build/audio-engine/jfk.wav` in Safari and
  replay it after starting **Safari playback**. Expect only Safari audio.
- In a solo Meet, wait for **muted in Meet**. Speak a test sentence, unmute,
  wait for the indicator to change, then speak a different one. Only the
  second sentence should appear. Leave the call and check that capture
  ends. A solo call has no remote speaker. Test both sides with a consenting
  second participant or a controlled Safari playback sample.

## Release checks

Build 42 on an Apple Silicon Mac ran the following checks with offline
Whisper. The test project was kept local. No participant text is a fixture.

| Check | Observed result |
| --- | --- |
| Public speech played through Safari | All 22 reference words matched after ignoring punctuation and case. This is one short playback check. |
| Solo Google Meet | The built-in microphone produced consecutive segments across about 70 seconds. Recognition made mistakes in technical terms. |
| Meet mute | Write showed the muted state and the mic record count stayed fixed after flushing the preceding phrase. |
| Switch away from the selected Meet tab | Write stopped the session. Returning to the call did not restart capture. |
| Review and export | Live transcripts were excluded by default. A disposable test project verified explicit inclusion, track and engine labels and JSONL export. |

The two-person test is still open. With consent, use headphones on both ends.
First have each person speak a distinct phrase, then overlap, then mute the
local mic and speak another phrase. Check source labels, omission of muted
speech, timing, and echoes. Verify the session ends on Leave and remains off
when rejoining. Test longer calls for processing delays and missed turns.

## Reading a transcript in JSONL

Filter for `kind == "speech_transcript"`. Group by `audio.session`, sort by
`startedAt` and use `audio.track` (`safari` or `microphone`) for source.
Overlapping segments are possible. The engine is `whisper_base_en` or
`apple_on_device`. These estimates have no user or assistant role.
