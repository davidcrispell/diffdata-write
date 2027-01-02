# DiffData Write for macOS

> [!IMPORTANT]
> **The GUI will need substantial changes before final distribution.**
> This build is for testing recording and transcription. The setup, permissions
> and review screens are still in development.

Capture selected writing, coding sessions and call transcripts locally. Review the records
before exporting them.

**Google Docs OCR, Apple Notes, Pages, and TextEdit are experimental.**
Write may miss edits or split a passage across records. Compare the capture
with the original before exporting. Google Docs OCR estimates visible edits
and does not retrieve revision history.

## Install

### Apple silicon · macOS 14 or later

**Use 0.6.48 (Build 61) for Teams Meet now in Chrome.** Run `./start` in
the updated source folder. This build supports Microsoft Teams and Google
Meet in Safari and Chrome, including tab switching after a call starts.

[Download the previous Mac release, 0.6.45 (Build 58)](https://github.com/davidcrispell/diffdata-write/releases/download/v0.6.45/DiffData-Write-0.6.45-macOS-arm64.zip).
That release supports Google Meet only for automatic calls.

The prebuilt ZIP is about 150 MB. It includes the app, English Whisper and the
speaker model. You can install offline without Xcode or developer tools.

1. If Write is running, choose **Pause and Quit** from the menu bar.
2. Extract the whole ZIP and open **Install.command** beside **Start-Here.html**.
   Keep the **Support** folder in place until setup opens.
3. Review the selected sources, follow **Set up permissions** if prompted,
   then choose **Start project** or **Save and resume**.

This build is signed locally and has not been notarized by Apple. macOS may
block it. See the [release notes and checksum](https://github.com/davidcrispell/diffdata-write/releases/tag/v0.6.45)
or build from source below.

### Build from source

On macOS 14 or later with Xcode Command Line Tools, run this in Terminal.

```sh
git clone https://github.com/davidcrispell/diffdata-write.git && ./diffdata-write/start
```

If you already have the project, pause and quit Write, then run
`git pull --ff-only && ./start` inside the repository. A first build needs
an internet connection. Install Xcode Command Line Tools with
`xcode-select --install` if macOS requests them.

The installer builds Whisper and bundles English transcription and local
speaker labeling. It transcribes a public speech sample before replacing a
working app. It downloads a
temporary, checksum-verified CMake if needed. No Homebrew, Python package
installation or microphone access is needed for this check. Later launches
use the installed app in `~/Applications`. A locally signed update may need
renewed macOS access.

## Record coding sessions

New projects open with **Coding agent transcripts** checked. This one
checkbox controls Claude Code, Codex CLI, Claude desktop and Codex desktop,
including new prompts, visible progress and replies. Clearing it leaves
the other writing and audio choices unchanged. Review the selection before
choosing **Start project** or **Save and resume**. Existing projects and
limited setup files keep their own choices.

Both CLIs work across project folders. Desktop capture needs Accessibility.
Earlier ChatGPT history is a separate opt-in. Open **Agent transcripts** for
per-client reply counts, live progress, completed turns and cleared drafts.

In Codex and Claude desktop, Write keeps edits in memory until the input
clears, then saves the last whole draft. Deleting everything can also clear
the input, so the draft alone does not confirm a send. Switching apps,
pausing and exporting leave unfinished prompts out of the project. If Write
only saw an insertion, it skips that fragment. A separate session record
or a verified chat exchange can still supply the full prompt. Existing
records from older builds stay intact.

## Use a setup file

Open **Configure… → Import setup…** or drop one JSON file on the setup
screen. A first install opens this screen directly. To open setup from
Terminal, run this from the repository folder.

```sh
./start --config Examples/Research-Write.json
```

Check the project name and sources. Uncheck anything you want to leave out.
**Clear setup** removes the limits on available choices and keeps your current
selection. In an existing project, **Cancel** restores the previous settings.
Importing affects future collection in the current project. Existing records
and export selections stay in that project. Export and finish it first if
you want a separate project.

To prepare a file, select sources, choose **Save setup…**, enter a project
name and save the JSON. Share it directly with participants. Anyone can
edit a file, so check its origin and review the choices before starting.
Files contain source identifiers and may reveal custom hostnames and app
IDs. They leave out local paths, writing, login settings, permissions,
earlier ChatGPT history access, automatic call choices and export selections.

- [Research-Write.json](Examples/Research-Write.json) offers Docs, Signal, Slack,
  ChatGPT, Claude, both coding CLIs, replies and manual audio sessions.
  Write setups keep the project's normal local retention behavior.
- [Research-Focus.json](Examples/Research-Focus.json) is the original Docs and Signal
  setup. Focus imports are for evaluation only. New observations start
  excluded from export. Write removes them seven days after their last
  local write, checking on launch, hourly while running and before export.
  This leaves ordinary Write records and exported copies unchanged.
  Saving a narrower Focus setup preserves its terms.

Write accepts Focus editor sources `docs`, `signal`, `apple_notes`, `writing`
(TextEdit) and `chat` (Codex chats). Use Focus for linked targets and
folder-based sources. Write rejects these files in full to preserve their
scope. Write's own format `diffdata-write-setup/1` also supports `slack`,
`slack_web`, `pages`, `claude_desktop`, `codex_cli`, `claude_code`, `audio`,
`app:org.example.Editor` and `site:editor.example.org`. Optional `ocr` is a
boolean for Docs. Optional `replies` is `off`, `agents` or `withChatGPT`.
Desktop chat history always needs a separate local choice.

## Set up permissions

1. Select sources. For **Call and voice transcripts**, choose each service
   and browser where calls should start automatically. For manual sessions
   only, leave those boxes unchecked and choose a mode under **Prepare access for**.
2. Click **Set up permissions…**. Allow the requested access in macOS and
   return to Write after each step. The guide skips existing grants and
   combines shared requests. If macOS asks you to reopen Write, the setup
   draft and remaining steps return. **Stop guide** cancels the sequence.
3. Confirm permission to collect from the selected sources if you imported
   a file. Click **Start project** or **Save and resume**. A Docs capture
   check can finish in the background while other sources start.

| Selected feature | Access requested |
| --- | --- |
| CLI prompts only | None |
| App or browser fields | Accessibility |
| Google Docs OCR (experimental) | Accessibility and Screen Recording |
| App playback | Screen & System Audio Recording |
| Voice call, including Teams or Meet in Chrome or Safari | Accessibility, Screen & System Audio Recording and Microphone |
| Mic only | Microphone |

Some macOS versions call Accessibility **Device Control and Data Access**.
Manual sessions can request access when you start them. Automatic calls
require access at setup and only run during an active project.

If a permission looks enabled in Settings but is still missing in Write,
choose **Restart & check**. If it stays missing, choose **Repair…** beside
that permission and confirm **Reset and reopen**. Approve the new macOS
request and return to Write. Repair only resets the selected missing
decisions for standard Write. A newly signed build may still need a fresh
Microphone approval.

If **DiffData Write** is missing from **Screen & System Audio Recording**,
use **+** in the top list. Authenticate on your Mac. In the file picker,
press **Shift–Command–G**, enter `~/Applications/DiffData Write.app`, then
press Return and choose **Open**. Use **Quit & Reopen** if prompted. Your
setup choices should still be there. Check for **All set** in Write before
starting automatic calls.

## Shared capture (experimental)

Ordinary chat capture reads the local composer. To include other people's
messages or document edits, start a separate **Shared capture…** session.
Get permission from everyone involved first. Write does not notify them.

To check a view without saving its text, choose **Test capture** and select
Signal, Slack or Google Docs. Expand **Check a shared view without saving text**,
enter the exact conversation title or Doc URL including the selected tab,
then choose **Check in 12 seconds**. Focus that chat or document and keep it
in front. The check reports counts only. Leave **Start test** untouched.
This is separate from the normal recording controls.

If Write cannot verify a Doc, click in the editor and copy the link for the
current tab again. The check distinguishes an unverified tab, a window that
cannot be sampled, and a text recognition failure. On a recognition engine
failure, Write can retry the same image locally with English CPU recognition.
Short words and early drafts can still be misread.

1. Select **Signal**, **Slack**, **Slack web**, or **Google Docs** in a Write
   project. For live Docs capture, enable OCR. Start or resume the project.
2. Open **Shared capture…**, choose the source and confirm permission.
   By default the first view is a baseline. To save what you can already
   see, select **Also include text already visible at the start**.
3. Choose **Continue**. Bring the intended conversation or Doc to the front,
   focus the message box or document, then choose **Start here** in Write’s
   menu bar within two minutes. For Docs, wait for OCR to be ready first.
   The menu shows the active source and the number saved.
4. Keep that view open. Choose **Stop shared capture** in the menu to end
   just the shared session. Switching apps, losing the target, pausing or
   exporting ends it too. Regular writing capture follows its own settings.
5. Open **Review records** and check each shared item you want to export.
   Shared records start excluded. Removing them from Write does not affect
   the original conversation or any previously exported copies.

Signal group chats and DMs and Slack conversations use visible message
bodies from macOS Accessibility. Both sides may appear, including a sent
copy of your own recorded draft. No message database or workspace history
is downloaded. Thread panels, media and reactions are unsupported. Scrolling,
changing layouts and messages arriving off screen can cause gaps.
Google Docs uses repeated observations of the same visible canvas to estimate
insertions even when nobody is typing on this Mac. It can miss replacements,
deletions and off-screen edits. There is no verified author attribution.

If the reader cannot verify a view, choose **Paste text** and paste an
approved excerpt. With audio enabled you can also paste a call transcript.
Each paste is one record of up to 64 KB. Review names in pasted text.
The JSONL kind is `collaborative_text`. Its `shared` object carries a random
session ID and a capture method. Times refer to observation, not sending.
A setup import cannot start a shared session. Focus projects omit this feature.

## Signal Desktop

Choose **Signal** under **Configure…** or import a setup that offers it.
Signal alone requires Accessibility. Write tracks new text in the focused
Signal message box while the app is in front, including unsent drafts.
Outside Shared capture it skips conversation history, incoming messages and search. If Write
cannot verify the editor, click in the message box and wait for
**Signal · field active**. A prefilled draft establishes the starting point.
Write checks for an empty editor as soon as it gets focus. If macOS reports
typing late, Write can keep the first character or a space when the next
edit confirms it in the same message box. A first character already present
before Write can verify an empty editor may still be skipped.

For an isolated check, choose **Test capture → Signal**, then **Start test**.
Click an empty **Note to Self** composer. Wait for **Empty draft detected**,
type a sample, correct a word, and check the preview. Stop the test before
clearing the sample. You can leave it unsent. A test is separate from
the project.

Review Signal entries under **Review records**. A field clearing ends a
draft. JSONL keeps the source as `Signal` and leaves submission unconfirmed.
Incoming messages require the separate **Shared capture…** workflow above.
Selecting Signal for writing does not enable its separate call option.

## Microsoft Teams and Google Meet in Chrome and Safari

1. Get everyone’s agreement before using call transcription. Write displays
   the recording state on this Mac only. It sends no participant notice.
2. Open **Configure… → Call and voice transcripts**. Under **Auto-start on
   joined calls**, choose **Teams in Chrome**, **Teams in Safari**, **Meet in
   Chrome** or **Meet in Safari**. Each choice is independent. Existing Meet
   settings leave Teams off. **Select all** and imported setup files leave
   automatic calls off on a fresh project.
3. Complete **Set up permissions…** if shown, then choose **Start project**
   or **Save and resume**. Look for **Watching for joined calls**.
4. Join one call in the selected browser with English controls. For Teams,
   choose to continue in the browser. Keep the call visible until Write
   shows the mic indicator. You can then switch tabs in Safari and Chrome.
   Write follows the original tab while it can verify the same meeting
   and read its current controls. You can also work in other apps. All audible
   tabs of the chosen browser can be included. Mute unrelated tabs and use headphones.
5. Leave the call to finish automatically, or choose **Finish transcription**
   to save the last verified words and suppress that call. **Retry automatic
   calls** clears the suppression. **Pause** stops capture immediately and
   discards unfinished audio. Resuming reactivates the watcher.
6. Open **Review records**. New browser call mic segments show the service
   and browser, such as **Teams in Chrome · Microphone**. Speech starts
   excluded. Check the text and estimated speaker numbers before including
   any segments in a local export.

Write checks the browser address and the English leave and microphone
controls. A Teams chat, a meeting invitation or a lobby alone cannot start
transcription. Some Teams layouts hide the controls or their identifiers
from macOS. If Write loses the controls, return to the call tab. Write
discards unverified audio and can resume the same automatic session within
four seconds. After that, Write watches for a new session.

The default mic is a separate track. Mic audio is discarded when muted,
subject to polling delay. The device stays open during mute. Use Finish
or Pause before speaking privately.

For manual recording, choose **Transcribe audio… → Voice call** and select
the matching service and browser. **Teams** by itself selects the desktop
app, which supports manual sessions only. **App playback** leaves the mic
off. **Mic only** works independently of call mute.

Whisper transcribes English locally. WeSpeaker estimates anonymous numbers
for remote voices, one per speech segment. Short turns may be unlabeled.
Overlapping voices, echoes and fast speaker changes can cause errors.
Numbers reset per session. No voice profiles, participant list, meeting
address or audio files are saved by call transcription.
See [audio checks and troubleshooting](Tests/SafariAudio.md).

## Proposed AIS data collection Drive

This build only exports locally. Keep the Drive restricted to the people
responsible for the collection. A future version could work as follows.

1. Give each contributor a private destination. Test isolation with dummy
   files and two accounts. A contributor should never see another folder.
2. After local review and export, offer **Send this export** with the
   destination and selected record count. Queue only that final JSONL.
   Never sync a project directory, drafts, excluded records or audio.
3. Send through a service that can deposit into the assigned folder. Keep
   shared Drive credentials out of the app. Deduplicate retries using an
   export ID and checksum. Show pending, sent or failed status and a receipt.
4. Let the contributor cancel a pending upload or request deletion using
   the receipt. Agree on retention before enabling delivery. Make automatic
   delivery after reviewed export a separate opt-in.

## ChatGPT desktop replies

Check **Coding agent transcripts** in **Configure**. Send a prompt
while recording. You can work in another app or another chat. Write keeps
checking each pending turn in its original window through Accessibility.
If ChatGPT unloads the conversation, reopen it in the same window within
an hour of sending. Leave the completed answer visible for a few seconds.
You don't have to click the input. Keeping chats open in separate windows
gives Write a chance to pick up both answers immediately.
Minimized windows can still work if macOS exposes the message text.
If it disappears, Write resumes checking when you restore the window.

Write skips an answer if it can't verify the sent prompt and a completed
reply. Pausing, quitting, or stopping cancels pending checks. No extra
ChatGPT sign-in or screen recording is needed for these checks.

**Review records** shows each matched prompt directly above its answer.
JSONL keeps the observations in time order. Both rows share a local
`turnId` equal to the prompt's `id`. The answer also keeps its `replyTo`.
Excluding the prompt excludes its answer. Excluding only the answer leaves
the prompt without a `turnId`.

Write keeps visible assistant updates in order with the verified final
answer. Repeated samples of a growing message update the same preview.
When updates are available, **Copy full reply** copies the included updates
and answer in order. User drafts stay separate. A live preview alone does
not count as a finished answer.

The JSONL export offers three views of the same response. Choose the
one that fits your analysis to avoid counting the answer twice.

| Field | Contents |
| --- | --- |
| `fullText` | Included public updates followed by the final answer, separated by blank lines. With no updates this equals `text`. |
| `text` | The final answer alone. |
| `assistantMessages` | When updates are available, an ordered list with `phase` set to `progress` or `final` and `text` for each message. |

### Agent transcripts

Choose **Agent transcripts** in the project window to read the prompts,
updates and replies already in the project, oldest first. Use the conversation
menu to switch chats. During each recording interval, Write gives each
identified CLI session a random local conversation ID. The provider’s ID
stays out of the export. Pausing or restarting begins a new interval.
**Other recorded exchanges** can include messages from different chats.
If Write saw a whole desktop draft and the input cleared, the draft stays
here while Write looks for a reply and after the check ends. Clearing the
input can also mean deleting the draft. These drafts count separately
until a reply is linked. Changing views leaves the export selection alone.

If you send a follow-up before Write finishes checking a Codex desktop
answer, Write can retry the previous turn while the original prompt and
completed answer are still available in the same panel. This uses the
active recording and requires no earlier history access.

Under **Coding agent transcripts**, expand **Earlier ChatGPT history** and
enable **Collect earlier messages in recorded ChatGPT chats**. This is a
separate choice for each project. It can bring in messages written before
the project started or while recording was paused. Leave it off if you
only want writing from active recording intervals.

While recording, open the conversation and leave it in front for a few
seconds. Write checks the loaded turns for a unique saved exchange or a
distinctive submitted prompt with a missing answer. It can match a recorded
chat after the one-hour live check ends. There's no need to type or send
anything. **Agent transcripts → Earlier ChatGPT messages** shows the scan result.

Write can collect completed turns on both sides of the match. It also checks
for missing public updates when an already recorded final answer matches.
Recovered updates have their own inclusion checkbox on that reply. Long
chats can be incomplete when ChatGPT unloads older messages or omits labels.
Ordinary recording leaves the scroll position alone. As you scroll up, pause
briefly with a few turns in common between pages. An exact shared exchange
lets Write connect the pages after the recorded prompt goes out of view.

To have Write scroll, first choose a matched conversation under **Agent
transcripts**. Click **Load older pages** and return to that ChatGPT chat
within 45 seconds, with a selected prompt and reply in view. The scan
scrolls upward and leaves the chat at the last page reached. Switch apps
to stop. It stops if the chat changes, a reply starts, or the next page
cannot be verified. Some versions of ChatGPT offer no native scroll
control. In that case scroll manually or read a local export.

To fill gaps or match a chat already in the project, use **Review records →
Read ChatGPT export…** while recording. Choose a local ChatGPT export ZIP
or the conversations JSON files together. Write inspects the selected files
locally. It keeps visible text on the active branch of a chat with a
unique match, including completed turns after that match. It checks the prompt
and answer, or a distinctive prompt and its send time. Hidden instructions,
tool output, attachments, and abandoned branches are skipped. If you
removed an observation before this feature was enabled, Write has no
record of that removal. Review the results before sharing.

Earlier messages start unchecked. Select specific rows or use **Include
earlier messages** after reviewing them. Excluding the recorded prompt
also withholds its earlier context. Deleting it removes its attached context.
In the JSONL, historical rows have a local `conversationId` and a `history`
object. The object records the capture method, linked prompt, message
order and original send time when available. On these rows, the usual
start and update timestamps describe when Write collected the text.

## Progress updates in coding sessions

With **Coding agent transcripts** enabled, the coding readers keep public progress
messages together with the final reply. Claude Code can emit text before
a tool call. Codex CLI can mark an interim message as commentary.
Write keeps these updates in order under the same prompt. Raw tool inputs,
tool results and private reasoning blocks are excluded by the log readers.
A paused, aborted or incomplete turn has no saved progress without a
confirmed answer. The JSONL field `assistantMessages` uses the same
`progress` and `final` phases described above.

On Claude desktop, keep the conversation open as it streams. Write looks
for stable, visible text in the numbered reply. Short-lived messages can
disappear between reads. When the app presents multiple steps as one
finished answer, they may stay together. Reopening a chat cannot recover
text Claude no longer exposes.

## Codex CLI replies

Check **Coding agent transcripts**. Start or resume recording,
then send a new prompt in the CLI. Write reads the local session files even
when you switch apps. Once the turn finishes, look for **Codex CLI** and
**Agent reply** under its prompt. No hooks or screen access are
required for CLI replies. Earlier turns stay out of the project.

## Claude desktop replies

Check **Coding agent transcripts**. With recording active, send a
new prompt in the Claude desktop app. Leave that conversation open while
Claude finishes. You can switch to another app. Look for **Claude · Agent
reply** in Write under the matching prompt. This uses Accessibility
and requires no Claude Code subscription. Pausing cancels pending replies.

## Local Codex response hooks (optional)

For automatic completed replies, pause and quit DiffData Write, then run
`./start --codex-hooks`. Review and trust the three DiffData commands using
`/hooks` in Codex, and resume recording with ChatGPT desktop replies enabled.
Open a **local** Codex chat in the ChatGPT desktop app and send a prompt.
DiffData's status shows whether a local hook prompt or completion was received.
The completed reply is attached to an already recorded matching prompt;
no screen reading is needed for this path. No output is sent outside the Mac.
Use `./start --remove-codex-hooks` to unregister only DiffData's handlers.

The [hook documentation](https://learn.chatgpt.com/docs/hooks) describes
command hooks for local Work and Codex sessions. Personal cloud-coordinated
ChatGPT chats do not support them. Installing the local hooks cannot enable cloud hooks.
