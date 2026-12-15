--!strict
-- The window half: "Open CI runs" focuses the CI block already open in this session, or opens one in a tab of its
-- own, so the runs table and the selected run sit side by side at full width. Each open block polls GitHub, so one
-- per session is enough.

local KIND = "ci.runs"
local TITLE = "CI runs"

tern.command({
	id = "open",
	title = "Open CI runs",
	icon = "rocket",
	run = function(cx: WindowCx)
		for _, pane in cx.session:panes() do
			if string.sub(pane.title, 1, #TITLE) == TITLE then
				cx.layout:focus(pane.pane)
				return
			end
		end
		if cx:new_block(KIND, nil, "tab") == nil then
			cx:toast("error", "CI is not loaded on this host", "Install the plugin where your panes run.")
		end
	end,
})
