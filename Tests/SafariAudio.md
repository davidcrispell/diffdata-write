# Call transcription, app playback and the microphone

## First run with Microsoft Teams or Google Meet

For Teams Meet now in Chrome, use Write 0.6.48 (Build 61) on macOS 14 or later.
If building from source, run `./start` from the updated source folder.

1. Get the participants’ agreement before enabling automatic calls. Write
   displays status on your own Mac. It does not notify anyone else.
2. In **Configure…**, select **Call and voice transcripts**. Under
   **Auto-start on joined calls**, check just **Teams in Chrome**, **Teams
   in Safari**, **Meet in Chrome** or **Meet in Safari**. Clear other sources
   for an audio-only test. Use **Set up permissions…**, then **Start project**
   or **Save and resume**. Expect **Watching for joined calls**.
3. Open a solo meeting in its own window. For Teams, continue in the browser.
   Keep the meeting tab selected and mute unrelated tabs in the same browser.
   The pre-join screen should leave the watcher idle. Join with English
   controls and wait for the microphone indicator in Write.
4. Start muted and wait for **Mic muted in call**. Say “Grey stones on
   the beach.” Unmute, wait for the indicator to change, then say “Blue
   kites fly over the river.” Only the second sentence should appear.
5. Switch to another app for a minute while speaking. Return to the meeting and
   leave the call. Check that the watcher returns and the final confirmed
   phrases arrive in **Review records**. Repeat with the other browser.
6. For a separate test, choose **Finish transcription** while still in the
   call. This saves confirmed segments and suppresses the same call. Use
   **Retry automatic calls** to clear that choice. **Pause** immediately
   discards unfinished audio. Resume reactivates automatic detection.
7. Check the text, timing and estimated speakers. Transcripts start
   excluded from JSONL. Select segments or **Include transcripts** after
   review. **Select all** also includes transcripts. Export ends the project.

## Other recording methods

Leave all automatic options unchecked to start every session manually.
Use **Transcribe audio…** in the project or menu bar, select the mode
and app, confirm consent, then choose **Start transcription**.

| Source | Captured audio | Required access |
| --- | --- | --- |
| App playback | All audible windows of the selected app. Finish manually. | Screen & System Audio Recording |
| Voice call | App audio and the Mac’s default mic on separate tracks | Screen & System Audio Recording, Microphone and Accessibility |
| Mic only | Default mic only, independent of call mute buttons | Microphone |

For a manual **Voice call**, select the same service and browser as above.
The **Teams** option by itself selects the desktop app, which is manual
only. Use **App playback** when the call controls cannot be verified and
you only need remote audio.

## What can cause gaps

The watcher looks for one joined call on two successive scans. It checks
the top-level Teams or Meet page and English mic and leave controls. A
title, URL or active microphone alone cannot trigger it. Teams can open a
meeting on a guest page or inside the signed-in web app. On the Teams
`/v2/` page and the personal Teams `/v2/meet/meet-now` page, Write also
needs the call controls’ identifiers. If macOS doesn’t expose them, the
watcher stays idle.

In Safari and Chrome, keep the meeting tab selected until transcription
starts. Write can then follow the original tab by checking the same page
and its current controls again. If the browser stops exposing them, return
to the meeting or keep it selected in its own window. Write drops audio across that
gap. It can resume in the same session if the call returns within four seconds.
A longer gap ends that session. A new verified call can start another.
Manual call sessions end on loss of controls.

Apple’s [ScreenCaptureKit filter](https://developer.apple.com/videos/play/wwdc2022/10155/?time=276)
selects the app, so other audible tabs in it may also be transcribed.
Write registers only the audio output. Use headphones to reduce echo.
The default mic may differ from the one selected in Teams or Meet. Write discards
mic audio during detected mute, but the device stays open and polling
can miss quick changes. Finish or pause before speaking privately.

The mic meter shows the strongest recent signal in dBFS. Values closer to
zero are louder. On an unmuted input, **no signal** means the last interval
was silent. If the audio engine delivers only zeros for two seconds, Write
tries the same default input once through an AVFoundation capture session.
Quiet phrases get a volume boost before recognition. No system volume
settings change. The peak for the whole session is visible on Finish.

Speech runs locally in English. Short pauses produce segments, with a
14-second limit during continuous speech. Audio buffers are transient.
Write saves text, approximate times, a random session ID, source track,
engine and optional speaker number. It saves no audio file, voice profile,
meeting URL or participant list as part of transcription. The speaker model
assigns a number to the dominant remote voice in a segment when possible.
It can miss fast changes, short turns and overlapping speakers. It cannot
supply participant names. Numbers reset per transcription session.

## Build and test offline transcription

Run `./start` in a fresh checkout. No separate audio command is required.
If CMake is missing, setup extracts a checksum-verified universal Mac build
of CMake in a temporary directory. It checks the [whisper.cpp source](https://github.com/ggml-org/whisper.cpp/tree/v1.9.6),
the [base.en model](https://huggingface.co/ggerganov/whisper.cpp) and a public
speech sample, then builds and tests the local executable. Installation
also checks the signed helper and bundled model together before replacing
the previous app. The build verifies the [WeSpeaker model](https://huggingface.co/aufklarer/WeSpeaker-ResNet34-LM-CoreML)
against pinned hashes. Later builds reuse both local models.
There is no cloud fallback. The separate audio tracks follow the approach
used in [Corder](https://github.com/halinskiy/Corder).

- `./setup-audio --check` verifies the local model and transcribes public
  sample speech. `./test.sh` also checks conversion, mute handling, review
  and export. With Whisper installed, it exercises both tracks with speech.
- `./setup-speakers` verifies the cached local speaker model. When both
  caches are present, `./test.sh` also checks per-call speaker labels.
- For playback, open `build/audio-engine/jfk.wav` in the browser you
  picked. Replay it after starting **App playback**. Expect only that app.

## Teams web checks for Build 61

In a solo Chrome call, the personal Teams site stayed on
`https://teams.live.com/v2/meet/meet-now` after joining. The updated
detector found the same live call on five consecutive scans and confirmed
the join on the second scan. A separate solo test on Build 61 captured
microphone speech across both a tab switch and a window switch. Both
segments belonged to one Teams in Chrome session with no gap between
their timestamps. Remote participant audio still needs a live check.

Two local pages in Safari exercised a tab switch with simulated call controls.
The reader detected mute, a replaced mic button and removal of the call
controls while the other page was selected. The check also passed with
the new tab’s URL withheld. It used no meeting, mic or audio capture.
Use a disposable project and fictional speech for these live tests.

1. Start with an existing Meet-only setup. Verify Teams stays off. Enable
   Teams only for the browser under test and disable Meet. Check that
   Accessibility, screen and system audio, and microphone access are listed
   even with all writing sources off.
2. Open a Teams chat, then a meeting lobby. Both should leave the watcher
   idle. Repeat the first-run checks with a guest link and a signed-in
   meeting when available. In Chrome, also start **Meet now** from personal
   Teams and check for **Transcribing · Teams in Chrome · Auto** after
   joining. Check that a solo Meet or a Teams meeting in the unchecked
   browser cannot start transcription.
3. Once the mic indicator appears, say “First, blue kite.” Switch to another
   tab in the same window for 15 seconds and say “Second, yellow boat.”
   Return to the call and say “Third, green train.” Check for all three
   in one session. Repeat with the meeting mic muted for the middle phrase.
   Verify that the muted phrase is absent. Try Safari’s Start Page separately.
4. Leave the meeting. Wait for the watcher to return, then join another
   meeting with a consenting partner. Take turns speaking. Check that the
   sessions stay separate. Review and include one segment from each track
   and inspect the JSONL for the Teams provider and correct tracks. Check
   that meeting links, IDs and passcodes are absent from the metadata.

## Google Meet checks from Build 56

In a solo Chrome Meet, wait for the mic indicator. Say “This is the first
sentence.” Switch to another tab in the same window for 15 seconds, say a
distinct sentence near the middle, then return and say a closing phrase.
Check all three in Review. Repeat with the Meet microphone muted throughout
the switch. No muted speech should appear. Test minimizing the window
separately so a missing segment can be tied to the right action.

Simulated accessibility trees cover the lobby, mute changes, hidden
pages, background windows, a 12.6-second tab switch in both browsers, rebuilt
controls, unrelated sites, nested frames and competing calls. Startup tests
cover soft speech and dropping samples across a change of mute or room.
Public sample audio runs through both simulated browser routes,
the microphone path, local Whisper, speaker labeling, review and JSONL.
These checks do not exercise live browser accessibility or device routing.

A live two-person check is still open. Use headphones at both ends and
agree before starting. Have each person speak a distinct phrase, then
overlap, then mute locally and speak again. Check labels, omissions, timing
and echoes. Verify that Leave stops recording and a new joined call can
start automatically. Repeat with both Chrome and Safari.

## Earlier manual checks

Build 42 on an Apple Silicon Mac ran the following checks with offline
Whisper. The test project was kept local. No participant text is a fixture.

| Check | Observed result |
| --- | --- |
| Public speech played through Safari | All 22 reference words matched after ignoring punctuation and case. This is one short playback check. |
| Solo Google Meet | The built-in microphone produced consecutive segments across about 70 seconds. Recognition made mistakes in technical terms. |
| Meet mute | Write showed the muted state and the mic record count stayed fixed after flushing the preceding phrase. |
| Switch away from the selected Meet tab | Write stopped the session. Returning to the call did not restart capture. |
| Review and export | Live transcripts were excluded by default. A disposable test project verified explicit inclusion, track and engine labels and JSONL export. |

## Reading a transcript in JSONL

Filter for `kind == "speech_transcript"`. Group by `audio.session`, sort by
`startedAt` and use `audio.track` (`safari`, `application` or `microphone`)
for source. Chrome playback uses `application` with `audio.application`
set to `chrome`. Safari playback uses `safari`. From Build 61, browser call
mic segments also set `audio.application` to `chrome` or `safari`.
Older mic segments and standalone dictation omit it. Only Teams web calls add
`audio.provider` set to `teams` on both playback and mic segments.
Optional `audio.speaker` is an estimated number within that session.
Overlapping segments are possible. The engine is `whisper_base_en` or
`apple_on_device`. These estimates have no user or assistant role.
