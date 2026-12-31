This is the repo for the (macOS) diffdata collection tool.

For a fresh install, run this in Terminal.

```sh
git clone https://github.com/davidcrispell/diffdata-write.git && ./diffdata-write/start
```

## Requirements

- macOS 14 or later
- Xcode Command Line Tools (`xcode-select --install`)
- Accessibility permission for text field capture
- Screen Recording permission for Google Docs OCR

## Safari and Google Meet transcription

For offline English Whisper, run `./setup-audio && ./build.sh && ./start`
from the repository root before your first install. Setup needs CMake.
Builds without Whisper require on-device Apple Speech.

Enable **Safari and voice transcripts** in Configure. Resume the project
and choose **Transcribe audio…** for each session. Choose **Safari playback**,
**Google Meet in Safari** or **Mic only**. Mute other Safari tabs and get
everyone’s consent. Keep the joined Meet tab selected for call transcription.

Choose **Finish transcription** to keep the last phrase. Transcripts start
excluded from exports. Check them in **Review records** before including them.
See [setup, permissions and live checks](Tests/SafariAudio.md).

## ChatGPT desktop replies

Choose **Include ChatGPT desktop** under **Agent replies**. Send a prompt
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

For Work Mode turns the live preview keeps public updates in order while
ChatGPT switches between messages. Repeated samples of a growing message
update the same preview. Write saves these updates with the verified final
answer. In JSONL, `text` remains the final answer. When updates are available,
`assistantMessages` contains the ordered messages with `phase` set to
`progress` or `final` and `text` for each one. Tool activity and hidden reasoning
aren't collected. A preview alone does not count as a finished answer.

### Agent transcripts

Choose **Agent transcripts** in the project window to read the prompts,
updates and replies already in the project, oldest first. Use the conversation
menu to switch chats. **Other recorded exchanges** contains paired prompts
and replies whose conversation Write hasn't verified. These can be from
different chats. Changing views doesn't change the export selection.

In **Configure → Agent replies**, choose **Include ChatGPT desktop** and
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

## Codex CLI replies

Select **Codex CLI** and enable **Agent replies**. Start or resume recording,
then send a new prompt in the CLI. Write reads the local session files even
when you switch apps. Once the turn finishes, look for **Codex CLI** and
**Agent reply** under its prompt. No hooks or screen access are
required for CLI replies. Earlier turns stay out of the project.

## Claude desktop replies

Select **Claude** and enable **Agent replies**. With recording active, send a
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

[Hook documentation](https://learn.chatgpt.com/docs/hooks): local-only Work
and Codex support command hooks; personal cloud-coordinated ChatGPT chats do
not. Installing the local hooks cannot enable cloud hooks.
