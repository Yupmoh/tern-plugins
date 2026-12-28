--!strict
-- The `runs` block: GitHub Actions runs of a few repositories, newest first, with the selected run's jobs and
-- steps beside them. It polls the REST API through `tern.fetch` with the GitHub CLI's token every 10 seconds
-- (a repository with nothing running only every 60), sending ETags so an unchanged answer costs no rate limit.
--
-- Logs open in the block. A finished job's whole log comes from the REST API. The REST API has nothing for a job
-- that still runs, so a running job's log comes from the feed github.com's own page reads: the step list and the
-- running step's lines, polled every 2 seconds with the github.com sign-in Tern's browser holds.
--
-- Keys: ↑/↓ (k/j) move, ⏎ (o) opens the run on GitHub, l opens a log, Tab/⇧Tab ([/]) switch repository,
-- f cycles the filter, r refreshes. In a log: Esc goes back, f follows the live step, r retries.

local ui = tern.ui
local root_of = require("./root")

-- Settings, kept in kv and changed with the palette's "CI settings": `repos` is a list of "owner/name" (none: every
-- GitHub repository under the tab's folder that has workflow runs, without other people's when there are several),
-- `interval` the seconds between polls of a repository with something running (default 10), and `notify` false stops
-- the toasts for finished runs.
local DEFAULT_INTERVAL_S = 10
local IDLE_S = 60
-- How often the repositories under the tab's folder are looked for again, in seconds.
local SCAN_S = 300
-- Folders never searched for nested repositories.
local PRUNE = { "node_modules", ".build", "build", "dist", "target", "Library", "Temp", "obj", ".venv", "vendor", "Pods", "DerivedData" }
local PER_PAGE = 50
local SHOWN_MAX = 100
local LOG_LINES = 4000
local LOG_TAIL_BYTES = 2 * 1024 * 1024
local WIDE_COLS = 140
local API = "https://api.github.com/"
local WINDOWS = tern.runtime.os == "windows"
local PROGRAM_FILES = tern.getenv("ProgramFiles") or "C:/Program Files"
local GH = if WINDOWS
	then { "gh", PROGRAM_FILES .. "/GitHub CLI/gh.exe" }
	else { "gh", "/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/home/linuxbrew/.linuxbrew/bin/gh", "/usr/bin/gh" }
local GH_ENV = { GH_PROMPT_DISABLED = "1", GH_NO_UPDATE_NOTIFIER = "1", NO_COLOR = "1" }
-- Windows has no sh of its own: Git for Windows brings one, which puts git and find on PATH.
local SH = if WINDOWS then PROGRAM_FILES .. "/Git/bin/sh.exe" else "/bin/sh"
local SCAN_ENV: { [string]: string } = { GIT_OPTIONAL_LOCKS = "0" }
if not WINDOWS then
	SCAN_ENV.PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
end
local FILTERS = { "all", "active", "failed" }
local TITLE = "CI runs"
local GITHUB = "https://github.com"
local LIVE_MS = 2000
local LIVE_MAX_LINES = 20000
-- Seconds between 1970 and 2001, the epoch of WebKit's cookie dates.
local MAC_EPOCH = 978307200
local SESSION_COOKIES = { "user_session", "__Host-user_session_same_site", "logged_in" }
local SIGN_IN = "Tern's browser is not signed in to github.com"
local NO_LIVE = "The log of a running job shows only on macOS. Go back (Esc) and open it again once the job ends, or use Open job."

-- Ids of the nodes events come from; they follow the keys view() gives its nodes.
local TABLE_ID = "main.runs.list.table"
local FILTER_ID = "main.runs.list.bar.filter"
local NAV_ID = "main.nav"
local DETAIL_ID = "main.runs.detail"
local STEPS_ID = "main.log.body.side.lsteps"

type Step = { number: number, name: string, status: string, conclusion: string?, started: number?, completed: number? }
type Job = {
	id: number,
	key: string,
	name: string,
	status: string,
	conclusion: string?,
	runner: string?,
	started: number?,
	completed: number?,
	url: string,
	steps: { Step },
}
type Run = {
	key: string,
	repo: string,
	workflow: string,
	number: number,
	attempt: number,
	title: string,
	sha: string,
	branch: string,
	event: string,
	actor: string,
	status: string,
	conclusion: string?,
	created: number,
	started: number,
	updated: number,
	url: string,
}
-- A step as github.com's job page lists it: `url` is the path of its whole log once it ends.
type LiveStep = {
	id: string,
	number: number,
	name: string,
	status: string,
	conclusion: string?,
	started: number?,
	completed: number?,
	url: string,
}
type Log = {
	job: Job,
	run: Run,
	-- "job": the whole log of a finished job, from the REST API. "live": the running step as it prints, from the
	-- feed github.com's page reads. "step": one finished step of a job that still runs.
	mode: string,
	loading: boolean,
	busy: boolean,
	lines: { string },
	text: string,
	hidden: boolean,
	error: string?,
	auth: boolean,
	path: string?,
	stepsUrl: string?,
	steps: { LiveStep },
	step: number?,
	stepId: string?,
	seen: { [string]: boolean },
	timer: TimerHandle?,
}
type State = {
	cx: BlockCx,
	repos: { string },
	tab: string,
	filter: string,
	selected: string?,
	runs: { [string]: { Run } },
	jobs: { [string]: { Job } },
	shown: { Run },
	token: string?,
	cookie: string?,
	problem: string?,
	loading: boolean,
	manual: boolean,
	fetched: number?,
	limit: number?,
	etags: { [string]: string },
	bodies: { [string]: any },
	polled: { [string]: number },
	seen: { [string]: string },
	log: Log?,
	timer: TimerHandle?,
	-- Launch arguments: a fixed list of "owner/name" that wins over the setting.
	args: { string },
	-- True while the repositories come from the folder rather than from a list.
	auto: boolean,
	root: string?,
	scanned: number?,
	scanning: boolean,
	-- Whether a repository the folder scan found is one the user can see and push to, once asked.
	mine: { [string]: boolean },
	-- The list setting last applied, to notice a change.
	config: string?,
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

-- Seconds since the epoch of an ISO 8601 UTC time, by the days-from-civil algorithm (os.time reads local time).
local function epoch(iso: any): number?
	if type(iso) ~= "string" then
		return nil
	end
	local y, m, d, hh, mm, ss = string.match(iso, "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not (y and m and d and hh and mm and ss) then
		return nil
	end
	local year, month, day = tonumber(y) :: number, tonumber(m) :: number, tonumber(d) :: number
	if month <= 2 then
		year -= 1
	end
	local era = year // 400
	local yoe = year - era * 400
	local doy = (153 * (if month > 2 then month - 3 else month + 9) + 2) // 5 + day - 1
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	local days = era * 146097 + doe - 719468
	return days * 86400 + (tonumber(hh) :: number) * 3600 + (tonumber(mm) :: number) * 60 + (tonumber(ss) :: number)
end

-- A duration, compactly: 45s, 4m 12s, 1h 02m.
local function length(seconds: number): string
	local s = math.max(0, math.floor(seconds))
	if s < 60 then
		return s .. "s"
	elseif s < 3600 then
		return string.format("%dm %02ds", s // 60, s % 60)
	end
	return string.format("%dh %02dm", s // 3600, s % 3600 // 60)
end

local function ago(t: number): string
	local s = math.max(0, os.time() - t)
	if s < 60 then
		return "just now"
	elseif s < 3600 then
		return s // 60 .. "m ago"
	elseif s < 86400 then
		return s // 3600 .. "h ago"
	end
	return s // 86400 .. "d ago"
end

local function short(repo: string): string
	return string.match(repo, "[^/]+$") or repo
end

-- What a run, job or step is doing, as a word and a tone.
local function look(status: string, conclusion: string?): (string, string)
	if status == "in_progress" then
		return "Running", "info"
	elseif status == "waiting" then
		return "Waiting", "warning"
	elseif status ~= "completed" then
		return "Queued", "pending"
	elseif conclusion == "success" then
		return "Passed", "success"
	elseif conclusion == "failure" then
		return "Failed", "error"
	elseif conclusion == "timed_out" then
		return "Timed out", "error"
	elseif conclusion == "startup_failure" then
		return "Didn't start", "error"
	elseif conclusion == "cancelled" then
		return "Cancelled", "muted"
	elseif conclusion == "action_required" then
		return "Needs action", "warning"
	elseif conclusion == "skipped" then
		return "Skipped", "muted"
	end
	return "Done", "muted"
end

local ICON: { [string]: string } = {
	Running = "activity",
	Waiting = "clock",
	Queued = "clock",
	Passed = "check",
	Failed = "x",
	["Timed out"] = "timer",
	["Didn't start"] = "x",
	Cancelled = "stop",
	["Needs action"] = "warn",
	Skipped = "minus",
	Done = "check",
}

-- The card's status chip for a word of look().
local CHIP: { [string]: string } = {
	Running = "running",
	Waiting = "pending",
	Queued = "pending",
	Passed = "done",
	Failed = "error",
	["Timed out"] = "error",
	["Didn't start"] = "error",
	Cancelled = "cancelled",
}

local function failed(conclusion: string?): boolean
	return conclusion == "failure" or conclusion == "timed_out" or conclusion == "startup_failure"
end

local function took(run: Run): number
	return if run.status == "completed" then run.updated - run.started else os.time() - run.started
end

local function retire(state: State)
	if running[state.cx.pane] == state then
		running[state.cx.pane] = nil
	end
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	if state.log and state.log.timer then
		state.log.timer:cancel()
	end
	state.runs, state.jobs, state.shown, state.bodies, state.log = {}, {}, {}, {}, nil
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

local function find(state: State, key: string?): Run?
	if key == nil then
		return nil
	end
	for _, runs in state.runs do
		for _, run in runs do
			if run.key == key then
				return run
			end
		end
	end
	return nil
end

local function find_job(state: State, key: string): (Run?, Job?)
	for runKey, jobs in state.jobs do
		for _, job in jobs do
			if job.key == key then
				return find(state, runKey), job
			end
		end
	end
	return nil, nil
end

-- How many runs are going, in `repo` or in every repository.
local function going(state: State, repo: string?): number
	local n = 0
	for name, runs in state.runs do
		if repo == nil or name == repo then
			for _, run in runs do
				if run.status ~= "completed" then
					n += 1
				end
			end
		end
	end
	return n
end

local function first_line(text: string): string
	return string.match(text, "^%s*([^\n]+)") or ""
end

-- Starts `gh` with `args`, trying each place it may be installed (a daemon's PATH is often short); the spawn
-- error of the last attempt when none starts.
local function run_gh(args: { string }, timeout_ms: number, done: (ProcessResult) -> ()): string?
	local last = "gh is not on this machine's PATH"
	for _, gh in GH do
		if gh == "gh" or tern.fs.exists(gh) then
			local argv: { string } = { gh }
			for _, a in args do
				table.insert(argv, a)
			end
			local opts: ProcessOptions = { timeout_ms = timeout_ms, env = GH_ENV }
			local ok, err = pcall(function()
				tern.process.run(argv, opts, function(result: ProcessResult, _)
					done(result)
				end)
			end)
			if ok then
				return nil
			end
			last = tostring(err)
		end
	end
	return last
end

-- GETs `path` from the REST API with the ETag of its last answer; `done` gets the decoded body (the kept one on a
-- 304, which costs no rate limit) or an error line.
local function get(state: State, path: string, done: (body: any, err: string?, status: number?) -> ())
	local headers: { [string]: string } = {
		Authorization = "Bearer " .. (state.token or ""),
		Accept = "application/vnd.github+json",
		["X-GitHub-Api-Version"] = "2022-11-28",
	}
	local etag = state.etags[path]
	if etag and state.bodies[path] ~= nil then
		headers["If-None-Match"] = etag
	end
	tern.fetch(API .. path, { headers = headers, timeout_ms = 20000 }, function(r: FetchResult, _)
		if not alive(state) then
			return
		end
		local left = tonumber(r.headers["x-ratelimit-remaining"])
		if left then
			state.limit = left
		end
		if r.error then
			done(nil, "Could not reach GitHub: " .. r.error)
			return
		elseif r.status == 304 then
			done(state.bodies[path])
			return
		elseif r.status ~= 200 then
			if r.status == 401 then
				state.token = nil
			end
			local ok, body = pcall(tern.json.decode, r.body)
			local message = if ok and type(body) == "table" and type(body.message) == "string" then ": " .. body.message else ""
			done(nil, "GitHub answered " .. r.status .. " for " .. path .. message, r.status)
			return
		end
		local ok, body = pcall(tern.json.decode, r.body)
		if not ok then
			done(nil, "GitHub's answer for " .. path .. " is not JSON")
			return
		end
		state.etags[path] = r.headers["etag"]
		state.bodies[path] = body
		done(body)
	end)
end

-- A JSON string field, or `default` when it is missing or null (tern.json.null is not a string).
local function str(v: any, default: string): string
	return if type(v) == "string" then v else default
end

local function parse_run(r: any, repo: string): Run?
	if type(r) ~= "table" or type(r.id) ~= "number" then
		return nil
	end
	local created = epoch(r.created_at) or os.time()
	return {
		key = tostring(r.id),
		repo = repo,
		workflow = str(r.name, "Workflow"),
		number = tonumber(r.run_number) or 0,
		attempt = tonumber(r.run_attempt) or 1,
		title = first_line(str(r.display_title, "")),
		sha = string.sub(str(r.head_sha, ""), 1, 10),
		branch = str(r.head_branch, ""),
		event = str(r.event, ""),
		actor = if type(r.actor) == "table" then str(r.actor.login, "") else "",
		status = str(r.status, "queued"),
		conclusion = if type(r.conclusion) == "string" then r.conclusion else nil,
		created = created,
		started = epoch(r.run_started_at) or created,
		updated = epoch(r.updated_at) or created,
		url = str(r.html_url, ""),
	}
end

local function parse_jobs(body: any): { Job }?
	if type(body) ~= "table" or type(body.jobs) ~= "table" then
		return nil
	end
	local jobs: { Job } = {}
	for _, j in body.jobs do
		if type(j) == "table" and type(j.id) == "number" then
			local steps: { Step } = {}
			if type(j.steps) == "table" then
				for _, s in j.steps do
					table.insert(steps, {
						number = tonumber(s.number) or #steps + 1,
						name = str(s.name, ""),
						status = str(s.status, "queued"),
						conclusion = if type(s.conclusion) == "string" then s.conclusion else nil,
						started = epoch(s.started_at),
						completed = epoch(s.completed_at),
					})
				end
			end
			table.insert(jobs, {
				id = j.id,
				key = tostring(j.id),
				name = str(j.name, "job"),
				status = str(j.status, "queued"),
				conclusion = if type(j.conclusion) == "string" then j.conclusion else nil,
				runner = if type(j.runner_name) == "string" then j.runner_name else nil,
				started = epoch(j.started_at),
				completed = epoch(j.completed_at),
				url = str(j.html_url, ""),
				steps = steps,
			})
		end
	end
	return jobs
end

-- The runs the table shows for the tab and filter, newest first, and a selection among them.
local function refilter(state: State)
	local shown: { Run } = {}
	for _, repo in state.repos do
		if state.tab == "all" or state.tab == repo then
			for _, run in state.runs[repo] or {} do
				local keep = run.conclusion ~= "skipped"
					and (
						state.filter == "all"
						or (state.filter == "active" and run.status ~= "completed")
						or (state.filter == "failed" and failed(run.conclusion))
					)
				if keep then
					table.insert(shown, run)
				end
			end
		end
	end
	table.sort(shown, function(a, b)
		return a.created > b.created
	end)
	while #shown > SHOWN_MAX do
		table.remove(shown)
	end
	state.shown = shown
	for _, run in shown do
		if run.key == state.selected then
			return
		end
	end
	state.selected = if shown[1] then shown[1].key else nil
end

-- Toasts a run that finished since the last poll; the first poll only records what it saw.
local function announce(state: State, run: Run)
	local before = state.seen[run.key]
	state.seen[run.key] = run.status
	if before and before ~= "completed" and run.status == "completed" and run.conclusion ~= "skipped"
		and tern.kv.get("notify") ~= false
	then
		local word = look(run.status, run.conclusion)
		local level: ToastLevel = if run.conclusion == "success" then "success" elseif failed(run.conclusion) then "error" else "info"
		state.cx:toast(level, run.workflow .. " #" .. run.number .. ": " .. string.lower(word), short(run.repo) .. " · " .. run.title)
	end
end

local function jobs_path(run: Run): string
	return "repos/" .. run.repo .. "/actions/runs/" .. run.key .. "/jobs?per_page=100"
end

-- Loads the jobs of `runs` side by side, then calls `done`.
local function load_jobs(state: State, runs: { Run }, done: (err: string?) -> ())
	local pending = #runs
	local failure: string? = nil
	if pending == 0 then
		done(nil)
		return
	end
	for _, run in runs do
		get(state, jobs_path(run), function(body, err)
			local jobs = parse_jobs(body)
			if jobs then
				state.jobs[run.key] = jobs
			else
				failure = err or ("GitHub sent no jobs for " .. run.workflow .. " #" .. run.number)
			end
			pending -= 1
			if pending == 0 then
				done(failure)
			end
		end)
	end
end

local function unfinished(jobs: { Job }?): boolean
	for _, job in jobs or {} do
		if job.status ~= "completed" then
			return true
		end
	end
	return false
end

-- Drops what was kept for runs no repository lists any more.
local function prune(state: State)
	local live: { [string]: boolean } = {}
	for _, runs in state.runs do
		for _, run in runs do
			live[run.key] = true
		end
	end
	for key in state.jobs do
		if not live[key] then
			state.jobs[key] = nil
		end
	end
	for key in state.seen do
		if not live[key] then
			state.seen[key] = nil
		end
	end
	for path in state.bodies do
		local key = string.match(path, "/actions/runs/(%d+)/jobs")
		if key and not live[key] then
			state.bodies[path] = nil
			state.etags[path] = nil
		end
	end
end

local function interval_s(): number
	local v = tern.kv.get("interval")
	return if type(v) == "number" and v >= 5 then v else DEFAULT_INTERVAL_S
end

-- The repositories a list names, launch arguments first, then the `repos` setting; nil when neither has any.
local function listed_repos(state: State): { string }?
	local stored = tern.kv.get("repos")
	local source: { any } = if #state.args > 0 then state.args elseif type(stored) == "table" then stored else {}
	local repos: { string } = {}
	for _, repo in source do
		if type(repo) == "string" and string.match(repo, "^[%w%.%-_]+/[%w%.%-_]+$") and not table.find(repos, repo) then
			table.insert(repos, repo)
		end
	end
	return if #repos > 0 then repos else nil
end

-- Applies a changed list setting: a list replaces the repositories, none starts looking in the folder.
local function sync_config(state: State)
	local list = listed_repos(state)
	local config = if list then table.concat(list, ",") else ""
	if config == state.config then
		return
	end
	state.config = config
	state.auto = list == nil
	state.scanned = nil
	state.repos = list or {}
	if list and state.tab ~= "all" and not table.find(list, state.tab) then
		state.tab = "all"
	end
end

-- Looks for the GitHub repositories under the block's root: the remote `origin` of the root and of every repository
-- nested in it (clones and submodules), then calls `done`.
local function detect(state: State, done: () -> ())
	local root = state.root
	if not root then
		state.scanned = os.time()
		state.problem = "Tern does not know this tab's folder. Pick repositories with CI settings in the palette."
		state.cx:render()
		return
	end
	state.scanning = true
	local prune: { string } = {}
	for _, name in PRUNE do
		table.insert(prune, "-name '" .. name .. "'")
	end
	local script = "find \"$1\" -maxdepth 4 \\( " .. table.concat(prune, " -o ") .. " \\) -prune -o -name .git -print"
		.. " | while IFS= read -r g; do git -C \"${g%/.git}\" remote get-url origin 2>/dev/null; done"
	tern.process.run({ SH, "-c", script, "sh", root }, { timeout_ms = 20000, env = SCAN_ENV }, function(r: ProcessResult, _)
		if not alive(state) then
			return
		end
		state.scanning = false
		state.scanned = os.time()
		if not state.auto then
			return
		end
		local repos: { string } = {}
		for url in string.gmatch(r.stdout, "[^\n]+") do
			local owner, name = string.match(url, "github%.com[:/]+([%w%.%-_]+)/([%w%.%-_]+)")
			if owner and name then
				local repo = owner .. "/" .. (string.gsub(name, "%.git$", ""))
				if state.mine[repo] ~= false and not table.find(repos, repo) then
					table.insert(repos, repo)
				end
			end
		end
		table.sort(repos)
		state.repos = repos
		if state.tab ~= "all" and not table.find(repos, state.tab) then
			state.tab = "all"
		end
		if #repos == 0 then
			state.problem = (if r.timed_out
				then "Looking for repositories under " .. root .. " took over 20 seconds"
				else "No GitHub repository under " .. root) .. ". Pick repositories with CI settings in the palette."
			state.cx:render()
			return
		end
		done()
	end)
end

-- In a folder's repositories, keeps only the user's own that have workflow runs, once they were asked.
local function drop_idle(state: State)
	local kept: { string } = {}
	for _, repo in state.repos do
		if state.mine[repo] ~= false and (state.runs[repo] == nil or #state.runs[repo] > 0) then
			table.insert(kept, repo)
		end
	end
	state.repos = kept
	if state.tab ~= "all" and not table.find(kept, state.tab) then
		state.tab = "all"
	end
	if #kept == 0 and state.root then
		state.problem = "No repository of yours under " .. state.root .. " has workflow runs. Pick repositories with CI settings in the palette."
	end
end

-- One poll: the runs of every repository due (all of them when `manual`), then the jobs of each run that is going,
-- has jobs still going, or is selected without jobs yet. Renders once at the end.
local function refresh(state: State, manual: boolean)
	if not alive(state) or state.loading then
		return
	end
	sync_config(state)
	if state.auto and not state.scanning and (state.scanned == nil or os.time() - state.scanned >= SCAN_S) then
		detect(state, function()
			refresh(state, true)
		end)
		if #state.repos == 0 then
			return
		end
	end
	state.loading, state.manual = true, manual
	if not state.token then
		local spawn_error = run_gh({ "auth", "token" }, 15000, function(r)
			if not alive(state) then
				return
			end
			state.loading = false
			local token = string.match(r.stdout, "^%s*(%S+)")
			if r.status == 0 and token then
				state.token = token
				refresh(state, true)
			else
				state.problem = "The GitHub CLI has no token on this machine. Run gh auth login in a shell, then press r."
				state.manual = false
				state.cx:render()
			end
		end)
		if spawn_error then
			state.loading, state.manual = false, false
			state.problem = "Tern could not start the GitHub CLI (" .. spawn_error .. "). Install gh, sign in, then press r."
		end
		return
	end
	local now = os.time()
	local idle = math.max(IDLE_S, interval_s())
	local due: { string } = {}
	for _, repo in state.repos do
		if manual or going(state, repo) > 0 or now - (state.polled[repo] or 0) >= idle then
			table.insert(due, repo)
		end
	end
	local pending = #due
	local failure: string? = nil
	local function finish()
		local want: { Run } = {}
		local listed: { [string]: boolean } = {}
		local selected = find(state, state.selected)
		for _, runs in state.runs do
			for _, run in runs do
				local needed = run.status ~= "completed"
					or unfinished(state.jobs[run.key])
					or (run == selected and state.jobs[run.key] == nil)
				if needed and not listed[run.key] then
					listed[run.key] = true
					table.insert(want, run)
				end
			end
		end
		load_jobs(state, want, function(err)
			state.loading, state.manual = false, false
			state.problem = failure or err
			if state.problem == nil then
				state.fetched = os.time()
			end
			prune(state)
			if state.auto then
				drop_idle(state)
			end
			refilter(state)
			state.cx:render()
		end)
	end
	if pending == 0 then
		finish()
		return
	end
	local function answered()
		pending -= 1
		if pending == 0 then
			finish()
		end
	end
	local several = #state.repos > 1
	for _, repo in due do
		get(state, "repos/" .. repo .. "/actions/runs?per_page=" .. PER_PAGE, function(body, err, status)
			if type(body) ~= "table" or type(body.workflow_runs) ~= "table" then
				if status == 404 and state.auto and several then
					-- An old clone: GitHub has no such repository for this user, or has it under another name.
					state.mine[repo] = false
				else
					failure = err or ("GitHub sent no runs for " .. repo)
				end
				answered()
				return
			end
			local runs: { Run } = {}
			for _, r in body.workflow_runs do
				local run = parse_run(r, repo)
				if run then
					table.insert(runs, run)
				end
			end
			local function keep()
				for _, run in runs do
					announce(state, run)
				end
				state.runs[repo] = runs
				state.polled[repo] = os.time()
				answered()
			end
			if not state.auto or not several or #runs == 0 or state.mine[repo] ~= nil then
				keep()
				return
			end
			-- A folder of clones also holds other people's projects, whose runs would bury the user's own.
			get(state, "repos/" .. repo, function(about, _)
				local can = if type(about) == "table" then about.permissions else nil
				state.mine[repo] = not (type(can) == "table" and can.push == false)
				if state.mine[repo] then
					keep()
				else
					answered()
				end
			end)
		end)
	end
	state.cx:render()
end

-- One timer per live run of the block, rearmed after each tick.
local function poll(state: State)
	if not alive(state) or state.timer then
		return
	end
	state.timer = tern.timer(interval_s() * 1000, function()
		if not alive(state) then
			return
		end
		state.timer = nil
		refresh(state, false)
		poll(state)
	end)
end

local function select_run(state: State, key: string?)
	state.selected = key
	local run = find(state, key)
	if run and state.jobs[run.key] == nil then
		load_jobs(state, { run }, function(_)
			state.cx:render()
		end)
	end
end

local function log_dir(): string
	local base = tern.getenv("TMPDIR") or tern.getenv("TEMP") or "/tmp"
	return (string.gsub(base, "[/\\]+$", "")) .. "/tern-ci"
end

-- One line of a GitHub log the way the ansi node draws it: no BOM or CR, the timestamp dimmed (job and step logs
-- carry one, the live feed doesn't), and the runner's ##[group], ##[error] and other markers drawn as github.com
-- draws them. nil for a line github.com hides.
local function tidy(raw: string): string?
	local line = (string.gsub((string.gsub(raw, "^\239\187\191", "")), "\r$", ""))
	local stamp = ""
	local clock, rest = string.match(line, "^%d%d%d%d%-%d%d%-%d%dT(%d%d:%d%d:%d%d)%.%d+Z (.*)$")
	if clock and rest then
		stamp, line = "\27[2m" .. clock .. "\27[0m  ", rest
	end
	local tag, text = string.match(line, "^##%[(%a+)%](.*)$")
	if tag == "endgroup" then
		return nil
	elseif tag == "group" then
		line = "\27[1m▸ " .. text .. "\27[0m"
	elseif tag == "error" then
		line = "\27[31mError: " .. text .. "\27[0m"
	elseif tag == "warning" then
		line = "\27[33mWarning: " .. text .. "\27[0m"
	elseif tag == "notice" then
		line = "\27[36mNotice: " .. text .. "\27[0m"
	elseif tag == "command" then
		line = "\27[34m" .. text .. "\27[0m"
	elseif tag == "debug" then
		line = "\27[2m" .. text .. "\27[0m"
	end
	return stamp .. line
end

-- The tidied lines of a whole log, at most its last LOG_LINES, and whether earlier ones were left out.
local function tidy_all(raw: string): ({ string }, boolean)
	local cut = #raw > LOG_TAIL_BYTES
	local tail = if cut then string.sub(raw, -LOG_TAIL_BYTES) else raw
	local lines: { string } = {}
	for line in string.gmatch(tail, "([^\n]*)\n?") do
		local shown = tidy(line)
		if shown then
			table.insert(lines, shown)
		end
	end
	while #lines > 0 and lines[#lines] == "" do
		table.remove(lines)
	end
	if #lines > LOG_LINES then
		lines = table.move(lines, #lines - LOG_LINES + 1, #lines, 1, {})
		cut = true
	end
	return lines, cut
end

local function set_lines(log: Log, lines: { string })
	log.lines = lines
	log.text = if #lines > 0 then table.concat(lines, "\n") .. "\n" else ""
end

-- Appends to the shown log, so the ansi node only takes the new tail. Past LIVE_MAX_LINES the older half goes.
local function add_lines(log: Log, lines: { string })
	if #lines == 0 then
		return
	end
	for _, line in lines do
		table.insert(log.lines, line)
	end
	if #log.lines > LIVE_MAX_LINES then
		set_lines(log, table.move(log.lines, #log.lines - LIVE_MAX_LINES // 2 + 1, #log.lines, 1, {}))
		log.hidden = true
	else
		log.text ..= table.concat(lines, "\n") .. "\n"
	end
end

-- Calls `fn(domain, name, value, expiry)` for each cookie of a WebKit `Cookies.binarycookies` file: a big-endian
-- page table, then pages of little-endian cookie records whose strings sit at offsets from each record's start.
local function each_cookie(data: string, fn: (string, string, string, number) -> ())
	if string.sub(data, 1, 4) ~= "cook" then
		return
	end
	local pages = string.unpack(">I4", data, 5)
	local sizes: { number } = {}
	for i = 1, pages do
		sizes[i] = string.unpack(">I4", data, 9 + (i - 1) * 4)
	end
	local page = 9 + pages * 4
	for i = 1, pages do
		local count = string.unpack("<I4", data, page + 4)
		for c = 0, count - 1 do
			local start = page + string.unpack("<I4", data, page + 8 + c * 4)
			local url, name, _, value = string.unpack("<I4I4I4I4", data, start + 16)
			local expiry = string.unpack("<d", data, start + 40)
			local function at(offset: number): string
				local from = start + offset
				local to = string.find(data, "\0", from, true)
				return string.sub(data, from, (to or from) - 1)
			end
			fn(at(url), at(name), at(value), expiry + MAC_EPOCH)
		end
		page += sizes[i]
	end
end

-- The current github.com sign-in Tern's own browser holds, as a Cookie header, or nil when it holds none. Read from
-- WebKit's store each time a log opens, so signing in again in a Tern browser block is all a renewal takes.
local function browser_cookie(): string?
	local home = tern.getenv("HOME")
	if not home then
		return nil
	end
	local root = home .. "/Library/WebKit/so.stencil.tern/WebsiteDataStore"
	local ok, stores = pcall(tern.fs.list, root)
	if not ok then
		return nil
	end
	local found: { [string]: string } = {}
	local now = os.time()
	for _, store in stores do
		local okRead, data = pcall(tern.fs.read, root .. "/" .. store .. "/Cookies/Cookies.binarycookies", 4 * 1024 * 1024)
		if okRead then
			pcall(each_cookie, data, function(domain, name, value, expiry)
				if (domain == "github.com" or domain == ".github.com") and expiry > now and table.find(SESSION_COOKIES, name) then
					found[name] = value
				end
			end)
		end
	end
	if not found.user_session then
		return nil
	end
	local parts: { string } = {}
	for _, name in SESSION_COOKIES do
		if found[name] then
			table.insert(parts, name .. "=" .. found[name])
		end
	end
	return table.concat(parts, "; ")
end

-- GETs a github.com path with the sign-in of Tern's browser. `done` gets the body, or an error and whether it is a
-- sign-in problem.
local function web(state: State, path: string, accept: string, done: (body: string?, err: string?, auth: boolean) -> ())
	if tern.runtime.os ~= "macos" then
		done(nil, NO_LIVE, false)
		return
	end
	local cookie = state.cookie or browser_cookie()
	state.cookie = cookie
	if not cookie then
		done(nil, SIGN_IN .. ".", true)
		return
	end
	local headers: { [string]: string } = { Cookie = cookie, Accept = accept }
	if accept == "application/json" then
		headers["X-Requested-With"] = "XMLHttpRequest"
	end
	tern.fetch(GITHUB .. path, { headers = headers, timeout_ms = 30000 }, function(r: FetchResult, _)
		if not alive(state) then
			return
		end
		if r.error then
			done(nil, "Could not reach GitHub: " .. r.error, false)
		elseif r.status == 200 then
			done(r.body, nil, false)
		elseif r.status == 401 or r.status == 403 or r.status == 404 then
			state.cookie = nil
			done(nil, SIGN_IN .. ", or its sign-in has expired (GitHub answered " .. r.status .. ").", true)
		else
			done(nil, "GitHub answered " .. r.status .. " for " .. path, false)
		end
	end)
end

local function parse_live_steps(body: string): { LiveStep }?
	local ok, data = pcall(tern.json.decode, body)
	if not ok or type(data) ~= "table" then
		return nil
	end
	local steps: { LiveStep } = {}
	for _, s in data do
		if type(s) == "table" and type(s.id) == "string" then
			table.insert(steps, {
				id = s.id,
				number = tonumber(s.number) or #steps + 1,
				name = str(s.name, ""),
				status = str(s.status, "pending"),
				conclusion = if type(s.conclusion) == "string" then s.conclusion else nil,
				started = epoch(s.started_at),
				completed = epoch(s.completed_at),
				url = str(s.log_url, ""),
			})
		end
	end
	return steps
end

local function stop_log(log: Log?)
	if log and log.timer then
		log.timer:cancel()
		log.timer = nil
	end
end

local function new_log(run: Run, job: Job, mode: string): Log
	return {
		job = job,
		run = run,
		mode = mode,
		loading = true,
		busy = false,
		lines = {},
		text = "",
		hidden = false,
		error = nil,
		auth = false,
		path = nil,
		stepsUrl = nil,
		steps = {},
		step = nil,
		stepId = nil,
		seen = {},
		timer = nil,
	}
end

-- The whole log of a finished job through gh, saved to a file "Open full log" opens. A job that just ended takes a
-- few seconds to publish its log, so `tries` > 1 asks again 5 seconds apart.
local function load_job_log(state: State, log: Log, tries: number)
	log.mode, log.loading, log.error, log.auth = "job", true, nil, false
	local run, job = log.run, log.job
	-- Logs hold colour codes, which gh refuses to print without the flag.
	local args = { "api", "--allow-escape-sequences", "repos/" .. run.repo .. "/actions/jobs/" .. job.key .. "/logs" }
	local spawn_error = run_gh(args, 120000, function(r)
		if not alive(state) or state.log ~= log or log.mode ~= "job" then
			return
		end
		if r.status ~= 0 then
			if tries > 1 and not r.timed_out then
				log.timer = tern.timer(5000, function()
					log.timer = nil
					if alive(state) and state.log == log and log.mode == "job" then
						load_job_log(state, log, tries - 1)
					end
				end)
				return
			end
			log.loading = false
			log.error = if r.timed_out then "gh did not answer within 2 minutes." else first_line(r.stderr)
			state.cx:render()
			return
		end
		log.loading = false
		local raw = r.stdout
		local name = (string.gsub(short(run.repo) .. "-" .. job.name .. "-" .. job.key, "[^%w%.%-]+", "_")) .. ".log"
		local ok = pcall(function()
			pcall(tern.fs.mkdir, log_dir())
			tern.fs.write(log_dir() .. "/" .. name, raw)
		end)
		log.path = if ok then log_dir() .. "/" .. name else nil
		local lines, cut = tidy_all(raw)
		log.hidden = cut
		set_lines(log, lines)
		state.cx:render()
	end)
	if spawn_error then
		log.loading = false
		log.error = "Tern could not start the GitHub CLI (" .. spawn_error .. ")."
	end
end

-- Appends the followed step's lines not shown yet. The feed keeps a window of a step's latest lines, so a batch
-- that shares nothing with what was shown means lines went by unseen, and a marker says so.
local function take_backscroll(log: Log, body: string)
	local ok, data = pcall(tern.json.decode, body)
	if not ok or type(data) ~= "table" or type(data.lines) ~= "table" then
		return
	end
	local fresh: { string } = {}
	local overlap = next(log.seen) == nil
	for _, l in data.lines do
		if type(l) == "table" and type(l.id) == "string" then
			if log.seen[l.id] then
				overlap = true
			else
				log.seen[l.id] = true
				local shown = tidy(str(l.line, ""))
				if shown then
					table.insert(fresh, shown)
				end
			end
		end
	end
	if not overlap and #fresh > 0 then
		table.insert(fresh, 1, "\27[2m··· some lines went by between two looks ···\27[0m")
	end
	add_lines(log, fresh)
end

local live_tick: (State, Log) -> ()

local function live_again(state: State, log: Log)
	if log.timer == nil then
		log.timer = tern.timer(LIVE_MS, function()
			log.timer = nil
			if alive(state) and state.log == log then
				live_tick(state, log)
			end
		end)
	end
end

-- One look at a running job: its steps, then the new lines of the step being followed. When every step has ended,
-- the whole job log replaces the live one.
live_tick = function(state: State, log: Log)
	local stepsUrl = log.stepsUrl
	if not stepsUrl or log.busy then
		return
	end
	log.busy = true
	web(state, stepsUrl .. "?change_id=0", "application/json", function(body, err, auth)
		if state.log ~= log then
			return
		end
		local steps = if body then parse_live_steps(body) else nil
		if not steps then
			log.busy, log.loading = false, false
			log.error, log.auth = err or ("GitHub sent no steps for " .. log.job.name), auth
			state.cx:render()
			if not auth then
				live_again(state, log)
			end
			return
		end
		log.steps, log.error, log.auth = steps, nil, false
		local current: LiveStep? = nil
		local finished = #steps > 0
		for _, step in steps do
			if step.status == "in_progress" and current == nil then
				current = step
			end
			if step.status ~= "completed" then
				finished = false
			end
		end
		if finished then
			log.busy = false
			if log.mode == "live" then
				add_lines(log, { "", "\27[2m··· the job ended, fetching its whole log ···\27[0m" })
				load_job_log(state, log, 6)
			end
			state.cx:render()
			return
		end
		if log.mode ~= "live" or current == nil then
			log.busy, log.loading = false, false
			state.cx:render()
			live_again(state, log)
			return
		end
		local step: LiveStep = current
		if step.id ~= log.stepId then
			local header = "\27[1;36m▶ " .. step.name .. "\27[0m"
			add_lines(log, if log.stepId then { "", header } else { header })
			log.stepId, log.step, log.seen = step.id, step.number, {}
		end
		web(state, stepsUrl .. "/" .. step.id .. "/backscroll", "application/json", function(lines, _, _)
			if state.log ~= log then
				return
			end
			log.busy, log.loading = false, false
			if lines and log.mode == "live" and log.stepId == step.id then
				take_backscroll(log, lines)
			end
			state.cx:render()
			live_again(state, log)
		end)
	end)
end

-- Follows a running job: its page names the step list the live feed reads.
local function open_live(state: State, run: Run, job: Job)
	local log = new_log(run, job, "live")
	state.log = log
	web(state, "/" .. run.repo .. "/actions/runs/" .. run.key .. "/job/" .. job.key, "text/html", function(body, err, auth)
		if state.log ~= log then
			return
		end
		local url = if body then string.match(body, 'data%-job%-steps%-url="([^"]+)"') else nil
		if not url then
			log.loading = false
			log.error, log.auth = err or ("GitHub's page for " .. job.name .. " lists no steps."), auth
			state.cx:render()
			return
		end
		log.stepsUrl = url
		live_tick(state, log)
	end)
end

-- Back to the running step, from a finished step or after an error.
local function follow_live(state: State, log: Log)
	stop_log(log)
	log.mode, log.step, log.stepId, log.seen = "live", nil, nil, {}
	log.loading, log.hidden, log.error, log.auth = true, false, nil, false
	set_lines(log, {})
	if log.stepsUrl then
		live_tick(state, log)
	else
		open_live(state, log.run, log.job)
	end
end

-- Shows step `number` of a running job: its whole log once it ended, else the live view.
local function show_step(state: State, log: Log, number: number)
	local pick: LiveStep? = nil
	for _, step in log.steps do
		if step.number == number then
			pick = step
		end
	end
	if not pick then
		return
	end
	local step: LiveStep = pick
	if step.status == "in_progress" then
		if log.mode ~= "live" then
			follow_live(state, log)
		end
		return
	elseif step.status ~= "completed" or step.url == "" then
		state.cx:toast("info", step.name .. " has not started yet")
		return
	end
	log.mode, log.step, log.stepId, log.seen = "step", step.number, nil, {}
	log.loading, log.hidden, log.error, log.auth = true, false, nil, false
	set_lines(log, {})
	web(state, step.url, "text/plain", function(body, err, auth)
		if state.log ~= log or log.mode ~= "step" or log.step ~= step.number then
			return
		end
		log.loading = false
		if body then
			local lines, cut = tidy_all(body)
			log.hidden = cut
			set_lines(log, lines)
		else
			log.error, log.auth = err, auth
		end
		state.cx:render()
	end)
end

local function retry_log(state: State, log: Log)
	state.cookie = nil
	if log.mode == "job" then
		stop_log(log)
		load_job_log(state, log, 1)
	elseif log.mode == "step" and log.step then
		show_step(state, log, log.step)
	else
		log.busy = false
		follow_live(state, log)
	end
end

-- Opens `job`'s log: the whole log once it ended, the live view while it runs.
local function open_log(state: State, run: Run, job: Job)
	stop_log(state.log)
	if job.status == "completed" then
		local log = new_log(run, job, "job")
		state.log = log
		load_job_log(state, log, 1)
	elseif job.status == "in_progress" then
		open_live(state, run, job)
	else
		state.cx:toast("info", job.name .. " has not started yet", "Its log shows here once it runs.")
	end
end

-- The log of the selected run's first running job (live), else of its first failed one, else of its last finished one.
local function log_of_selected(state: State)
	local run = find(state, state.selected)
	local jobs = if run then state.jobs[run.key] else nil
	if not run or not jobs then
		return
	end
	local pick: Job? = nil
	for _, job in jobs do
		if job.status == "in_progress" then
			pick = job
			break
		end
	end
	if not pick then
		for _, job in jobs do
			if failed(job.conclusion) then
				pick = job
				break
			end
		end
	end
	if not pick then
		for _, job in jobs do
			if job.status == "completed" then
				pick = job
			end
		end
	end
	if pick then
		open_log(state, run, pick)
	else
		state.cx:toast("info", "No job of this run has started yet")
	end
end

-- View ------------------------------------------------------------------------------------------------------

local function head(state: State): Node
	local owner: string? = nil
	for _, repo in state.repos do
		local o = string.match(repo, "^([^/]+)/")
		owner = if owner == nil or owner == o then o else ""
	end
	local facts: { string } = {}
	if owner and owner ~= "" then
		table.insert(facts, owner)
	end
	table.insert(facts, #state.repos .. (if #state.repos == 1 then " repository" else " repositories"))
	if state.fetched then
		table.insert(facts, "updated " .. os.date("%H:%M:%S", state.fetched))
	end
	local status: { Node } = {}
	local n = going(state, nil)
	if n > 0 then
		table.insert(status, with(ui.badge(n .. " running", "info"), { key = "going" }))
	end
	if state.limit and state.limit < 500 then
		table.insert(status, with(ui.badge(state.limit .. " API calls left", "warning"), { key = "limit" }))
	end
	table.insert(status, ui.button("Refresh", {
		key = "refresh",
		icon = "repeat",
		keys = { "r" },
		busy = state.loading and state.manual,
		actions = { click = "refresh" },
	}))
	return ui.node("row", { key = "head", justify = "between", align = "center" }, {
		ui.text({ ui.span("CI", "title"), ui.span("   " .. table.concat(facts, " · "), "muted") }),
		ui.node("row", { key = "end", gap = "sm", align = "center" }, status),
	})
end

local function overview(state: State): Node
	local runningN, queued, failedN, passed = 0, 0, 0, 0
	local since = os.time() - 86400
	for _, repo in state.repos do
		if state.tab == "all" or state.tab == repo then
			for _, run in state.runs[repo] or {} do
				if run.status == "in_progress" then
					runningN += 1
				elseif run.status ~= "completed" then
					queued += 1
				elseif run.created >= since then
					if failed(run.conclusion) then
						failedN += 1
					elseif run.conclusion == "success" then
						passed += 1
					end
				end
			end
		end
	end
	return ui.node("stats", {
		key = "stats",
		items = {
			{ label = "Running", value = tostring(runningN), tone = if runningN > 0 then "info" else nil },
			{ label = "Queued", value = tostring(queued), tone = if queued > 0 then "pending" else nil },
			{ label = "Failed", value = tostring(failedN), sub = "last 24 h", tone = if failedN > 0 then "error" else nil },
			{ label = "Passed", value = tostring(passed), sub = "last 24 h" },
		},
	})
end

local function nav(state: State): Node
	local function label(name: string, n: number): Spans
		return if n > 0 then { ui.span(name .. " "), ui.span(tostring(n), "muted") } else name
	end
	local items: { any } = { { id = "all", label = label("All", going(state, nil)) } }
	for _, repo in state.repos do
		table.insert(items, { id = repo, label = label(short(repo), going(state, repo)) })
	end
	return ui.node("tabs", { key = "nav", role = "ci.nav", active = state.tab, items = items })
end

-- Steps done and counted in the jobs of `run` (skipped steps left out), or nil before its jobs load.
local function steps_of(state: State, run: Run): (number?, number?)
	local jobs = state.jobs[run.key]
	if not jobs then
		return nil, nil
	end
	local done, total = 0, 0
	for _, job in jobs do
		for _, step in job.steps do
			if step.conclusion ~= "skipped" then
				total += 1
				if step.status == "completed" then
					done += 1
				end
			end
		end
	end
	return done, total
end

local function runs_table(state: State): Node
	local all = state.tab == "all"
	local cols: { any } = {
		{ id = "status", head = "Status", priority = 8 },
		{ id = "run", head = "Run", grow = 1, truncate = "end", priority = 9 },
		{ id = "commit", head = "Commit", grow = 1, truncate = "end", priority = 3 },
	}
	if all then
		table.insert(cols, { id = "repo", head = "Repository", priority = 5 })
	end
	table.insert(cols, { id = "progress", head = "Steps", priority = 6 })
	table.insert(cols, { id = "actor", head = "By", priority = 2 })
	table.insert(cols, { id = "started", head = "Started", align = "end", priority = 7 })
	table.insert(cols, { id = "took", head = "Took", align = "end", mono = true, priority = 4 })
	local rows: { any } = {}
	for _, run in state.shown do
		local word, tone = look(run.status, run.conclusion)
		local progress: any = ""
		if run.status ~= "completed" then
			local done, total = steps_of(state, run)
			if done and total and total > 0 then
				progress = ui.meter_cell(done / total)
			end
		end
		table.insert(rows, {
			id = run.key,
			menu = { "open", "copy-link" },
			cells = {
				status = { text = word, dot = tone },
				run = { ui.span(run.workflow), ui.span("  #" .. run.number, "muted") },
				commit = { ui.span(run.title, "muted") },
				repo = short(run.repo),
				progress = progress,
				actor = { ui.span(run.actor, "muted") },
				started = { ui.span(ago(run.started), "muted") },
				took = length(took(run)),
			},
		})
	end
	local empty = if state.filter == "active"
		then "Nothing is running"
		elseif state.filter == "failed" then "No failed runs in the latest " .. PER_PAGE .. " of each repository"
		else "No runs yet"
	return ui.node("table", {
		key = "table",
		selectable = true,
		selected = state.selected,
		empty = empty,
		cols = cols,
		rows = rows,
	})
end

local function toolbar(state: State): Node
	return ui.node("row", { key = "bar", justify = "between", align = "center" }, {
		ui.text({ ui.span("Newest first, skipped runs hidden", "muted") }),
		ui.node("tabs", {
			key = "filter",
			variant = "segmented",
			active = state.filter,
			items = {
				{ id = "all", label = "All" },
				{ id = "active", label = "Running" },
				{ id = "failed", label = "Failed" },
			},
		}),
	})
end

local function job_section(run: Run, job: Job): Node
	local key = "j" .. job.key
	local id = DETAIL_ID .. ".jobs." .. key
	local word, tone = look(job.status, job.conclusion)
	local clock: Node
	if job.started and job.status ~= "completed" then
		clock = ui.node("elapsed", { key = "clock", age = (os.time() - job.started) * 1000 })
	elseif job.started and job.completed then
		clock = ui.node("elapsed", { key = "clock", stopped = (job.completed - job.started) * 1000 })
	else
		clock = with(ui.text(""), { key = "clock" })
	end
	local title: { Span | string } = { ui.span(job.name, "strong"), ui.span("  " .. word, tone) }
	if job.runner then
		table.insert(title, ui.span("  on " .. job.runner, "muted"))
	end
	local body: { Node } = {
		ui.node("row", { key = "head", gap = "sm", align = "center" }, { with(ui.text(title), { key = "title" }), clock }),
	}
	local items: { Item } = {}
	local numbers: { number } = {}
	local done, total, skipped = 0, 0, 0
	local now: Step? = nil
	for _, step in job.steps do
		if step.conclusion == "skipped" then
			skipped += 1
		else
			total += 1
			if step.status == "completed" then
				done += 1
			elseif step.status == "in_progress" then
				now = step
			end
			local stepWord, stepTone = look(step.status, step.conclusion)
			local value = if step.started and step.completed
				then length(step.completed - step.started)
				elseif step.started then length(os.time() - step.started)
				else ""
			table.insert(items, { label = step.name, value = { ui.span(value, "muted") }, icon = ICON[stepWord], tone = stepTone })
			table.insert(numbers, step.number)
		end
	end
	if job.status ~= "completed" and total > 0 then
		-- GitHub lists some steps (post steps, composite actions) only once they start, so a running job can have
		-- every listed step done: the bar then moves without claiming a fraction.
		local label = done .. " of " .. total .. " steps" .. (if now then " · " .. now.name else "")
		local value: number? = if done < total then done / total else nil
		table.insert(body, ui.node("progress", { key = "progress", value = value, label = label, tone = "info" }))
	end
	if #items > 0 then
		local list = ui.list(items)
		for i, child in list.c or {} do
			with(child, { key = "s" .. numbers[i] })
		end
		table.insert(body, with(list, { key = "steps" }))
	end
	if skipped > 0 then
		table.insert(body, with(ui.text({ ui.span(skipped .. (if skipped == 1 then " skipped step" else " skipped steps") .. " hidden", "muted") }), { key = "skipped" }))
	end
	local finished = job.status == "completed"
	local started = finished or job.status == "in_progress"
	table.insert(body, ui.node("row", { key = "actions", gap = "sm" }, {
		ui.button(if finished then "Log" else "Live log", {
			key = "log",
			size = "sm",
			icon = if finished then "doc" else "activity",
			disabled = if started then false else "The job has not started",
			actions = { click = "log=" .. job.key },
		}),
		ui.button("Open job", { key = "job", size = "sm", icon = "globe", actions = { click = "job=" .. job.key } }),
	}))
	return ui.node("section", {
		key = key,
		head = id .. ".head",
		collapsible = true,
		collapsed = finished and not failed(job.conclusion),
	}, body)
end

local function detail(state: State, wide: boolean): Node
	local size: { [string]: any } = { key = "detail" }
	if wide then
		size.min, size.max = { w = "48ch" }, { w = "64ch" }
	end
	local run = find(state, state.selected)
	if not run then
		return ui.card("No run selected", { ui.text({ ui.span("Select a run", "muted") }) }, size)
	end
	local word, tone = look(run.status, run.conclusion)
	local facts = ui.kv({
		{ "Status", { ui.span(word, tone), ui.span(" · " .. length(took(run)), "muted") } },
		{ "Repository", run.repo },
		{ "Commit", { ui.span(run.sha, "mono"), ui.span("  " .. run.title, "muted") } },
		{ "Branch", { ui.span(run.branch, "mono") } },
		{ "Trigger", run.event },
		{ "By", run.actor },
		{ "Started", { ui.span(os.date("%b %d, %H:%M", run.started)), ui.span("  " .. ago(run.started), "muted") } },
	})
	local jobs = state.jobs[run.key]
	local jobsNode: Node
	if jobs == nil then
		jobsNode = ui.node("shimmer", { key = "jobs", text = "Fetching jobs…" })
	elseif #jobs == 0 then
		jobsNode = with(ui.text({ ui.span("This run has no jobs", "muted") }), { key = "jobs" })
	else
		local sections: { Node } = {}
		for _, job in jobs do
			table.insert(sections, job_section(run, job))
		end
		jobsNode = with(ui.col(sections), { key = "jobs" })
	end
	local props: { [string]: any } = {
		head = run.workflow,
		meta = "#" .. run.number .. (if run.attempt > 1 then " · attempt " .. run.attempt else ""),
		icon = "run",
		tone = tone,
		status = CHIP[word],
		["end"] = DETAIL_ID .. ".end",
	}
	for k, v in size do
		props[k] = v
	end
	return ui.node("card", props, {
		ui.node("row", { key = "end", gap = "sm" }, {
			ui.button("Open on GitHub", { key = "open", size = "sm", icon = "globe", keys = { "o" }, actions = { click = "open" } }),
		}),
		with(facts, { key = "facts" }),
		jobsNode,
	})
end

local function log_view(log: Log, cx: BlockCx): Node
	local where = log.run.workflow .. " #" .. log.run.number .. " · " .. short(log.run.repo)
	local start: { Node } = {
		ui.button("Back", { key = "back", size = "sm", icon = "back", keys = { "esc" }, actions = { click = "back" } }),
		ui.text({ ui.span(log.job.name, "strong"), ui.span("   " .. where, "muted") }),
	}
	if log.mode == "live" then
		table.insert(start, with(ui.badge("Live", "info"), { key = "live" }))
	end
	local buttons: { Node } = {}
	if log.mode == "step" then
		table.insert(buttons, ui.button("Follow live", {
			key = "follow",
			size = "sm",
			icon = "activity",
			keys = { "f" },
			actions = { click = "follow" },
		}))
	elseif log.mode == "job" then
		table.insert(buttons, ui.button("Open full log", {
			key = "full",
			size = "sm",
			icon = "file",
			disabled = if log.path then false else "The log is not saved yet",
			actions = { click = "full-log" },
		}))
	end
	table.insert(buttons, ui.button("Open job", { key = "job", size = "sm", icon = "globe", actions = { click = "job=" .. log.job.key } }))
	local bar = ui.node("row", { key = "bar", justify = "between", align = "center" }, {
		ui.node("row", { key = "start", gap = "sm", align = "center" }, start),
		ui.node("row", { key = "end", gap = "sm" }, buttons),
	})

	local rows = math.max(8, cx.rows - 8)
	local out: { Node } = {}
	if log.error then
		local children: { Node } = {
			ui.button("Retry", { key = "end", size = "sm", icon = "repeat", keys = { "r" }, actions = { click = "retry-log" } }),
			ui.code(log.error),
		}
		if log.auth then
			table.insert(children, ui.text({
				ui.span("Sign in to github.com in a Tern browser block, then press ", "muted"),
				ui.span("r", "key"),
				ui.span(". The plugin reads that sign-in and sends it only to github.com.", "muted"),
			}))
			table.insert(children, ui.button("Open github.com sign-in", { key = "signin", size = "sm", icon = "log-in", actions = { click = "sign-in" } }))
		end
		table.insert(out, ui.node("card", { key = "text", head = "Could not fetch the log", tone = "error", icon = "warn", ["end"] = "main.log.body.out.text.end" }, children))
	elseif log.loading and log.text == "" then
		local what = if log.mode == "live" then "Connecting to the live log…" else "Fetching the log…"
		table.insert(out, ui.node("shimmer", { key = "text", text = what }))
	else
		if log.hidden then
			local note = if log.mode == "job" then "The last " .. LOG_LINES .. " lines. Open full log shows every line." else "Earlier lines are left out."
			table.insert(out, with(ui.text({ ui.span(note, "muted") }), { key = "note" }))
		end
		table.insert(out, ui.node("ansi", { key = "text", text = log.text, follow = true, max = { h = rows .. "lines" } }))
	end
	local outCol = ui.node("col", { key = "out", gap = "sm", grow = 1, basis = 0 }, out)

	local body: { Node } = {}
	if #log.steps > 0 and cx.cols >= 110 then
		local items: { Item } = {}
		local numbers: { number } = {}
		for _, step in log.steps do
			if step.conclusion ~= "skipped" then
				local word, tone = look(step.status, step.conclusion)
				local value = if step.started and step.completed
					then length(step.completed - step.started)
					elseif step.started and step.status == "in_progress" then length(os.time() - step.started)
					else ""
				table.insert(items, { label = step.name, value = { ui.span(value, "muted") }, icon = ICON[word], tone = tone })
				table.insert(numbers, step.number)
			end
		end
		local list = ui.list(items)
		for i, child in list.c or {} do
			with(child, { key = "t" .. numbers[i] })
		end
		with(list, {
			key = "lsteps",
			selected = if log.step then STEPS_ID .. ".t" .. log.step else nil,
			max = { lines = rows },
		})
		table.insert(body, ui.node("col", { key = "side", min = { w = "30ch" }, max = { w = "38ch" } }, { list }))
	end
	table.insert(body, outCol)
	return ui.node("col", { key = "log", gap = "md" }, {
		bar,
		ui.node("row", { key = "body", gap = "lg", align = "start" }, body),
	})
end

local function legend(state: State): Node
	local log = state.log
	local keys = if log and log.mode == "step"
		then { { "esc", "back" }, { "f", "follow live" } }
		elseif log and log.error then { { "esc", "back" }, { "r", "retry" } }
		elseif log then { { "esc", "back" } }
		else { { "↑↓", "move" }, { "⏎", "open" }, { "l", "log" }, { "tab", "repository" }, { "f", "filter" }, { "r", "refresh" } }
	local spans: { Span | string } = {}
	for _, k in keys do
		table.insert(spans, ui.span(k[1], "key"))
		table.insert(spans, ui.span(" " .. k[2] .. "    ", "muted"))
	end
	if not log then
		table.insert(spans, ui.span("Settings: CI settings in the palette", "muted"))
	end
	local lines: { Node } = {}
	if state.problem and next(state.runs) ~= nil then
		table.insert(lines, ui.text({ ui.span(state.problem, "warning"), ui.span("   showing the last answer", "muted") }))
	end
	table.insert(lines, ui.text(spans))
	return ui.col({ ui.lines(lines) })
end

local function problem_card(state: State): Node
	return ui.node("card", { key = "runs", icon = "warn", head = "Could not load runs", tone = "error", ["end"] = "main.runs.end" }, {
		ui.button("Retry", { key = "end", icon = "repeat", keys = { "r" }, actions = { click = "refresh" } }),
		ui.code(state.problem or ""),
	})
end

-- Block ------------------------------------------------------------------------------------------------------

local function index_of(state: State): number
	for i, run in state.shown do
		if run.key == state.selected then
			return i
		end
	end
	return 0
end

local function move(state: State, to: number)
	local run = state.shown[math.clamp(to, 1, math.max(1, #state.shown))]
	if run then
		select_run(state, run.key)
	end
end

local function switch_tab(state: State, step: number)
	local tabs = { "all" }
	for _, repo in state.repos do
		table.insert(tabs, repo)
	end
	local at = table.find(tabs, state.tab) or 1
	state.tab = tabs[(at - 1 + step) % #tabs + 1]
	refilter(state)
	select_run(state, state.selected)
end

local function open_run(state: State, cx: BlockCx, key: string?)
	local run = find(state, key or state.selected)
	if run then
		cx:open(run.url)
	end
end

tern.block.define("runs", {
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): State
		local previous = running[cx.pane]
		if previous then
			retire(previous)
		end
		local kept: any = if type(saved) == "table" then saved else {}
		local state: State = {
			cx = cx,
			repos = {},
			tab = if type(kept.tab) == "string" then kept.tab else "all",
			filter = if table.find(FILTERS, kept.filter) then kept.filter else "all",
			selected = if type(kept.selected) == "string" then kept.selected else nil,
			runs = {},
			jobs = {},
			shown = {},
			token = nil,
			cookie = nil,
			problem = nil,
			loading = false,
			manual = false,
			fetched = nil,
			limit = nil,
			etags = {},
			bodies = {},
			polled = {},
			seen = {},
			log = nil,
			timer = nil,
			args = args,
			auto = false,
			root = root_of(cx.cwd or ""),
			scanned = nil,
			scanning = false,
			mine = {},
			config = nil,
		}
		running[cx.pane] = state
		refresh(state, true)
		poll(state)
		return state
	end,

	title = function(state: State): string?
		local n = going(state, nil)
		return if n > 0 then TITLE .. " · " .. n .. " running" else TITLE
	end,

	view = function(state: State, cx: BlockCx): BlockView
		local parts: { Node } = { head(state) }
		local log = state.log
		if log then
			table.insert(parts, log_view(log, cx))
		elseif next(state.runs) == nil then
			if state.problem and not state.loading then
				table.insert(parts, problem_card(state))
			else
				table.insert(parts, ui.node("shimmer", { key = "runs", text = "Fetching runs…" }))
			end
		else
			table.insert(parts, overview(state))
			table.insert(parts, nav(state))
			local wide = cx.cols >= WIDE_COLS
			local listProps: { [string]: any } = { key = "list", gap = "sm" }
			if wide then
				listProps.grow, listProps.basis = 1, 0
			end
			local list = ui.node("col", listProps, { toolbar(state), runs_table(state) })
			if wide then
				table.insert(parts, ui.node("row", { key = "runs", gap = "lg", align = "stretch" }, { list, detail(state, true) }))
			else
				table.insert(parts, ui.node("col", { key = "runs", gap = "lg" }, { list, detail(state, false) }))
			end
		end
		return { main = ui.node("col", { gap = "lg" }, parts), dock = legend(state) }
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.text or key.name
		local log = state.log
		if log then
			if key.name == "escape" or k == "q" then
				stop_log(log)
				state.log = nil
			elseif k == "o" then
				cx:open(log.job.url)
			elseif k == "f" and log.mode == "step" then
				follow_live(state, log)
			elseif k == "r" and log.error then
				retry_log(state, log)
			else
				return false
			end
			return true
		end
		local i = index_of(state)
		if key.name == "up" or k == "k" then
			move(state, i - 1)
		elseif key.name == "down" or k == "j" then
			move(state, i + 1)
		elseif key.name == "page_up" then
			move(state, i - 10)
		elseif key.name == "page_down" then
			move(state, i + 10)
		elseif key.name == "home" or k == "g" then
			move(state, 1)
		elseif key.name == "end" or k == "G" then
			move(state, #state.shown)
		elseif key.name == "enter" or k == "o" then
			open_run(state, cx, nil)
		elseif k == "l" then
			log_of_selected(state)
		elseif key.name == "tab" then
			switch_tab(state, if key.shift then -1 else 1)
		elseif k == "[" or k == "]" then
			switch_tab(state, if k == "[" then -1 else 1)
		elseif k == "f" then
			local at = table.find(FILTERS, state.filter) or 1
			state.filter = FILTERS[at % #FILTERS + 1]
			refilter(state)
			select_run(state, state.selected)
		elseif k == "r" then
			refresh(state, true)
		else
			return false
		end
		return true
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		local item = if type(ev.item) == "string" then ev.item else nil
		if (ev.ev == "select" or ev.ev == "activate") and ev.id == TABLE_ID and item then
			select_run(state, item)
			if ev.ev == "activate" then
				open_run(state, cx, item)
			end
		elseif ev.ev == "select" and ev.id == NAV_ID and item then
			state.tab = item
			refilter(state)
			select_run(state, state.selected)
		elseif ev.ev == "select" and ev.id == FILTER_ID and item then
			state.filter = item
			refilter(state)
			select_run(state, state.selected)
		elseif (ev.ev == "select" or ev.ev == "activate") and item and string.find(item, STEPS_ID .. ".t", 1, true) == 1 then
			-- A step in a log's step list.
			local log = state.log
			local number = tonumber(string.sub(item, #STEPS_ID + 3))
			if log and number then
				show_step(state, log, number)
			end
		elseif ev.ev == "activate" and item then
			-- A double-clicked step of a job: its line on GitHub.
			local jobKey, number = string.match(item, "%.j(%d+)%.steps%.s(%d+)$")
			local _, job = find_job(state, jobKey or "")
			if job and number then
				cx:open(job.url .. "#step:" .. number .. ":1")
			end
		elseif ev.ev == "action" then
			local act, value = ev.act, if type(ev.value) == "string" then ev.value else nil
			if act == "refresh" then
				refresh(state, true)
			elseif act == "open" then
				open_run(state, cx, item)
			elseif act == "copy-link" then
				local run = find(state, item or state.selected)
				if run then
					cx:copy(run.url)
				end
			elseif act == "log" and value then
				local run, job = find_job(state, value)
				if run and job then
					open_log(state, run, job)
				end
			elseif act == "job" and value then
				local _, job = find_job(state, value)
				if job then
					cx:open(job.url)
				end
			elseif act == "back" then
				stop_log(state.log)
				state.log = nil
			elseif act == "follow" then
				local log = state.log
				if log then
					follow_live(state, log)
				end
			elseif act == "retry-log" then
				local log = state.log
				if log then
					retry_log(state, log)
				end
			elseif act == "sign-in" then
				cx:open(GITHUB .. "/login")
			elseif act == "full-log" then
				local log = state.log
				if log and log.path then
					cx:open(log.path)
				end
			end
		end
	end,

	save = function(state: State): any
		return { tab = state.tab, filter = state.filter, selected = state.selected or tern.json.null }
	end,
})
