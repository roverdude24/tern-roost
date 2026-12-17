# Roost

**All your Tern sessions in one panel, and all your agents' work on one board.**

You have agents running in a dozen sessions, across several projects, maybe on two machines. Roost gives you two views that keep it under control:

- **The Roost panel** sits on the left and lists every session, grouped by folder. One look tells you which agent is working, which one is waiting for you, and which session you last touched.
- **Mission control** is a Kanban board of your agents' tasks. It shows what needs your answer, what's queued, running and done. Click any card to read the thread and answer it without leaving Tern.

![Roost panel: projects with live status dots, the No project section and Settled](docs/panel-0.5.0.png)

## Install in one line

```sh
/Applications/Tern.app/Contents/MacOS/tern plugin install github.com/roverdude24/tern-roost
```

Then press **`⌘⌥⇧L`** to show the panel.

You need [Tern](https://docs.stencil.so/tern/) on macOS. That's it: no git, no repository, no setup. Mission control also needs a task board (see [Mission control](#mission-control)).

## The Roost panel

### See every session at a glance

Sessions are grouped by the folder they run in, so each project's work sits together. A session stays in its folder while an agent runs, even if the agent wanders into `/tmp`; it moves only when you `cd` at the shell prompt. Each row tells you:

- **What it's doing:** a pulsing green dot while an agent works, blue when it's waiting for you, grey when idle.
- **Which agent runs it:** omp, Claude Code, Codex, Pi, Hermes, Gemini, OpenCode or Aider, shown as an icon.
- **When you last used it:** `now`, `12m`, `4h`, `2d`.

Sessions waiting for you rise to the top of their folder. If Tern is in the background, macOS sends an alert when an agent finishes, fails or needs you.

### Names that write themselves

A new session takes the title its agent gives itself. Start omp on a task and the session becomes `OMNI: Evaluate repos`, in the panel and in Tern's tab bar. Rename it yourself and Roost leaves your name alone.

### Jump around fast

- **`⌥⇧J` / `⌥⇧K`:** next or previous session.
- **`⌥⇧1`–`⌥⇧9`:** jump straight to a session.
- **Find session** in the header searches every session by name.
- Hover a folder for one-click **new session**, **new omp session** and **Finder**.

### Your order, your way

Projects keep the folders you use most on screen; any other folder shows only while a session runs in it, in a **No project** section below the projects. A new project joins the end of the list. To reorder, right-click a folder, session or project, choose **Move**, then click where it should go.

Done with a folder? Right-click it › **Remove from Roost**. It leaves its project and its idle sessions are settled (Roost asks first); a session where an agent is working or waiting, or a locked one, keeps running and keeps the folder shown until it ends. Nothing on disk changes.

### Projects: one body of work, many folders and machines

A project groups folders that belong together: several repositories, a drive folder and its matching folder on another computer. Right-click any folder, on any host, and choose **Add to project…** (or **New project…** from there). Its sessions follow it, including sessions in subfolders: the deepest folder you added wins, so `~/Developer` can be one project while `~/Developer/my-app` belongs to another.

Each project header has a dot for its busiest session: blue when an agent waits for you, pulsing green while one works, a hollow ring when its sessions are all idle. It also counts live sessions, agents working and agents waiting. The project holding the session you're in has an accent bar. A project with no live session fades, folds itself and sinks below the live ones (click it to look inside); live projects keep the order you gave them. Inside a project, folders with no live session fold into one **N idle folders** line. If the project has the same name as a VinhLam Board project, its header also shows that project's open work; click it to open Mission control filtered to it. Hover the header for `+`: a new session in one of its folders on this machine, or *Choose folder in Finder…* to open one in any folder (that folder joins the project). Right-click it to rename, move or delete it; deleting only ungroups its folders.

Projects are shared between your machines. Roost keeps them in `~/.roost/projects.json` and, once a minute, trades that file with every connected host it can reach with `ssh <host name>` (key-based, no password prompt): the newer file wins. Folders keep the machine they belong to, so a folder on your PC shows as `vinhlam-pc:C:\…` on the Mac and as plain `C:\…` on the PC.

### Git, when you want it

When a folder is a git repository, Roost adds a few small marks: the branch, an amber `●` for uncommitted changes, `↑`/`↓` for commits to push or pull, and the PR number (if `gh` is installed). Worktrees appear under their repository; create one from the right-click menu, or **Delete worktree…** (keeps its branch). Folders that aren't repositories work the same as always.

### Works across machines

Connected to another computer with `tern remote`? Its sessions show up in the same panel, each labelled with its host. Click a remote session to switch to it, or start a new session on any host.

### Settled: a shelf, not a trash can

Done with a session? **Settle** it. It closes, and Roost remembers its folder, name and agent. Click **↶** later to bring it back; an omp session comes back with its conversation. Click the row itself to read that conversation without restoring it. This works for other machines too, as long as `ssh <host name>` reaches them from your Mac without a password. Sessions that end on their own land here too. Settled keeps the newest 50 from the last 30 days.

## Mission control

![Mission control: every project's tasks on one board](docs/mission-control-0.5.0.png)

Your agents post tasks to a board ([Vercel Board](https://vercel.com), the `vb` CLI). Mission control turns that board into a Kanban inside Tern. Open it with the list icon in the Roost header.

### What needs you comes first

| Column | What's in it |
| --- | --- |
| 🔴 **Needs you** | decisions waiting for your answer, blocked and failed tasks |
| 🟡 **Todo** | ready to be picked up |
| 🟡 **Working** | an agent is on it |
| 🟡 **Waiting** | waiting on another task |
| 🟢 **Done** | the latest finished work |

Each card has a coloured status pill, so you can scan the whole board in seconds.

### One project or all of them

Chips above the board list your projects, the busiest first, each with its count of open tasks and tasks that need you. Click **All** to see everything at once, with every card tagged by project. Click one project to focus on it. The board scales from one project to dozens.

### Answer without switching apps

![Mission control: answering a decision from the side panel](docs/mission-panel-0.5.0.png)

Click a card and a panel opens beside the board with the full conversation. From there you can:

- **Reply**, or answer a decision with one click (**A** / **B**)
- **Unblock** a stuck task, or **Reopen** a failed one
- **Cancel** a task (Roost asks for a reason first)
- Open the thread as a note

**New goal** sends a goal to a project. Your lead agent breaks it into tasks, and they appear on the board.

The board refreshes every 30 seconds by itself, and the header shows when it last did.

*Screenshots use made-up projects and tasks.*

### Setup

Mission control needs Node.js and a Board checkout at `~/Developer/vinhlam-board` with `npm install` done, linked to your board. If your checkout lives somewhere else, Mission control asks you to choose the folder. Each project is a `<name>/build` channel on the board; decisions go in `<name>/decisions`.

## Cheat sheet

| Where | What you can do |
| --- | --- |
| Keys | `⌘⌥⇧L` show or hide the panel, `⌥⇧J` / `⌥⇧K` next / previous session, `⌥⇧1`–`⌥⇧9` session 1–9 |
| Header | Mission control, Find session, New session, Add folder to a project, Refresh |
| Folder (hover) | `+` new session, ✦ new omp session, Finder |
| Folder (right-click) | New session, New omp session, Reveal in Finder, Move, New worktree session, Delete worktree…, Add to project…, Remove from Roost |
| Project (right-click) | New session in…, Rename project, Move, Delete project |
| Session (right-click) | Rename, Move, New tab here, Lock or Unlock, Settle, Close |
| Settled (right-click) | View, Restore, Forget |
| Palette | type *Roost* for show or hide, Find, New session in folder, New project, Rename, Mission control, Next / Previous, Session 1–9 |

## Good to know

- **Overseer:** Roost installs next to [Overseer](https://github.com/mmnavarr/overseer), but the two panels share one left column, so show one at a time.
- **Run from source:** clone the repo and run `tern plugin link "$PWD"`. Roost reloads whenever you save a file.
- **Your data stays local:** order, panel width, activity times and Settled are kept in Tern's plugin store; projects in `~/.roost/projects.json`, copied only to your own hosts over ssh.
- **Windows:** Roost runs in Tern on Windows too (folder picker, Explorer for *Reveal*, `C:\` paths). Mission control needs the VinhLam Board checked out on that machine.
- **Credits:** forked from [mmnavarr/overseer](https://github.com/mmnavarr/overseer) (MIT, see `LICENSE`). The panel mechanics come from Overseer; folders, hosts, Settled and Mission control are new.
