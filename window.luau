--!nonstrict
local Folders = require("./folders")
local Git = require("./git")
local Harness = require("./harness")
local Badge = require("./badge")
local view = require("./view")
local Mission = require("./mission")
local Transcript = require("./transcript")
local Platform = require("./platform")
local Sync = require("./sync")

local rendered = {}
local problem
-- Whether ↻ is spinning for an explicit refresh.
local spinning = false
local picking = false
local redraw_later
-- The pane showing the panel; its own activity says nothing about a session.
local slotPane = nil
-- The folder or session picked up with "Move": {folder = path} or {session = id}.
-- Canvases deliver clicks only (no drag events), so the next click places it.
local moving = nil

local function records(key)
	local value = tern.kv.get(key)
	if value == nil then return {} end
	assert(type(value) == "table", "Roost storage is invalid: " .. key)
	return value
end

-- This Mac's host id; sessions:create and the folder picker only reach this host.
local function localHostId(cx)
	for _, host in cx.hosts:list() do
		if host.kind == "local" then return host.id end
	end
	return nil
end

local function requireLocal(cx)
	if cx.hosts:current().kind == "local" then return true end
	cx:toast("error", "Local host required", "Switch to the local host.")
	return false
end

-- Keep variable labels short without cutting a UTF-8 character.
local function notificationLabel(label)
	if utf8.len(label) <= 32 then return label end
	return label:sub(1, utf8.offset(label, 32) - 1) .. "…"
end

local function report(cx, text, title)
	problem = tostring(text)
	tern.log.warn(problem)
	local description = if #problem <= 40 and not problem:find("[\r\n]")
		then problem else "See Tern’s log for details."
	cx:toast("error", title or "Action failed", description)
end

local function sessionsById(cx)
	local result = {}
	for _, session in cx.sessions:list() do result[tostring(session.id)] = session end
	return result
end

-- ── Activity ────────────────────────────────────────────────────────────
-- Tern gives no timestamps, so the time of each session's last activity is
-- tracked here: events stamp it in memory, and the tick saves it to kv.
local lastActive = {}
do
	for key, at in records("activity") do
		if type(at) == "number" then lastActive[key] = at end
	end
end
local activityDirty, activitySavedAt = false, 0
local seedDone, seeding = false, false

local function touchSession(sessionId)
	lastActive[tostring(sessionId)] = os.time()
	activityDirty = true
end

local function touchPane(cx, pane)
	local tab = pane and pane ~= slotPane and cx.session:tab_of(pane)
	if not tab then return end
	for _, info in cx.session:tabs() do
		if info.id == tab then touchSession(info.session); return end
	end
end

-- Sessions older than this plugin have no stamp. `tern inspect` knows how long
-- each pane has been quiet, so start from that rather than from "now".
local function seedActivity(cx)
	if seeding or seedDone then return end
	local bin = Platform.ternBinary()
	if not bin then seedDone = true; return end
	seeding = true
	tern.process.run({ bin, "inspect", "--json" }, { timeout_ms = 15000 }, function(result, nextCx)
		seeding, seedDone = false, true
		if not nextCx or result.status ~= 0 then return end
		local ok, err = pcall(function()
			local data = tern.json.decode(result.stdout)
			local quiet = {}
			for _, pane in data.panes or {} do quiet[pane.pane] = pane.quiet_ms end
			local live, byName = sessionsById(nextCx), {}
			for _, session in live do byName[session.name] = session end
			local now = os.time()
			for _, inspected in data.sessions or {} do
				local best
				for _, tab in inspected.tabs or {} do
					for _, block in tab.blocks or {} do
						local ms = quiet[block.id]
						if type(ms) == "number" and (best == nil or ms < best) then best = ms end
					end
				end
				local session = live[tostring(inspected.id)] or byName[inspected.name]
				if session and best then
					local key = tostring(session.id)
					if lastActive[key] == nil then lastActive[key] = now - math.floor(best / 1000) end
					activityDirty = true
				end
			end
		end)
		if not ok then tern.log.warn("Roost activity seed failed: " .. tostring(err)) end
		redraw_later()
	end)
end

local function saveActivity(cx, liveIds)
	if not activityDirty or tern.now() - activitySavedAt < 20000 then return end
	activitySavedAt, activityDirty = tern.now(), false
	for key in lastActive do
		if not liveIds[key] then lastActive[key] = nil end
	end
	tern.kv.set("activity", lastActive)
end

-- ── Settled ─────────────────────────────────────────────────────────────
local SETTLED_CAP = 50
local SETTLED_DAYS = 30
-- The last known facts of each live session, so closing it from anywhere can
-- still shelve it. Session id (string) → record.
local known = {}
-- Sessions Settle is closing itself, so their session_ended doesn't shelve them twice.
local closing = {}
local settledSeq = 0

-- Settled keeps the newest SETTLED_CAP records from the last SETTLED_DAYS days.
local function settledList()
	local list, kept = records("settled"), {}
	local cutoff = os.time() - SETTLED_DAYS * 86400
	for _, record in list do
		if #kept < SETTLED_CAP and (record.settledAt or record.at or 0) >= cutoff then table.insert(kept, record) end
	end
	if #kept ~= #list then tern.kv.set("settled", kept) end
	return kept
end

local function shelve(info)
	local list = settledList()
	settledSeq += 1
	local record = table.clone(info)
	record.sid = tostring(os.time()) .. string.format("%03d", settledSeq % 1000)
	record.settledAt = os.time()
	table.insert(list, 1, record)
	while #list > SETTLED_CAP do table.remove(list) end
	tern.kv.set("settled", list)
end

-- ── Git ─────────────────────────────────────────────────────────────────
-- Optional: a folder that is a repository shows its branch and worktrees; any
-- other folder is untouched. path → info table, or false for "not a repository".
local gitCache, gitAt, gitInflight = {}, {}, {}
local GIT_TTL_MS = 20000
local GIT_NOT_TTL_MS = 60000

local function gitInfoOf(path)
	return gitCache[path] or nil
end

-- Folders (and worktrees) whose repository state is out of date, a few per tick.
local function refreshGit(cx, paths)
	local started = 0
	local now = tern.now()
	for _, path in paths do
		if started >= 3 then break end
		local at = gitAt[path]
		local ttl = if gitCache[path] == false then GIT_NOT_TTL_MS else GIT_TTL_MS
		if not gitInflight[path] and (not at or now - at >= ttl) and tern.fs.exists(path) then
			gitInflight[path] = true
			started += 1
			local ok, err = pcall(Git.inspect, cx, path, function(info)
				gitInflight[path] = nil
				gitAt[path] = tern.now()
				local before = tern.json.encode(gitCache[path] or false)
				gitCache[path] = info or false
				if tern.json.encode(gitCache[path]) ~= before then redraw_later() end
			end)
			if not ok then
				gitInflight[path] = nil
				gitAt[path] = now
				gitCache[path] = false
				tern.log.warn("Roost git inspect failed: " .. tostring(err))
			end
		end
	end
end

-- ── Model ───────────────────────────────────────────────────────────────
-- The folder a tab works in, and the pane it comes from: its focused pane's
-- directory, else its first terminal or agent's, else any block's. The focused
-- pane is often a plugin block, such as this panel, which has no directory.
local function tabCwd(tab, panes)
	local function known(pane)
		return type(pane.cwd) == "string" and pane.cwd ~= "" and pane.kind ~= "plugin" and pane.kind ~= "canvas"
	end
	for _, pane in panes do
		if pane.pane == tab.pane and known(pane) then return pane.cwd, pane end
	end
	for _, pane in panes do
		if (pane.kind == "terminal" or pane.kind == "agent") and known(pane) then return pane.cwd, pane end
	end
	for _, pane in panes do
		if known(pane) then return pane.cwd, pane end
	end
	if type(tab.cwd) == "string" and tab.cwd ~= "" then return tab.cwd, nil end
	return nil, nil
end

-- kv "homes": session id -> its folder. A pane reports its running program's directory,
-- and agents wander (omp's in-process bash `cd`s the whole agent, often to /tmp), so a
-- session takes a new folder only while its shell sits at the prompt.
local homes = records("homes")

-- Each session's folder, by session id (as a string): its first tab's
-- directory, falling through to the next tab when the first has none known.
local function sessionCwds(cx, snap)
	snap = snap or Harness.snapshot(cx)
	local panesByTab = {}
	for _, pane in snap.panes do
		if pane.tab then
			panesByTab[pane.tab] = panesByTab[pane.tab] or {}
			table.insert(panesByTab[pane.tab], pane)
		end
	end
	local tabsBySession = {}
	for _, tab in snap.tabs do
		local key = tostring(tab.session)
		tabsBySession[key] = tabsBySession[key] or {}
		table.insert(tabsBySession[key], tab)
	end
	local result, changed = {}, false
	for key, tabs in tabsBySession do
		table.sort(tabs, function(a, b) return a.position < b.position end)
		for _, tab in tabs do
			local raw, pane = tabCwd(tab, panesByTab[tab.id] or {})
			local cwd = Folders.norm(raw)
			if cwd ~= "" then
				local atPrompt = pane ~= nil and pane.kind ~= "agent" and pane.at_prompt == true
				if homes[key] == nil or (atPrompt and homes[key] ~= cwd) then homes[key] = cwd; changed = true end
				result[key] = homes[key]
				break
			end
		end
	end
	if changed then
		local live = {}
		for _, session in cx.sessions:list() do live[tostring(session.id)] = true end
		for key in homes do
			if not live[key] then homes[key] = nil end
		end
		tern.kv.set("homes", homes)
	end
	return result
end

local function badgeOf(path)
	return Badge.initials(Folders.basename(path)), Badge.role(path)
end

-- ── Projects ────────────────────────────────────────────────────────────
-- Each project: { name, folders = { folder key, ... } } in panel order. A folder key is a path on
-- this machine or "host:path" on another host, and sits in at most one project. They live in
-- ~/.roost/projects.json in machine-neutral form (see sync.luau), shared with Roost on other machines.
local projectsFile = (function()
	local home = Platform.home()
	if not home then return nil end
	local sep = if Platform.windows then "\\" else "/"
	return home .. sep .. ".roost" .. sep .. "projects.json"
end)()
-- Connected hosts' names by lower-case name, refreshed each draw, to match other machines' names.
local hostsByName = {}
local projectsText, projectsCache = nil, {}

local function readProjectsFile()
	if not projectsFile or not tern.fs.exists(projectsFile) then return nil end
	local ok, text = pcall(tern.fs.read, projectsFile, 1024 * 1024)
	return if ok then text else nil
end

local function writeProjectsText(text)
	tern.fs.mkdir(string.match(projectsFile, "^(.*)[/\\][^/\\]+$"))
	tern.fs.write(projectsFile, text)
end

-- This machine's view of the shared projects; empty until its computer name is known.
local function projectList()
	local me = Harness.computerName()
	if not me or not projectsFile then return {} end
	local text = readProjectsFile()
	-- shortcut: one-time move from kv "projects" (before the shared file); drop once every machine has the file.
	local legacy = tern.kv.get("projects")
	if not text and type(legacy) == "table" and #legacy > 0 then
		text = tern.json.encode({ updated = os.time(), projects = Sync.canonical(legacy, me) })
		writeProjectsText(text)
		tern.kv.set("projects", nil)
	end
	local key = (text or "") .. "\n" .. tern.json.encode(hostsByName)
	if key ~= projectsText then
		local data = text and Sync.decode(text)
		projectsText, projectsCache = key, if data then Sync.localize(data.projects, me, hostsByName) else {}
	end
	local copy = {}
	for _, project in projectsCache do table.insert(copy, { name = project.name, folders = table.clone(project.folders) }) end
	return copy
end

-- Saves this machine's view; the newer file wins on the next sync with another machine.
local function writeProjects(list)
	local me = Harness.computerName()
	if not me or not projectsFile then error("Roost cannot save projects yet: computer name unknown", 0) end
	writeProjectsText(tern.json.encode({ updated = os.time(), projects = Sync.canonical(list, me) }))
end

local function projectOf(list, key)
	for index, project in list do
		if table.find(project.folders, key) then return project, index end
	end
	return nil
end

local function projectNamed(list, name)
	for index, project in list do
		if string.lower(project.name) == string.lower(name) then return project, index end
	end
	return nil
end

-- Pins were retired for projects: move any old pinned folders into a "Pinned" project, once.
local function migratePins()
	local pins = records("pinned")
	if #pins == 0 or not Harness.computerName() then return end
	local list = projectList()
	local target = projectNamed(list, "Pinned")
	for _, path in pins do
		path = Folders.norm(path)
		if path ~= "" and not projectOf(list, path) then
			if not target then
				target = { name = "Pinned", folders = {} }
				table.insert(list, 1, target)
			end
			table.insert(target.folders, path)
		end
	end
	if target and not pcall(writeProjects, list) then return end
	tern.kv.set("pinned", nil)
end

-- Dead projects (no live session) opened by hand this run, and which projects were live at the last draw.
local deadOpen, projectLive = {}, {}

-- Folders → sessions. A session lives under the deepest project folder (or known repository
-- root or worktree) holding its directory, else under its own directory. Folders follow by
-- session count, then name; sessions with no known directory close the list under "Other".
-- A repository's linked worktrees nest under its main folder.
local function model(cx)
	migratePins()
	local home = Platform.home()
	local now = os.time()
	local snap = Harness.snapshot(cx)
	local cwds = sessionCwds(cx, snap)
	local collapsed = records("collapsed")
	-- Hand-set order from "Move"; folders and sessions not in it (new ones) come first.
	local folderRank, sessionRank = {}, {}
	for index, path in records("folder-order") do folderRank[path] = index end
	for index, sid in records("session-order") do sessionRank[sid] = index end
	local movingLabel = nil
	local owners = {}
	hostsByName = {}
	for _, host in cx.hosts:list() do
		if host.kind == "remote" then hostsByName[string.lower(host.name)] = host.name end
	end
	-- Project folders own the sessions below them; remote ones per host name, as plain paths.
	local remoteOwners, projects = {}, projectList()
	for _, project in projects do
		for _, key in project.folders do
			local host, path = Folders.splitKey(key)
			if host then
				remoteOwners[host] = remoteOwners[host] or {}
				table.insert(remoteOwners[host], path)
			else
				table.insert(owners, key)
			end
		end
	end
	for _, info in gitCache do
		if info then
			if info.root then table.insert(owners, Folders.norm(info.root)) end
			for _, tree in info.worktrees or {} do table.insert(owners, Folders.norm(tree.path)) end
		end
	end
	local groups, byPath = {}, {}
	local function group(path)
		local entry = byPath[path]
		if not entry then
			local other = path == Folders.OTHER
			local prefix, name = "", path
			if not other then prefix, name = Folders.parts(path, home) end
			local badge, role = badgeOf(path)
			entry = {
				path = path, prefix = prefix, name = name, other = other, badge = badge, role = role,
				collapsed = collapsed[path] == true, sessions = {}, children = {}, newest = 0,
				moving = if moving and moving.folder == path then true else nil,
			}
			if entry.moving then movingLabel = name end
			byPath[path] = entry
			table.insert(groups, entry)
		end
		return entry
	end
	-- Project folders stay listed with no sessions; a remote one is on its host even before it has any.
	for _, project in projects do
		for _, key in project.folders do
			local entry = group(key)
			if not Folders.isLocal(key) and entry.remote == nil then entry.remote = true end
		end
	end
	local total = 0
	local live = {}
	-- Every attached host's sessions; a remote one carries its host name, shown on the row once two hosts appear.
	local localId, hostNames, hostCount, rows = localHostId(cx), {}, 0, {}
	for _, session in cx.sessions:list() do
		total += 1
		local key = tostring(session.id)
		live[key] = true
		local remote = session.host ~= localId
		local cwd = cwds[key]
		local hostName = hostNames[session.host]
		if not hostName then
			hostName = Harness.host(cx, session.host) or "local"
			hostNames[session.host] = hostName
			hostCount += 1
		end
		-- A remote folder is keyed "host:path", so the same path on two machines stays two folders;
		-- pins and repositories are this Mac's, so remote sessions group by project folder, else their own directory.
		local base = if not cwd then nil elseif remote then Folders.owner(cwd, remoteOwners[hostName] or {}) else Folders.owner(cwd, owners)
		local folder = if not cwd then Folders.OTHER elseif remote then hostName .. ":" .. base else base
		local entry = group(folder)
		if not remote then entry.remote = false elseif entry.remote == nil then entry.remote = true end
		local sub = if cwd and cwd ~= base then Folders.relative(cwd, base) else nil
		local ok, detected = pcall(Harness.detect, cx, session.id, snap)
		local harness = if ok and detected then detected else { kind = "shell", label = "shell", icon = "terminal", state = "idle" }
		local agent = if harness.state == "working" or harness.state == "waiting" then harness.state else nil
		if agent == "working" then touchSession(session.id) end
		if lastActive[key] == nil and seedDone then lastActive[key] = now; activityDirty = true end
		local at = lastActive[key] or now
		local where = if cwd then Folders.short(cwd, home) else Folders.OTHER
		local isMoving = moving and moving.session == session.id
		if isMoving then movingLabel = session.name end
		local row = {
			id = session.id, name = session.name, tabs = session.tabs, locked = session.locked,
			current = session.current, agent = agent, sub = sub, where = where, host = hostName,
			harness = { kind = harness.kind, label = harness.label, icon = harness.icon, model = harness.model },
			at = at, age = Folders.age(math.max(0, now - at)), moving = if isMoving then true else nil,
		}
		table.insert(entry.sessions, row)
		table.insert(rows, row)
		if at > entry.newest then entry.newest = at end
		known[key] = {
			name = session.name, cwd = cwd, folder = entry.path, kind = harness.kind, label = harness.label,
			model = harness.model, title = harness.title, host = hostName, at = at, remote = if remote then true else nil,
		}
	end
	if hostCount > 1 then
		for _, row in rows do row.place = row.host end
	end
	for _, entry in groups do
		table.sort(entry.sessions, function(a, b)
			-- A session waiting for you stays on top of its folder, above any placed order.
			if (a.agent == "waiting") ~= (b.agent == "waiting") then return a.agent == "waiting" end
			local ra, rb = sessionRank[tostring(a.id)], sessionRank[tostring(b.id)]
			if (ra ~= nil) ~= (rb ~= nil) then return rb ~= nil end
			if ra then return ra < rb end
			if a.at ~= b.at then return a.at > b.at end
			local x, y = string.lower(a.name), string.lower(b.name)
			if x ~= y then return x < y end
			return a.id < b.id
		end)
	end
	-- Linked worktrees nest under their repository's main folder.
	local nested = {}
	local function describe(entry, info, tree)
		local source = info or tree
		if source and source.branch then
			entry.git = {
				branch = source.branch, dirty = source.dirty == true,
				ahead = source.ahead or 0, behind = source.behind or 0, pr = source.pr,
			}
		end
	end
	for _, entry in table.clone(groups) do
		local info = gitInfoOf(entry.path)
		if info and not entry.other then
			describe(entry, info, nil)
			-- Only a repository's main folder holds worktrees; a linked one lists itself and its siblings.
			local isMain = false
			for _, tree in info.worktrees or {} do
				if tree.is_main and Folders.norm(tree.path) == entry.path then isMain = true end
			end
			if isMain and not entry.worktree then
				for _, tree in info.worktrees or {} do
					if not tree.is_main then
						local path = Folders.norm(tree.path)
						local child = byPath[path]
						do
							if not child then child = group(path) end
							child.worktree = true
							local own = gitInfoOf(path)
							local label = tree.branch or Folders.basename(path)
							child.prefix, child.name = "", label
							describe(child, own, tree)
							table.insert(entry.children, child)
							nested[child] = true
						end
					end
				end
				table.sort(entry.children, function(a, b) return string.lower(a.name) < string.lower(b.name) end)
			end
		end
	end
	local top = {}
	for _, entry in groups do
		if not nested[entry] then table.insert(top, entry) end
	end
	local function newestOf(entry)
		local best = entry.newest
		for _, child in entry.children do best = math.max(best, newestOf(child)) end
		return best
	end
	local function finish(entry)
		local newest = newestOf(entry)
		entry.age = if newest > 0 then Folders.age(math.max(0, now - newest)) else ""
		entry.newest = nil
		for _, child in entry.children do finish(child) end
		for _, session in entry.sessions do session.at = nil end
	end
	for _, entry in top do finish(entry) end
	table.sort(top, function(a, b)
		if a.other ~= b.other then return b.other end
		local ra, rb = folderRank[a.path], folderRank[b.path]
		if (ra ~= nil) ~= (rb ~= nil) then return rb ~= nil end
		if ra then return ra < rb end
		if #a.sessions ~= #b.sessions then return #a.sessions > #b.sessions end
		local x, y = string.lower(a.name), string.lower(b.name)
		if x ~= y then return x < y end
		return a.path < b.path
	end)
	-- Projects sit above loose folders, in their saved order; each holds its shown top-level folders.
	local projectRows, inProject, projectByFolder = {}, {}, {}
	local board = Mission.counts()
	for _, project in projects do
		local entry = {
			name = project.name, folders = {}, total = 0, waiting = 0, working = 0,
			showIdle = collapsed["idle:" .. project.name] == true,
			board = board[string.lower(project.name)],
			moving = if moving and moving.project == project.name then true else nil,
		}
		if entry.moving then movingLabel = project.name end
		local function count(folder)
			for _, session in folder.sessions do
				entry.total += 1
				if session.agent == "waiting" then entry.waiting += 1 end
				if session.agent == "working" then entry.working += 1 end
				if session.current then entry.current = true end
			end
			for _, child in folder.children do count(child) end
		end
		for _, key in project.folders do
			projectByFolder[key] = project.name
			local folder = byPath[key]
			if folder and not nested[folder] and not inProject[folder] then
				inProject[folder] = true
				folder.inProject = true
				table.insert(entry.folders, folder)
				count(folder)
			end
		end
		-- A dead project (no live session) folds itself; opening one by hand lasts until it goes live.
		projectLive[project.name] = entry.total > 0
		if entry.total > 0 then
			deadOpen[project.name] = nil
			entry.collapsed = collapsed["project:" .. project.name] == true
		else
			entry.collapsed = not deadOpen[project.name]
		end
		table.insert(projectRows, entry)
	end
	-- Live projects keep their saved order, above the dead ones.
	local ordered = {}
	for _, entry in projectRows do if entry.total > 0 then table.insert(ordered, entry) end end
	for _, entry in projectRows do if entry.total == 0 then table.insert(ordered, entry) end end
	projectRows = ordered
	-- Every top-level folder in drawn order: project folders first, then loose ones.
	local shown = {}
	for _, entry in projectRows do
		for _, folder in entry.folders do table.insert(shown, folder) end
	end
	for _, entry in top do
		if not inProject[entry] then table.insert(shown, entry) end
	end
	-- Settled: shelved sessions, newest first.
	local rows = {}
	local list = settledList()
	for _, record in list do
		local folder = record.folder or record.cwd or Folders.OTHER
		local badge, role = badgeOf(folder)
		table.insert(rows, {
			sid = record.sid, name = record.name, badge = badge, role = role,
			where = if record.cwd then Folders.short(record.cwd, home) else Folders.OTHER,
			host = record.host or "local", harness = record.label or "shell", model = record.model,
			age = Folders.age(math.max(0, now - (record.at or now))), project = projectByFolder[folder],
		})
	end
	-- The picked-up item closed or went away: drop the move.
	if not movingLabel then moving = nil end
	local result = {
		groups = shown, projects = projectRows, total = total, spinning = spinning, moving = movingLabel,
		settled = { open = tern.kv.get("settled-open") == true, count = #list, rows = rows },
	}
	result.live, result.missionOpen = live, Mission.isOpen(cx)
	return result
end

-- The folders and worktrees on show, for the git refresh.
local function shownPaths(data)
	local paths = {}
	local function walk(entry)
		if not entry.other then table.insert(paths, entry.path) end
		for _, child in entry.children do walk(child) end
	end
	for _, entry in data.groups do walk(entry) end
	return paths
end

local NAVIGATOR = {
	title = "Roost",
	about = "Every Tern session roosts here, grouped by working folder. Click a session to switch to it; "
		.. "right-click one to rename it, open a tab in it, lock it, settle it or close it.",
}

local function isNavigator(canvas)
	return canvas.owner == tern.plugin.id and canvas.title == NAVIGATOR.title
end

-- Other plugins' panels that also hug a tab's left edge. Two panels each
-- insisting on being first would swap places forever, so Roost sits behind
-- them. Canvas owner → title.
local RAILS = { overseer = "Projects" }

local function rails(cx)
	local set = {}
	for _, canvas in cx.canvas:list() do
		if RAILS[canvas.owner] == canvas.title then set[canvas.pane] = true end
	end
	return set
end

-- The Roost panel on the shown host: its canvas. Each host keeps its own (a canvas
-- cannot move between machines); adopts what a reload left open and closes any
-- extra on that host, so it never shows two.
local function slot(cx)
	local here = cx.hosts:current().panes
	local function mine(pane) return cx.session:pane(pane) ~= nil and table.find(here, pane) ~= nil end
	if slotPane and not mine(slotPane) then slotPane = nil end
	-- A Tern update restarts the canvas hub, leaving our old panel as a blank "Canvas"
	-- no plugin owns (canvas:list() leaves it out): close it so a fresh panel takes its place.
	local found, listed = {}, {}
	for _, canvas in cx.canvas:list() do
		listed[canvas.pane] = true
		if isNavigator(canvas) and mine(canvas.pane) then table.insert(found, canvas.pane) end
	end
	for _, pane in { slotPane, tonumber(tern.kv.get("panel-pane")) } do
		local info = not listed[pane] and cx.session:pane(pane)
		if info and info.block == "tern.canvas" and info.title == "Canvas" then
			if pane == slotPane then slotPane = nil end
			cx.layout:close(pane)
			rendered[pane] = nil
		end
	end
	slotPane = slotPane or found[1]
	local id = slotPane and tostring(slotPane)
	if id and id ~= tern.kv.get("panel-pane") then tern.kv.set("panel-pane", id) end
	for _, pane in found do
		if pane ~= slotPane then
			cx.layout:close(pane)
			rendered[pane] = nil
		end
	end
	return slotPane
end

-- Model data without the bookkeeping the view doesn't draw.
local function viewData(cx)
	local data = model(cx)
	local live = data.live
	data.live = nil
	return data, live
end

-- The folders on show, the live session ids and the drawn order at the last draw, for the tick and "Move".
local drawnPaths, drawnLive, drawnOrder

-- Top-level folder paths ("Other" stays last) and each folder's session ids, in drawn order.
local function orderOf(data)
	local order = { folders = {}, sessions = {} }
	local function walk(entry)
		local ids = {}
		for _, session in entry.sessions do table.insert(ids, tostring(session.id)) end
		order.sessions[entry.path] = ids
		for _, child in entry.children do walk(child) end
	end
	for _, entry in data.groups do
		if not entry.other and not entry.inProject then table.insert(order.folders, entry.path) end
		walk(entry)
	end
	return order
end

local function draw(cx)
	local pane = slot(cx)
	if not pane then return end
	-- A just-opened canvas only accepts updates once canvas:list() reports it.
	local ready = false
	for _, canvas in cx.canvas:list() do
		if canvas.pane == pane then ready = true end
	end
	if not ready then return end
	local data, live = viewData(cx)
	drawnPaths, drawnLive, drawnOrder = shownPaths(data), live, orderOf(data)
	local signature = tern.json.encode(data)
	if rendered[pane] == signature then return end
	cx.canvas:set(pane, { view = view.render(data), dock = view.dock(data) })
	rendered[pane] = signature
end

-- Asks for a draw soon, in a timer callback of its own. Tern gives each hook
-- callback 50 ms and disables the hook for the rest of the session after one
-- overrun, so clicks and process results never draw inline; requests made
-- before the draw runs share it.
local drawQueued = false
local function redraw(_cx)
	if drawQueued then return end
	drawQueued = true
	tern.timer(0, function(cx)
		drawQueued = false
		if not cx then return end
		local ok, err = pcall(draw, cx)
		if not ok and problem ~= tostring(err) then report(cx, err) end
	end)
end
redraw_later = function() redraw(nil) end

-- Tern panes belong to one tab, so the window's one Roost panel follows you:
-- whenever another tab is shown, it moves there, full height on the left.
local DEFAULT_SHARE = 0.3
-- The width you leave it at travels with it (a share of the tab).
local share = tonumber(tern.kv.get("panel-share")) or DEFAULT_SHARE
-- Whether you want the panel shown; it reopens after vanishing with its tab.
local wantPanel = tern.kv.get("panel-open") == true
-- The tab the panel was last placed in, to tell a closed panel from a closed tab.
local panelTab = nil

-- The first pane of a split tree that is not in `skip` (a set of pane ids).
local function firstLeaf(tree, skip)
	if not tree then return nil end
	if tree.pane then return if skip and skip[tree.pane] then nil else tree.pane end
	return firstLeaf(tree[1], skip) or firstLeaf(tree[2], skip)
end

-- The split whose left side is `pane`: the tab's root, or the one behind another panel.
local function splitOf(tree, pane)
	if not tree or tree.pane then return nil end
	if tree.split == "right" and tree[1] and tree[1].pane == pane then return tree end
	return splitOf(tree[1], pane) or splitOf(tree[2], pane)
end

-- The panel's share of the area it splits when it is that area's whole left side.
local function leftShare(cx, tab, pane)
	local layout = cx.session:layout(tab)
	local node = layout and splitOf(layout.root, pane)
	return node and node.ratio or nil
end

-- Tern resizes in cells, and a hidden tab's cells differ from the shown one's,
-- so steer by the ratio: step, see how far it moved, correct.
local function sizeTo(cx, tab, pane, want)
	local r = leftShare(cx, tab, pane)
	local step = if r then math.floor((want - r) * 180 + 0.5) else 0
	for _ = 1, 8 do
		if not r or math.abs(r - want) < 0.005 or step == 0 then return end
		cx.layout:resize(pane, "right", step)
		local after = leftShare(cx, tab, pane)
		if not after or after == r then return end
		step = math.floor((want - after) * step / (after - r) + 0.5)
		r = after
	end
end

-- Moves the slot into `tab`, left of everything (and any other plugin's
-- left-edge panel), unless it is already there.
local function pin(cx, tab)
	local pane = slot(cx)
	if not pane then return end
	local layout = cx.session:layout(tab)
	if not layout then return end
	local others = rails(cx)
	local from = cx.session:tab_of(pane)
	if from == tab and firstLeaf(layout.root, others) == pane then
		panelTab = tab
		return
	end
	local skip = table.clone(others)
	skip[pane] = true
	local target = firstLeaf(layout.root, skip)
	if not target then return end
	if from then
		local current = leftShare(cx, from, pane)
		if current and math.abs(current - share) > 0.01 then
			share = math.clamp(current, 0.15, 0.6)
			tern.kv.set("panel-share", share)
		end
	end
	if from ~= tab then
		if from then
			cx.layout:move_to_tab(pane, tab, { focus = false })
		else
			cx.layout:unpark(pane, { focus = false })
		end
	end
	cx.layout:move(pane, target, "left", { focus = false })
	sizeTo(cx, tab, pane, share)
	panelTab = tab
end

local function shownTab(cx)
	local focused = cx.session:focused()
	return focused and cx.session:tab_of(focused)
end

local function setWantPanel(want)
	wantPanel = want
	tern.kv.set("panel-open", want)
end

-- Hosts where a panel would not open; `follow` stops retrying there until you ask for it.
local panelBlocked = {}

-- Opens a fresh panel in `tab`. `quiet` (automatic opens) logs a failure instead of toasting it.
local function openPanel(cx, tab, quiet)
	local data = viewData(cx)
	local pane, err = cx.canvas:open({
		title = NAVIGATOR.title, about = NAVIGATOR.about,
		view = view.render(data), dock = view.dock(data), how = "beside", focus = false,
	})
	local host = cx.hosts:current()
	panelBlocked[host.id] = if pane then nil else true
	if not pane then
		local why = "Roost panel unavailable on " .. host.name .. ": " .. tostring(err)
		if quiet then tern.log.warn(why) else report(cx, why, "Panel unavailable") end
		return nil
	end
	slotPane = pane
	rendered[pane] = tern.json.encode(data)
	if tab then pin(cx, tab) end
	return pane
end

-- Keeps the panel in the shown tab. Runs on every tab, pane and focus event and
-- each tick, so one disabled hook can't leave it behind.
local function follow(cx, tab)
	if panelBlocked[cx.hosts:current().id] and not slot(cx) then return end
	tab = tab or shownTab(cx)
	if not tab then return end
	local pane = slot(cx)
	if not pane then
		if not wantPanel then return end
		-- Gone while its tab (on this host) remains: you closed it. Gone with its tab
		-- (a closed session or tab): bring it back here.
		local tabStillOpen = false
		local hereSessions = cx.hosts:current().sessions
		for _, info in cx.session:tabs() do
			if info.id == panelTab and table.find(hereSessions, info.session) then tabStillOpen = true end
		end
		if tabStillOpen then
			setWantPanel(false)
			panelTab = nil
			return
		end
		openPanel(cx, tab, true)
		return
	end
	-- Alone in the shown tab: its last terminal just closed. Close the tab as
	-- Tern would have; the tab shown next takes the panel.
	local layout = cx.session:tab_of(pane) == tab and cx.session:layout(tab)
	if layout then
		local skip = rails(cx)
		skip[pane] = true
		if not firstLeaf(layout.root, skip) then
			cx.layout:park(pane)
			return
		end
	end
	-- A panel already open (for example, from before an update) is one you want.
	if not wantPanel then setWantPanel(true) end
	pin(cx, tab)
end

-- Shows the Roost panel in the shown tab and focuses it, opening it if needed.
local function navigator(cx)
	setWantPanel(true)
	local tab = shownTab(cx)
	local pane = slot(cx)
	if pane then
		if tab then pin(cx, tab) end
	else
		pane = openPanel(cx, tab)
		if not pane then return nil end
	end
	cx.layout:focus(pane)
	redraw(cx)
	return pane
end

-- The Sessions shortcut: hides the panel when it has focus, otherwise shows and focuses it.
local function togglePanel(cx)
	local pane = slot(cx)
	if pane and cx.session:focused() == pane then
		setWantPanel(false)
		cx.layout:close(pane)
		rendered[pane] = nil
		slotPane, panelTab = nil, nil
		return
	end
	navigator(cx)
end

-- ↻ spins for at least one turn so a refresh is visible.
local SPIN_MIN_MS = 800

-- Everything is read live at each draw, so refreshing is drawing again.
local function refreshByHand(cx)
	if spinning then return end
	spinning = true
	for pane in rendered do rendered[pane] = nil end
	gitAt = {}
	Git.invalidate()
	redraw(cx)
	tern.timer(SPIN_MIN_MS, function(nextCx)
		spinning = false
		if nextCx then redraw(nextCx) end
	end)
end

local function switchTo(cx, id)
	if not sessionsById(cx)[tostring(id)] then
		report(cx, "Session is gone. Refresh Roost.", "Session not found")
		redraw(cx)
		return
	end
	local ok, err = pcall(function() cx.sessions:switch(id) end)
	if not ok then report(cx, err, "Switch failed"); return end
	touchSession(id)
	-- The panel follows you into the session's shown tab (see follow).
	follow(cx)
	redraw(cx)
end

-- What a built-in new tab runs: the agent command when Settings › New tabs and
-- splits open is Agent, else the login shell.
local function tabLaunch(cx, cwd)
	local launch = { cwd = cwd }
	if string.lower(tostring(cx.settings:get("new_blocks"))) == "agent" then
		launch.command = cx.settings:get("agent_command")
	end
	return launch
end

-- A remote folder key "host:path" split into host name and path; nil for this Mac's folders.
local function remoteFolder(key)
	return Folders.splitKey(key)
end

-- Runs `fn(cx)` once host `spec` (id or name) is shown: sessions:create only reaches the shown host.
local function onHost(cx, spec, fn)
	local function shown(host)
		return host.id == spec or (type(spec) == "string" and string.lower(host.name) == string.lower(spec))
	end
	if shown(cx.hosts:current()) then fn(cx); return end
	if spec == nil or not pcall(function() cx.hosts:switch(spec) end) then
		report(cx, "Connect " .. tostring(spec) .. " first.", "Host unavailable")
		return
	end
	local tries = 0
	local function attempt(nextCx)
		if not nextCx then return end
		if not shown(nextCx.hosts:current()) then
			tries += 1
			if tries < 10 then tern.timer(200, attempt) else report(nextCx, "Could not reach " .. tostring(spec) .. ".", "Host unavailable") end
			return
		end
		fn(nextCx)
	end
	tern.timer(0, attempt)
end

-- A new session named after the folder (or `name`), its first tab there. With
-- `command` the first tab runs it instead of a shell. Returns whether it started.
-- `remote`: `path` lives on the shown remote host, so skip this Mac's checks.
local function newSessionIn(cx, path, command, name, remote)
	if not remote and not requireLocal(cx) then return false end
	if not remote and not tern.fs.exists(path) then
		report(cx, "Folder is missing: " .. path, "Folder unavailable")
		redraw(cx)
		return false
	end
	local ok, err = pcall(function()
		local session = cx.sessions:create({ name = name or Folders.basename(path), cwd = path })
		touchSession(session.id)
		if command then
			local shell
			for _, tab in cx.session:tabs() do
				if tab.session == session.id and (not shell or tab.position < shell.position) then shell = tab end
			end
			local pane = cx.layout:new_tab({ cwd = path, command = command })
			if pane and shell then cx.layout:close(shell.pane) end
			if not pane then error("Could not start " .. command .. " in " .. path, 0) end
		end
	end)
	if not ok then report(cx, err, "Session not created") end
	follow(cx)
	redraw(cx)
	return ok
end

local function newTabHere(cx, id)
	local session = sessionsById(cx)[tostring(id)]
	if not session then report(cx, "Session is gone. Refresh Roost.", "Session not found"); redraw(cx); return end
	local cwd = sessionCwds(cx)[tostring(id)]
	local ok, err = pcall(function()
		if not session.current then cx.sessions:switch(id) end
		cx.layout:new_tab(tabLaunch(cx, cwd))
	end)
	if not ok then report(cx, err, "Tab not opened") end
	touchSession(id)
	follow(cx)
	redraw(cx)
end

local function renameSession(cx, id)
	local session = sessionsById(cx)[tostring(id)]
	if not session then report(cx, "Session is gone. Refresh Roost.", "Session not found"); redraw(cx); return end
	cx:prompt({ value = session.name, placeholder = "Session name", action = "rename" })
		:next(function(answer, _err, nextCx)
			if not nextCx or answer == nil then return end
			local name = answer:match("^%s*(.-)%s*$")
			if name == "" then nextCx:toast("error", "Name can’t be blank"); return end
			local ok, err = pcall(function() nextCx.sessions:rename(id, name) end)
			if not ok then report(nextCx, err, "Rename failed") end
			redraw(nextCx)
		end)
end

-- ── Auto-naming ─────────────────────────────────────────────────────────
-- A session still named after its folder (Tern's and Roost's default) takes its
-- agent's pane title, e.g. omp's "OMNI: Evaluate repos", and follows it as the
-- title changes. kv "titled": session id → the name Roost gave it, or false once
-- the user renamed it (then Roost leaves it alone).
local function autoName(cx)
	local titled = records("titled")
	local snap = Harness.snapshot(cx)
	local cwds = sessionCwds(cx, snap)
	local changed, live = false, {}
	for _, session in cx.sessions:list() do
		local key = tostring(session.id)
		live[key] = true
		local mine = titled[key]
		if mine and mine ~= session.name then mine = false; titled[key] = false; changed = true end
		local cwd = cwds[key]
		if mine ~= false and (mine or (cwd and session.name == Folders.basename(cwd))) then
			local title = Harness.detect(cx, session.id, snap).title
			if title and title ~= session.name then
				local ok, err = pcall(function() cx.sessions:rename(session.id, title) end)
				if ok then titled[key] = title; changed = true
				-- A host that refuses renames would fail every tick: give the session up instead.
				else titled[key] = false; changed = true; tern.log.warn("Roost auto-name failed: " .. tostring(err)) end
			end
		end
	end
	for key in titled do
		if not live[key] then titled[key] = nil; changed = true end
	end
	if changed then tern.kv.set("titled", titled) end
end

local function setLocked(cx, id, locked)
	local ok, err = pcall(function()
		if locked then cx.sessions:lock(id) else cx.sessions:unlock(id) end
	end)
	if not ok then report(cx, err, "Lock failed") end
	redraw(cx)
end

-- Closing the shown session takes the panel with it, so land in another
-- session first and bring the panel along. `settle` shelves it in Settled too
-- (any other close is shelved by its session_ended).
local function closeNow(cx, id, settle)
	local sessions = cx.sessions:list()
	local target = sessionsById(cx)[tostring(id)]
	if not target then redraw(cx); return end
	if target.locked then report(cx, "Unlock the session first.", "Session is locked"); return end
	if settle then
		local record = known[tostring(id)]
		if record then shelve(record); closing[tostring(id)] = true end
	end
	if target.current then
		local replacement
		for index, other in sessions do
			if other.id == target.id then
				replacement = sessions[index + 1] or sessions[index - 1]
				break
			end
		end
		if replacement and replacement.host == target.host then
			cx.sessions:switch(replacement.id)
			follow(cx)
		end
	end
	cx.sessions:close(id)
	follow(cx)
	cx:toast("info", if settle then "Session settled" else "Session closed", notificationLabel(target.name))
	redraw(cx)
end

local function closeSession(cx, id, settle)
	local session = sessionsById(cx)[tostring(id)]
	if not session then report(cx, "Session is gone. Refresh Roost.", "Session not found"); redraw(cx); return end
	if session.locked then report(cx, "Unlock the session first.", "Session is locked"); return end
	cx:pick({
		items = {
			{ label = "No, keep it", detail = session.name, answer = false },
			{
				label = if settle then "Yes, settle it" else "Yes, close it",
				detail = session.name .. (if settle then " · ends its programs, keeps it in Settled" else " · ends its programs"),
				answer = true,
			},
		},
		placeholder = (if settle then "Settle session “" else "Close session “") .. session.name .. "”?",
		action = "choose",
	}):next(function(item, _err, nextCx)
		if not nextCx or not item or item.answer ~= true then return end
		local ok, err = pcall(closeNow, nextCx, id, settle)
		if not ok then report(nextCx, err, "Session not closed") end
	end)
end

-- A closed session, wherever it was closed from, goes to Settled.
local function sessionEnded(cx, ev)
	local key = tostring(ev.session)
	if closing[key] then closing[key] = nil; known[key] = nil; lastActive[key] = nil; return end
	local record = known[key]
	known[key] = nil
	lastActive[key] = nil
	activityDirty = true
	if record then
		shelve(record)
		redraw(cx)
	end
end

local function findSettled(sid)
	for index, record in settledList() do
		if record.sid == sid then return record, index end
	end
	return nil
end

local function forgetSettled(cx, sid)
	local list = settledList()
	for index, record in list do
		if record.sid == sid then table.remove(list, index); break end
	end
	tern.kv.set("settled", list)
	redraw(cx)
end

-- Where a settled session's transcripts live: nil for this Mac, else its host over ssh.
local function transcriptHost(record)
	if not record.remote then return nil end
	return { host = record.host, windows = string.find(record.cwd or "", "^%a:[\\/]") ~= nil }
end

-- Reopens a settled session where it was, running its harness when known; an omp
-- session reopens its saved conversation (found by its title, else its name).
local function restoreSettled(cx, sid)
	local record = findSettled(sid)
	if not record then redraw(cx); return end
	if not record.cwd then report(cx, "This session had no known folder.", "Cannot restore"); return end
	local function launch(launchCx, command)
		onHost(launchCx, if record.remote then record.host else localHostId(launchCx), function(hereCx)
			if newSessionIn(hereCx, record.cwd, command, record.name, record.remote) then
				forgetSettled(hereCx, sid)
				hereCx:toast("info", "Session restored", notificationLabel(record.name))
			end
		end)
	end
	if record.kind ~= "omp" then launch(cx, Harness.launchCommand(record.kind)); return end
	local remote = transcriptHost(record)
	Transcript.find(record.title or record.name, remote, function(path, nextCx)
		if not nextCx then return end
		launch(nextCx, if path then Transcript.restoreCommand(path, remote) else "omp")
	end)
end

-- Shows a settled omp session's conversation beside the panel, without restoring it.
local function viewSettled(cx, sid)
	local record = findSettled(sid)
	if not record then redraw(cx); return end
	if record.kind ~= "omp" then
		report(cx, "Only omp conversations can be viewed.", "Nothing to show")
		return
	end
	local remote = transcriptHost(record)
	Transcript.find(record.title or record.name, remote, function(path, nextCx)
		if not nextCx then return end
		if not path then
			report(nextCx, if remote then "No saved conversation found (ssh " .. remote.host .. ")." else "No saved conversation found for it.", "Nothing to show")
			return
		end
		local out = tern.plugin.data .. "/settled-view.md"
		Transcript.markdown(path, remote, out, record.name, function(err, doneCx)
			if not doneCx then return end
			if err then report(doneCx, err, "Conversation not shown"); return end
			local ok, openErr = pcall(function() doneCx.docs:open(out, { how = "beside" }) end)
			if not ok then report(doneCx, openErr, "Conversation not shown") end
		end)
	end)
end

local function toggleCollapse(cx, path)
	local collapsed = records("collapsed")
	collapsed[path] = if collapsed[path] then nil else true
	tern.kv.set("collapsed", collapsed)
	redraw(cx)
end

local function toggleProject(cx, name)
	if projectLive[name] then toggleCollapse(cx, "project:" .. name); return end
	deadOpen[name] = if deadOpen[name] then nil else true
	redraw(cx)
end

local function reveal(cx, path)
	Platform.reveal(path, function(err, nextCx)
		if nextCx and err then report(nextCx, "Couldn’t open " .. path .. ": " .. err, "Reveal failed") end
	end)
end

-- Where the picker starts: beside the last folder chosen, else ~/code, else ~.
local function pickerStart()
	local last = tern.kv.get("picker-start")
	if type(last) == "string" and tern.fs.exists(last) then return last end
	local home = Platform.home() or "/"
	local code = home .. (if Platform.windows then "\\code" else "/code")
	if tern.fs.exists(code) then return code end
	return home
end

-- Opens the system's folder picker and hands the chosen folder to `done(cx, path)`.
local function chooseFolder(cx, prompt, done)
	if picking then
		cx:toast("info", "Folder picker already open", "Choose a folder or cancel it.")
		return
	end
	picking = true
	Platform.chooseFolder(pickerStart(), prompt, function(chosen, err, nextCx)
		picking = false
		if not nextCx then return end
		if err then report(nextCx, "Couldn't open the folder picker: " .. err, "Folder picker failed") return end
		local path = Folders.norm(chosen or "")
		if path == "" then return end
		tern.kv.set("picker-start", Folders.norm(string.match(path, "^(.*)[/\\][^/\\]+$") or path))
		done(nextCx, path)
	end)
end

-- Every live session, in the order the panel shows them.
local function allSessions(cx)
	local rows = {}
	local data = viewData(cx)
	local function walk(group)
		for _, session in group.sessions do table.insert(rows, session) end
		for _, child in group.children do walk(child) end
	end
	for _, group in data.groups do walk(group) end
	return rows, data
end

-- Switch to any session: the picker lists each as "name — folder".
local function findSession(cx)
	local items = {}
	for _, session in allSessions(cx) do
		table.insert(items, { label = session.name .. " — " .. session.where, current = session.current, id = session.id })
	end
	if #items == 0 then return end
	cx:pick({ items = items, placeholder = "Switch to session…", icon = "folder", action = "switch" })
		:next(function(item, _err, nextCx)
			if nextCx and item then switchTo(nextCx, item.id) end
		end)
end

-- A new session on `host`: in one of its folders, a typed path, or (this Mac) one you browse to.
local function newSessionOn(cx, host)
	local isLocal = host.kind == "local"
	local label = Harness.host(cx, host.id) or host.name
	local home = Platform.home()
	local items = {}
	local _, data = allSessions(cx)
	local function walk(group)
		if not group.other then
			local remoteHost, remotePath = remoteFolder(group.path)
			if isLocal and not remoteHost then
				table.insert(items, {
					label = Folders.short(group.path, home), icon = "folder",
					detail = if group.inProject then "project" else nil, group = if group.inProject then "In a project" else "In use",
					path = group.path,
				})
			elseif not isLocal and remoteHost == host.name then
				table.insert(items, { label = remotePath, icon = "folder", group = "In use", path = remotePath })
			end
		end
		for _, child in group.children do walk(child) end
	end
	for _, group in data.groups do walk(group) end
	if isLocal then table.insert(items, { label = "Choose folder…", icon = "folder", group = "Browse", choose = true }) end
	table.insert(items, { label = "Type a path…", icon = "folder", group = "Browse", typed = true })
	local function create(doneCx, path)
		onHost(doneCx, host.id, function(hereCx) newSessionIn(hereCx, path, nil, nil, not isLocal) end)
	end
	cx:pick({ items = items, placeholder = "New session on " .. label .. " in…", icon = "folder", action = "open" })
		:next(function(item, _err, nextCx)
			if not nextCx or not item then return end
			if item.choose then
				chooseFolder(nextCx, "Choose a folder for the new session", create)
			elseif item.typed then
				nextCx:prompt({ placeholder = "Folder path on " .. label, action = "open" }):next(function(answer, _e, promptCx)
					local path = if answer then answer:match("^%s*(.-)%s*$") else ""
					if not promptCx or path == "" then return end
					if isLocal then
						if string.sub(path, 1, 1) == "~" then path = (home or "") .. string.sub(path, 2) end
						path = Folders.norm(path)
					end
					create(promptCx, path)
				end)
			else
				create(nextCx, item.path)
			end
		end)
end

-- A new session: asks which host first when more than one is connected.
local function newSession(cx)
	local items = {}
	for _, host in cx.hosts:list() do
		if host.kind == "local" or host.state == "connected" then
			table.insert(items, {
				label = Harness.host(cx, host.id) or host.name, icon = "terminal", current = host.current,
				detail = if host.kind == "local" then "this Mac" else host.address, id = host.id,
			})
		end
	end
	if #items < 2 then newSessionOn(cx, cx.hosts:current()); return end
	cx:pick({ items = items, placeholder = "New session on…", icon = "terminal", action = "choose" })
		:next(function(item, _err, nextCx)
			if not nextCx or not item then return end
			for _, host in nextCx.hosts:list() do
				if host.id == item.id then newSessionOn(nextCx, host); return end
			end
			report(nextCx, "That host disconnected.", "Host unavailable")
		end)
end

-- A new session in a panel folder, on the host the folder lives on.
local function openIn(cx, folder, command)
	local host, path = remoteFolder(folder)
	if host then
		onHost(cx, host, function(hereCx) newSessionIn(hereCx, path, command, nil, true) end)
	else
		onHost(cx, localHostId(cx), function(hereCx) newSessionIn(hereCx, folder, command) end)
	end
end

-- ── Worktrees (plain git) ───────────────────────────────────────────────
local function mainRootOf(path)
	local info = gitInfoOf(path)
	if not info then return nil end
	for _, tree in info.worktrees or {} do
		if tree.is_main then return Folders.norm(tree.path) end
	end
	return Folders.norm(info.root or path)
end

local function newWorktreeSession(cx, path)
	local root = mainRootOf(path)
	if not root then report(cx, "This folder is not a repository.", "No worktree"); return end
	cx:prompt({ placeholder = "New branch name", action = "create" }):next(function(answer, _err, nextCx)
		if not nextCx or answer == nil then return end
		local branch = answer:match("^%s*(.-)%s*$")
		if branch == "" then return end
		Git.addWorktree(nextCx, root, branch, function(created, err)
			tern.timer(0, function(freshCx)
				if not freshCx then return end
				if not created then report(freshCx, err or "git worktree add failed", "Worktree not created"); return end
				gitAt = {}
				newSessionIn(freshCx, Folders.norm(created), nil, branch)
				freshCx:toast("info", "Worktree created", notificationLabel(branch))
			end)
		end)
	end)
end

local function removeWorktree(cx, path)
	for key, cwd in sessionCwds(cx) do
		if Folders.within(cwd, path) then
			local session = sessionsById(cx)[key]
			report(cx, "Close or settle “" .. (session and session.name or key) .. "” first.", "Worktree in use")
			return
		end
	end
	local info = gitInfoOf(path)
	if info and info.dirty then report(cx, "It has uncommitted changes.", "Worktree is dirty"); return end
	cx:pick({
		items = {
			{ label = "No, keep it", detail = path, answer = false },
			{ label = "Yes, delete the worktree", detail = "Keeps its branch · " .. path, answer = true },
		},
		placeholder = "Delete worktree " .. Folders.basename(path) .. "?",
		action = "choose",
	}):next(function(item, _err, nextCx)
		if not nextCx or not item or item.answer ~= true then return end
		Git.removeWorktree(nextCx, path, function(ok, err)
			tern.timer(0, function(freshCx)
				if not freshCx then return end
				gitAt = {}
				if ok then
					freshCx:toast("info", "Worktree removed", notificationLabel(Folders.basename(path)))
				else
					report(freshCx, err or "git worktree remove failed", "Worktree not removed")
				end
				redraw(freshCx)
			end)
		end)
	end)
end

-- ── Projects: actions ───────────────────────────────────────────────────
local function saveProjects(cx, list)
	writeProjects(list)
	redraw(cx)
end

-- A project name from the user: trimmed, not blank, not taken by another project.
local function askProjectName(cx, placeholder, value, except, done)
	cx:prompt({ value = value, placeholder = placeholder, action = "save" }):next(function(answer, _err, nextCx)
		if not nextCx or answer == nil then return end
		local name = answer:match("^%s*(.-)%s*$")
		if name == "" then nextCx:toast("error", "Name can't be blank") return end
		local taken = projectNamed(projectList(), name)
		if taken and taken.name ~= except then nextCx:toast("error", "Project exists", notificationLabel(name)) return end
		done(nextCx, name)
	end)
end

-- Moves folder `key` into project `name` (made when missing; new projects go on top).
local function addToProject(cx, key, name)
	local list = projectList()
	local old = projectOf(list, key)
	if old then table.remove(old.folders, table.find(old.folders, key)) end
	local project = projectNamed(list, name)
	if not project then
		project = { name = name, folders = {} }
		table.insert(list, project)
	end
	table.insert(project.folders, key)
	saveProjects(cx, list)
	cx:toast("info", "Added to " .. notificationLabel(project.name), notificationLabel(Folders.basename(key)))
end

local function chooseProject(cx, key)
	local list, items = projectList(), {}
	local current = projectOf(list, key)
	for _, project in list do
		table.insert(items, { label = project.name, name = project.name, current = project == current })
	end
	table.insert(items, { label = "New project…", create = true })
	cx:pick({
		items = items, placeholder = "Add " .. notificationLabel(Folders.basename(key)) .. " to which project?",
		icon = "folder", action = "choose",
	}):next(function(item, _err, nextCx)
		if not nextCx or not item then return end
		if item.create then
			askProjectName(nextCx, "New project name", nil, nil, function(nameCx, name) addToProject(nameCx, key, name) end)
		else
			addToProject(nextCx, key, item.name)
		end
	end)
end

-- Remove a folder from Roost: out of its project, its idle sessions settled. Working, waiting and
-- locked sessions keep running and keep it shown until they end. Never touches the disk.
local function removeFolder(cx, path)
	local _, data = allSessions(cx)
	local function find(list)
		for _, group in list do
			if group.path == path then return group end
			local child = find(group.children or {})
			if child then return child end
		end
		return nil
	end
	local group = find(data.groups)
	local idle, kept = {}, 0
	for _, session in (if group then group.sessions else {}) do
		if session.agent or session.locked then kept += 1 else table.insert(idle, session.id) end
	end
	local running = if kept > 0 then " · " .. kept .. " running " .. (if kept == 1 then "session keeps" else "sessions keep") .. " it shown" else ""
	local function apply(nextCx)
		local list = projectList()
		local project = projectOf(list, path)
		if project then
			table.remove(project.folders, table.find(project.folders, path))
			writeProjects(list)
		end
		for _, id in idle do pcall(closeNow, nextCx, id, true) end
		nextCx:toast("info", "Folder removed", notificationLabel(Folders.basename(path)) .. running)
		redraw(nextCx)
	end
	if #idle == 0 then apply(cx); return end
	cx:pick({
		items = {
			{ label = "No, keep it", detail = path, answer = false },
			{ label = "Yes, remove it", detail = "Settles " .. #idle .. " idle session" .. (if #idle == 1 then "" else "s") .. running, answer = true },
		},
		placeholder = "Remove " .. Folders.basename(path) .. " from Roost?", action = "choose",
	}):next(function(item, _err, nextCx)
		if not nextCx or not item or item.answer ~= true then return end
		apply(nextCx)
	end)
end

local function newProject(cx)
	askProjectName(cx, "New project name", nil, nil, function(nextCx, name)
		local list = projectList()
		table.insert(list, { name = name, folders = {} })
		saveProjects(nextCx, list)
		nextCx:toast("info", "Project created", "Right-click a folder › Add to project…")
	end)
end

local function renameProject(cx, name)
	askProjectName(cx, "Project name", name, name, function(nextCx, newName)
		local list = projectList()
		local project = projectNamed(list, name)
		if not project then return end
		project.name = newName
		local collapsed = records("collapsed")
		if collapsed["project:" .. name] then
			collapsed["project:" .. name] = nil
			collapsed["project:" .. newName] = true
			tern.kv.set("collapsed", collapsed)
		end
		saveProjects(nextCx, list)
	end)
end

-- Deleting a project only ungroups its folders.
local function deleteProject(cx, name)
	cx:pick({
		items = {
			{ label = "No, keep it", answer = false },
			{ label = "Yes, delete it", detail = "Its folders and sessions stay", answer = true },
		},
		placeholder = "Delete project “" .. notificationLabel(name) .. "”?", action = "choose",
	}):next(function(item, _err, nextCx)
		if not nextCx or not item or item.answer ~= true then return end
		local list = projectList()
		local _, index = projectNamed(list, name)
		if index then
			table.remove(list, index)
			saveProjects(nextCx, list)
		end
	end)
end

-- This Mac's folders, or any folder chosen in Finder (added to the project); a remote folder keeps its own + button.
local function newSessionInProject(cx, name)
	local project = projectNamed(projectList(), name)
	if not project then redraw(cx); return end
	local home, items = Platform.home(), {}
	for _, key in project.folders do
		if Folders.isLocal(key) then table.insert(items, { label = Folders.short(key, home), icon = "folder", path = key }) end
	end
	table.insert(items, { label = "Choose folder in Finder…", icon = "folder-open", group = "Browse", choose = true })
	cx:pick({ items = items, placeholder = "New session in " .. name .. " in…", icon = "folder", action = "open" }):next(function(item, _err, nextCx)
		if not nextCx or not item then return end
		if not item.choose then openIn(nextCx, item.path) return end
		chooseFolder(nextCx, "Choose a folder for " .. name, function(doneCx, path)
			if projectOf(projectList(), path) ~= projectNamed(projectList(), name) then addToProject(doneCx, path, name) end
			openIn(doneCx, path)
		end)
	end)
end

-- Mission control, filtered to the Board project of that name.
local function openBoard(cx, name)
	tern.kv.set("mission-filter", name)
	Mission.open(cx)
end

tern.command({ id = "toggle", title = "Show or hide Roost", icon = "folder", keys = { "cmd+alt+shift+l" }, run = togglePanel })
Mission.setup({ report = report, chooseFolder = chooseFolder, changed = function() redraw_later() end })
tern.command({ id = "mission", title = "Roost: Show or hide Mission control", icon = "list-checks", run = Mission.toggle })
tern.command({ id = "find", title = "Roost: Find session", icon = "search", run = findSession })
tern.command({ id = "new", title = "Roost: New session in folder", icon = "folder-plus", run = newSession })
tern.command({ id = "rename", title = "Roost: Rename current session", icon = "rename", run = function(cx)
	renameSession(cx, cx.sessions:current().id)
end })
tern.command({ id = "new-project", title = "Roost: New project", icon = "folder-plus", run = newProject })

-- Steps through sessions in panel order, wrapping at the ends.
local function stepSession(cx, delta)
	local rows = allSessions(cx)
	if #rows == 0 then return end
	local here, at = cx.sessions:current().id, 0
	for index, row in rows do
		if row.id == here then at = index end
	end
	switchTo(cx, rows[if at == 0 then 1 else (at - 1 + delta) % #rows + 1].id)
end
tern.command({ id = "next", title = "Roost: Next session", icon = "folder", keys = { "alt+shift+j" }, run = function(cx) stepSession(cx, 1) end })
tern.command({ id = "previous", title = "Roost: Previous session", icon = "folder", keys = { "alt+shift+k" }, run = function(cx) stepSession(cx, -1) end })
for n = 1, 9 do
	tern.command({ id = "jump-" .. n, title = "Roost: Session " .. n, icon = "folder", keys = { "alt+shift+" .. n }, run = function(cx)
		local row = allSessions(cx)[n]
		if row then switchTo(cx, row.id) end
	end })
end

-- A folder moves among its project's folders, or among the loose ones; false when it would cross.
local function placeFolder(path, target)
	local list = projectList()
	local from, to = projectOf(list, path), projectOf(list, target)
	if from ~= to then return false end
	if from then
		local moved = Folders.move(from.folders, path, target)
		if moved and path ~= target then
			from.folders = moved
			writeProjects(list)
		end
		return true
	end
	local moved = drawnOrder and Folders.move(drawnOrder.folders, path, target)
	if moved and path ~= target then tern.kv.set("folder-order", moved) end
	return true
end

local function placeProject(name, target)
	local list, names = projectList(), {}
	for _, project in list do table.insert(names, project.name) end
	local moved = name ~= target and Folders.move(names, name, target)
	if not moved then return end
	local out = {}
	for _, each in moved do table.insert(out, (projectNamed(list, each))) end
	writeProjects(out)
end

-- Sessions follow their working directory, so they only move among their folder's sessions.
local function placeSession(cx, id, target)
	if not drawnOrder or id == target then return end
	for _, ids in drawnOrder.sessions do
		local moved = Folders.move(ids, tostring(id), tostring(target))
		if moved then
			local list = {}
			for _, sid in records("session-order") do
				if drawnLive[sid] and not table.find(moved, sid) then table.insert(list, sid) end
			end
			for _, sid in moved do table.insert(list, sid) end
			tern.kv.set("session-order", list)
			return
		end
	end
	cx:toast("info", "Sessions stay in their folder", "Place it among its own folder’s sessions.")
end

tern.on("canvas_action", function(ev, cx)
	if ev.title == Mission.TITLE then return Mission.action(ev, cx) end
	local act, value = ev.act, ev.value
	local path = Folders.unhex(value)
	-- A pick-up from "Move": a click on a row of the same kind places it there; any other click drops the move.
	if moving then
		local picked = moving
		moving = nil
		redraw(cx)
		if picked.session and act == "switch" then
			placeSession(cx, picked.session, tonumber(value))
			return true
		elseif picked.folder and act == "collapse" and path then
			if not placeFolder(picked.folder, path) then
				cx:toast("info", "Folders stay in their project", "Use Add to project… or Remove from Roost.")
			end
			return true
		elseif picked.project and act == "project-toggle" and path then
			placeProject(picked.project, path)
			return true
		end
	end
	if act == "find" then findSession(cx)
	elseif act == "new" then newSession(cx)
	elseif act == "mission" then Mission.toggle(cx)
	elseif act == "add" then
		chooseFolder(cx, "Choose a folder to add to a project", chooseProject)
	elseif act == "refresh" then refreshByHand(cx)
	elseif act == "switch" then switchTo(cx, tonumber(value))
	elseif act == "collapse" and path then toggleCollapse(cx, path)
	elseif act == "folder-new" and path then openIn(cx, path)
	elseif act == "folder-omp" and path then openIn(cx, path, "omp")
	elseif act == "reveal" and path then reveal(cx, path)
	elseif act == "pr" and path then cx:open(path)
	elseif act == "project-toggle" and path then toggleProject(cx, path)
	elseif act == "idle-toggle" and path then toggleCollapse(cx, "idle:" .. path)
	elseif act == "project-new" and path then newSessionInProject(cx, path)
	elseif act == "project-board" and path then openBoard(cx, path)
	elseif act == "settled-toggle" then
		tern.kv.set("settled-open", tern.kv.get("settled-open") ~= true)
		redraw(cx)
	elseif act == "restore" and value then restoreSettled(cx, value)
	elseif act == "view" and value then viewSettled(cx, value)
	elseif act == "Move" then
		local id, folder, project = view.sessionId(ev.node), view.folderPath(ev.node), view.projectName(ev.node)
		moving = if id then { session = id } elseif folder then { folder = folder } elseif project then { project = project } else nil
		redraw(cx)
	-- Menu entries show their action verbatim, so these read as titled.
	elseif act == "Rename" then
		local id = view.sessionId(ev.node)
		if id then renameSession(cx, id) end
	elseif act == "New tab here" then
		local id = view.sessionId(ev.node)
		if id then newTabHere(cx, id) end
	elseif act == "Lock session" or act == "Unlock session" then
		local id = view.sessionId(ev.node)
		if id then setLocked(cx, id, act == "Lock session") end
	elseif act == "Settle" then
		local id = view.sessionId(ev.node)
		if id then closeSession(cx, id, true) end
	elseif act == "Close session" then
		local id = view.sessionId(ev.node)
		if id then closeSession(cx, id, false) end
	elseif act == "Restore" or act == "Forget" or act == "View" then
		local sid = view.settledId(ev.node)
		if sid then
			if act == "Restore" then restoreSettled(cx, sid)
			elseif act == "View" then viewSettled(cx, sid)
			else forgetSettled(cx, sid) end
		end
	elseif act == "New session in…" or act == "Rename project" or act == "Delete project" then
		local name = view.projectName(ev.node)
		if not name then return true end
		if act == "New session in…" then newSessionInProject(cx, name)
		elseif act == "Rename project" then renameProject(cx, name)
		else deleteProject(cx, name) end
	elseif act == "New session here" or act == "New omp session here" or act == "Reveal in Finder"
		or act == "New worktree session" or act == "Delete worktree…"
		or act == "Add to project…" or act == "Remove from Roost" then
		local folder = view.folderPath(ev.node)
		if not folder then return true end
		if act == "New session here" then openIn(cx, folder)
		elseif act == "New omp session here" then openIn(cx, folder, "omp")
		elseif act == "Reveal in Finder" then reveal(cx, folder)
		elseif act == "New worktree session" then newWorktreeSession(cx, folder)
		elseif act == "Delete worktree…" then removeWorktree(cx, folder)
		elseif act == "Add to project…" then chooseProject(cx, folder)
		else removeFolder(cx, folder) end
	else return false end
	return true
end)

tern.chrome.status(function()
	return { { text = "Roost", icon = "folder", command = "plugin.roost.toggle" } }
end)

-- Every 60 s, each connected host reached by this machine's `ssh <host name>` (key-based, BatchMode)
-- trades ~/.roost/projects.json with this one: the newer file wins. A host without ssh is skipped quietly.
local SYNC_MS = 60000
local syncAt, syncing, syncWarned = 0, false, {}

-- Whether a host runs Windows, from its sessions' folders (no session yet: unknown, skip it).
local function hostIsWindows(name)
	for _, record in known do
		if record.host == name and record.cwd then return string.find(record.cwd, "^%a:[\\/]") ~= nil end
	end
	return nil
end

local function syncProjects(cx)
	if syncing or not projectsFile or not Harness.computerName() or tern.now() - syncAt < SYNC_MS then return end
	syncAt = tern.now()
	local ssh = if Platform.windows then "ssh" else "/usr/bin/ssh"
	local pending = {}
	for _, host in cx.hosts:list() do
		local windows = hostIsWindows(host.name)
		if host.kind == "remote" and host.state == "connected" and windows ~= nil then
			table.insert(pending, { name = host.name, windows = windows })
		end
	end
	local function step()
		local host = table.remove(pending, 1)
		if not host then syncing = false return end
		syncing = true
		Sync.exchange(ssh, host.name, host.windows, readProjectsFile(), function(newText, err)
			if err then
				if not syncWarned[host.name] then syncWarned[host.name] = true; tern.log.warn("Roost project sync: " .. err) end
			elseif newText then
				local ok, writeErr = pcall(writeProjectsText, newText)
				if ok then redraw_later() else tern.log.warn("Roost project sync: " .. tostring(writeErr)) end
			end
			step()
		end)
	end
	step()
end

-- Every 750 ms: keep the panel in the shown tab, refresh stale repository state
-- and draw what changed (renames and new sessions raise no event). The next tick
-- is armed first: a hook killed for running over Tern's 50 ms budget never
-- reaches its last line, and the loop (auto-naming, regrouping) would stop for good.
-- The model is built once per turn, by the draw this tick queues (its own timer,
-- its own 50 ms); the tick reads that draw's folders and live sessions.
local function tick(cx)
	tern.timer(750, tick)
	local ok, err = pcall(function()
		-- Any host: the panel follows you there; auto-naming stays with this Mac's sessions.
		follow(cx)
		seedActivity(cx)
		autoName(cx)
		Mission.tick(cx, #projectList() > 0)
		syncProjects(cx)
		if slot(cx) then
			if drawnPaths then refreshGit(cx, drawnPaths) end
			if drawnLive then saveActivity(cx, drawnLive) end
			redraw(cx)
		end
	end)
	if not ok then
		local text = tostring(err)
		if problem ~= text then report(cx, text) end
	end
end

tern.on("window_start", function(cx)
	follow(cx)
end)
-- Every tab, pane and focus change moves the panel into the shown tab and
-- draws it; any one of these hooks keeps it following if another is disabled.
local function followAndDraw(cx, tab)
	local ok, err = pcall(function()
		follow(cx, tab)
		draw(cx)
	end)
	if not ok then tern.log.warn("Roost panel: " .. tostring(err)) end
end
tern.on("focus", function(ev, cx)
	pcall(touchPane, cx, ev.pane)
	followAndDraw(cx, ev.tab)
end)
for _, name in { "tab_created", "tab_closed", "pane_created", "pane_closed" } do
	tern.on(name, function(ev, cx)
		if ev and ev.pane then pcall(touchPane, cx, ev.pane) end
		followAndDraw(cx)
	end)
end
-- A macOS alert when an agent finishes or needs you, only while Tern is in the background.
local alertedAt = {}
local function alert(cx, pane, reason)
	if tern.runtime.os ~= "macos" then return end
	local key, now = tostring(pane) .. reason, tern.now()
	if alertedAt[key] and now - alertedAt[key] < 10000 then return end
	alertedAt[key] = now
	local name = "Agent"
	local info = cx.session:pane(pane)
	for _, tab in cx.session:tabs() do
		if info and tab.id == info.tab then
			local session = sessionsById(cx)[tostring(tab.session)]
			if session then name = session.name end
		end
	end
	-- lsappinfo reads the frontmost app without a permission prompt; text goes in as argv, never script text.
	tern.process.run({ "/bin/sh", "-c", '/usr/bin/lsappinfo info -only bundleid "$(/usr/bin/lsappinfo front)"' }, { timeout_ms = 2000 }, function(result)
		if result and result.status == 0 and string.find(result.stdout or "", "stencil.tern", 1, true) then return end
		tern.process.run({ "/usr/bin/osascript", "-e", "on run argv", "-e", 'display notification (item 1 of argv) with title "Roost" subtitle (item 2 of argv)', "-e", "end run", reason, name }, { timeout_ms = 3000 }, function() end)
	end)
end
tern.on("agent_finished", function(ev, cx)
	if ev.result == "done" or ev.result == "failed" then pcall(alert, cx, ev.pane, if ev.result == "done" then "Finished" else "Failed") end
end)
local paneCwd = {}
-- Work in a pane stamps its session; a folder or agent change draws soon, off the hook's budget.
for _, name in { "command_started", "command_finished", "title", "cwd", "agent_state" } do
	tern.on(name, function(ev, cx)
		if ev and ev.pane then pcall(touchPane, cx, ev.pane) end
		if name == "cwd" and ev and ev.pane and paneCwd[ev.pane] ~= ev.path then
			-- A real move, not a repeated report: its repository state is stale.
			paneCwd[ev.pane] = ev.path
			gitAt = {}
			redraw(cx)
		elseif name == "agent_state" then
			if ev.new == "waiting_input" and ev.old ~= "waiting_input" then pcall(alert, cx, ev.pane, "Needs your input") end
			redraw(cx)
		end
	end)
end
tern.on("session_ended", function(ev, cx)
	local ok, err = pcall(sessionEnded, cx, ev)
	if not ok then tern.log.warn("Roost session_ended: " .. tostring(err)) end
end)
-- The computer's name (shown in tooltips) is read once, off-thread.
Harness.warm(redraw_later)
-- Timers are restarted on reload; window_start intentionally is not.
tern.timer(750, tick)
