--!strict
-- The lines and dots beside the commit list, as one SVG as tall as the list. styles.css colors its classes: `l0`-`l9`
-- set a lane's color, `line` a lane, `dot` a commit, `merge` a merge commit, and `link` the line from a row's branch
-- name to its commit. Its sizes are Tern's own git view's.

-- A commit of the list. `lane` puts it on a fixed lane, for lists of several repositories.
export type Row = { sha: string, parents: { string }, author: string, lane: number?, linked: boolean }

export type Graph = {
	svg: string,
	width: number,
	height: number,
	-- How many lanes the graph is wide, and the space between them in px.
	lanes: number,
	pitch: number,
	-- Each row's lane, from 0, and whether its author's picture stands in for its dot: on a lane's first commit, and
	-- where the author changes.
	lane: { number },
	face: { boolean },
}

local ROW = 24
local EDGE = 17
local WIDEST = 206
local PITCHES = { 18, 14, 11, 8 }
local DOT = 5
local FACE = 9
local BEND = 6

local function pitch_for(lanes: number): number
	for _, pitch in PITCHES do
		if (lanes - 1) * pitch <= WIDEST then
			return pitch
		end
	end
	return PITCHES[#PITCHES]
end

-- One lane of a repository's history while it waits for the commit `want`: where its line starts, and that line's
-- first part.
type Lane = { want: string, path: string }

-- A stretch of line, in lanes and rows, before the lanes' count and so their pitch is known.
type Draw = (x: (number) -> number) -> string

local function y_of(row: number): number
	return (row - 1) * ROW + ROW // 2
end

local function line(lane: number, d: string): string
	return `<path class="line l{lane % 10}" d="{d}"/>`
end

-- Where a commit's lines meet it: at a dot's middle, or at a picture's edge.
local function reach(face: boolean): number
	return if face then FACE else 0
end

local function finish(rows: { Row }, lane: { number }, face: { boolean }, lanes: number, draws: { Draw }): Graph
	local pitch = pitch_for(lanes)
	local function x(n: number): number
		return EDGE + n * pitch
	end
	local width, height = 2 * EDGE + (lanes - 1) * pitch, #rows * ROW
	local out = { `<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="0 0 {width} {height}">` }
	for _, draw in draws do
		table.insert(out, draw(x))
	end
	for i, row in rows do
		local at, y = lane[i], y_of(i)
		if row.linked then
			table.insert(out, `<path class="link l{at % 10}" d="M0 {y}H{x(at) - (if face[i] then FACE else DOT)}"/>`)
		end
		if not face[i] then
			local kind = if #row.parents > 1 then "merge" else "dot"
			table.insert(out, `<circle class="{kind} l{at % 10}" cx="{x(at)}" cy="{y}" r="{if kind == "merge" then DOT - 1 else DOT}"/>`)
		end
	end
	table.insert(out, "</svg>")
	return { svg = table.concat(out), width = width, height = height, lanes = lanes, pitch = pitch, lane = lane, face = face }
end

-- One repository's history: a lane per line of development, bending into another where it was merged or branched off.
local function history(rows: { Row }): Graph
	local row_of: { [string]: number } = {}
	for i, row in rows do
		row_of[row.sha] = i
	end
	local open: { [number]: Lane } = {}
	local lane: { number } = {}
	local face: { boolean } = {}
	local fresh: { [number]: boolean } = {}
	local author: { [number]: string } = {}
	local draws: { Draw } = {}
	local lanes = 1

	local function free_lane(): number
		local n = 0
		while open[n] do
			n += 1
		end
		lanes = math.max(lanes, n + 1)
		return n
	end

	for i, row in rows do
		local y = y_of(i)
		local waiting: { number } = {}
		for n = 0, lanes - 1 do
			if open[n] and open[n].want == row.sha then
				table.insert(waiting, n)
			end
		end
		local at = waiting[1] or free_lane()
		lane[i] = at
		face[i] = #waiting == 0 or fresh[at] == true or author[at] ~= row.author
		fresh[at] = nil
		author[at] = row.author
		-- The commit's own lane ends at it; the others that were waiting for it bend into it.
		for k, n in waiting do
			local path, stop = open[n].path, reach(face[i])
			open[n] = nil
			if k == 1 then
				table.insert(draws, function(x)
					return line(n, (string.gsub(path, "X", tostring(x(n)))) .. `V{y - stop}`)
				end)
			else
				table.insert(draws, function(x)
					local side = if n > at then 1 else -1
					local bend = `V{y - BEND}Q{x(n)} {y} {x(n) - side * BEND} {y}H{x(at) + side * stop}`
					return line(n, (string.gsub(path, "X", tostring(x(n)))) .. bend)
				end)
			end
		end
		for k, parent in row.parents do
			-- A parent already above its child (a clock was wrong) gets no line.
			if row_of[parent] and row_of[parent] <= i then
				continue
			end
			if k == 1 then
				open[at] = { want = parent, path = `MX {y + reach(face[i])}` }
				continue
			end
			local to: number? = nil
			for n = 0, lanes - 1 do
				if n ~= at and open[n] and open[n].want == parent then
					to = n
					break
				end
			end
			if to == nil then
				local n = free_lane()
				open[n] = { want = parent, path = `MX {y + BEND}` }
				fresh[n] = true
				to = n
			end
			local n, start = to :: number, reach(face[i])
			table.insert(draws, function(x)
				local side = if n > at then 1 else -1
				return line(n, `M{x(at) + side * start} {y}H{x(n) - side * BEND}Q{x(n)} {y} {x(n)} {y + BEND}`)
			end)
		end
	end
	for n, l in open do
		table.insert(draws, function(x)
			return line(n, (string.gsub(l.path, "X", tostring(x(n)))) .. `V{#rows * ROW}`)
		end)
	end
	return finish(rows, lane, face, lanes, draws)
end

-- Several repositories: a straight lane each, from its newest commit down, a picture on its first.
local function lanes_of(rows: { Row }): Graph
	local last: { [number]: number } = {}
	local lane: { number } = {}
	local face: { boolean } = {}
	local draws: { Draw } = {}
	local lanes = 1
	local function join(at: number, from: number, to: number)
		if to > from then
			table.insert(draws, function(x)
				return line(at, `M{x(at)} {from}V{to}`)
			end)
		end
	end
	for i, row in rows do
		local at = row.lane or 0
		local above = last[at]
		lane[i] = at
		face[i] = above == nil or rows[above].author ~= row.author
		if above then
			join(at, y_of(above) + reach(face[above]), y_of(i) - reach(face[i]))
		end
		last[at] = i
		lanes = math.max(lanes, at + 1)
	end
	-- A lane whose last commit shown has parents goes on below the list.
	for at, i in last do
		if #rows[i].parents > 0 then
			join(at, y_of(i) + reach(face[i]), #rows * ROW)
		end
	end
	return finish(rows, lane, face, lanes, draws)
end

-- The commits a search found: their dots without lines, since the commits between them are not in the list.
local function dots(rows: { Row }): Graph
	local lane: { number } = {}
	local lanes = 1
	for i, row in rows do
		lane[i] = row.lane or 0
		lanes = math.max(lanes, lane[i] + 1)
	end
	return finish(rows, lane, {}, lanes, {})
end

return { history = history, lanes = lanes_of, dots = dots }
