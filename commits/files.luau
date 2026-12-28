--!strict
-- The files a commit changed, from `git show --raw --numstat --patch`, and the rows their list or folder tree shows.

export type File = {
	path: string,
	-- git's letter: A, M, D, R, C or T.
	kind: string,
	-- Lines added and removed; nil for a binary file.
	added: number?,
	removed: number?,
	patch: string?,
}

-- A row of the list: a file, or a folder with the number of files in it.
export type Row = { path: string, name: string, depth: number, file: File?, count: number }

-- numstat writes a rename as `a => b` or `dir/{a => b}/file`; the path after it.
local function new_path(path: string): string
	local before, after, rest = string.match(path, "^(.-){.- => (.-)}(.*)$")
	if before and after and rest then
		return (string.gsub(before .. after .. rest, "//", "/"))
	end
	return string.match(path, "^.- => (.*)$") or path
end

-- `stat` is the raw and numstat lines, `patch` the patch, which may be cut short.
local function parse(stat: string, patch: string): { File }
	local kinds: { [string]: string } = {}
	local files: { File } = {}
	for line in string.gmatch(stat, "[^\n]+") do
		local kind, paths = string.match(line, "^:[^\t]* (%a)%d*\t(.+)$")
		if kind and paths then
			kinds[string.match(paths, "([^\t]+)$") or paths] = kind
		else
			local added, removed, path = string.match(line, "^(%S+)\t(%S+)\t(.+)$")
			if added and removed and path then
				table.insert(files, { path = new_path(path), kind = "M", added = tonumber(added), removed = tonumber(removed) })
			end
		end
	end
	-- Each file's part of the patch starts at its `diff` line, which ends in the file's path.
	local parts: { { head: string, text: string } } = {}
	local from: number? = string.find(patch, "diff %-%-")
	while from do
		local till = string.find(patch, "\ndiff %-%-", from)
		local text = string.sub(patch, from, till or #patch)
		table.insert(parts, { head = string.match(text, "^[^\n]*") or "", text = text })
		from = if till then till + 1 else nil
	end
	for i, file in files do
		file.kind = kinds[file.path] or "M"
		local part = parts[i]
		if not (part and string.sub(part.head, -#file.path) == file.path) then
			part = nil :: any
			for _, p in parts do
				if string.sub(p.head, -#file.path - 1) == "/" .. file.path or string.sub(p.head, -#file.path - 1) == " " .. file.path then
					part = p
					break
				end
			end
		end
		file.patch = if part then part.text else nil
	end
	return files
end

local function list(files: { File }): { Row }
	local rows: { Row } = {}
	for _, file in files do
		table.insert(rows, { path = file.path, name = file.path, depth = 0, file = file, count = 1 })
	end
	return rows
end

type Folder = { path: string, folders: { [string]: Folder }, order: { string }, files: { File }, count: number }

local function folder(path: string): Folder
	return { path = path, folders = {}, order = {}, files = {}, count = 0 }
end

-- The files under their folders, folders first; folders holding a single folder share a row. `shut` holds the paths of
-- the folders whose files are left out.
local function tree(files: { File }, shut: { [string]: boolean }): { Row }
	local root = folder("")
	for _, file in files do
		local at = root
		for name in string.gmatch(string.match(file.path, "^(.*)/[^/]*$") or "", "[^/]+") do
			if not at.folders[name] then
				at.folders[name] = folder(if at.path == "" then name else at.path .. "/" .. name)
				table.insert(at.order, name)
			end
			at = at.folders[name]
			at.count += 1
		end
		table.insert(at.files, file)
	end
	local rows: { Row } = {}
	local function add(at: Folder, depth: number)
		table.sort(at.order)
		for _, name in at.order do
			local sub, label = at.folders[name], name
			while #sub.order == 1 and #sub.files == 0 do
				label ..= "/" .. sub.order[1]
				sub = sub.folders[sub.order[1]]
			end
			table.insert(rows, { path = sub.path, name = label, depth = depth, count = sub.count })
			if not shut[sub.path] then
				add(sub, depth + 1)
			end
		end
		for _, file in at.files do
			table.insert(rows, { path = file.path, name = string.match(file.path, "[^/]+$") or file.path, depth = depth, file = file, count = 1 })
		end
	end
	add(root, 0)
	return rows
end

return { parse = parse, list = list, tree = tree }
