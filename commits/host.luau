--!strict
-- The `log` block: the commits of every repository under the tab's folder in one list, newest first. A monorepo of
-- nested clones and submodules (a root repo, a server with its submodules, a client) reads as one history, and so
-- does a plain folder of clones.
--
-- Each repository's HEAD and its upstream are read with the local git on a timer, so commits on the upstream that
-- HEAD lacks show as "Not pulled" and commits HEAD has that the upstream lacks as "Not pushed". Only Fetch talks to
-- the remotes, and the authors' pictures come from GitHub and Gravatar. The selected commit's message, files and diff
-- show beside the list, and Show in Git (⏎) opens the commit in Tern's own git view of its repository.
--
-- It looks like Tern's git view: rows, graph, branch names and details have its sizes and colors (styles.css). The
-- list is drawn from plain elements, since Tern's table holds neither a graph nor pictures. One repository shows its
-- branches and merges; all of them together get a lane each.
--
-- Settings, kept in kv and changed with the palette's "Commits settings": `interval` (seconds between reads, 0 for
-- none; many repositories are read less often, see REPO_S), `per_repo` (commits read from each repository), `depth`
-- (how deep under the root nested repositories are looked for), `skip` (folder names never searched) and `hidden`
-- (repositories left out, by their label). The block writes the labels it found to `found`, for the settings to offer.
--
-- Keys: ↑/↓ (k/j) move, ⏎ shows in Git, / searches, p picks the repository, Tab/⇧Tab ([/]) switch to the next or
-- previous one, c copies the SHA, f fetches, r rereads.

local ui = tern.ui
local avatars = require("./avatars")
local changed = require("./files")
local graph = require("./graph")
local root_of = require("./root")

local DEFAULT_INTERVAL_S = 15
-- A read runs several git processes per repository: READS repositories are read at once, and reads are at least
-- REPO_S seconds per repository apart.
local READS = 6
local REPO_S = 2
local SCAN_S = 300
local DEFAULT_PER_REPO = 150
local DEFAULT_DEPTH = 4
local SHOWN_MAX = 400
local PATCH_MAX = 200 * 1024
local WIDE_COLS = 90
local DETAIL_COLS = 40
local SHORT = 7
local TITLE = "Commits"
local WINDOWS = tern.runtime.os == "windows"
-- Windows has no sh or find of its own: Git for Windows brings both, and its sh puts git, sed and head on PATH.
local GIT_HOME = (tern.getenv("ProgramFiles") or "C:/Program Files") .. "/Git"
local SH = if WINDOWS then GIT_HOME .. "/bin/sh.exe" else "/bin/sh"
local FIND = if WINDOWS then GIT_HOME .. "/usr/bin/find.exe" else "/usr/bin/find"
local TERN_EXES = if WINDOWS
	then { (tern.getenv("LOCALAPPDATA") or "") .. "/Programs/Tern/tern.com" }
	else { "/Applications/Tern.app/Contents/MacOS/tern", "/usr/local/bin/tern", "/opt/homebrew/bin/tern", "/usr/bin/tern" }
local ENV: { [string]: string } = {
	GIT_OPTIONAL_LOCKS = "0",
	GIT_TERMINAL_PROMPT = "0",
	GIT_SSH_COMMAND = "ssh -o BatchMode=yes -o ConnectTimeout=15",
}
if not WINDOWS then
	ENV.PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
end
-- Folders never searched for nested repositories.
local DEFAULT_SKIP = { "node_modules", ".build", "build", "dist", "target", "Library", "Temp", "obj", ".venv", "vendor", "Pods", "DerivedData" }
local SEP = string.char(31)

-- `path` with "/" between its parts, which git, sh and Tern also take on Windows.
local function norm(path: string): string
	return if WINDOWS then (string.gsub(path, "\\", "/")) else path
end

-- Settings ---------------------------------------------------------------------------------------------------

local function number_setting(key: string, default: number, min: number, max: number): number
	local v = tern.kv.get(key)
	return if type(v) == "number" and v >= min and v <= max then math.floor(v) else default
end

local function list_setting(key: string, default: { string }): { string }
	local v = tern.kv.get(key)
	if type(v) ~= "table" then
		return default
	end
	local out: { string } = {}
	for _, s in v do
		if type(s) == "string" and s ~= "" then
			table.insert(out, s)
		end
	end
	return out
end

local function interval_s(): number
	return number_setting("interval", DEFAULT_INTERVAL_S, 0, 3600)
end

local function per_repo(): number
	return number_setting("per_repo", DEFAULT_PER_REPO, 10, 5000)
end

local function depth(): number
	return number_setting("depth", DEFAULT_DEPTH, 1, 8)
end

-- The search settings as one string: a scan made with other settings is redone.
local function scan_key(): string
	return depth() .. "|" .. table.concat(list_setting("skip", DEFAULT_SKIP), ",") .. "|" .. table.concat(list_setting("hidden", {}), ",")
end

-- The first of `paths` that exists, else the first.
local function first_existing(paths: { string }): string
	for _, p in paths do
		if tern.fs.exists(p) then
			return p
		end
	end
	return paths[1]
end

-- The session daemon's socket, which `tern ctl` reaches a pane's window through: `$TERN_DAEMON_SOCKET`, else the
-- user's named pipe on Windows and `daemon.sock` in Tern's runtime or settings folder elsewhere.
local function daemon_socket(): string
	local set = tern.getenv("TERN_DAEMON_SOCKET")
	if set and set ~= "" then
		return set
	elseif WINDOWS then
		return "\\\\.\\pipe\\tern-" .. (tern.getenv("USERNAME") or "")
	end
	local home = tern.getenv("HOME") or ""
	local candidates: { string } = {}
	local runtime = tern.getenv("XDG_RUNTIME_DIR")
	if runtime and runtime ~= "" then
		table.insert(candidates, runtime .. "/tern/daemon.sock")
	end
	local config = tern.getenv("TERN_CONFIG_DIR")
	if config and config ~= "" then
		table.insert(candidates, config .. "/daemon.sock")
	end
	table.insert(candidates, home .. "/Library/Application Support/Tern/daemon.sock")
	table.insert(candidates, (tern.getenv("XDG_CONFIG_HOME") or (home .. "/.config")) .. "/tern/daemon.sock")
	return first_existing(candidates)
end

local function tern_exe(): string
	for _, p in TERN_EXES do
		if tern.fs.exists(p) then
			return p
		end
	end
	return "tern"
end

-- Ids of the nodes events come from; they follow the keys view() gives its nodes.
local PICKER_ID = "main.tools.repo"
local SPLIT_ID = "main.split"
local SEARCH_ID = "main.split.list.find"
local ROWS_ID = "main.split.list.rows.all"
-- The details' ids hold the commit's row, so the Path/Tree switch is known by its end.
local TREE_END = ".files.head.tree"

-- One repository's log: its branch, its upstream, and HEAD's and the upstream's commits, newest first, each ended by
-- a record separator.
local READ_LOG = [[
cd "$1" || exit 3
b=$(git symbolic-ref -q --short HEAD)
u=$(git rev-parse -q --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) || u=
printf 'B\037%s\037%s\n' "$b" "$u"
revs=HEAD
if [ -n "$u" ]; then
  git rev-list "HEAD..$u" -- | sed 's/^/I\x1f/'
  git rev-list "$u..HEAD" -- | sed 's/^/O\x1f/'
  revs="HEAD $u"
fi
printf '\036'
git log -n "$2" --no-color --decorate=full \
  --format='%H%x1f%P%x1f%an%x1f%ae%x1f%ct%x1f%D%x1f%s%x1f%<(160,trunc)%b%x1e' $revs --
]]

-- One commit: its header and file stat, a line of two record separators, then at most $3 bytes of its patch.
local READ_COMMIT = [[
cd "$1" || exit 3
git -c core.quotepath=off show --no-color -M --raw --numstat --format='%B%x1e' "$2" -- || exit 4
printf '\036\036\n'
git -c core.quotepath=off show --no-color -M --format= --patch "$2" -- | head -c "$3"
]]

type Repo = {
	-- Names the repository's rows, whatever its place in the list.
	id: number,
	path: string,
	name: string,
	label: string,
	branch: string?,
	upstream: string?,
	problem: string?,
	-- What the last read printed: the same again needs no work.
	log: string?,
}
-- A branch or tag on a commit. `remote` marks a local branch whose remote branch is on the same commit.
type Ref = { name: string, kind: "head" | "branch" | "remote" | "tag", remote: boolean }
type Commit = {
	key: string,
	row: string,
	repo: string,
	sha: string,
	short: string,
	parents: { string },
	author: string,
	email: string,
	time: number,
	-- The time and place the list sorts by: never later than the commit above it in its own repository's log, so a
	-- wrong clock can't put a commit below its parent.
	at: number,
	order: number,
	refs: { Ref },
	subject: string,
	summary: string,
	incoming: boolean,
	outgoing: boolean,
}
type Detail = {
	key: string,
	loading: boolean,
	body: string?,
	files: { changed.File },
	patch: string?,
	cut: boolean,
	error: string?,
	-- The whole message shows, the folders folded shut, and the one file whose diff shows.
	more: boolean,
	shut: { [string]: boolean },
	file: string?,
}
type State = {
	cx: BlockCx,
	root: string?,
	repos: { Repo },
	lastRepo: number,
	scanned: number?,
	scanning: boolean,
	commits: { [string]: { Commit } },
	shown: { Commit },
	rowKeys: { [string]: string },
	graph: graph.Graph,
	graphBlob: string?,
	faces: avatars.Faces,
	-- The list's rows as last built, and the one built as selected; nil after a change to what they show.
	rows: { [string]: Node }?,
	list: { Node },
	marked: string?,
	-- The day the dates were written for.
	day: string?,
	tab: string,
	-- The repository picker: open, the text typed into it and its highlighted entry.
	picking: boolean,
	pickQuery: string,
	pickActive: string?,
	-- The panes' shares, by the split's direction, once dragged.
	sizes: { [string]: { number } },
	-- Files as folders rather than paths.
	tree: boolean,
	query: string,
	searching: boolean,
	selected: string?,
	detail: Detail?,
	loading: boolean,
	pending: number,
	fresh: boolean,
	fetching: boolean,
	fetchProblem: string?,
	problem: string?,
	updated: number?,
	timer: TimerHandle?,
	repaint: TimerHandle?,
	-- The search settings the last scan used, so a change rescans.
	scanKey: string?,
}

local NO_GRAPH = graph.dots({})

-- A pane id survives a restart; the state object identifies this run of the block.
local running: { [number]: State } = {}

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

local function retire(state: State)
	if running[state.cx.pane] == state then
		running[state.cx.pane] = nil
	end
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	if state.repaint then
		state.repaint:cancel()
		state.repaint = nil
	end
	state.commits, state.shown, state.detail, state.rows, state.list = {}, {}, nil, nil, {}
end

-- Whether this run of the block still shows. Blocks get no close hook, so a callback that finds its pane gone
-- retires the state, and a restart's new state makes the old one's callbacks stop.
local function alive(state: State): boolean
	if running[state.cx.pane] ~= state then
		return false
	end
	for _, p in tern.pane.list() do
		if p.pane == state.cx.pane then
			return true
		end
	end
	retire(state)
	return false
end

local function sh(script: string, args: { string }, timeout_ms: number, done: (ProcessResult) -> ())
	local argv: { string } = { SH, "-c", script, "sh" }
	for _, a in args do
		table.insert(argv, a)
	end
	local ok, err = pcall(function()
		tern.process.run(argv, { env = ENV, timeout_ms = timeout_ms }, function(result: ProcessResult, _)
			done(result)
		end)
	end)
	if not ok then
		done({ status = -1, stdout = "", stderr = tostring(err), timed_out = false })
	end
end

local function first_line(text: string): string
	return string.match(text, "^%s*([^\n]*)") or ""
end

local function when(t: number): string
	if os.date("%Y-%m-%d", t) == os.date("%Y-%m-%d") then
		return os.date("%H:%M", t) :: string
	elseif os.date("%Y", t) == os.date("%Y") then
		return os.date("%b %d", t) :: string
	end
	return os.date("%b %d %Y", t) :: string
end

local function ago(t: number): string
	local s = math.max(0, os.time() - t)
	if s < 60 then
		return "just now"
	elseif s < 3600 then
		return s // 60 .. "m ago"
	elseif s < 86400 then
		return s // 3600 .. "h ago"
	elseif s < 7 * 86400 then
		return s // 86400 .. "d ago"
	elseif s < 30 * 86400 then
		return s // (7 * 86400) .. "w ago"
	elseif s < 365 * 86400 then
		return s // (30 * 86400) .. "mo ago"
	end
	return s // (365 * 86400) .. "y ago"
end

local function find_repo(state: State, path: string): Repo?
	for _, repo in state.repos do
		if repo.path == path then
			return repo
		end
	end
	return nil
end

local function find_commit(state: State, key: string?): Commit?
	if not key then
		return nil
	end
	local path, sha = string.match(key, "^(.*):(%x+)$")
	for _, c in state.commits[path or ""] or {} do
		if c.sha == sha then
			return c
		end
	end
	return nil
end

local function counts(state: State, path: string?): (number, number)
	local incoming, outgoing = 0, 0
	for p, list in state.commits do
		if path == nil or p == path then
			for _, c in list do
				if c.incoming then
					incoming += 1
				elseif c.outgoing then
					outgoing += 1
				end
			end
		end
	end
	return incoming, outgoing
end

-- Whether `c` is the commit its repository has checked out.
local function is_head(c: Commit): boolean
	return c.refs[1] ~= nil and c.refs[1].kind == "head"
end

-- Draws the graph of the shown commits. One repository's history has its branches; several get a lane each, in the
-- order they show up in the list; a search leaves dots, as the commits between its finds are missing.
local function redraw(state: State)
	local all = state.tab == "all"
	local lane_of: { [string]: number } = {}
	local lanes = 0
	local rows: { graph.Row } = {}
	for i, c in state.shown do
		if all and not lane_of[c.repo] then
			lane_of[c.repo] = lanes
			lanes += 1
		end
		rows[i] = {
			sha = c.sha,
			parents = c.parents,
			author = c.email,
			lane = lane_of[c.repo],
			linked = if all then is_head(c) else #c.refs > 0,
		}
	end
	state.graph = if state.query ~= "" then graph.dots(rows) elseif all then graph.lanes(rows) else graph.history(rows)
	state.graphBlob = if #rows > 0 then state.cx:blob(state.graph.svg, "image/svg+xml") else nil
	state.rows = nil
end

-- Looks for the pictures of the shown commits' authors, and draws the ones that come together.
local function find_faces(state: State)
	local seen: { [string]: boolean } = {}
	for _, c in state.shown do
		if not seen[c.email] then
			seen[c.email] = true
			local added = avatars.look_up(state.cx, sh, state.faces, c.repo, c.email, function()
				if not alive(state) or state.repaint then
					return
				end
				state.repaint = tern.timer(200, function()
					state.repaint = nil
					if alive(state) then
						state.rows = nil
						state.cx:render()
					end
				end)
			end)
			if added then
				state.rows = nil
			end
		end
	end
end

-- The commits the list shows: the tab's repositories, the search, newest first, capped.
local function refilter(state: State)
	local needle = string.lower(state.query)
	local all: { Commit } = {}
	for path, list in state.commits do
		if state.tab == "all" or state.tab == path then
			local repo = find_repo(state, path)
			local label = if repo then string.lower(repo.label) else ""
			for _, c in list do
				if needle == ""
					or string.find(string.lower(c.subject), needle, 1, true)
					or string.find(string.lower(c.author), needle, 1, true)
					or string.find(c.sha, needle, 1, true) == 1
					or string.find(label, needle, 1, true)
				then
					table.insert(all, c)
				end
			end
		end
	end
	table.sort(all, function(a: Commit, b: Commit): boolean
		if a.at ~= b.at then
			return a.at > b.at
		elseif a.repo ~= b.repo then
			return a.repo < b.repo
		end
		return a.order < b.order
	end)
	local shown: { Commit } = {}
	state.rowKeys = {}
	for i = 1, math.min(#all, SHOWN_MAX) do
		shown[i] = all[i]
		state.rowKeys[all[i].row] = all[i].key
	end
	state.shown = shown
	state.day = os.date("%x") :: string
	redraw(state)
	find_faces(state)
end

-- Reading ----------------------------------------------------------------------------------------------------

-- `text` is git's full decoration: `HEAD -> refs/heads/main, tag: refs/tags/v1, refs/remotes/origin/main`.
local function parse_refs(text: string): { Ref }
	local refs: { Ref } = {}
	local locals: { [string]: Ref } = {}
	local remotes: { string } = {}
	for _, item in string.split(text, ", ") do
		local head = string.match(item, "^HEAD %-> refs/heads/(.+)$") or (if item == "HEAD" then item else nil)
		local branch = string.match(item, "^refs/heads/(.+)$")
		local tag = string.match(item, "^tag: refs/tags/(.+)$")
		local remote = string.match(item, "^refs/remotes/(.+)$")
		if head or branch then
			local ref: Ref = { name = (head or branch) :: string, kind = if head then "head" else "branch", remote = false }
			locals[ref.name] = ref
			table.insert(refs, ref)
		elseif tag then
			table.insert(refs, { name = tag, kind = "tag", remote = false })
		elseif remote and not string.find(remote, "/HEAD$") then
			table.insert(remotes, remote)
		end
	end
	for _, remote in remotes do
		local ref = locals[string.match(remote, "^[^/]+/(.+)$") or ""]
		if ref then
			ref.remote = true
		else
			table.insert(refs, { name = remote, kind = "remote", remote = false })
		end
	end
	return refs
end

local function parse_log(repo: Repo, out: string): { Commit }
	local incoming: { [string]: boolean } = {}
	local outgoing: { [string]: boolean } = {}
	local commits: { Commit } = {}
	local records = string.split(out, "\30")
	for line in string.gmatch(records[1], "[^\n]+") do
		local f = string.split(line, SEP)
		local kind = f[1]
		if kind == "B" then
			repo.branch = if f[2] and f[2] ~= "" then f[2] else nil
			repo.upstream = if f[3] and f[3] ~= "" then f[3] else nil
		elseif kind == "I" and f[2] then
			incoming[f[2]] = true
		elseif kind == "O" and f[2] then
			outgoing[f[2]] = true
		end
	end
	local at = math.huge
	for i = 2, #records do
		local f = string.split(records[i], SEP)
		local sha = string.match(f[1], "%x+")
		if sha and #f >= 8 then
			local time = tonumber(f[5]) or 0
			at = math.min(at, time)
			table.insert(commits, {
				key = repo.path .. ":" .. sha,
				row = repo.id .. "-" .. string.sub(sha, 1, 16),
				repo = repo.path,
				sha = sha,
				short = string.sub(sha, 1, SHORT),
				parents = if f[2] ~= "" then string.split(f[2], " ") else {},
				author = f[3],
				email = f[4],
				time = time,
				at = at,
				order = i,
				refs = parse_refs(f[6]),
				subject = f[7],
				summary = string.match(f[8], "^%s*([^\n]-)%s*$") or first_line(f[8]),
				incoming = incoming[sha] == true,
				outgoing = outgoing[sha] == true,
			})
		end
	end
	return commits
end

local function select_commit(state: State, key: string?)
	state.selected = key
	local c = find_commit(state, key)
	if not c then
		state.detail = nil
		return
	end
	if state.detail and state.detail.key == c.key then
		return
	end
	local detail: Detail = { key = c.key, loading = true, files = {}, cut = false, more = false, shut = {} }
	state.detail = detail
	sh(READ_COMMIT, { c.repo, c.sha, tostring(PATCH_MAX) }, 20000, function(r: ProcessResult)
		if not alive(state) or state.detail ~= detail then
			return
		end
		detail.loading = false
		local message, rest = string.match(r.stdout, "^(.-)\30(.*)$")
		if r.status ~= 0 or not message then
			detail.error = first_line(r.stderr) ~= "" and first_line(r.stderr) or "git show failed"
			state.cx:render()
			return
		end
		local body = string.match(message, "^[^\n]*\n(.*)$")
		detail.body = if body then string.match(body, "^%s*(.-)%s*$") else nil
		local stat, patch = string.match(rest or "", "^(.-)\30\30\n(.*)$")
		detail.files = changed.parse(stat or "", patch or "")
		detail.patch = if patch and patch ~= "" then patch else nil
		detail.cut = patch ~= nil and #patch >= PATCH_MAX
		state.cx:render()
	end)
end

local function index_of(state: State): number
	for i, c in state.shown do
		if c.key == state.selected then
			return i
		end
	end
	return 0
end

-- Selects the commit at `to` in the list and scrolls to it.
local function move(state: State, to: number)
	local c = state.shown[math.clamp(to, 1, math.max(1, #state.shown))]
	select_commit(state, if c then c.key else nil)
	if c then
		state.cx:frame({ { "reveal", ROWS_ID .. "." .. c.row, "nearest" } })
	end
end

local function finish_read(state: State)
	state.loading = false
	state.updated = os.time()
	if state.fresh or state.day ~= os.date("%x") then
		state.fresh = false
		refilter(state)
	else
		find_faces(state)
	end
	state.cx:render()
	-- The selected commit is gone, or was kept from before a restart and not read yet.
	if state.detail == nil or find_commit(state, state.selected) == nil then
		move(state, math.max(1, index_of(state)))
		state.cx:render()
	end
end

local function read_logs(state: State)
	if not alive(state) or state.loading or #state.repos == 0 then
		return
	end
	state.loading = true
	local repos, last = state.repos, 0
	state.pending = #repos
	local function read_next()
		last += 1
		local repo = repos[last]
		if not repo then
			return
		end
		sh(READ_LOG, { repo.path, tostring(per_repo()) }, 20000, function(r: ProcessResult)
			if not alive(state) then
				return
			end
			if r.status == 0 or r.stdout ~= "" then
				repo.problem = nil
				if repo.log ~= r.stdout or not state.commits[repo.path] then
					repo.log = r.stdout
					state.commits[repo.path] = parse_log(repo, r.stdout)
					state.fresh = true
				end
			else
				repo.problem = if r.timed_out then "git took too long" else first_line(r.stderr)
			end
			state.pending -= 1
			if state.pending <= 0 then
				finish_read(state)
			else
				read_next()
			end
		end)
	end
	for _ = 1, READS do
		read_next()
	end
end

local function label_of(root: string, path: string): (string, string)
	if path == root then
		local name = string.match(root, "[^/]+$") or root
		return name, name
	end
	local rel = string.gsub(string.sub(path, #root + 1), "^/", "")
	return rel, string.match(rel, "[^/]+$") or rel
end

-- Finds the repositories under the root (the root first), then reads their logs.
local function scan(state: State)
	local root = state.root
	if not root or state.scanning then
		return
	end
	state.scanning = true
	local skip = list_setting("skip", DEFAULT_SKIP)
	state.scanKey = scan_key()
	local argv: { string } = { FIND, root, "-maxdepth", tostring(depth()) }
	if #skip > 0 then
		table.insert(argv, "(")
		for i, name in skip do
			if i > 1 then
				table.insert(argv, "-o")
			end
			table.insert(argv, "-name")
			table.insert(argv, name)
		end
		for _, arg in { ")", "-prune", "-o" } do
			table.insert(argv, arg)
		end
	end
	for _, arg in { "-name", ".git", "-print" } do
		table.insert(argv, arg)
	end
	tern.process.run(argv, { timeout_ms = 15000 }, function(result: ProcessResult, _)
		if not alive(state) then
			return
		end
		state.scanning = false
		state.scanned = os.time()
		local paths: { string } = {}
		for line in string.gmatch(result.stdout, "[^\n]+") do
			local dir = string.match(line, "^(.*)/%.git$")
			if dir then
				table.insert(paths, dir)
			end
		end
		table.sort(paths, function(a: string, b: string): boolean
			if a == root then
				return true
			elseif b == root then
				return false
			end
			return a < b
		end)
		local hidden = list_setting("hidden", {})
		local times: { [string]: number } = {}
		for _, path in paths do
			local _, label = label_of(root, path)
			times[label] = (times[label] or 0) + 1
		end
		local found: { string } = {}
		local repos: { Repo } = {}
		for _, path in paths do
			local name, label = label_of(root, path)
			-- Clones that share a folder name go by their path, so each can be told apart and hidden alone.
			if times[label] > 1 then
				label = name
			end
			table.insert(found, label)
			if not table.find(hidden, label) then
				local repo = find_repo(state, path)
				if not repo then
					state.lastRepo += 1
					repo = { id = state.lastRepo, path = path, name = name, label = label }
				end
				repo.label = label
				table.insert(repos, repo)
			end
		end
		-- What "Commits settings" offers to hide: this scan's repositories, plus those hidden in other folders.
		local offered = table.clone(found)
		for _, label in hidden do
			if not table.find(offered, label) then
				table.insert(offered, label)
			end
		end
		local before = tern.kv.get("found")
		if type(before) ~= "table" or table.concat(before, "\n") ~= table.concat(offered, "\n") then
			tern.kv.set("found", offered)
		end
		state.repos = repos
		-- Names and the set of repositories can change without a log changing.
		state.fresh = true
		for path in state.commits do
			if not find_repo(state, path) then
				state.commits[path] = nil
			end
		end
		if state.tab ~= "all" and not find_repo(state, state.tab) then
			state.tab = "all"
		end
		if #repos == 0 then
			state.problem = if result.timed_out
				then "Looking for repositories in " .. root .. " took over 15 seconds. Open Commits in a folder closer to them."
				else "No git repository in " .. root
			state.cx:render()
			return
		end
		state.problem = nil
		read_logs(state)
	end)
end

local function refresh(state: State)
	if state.scanned == nil or os.time() - state.scanned >= SCAN_S or state.scanKey ~= scan_key() then
		scan(state)
	else
		read_logs(state)
	end
end

local function poll(state: State)
	if not alive(state) or state.timer then
		return
	end
	local seconds = interval_s()
	-- With reads off, the timer only checks every 30 s whether they were turned back on.
	state.timer = tern.timer((if seconds > 0 then math.max(seconds, #state.repos * REPO_S) else 30) * 1000, function()
		if not alive(state) then
			return
		end
		state.timer = nil
		if interval_s() > 0 then
			refresh(state)
		end
		poll(state)
	end)
end

-- Fetches every repository's default remote, one after another, then rereads the logs.
local function fetch_all(state: State)
	if state.fetching or #state.repos == 0 then
		return
	end
	state.fetching, state.fetchProblem = true, nil
	local script = 'for r in "$@"; do git -C "$r" fetch -q 2>&1 | sed "s|^|$(basename "$r"): |"; done'
	local args: { string } = {}
	for _, repo in state.repos do
		table.insert(args, repo.path)
	end
	sh(script, args, 180000, function(r: ProcessResult)
		if not alive(state) then
			return
		end
		state.fetching = false
		local problem = first_line(r.stdout .. r.stderr)
		state.fetchProblem = if r.timed_out then "Fetch took over 3 minutes" elseif problem ~= "" then problem else nil
		read_logs(state)
		state.cx:render()
	end)
end

-- Git blocks in the tab of pane `pane`, as `tern ls --json` lists them: { id, repo }.
local function git_blocks_beside(out: string, pane: number): { { id: number, repo: string } }
	local ok, listing = pcall(tern.json.decode, out)
	local found: { { id: number, repo: string } } = {}
	if not ok or type(listing) ~= "table" then
		return found
	end
	for _, session in listing.sessions or {} do
		for _, tab in session.tabs or {} do
			local mine = false
			for _, b in tab.blocks or {} do
				if b.id == pane then
					mine = true
				end
			end
			if mine then
				for _, b in tab.blocks or {} do
					if type(b.git) == "string" and type(b.id) == "number" then
						table.insert(found, { id = b.id, repo = norm(b.git) })
					end
				end
			end
		end
	end
	return found
end

-- Opens the commit in Tern's git view of its repository (a git block beside this one) and selects it there. A git
-- block of another repository in this tab closes first, so one git view sits beside the list. The block runs in
-- the daemon, outside any pane, so `tern ctl` gets the daemon's socket and this block's pane to find its window,
-- as a shell in a pane does.
local function show_in_git(state: State, c: Commit?)
	if not c then
		return
	end
	local exe = tern_exe()
	local env = table.clone(ENV)
	env.TERN_PANE = tostring(state.cx.pane)
	env.TERN_PANE_SOCKET = daemon_socket()
	local function failed(r: ProcessResult): boolean
		return r.status ~= 0 or string.find(r.stdout, '"ok":false', 1, true) ~= nil
	end
	local function open()
		tern.process.run({ exe, "ctl", "git", "open", c.repo }, { env = env, timeout_ms = 30000 }, function(r: ProcessResult, _)
			if failed(r) then
				state.cx:toast("error", "Could not open Git for " .. c.repo, first_line(r.stdout .. r.stderr))
				return
			end
			-- `git wait` lets a new block load its graph, so the commit is there to select.
			tern.process.run({ exe, "ctl", "git", "wait" }, { env = env, timeout_ms = 30000 }, function(_, _)
				tern.process.run({ exe, "ctl", "git", "select", c.sha }, { env = env, timeout_ms = 30000 }, function(s: ProcessResult, _)
					if failed(s) then
						state.cx:toast("warning", "Git opened, but its graph does not list " .. c.short, first_line(s.stdout .. s.stderr))
					end
				end)
			end)
		end)
	end
	local ok = pcall(function()
		tern.process.run({ exe, "ls", "--json" }, { env = env, timeout_ms = 15000 }, function(r: ProcessResult, _)
			local stale: { string } = {}
			for _, b in git_blocks_beside(r.stdout, state.cx.pane) do
				if b.repo ~= c.repo then
					table.insert(stale, tostring(b.id))
				end
			end
			if #stale == 0 then
				open()
				return
			end
			local argv: { string } = { SH, "-c", 'exe="$1"; shift; for id in "$@"; do "$exe" close "$id"; done', "sh", exe }
			for _, id in stale do
				table.insert(argv, id)
			end
			tern.process.run(argv, { env = env, timeout_ms = 15000 }, function(_, _)
				open()
			end)
		end)
	end)
	if not ok then
		state.cx:toast("error", "Could not start Tern's control command", exe)
	end
end

-- View -------------------------------------------------------------------------------------------------------

local el = ui.el

local FILE_KINDS = { A = "added", M = "modified", D = "deleted", R = "renamed", C = "copied", T = "retyped" }
local FILE_ORDER = { "A", "M", "D", "R", "C", "T" }
-- Classes of styles.css reach this lane; a wider graph runs past its column's edge.
local LANES_MAX = 26

local function icon(key: string, name: string): Node
	return ui.node("icon", { key = key, name = name })
end

local function icon_button(key: string, name: string, title: string, act: string, busy: boolean?): Node
	return ui.node("button", {
		key = key,
		icon = name,
		variant = "quiet",
		size = "sm",
		title = title,
		busy = busy == true,
		actions = { click = act },
	})
end

-- The author's picture, else their initials. An `avatar` can hold a picture too, but loses it when the window restarts.
local function face(state: State, c: Commit, size: "xs" | "md"): Node
	local blob = state.faces[string.lower(c.email)]
	return el("span", { key = "face", class = "cm-pic " .. size, title = c.author .. " <" .. c.email .. ">" }, {
		if blob
			then ui.node("image", { key = "pic", blob = blob, alt = c.author })
			else ui.node("avatar", { key = "initials", text = c.author, seed = c.email, size = size }),
	})
end

local REF_ICONS = { head = "check", branch = "branch", remote = "globe", tag = "tag" }

local function chip(key: string, ref: Ref, label: string): Node
	local parts = { icon("ic", REF_ICONS[ref.kind]), el("span", { key = "nm", class = "nm", text = label }) }
	if ref.remote then
		table.insert(parts, icon("rb", "globe"))
	end
	return el("span", { key = key, class = "cm-chip " .. ref.kind, title = ref.name .. (if ref.remote then ", also on the remote" else "") }, parts)
end

-- "Not pulled" or "Not pushed" before a commit's message; nil when both sides have it.
local function sync_pill(c: Commit): Node?
	if c.incoming then
		return el("span", { key = "sync", class = "cm-sync in", text = "Not pulled" })
	elseif c.outgoing then
		return el("span", { key = "sync", class = "cm-sync out", text = "Not pushed" })
	end
	return nil
end

local ALL_LABEL = "All repositories"

-- The picker's value: a repository's label, since the picker shows a value as it is once typing hides its option.
local function tab_label(state: State): string
	local repo = if state.tab ~= "all" then find_repo(state, state.tab) else nil
	return if repo then repo.label else ALL_LABEL
end

-- The options of the repository picker that match what is typed into it.
local function pick_options(state: State): { any }
	local needle = string.lower(state.pickQuery)
	local options: { any } = {}
	local function offer(option: any)
		if needle == "" or string.find(string.lower(option.value), needle, 1, true) then
			table.insert(options, option)
		end
	end
	offer({ value = ALL_LABEL, icon = "layers", detail = tostring(#state.repos) })
	for _, repo in state.repos do
		local incoming, outgoing = counts(state, repo.path)
		local facts: { string } = {}
		if incoming > 0 then
			table.insert(facts, incoming .. " not pulled")
		end
		if outgoing > 0 then
			table.insert(facts, outgoing .. " not pushed")
		end
		offer({
			value = repo.label,
			icon = "folder",
			detail = if #facts > 0 then table.concat(facts, ", ") else repo.branch,
		})
	end
	return options
end

-- The bar over the list: which repository shows and its branch, Fetch and Reread, and what is out of step.
local function tools(state: State): Node
	local repo = if state.tab ~= "all" then find_repo(state, state.tab) else nil
	local parts: { Node } = {
		ui.node("select", {
			key = "repo",
			variant = "quiet",
			size = "sm",
			search = true,
			value = tab_label(state),
			options = pick_options(state),
			open = state.picking,
			active = state.pickActive or tab_label(state),
			query = state.pickQuery,
			total = #state.repos + 1,
			placeholder = "Find a repository…",
			aria = "Repository",
			title = "Switch repository  p, or Tab for the next one",
		}),
	}
	if repo and repo.branch then
		table.insert(parts, el("span", { key = "branch", class = "cm-branch", title = if repo.upstream then "Follows " .. repo.upstream else "Has no upstream" }, {
			icon("ic", "branch"),
			el("span", { key = "nm", class = "nm", text = repo.branch }),
		}))
	end
	table.insert(parts, icon_button("fetch", "repeat", "Fetch every repository  f", "fetch", state.fetching))
	table.insert(parts, icon_button("refresh", "history", "Read the repositories again  r", "refresh", state.loading))

	local incoming, outgoing = counts(state, if repo then repo.path else nil)
	local notes: { Node } = {}
	local function note(key: string, tone: string, text: string)
		table.insert(notes, el("span", { key = key, class = "cm-note " .. tone, text = text, title = text }))
	end
	if state.fetchProblem then
		note("fetch", "bad", "Fetch: " .. state.fetchProblem)
	end
	for _, r in state.repos do
		if r.problem and (repo == nil or repo == r) then
			note("p" .. r.id, "warn", r.label .. ": " .. r.problem)
		end
	end
	if incoming > 0 then
		note("in", "in", incoming .. " not pulled")
	end
	if outgoing > 0 then
		note("out", "warn", outgoing .. " not pushed")
	end
	local shown = if #state.shown >= SHOWN_MAX then "newest " .. SHOWN_MAX .. " commits" elseif #state.shown == 1 then "1 commit" else #state.shown .. " commits"
	note("shown", "", shown .. (if state.updated then ", read " .. os.date("%H:%M", state.updated) else ""))
	table.insert(parts, el("div", { key = "notes", class = "cm-notes" }, notes))
	return el("div", { key = "tools", class = "cm-tools" }, parts)
end

-- What a row's first column holds: its repository in the list of all of them, else the branches and tags on it.
local function row_names(state: State, c: Commit): { Node }
	if state.tab == "all" then
		local repo = find_repo(state, c.repo)
		local label = if repo then repo.label else c.repo
		if is_head(c) then
			return { chip("r1", c.refs[1], label), el("span", { key = "link", class = "cm-link" }) }
		end
		return { el("span", { key = "name", class = "cm-repo", text = label }) }
	elseif #c.refs == 0 then
		return {}
	end
	local names: { Node } = { chip("r1", c.refs[1], c.refs[1].name) }
	if #c.refs > 1 then
		local rest: { string } = {}
		for i = 2, #c.refs do
			table.insert(rest, c.refs[i].name)
		end
		table.insert(names, el("span", { key = "more", class = "cm-chip more", text = "+" .. #rest, title = table.concat(rest, "\n") }))
	end
	table.insert(names, el("span", { key = "link", class = "cm-link" }))
	return names
end

local ROW_MENU = {
	{ id = "show-in-git", label = "Show in Git", icon = "commit" },
	{ id = "copy-sha", label = "Copy SHA", icon = "copy" },
}

local function row_class(state: State, i: number, c: Commit): string
	return "cm-row l" .. state.graph.lane[i] % 10 .. (if c.key == state.selected then " sel" else "")
end

local function row_node(state: State, i: number, c: Commit): Node
	local lane = state.graph.lane[i]
	local message: { Node } = {}
	local sync = sync_pill(c)
	if sync then
		table.insert(message, sync)
	end
	table.insert(message, el("span", { key = "subject", class = "cm-subj", text = c.subject }))
	if c.summary ~= "" then
		table.insert(message, el("span", { key = "summary", class = "cm-sum", text = c.summary }))
	end
	local on_lane: { Node } = {}
	if state.graph.face[i] and lane < LANES_MAX then
		on_lane[1] = el("span", { key = "at", class = "cm-face cm-i" .. lane }, { face(state, c, "xs") })
	end
	return el("div", {
		key = c.row,
		class = row_class(state, i, c),
		attrs = { role = "option" },
		actions = { click = "select", dblclick = "activate", menu = ROW_MENU },
	}, {
		el("div", { key = "names", class = "cm-c cm-names" }, row_names(state, c)),
		el("div", { key = "lanes", class = "cm-c cm-lanes" }, on_lane),
		el("div", { key = "message", class = "cm-c cm-msg" }, message),
		el("div", { key = "author", class = "cm-c cm-author" }, { face(state, c, "xs"), el("span", { key = "nm", class = "nm", text = c.author }) }),
		el("div", { key = "date", class = "cm-c cm-date", text = when(c.time), title = os.date("%b %d, %Y, %H:%M", c.time) }),
		el("div", { key = "sha", class = "cm-c cm-sha", text = c.short }),
	})
end

-- The list's rows, kept between renders: a move of the selection only changes the two rows it concerns.
local function row_nodes(state: State): { Node }
	local rows = state.rows
	if not rows then
		rows = {}
		state.list = {}
		for i, c in state.shown do
			local node = row_node(state, i, c)
			state.list[i] = node
			rows[c.key] = node
		end
		state.rows = rows
	elseif state.marked ~= state.selected then
		for i, c in state.shown do
			if c.key == state.marked or c.key == state.selected then
				with(rows[c.key], { class = row_class(state, i, c) })
			end
		end
	end
	state.marked = state.selected
	return state.list
end

local function commit_list(state: State): Node
	local g = state.graph
	local function head(name: string, text: string): Node
		return el("div", { key = name, class = "cm-h cm-" .. name, text = text })
	end
	local body: { Node } = {}
	if #state.shown == 0 then
		body[1] = ui.node("empty", {
			key = "none",
			icon = "search",
			title = if state.query ~= "" then "No commit matches " .. state.query else "No commits",
			text = if state.query ~= "" then "Search looks at messages, authors, SHAs and repository names" else nil,
		})
	else
		-- The graph lies over the rows, so its lines run on from one row to the next.
		local all = table.clone(row_nodes(state))
		table.insert(all, el("div", { key = "graph", class = "cm-graph" }, {
			ui.node("image", { key = "svg", blob = state.graphBlob, w = g.width, h = g.height, alt = "Commit graph" }),
		}))
		body[1] = el("div", { key = "all", class = "cm-rows", attrs = { role = "listbox" } }, all)
	end
	return el("div", { key = "list", class = "cm-list cm-p" .. g.pitch .. " cm-n" .. math.min(g.lanes, LANES_MAX) }, {
		ui.node("input", {
			key = "find",
			role = "commits.find",
			text = state.query,
			cursor = #state.query,
			placeholder = "Find commits",
			title = "Find commits  /",
			icon = "search",
			clear = true,
		}),
		el("div", { key = "head", class = "cm-head" }, {
			head("names", if state.tab == "all" then "Repository" else "Branch / Tag"),
			head("lanes", "Graph"),
			head("msg", "Commit message"),
			head("author", "Author"),
			head("date", "Date"),
			head("sha", "SHA"),
		}),
		ui.node("scroll", { key = "rows", role = "commits.rows", grow = 1 }, body),
	})
end

local function changed_lines(added: number, removed: number): { Node }
	local parts: { Node } = {}
	if added > 0 then
		table.insert(parts, el("span", { key = "a", class = "a", text = "+" .. added }))
	end
	if removed > 0 then
		table.insert(parts, el("span", { key = "d", class = "d", text = "−" .. removed }))
	end
	return parts
end

local function file_row(state: State, d: Detail, row: changed.Row): Node
	local deep = " cm-d" .. math.min(row.depth, 9)
	local file = row.file
	if not file then
		return el("div", { key = "d:" .. row.path, class = "cm-frow folder" .. deep, title = row.path, actions = { click = "folder=" .. row.path } }, {
			icon("chev", if d.shut[row.path] then "chev-r" else "chev"),
			icon("ic", if d.shut[row.path] then "folder" else "folder-open"),
			el("span", { key = "nm", class = "nm", text = row.name }),
			el("span", { key = "n", class = "n", text = tostring(row.count) }),
		})
	end
	local stat = if file.added then changed_lines(file.added, file.removed or 0) else { el("span", { key = "bin", text = "binary" }) }
	return el("div", {
		key = "f:" .. row.path,
		class = "cm-frow" .. deep .. (if d.file == file.path then " sel" else ""),
		title = file.path .. (if d.file == file.path then "\nClick for the diff of every file" else "\nClick for only its diff"),
		actions = { click = "file=" .. file.path },
	}, {
		el("span", { key = "st", class = "cm-st " .. file.kind, text = file.kind, title = FILE_KINDS[file.kind] }),
		el("span", { key = "nm", class = "nm", text = row.name }),
		el("span", { key = "stat", class = "cm-stat" }, stat),
	})
end

local function files_section(state: State, d: Detail): Node
	local kinds: { [string]: number } = {}
	local added, removed = 0, 0
	for _, file in d.files do
		kinds[file.kind] = (kinds[file.kind] or 0) + 1
		added += file.added or 0
		removed += file.removed or 0
	end
	local facts: { Node } = {}
	for _, kind in FILE_ORDER do
		if kinds[kind] then
			table.insert(facts, el("span", { key = kind, class = "k " .. kind }, {
				el("b", { key = "n", text = tostring(kinds[kind]) }),
				el("span", { key = "t", text = " " .. FILE_KINDS[kind] }),
			}))
		end
	end
	table.insert(facts, el("span", { key = "stat", class = "cm-stat" }, changed_lines(added, removed)))
	local rows: { Node } = {}
	for _, row in if state.tree then changed.tree(d.files, d.shut) else changed.list(d.files) do
		table.insert(rows, file_row(state, d, row))
	end
	return el("div", { key = "files", class = "cm-sec cm-files" }, {
		el("div", { key = "head", class = "cm-fhead" }, {
			el("span", { key = "t", class = "t", text = "Files" }),
			el("span", { key = "n", class = "cm-pill", text = tostring(#d.files) }),
			ui.node("tabs", {
				key = "tree",
				role = "commits.tree",
				variant = "segmented",
				active = if state.tree then "tree" else "path",
				items = { { id = "path", label = "Path", icon = "list" }, { id = "tree", label = "Tree", icon = "tree" } },
			}),
		}),
		el("div", { key = "facts", class = "cm-facts" }, facts),
		el("div", { key = "rows", class = "cm-frows" }, rows),
	})
end

-- The diff of the picked file, else of every file.
local function diff_section(d: Detail): Node
	local parts: { Node } = {}
	local text, path = d.patch, nil :: string?
	for _, file in d.files do
		if file.path == d.file then
			text, path = file.patch, file.path
		end
	end
	if text then
		table.insert(parts, with(ui.diff(text, path), { key = "diff" }))
	elseif not path then
		table.insert(parts, el("div", { key = "none", class = "cm-quiet", text = "No changes of its own (a merge, or an empty commit)" }))
	elseif not d.cut then
		table.insert(parts, el("div", { key = "none", class = "cm-quiet", text = "No diff of its own for this file" }))
	end
	if d.cut then
		table.insert(parts, el("div", { key = "cut", class = "cm-quiet", text = "The diff stops at " .. PATCH_MAX // 1024 .. " KB here. Show in Git has all of it." }))
	end
	return el("div", { key = "diff", class = "cm-sec cm-diff" }, parts)
end

-- Longer messages fold to the height styles.css gives `.cut`.
local function is_long(body: string): boolean
	local _, breaks = string.gsub(body, "\n", "")
	return breaks >= 10 or #body > 480
end

local function detail_view(state: State): Node
	local c = find_commit(state, state.selected)
	local d = state.detail
	if not c or not d then
		return el("div", { key = "detail", class = "cm-detail" }, { ui.node("empty", { key = "none", icon = "commit", title = "No commit selected" }) })
	end
	local repo = find_repo(state, c.repo)
	local lane = "l0"
	for i, shown in state.shown do
		if shown.key == c.key then
			lane = "l" .. state.graph.lane[i] % 10
			break
		end
	end

	local names: { Node } = { el("span", { key = "repo", class = "cm-chip repo", title = c.repo }, {
		icon("ic", "folder"),
		el("span", { key = "nm", class = "nm", text = if repo then repo.name else c.repo }),
	}) }
	for i, ref in c.refs do
		table.insert(names, chip("r" .. i, ref, ref.name))
	end
	local sync = sync_pill(c)
	if sync then
		sync.p.title = if c.incoming
			then "On " .. (repo and repo.upstream or "the upstream") .. ", not in your checkout yet"
			else "Only in your checkout"
		table.insert(names, sync)
	end
	local message: { Node } = {
		el("div", { key = "names", class = "cm-chips" }, names),
		el("div", { key = "subject", class = "cm-subject", text = c.subject }),
	}
	if d.body and d.body ~= "" then
		local long = is_long(d.body)
		table.insert(message, el("div", { key = "body", class = "cm-body" .. (if long and not d.more then " cut" else ""), text = d.body }))
		if long then
			table.insert(message, el("div", { key = "more", class = "cm-more", text = if d.more then "Show less" else "Show more", actions = { click = "more" } }))
		end
	end

	local parents: { Node } = {}
	for i, parent in c.parents do
		table.insert(parents, el("span", { key = "p" .. i, class = "cm-parent", title = "Go to " .. parent, actions = { click = "parent=" .. parent } }, {
			icon("ic", "commit"),
			el("span", { key = "t", text = string.sub(parent, 1, SHORT) }),
		}))
	end
	local facts: { Node } = {
		el("div", { key = "sha", class = "cm-kv" }, {
			el("span", { key = "k", class = "k", text = "SHA" }),
			el("span", { key = "v", class = "v", text = c.sha }),
			icon_button("copy", "copy", "Copy SHA  c", "copy-sha"),
		}),
	}
	if #parents > 0 then
		table.insert(facts, el("div", { key = "parents", class = "cm-kv" }, {
			el("span", { key = "k", class = "k", text = if #parents > 1 then "Parents" else "Parent" }),
			el("span", { key = "v", class = "v chips" }, parents),
		}))
	end

	local sections: { Node } = {
		el("div", { key = "message", class = "cm-sec" }, message),
		el("div", { key = "who", class = "cm-sec cm-who" }, {
			face(state, c, "md"),
			el("div", { key = "text", class = "cm-whom" }, {
				el("div", { key = "nm", class = "nm" }, {
					el("b", { key = "n", text = c.author }),
					el("span", { key = "e", text = c.email }),
				}),
				el("div", { key = "when", class = "when", text = os.date("%b %d, %Y · %H:%M", c.time) .. " · " .. ago(c.time) }),
			}),
		}),
		el("div", { key = "facts", class = "cm-sec" }, facts),
	}
	if d.loading then
		table.insert(sections, el("div", { key = "loading", class = "cm-sec" }, { ui.node("skeleton", { key = "rows", variant = "rows" }) }))
	elseif d.error then
		table.insert(sections, el("div", { key = "error", class = "cm-sec" }, { ui.text({ ui.span(d.error, "error") }) }))
	else
		if #d.files > 0 then
			table.insert(sections, files_section(state, d))
		end
		table.insert(sections, diff_section(d))
	end
	return el("div", { key = "detail", class = "cm-detail " .. lane }, {
		el("div", { key = "head", class = "cm-dhead" }, {
			icon("ic", "commit"),
			el("span", { key = "t", class = "t", text = "Commit" }),
			el("span", { key = "sha", class = "cm-pill", text = c.short }),
			ui.button("Show in Git", { key = "git", variant = "quiet", size = "sm", icon = "open", keys = { "enter" }, actions = { click = "show-in-git" } }),
		}),
		ui.node("scroll", { key = "c" .. c.row, role = "commits.detail", grow = 1 }, sections),
	})
end

-- Block ------------------------------------------------------------------------------------------------------

local function show_tab(state: State, tab: string)
	state.tab = tab
	refilter(state)
	-- The new list's rows have to be drawn before one can be scrolled to.
	state.cx:render()
	move(state, math.max(1, index_of(state)))
end

local function switch_tab(state: State, step: number)
	local tabs = { "all" }
	for _, repo in state.repos do
		table.insert(tabs, repo.path)
	end
	local at = table.find(tabs, state.tab) or 1
	show_tab(state, tabs[(at - 1 + step) % #tabs + 1])
end

local function set_query(state: State, query: string)
	state.query = query
	refilter(state)
	if index_of(state) == 0 then
		move(state, 1)
	end
end

local function focus_search(state: State, on: boolean)
	state.searching = on
	state.cx:frame({ { "focus", if on then SEARCH_ID else tern.json.null } })
end

local function without_last(text: string): string
	return (string.gsub(text, "[%z\1-\127\194-\244][\128-\191]*$", ""))
end

local function open_picker(state: State, open: boolean)
	state.picking, state.pickQuery, state.pickActive = open, "", nil
end

local function pick(state: State, label: string)
	for _, repo in state.repos do
		if repo.label == label then
			show_tab(state, repo.path)
			return
		end
	end
	show_tab(state, "all")
end

-- A key while the repository picker is open.
local function pick_key(state: State, key: Key): boolean
	local options = pick_options(state)
	local at = 0
	for i, option in options do
		if option.value == (state.pickActive or tab_label(state)) then
			at = i
		end
	end
	if key.name == "escape" then
		open_picker(state, false)
	elseif key.name == "enter" then
		open_picker(state, false)
		if options[at] then
			pick(state, options[at].value)
		end
	elseif key.name == "up" or key.name == "down" then
		local option = options[math.clamp(at + (if key.name == "up" then -1 else 1), 1, math.max(1, #options))]
		state.pickActive = if option then option.value else nil
	elseif key.name == "backspace" or (key.text and key.text ~= "") then
		state.pickQuery = if key.name == "backspace" then without_last(state.pickQuery) else state.pickQuery .. key.text :: string
		local first = pick_options(state)[1]
		state.pickActive = if first then first.value else nil
	else
		return false
	end
	return true
end

tern.block.define("log", {
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): State
		local previous = running[cx.pane]
		if previous then
			retire(previous)
		end
		local kept: any = if type(saved) == "table" then saved else {}
		local start = args[1] or (if type(kept.root) == "string" then kept.root else nil) or cx.cwd or ""
		local state: State = {
			cx = cx,
			root = root_of(start),
			repos = {},
			lastRepo = 0,
			scanned = nil,
			scanning = false,
			commits = {},
			shown = {},
			rowKeys = {},
			graph = NO_GRAPH,
			graphBlob = nil,
			faces = {},
			rows = nil,
			list = {},
			marked = nil,
			day = nil,
			tab = if type(kept.tab) == "string" then kept.tab else "all",
			picking = false,
			pickQuery = "",
			pickActive = nil,
			sizes = if type(kept.sizes) == "table" then kept.sizes else {},
			tree = kept.tree ~= false,
			query = if type(kept.query) == "string" then kept.query else "",
			searching = false,
			selected = if type(kept.selected) == "string" then kept.selected else nil,
			detail = nil,
			loading = false,
			pending = 0,
			fresh = false,
			fetching = false,
			fetchProblem = nil,
			problem = nil,
			updated = nil,
			timer = nil,
			repaint = nil,
		}
		running[cx.pane] = state
		if state.root then
			scan(state)
			poll(state)
		else
			state.problem = "Tern does not know this tab's folder. Open Commits from a tab that shows one."
		end
		return state
	end,

	title = function(state: State): string?
		local incoming = counts(state, nil)
		return if incoming > 0 then TITLE .. " · " .. incoming .. " not pulled" else TITLE
	end,

	view = function(state: State, cx: BlockCx): BlockView
		local parts: { Node }
		if state.problem then
			parts = {
				ui.node("empty", { key = "problem", tone = "warning", title = "Nothing to show", text = state.problem }, {
					ui.button("Look again", { key = "again", icon = "repeat", keys = { "r" }, actions = { click = "refresh" } }),
				}),
			}
		elseif next(state.commits) == nil then
			parts = { el("div", { key = "reading", class = "cm-reading" }, { ui.node("shimmer", { key = "text", text = "Reading the repositories…" }) }) }
		else
			local dir = if cx.cols >= WIDE_COLS then "row" else "col"
			-- Side by side, the details start as wide as the git view's.
			local share = math.clamp(DETAIL_COLS / cx.cols, 0.2, 0.45)
			parts = {
				tools(state),
				ui.node("split", {
					key = "split",
					role = "commits.split",
					grow = 1,
					dir = dir,
					sizes = state.sizes[dir] or (if dir == "row" then { 1 - share, share } else { 0.55, 0.45 }),
					min = if dir == "row" then { "46ch", "30ch" } else { "8lines", "8lines" },
				}, { commit_list(state), detail_view(state) }),
			}
		end
		return { main = ui.node("col", { role = "commits.main" }, parts) }
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.text or key.name
		local i = index_of(state)
		if state.picking then
			return pick_key(state, key)
		end
		if state.searching then
			if key.name == "escape" then
				set_query(state, "")
				focus_search(state, false)
			elseif key.name == "enter" then
				focus_search(state, false)
			elseif key.name == "backspace" then
				set_query(state, without_last(state.query))
			elseif key.name == "up" then
				move(state, i - 1)
			elseif key.name == "down" then
				move(state, i + 1)
			elseif key.text and key.text ~= "" then
				set_query(state, state.query .. key.text)
			else
				return false
			end
			return true
		end
		if key.name == "up" or k == "k" then
			move(state, i - 1)
		elseif key.name == "down" or k == "j" then
			move(state, i + 1)
		elseif key.name == "page_up" then
			move(state, i - 15)
		elseif key.name == "page_down" then
			move(state, i + 15)
		elseif key.name == "home" or k == "g" then
			move(state, 1)
		elseif key.name == "end" or k == "G" then
			move(state, #state.shown)
		elseif key.name == "enter" then
			show_in_git(state, find_commit(state, state.selected))
		elseif k == "/" then
			focus_search(state, true)
		elseif k == "p" then
			open_picker(state, true)
		elseif key.name == "escape" and state.query ~= "" then
			set_query(state, "")
		elseif key.name == "tab" then
			switch_tab(state, if key.shift then -1 else 1)
		elseif k == "[" or k == "]" then
			switch_tab(state, if k == "[" then -1 else 1)
		elseif k == "c" then
			local c = find_commit(state, state.selected)
			if c then
				cx:copy(c.sha)
				cx:toast("success", "Copied " .. c.short)
			end
		elseif k == "f" then
			fetch_all(state)
		elseif k == "r" then
			state.scanned = nil
			refresh(state)
		else
			return false
		end
		return true
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		-- The commit of the row the event is from, if it is from one.
		local row = if type(ev.id) == "string" and string.sub(ev.id, 1, #ROWS_ID + 1) == ROWS_ID .. "."
			then state.rowKeys[string.sub(ev.id, #ROWS_ID + 2)]
			else nil
		if (ev.ev == "select" or ev.ev == "activate") and row then
			select_commit(state, row)
			if ev.ev == "activate" then
				show_in_git(state, find_commit(state, row))
			end
		elseif ev.ev == "select" and type(ev.id) == "string" and string.sub(ev.id, -#TREE_END) == TREE_END then
			state.tree = ev.item == "tree"
		elseif ev.ev == "toggle" and ev.id == PICKER_ID then
			open_picker(state, ev.open == true)
		elseif ev.ev == "change" and ev.id == PICKER_ID and type(ev.value) == "string" then
			pick(state, ev.value)
		elseif ev.ev == "change" and ev.id == SPLIT_ID and type(ev.value) == "table" then
			state.sizes[if cx.cols >= WIDE_COLS then "row" else "col"] = ev.value
		elseif ev.ev == "focus" and ev.id == SEARCH_ID then
			focus_search(state, true)
		elseif ev.ev == "action" then
			local act = ev.act
			local d = state.detail
			if act == "clear" and ev.id == SEARCH_ID then
				set_query(state, "")
			elseif act == "refresh" then
				state.scanned = nil
				refresh(state)
			elseif act == "fetch" then
				fetch_all(state)
			elseif act == "show-in-git" then
				show_in_git(state, find_commit(state, row or state.selected))
			elseif act == "copy-sha" then
				local c = find_commit(state, row or state.selected)
				if c then
					cx:copy(c.sha)
					cx:toast("success", "Copied " .. c.short)
				end
			elseif act == "parent" then
				local c = find_commit(state, state.selected)
				for i, shown in state.shown do
					if c and shown.repo == c.repo and shown.sha == ev.value then
						move(state, i)
						return
					end
				end
				cx:toast("info", "That commit is not in this list", "Show in Git has the whole history.")
			elseif act == "more" and d then
				d.more = not d.more
			elseif act == "folder" and d and type(ev.value) == "string" then
				d.shut[ev.value] = not d.shut[ev.value]
			elseif act == "file" and d and type(ev.value) == "string" then
				d.file = if d.file ~= ev.value then ev.value else nil
			end
		end
	end,

	unmount = function(state: State, _cx: BlockCx)
		retire(state)
	end,

	save = function(state: State): any
		return {
			root = state.root or tern.json.null,
			tab = state.tab,
			query = state.query,
			selected = state.selected or tern.json.null,
			sizes = state.sizes,
			tree = state.tree,
		}
	end,
})
