--!strict
-- The authors' pictures, found the way Tern's own git view finds them: the GitHub account a commit's email belongs to,
-- else Gravatar. The pictures, and who has none, are kept in kv for KEEP_S under `avatars`, since Tern may drop a blob
-- that hasn't shown for a while.

-- Runs a shell script, as host.luau's `sh` does.
type Run = (script: string, args: { string }, timeout_ms: number, done: (ProcessResult) -> ()) -> ()
-- The blob ids of the pictures a block has sent, by email in lower case.
export type Faces = { [string]: string }
-- `data` is the picture in base64; an author without one has none.
type Known = { data: string?, mime: string?, at: number }

local KEEP_S = 7 * 24 * 3600
-- How long until an author is asked for again after no sure answer came.
local RETRY_S = 120
local AT_ONCE = 4
local API = "https://api.github.com/"
local PROGRAM_FILES = tern.getenv("ProgramFiles") or ""

local kept = tern.kv.get("avatars")
local known: { [string]: Known } = if type(kept) == "table" then kept else {}
local asked: { [string]: number } = {}
local queue: { () -> () } = {}
local running = 0
-- GitHub's token and each clone's owner/name (false: not a GitHub clone), once read.
local token: string? = nil
local slugs: { [string]: string | false } = {}

local function word(r: ProcessResult): string?
	return if r.status == 0 then string.match(r.stdout, "%S+") else nil
end

local function with_token(run: Run, done: (string?) -> ())
	if token then
		done(token)
		return
	end
	run('gh auth token 2>/dev/null || "$1/GitHub CLI/gh.exe" auth token', { PROGRAM_FILES }, 15000, function(r)
		token = word(r)
		done(token)
	end)
end

local function with_slug(run: Run, repo: string, done: (string | false) -> ())
	if slugs[repo] ~= nil then
		done(slugs[repo])
		return
	end
	run('git -C "$1" remote get-url origin', { repo }, 10000, function(r)
		local slug = string.match(word(r) or "", "github%.com[:/]+([^/]+/[^/]+)$")
		slugs[repo] = if slug then (string.gsub(slug, "%.git$", "")) else false
		done(slugs[repo])
	end)
end

-- The address of the picture of the GitHub account `email` belongs to. Without one, `sure` says whether GitHub
-- answered that there is none.
local function github_picture(run: Run, repo: string, email: string, done: (url: string?, sure: boolean) -> ())
	local id = string.match(email, "^(%d+)%+[^@]+@users%.noreply%.github%.com$")
	if id then
		done("https://avatars.githubusercontent.com/u/" .. id .. "?s=64", true)
		return
	end
	with_slug(run, repo, function(slug)
		if not slug then
			done(nil, true)
			return
		end
		with_token(run, function(found)
			if not found then
				done(nil, false)
				return
			end
			local author = string.gsub(email, "[^%w%-%._~]", function(c)
				return string.format("%%%02X", string.byte(c))
			end)
			tern.fetch(API .. "repos/" .. slug .. "/commits?per_page=1&author=" .. author, {
				headers = { Authorization = "Bearer " .. found, Accept = "application/vnd.github+json" },
				timeout_ms = 15000,
			}, function(r: FetchResult, _)
				local ok, body = pcall(tern.json.decode, r.body)
				local commit: any = if r.status == 200 and ok and type(body) == "table" then body[1] else nil
				local account: any = if type(commit) == "table" then commit.author else nil
				local url: any = if type(account) == "table" then account.avatar_url else nil
				if type(url) == "string" then
					done(url .. (if string.find(url, "?", 1, true) then "&" else "?") .. "s=64", true)
				else
					done(nil, r.status == 200 or r.status == 404)
				end
			end)
		end)
	end)
end

local function next_lookup()
	while running < AT_ONCE and #queue > 0 do
		running += 1
		table.remove(queue, 1)()
	end
end

-- Puts the picture of `email`, who wrote a commit of the clone `repo`, into `faces`, and says whether it did. One that
-- isn't known yet is looked for, and `found` called once it is in `faces`.
local function look_up(cx: BlockCx, run: Run, faces: Faces, repo: string, email: string, found: () -> ()): boolean
	local key = string.lower(email)
	local entry = known[key]
	local added = false
	if entry and entry.data and not faces[key] then
		faces[key] = cx:blob(tern.base64.decode(entry.data), entry.mime or "image/png")
		added = true
	end
	if key == "" or (entry and os.time() - entry.at < KEEP_S) or (asked[key] and os.time() - asked[key] < RETRY_S) then
		return added
	end
	asked[key] = os.time()
	-- An unsure answer (offline, signed out, over GitHub's rate limit) isn't kept.
	local function settle(answer: Known?)
		if answer then
			known[key] = answer
		end
		running -= 1
		next_lookup()
		if running == 0 then
			tern.kv.set("avatars", known)
		end
	end
	local function try(urls: { string }, at: number, sure: boolean)
		local url = urls[at]
		if not url then
			settle(if sure then { at = os.time() } else nil)
			return
		end
		tern.fetch(url, { timeout_ms = 15000 }, function(r: FetchResult, _)
			if r.status == 200 and #r.body > 0 then
				local mime = r.headers["content-type"] or "image/png"
				faces[key] = cx:blob(r.body, mime)
				settle({ data = tern.base64.encode(r.body), mime = mime, at = os.time() })
				found()
			else
				try(urls, at + 1, sure and r.status == 404)
			end
		end)
	end
	table.insert(queue, function()
		github_picture(run, repo, email, function(url, sure)
			local gravatar = "https://www.gravatar.com/avatar/" .. tern.sha256(key) .. "?d=404&s=64"
			try(if url then { url, gravatar } else { gravatar }, 1, sure)
		end)
	end)
	next_lookup()
	return added
end

return { look_up = look_up }
