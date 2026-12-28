# DiffData Write

A local writing recorder for Apple silicon Macs running macOS 14 or later. The download includes the app and its source. No browser extension, account, runtime download or administrator password is needed for the standard installation.

## One project, four steps

1. **Install.** Run `./start` in the unpacked folder. It installs DiffData Write in your Applications folder and opens setup. Use the same command for updates and reinstalls. The app automatically refreshes missing permissions for selected sources. **Updating an existing project for Docs and Codex?** Run `./start --docs-and-codex` instead. This preselects Google Docs, on-device recognition and Codex chats while keeping existing entries and other sources. A paused copy can close for the update. If it’s still recording, use **Pause and Quit** first.
2. **Choose sources and approve access.** Setup requests **Accessibility** for focused writing fields, then **Screen Recording** when Google Docs recognition is selected. Approve **DiffData Write** in macOS, then return to setup for the next prompt. Approve any direct-window prompt if you want Docs capture. Follow any **Quit & Reopen** request. The app keeps your choices and checks again when it comes back. Select **Open at login until the project ends** if desired. Click **Start project** or **Save and resume**.
3. **Write normally.** Setup closes. The menu bar shows recording status. No per-document setup, manual save or required review. Sleep and switching users suspend collection. An intentional pause stays paused.
4. **Export.** Choose **Export project…** from the menu bar and save one JSONL file. A successful export ends recording and turns off the app’s project login setting. Canceling the save panel or failing to save keeps the project open. Nothing is uploaded.

**For CLI prompts only**, run `./start --prompts-only` on first install. This skips permission requests and collects only new Codex CLI and Claude Code history entries. You can add desktop apps or sites later under **Configure**.

## Optional capture test

Choose **Test capture** in the window or the menu bar. **Pause & test** saves pending project edits and pauses recording first. If the project is paused, you can also install or upgrade straight to the test screen with `./start --diagnose`. If macOS reopens the main window after permission changes, click **Test capture** again. The app remembers your pending test source and mode.

1. Choose **Codex chats**, **Slack** or **Google Docs**. Leave **Free writing** selected. Wait for any access checks and click **Start test**.
2. Focus a desktop chat draft or Google Doc. Give the reader a moment to see the starting text, then type anything. Try a correction such as changing `fourty two` to `forty two`. You can leave the chat unsent. In Docs, give recognition a few seconds before and after typing.
3. Watch the preview or click **Stop test** to see the final records. Correcting an active draft can update one record in place. You may see several records if you switch fields, scroll or pause for a while. Google Docs estimates can miss changes or include someone else’s edits.

**Free writing** shows the new edits that pass the recorder’s usual checks. The preview can change as recognition finishes. It does not show every keystroke or the entire page. The preview stays in memory until you choose **Test again** or **Back to app**, quit, put the Mac to sleep or switch users. A paused project stays paused. For writing you want to keep and export, use normal project recording and **Review writing**.

Each test uses only the selected source for up to three minutes or 4,096 events. It skips history imports, leaves login settings alone and saves no test entries to the project. Starting another test replaces the diagnostic log for that source. The other sources’ logs remain available.

### Optional sentence check

Choose **Test sentence** before starting, focus an empty desktop composer or blank Doc and type `Blue kites fly over 42 trees.` once, including the period. **Best read** shows the longest observed prefix. **29/29** means a reader saw the full sentence. **Passed** requires exactly one complete matching output record within the test limits. Only verified parts of this sentence appear in this mode. Older measurements cannot recover other text.

### Troubleshooting

- `./start --report` shows the latest measurements and decisions for each tested source. Results are provisional during a test. Free writing reports show lengths and counts. The text is available only in the test window.
- **Google Docs** separates image failures from OCR failures. If recognition throws an error, the app can retry once using a different Vision recognizer on a fresh copy of the same document crop. It takes no extra screenshot. It skips retries for cancellations, memory errors and page limits. An empty retry cannot erase a draft. **Recovered** counts successful retries. The report includes timing, activity, decisions, error categories and available numerical codes. From 0.6.6, **Docs line tracking** shows when a new line was held for more evidence, confirmed, followed or discarded. Look for **draft length** in the timeline to see when an estimate grew or stopped. A recovered frame can still have transcription errors.
- **Chat** reports show read triggers, value and caret fallbacks, activity checks, field changes and retries. In sentence mode, compare the raw Accessibility prefix, the chosen field sample and the output. A full raw value with a shorter chosen sample points to the read path. A full sample with partial output points to edit handling.
- `./start --replay` replays a continuous sequence of known **Test sentence** chat samples through the current edit logic and a temporary export. Unknown values and field changes split sequences. The first sample is treated as preexisting. The replay cannot reproduce scheduling, permissions or the editor itself. Free writing and Docs have no text replay. Neither offline command installs the app or starts capture.

The owner-only logs in `~/Library/Application Support/DiffData Write/Diagnostics/` are `Codex.jsonl`, `Slack.jsonl` and `GoogleDocs.jsonl`. Older `Latest.jsonl` logs remain readable. The logs contain measurements such as lengths, timing, decisions, record numbers and error codes. Sentence mode also stores matching positions and selections for known values. These measurements may reveal typing patterns. Logs contain no free-form text, screenshots, key values, URLs, window titles or session IDs. Delete the corresponding file to discard a log. Nothing is uploaded.

## Startup checks

Each selected source shows what the app could verify. **App reachable** checks the app’s Accessibility connection without reading a draft. **Browser reachable** checks for an accessible browser. These checks cannot verify the contents of a particular editor. A CLI check opens the history file without reading messages. **Session folder found** means local Codex sessions may be available even when the CLI history file is missing. These labels describe connections. After you start, the project view shows the number of saved entries by source.

With Google Docs recognition enabled, setup waits for macOS permissions and then exercises the same ScreenCaptureKit API used for Docs. It only tests DiffData’s own visible setup window and immediately discards the image. A menu-bar-only login without a visible window initializes the window list without taking a test image. The OCR test reads generated text. The app never requests audio from the capture stream. macOS controls when it asks for approval and may prompt again. If the test fails, use **Retry test** or **Restart & check**. Disabling Docs recognition skips this check.

## If access still shows as missing

Look for **DiffData Write** under Privacy & Security. On macOS 27.0 through 27.2 the Accessibility pane is called **Device Control and Data Access**. Choose **Screen & System Audio Recording** for the Docs canvas. Other apps named DiffData or DiffData-Screen have separate switches.

**Reinstalling or upgrading** with `./start` checks the installed app’s access. As of 0.5.2, the app automatically resets each missing permission once for the current user and selected sources. This can clear an old approval or a previous denial. Working permissions stay in place. If you start the reinstall with only chat selected, Screen Recording stays untouched. Selecting Docs with OCR later in that setup or test session checks it once, even after an Accessibility restart. If a reset is needed, setup reopens and macOS asks you to approve access again. The app keeps your project and choices. Click **Save and resume** when the checks finish.

Opening DiffData Write directly, signing in to your Mac, and macOS **Quit & Reopen** never trigger an automatic reset. First installation uses normal permission prompts. CLI-only installations skip these checks.

If the automatic refresh fails, use **Refresh access…** in setup to review the missing permissions and retry. A switch can still show approval for a previous build.

If you just granted access, **Restart & check** rechecks without resetting anything. Use **Allow…** to retry a prompt. If the app is missing from System Settings, choose **Show app in Finder** and use **+** to add `~/Applications/DiffData Write.app`.

The Terminal fallback `./start --repair-permissions` resets **both** Accessibility and Screen Recording for DiffData Write for the current user, then opens setup for fresh approval. It keeps source choices and leaves all other apps alone.

## Review and export

**Review writing** is optional. Open it to see one row per record and expand groups to inspect individual observations. The checkbox applies to the whole group. Expand a group to exclude or remove just one observation. A partially selected group shows a dash. Excluded observations never enter the export, and an exclusion breaks a group into separate records.

DiffData Write reads old entries in place. Old short Slack or Codex observations from the same source, separated by at most five seconds with no intervening record, appear together for review. Each group is limited to 90 seconds or 96 observations. Earlier versions stored whole seconds. The reader uses local file modification times to break ties when possible. These groupings cannot establish the original message boundaries. An ellipsis between pieces marks an uncertain gap. The app makes no guesses about missing words. Grouping does not change the saved originals.

**Export project…** still creates one local JSONL file. Each line has an ID, source, method, kind, start and update times, and the original fragments. Timestamps can include fractional seconds. If you already parse the data, read `fragments` for the verified pieces and use `text` only when present. There is no generated filler in either field.

| Record kind | What it means |
| --- | --- |
| `submitted_prompt` | An observed local CLI history or Codex submission event. A matching draft keeps its ID and exclusion setting. |
| `chat_draft` | Last observed text of a Slack or Codex draft. `edit.basis` distinguishes a draft that started empty (`empty_composer`) from a confirmed replacement (`composer_replacement`). Clearing it might mean send or discard. |
| `field_insertion` | New spans identified in a field. Preexisting text between spans is omitted. |
| `document_change` | A Google Docs OCR estimate. Authorship is uncertain. |
| `partial_text` | Earlier field pieces with uncertain boundaries. Grouped pieces include the original observation IDs and timestamps. |

`submissionConfirmed` requires evidence from a local submission source. `hasGaps` flags interrupted drafts, discontinuous pieces and legacy observations. If a field read remains ambiguous, `edit.interruption` can identify unconfirmed activity, a pending selection, an invalid range or an inconsistent editor value. New field records include `edit.basis`, `edit.revisions` and `edit.end`. Revisions count observed changes, not keystrokes. No text model, browser extension or external service is needed. The app does not add screenshots, window titles, browser URLs, project paths or CLI session IDs as metadata. The text itself can contain sensitive information.

## Capture limits

Slack and Codex can represent an empty paragraph with an invisible character. DiffData recognizes those markers, samples again when the editor reports text or selection changes, and keeps the latest observed draft across brief redraws and corrections. The recorder can wait up to 600 milliseconds at the start of a draft and 350 milliseconds during a correction for a further edit in the same focused composer. For a short addition, if activity returns during the first 350 milliseconds while the text and caret remain unchanged at the end, the recorder can wait up to 600 milliseconds in total. A further edit with recent activity must still extend that same text. The deadline never restarts. It can hold up to three UTF-16 units of unconfirmed typing while waiting for the activity signal. Backspace recovery is limited to text already identified as part of the draft. If an earlier value gives way to a single new character, a later edit with recent activity must show that new prefix growing before the recorder can treat it as a replacement. Repeated readings alone cannot confirm it. The earlier value stays out of the new draft. Words typed before the first readable sample or after the last sample can still be missing.

While you type in Google Docs, the app checks the visible text more often. If activity updates arrive later than the OCR frames, the recorder also checks whether the last reported activity time advanced. A brief gap can continue a related edit on the same line. These changes remain estimates and can include a collaborator’s edits. A short pause of up to eight seconds can stay within one edit. When recognition elsewhere on the page fluctuates, the app can follow an addition at the same position. If a short new line appears below a stable paragraph before typing activity updates, the app can wait up to 1.1 seconds for the line to grow and fresh activity to arrive. Identical lines above it cannot supply missing letters. The app uses only the text it reads on the new line. A scroll or a change of focus drops any unconfirmed line. Switching apps ends image acquisition immediately. The last verified images can finish processing locally. Pause, sleep, permission loss and export discard any unfinished results and keep the text already recognized.

| Source | Captured | Limits |
| --- | --- | --- |
| Slack desktop and web, Claude, TextEdit, Notes, Pages and other selected editors | Changes in the focused field, including unsent drafts | The app needs readable text and, in most fields, a caret position. Slack and Codex drafts tolerate brief read failures. Edits between samples, rapid focus changes and some custom controls may still be missed. |
| Codex chats | New text in the focused Codex desktop composer, including unsent drafts. With Codex CLI also selected, new user submissions in supported local Codex session logs provide a second source. | Some clients do not write local events. The desktop app must expose its composer. Identical drafts and submissions within 30 seconds are paired once. |
| Google Docs | Visible additions near recent activity in an identified editing window, labeled `docs_visual_change` | Apple Vision compares document crops in memory. Images are discarded. Changes from collaborators, wrapping and recognition errors can affect estimates. Keep recognition enabled for the canvas. If you switch off OCR, only fields exposed to Accessibility can be read. |
| Codex CLI and Claude Code | Prompts newly appended to their local history files | Requires a tool that writes the expected history. No terminal monitoring, old sessions, model responses or expanded paste attachments. |

The setup option for Google Docs estimates is selected by default for new projects. Clear it to leave new estimates out of the export unless individually selected. **Review writing** is optional. Exclusions are remembered across restarts. You can remove entries from the local store, but existing exported copies are independent. A new project starts with a separate collection.

## Controls and privacy

- Closing the window leaves the menu bar control running. **Pause** suspends capture. **Resume** creates new baselines and skips history added during the pause. **Stop** disables login startup and leaves the entries ready to export. **Pause and Quit** closes the app without scheduling an automatic resume. If macOS requests approval for a login item or restart after granting access, follow the system prompt.
- **Configure** pauses the current project while you change settings. Use **Add** for other writing apps or specific HTTPS sites. You can also supply an exact bundle identifier or hostname to the launcher, for example `./start --app com.example.Editor --site editor.example.org`. The flags `--no-vision` and `--no-prompts` narrow the initial choices. Quit an already-running copy before changing these initial choices.
- The app checks the focused field, caret position and elapsed time since keyboard or scroll activity. After a brief app switch, a whole chat draft can continue only if the field and its text match on return within two minutes. Pause, stop and export discard that continuity. It never installs a keyboard hook, reads key values or accesses the clipboard. An insertion can be a paste, suggestion or collaborative edit. Clearing a field can mean sending or discarding a draft, so the prior draft can remain in the collection.
- Standard secure fields, common credential labels, some sensitive-looking text and known password managers and terminals are excluded. These filters are imperfect. Pause before handling private material. Review before sharing.
- The CLI readers follow `~/.codex/history.jsonl` and `~/.claude/history.jsonl` when available. With both Codex options enabled, the app also checks new events under `~/.codex/sessions` for user prompts from interactive sessions. It skips past messages and model output. The app honors absolute CODEX_HOME and CLAUDE_CONFIG_DIR paths if present in its environment.
- The app keeps owner-only plain-text project data in `~/Library/Application Support/DiffData Write`. Recording choices and exclusions are stored in `Current.json`. Unconfirmed setup choices stay in `PendingSetup.json` across restarts until confirmed or canceled. New projects have separate folders in `Projects`. Existing 0.1 entries are preserved in place and open stopped with estimates excluded. Exporting does not erase local data.

## Build and checks

The bundled app has a local signature and is not notarized. Downloaded copies may trigger a macOS developer check. The default ad hoc signature identifies one exact build, so updates can require new approvals. For recurring releases, use the same Apple signing identity and bundle ID for every build. Set `DIFFDATA_SIGNING_IDENTITY` to the chosen code signing identity before running `./build.sh`. The installer keeps the existing signature and places only one runnable app in your Applications folder.

- `./start --check` tests chat corrections, Apple Vision on generated document images and a forced retry without installing or recording.
- `./test.sh` uses temporary synthetic fields, histories, session events, existing project settings and document changes. It covers editor redraws, noisy OCR results, repeated lines below a large paste, typing pauses and switching apps before recognition finishes. It also checks test isolation, retries, missing samples, redraws, unknown values and replay through export. Login, permissions and OCR results are simulated. Add `--vision` to run the generated-image checks with Apple Vision too.
- `python3 Tests/Installer.py` checks the launcher and a real change in ad hoc signature in a temporary home. Interactive launches and permission resets are simulated. The signed offline commands run on a generated test log in a temporary home.
- `./build.sh` rebuilds the compressed app in `build/DiffDataWrite.zip` for the current Mac. Building and running the source tests require Swift from Apple’s Command Line Tools.
