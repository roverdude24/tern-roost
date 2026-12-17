local ui = tern.ui
local Folders = require("./folders")
local View = {}

-- Tern labels menu entries with the whole action string, including any =value.
-- Keep menu actions plain and recover their target from our keyed row node.
function View.sessionId(node)
	return tonumber(type(node) == "string" and node:match("%.s(%d+)%.row$") or nil)
end

function View.folderPath(node)
	return Folders.unhex(type(node) == "string" and node:match("%.f(%x+)%.header$") or nil)
end

function View.projectName(node)
	return Folders.unhex(type(node) == "string" and node:match("%.p(%x+)%.header$") or nil)
end

function View.settledId(node)
	return type(node) == "string" and node:match("%.z(%d+)%.row$") or nil
end

-- Tern's own one-line mode: since 0.9.60 its scoped `.sf-text { white-space: pre-wrap }` beats a role's nowrap.
local function text(key, value, role, props)
	props = props or {}
	props.key, props.text, props.role = key, value, role
	if role ~= "roost.hint" then props.wrap = "none" end
	return ui.node("text", props)
end

-- An icon-only button: the tooltip doubles as its accessible name.
local function iconButton(key, icon, action, title, role, extra)
	local props = {
		key = key, icon = icon, size = "sm", variant = "quiet", role = role or "roost.iconButton",
		title = title, aria = title, actions = { click = action },
	}
	if extra then for name, value in extra do props[name] = value end end
	return ui.button("", props)
end

local function plural(n, word)
	return tostring(n) .. " " .. word .. (if n == 1 then "" else "s")
end

local function badge(key, initials, role)
	return text(key, initials, role, { aria = "Folder " .. initials })
end

local function tooltip(session)
	local lines = { session.name }
	table.insert(lines, "Folder: " .. session.where)
	table.insert(lines, "Host: " .. session.host)
	local harness = session.harness
	table.insert(lines, "Harness: " .. harness.label .. (if harness.model then " · " .. harness.model else ""))
	local state = if session.agent == "waiting" then " · agent waiting for you"
		elseif session.agent == "working" then " · agent working"
		else ""
	table.insert(lines, plural(session.tabs, "tab") .. state .. (if session.locked then " · locked" else ""))
	table.insert(lines, "Last active " .. (if session.age == "now" then "now" else session.age .. " ago"))
	return table.concat(lines, "\n")
end

local function sessionNode(session)
	local menu = {
		"Rename", "Move", "New tab here",
		if session.locked then "Unlock session" else "Lock session",
		"Settle", "Close session",
	}
	local role, dotTitle = "roost.dotIdle", "Idle"
	if session.agent == "waiting" then
		role, dotTitle = "roost.dotWaiting", "Agent waiting for you"
	elseif session.agent == "working" then
		role, dotTitle = "roost.dotAgent", "Agent working"
	end
	local tip = tooltip(session)
	local head = {
		ui.el("div", { key = "status", role = role, title = dotTitle }),
		text("name", session.name, "roost.name"),
		ui.el("div", { key = "spacer", grow = 1 }),
	}
	if session.locked then
		table.insert(head, text("lock", "🔒", "roost.lockMark", { title = "Locked: unlock it to close" }))
	end
	table.insert(head, iconButton("harness", session.harness.icon, "switch=" .. tostring(session.id),
		session.harness.label .. (if session.harness.model then " · " .. session.harness.model else ""),
		"roost.harness"))
	table.insert(head, text("age", session.age, "roost.age"))
	local rowChildren = { ui.node("row", { key = "head", role = "roost.head" }, head) }
	if session.sub then
		table.insert(rowChildren, text("sub", session.sub, "roost.sub"))
	end
	if session.place then
		table.insert(rowChildren, text("host", session.place, "roost.sub", { title = "Host: " .. session.place }))
	end
	local row = ui.node("col", {
		key = "row", role = "roost.row", title = tip,
		aria = session.name .. ", " .. plural(session.tabs, "tab") .. ", " .. session.harness.label
			.. (if session.agent == "waiting" then ", agent waiting for you"
				elseif session.agent == "working" then ", agent working" else "")
			.. (if session.current then ", current session" else ""),
		actions = { click = "switch=" .. tostring(session.id), menu = menu },
	}, rowChildren)
	return ui.node("col", {
		key = "s" .. tostring(session.id), role = "roost.session",
		mark = if session.moving then "moving" elseif session.current then "pick" else nil,
	}, { row })
end

-- Git sits in the folder header as small marks; the header's tooltip spells it out.
-- The branch only shows when it is not the usual main/master, and a worktree's name already is it.
local function gitMarks(git, hideBranch)
	local parts, facts = {}, {}
	local branch = git.branch or "detached HEAD"
	table.insert(facts, if git.branch then "Branch " .. branch else branch)
	if not hideBranch and branch ~= "main" and branch ~= "master" then
		table.insert(parts, text("branch", branch, "roost.gitBranch", { title = "Branch " .. branch }))
	end
	if git.dirty then
		table.insert(facts, "uncommitted changes")
		table.insert(parts, text("dirty", "●", "roost.dirty", { title = "Uncommitted changes" }))
	end
	if git.ahead > 0 or git.behind > 0 then
		local label = (if git.ahead > 0 then "↑" .. tostring(git.ahead) else "")
			.. (if git.behind > 0 then "↓" .. tostring(git.behind) else "")
		local said = tostring(git.ahead) .. " ahead, " .. tostring(git.behind) .. " behind"
		table.insert(facts, said)
		table.insert(parts, text("div", label, "roost.gitDiv", { title = said }))
	end
	if git.pr then
		local summary = "#" .. tostring(git.pr.number) .. " · " .. git.pr.state
		table.insert(facts, "pull request " .. summary)
		table.insert(parts, ui.button("#" .. tostring(git.pr.number), {
			key = "pr", size = "sm", variant = "quiet", role = "roost.pr",
			title = "Pull request " .. summary .. " — open on GitHub", aria = "Pull request " .. summary,
			actions = { click = "pr=" .. Folders.hex(git.pr.url) },
		}))
	end
	return parts, table.concat(facts, " · ")
end

local folderNode
function folderNode(group)
	local hex = Folders.hex(group.path)
	local toggleTitle = (if group.collapsed then "Expand " else "Collapse ") .. group.path
	local toggleChildren = {
		text("caret", if group.collapsed then "▸" else "▾", "roost.caret"),
	}
	if not group.other then
		table.insert(toggleChildren, badge("badge", group.badge, group.role))
	end
	if group.prefix ~= "" then table.insert(toggleChildren, text("prefix", group.prefix, "roost.folderParent")) end
	table.insert(toggleChildren, text("name", group.name, "roost.folderName"))
	local header = {
		ui.el("button", {
			key = "collapse", role = "roost.folderToggle", title = toggleTitle, aria = toggleTitle,
			actions = { click = "collapse=" .. hex },
		}, toggleChildren),
		ui.el("div", { key = "spacer", grow = 1 }),
	}
	local tip = group.path
	if group.git then
		local marks, facts = gitMarks(group.git, group.worktree)
		for _, mark in marks do table.insert(header, mark) end
		tip ..= "\n" .. facts
	end
	local menu
	-- A folder on another machine: new sessions open on that host; Finder only works on this Mac.
	if group.other then
		menu = {}
	elseif group.remote then
		table.insert(header, iconButton("new", "plus", "folder-new=" .. hex, "New session in " .. group.path, "roost.hoverAct"))
		table.insert(header, iconButton("omp", "sparkle", "folder-omp=" .. hex, "New session running omp in " .. group.path, "roost.hoverAct"))
		menu = { "New session here", "New omp session here", "Move" }
	else
		table.insert(header, iconButton("new", "plus", "folder-new=" .. hex, "New session in " .. group.path, "roost.hoverAct"))
		table.insert(header, iconButton("omp", "sparkle", "folder-omp=" .. hex, "New session running omp in " .. group.path, "roost.hoverAct"))
		table.insert(header, iconButton("reveal", "folder-open", "reveal=" .. hex, "Reveal in Finder", "roost.hoverAct"))
		menu = { "New session here", "New omp session here", "Reveal in Finder" }
		if group.worktree then
			table.insert(menu, "Delete worktree…")
		else
			table.insert(menu, "Move")
			if group.git then table.insert(menu, "New worktree session") end
		end
	end
	-- Projects hold whole folders on any host; a worktree goes with its repository.
	if not group.worktree and not group.other then table.insert(menu, "Add to project…") end
	table.insert(menu, "Remove from Roost")
	table.insert(header, text("age", group.age, "roost.age"))
	local idle = group.inProject and #group.sessions == 0 and #(group.children or {}) == 0
	local children = {
		ui.node("row", {
			key = "header", role = if idle then "roost.folderIdle" else "roost.folderHeader",
			actions = if menu then { menu = menu } else nil,
			title = tip, mark = if group.moving then "moving" else nil,
		}, header),
	}
	if not group.collapsed then
		for _, session in ipairs(group.sessions) do
			table.insert(children, sessionNode(session))
		end
		for _, child in ipairs(group.children or {}) do
			table.insert(children, folderNode(child))
		end
		if #group.sessions == 0 and #(group.children or {}) == 0 and not group.inProject then
			table.insert(children, text("empty", "No sessions here · + opens one", "roost.hint"))
		end
	end
	return ui.node("col", {
		key = "f" .. hex, role = if group.worktree then "roost.worktree" else "roost.folder",
	}, children)
end

-- A project: its folders on any host under one header with a status dot (waiting, working, live, none),
-- live/working/waiting counts and, when a Board project shares its name, that project's open work.
local function projectNode(project)
	local hex = Folders.hex(project.name)
	local toggleTitle = (if project.collapsed then "Expand " else "Collapse ") .. project.name
	local dotRole, dotTitle = "roost.dotNone", "No live session"
	if project.waiting > 0 then
		dotRole, dotTitle = "roost.dotWaiting", plural(project.waiting, "agent") .. " waiting for you"
	elseif project.working > 0 then
		dotRole, dotTitle = "roost.dotAgent", plural(project.working, "agent") .. " working"
	elseif project.total > 0 then
		dotRole, dotTitle = "roost.dotLive", plural(project.total, "live session") .. ", all idle"
	end
	local header = {
		ui.el("button", {
			key = "toggle", role = "roost.folderToggle", title = toggleTitle, aria = toggleTitle,
			actions = { click = "project-toggle=" .. hex },
		}, {
			text("caret", if project.collapsed then "▸" else "▾", "roost.caret"),
			ui.el("div", { key = "status", role = dotRole, title = dotTitle }),
			text("name", project.name, "roost.projectName"),
			text("count", tostring(project.total), "roost.count", { title = plural(project.total, "live session") }),
		}),
		ui.el("div", { key = "spacer", grow = 1 }),
	}
	if project.working > 0 then
		table.insert(header, text("working", project.working .. " working", "roost.projectWorking",
			{ title = plural(project.working, "agent") .. " working" }))
	end
	if project.waiting > 0 then
		table.insert(header, text("waiting", project.waiting .. " waiting", "roost.projectWaiting",
			{ title = plural(project.waiting, "agent") .. " waiting for you" }))
	end
	local board = project.board
	if board and (board.you > 0 or board.open > 0) then
		local label = if board.you > 0 then board.you .. " need you" else board.open .. " open"
		table.insert(header, ui.button(label, {
			key = "board", size = "sm", variant = "quiet",
			role = if board.you > 0 then "roost.projectNeed" else "roost.iconButton",
			title = "Board " .. board.name .. ": " .. plural(board.open, "open task") .. ", " .. board.you .. " need you",
			actions = { click = "project-board=" .. Folders.hex(board.name) },
		}))
	end
	table.insert(header, iconButton("new", "plus", "project-new=" .. hex, "New session in " .. project.name, "roost.hoverAct"))
	local children = {
		ui.node("row", {
			key = "header", role = "roost.projectHeader",
			actions = { menu = { "New session in…", "Rename project", "Move", "Delete project" } },
			title = project.name,
			mark = if project.moving then "moving" elseif project.current then "current" else nil,
		}, header),
	}
	if not project.collapsed then
		-- Idle folders fold into one line; with no active folder they show as they are.
		local active, idle = {}, {}
		for _, group in ipairs(project.folders) do
			local isIdle = #group.sessions == 0 and #(group.children or {}) == 0
			table.insert(if isIdle then idle else active, group)
		end
		for _, group in ipairs(active) do table.insert(children, folderNode(group)) end
		if #active > 0 and #idle > 0 then
			local label = (if project.showIdle then "▾ " else "▸ ") .. plural(#idle, "idle folder")
			table.insert(children, ui.el("button", {
				key = "idle", role = "roost.idleToggle", title = label, aria = label,
				actions = { click = "idle-toggle=" .. hex },
			}, { text("label", label, "roost.hint") }))
		end
		if #active == 0 or project.showIdle then
			for _, group in ipairs(idle) do table.insert(children, folderNode(group)) end
		end
		if #project.folders == 0 then
			table.insert(children, text("empty", "No folders · right-click a folder › Add to project…", "roost.hint"))
		end
	end
	return ui.node("col", {
		key = "p" .. hex, role = "roost.project", mark = if project.total == 0 then "dead" else nil,
	}, children)
end

local function settledNode(row)
	local tip = table.concat({
		row.name, "Folder: " .. row.where, "Host: " .. row.host,
		"Harness: " .. row.harness .. (if row.model then " · " .. row.model else ""),
		"Last active " .. (if row.age == "now" then "now" else row.age .. " ago"),
	}, "\n")
	local head = { badge("badge", row.badge, row.role), text("name", row.name, "roost.settledName") }
	if row.project then table.insert(head, text("project", row.project, "roost.sub", { title = "Project " .. row.project })) end
	table.insert(head, ui.el("div", { key = "spacer", grow = 1 }))
	table.insert(head, text("age", row.age, "roost.age"))
	table.insert(head, iconButton("restore", "undo", "restore=" .. row.sid, "Restore " .. row.name, "roost.restore"))
	return ui.node("col", { key = "z" .. row.sid, role = "roost.settledRow" }, {
		ui.node("row", {
			key = "row", role = "roost.settledHead", title = tip .. "\nClick to read its conversation",
			aria = row.name .. ", settled " .. row.age .. " ago",
			actions = { click = "view=" .. row.sid, menu = { "View", "Restore", "Forget" } },
		}, head),
	})
end

local SETTLED_SHOWN = 8

local function settledSection(settled)
	local title = (if settled.open then "Collapse" else "Expand") .. " Settled"
	local children = {
		ui.node("row", { key = "header", role = "roost.settledHeader" }, {
			ui.el("button", {
				key = "toggle", role = "roost.folderToggle", title = title, aria = title,
				actions = { click = "settled-toggle" },
			}, {
				text("caret", if settled.open then "▾" else "▸", "roost.caret"),
				text("name", "Settled", "roost.sectionName"),
				text("count", tostring(settled.count), "roost.count"),
			}),
		}),
	}
	if settled.open then
		-- shortcut: the dock does not scroll, so it shows the newest SETTLED_SHOWN; add paging if users keep more.
		for index, row in ipairs(settled.rows) do
			if index > SETTLED_SHOWN then break end
			table.insert(children, settledNode(row))
		end
		if #settled.rows > SETTLED_SHOWN then
			table.insert(children, text("more", "+" .. (#settled.rows - SETTLED_SHOWN) .. " older", "roost.hint"))
		elseif #settled.rows == 0 then
			table.insert(children, text("empty", "Nothing settled yet · right-click a session › Settle", "roost.hint"))
		end
	end
	return ui.node("col", { key = "settled", role = "roost.settled" }, children)
end

function View.render(model)
	local children = {
		ui.node("row", { key = "header", role = "roost.header" }, {
			ui.node("row", { key = "titleGroup", role = "roost.titleGroup", grow = 1 }, {
				text("title", "Roost", "roost.heading"),
				text("total", tostring(model.total), "roost.count"),
			}),
			iconButton("mission", "list-checks", "mission",
				if model.missionOpen then "Hide Mission control" else "Show Mission control",
				if model.missionOpen then "roost.pinOn" else nil),
			iconButton("find", "search", "find", "Find session"),
			iconButton("new", "plus", "new", "New session"),
			iconButton("add", "folder-plus", "add", "Add folder to a project"),
			iconButton("refresh", "refresh", "refresh", if model.spinning then "Refreshing…" else "Refresh",
				"roost.iconButton", { busy = model.spinning }),
		}),
	}
	if model.moving then
		table.insert(children, text("moving", "Moving " .. model.moving
			.. " · click where it goes, or it again to stay", "roost.movingHint"))
	end
	for _, project in ipairs(model.projects) do
		table.insert(children, projectNode(project))
	end
	-- Folders outside every project: their own section under a divider.
	local loose = {}
	for _, group in ipairs(model.groups) do
		if not group.inProject then table.insert(loose, folderNode(group)) end
	end
	if #loose > 0 then
		table.insert(loose, 1, ui.node("row", { key = "header", role = "roost.sectionHeader" }, {
			text("name", "No project", "roost.sectionName"),
			text("count", tostring(#loose), "roost.count", { title = plural(#loose, "folder") .. " outside every project" }),
		}))
		table.insert(children, ui.node("col", { key = "loose", role = "roost.loose" }, loose))
	end
	return ui.node("col", { key = "roost", role = "roost.panel" }, children)
end

-- Settled lives in the canvas dock, so it stays pinned to the panel's bottom edge.
function View.dock(model)
	return settledSection(model.settled)
end

return View
