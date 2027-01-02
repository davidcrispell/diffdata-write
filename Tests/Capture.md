# Measuring character capture in DiffData Write

These are developer tools. They add no setup steps to the installed app.

| Command from the repository root | What it measures |
| --- | --- |
| `./Tests/measure-capture --latest` | Last completed fixed-sentence test per app. Separates the longest verified read, final diagnostic records, and temporary export replay when possible. |
| `./Tests/measure-capture` | Recorded editor samples through a temporary project, three synthetic prompt streams, and document failure cases. |
| `./Tests/measure-capture --day` | The same checks plus 480 linked prompt and reply pairs in local transcripts and 480 separate entries over eight simulated hours. |

The runner compiles with the Xcode command line tools. The binaries in `build/` can be rerun from the repository root until the source changes. The runner never installs or starts a recorder. Only `--latest` reads the local Diagnostics folder. It skips free writing, missing samples, and incomplete tests. Logs keep no document text. An unknown fragment remains unscored even if its length looks right.

## Scoring

Compare the final intended text with the exported fragments in their saved order. Count the longest common subsequence of Swift characters divided by the expected length. Report additional characters, record count and fragment count separately. One exact record with one piece is the target for a single continuous edit. Ignore superseded checkpoints and removed output IDs. For edits, verify deletions disappear and pre-existing text stays out. Keep repeated prompts as distinct events. Check individual missing spans when repeated words make alignment ambiguous.

The fixed public sentence is defined by `FixtureValue.phrase`. In [desktop-sentence.json](Fixtures/desktop-sentence.json), each row holds microseconds from the first read, verified sentence prefix length, the marker index in `FixtureValue.suffixes`, and the UTF-16 caret position. All selections were collapsed and each trial had one field. These are synthetic test inputs recorded on build 24 with the real editors. No personal writing, document identifiers, screenshots or chat histories are fixtures.

| Timing | Interpretation |
| --- | --- |
| Observed | The automated inputs had a capped keyboard activity age of 60 seconds. Saving nothing in that case is a control against admitting unattributed text. |
| Fresh | A simulated update occurred 35 ms before each field change. |
| Coarse | Stress case with a 500 ms activity clock and delayed updates. Individual pastes can remain unconfirmed. |

The runner feeds existing Swift recording and JSONL export code with these values. It cannot recreate focus, the actual system event stream, or a real capture session. The Docs cases start with generated recognized lines. They isolate paragraph tracking from the Vision recognizer. Synthetic CLI and desktop prompt files test the actual tail readers with partial writes. No client sends a prompt.

## Live iteration

1. Preserve previous numeric results before starting another test. Write replaces one file per source and clears its in-memory preview. Use **Test capture → Test sentence** and the specific source. A test is separate from the project.
2. Use a dedicated empty scratch document or a verified empty, unsent composer. Ensure the target is actually frontmost, the correct document is focused, and a blank baseline has been read. Background input can reach an app without activating it. Discard runs with no readable samples.
3. Send the known phrase as separate keys at roughly 100 ms per character. Run insertion as a separate trial. Never submit test prompts or send a message. For Slack use a recipient-free composer. Wait for the final field reading or OCR match, stop the test, then remove only the verified synthetic input.
4. Use `--latest` before repeating a source. A complete read and empty output can coexist. Track the activity clock, OCR fallback count and acquisition rate. Avoid treating automated clock failures as human recall estimates. When the activity timer stayed capped and the full phrase was observed, the runner also replays a copy with simulated fresh activity. This isolates the timing assumption. Keep the normal activity checks enabled.
5. For natural writing use a known longer sample and compare the live preview before leaving the test. Include corrections to earlier words, paragraph breaks, wraps, scroll, switching documents and a pause. Never infer exact text from free-writing lengths alone.

## Long sessions

The simulated day checks temporary storage, ordering, IDs, repeated content, pauses, sleep callbacks, a paused relaunch, a live relaunch and export. Wall-clock runtime, idle resource use, actual OS login, screen capture, crashes and continuous operation still need an enrolled session. In a future voluntary workday trial, check short known samples at the beginning, around a restart or pause and near export. Record coverage by app and time interval, longest unexpected gap, duplicate and extra characters, and any content from a paused period. Count ordinary writing without a known reference as unscored. Do not use the three-minute diagnostic mode as an all-day recorder.

## Live four-source check

For a regular project, use **Configure → Coding agent transcripts** and review the selection before starting. Open **Agent transcripts** to see counts per client. Run two simultaneous CLI sessions with different questions and check that each stays in its own conversation. Pause, resume, and check that no message from the gap appears. The CLI session gets a new local conversation ID on resume.

For an isolated check without changing the main project, use the developer app below.

Run `./check-agents` from the repository root. The first launch builds **DiffData Write Check**. Later launches open the same signed copy. The build number appears inside the window. This is a developer test with a separate temporary local project.

1. Approve Accessibility for **DiffData Write Check** if requested. Start once. Both CLIs read new turns across all folders. Claude desktop and ChatGPT/Codex desktop can include ordinary chats and drafts. Keep unrelated conversations closed while testing.
2. In each client, send a different open-ended message and compare the actual answer with the captured text. Each client has a reply count. A count alone cannot establish completeness. **Show drafts** reveals otherwise hidden field edits.
3. **Read open Claude chat** explicitly includes earlier turns in that conversation. Use it only with a test thread. Repeat to check for duplicates. Check long replies with lists and equations separately.
4. Pause before returning to private work. Resume with **Start**. Quit clears the temporary review. No export, login item or hook installation is needed.

Look for **In progress** while an eligible turn is active, then **Progress 1**, **Progress 2** and **Final answer** on completion. A single reply can have several steps. With a CLI, try an open-ended task that includes a short update before a tool call. With Claude desktop, keep the chat open. Compare the visible checkpoints with the captured text. Try pausing before a turn finishes and check that the incomplete preview disappears.

For a reply with progress, use **Copy full reply**. Check that each public update appears once before the final answer and that the copy excludes the prompt and any unsent edits. In the main Write review, an unchecked history update should stay out of the copy and the exported `fullText`. The separate `text` field should still contain only the answer.

After editing the recorder, `./Tests/build-agent-check --stage` can verify and package the next build while a check is running. Quit the check once its results are no longer needed and run `./check-agents --update`. The updater refuses to replace a running check. It keeps the original app path and bundle identifier. A changed ad hoc signature can still require renewed Accessibility approval. Use the same explicit `DIFFDATA_SIGNING_IDENTITY` for signed development builds. The launcher never resets permissions.

## Agent replies

In a fresh **Configure** screen, check that **Coding agent transcripts** is on. It covers Claude Code, Codex CLI and both desktop clients, including visible progress and replies. Earlier ChatGPT history should be off.

1. Pick a writing source and both Meet browsers. Turn **Coding agent transcripts** off and back on. Verify those other sources stay selected.
2. Clear all, then select only **Coding agent transcripts**. Verify the checklist asks only for device control. Confirm the four clients in **Agent transcripts** after starting.
3. Open a narrower project or import a restricted setup. Verify no client or reply access has been added.

Choose **Save and resume** for an existing project. The recording window shows whether ChatGPT desktop replies are on. Changing the scope, pausing, sleep and restarting can discard unfinished matches. Turning replies off leaves earlier records in place. In **Review writing**, deselect a reply to retain just the prompt, or use **Exclude replies** to deselect all saved replies. Excluding or deleting a prompt also excludes or deletes its reply.

Existing projects keep the scope they chose. On build 28, **Include agent replies** alone did not cover visible ChatGPT replies. A project that also enabled **Read visible ChatGPT replies** keeps both settings on upgrade. The desktop reader uses the existing Accessibility grant. It never clicks controls, reads the clipboard or takes screenshots.

| Selected source | Evidence for a reply |
| --- | --- |
| Codex CLI | A final assistant message or completed turn after a new user event in the same local session. Explicit commentary is saved as progress. A tool call disqualifies an unmarked tentative answer. |
| Codex chats | For local desktop sessions with completed message items, Write links the last final answer to the latest user message in that turn and waits for turn completion. ChatGPT desktop can also use the text shown by the foreground app when that option is selected. |
| Claude Code | Public assistant text preceding tool use can be retained as progress. New blocks with the same message identifier can arrive before an empty stop record. If the client is unspecified, Write requires a matching CLI history entry in that session. |
| Claude desktop | Identified local desktop coding sessions use the transcript. Ordinary chats use the numbered message reader. A visible checkpoint must persist across two samples and match the completed turn. Short-lived messages may be missed. |

### Checking a visible answer

1. Send a two-paragraph prompt in Codex desktop. Check **Agent transcripts → Other recorded exchanges** before a preview appears. The complete message should be visible as a draft.
2. Switch away during generation, then return. If a reply arrives, check that the same row now has one answer. If the app no longer exposes the answer, pause and reopen the project. The draft should survive with **No linked reply** and its original export selection.
3. Send a follow-up immediately after a long response finishes. If the same prompt and completed answer remain accessible with speaker labels, check the first turn for the original reply. The follow-up and its progress should stay separate.
4. In both Codex and Claude desktop, type a paragraph, wait a few seconds and switch to Write. Check that neither review view shows this unfinished text. Return, replace a word in the middle, add a second paragraph and send. Both views should show one complete final prompt. Check the JSONL for the same text with no intermediate versions or isolated edits.
5. In a separate test, clear the whole input by deletion. Expect the last complete draft marked unconfirmed. Pause with another draft still in the input. It should remain absent after a restart and export.

While recording, send a fresh, non-sensitive prompt in ChatGPT desktop. **Test capture** is isolated from project capture and does not read replies. The same open chat can finish in the background. If its text is unavailable, return to the chat. After a few seconds, **Review writing** should show one **ChatGPT reply** with a preview of the linked prompt. **Add reply…** remains optional. A local session confirmation can replace a visible estimate while retaining the record ID and exclusion choice.

Build 34 reads text through macOS Accessibility. It follows the composer that sent the prompt, including when an inline Question form takes focus. It checks the message column and the app's completion controls on each pass. It can still match a prompt above the viewport when the app keeps that message in the conversation's accessibility tree. If the chat was blank or unavailable before send, Write checks for the exact new prompt during generation. For a distinctive prompt that has not previously been captured, a witnessed Stop control can also establish freshness when the exact submitted message is first accessible after completion. A previously completed exchange with the same words cannot establish a match by itself.

Sometimes the first observation already contains a single letter or digit. With visible ChatGPT replies enabled, Write can check a possible missing initial against a newly displayed user message. It requires recent input, a measured caret, several edits and a single insertion covering the remainder of the prompt. This candidate stays in memory until the entire message and completed answer have matched twice. Only the complete draft and its linked answer can then enter the project. The export flags the verified initial for review and leaves submission unconfirmed.

An automatic match requires an observed composer clear, the exact sent text and a distinct answer. Write skips recognized work summaries and waits for completion controls or a transition from Stop to Send on a marked turn. It verifies the same answer at least 1.2 seconds apart. A Work conversation can be watched for up to an hour. Each Work prompt has its own pending watch. Switching apps, opening another window or temporarily switching conversations retains the watch. It checks the original open chat, including in the background, when macOS exposes the message text. A pause, deletion or restart ends the watch. If ChatGPT omits a message, hides its completion controls or changes the conversation, the reply can be missed.

The project window shows the most recent desktop match status. The latest code for each client is in `LastChatGPTReply.json` or `LastClaudeReply.json` next to the project’s `Entries` folder. `RecentChatGPTReplies.json` and `RecentClaudeReplies.json` keep up to four attempts in order, with up to twelve status codes per attempt. These private diagnostics contain no chat text, timestamps, message IDs or URLs. ChatGPTReplyLayout.json contains only accessibility role names, approximate element dimensions, counts and match flags from the last scan. They stay out of the export.

| Code | Interpretation |
| --- | --- |
| `noBaseline`, `noPage`, `limit` | The reader lacked a pre-send snapshot of message identities, a verified page or a complete bounded scan. |
| `notFocused`, `noAncestry`, `noPane`, `unsafePage` | The chat input lacks focus, its window could not be verified, a conversation pane could not be isolated, or the page was outside the selected client. |
| `awaitingEcho`, `disconnected` | The reader is waiting for a fresh prompt in a new chat or for the chat view to finish loading. |
| `waiting`, `noText`, `noPrompt`, `noAnswer` | Write started matching, the app exposed no new text, the prompt did not match or the answer is missing. |
| `noFinish`, `streaming`, `checking` | The response controls are missing, generation is active or stability is being checked. |
| `changed`, `ambiguous`, `rejected`, `expired`, `left` | The conversation changed, boundaries were unclear, filtering rejected the text, time ran out or focus moved. |
| `noVisibleBaseline`, `noVisiblePane`, `noVisibleText` | The second read lacked a verified pre-send pane, could not locate one while checking the answer, or found no new visible message text. |
| `noColumn`, `noAlignedPane`, `paneLimit` | Write lacked a reliable editor position, found no aligned conversation pane, or reached the time or size limit for checking the layout. |
| `verifyingPrompt`, `partialPrompt` | Write is checking a possible missing initial against the sent message, or the observed prompt is incomplete and the reply cannot be linked. |
| `attached` | The participant added an answer in review while Write was waiting for it. |
| `unsaved` | An answer matched but could not be stored with its prompt. |
| `saved`, `session` | A visible answer was saved or a pending match was fulfilled by a local session. |

### Adding a missed answer

**Add reply…** is an optional fallback in **Review writing**. It can appear while the automatic matcher is still waiting. To add a missed answer while recording with ChatGPT desktop replies enabled, choose an included, complete ChatGPT prompt with no linked answer. Check the prompt preview, paste just the final answer, and choose **Save reply**. Write marks it **Added in review**. The JSONL method is `user_attached_reply`. Exclude this method when measuring automatic recall. A later session match will leave the participant's attached answer intact.

### Export and validation

In JSONL, join the assistant row’s `replyTo` to the prompt’s local `id`. Use `role` to separate `user` and `assistant`. A confirmed prompt has `kind` set to `submitted_prompt` and `submissionConfirmed` set to true. Replies have `kind` set to `agent_response`. For high-confidence pairs, require a confirmed prompt with a `submitted` quality tier and a reply with an `agent_response` tier. A visible reply carries the `visible_reply` flag and `review` tier. A draft can still be unsent. Provider session identifiers are used only in memory.

The readers skip separate tool calls, tool results and reasoning blocks. Final text can quote sensitive content, so review the export before sharing it. Session formats vary. Missing or ambiguous completion markers, disallowed text, very long messages, changes in focus and unavailable transcripts can cause gaps.

Run `./test.sh` for synthetic matching, consent and exclusion checks. Run `./Tests/measure-capture --day` to measure exact links, duplicate rows and character preservation through a pause, sleep and relaunch using generated session files. The four simulated clients include a Claude desktop coding transcript. The desktop fixtures exercise pane discovery and the production tree walker with generated accessibility nodes. They cover both pane orders, visible reply controls, missing labels, route changes, rebuilt editors, multiple panes and excluded sidebars. Real app labels, grouping and focus behavior still require live validation. Visible text can lose formatting, inline assets or code. Check the review flag before using it as exact training data.
