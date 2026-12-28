--!strict
-- The window half: "Open CI runs" focuses the CI block already open for the tab's folder (any CI block when the
-- settings list the repositories), or opens one in a tab of its own, so the runs table and the selected run sit side
-- by side at full width. "CI settings" changes what the blocks read from kv (both halves share it): the
-- repositories, how often they are polled and whether finished runs toast. Open blocks pick a change up on their
-- next poll.

local root_of = require("./root")

local KIND = "ci.runs"
local TITLE = "CI runs"
local INTERVALS = { 5, 10, 30, 60 }

local function repos_text(): string
	local repos = tern.kv.get("repos")
	if type(repos) == "table" and #repos > 0 then
		return table.concat(repos, ", ")
	end
	return ""
end

local function interval(): number
	local v = tern.kv.get("interval")
	return if type(v) == "number" and v >= 5 then v else 10
end

local function ask_repos(cx: WindowCx)
	cx:prompt({
		value = repos_text(),
		placeholder = "owner/name, owner/name  (empty: every GitHub repo under the tab's folder)",
		icon = "rocket",
		action = "save",
	}):next(function(text: string?, _, cx: WindowCx?)
		if text == nil or not cx then
			return
		end
		local repos: { string } = {}
		local bad: { string } = {}
		for word in string.gmatch(text, "[^%s,]+") do
			local repo = string.gsub(word, "^https?://github%.com/", "")
			repo = string.gsub(repo, "%.git$", "")
			if string.match(repo, "^[%w%.%-_]+/[%w%.%-_]+$") then
				if not table.find(repos, repo) then
					table.insert(repos, repo)
				end
			else
				table.insert(bad, word)
			end
		end
		if #bad > 0 then
			cx:toast("error", "Not a repository: " .. table.concat(bad, ", "), "Write each as owner/name.")
			return
		end
		tern.kv.set("repos", if #repos > 0 then repos else nil)
		cx:toast("success", if #repos > 0 then "CI shows " .. #repos .. " repositories" else "CI shows the repos under each tab's folder", "Open CI tabs switch on their next poll.")
	end)
end

local function settings(cx: WindowCx)
	local list = repos_text()
	local notify = tern.kv.get("notify") ~= false
	cx:pick({
		placeholder = "CI settings",
		icon = "settings",
		action = "change",
		items = {
			{ label = "Repositories", detail = if list ~= "" then list else "the GitHub repos under the tab's folder", id = "repos" },
			{ label = "Poll every", detail = interval() .. " s while something runs, at least 60 s otherwise", id = "interval" },
			{ label = "Toast when a run finishes", detail = if notify then "On" else "Off", id = "notify" },
		},
	}):next(function(item: PickItem?, _, cx: WindowCx?)
		if not item or not cx then
			return
		end
		if item.id == "repos" then
			ask_repos(cx)
		elseif item.id == "notify" then
			tern.kv.set("notify", if notify then false else nil)
			cx:toast("success", if notify then "CI no longer toasts finished runs" else "CI toasts finished runs again")
		elseif item.id == "interval" then
			local items: { PickItem } = {}
			for _, s in INTERVALS do
				table.insert(items, { label = s .. " seconds", seconds = s, current = s == interval() })
			end
			cx:pick({ placeholder = "Poll a running repository every", icon = "clock", items = items })
				:next(function(choice: PickItem?, _, cx: WindowCx?)
					if choice and cx then
						tern.kv.set("interval", if choice.seconds == 10 then nil else choice.seconds)
						cx:toast("success", "CI polls every " .. choice.seconds .. " seconds")
					end
				end)
		end
	end)
end

tern.command({
	id = "open",
	title = "Open CI runs",
	icon = "rocket",
	run = function(cx: WindowCx)
		local focused = cx.session:focused()
		local from = if focused then cx.session:pane(focused) else nil
		local root = if repos_text() == "" then root_of(if from then from.cwd or "" else "") else nil
		for _, pane in cx.session:panes() do
			if string.sub(pane.title, 1, #TITLE) == TITLE and (root == nil or root_of(pane.cwd or "") == root) then
				cx.layout:focus(pane.pane)
				return
			end
		end
		if cx:new_block(KIND, nil, "tab") == nil then
			cx:toast("error", "CI is not loaded on this host", "Install the plugin where your panes run.")
		end
	end,
})

tern.command({
	id = "settings",
	title = "CI settings",
	icon = "settings",
	run = settings,
})
