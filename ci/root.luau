--!strict
-- The folder whose repositories a block opened in `dir` lists: the outermost repository holding `dir`, so a nested
-- clone or submodule shows with the repository around it, else `dir` itself, so a plain folder of clones shows them
-- all. nil when `dir` is unknown.
return function(dir: string): string?
	if dir == "" then
		return nil
	end
	-- git, sh and Tern take "/" between a path's parts on Windows too.
	local start = string.gsub(if tern.runtime.os == "windows" then (string.gsub(dir, "\\", "/")) else dir, "/+$", "")
	local found: string? = nil
	local at = start
	while at ~= "" do
		if tern.fs.exists(at .. "/.git") then
			found = at
		end
		local parent = string.match(at, "^(.*)/[^/]*$")
		if parent == nil or parent == at then
			break
		end
		at = parent
	end
	-- A filesystem's root keeps its slash: "/", "D:/".
	return found or (if start == "" or string.sub(start, -1) == ":" then start .. "/" else start)
end
