# Glossary

**Project**: a named body of work holding folders from any host; a folder belongs to at most one. Its sessions are the sessions of its folders. When its name matches a Board project, it is that Board project.
**Session**: a Tern session; Roost lists every one, grouped by project, then folder.
**Folder**: a directory Roost shows because it belongs to a project or a live session is working in it; a remote one is named `host:path`. A folder outside every project shows only while it has a live session.
**Idle folder**: a project folder with no live session.
**Remove (a folder)**: take a folder out of Roost: out of its project, its idle sessions settled; working or waiting sessions keep running and keep it shown until they end. Never touches the disk.
**Host**: a machine Tern is connected to; this Mac is the local host.
**Settled**: a session you set aside or that closed, kept so it can be restored.
**Board**: the VinhLam Board, the only queue of agent work.
**Goal**: a request you post to a Board project; the Board calls it an epic.
**Task**: one unit of Board work for a worker or a reviewer.
**Lead**: the Board's coordinator agent; it splits a goal into tasks and asks you decisions.
**Decision**: a question the lead puts to you; it waits until you answer.
**Lane**: the model a task runs on (sonnet, luna, opus, sol, …).
