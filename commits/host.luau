--!strict
-- The `log` block: the commits of every repository under the tab's folder in one list, newest first. A monorepo of
-- nested clones and submodules (a root repo, a server with its submodules, a client) reads as one history, and so
-- does a plain folder of clones.
--
-- Each repository's HEAD and its upstream are read with the local git on a timer, so commits on the upstream that
-- HEAD lacks show as "Not pulled" and commits HEAD has that the upstream lacks as "Not pushed". Only Fetch talks to
-- the remotes. The selected commit's message, files and diff show beside the list, and Show in Git (⏎) opens the
-- commit in Tern's own git view of its repository.
--
-- Settings, kept in kv and changed with the palette's "Commits settings": `interval` (seconds between reads, 0 for
-- none; many repositories are read less often, see REPO_S), `per_repo` (commits read from each repository), `depth`
-- (how deep under the root nested repositories are looked for), `skip` (folder names never searched) and `hidden`
-- (repositories left out, by their label). The block writes the labels it found to `found`, for the settings to offer.
--
-- Keys: ↑/↓ (k/j) move, ⏎ shows in Git, / searches, Tab/⇧Tab ([/]) switch repository, c copies the SHA,
-- f fetches, r rereads.

local ui = tern.ui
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
local WIDE_COLS = 110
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
local TABLE_ID = "main.body.list.table"
local SEARCH_ID = "main.body.list.bar.search"
local NAV_ID = "main.nav"

-- One repository's log: its branch, its upstream, and HEAD's and the upstream's commits, newest first.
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
git log -n "$2" --no-color --format='C%x1f%H%x1f%h%x1f%an%x1f%ct%x1f%s' $revs --
]]

-- One commit: its header and file stat, a line of two record separators, then at most $3 bytes of its patch.
local READ_COMMIT = [[
cd "$1" || exit 3
git show --no-color -M --numstat --format='%H%x1f%an%x1f%ae%x1f%ct%x1f%B%x1e' "$2" -- || exit 4
printf '\036\036\n'
git show --no-color -M --format= --patch "$2" -- | head -c "$3"
]]

type Repo = { path: string, name: string, label: string, branch: string?, upstream: string?, problem: string? }
type Commit = {
	key: string,
	repo: string,
	sha: string,
	short: string,
	author: string,
	time: number,
	subject: string,
	incoming: boolean,
	outgoing: boolean,
}
type Detail = {
	key: string,
	loading: boolean,
	author: string?,
	email: string?,
	body: string?,
	files: { { path: string, added: string, removed: string } },
	patch: string?,
	cut: boolean,
	error: string?,
}
type State = {
	cx: BlockCx,
	root: string?,
	repos: { Repo },
	scanned: number?,
	scanning: boolean,
	commits: { [string]: { Commit } },
	shown: { Commit },
	tab: string,
	query: string,
	searching: boolean,
	selected: string?,
	detail: Detail?,
	loading: boolean,
	pending: number,
	fetching: boolean,
	fetchProblem: string?,
	problem: string?,
	updated: number?,
	timer: TimerHandle?,
	-- The search settings the last scan used, so a change rescans.
	scanKey: string?,
}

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
	state.commits, state.shown, state.detail = {}, {}, nil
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

-- The list the table shows: the tab's repositories, the search, newest first, capped.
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
		if a.time ~= b.time then
			return a.time > b.time
		end
		return a.key < b.key
	end)
	local shown: { Commit } = {}
	for i = 1, math.min(#all, SHOWN_MAX) do
		shown[i] = all[i]
	end
	state.shown = shown
end

-- Reading ----------------------------------------------------------------------------------------------------

local function parse_log(repo: Repo, out: string): { Commit }
	local incoming: { [string]: boolean } = {}
	local outgoing: { [string]: boolean } = {}
	local commits: { Commit } = {}
	for line in string.gmatch(out, "[^\n]+") do
		local f = string.split(line, SEP)
		local kind = f[1]
		if kind == "B" then
			repo.branch = if f[2] and f[2] ~= "" then f[2] else nil
			repo.upstream = if f[3] and f[3] ~= "" then f[3] else nil
		elseif kind == "I" and f[2] then
			incoming[f[2]] = true
		elseif kind == "O" and f[2] then
			outgoing[f[2]] = true
		elseif kind == "C" and #f >= 6 then
			local sha = f[2]
			table.insert(commits, {
				key = repo.path .. ":" .. sha,
				repo = repo.path,
				sha = sha,
				short = f[3],
				author = f[4],
				time = tonumber(f[5]) or 0,
				-- A subject can hold the separator; keep everything after the time.
				subject = table.concat(f, SEP, 6),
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
	local detail: Detail = { key = c.key, loading = true, files = {}, cut = false }
	state.detail = detail
	sh(READ_COMMIT, { c.repo, c.sha, tostring(PATCH_MAX) }, 20000, function(r: ProcessResult)
		if not alive(state) or state.detail ~= detail then
			return
		end
		detail.loading = false
		local head, rest = string.match(r.stdout, "^(.-)\30(.*)$")
		if r.status ~= 0 or not head then
			detail.error = first_line(r.stderr) ~= "" and first_line(r.stderr) or "git show failed"
			state.cx:render()
			return
		end
		local f = string.split(head, SEP)
		detail.author, detail.email = f[2], f[3]
		local message = table.concat(f, SEP, 5)
		local body = string.match(message, "^[^\n]*\n(.*)$")
		detail.body = if body and string.match(body, "%S") then (string.gsub(body, "^%s+", "")) else nil
		local stat, patch = string.match(rest or "", "^(.-)\30\30\n(.*)$")
		local files: { { path: string, added: string, removed: string } } = {}
		for line in string.gmatch(stat or "", "[^\n]+") do
			local added, removed, path = string.match(line, "^(%S+)\t(%S+)\t(.+)$")
			if added and removed and path then
				-- A binary file counts "-" lines.
				table.insert(files, { path = path, added = added, removed = removed })
			end
		end
		detail.files = files
		detail.patch = if patch and patch ~= "" then patch else nil
		detail.cut = patch ~= nil and #patch >= PATCH_MAX
		state.cx:render()
	end)
end

local function finish_read(state: State)
	state.loading = false
	state.updated = os.time()
	refilter(state)
	if state.selected == nil or find_commit(state, state.selected) == nil then
		select_commit(state, if state.shown[1] then state.shown[1].key else nil)
	end
	state.cx:render()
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
				state.commits[repo.path] = parse_log(repo, r.stdout)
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
				local repo: Repo = find_repo(state, path) or { path = path, name = name, label = label }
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

local function head(state: State): Node
	local facts: { string } = {}
	if state.root then
		table.insert(facts, string.match(state.root, "[^/]+$") or state.root)
	end
	table.insert(facts, #state.repos .. (if #state.repos == 1 then " repository" else " repositories"))
	if state.updated then
		table.insert(facts, "read " .. os.date("%H:%M:%S", state.updated))
	end
	local status: { Node } = {}
	local incoming, outgoing = counts(state, nil)
	if incoming > 0 then
		table.insert(status, with(ui.badge(incoming .. " not pulled", "info"), { key = "in" }))
	end
	if outgoing > 0 then
		table.insert(status, with(ui.badge(outgoing .. " not pushed", "warning"), { key = "out" }))
	end
	if state.fetchProblem then
		table.insert(status, with(ui.badge("Fetch: " .. state.fetchProblem, "error"), { key = "fetchp" }))
	end
	table.insert(status, ui.button("Fetch", {
		key = "fetch",
		icon = "download",
		keys = { "f" },
		busy = state.fetching,
		actions = { click = "fetch" },
	}))
	table.insert(status, ui.button("Reread", {
		key = "refresh",
		icon = "repeat",
		keys = { "r" },
		busy = state.loading,
		actions = { click = "refresh" },
	}))
	return ui.node("row", { key = "head", justify = "between", align = "center" }, {
		ui.text({ ui.span(TITLE, "title"), ui.span("   " .. table.concat(facts, " · "), "muted") }),
		ui.node("row", { key = "end", gap = "sm", align = "center" }, status),
	})
end

local function nav(state: State): Node
	local function label(name: string, n: number): Spans
		return if n > 0 then { ui.span(name .. " "), ui.span(tostring(n), "muted") } else name
	end
	local items: { any } = { { id = "all", label = label("All", (counts(state, nil))) } }
	for _, repo in state.repos do
		local incoming = counts(state, repo.path)
		table.insert(items, { id = repo.path, label = label(repo.label, incoming) })
	end
	return ui.node("tabs", { key = "nav", role = "commits.nav", active = state.tab, items = items })
end

local function bar(state: State): Node
	local note = if #state.shown >= SHOWN_MAX then "Newest " .. SHOWN_MAX .. " shown" else #state.shown .. " commits"
	local problems: { string } = {}
	for _, repo in state.repos do
		if repo.problem and (state.tab == "all" or state.tab == repo.path) then
			table.insert(problems, repo.label .. ": " .. repo.problem)
		end
	end
	local left: { Node } = {
		with(ui.text({ ui.span(note, "muted") }), { key = "note" }),
	}
	if #problems > 0 then
		table.insert(left, with(ui.text({ ui.span(table.concat(problems, " · "), "warning") }), { key = "problems" }))
	end
	return ui.node("row", { key = "bar", justify = "between", align = "center", gap = "md" }, {
		ui.node("row", { key = "left", gap = "md", align = "center" }, left),
		ui.node("input", {
			key = "search",
			text = state.query,
			cursor = #state.query,
			placeholder = "Search messages, authors, SHAs  ( / )",
			icon = "search",
			clear = state.query ~= "",
		}),
	})
end

local function commits_table(state: State): Node
	local all = state.tab == "all"
	local cols: { any } = {
		{ id = "state", head = "", priority = 7 },
	}
	if all then
		table.insert(cols, { id = "repo", head = "Repository", priority = 8 })
	end
	table.insert(cols, { id = "message", head = "Commit message", grow = 1, truncate = "end", priority = 9 })
	table.insert(cols, { id = "author", head = "Author", priority = 5 })
	table.insert(cols, { id = "date", head = "Date", align = "end", priority = 6 })
	table.insert(cols, { id = "sha", head = "SHA", mono = true, priority = 4 })
	local rows: { any } = {}
	for _, c in state.shown do
		local repo = find_repo(state, c.repo)
		local stateCell: any = ""
		if c.incoming then
			stateCell = { text = "Not pulled", dot = "info" }
		elseif c.outgoing then
			stateCell = { text = "Not pushed", dot = "warning" }
		end
		table.insert(rows, {
			id = c.key,
			menu = { "show-in-git", "copy-sha" },
			cells = {
				state = stateCell,
				repo = { ui.span(if repo then repo.label else c.repo, "muted") },
				message = c.subject,
				author = { ui.span(c.author, "muted") },
				date = { ui.span(when(c.time), "muted") },
				sha = { ui.span(c.short, "muted") },
			},
		})
	end
	return ui.node("table", {
		key = "table",
		selectable = true,
		selected = state.selected,
		empty = if state.query ~= "" then "No commit matches " .. state.query else "No commits",
		cols = cols,
		rows = rows,
	})
end

local function detail_view(state: State, wide: boolean): Node
	local props: { [string]: any } = { key = "detail" }
	if wide then
		props.grow, props.basis = 2, 0
	end
	local c = find_commit(state, state.selected)
	local d = state.detail
	if not c or not d then
		props.head = "No commit selected"
		return ui.node("card", props, { ui.text({ ui.span("Select a commit", "muted") }) })
	end
	local repo = find_repo(state, c.repo)
	local meta = {
		ui.span(if repo then repo.name else c.repo, "strong"),
		ui.span("   " .. (d.author or c.author) .. "   " .. os.date("%a %b %d %Y, %H:%M", c.time) .. "   " .. c.sha, "muted"),
	}
	local children: { Node } = { with(ui.text(meta), { key = "meta" }) }
	if c.incoming then
		table.insert(children, with(ui.text({ ui.span("Not pulled: on " .. (repo and repo.upstream or "the upstream") .. ", not in your checkout yet", "info") }), { key = "where" }))
	elseif c.outgoing then
		table.insert(children, with(ui.text({ ui.span("Not pushed: only in your checkout", "warning") }), { key = "where" }))
	end
	table.insert(children, ui.node("row", { key = "acts", gap = "sm" }, {
		ui.button("Show in Git", { key = "git", size = "sm", icon = "git-commit", keys = { "⏎" }, actions = { click = "show-in-git" } }),
		ui.button("Copy SHA", { key = "copy", size = "sm", icon = "copy", keys = { "c" }, actions = { click = "copy-sha" } }),
	}))
	if d.body then
		table.insert(children, with(ui.md(d.body), { key = "body" }))
	end
	if d.loading then
		table.insert(children, ui.node("shimmer", { key = "loading", text = "Reading the commit…" }))
	elseif d.error then
		table.insert(children, with(ui.text({ ui.span(d.error, "error") }), { key = "error" }))
	else
		if #d.files > 0 then
			local rows: { any } = {}
			for i, f in d.files do
				table.insert(rows, {
					id = "f" .. i,
					cells = {
						path = f.path,
						added = { ui.span(if f.added == "-" then "bin" elseif f.added == "0" then "" else "+" .. f.added, "ok") },
						removed = { ui.span(if f.removed == "-" or f.removed == "0" then "" else "-" .. f.removed, "error") },
					},
				})
			end
			table.insert(children, ui.node("table", {
				key = "files",
				cols = {
					{ id = "path", head = #d.files .. (if #d.files == 1 then " file" else " files"), grow = 1, truncate = "start", priority = 9 },
					{ id = "added", head = "", align = "end", mono = true, priority = 8 },
					{ id = "removed", head = "", align = "end", mono = true, priority = 7 },
				},
				rows = rows,
			}))
		end
		if d.patch then
			table.insert(children, with(ui.diff(d.patch), { key = "diff" }))
			if d.cut then
				table.insert(children, with(ui.text({ ui.span("The diff stops at " .. PATCH_MAX // 1024 .. " KB here. Show in Git has all of it.", "muted") }), { key = "cut" }))
			end
		else
			table.insert(children, with(ui.text({ ui.span("No changes of its own (a merge, or an empty commit)", "muted") }), { key = "nodiff" }))
		end
	end
	props.head = c.subject
	return ui.node("card", props, children)
end

local function legend(_state: State): Node
	return ui.col({
		ui.text({
			ui.span("↑↓", "key"), ui.span(" move   ", "muted"),
			ui.span("⏎", "key"), ui.span(" show in Git   ", "muted"),
			ui.span("/", "key"), ui.span(" search   ", "muted"),
			ui.span("Tab", "key"), ui.span(" repository   ", "muted"),
			ui.span("c", "key"), ui.span(" copy SHA   ", "muted"),
			ui.span("f", "key"), ui.span(" fetch   ", "muted"),
			ui.span("r", "key"), ui.span(" reread    ", "muted"),
			ui.span("Settings: Commits settings in the palette", "muted"),
		}),
	})
end

-- Block ------------------------------------------------------------------------------------------------------

local function index_of(state: State): number
	for i, c in state.shown do
		if c.key == state.selected then
			return i
		end
	end
	return 0
end

local function move(state: State, to: number)
	local c = state.shown[math.clamp(to, 1, math.max(1, #state.shown))]
	if c then
		select_commit(state, c.key)
	end
end

local function switch_tab(state: State, step: number)
	local tabs = { "all" }
	for _, repo in state.repos do
		table.insert(tabs, repo.path)
	end
	local at = table.find(tabs, state.tab) or 1
	state.tab = tabs[(at - 1 + step) % #tabs + 1]
	refilter(state)
	if find_commit(state, state.selected) == nil or index_of(state) == 0 then
		move(state, 1)
	end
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
			scanned = nil,
			scanning = false,
			commits = {},
			shown = {},
			tab = if type(kept.tab) == "string" then kept.tab else "all",
			query = if type(kept.query) == "string" then kept.query else "",
			searching = false,
			selected = if type(kept.selected) == "string" then kept.selected else nil,
			detail = nil,
			loading = false,
			pending = 0,
			fetching = false,
			fetchProblem = nil,
			problem = nil,
			updated = nil,
			timer = nil,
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
		local parts: { Node } = { head(state) }
		if state.problem then
			table.insert(parts, ui.node("card", { key = "body", icon = "warn", head = "Nothing to show", tone = "error" }, {
				ui.text({ ui.span(state.problem, "muted") }),
			}))
		elseif next(state.commits) == nil then
			table.insert(parts, ui.node("shimmer", { key = "body", text = "Reading the repositories…" }))
		else
			table.insert(parts, nav(state))
			local wide = cx.cols >= WIDE_COLS
			local listProps: { [string]: any } = { key = "list", gap = "sm" }
			if wide then
				listProps.grow, listProps.basis = 3, 0
			end
			local list = ui.node("col", listProps, { bar(state), commits_table(state) })
			if wide then
				table.insert(parts, ui.node("row", { key = "body", gap = "lg", align = "stretch" }, { list, detail_view(state, true) }))
			else
				table.insert(parts, ui.node("col", { key = "body", gap = "lg" }, { list, detail_view(state, false) }))
			end
		end
		return { main = ui.node("col", { gap = "lg" }, parts), dock = legend(state) }
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.text or key.name
		local i = index_of(state)
		if state.searching then
			if key.name == "escape" then
				set_query(state, "")
				focus_search(state, false)
			elseif key.name == "enter" then
				focus_search(state, false)
			elseif key.name == "backspace" then
				set_query(state, (string.gsub(state.query, "[%z\1-\127\194-\244][\128-\191]*$", "")))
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
		local item = if type(ev.item) == "string" then ev.item else nil
		if (ev.ev == "select" or ev.ev == "activate") and ev.id == TABLE_ID and item then
			select_commit(state, item)
			if ev.ev == "activate" then
				show_in_git(state, find_commit(state, item))
			end
		elseif ev.ev == "select" and ev.id == NAV_ID and item then
			state.tab = item
			refilter(state)
			if index_of(state) == 0 then
				move(state, 1)
			end
		elseif ev.ev == "focus" and ev.id == SEARCH_ID then
			focus_search(state, true)
		elseif ev.ev == "action" then
			local act = ev.act
			if act == "clear" and ev.id == SEARCH_ID then
				set_query(state, "")
			elseif act == "refresh" then
				state.scanned = nil
				refresh(state)
			elseif act == "fetch" then
				fetch_all(state)
			elseif act == "show-in-git" then
				show_in_git(state, find_commit(state, item or state.selected))
			elseif act == "copy-sha" then
				local c = find_commit(state, item or state.selected)
				if c then
					cx:copy(c.sha)
				end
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
		}
	end,
})
