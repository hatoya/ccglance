# Changelog

Release notes list only what changed since the previous release.

## v1.24.0

- ccglance now runs on Windows. A C# / WPF client (`windows/`) is a port of the macOS panel: the same session rows, project groups, subagent / background task / scheduled prompt rows, nested Claude Desktop sub-sessions, PR indicator, mode and plan badges, crab animation and Display toggles, drawn from the same session files. The window never takes focus (`WS_EX_NOACTIVATE`, manual drag and edge resize), uses Acrylic on Windows 11 22H2+ and a solid panel on older builds, finds `node` on `PATH` or in the usual install locations (MSI, nvm-windows, Scoop, Volta), and ships as a single self-contained x64 exe with no Authenticode signature. Each release now carries `ccglance_windows.zip` and `ccglance_windows.zip.sha256` next to the macOS pair, and the Windows client updates itself from them with the same SHA-256 check. Not in this first version: the hover jump-to-terminal button, hiding the panel, and pinning to all virtual desktops. The client has been compiled and its hooks tested in CI on `windows-latest`, but it has not yet been run on a Windows machine
- The hooks work on native Windows: path handling, session file writes that retry when another process briefly holds the file, host detection (Windows Terminal ids), `gh` discovery, the Claude Desktop store under `%APPDATA%\Claude`, and launching the app on `SessionStart` from the location it recorded at startup. `install.js` / `uninstall.js` register the hooks the same way on both platforms. The session file contract both clients read is documented in `docs/session-schema.md`, and `node hooks/test/run.js` replays fixture events natively and with `win32` faked
- The macOS updater now picks the release asset named exactly `ccglance.zip` instead of the first `.zip` in sorted order. Clients up to v1.23.0 still use the old rule, which is why the Windows asset is `ccglance_windows.zip`: it sorts after `ccglance.zip`, so existing installs keep updating to the macOS build
- Release CI builds macOS and Windows in parallel and publishes only when both succeed; a new CI workflow runs the hook tests on Ubuntu and Windows and compiles the Windows client on pull requests and `main` pushes that touch `hooks/`, `windows/` or the crab frames. Scoop and winget distribution are wired into the release job and stay skipped until their tokens are set; winget also needs a manual first submission (`docs/SCOOP.md`, `docs/WINGET.md`)

## v1.23.0

- The panel can now be hidden. "Hide panel" in the right-click menu orders the panel out and puts a crab icon in the menu bar; clicking the crab brings the panel back where it was without taking focus. The icon is a template image, so it is white in dark mode and black in light mode, and it is only visible while the panel is hidden. The hidden state is saved as `ccglancePanelHidden`, so it survives a relaunch and an automatic update. Opening the app again (Finder, Spotlight, `open`) also restores the panel, as a way back when the notch pushes the menu bar item out of sight. While hidden, the 0.1s tick skips all view work; session loading, PR refresh and the other background work continue, so the panel is current the moment it returns
- Release builds now run on the `macos-15` runner

## v1.22.0

- Sessions that a Claude project thread starts on this Mac (through Remote Control) are now named after the message that opened the thread. Claude Desktop gives every such session the same `Local session (from a project)` title until it generates a real one, which often never happens, so several threads running in one folder were indistinguishable on the panel. The placeholder is now treated as no title at all: the hook recognises these sessions from the Desktop store's `remoteControlSpawn.projectThreadChild` and from the transcript's `projectsSession` lines, records `projectThread` on the state file, and takes the user's opening message from the relay that started the thread as the row name. A title Claude Desktop generates later replaces it, and a title already resolved is never swapped back for the opening message. Until the hook has seen the relay the row reads `Project thread`, which also covers state files where an older hook stored the placeholder. The thread's own title is never written to the Mac, so it cannot be shown; ordinary Remote Control sessions are unaffected, and threads that run in the cloud never reach this Mac's hooks

## v1.21.0

- Sessions started from another session in Claude Desktop (side sessions and task cards) are now shown indented with `└` directly under the session that started them, in the same project group. The Desktop store file's `spawnedFrom.sessionId` is read on the cached store walk the app already does for session names, resolved to the parent's tracked session id, and persisted as `parentSessionId` on the state file (the hook keeps unknown fields, so it is unchanged). A sub-session's own subagent and background task rows are indented along with it; nested sub-sessions are indented up to three levels, and a parent cycle is broken at one of its sessions, which shows as a top-level row, so nothing is dropped. When the parent is not on the panel (ended, cleared, or not tracked by the hooks), the sub-session shows as a top-level row as before. The launch sweep also covers Desktop sessions whose parent is still unresolved, so existing sub-sessions nest right after updating, and `persist()`'s verify-and-retry now covers `parentSessionId` too, in case a concurrent hook read-modify-write drops it

## v1.20.1

- The group heading no longer switches to a subdirectory name when a session `cd`s into one (e.g. `templates` instead of `beacon`). Hook events carry the current `cwd`, which follows `cd` in Bash, so the hook now names the project from the session's launch directory: the transcript lives under `projects/<launch dir with non-alphanumerics as "-">/`, and the ancestor of `cwd` whose encoding matches that folder is taken as the launch dir. When nothing matches (a `cd` outside the launch dir, or a long folder name Claude Code shortened), the name comes from `cwd` as before. The stored `cwd` itself is unchanged, so PR fetching and the jump target behave as they did

## v1.20.0

- Prompts scheduled with `CronCreate` now show up as background task rows under their session, the way background commands, `Monitor` watches and agents already did. The hook creates the row on `PreToolUse`, takes the job id (needed to match a later `CronDelete`) from the `PostToolUse` response, and computes the next fire time from the cron expression in local time. A firing arrives as an ordinary user turn with no notification of its own, so rows are reconciled by time instead: a one-shot job's row disappears once it has fired, and a recurring job's row advances to its next matching time within the 7-day lifetime. The threshold is the early side on a new turn (the firing is itself a new turn) and the late side on every other event, so a job delayed by a busy REPL keeps its row. Rows without a job id (denied or dismissed calls) are dropped at turn boundaries, and session-scoped rows are dropped on `resume`/`startup` where the process changes (`compact` keeps them, since the process is the same). The panel draws these rows with a static glyph (◷ one-shot / ↻ recurring) and a countdown to the fire time; `fireAt` and `recurring` are additional optional fields, so state files written by an older hook still load
- Fixed the memory growth over long uptimes (a five-day process had reached a 2.4GB peak footprint). The Claude Desktop session store walk parsed every `local_*.json` (~1350 files, ~244MB) inside one dispatch block, whose autorelease pool only drains when the block returns, so more than 1GB of parsed trees were alive at once per walk — at launch, on every FSEvents change to a tracked session's store file, and every 2s while a fresh session had no title. Each file is now parsed inside its own `autoreleasepool`, and parse results are cached per path by (mtime, size) so later walks re-parse only changed files: the launch footprint drops from 1.1GB to 25MB, and a repeat walk adds 0.2s of CPU with no footprint change. The 0.1s tick also stopped rewriting labels with the value they already showed, since `NSTextField.stringValue`/`textColor` re-measure the text on every set

## v1.19.0

- A PR chip closed in Claude Desktop now clears the panel's PR icon too. The dismissal is written as `dismissed: true` on the matching `prs[]` entry of the session store the app already walks for session names, so it is picked up on that same walk, persisted as `prDismissed` on the state file, and the row falls back to the plain idle dot. Entries are keyed by URL rather than PR number, since a session can move between repos and the URL is what both the store entry and `gh`'s output always carry. The store stays the source of truth, so a chip restored on the Desktop side brings the icon back. Titles and dismissals resolve independently from the newest file carrying each, so a store file holding only one of them can no longer blank the other; the walks run on a single serial queue because the launch sweep, FSEvents, the untitled-session poll and the menu could otherwise overlap; the launch sweep is scoped to sessions with a recorded PR or a missing name so an idle launch walks no store at all; and a dismissed PR is no longer re-fetched from `gh`

## v1.18.3

- A `Monitor` watch killed by its own timeout left its row on the panel until the session ended. A watch that exits on its own sends the same completion notification as any background command, so the reap clears it; a timed-out one sends a notification naming only the monitor's task id, and matching on that id is what the reap deliberately avoids — per-event progress notifications carry it too, so it would drop a live watch. The hook now records the watch's deadline and sweeps expired rows on every event, which also survives the timeout notification scrolling past the transcript tail before the next hook runs. The deadline is set again when the watch actually arms, so a call left at a permission prompt for longer than its own timeout is not swept the moment it is approved — and if the sweep already took the row while the prompt was open, the response that proves the watch is live puts it back. Every uncertain case rounds the deadline up rather than down — a row swept while its watch is live hides the running work the panel exists to show — so persistent watches get no deadline at all, and rows with none recorded (written before this field existed, or left by a denied persistent call that never reached `PostToolUse`) are bounded by the longest timeout the tool documents so a watch already stuck on the panel clears too

## v1.18.2

- A permission prompt answered by typing a message instead of approving left the interrupted call's entry behind in the hook's pending-call table. That call never runs and never reaches `PostToolUse`, so the stale id sat there until the turn ended and made every later prompt for the same tool look ambiguous — those fell back to matching by tool name, which no `PostToolUse` can close, so the work resuming after the next approval kept counting from the old start instead of zero. The entry is now dropped as the prompt closes the wait
- Conflicting PRs use the plain pull-request icon in orange rather than the forked-branch glyph. The fork shape read as a different kind of object at row size; the color alone carries the "needs a manual merge" signal against the green/gray/purple/red of the other PR states

## v1.18.1

- The wait clock added in v1.18.0 only half worked for command permission prompts. `PermissionRequest` carries no `tool_use_id` — Claude Code hands it to the hook runner but leaves it out of the payload — so the wait was keyed by tool name alone and no `PostToolUse` could ever match it: the work that resumed after an approval kept counting from the turn start instead of zero, and a second prompt for the same tool inherited the first one's clock. The id is now taken from the `PreToolUse` that ran moments earlier as part of the same permission decision, and only when exactly one call of that tool is in flight — several at once give no way to tell which one the prompt belongs to, so those still fall back to the tool name rather than risk the wrong call's `PostToolUse` rewinding the clock. A denied call never reaches `PostToolUse`, so its entry is dropped when the next permission prompt arrives; left in, one denial made every later prompt for that tool ambiguous for the rest of the turn

## v1.18.0

- Permission-waiting rows now count the wait itself instead of the whole turn — the row shows how long the prompt has been open, and the work that follows an answered prompt starts again from zero. The wait is tracked explicitly with a `waitStartedAt` timestamp rather than derived from the status, because a subagent's tool events arrive under the parent's `session_id` and would otherwise rewind the timer the user is watching. Only the approved tool's own `PostToolUse` (matched on the real `tool_use_id`), a prompt that answers the wait, or the end of the turn closes it. State files written by an older hook have no `waitStartedAt`, and those rows fall back to the turn clock as before
- Re-recorded the README demo GIF with the new wait clock — the demo's permission cycle now restarts the timer at both edges of the prompt
- Removed the download-button image from the README; first install now points at either the Homebrew one-liner or the plain zip download

## v1.17.1

- Rows now switch to the waiting look while a command's permission prompt is open in the Claude Desktop app. The wait was only picked up from the `Notification` event, which the desktop app does not fire for permission prompts (CLI only), so the row stayed on the orange "Running command" spark. The hook now handles the `PermissionRequest` event as well, and `install.js` registers it — the installer runs on every app launch, so existing users get the registration from the app update alone (a Claude Code session restart is needed for `settings.json` to take effect). The hook writes nothing to stdout, so the prompt itself is untouched

## v1.17.0

- Open PRs that GitHub reports as `CONFLICTING` now show an orange forked-branch icon (a branch that never rejoined) instead of the green open — or gray draft — PR icon, with a `PR #n · conflict` tooltip. Merged, closed, and undetermined states keep their previous look, and the hook falls back to the old field set when an older `gh` rejects the new `mergeable` field
- Permission-waiting rows now show the elapsed time in white instead of the word `Waiting`; the yellow hand icon and pulsing highlight still signal the wait, and the icon gained a `Waiting for permission` tooltip. The right label stays empty when the "hide time" display option is on
- Background task rows no longer disappear when a session is resumed or compacted — `SessionStart` used to clear all agent/task rows unconditionally, so long-running background work stayed invisible for the rest of the session. Rows are now reaped from the transcript instead, and only `/clear` wipes them outright

## v1.16.1

- Background task rows (background Bash commands, `Monitor` watches, background agents) now survive turn boundaries — the work outlives the turn that launched it, but the panel used to clear every row at Stop and at the next prompt, so still-running tasks vanished. Rows that can still be reaped from the transcript are kept and only untrustworthy strays are swept; turn boundaries also scan a wider 4MB transcript window as a last chance to catch a completion notification
- Recovered rows for background Bash commands whose `PreToolUse` record was lost, dropped rows for background requests that finished synchronously, and removed rows on `TaskStop`/`KillShell` (an explicit stop produces no completion notification, so monitors and background agents now record their task/agent id for kill matching)

## v1.16.0

- New "Display" submenu in the right-click menu lets you toggle four row elements individually (all shown by default, persisted across restarts): the permission-mode text, the plan-approved check, the elapsed time (rows fall back to the status word like "Thinking…" or the tool name when hidden), and background-task child rows (subagent and background-command rows; the panel height shrinks accordingly)
- Agents resumed in the background via `SendMessage` (e.g. asking a finished review agent to re-review) now appear as running agent rows under their session — previously this path bypassed the existing detection and the resumed agent never showed on the panel
- Re-recorded the README demo GIF with the latest UI, now including the permission-mode badges (PLAN / ACCEPT / AUTO)

## v1.15.0

- The permission-mode badge is now rendered as plain colored text instead of a pill with a tinted background, removing the custom padded-label class for a lighter look that matches the rest of the row

## v1.14.0

- The permission-mode badge moved from the left of the session title into the row's right-side cluster (between the plan-approved check and the elapsed time). Session titles now start at the same left edge on every row regardless of badge width; the badge hides while hovering a row so it never overlaps the jump button

## v1.13.0

- The permission-mode badge now sits to the left of the session title ([icon][mode badge][title]) instead of next to the elapsed time on the right, so the mode is visible at a glance next to the session name. The badge also stays visible while hovering a row (the hover jump button now only replaces the time/status and plan badge)

## v1.12.0

- The plan-approved check icon now stays on the session row after the turn ends — previously it disappeared as soon as the turn finished, so a quick approval was easy to miss. The badge is cleared only when a new plan cycle starts (the session's permission mode transitions back to `plan`), surviving turn ends and session restarts

## v1.11.1

- Session renames made in claude-desktop-switcher (CSW) environments now update on the panel in real time: the app resolves each CSW profile's Desktop session store (via `profile.toml`'s `desktop_user_data_dir`, falling back to the sibling `desktop-data` directory) in addition to the default store, watches all of them with FSEvents, and re-checks the store set every minute to pick up profiles added after launch — previously renames in isolated environments only appeared at the next hook turn boundary

## v1.11.0

- Plan approval is now visible on the panel: when the user approves a plan in plan mode (`ExitPlanMode` succeeds), a green check icon appears next to the mode badge until the turn ends (tooltip "Plan approved"). Approval-pending display is unchanged (PLAN badge + yellow Waiting), and old hooks / old app versions interoperate cleanly with the new field
- Fixed the mode badge text sitting flush with the badge top: the label now draws vertically centered, so the padding above and below the text is even

## v1.10.0

- Sessions running in claude-desktop-switcher (CSW) environments isolated via `CLAUDE_CONFIG_DIR` now show up on the panel: install.js/uninstall.js register hooks into each CSW profile's `cli-data/settings.json` and `$CLAUDE_CONFIG_DIR/settings.json` as well (idempotent, existing hooks preserved with backups created on change, broken environments skipped with a warning), and the app re-runs the installer when a new profile appears (one stat on `profiles/` every 60 seconds)
- Session rows now show a small permission-mode badge next to the elapsed time: PLAN (blue) / ACCEPT (green) / AUTO (yellow) / NO ASK (orange) / BYPASS (red). The `default` mode and state files from older hooks show no badge, so only deviating modes stand out
- Session renames made in a CSW environment's Claude Desktop are now picked up: the hook resolves the environment's own Desktop store from `profile.toml`'s `desktop_user_data_dir` (falling back to the sibling `desktop-data` directory) and scans it alongside the default store
- Removed the `$ ` prefix from background shell command rows and re-recorded the README demo GIF

## v1.9.1

- Background tasks started by the `Monitor` tool (CI watches, agent-completion waits) now show up as child rows under their session — previously these were the "sometimes a background task is missing" cases. Monitor rows show a label only (description, watch condition, or program name) with no `$` prefix, and raw commands stay out of the session JSON as before
- A foreground Bash command promoted to the background mid-run (e.g. via Ctrl-B) now gets its background row too
- Monitor rows are matched by `tool_use_id`, so intermediate task notifications no longer clear them early — they disappear on the completion notification

## v1.9.0

- Bash commands run with `run_in_background: true` now get their own indented row under the session, next to the subagent rows — marked with a `$` prefix and ticking their own elapsed time (previously a background dev server or long test run was invisible). Rows without a tool description show only the program name so raw commands (where inline secrets live) never land in the session JSON or on the always-on-top panel
- Background work completion is now detected by scanning the transcript tail for the harness's `<task-notification>` blocks; as a side effect, background agent rows disappear as soon as the agent finishes instead of lingering until the end of the turn
- Re-recorded the README demo GIF to include the background command row
- Fixed the pr-screenshots upload steps in the docs so adding a new screenshot preserves the existing ones

## v1.8.1

- Fixed the panel sitting behind other windows: the window level is now assigned after `isFloatingPanel` (which was silently resetting it to `.floating`), and the front order is re-asserted on space changes so entering another app's full-screen space no longer drops the panel behind it
- A panel position saved on a disconnected external display is now clamped back into the visible area, both at launch and whenever the screen layout changes
- Running subagent rows no longer disappear: a `PostToolUse` that matches no tracked entry leaves the list untouched instead of dropping the oldest one (previously it dropped the oldest running agent, and an entry with no description could be matched by any unrelated event), background agents (the default) are no longer removed the moment their tool call returns, and a steering message sent mid-turn keeps the running rows and elapsed time
- Agents started with `run_in_background: true` now get a row as well — they were skipped entirely before. Since hooks receive no completion signal for them, those rows stay until the turn ends
- Title write-back now merges into the raw session JSON instead of re-encoding it, so fields the app does not model are preserved

## v1.8.0

- Hovering a session row now shows a jump button that focuses the session's host app (Claude Desktop via `claude://resume` without a reload, Terminal.app/iTerm2 via AppleScript down to the exact tab, VS Code-family and other GUI hosts via window activation)
- Sessions waiting for input now show a hand icon instead of the yellow dot (falls back to the dot if the bundled Font Awesome font is unavailable)
- PR status now reflects within seconds after `gh pr` / GitHub MCP operations via an immediate post-tool fetch, and idle rows with an open PR refresh every 15 seconds (backing off to 60 seconds after 30 minutes of inactivity)

## v1.7.0

- Session renames made in Claude Desktop are now detected via an FSEvents watch on the Desktop store, so the panel picks up new titles without waiting for the next hook event
- Equalized horizontal padding in the social preview image
- Added a release skill codifying the end-to-end release flow

## v1.6.0

- Panel now draws a hairline border and a reliable drop shadow
- Edge resize cursors now show up over the panel borders, and the actual resize zones match the cursor zones
- Fixed the stale Release build badge in the README
- Re-recorded the README demo GIF (smaller file) and added a record-demo-gif skill to regenerate it

## v1.5.4

- Replace release-drafter with GitHub's auto-generated release notes (categorized by PR label via `.github/release.yml`), removing the standing notes draft that could be hand-published into a broken immutable release

## v1.5.3

- Regenerate the social preview image with the new Retina demo frame and the icon wordmark as its title
- Proper release of the accidentally hand-published v1.5.3 notes draft, which went out asset-less on the drafter's placeholder tag (now deleted); publishing releases must always go through a `v*` tag push

## v1.5.2

- Re-release of v1.5.1: pushing the tag auto-published release-drafter's draft (which named the same tag) before the workflow could attach assets, leaving an immutable asset-less release
- The drafter's placeholder tag name no longer matches real release tags, so tag pushes can't publish the notes draft

## v1.5.1

Published without release assets — superseded by v1.5.2.

- Re-release of v1.5.0, which was published without its zip/sha256 assets (GitHub immutable releases reject asset uploads after publishing, which broke the publish-triggered release workflow)
- Release workflow now runs on tag push and publishes via draft → attach assets → publish, compatible with immutable releases

## v1.5.0

Published without release assets — superseded by v1.5.1.

- Auto-updater now pins the update's code signature to the Developer ID Team ID, and a SECURITY.md was added
- CHANGELOG catch-up, README badges, and a social preview image

## v1.4.0

- Homebrew support: `brew install --cask hatoya/tap/ccglance` — the tap cask is updated automatically on every release
- New sessions show a placeholder label until their title resolves, instead of a temporary random name
- Removed non-functional keyboard shortcut hints from the right-click menu
- Documentation updated for Developer ID signed and notarized releases

## v1.3.0

- Releases are now Developer ID signed and notarized, so Gatekeeper opens them without warnings
- Updates install automatically when a newer release is found
- PR status is polled every 60 seconds while sessions are idle
- Fixed subagent status not being reflected in the panel
- Refreshed README demo GIF with subagent rows and the PR badge
- Fixed a release workflow condition that prevented signing secrets from being detected

## v1.2.0

- Show awaiting-input status while Claude is waiting on a question or plan approval
- Show running subagent status in the panel
- Show PR status on the idle row icon
- The yellow attention dot is no longer shown while a session is awaiting confirmation
- Fixed the polling interval documented in the README to match the implementation (0.5s)
- Added release-drafter for automated draft release notes

## v1.1.1

- Release assets (`ccglance.zip` + `.sha256`) are now built and attached automatically by GitHub Actions when a release is published
- Higher-quality demo GIF and a larger download button in the README
- Added "Built with Claude / not affiliated" section to the README

## v1.1.0

- Release zip is now unversioned (`ccglance.zip`), so the stable link `releases/latest/download/ccglance.zip` always points to the latest version
- Right-click menu: version / update block moved to the top
- README rewritten in English, with a demo GIF, a one-click download button, and manual-update instructions
- Added CHANGELOG

## v1.0.0

Initial release.
