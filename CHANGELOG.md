# Changelog

## Unreleased

- Project `+` (and right-click › *New session in…*) now lists *Choose folder in Finder…*: start a session in any folder, which then joins the project. The list shows even for a one-folder project.
- Tern 0.9.60 made long folder paths wrap, so a folder row could grow hundreds of pixels tall. Labels are one line again (Tern's own `wrap = "none"`), with the parent path truncated first.

## 0.5.1

- After a Tern update the panel came back as a blank "Canvas" pane beside (or instead of) Roost. Roost now closes that orphaned pane and redraws its panel in place (kv `panel-pane` remembers which pane was Roost's).
- Next / previous session moved to `⌥⇧J` / `⌥⇧K`: Tern 0.9.58 claims `⌥K` for itself, which silently dropped *Previous session*.

## 0.5.0

- One way to take a folder out: right-click › *Remove from Roost* on every folder (remote too). It leaves its project and its idle sessions are settled after one confirm; working, waiting and locked sessions keep running and keep the folder shown until they end. Replaces *Unpin folder* and *Remove from project*; *Remove worktree* is now *Delete worktree…*.
- Pins are gone: projects are the only way to keep a folder on screen. Pinned folders move into a project named "Pinned" once, on first load. The header's *Add folder* asks which project.
- Project headers show a status dot for their busiest session (waiting, working, all idle) and an `N working` count; the project holding your current session gets an accent bar. A project with no live session fades, folds itself and sinks below live ones. Idle folders inside a project fold into one *N idle folders* line. Folders outside every project sit in their own *No project* section, and Settled sits under a divider.
- Settled keeps the newest 50 records from the last 30 days (was 200, no age limit).
- Projects: a named group of folders from any host (several repositories, a drive folder, the matching folder on another machine). Right-click a folder › *Add to project…*; palette *Roost: New project* (a new project joins the end of the list). A folder is in at most one project; sessions follow their folder, and the deepest folder added wins, on remote hosts too.
- Projects sit above loose folders and stay listed when empty (idle folders dimmed). Header: live sessions, agents waiting, and, when a Board project has the same name, its open or need-you count (click: Mission control filtered to it). Right-click: *New session in…* (this Mac's folders), *Rename project*, *Move*, *Delete project* (ungroups only). Settled rows show their project.
- Projects are shared between machines: stored in `~/.roost/projects.json` (machine-neutral `Machine:path` folders), traded every 60 s with each connected host reachable by `ssh <host name>`; the newer file wins. The kv `projects` key from the first build moves into the file once.
- Roost runs on Windows: `C:\` folders count as local, Git's `C:/` paths are normalized, folder picker via PowerShell, *Reveal* opens Explorer, computer name from `COMPUTERNAME`.
- Fixed sessions jumping into the wrong folder (often `/tmp`) and piling up there: Tern reports the running program's directory, and agents such as omp `cd` the whole process. A session now keeps the folder it was first seen in and moves only when its shell is at the prompt in another folder (kv `homes`).
- Restoring a settled omp session reopens its conversation (`omp --restore` on its saved transcript, found by the session's agent title, else its name) instead of a blank omp.
- Click a settled session to read its conversation beside the panel without restoring it (also right-click › View). Needs `jq`.
- Both work for omp sessions on remote hosts too (macOS, Linux, Windows): Roost reaches the host with this Mac's `ssh <host name>`, so that name needs a working key-based `Host` entry in `~/.ssh/config`.

## 0.4.0

- Mission control: a tab over the VinhLam Board (`vb`), toggled by the header icon (lit while open), palette *Roost: Show or hide Mission control* or the ✕ in the tab.
- It is a Kanban board: Needs you, Todo, Working, Waiting, Done (latest finished tasks from each project's recent build threads). Board states are coloured pills (red Failed/Blocked, yellow Waiting/In progress/Todo, green Ready/Done), kind of work in cyan.
- Project chips (busiest first, open and need-you counts) filter it to one project; *All* tags each card with its project. The header shows the last refresh time; it refreshes every 30 s.
- Click a card for its panel: the whole thread and Reply, A/B answers, Unblock, Reopen, Cancel (with a reason), As note. *New goal* posts to `<project>/build` for the lead to plan.

- Keys: `⌥J` / `⌥K` step to the next / previous session in panel order (wrapping), `⌥⇧1`–`⌥⇧9` jump to session 1–9.
- A session whose agent waits for you sits at the top of its folder.
- macOS alert when an agent finishes, fails or needs your input, only while Tern is in the background.

- *New session* asks which host first when more than one is connected, then lists that host's folders plus *Type a path…* (and *Choose folder…* on this Mac), switches to the host and opens the session there.
- Remote folders get `+`, ✦, *New session here* and *New omp session here*, opening on their own host.
- Folder actions on this Mac work while a remote host is shown: Roost switches back first.

## 0.3.1

- Remote folders are keyed by host (`vinhlam-pc:C:\…`), so the same path on two machines no longer merges into one folder.
- Auto-naming covers sessions on every host. A host that refuses a rename is left alone instead of retried every tick.
- *Restore* of a settled remote session switches to its host and reopens it there (same folder, name and harness).

## 0.3.0

- Sessions from every connected host (`tern remote`) show in the panel, not only this Mac's. With more than one host, each row names its host; click a remote row to switch to it. Remote folders (Windows paths included) group like local ones and offer only *Move*. The panel, shortcut and Find session now work while you view a remote host instead of saying "Local host required".

## 0.2.9

- Reorder folders and sessions: right-click › Move picks one up (dashed outline, a hint at the top), then click the folder or session whose place it should take. Tern panels deliver clicks, not drags, so this stands in for drag and drop. Sessions move within their own folder; worktrees keep name order. New folders and sessions show above the ones you placed.

## 0.2.8

- Fix: Tern's "timer exceeded 50 ms" toast. Each pass read every tab, pane and agent once per session, and built the whole model twice (tick and draw). Now one read serves all sessions, and only the draw builds the model: tick ~30 ms → ~3 ms, draw ~13 ms → ~8 ms.

## 0.2.7

- Fix: sessions stopped regrouping and auto-naming after Tern paused Roost's timer once for running over its 50 ms budget. The next tick is now scheduled before the work, so a pause no longer stops the loop.

## 0.2.6

- Narrow panels: folder names end in `…` instead of spilling off the left edge, and the folder path, then the harness icon give way to session names. Folder buttons and Settled's `↶` take no room until hovered (the right-click menu still has them). Session rows drop the folder badge their folder header already shows.
- Git no longer takes a line under each repository folder: its marks sit in the folder header (`●` uncommitted, `↑2`, `#12`), the branch shows only when it is not `main`/`master`, and the header tooltip lists it all.

## 0.2.5

### Added

- Sessions still named after their folder take their agent's title (omp's `OMNI: Evaluate repos`, Claude Code's task title), icon stripped, and follow it as it changes. A name you give a session yourself is kept.

### Changed

- *Settled* sits at the bottom of the panel (the canvas dock) instead of after the folder list. When open it shows the newest 8, then "+N older".

## 0.2.0

Renamed from Sessions to **Roost** (plugin id `roost`, canvas title "Roost") so it is never confused with Tern's own Sessions. Existing pinned folders and settings move by copying `plugin-data/session-folders` to `plugin-data/roost`.

### Added

- Two-letter coloured folder badges on headers and rows.
- A harness icon per session (omp, Claude Code, Codex, Pi, Hermes, Gemini, OpenCode, Aider, shell) with a tooltip listing folder, host, harness and model.
- Time since last activity on rows and folder headers; sessions sort by it.
- Git, never required: branch, uncommitted marker, ahead/behind and (with `gh`) the pull request on a repository's header; linked worktrees as sub-groups; *New worktree session* and *Remove worktree* in the folder menu.
- A collapsible *Settled* section with Settle, Restore (`↶`) and Forget.
- Header and folder actions are icon-only buttons with tooltips.

### Changed

- Palette commands: *Show or hide Roost*, *Roost: Find session*, *Roost: New session in folder*, *Roost: Rename current session*.
- Paths are held in their `/tmp` form, so `/private/tmp/...` and `/tmp/...` land in one folder.

## 0.1.0

Folder-grouped session panel forked from Overseer: pinned folders, collapsible groups, status dots, Find / New / Add folder, row menu (Rename, New tab, Lock, Close).
