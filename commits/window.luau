--!strict
-- The window half: "Open all commits" focuses the Commits block already open for the tab's folder, or opens one in a
-- tab of its own. The block lists every repository under that folder, so one per folder is enough.
-- "Commits settings" changes what the blocks read from kv (both halves share it); open blocks pick a change up on
-- their next read.

local root_of = require("./root")

local KIND = "commits.log"
local TITLE = "Commits"
local DEFAULT_SKIP = { "node_modules", ".build", "build", "dist", "target", "Library", "Temp", "obj", ".venv", "vendor", "Pods", "DerivedData" }

local function number_setting(key: string, default: number): number
	local v = tern.kv.get(key)
	return if type(v) == "number" then v else default
end

local function list_setting(key: string): { string }?
	local v = tern.kv.get(key)
	if type(v) ~= "table" then
		return nil
	end
	local out: { string } = {}
	for _, s in v do
		if type(s) == "string" then
			table.insert(out, s)
		end
	end
	return out
end

local function every(seconds: number): string
	if seconds <= 0 then
		return "Off"
	elseif seconds < 60 then
		return seconds .. " seconds"
	end
	return seconds // 60 .. (if seconds // 60 == 1 then " minute" else " minutes")
end

-- A picker of numbers: `values` as labels, the current one checked; `apply` gets the chosen number.
local function pick_number(cx: WindowCx, placeholder: string, values: { number }, current: number, label: (number) -> string, apply: (number, WindowCx) -> ())
	local items: { PickItem } = {}
	for _, v in values do
		table.insert(items, { label = label(v), value = v, current = v == current })
	end
	cx:pick({ placeholder = placeholder, icon = "git-commit", items = items }):next(function(item: PickItem?, _, cx: WindowCx?)
		if item and cx then
			apply(item.value, cx)
		end
	end)
end

local function ask_skip(cx: WindowCx)
	local skip = list_setting("skip") or DEFAULT_SKIP
	cx:prompt({
		value = table.concat(skip, ", "),
		placeholder = "Folder names never searched for repositories  (empty: the defaults)",
		icon = "folder",
		action = "save",
	}):next(function(text: string?, _, cx: WindowCx?)
		if text == nil or not cx then
			return
		end
		local names: { string } = {}
		for word in string.gmatch(text, "[^,]+") do
			local name = string.match(word, "^%s*(.-)%s*$") or ""
			if name ~= "" and not table.find(names, name) then
				table.insert(names, name)
			end
		end
		tern.kv.set("skip", if #names > 0 then names else nil)
		cx:toast("success", if #names > 0 then "Commits skips " .. #names .. " folder names" else "Commits skips the default folders")
	end)
end

local function pick_hidden(cx: WindowCx)
	local found = list_setting("found") or {}
	local hidden = list_setting("hidden") or {}
	if #found == 0 then
		cx:toast("info", "Open Commits first", "Its repositories show here once it has looked for them.")
		return
	end
	local items: { PickItem } = {}
	for _, label in found do
		local off = table.find(hidden, label) ~= nil
		table.insert(items, { label = label, detail = if off then "Hidden" else "Shown", current = off, repo = label })
	end
	cx:pick({ placeholder = "Show or hide a repository", icon = "eye", action = "toggle", items = items })
		:next(function(item: PickItem?, _, cx: WindowCx?)
			if not item or not cx then
				return
			end
			local at = table.find(hidden, item.repo)
			if at then
				table.remove(hidden, at)
			else
				table.insert(hidden, item.repo)
			end
			tern.kv.set("hidden", if #hidden > 0 then hidden else nil)
			cx:toast("success", item.repo .. (if at then " shows again" else " is hidden"))
		end)
end

local function settings(cx: WindowCx)
	local interval = number_setting("interval", 15)
	local perRepo = number_setting("per_repo", 150)
	local depth = number_setting("depth", 4)
	local skip = list_setting("skip")
	local hidden = list_setting("hidden") or {}
	cx:pick({
		placeholder = "Commits settings",
		icon = "settings",
		action = "change",
		items = {
			{ label = "Read the repositories every", detail = every(interval), id = "interval" },
			{ label = "Commits per repository", detail = tostring(perRepo), id = "per_repo" },
			{ label = "Search depth for nested repositories", detail = depth .. " folders", id = "depth" },
			{ label = "Folders skipped", detail = if skip then table.concat(skip, ", ") else "the defaults", id = "skip" },
			{ label = "Hidden repositories", detail = if #hidden > 0 then table.concat(hidden, ", ") else "none", id = "hidden" },
		},
	}):next(function(item: PickItem?, _, cx: WindowCx?)
		if not item or not cx then
			return
		end
		if item.id == "interval" then
			pick_number(cx, "Read the repositories every", { 15, 30, 60, 300, 0 }, interval, every, function(v, cx)
				tern.kv.set("interval", if v == 15 then nil else v)
				cx:toast("success", if v > 0 then "Commits reads every " .. every(v) else "Commits reads only when you press r")
			end)
		elseif item.id == "per_repo" then
			pick_number(cx, "Commits read from each repository", { 50, 150, 500, 1000 }, perRepo, tostring, function(v, cx)
				tern.kv.set("per_repo", if v == 150 then nil else v)
				cx:toast("success", "Commits reads " .. v .. " commits per repository")
			end)
		elseif item.id == "depth" then
			pick_number(cx, "Folders deep to look for nested repositories", { 1, 2, 3, 4, 5, 6 }, depth, tostring, function(v, cx)
				tern.kv.set("depth", if v == 4 then nil else v)
				cx:toast("success", "Commits looks " .. v .. " folders deep")
			end)
		elseif item.id == "skip" then
			ask_skip(cx)
		elseif item.id == "hidden" then
			pick_hidden(cx)
		end
	end)
end

tern.command({
	id = "open",
	title = "Open all commits",
	icon = "git-commit",
	run = function(cx: WindowCx)
		local focused = cx.session:focused()
		local from = if focused then cx.session:pane(focused) else nil
		local root = root_of(if from then from.cwd or "" else "")
		for _, pane in cx.session:panes() do
			if string.sub(pane.title, 1, #TITLE) == TITLE and (root == nil or root_of(pane.cwd or "") == root) then
				cx.layout:focus(pane.pane)
				return
			end
		end
		if cx:new_block(KIND, nil, "tab") == nil then
			cx:toast("error", "Commits is not loaded on this host", "Install the plugin where your panes run.")
		end
	end,
})

tern.command({
	id = "settings",
	title = "Commits settings",
	icon = "settings",
	run = settings,
})
