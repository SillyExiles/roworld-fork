-- Empires Front (2026-11-26): a real AI match (Rome) where one nation sends the four curses (a wolf pack,
-- a flood, a starvation siege, traitors) at its neighbours; prints what the map and FxLayer need to draw
-- them (a preview video). usage: luau tests/ef/curse_dump.luau > out.txt
task = { spawn = function(f, ...) f(...) end, wait = function() end }
local WorldMap = require("../../src/shared/Core/WorldMap")
WorldMap.put_data("rome", require("./rome_raw"))
local Sim = require("../../src/shared/Core/Sim")
local Defs = require("../../src/shared/Core/Defs")
local Ev = require("../../src/shared/Core/Ev")
local Rules = require("../../src/shared/Core/Rules")
local Era = require("../../src/shared/Core/Era")
Era.set("rome")
local sim = Sim.new(WorldMap.get("rome"), { seed = 3, difficulty = 2, tribes = 60, max_humans = 0 })
for _ = 1, 4600 do sim:step() end
local W, H, N = sim.W, sim.H, sim.N
local owner = sim.owner
-- the launcher: a big nation; its enemy neighbours
local A, best = 0, 0
for o = 1, sim.owner_total do
	if sim.o_alive[o] == 1 and sim.o_kind[o] == Defs.KIND_NATION and sim.o_tiles[o] > best then A, best = o, sim.o_tiles[o] end
end
sim.o_gold[A] += 1e9
for _, q in sim:allies_of(A) do sim:end_alliance(A, q, 0, true) end
sim.o_ai[A] = 0
-- an ally (spared by the rain): a neighbour
local function inside(o, near, depth)
	-- a tile of `o` about `depth` tiles in from the border, toward its middle
	local sx, sy, n = 0, 0, 0
	for t = 0, N - 1, 13 do if buffer.readi32(owner, t * 4) == o then sx += t % W; sy += t // W; n += 1 end end
	local cx, cy = sx / math.max(n, 1), sy / math.max(n, 1)
	local bx, by = near % W, near // W
	local best_t, bd = -1, math.huge
	for t = 0, N - 1, 3 do
		if buffer.readi32(owner, t * 4) == o then
			local x, y = t % W, t // W
			local d = math.abs(math.sqrt((x - bx) ^ 2 + (y - by) ^ 2) - depth) + 0.2 * math.sqrt((x - cx) ^ 2 + (y - cy) ^ 2)
			if d < bd then bd, best_t = d, t end
		end
	end
	return best_t
end
local function border_tile(a, b)
	for t = 0, N - 1, 2 do
		if buffer.readi32(owner, t * 4) == b then
			for _, u in { t - 1, t + 1, t - W, t + W } do
				if u >= 0 and u < N and buffer.readi32(owner, u * 4) == a then return t end
			end
		end
	end
	return -1
end
local nb = sim:_neighbor_owners(A)
local ALLY, C, D = 0, 0, 0
local cand = {}
for _, o in nb do
	if sim.o_kind[o] == Defs.KIND_NATION and sim.o_alive[o] == 1 and sim.o_rookie[o] ~= 1 then table.insert(cand, o) end
end
table.sort(cand, function(a, b) return sim.o_tiles[a] > sim.o_tiles[b] end)
-- C: the biggest whose border with A is away from the map's edges (the camera frames it)
local ci = 1
for i, o in cand do
	local b = border_tile(A, o)
	if b >= 0 and b % W > 150 and b % W < W - 150 and b // W > 150 and b // W < H - 150 then ci = i break end
end
C = table.remove(cand, ci) or 0
local di = 1
for i, o in cand do
	local b = border_tile(A, o)
	if b >= 0 and b // W > 120 and b // W < H - 120 then di = i break end
end
D = table.remove(cand, di) or 0
ALLY = cand[1] or 0
sim:form_alliance(A, ALLY)
-- workshops: 4 on A's land 40-160 tiles from its border with C
local bt0 = -1
for t = 0, N - 1, 2 do
	if buffer.readi32(owner, t * 4) == C then
		for _, u in { t - 1, t + 1, t - W, t + W } do
			if u >= 0 and u < N and buffer.readi32(owner, u * 4) == A then bt0 = t break end
		end
	end
	if bt0 >= 0 then break end
end
local placed = 0
for t = 0, N - 1, 37 do
	if placed >= 4 then break end
	local d2 = (t % W - bt0 % W) ^ 2 + (t // W - bt0 // W) ^ 2
	if d2 > 40 ^ 2 and d2 < 160 ^ 2 and buffer.readi32(owner, t * 4) == A and sim:valid_site(A, Defs.S_SILO, t) and sim:try_build(A, "silo", t) then placed += 1 end
end
for _ = 1, Rules.BUILD_TICKS[Defs.S_SILO] + 20 do sim:step() end
local silos = sim:structs_of(A, Defs.S_SILO)
local out = {}
local function p(...) table.insert(out, table.concat({ ... }, "\t")) end
p("HDR", W, H, A, ALLY, sim.o_name[A], sim.o_name[ALLY], sim.R.K_LIN)
local cols_sent = 0
local function cols()
	for o = cols_sent + 1, sim.owner_total do p("COL", o, sim.o_color[o], sim.o_name[o]) end
	cols_sent = sim.owner_total
end
cols()
for y = 0, H - 1 do
	local r = table.create(W)
	for x = 0, W - 1 do
		local t = y * W + x
		r[x + 1] = if sim.map:is_land(t) then buffer.readi32(owner, t * 4) else -1
	end
	table.insert(out, "ROW " .. table.concat(r, ","))
end
for _, s in silos do p("SILO", s.tile) end
p("T0", sim.tick)
local function step()
	local d = sim:step()
	cols()
	for _, v in d.tiles do p("TK", d.t, v // 1024, v % 1024) end
	for _, v in d.flags do
		p("FL", d.t, v // 256, v % 256)
	end
	for _, e in d.ev do
		local k = e[1]
		if k == Ev.NUKE or k == Ev.BOOM or k == Ev.CURSE then
			local s = { "EV", d.t, k }
			for i = 2, #e do table.insert(s, tostring(e[i])) end
			table.insert(out, table.concat(s, "\t"))
		end
	end
end
local function reload() for _, w in sim:structs_of(A, Defs.S_SILO) do w.shots = {} end end
for o = 1, sim.owner_total do p("SPAWN", o, sim.o_spawn_tile[o]) end
for _, s in sim.struct_list do
	if not s.dead and s.kind == Defs.S_FARM then p("FARM", s.tile) end
end
local function solid(o, near, reach)
	local best_t, bs = inside(o, near, 30), -1
	local bx, by = near % W, near // W
	for y = math.max(20, by - reach), math.min(H - 21, by + reach), 6 do
		for x = math.max(20, bx - reach), math.min(W - 21, bx + reach), 6 do
			local t = y * W + x
			if buffer.readi32(owner, t * 4) == o then
				local sc = 0
				for dy = -18, 18, 4 do
					for dx = -18, 18, 4 do
						if buffer.readi32(owner, ((y + dy) * W + x + dx) * 4) == o then sc += 1 end
					end
				end
				if sc > bs then bs, best_t = sc, t end
			end
		end
	end
	return best_t
end
Rules.SIEGE_UNLOCK_TICKS = 100
sim.playing_since = sim.tick - 101
local reach = sim.R.launch_range(Defs.N_WOLVES)
local function in_reach(t)
	for _, w in sim:structs_of(A, Defs.S_SILO) do
		if sim.range_d2(w.tile, t) < (reach - 5) ^ 2 then return true end
	end
	return false
end
-- 1) the wolf pack on C
local bt = border_tile(A, C)
local c1 = solid(C, bt, 150)
p("SCENE", sim.tick, "wolves", c1, sim.o_name[C])
reload()
p("LOG", "wolves " .. tostring(sim:launch_nuke(A, "wolves", c1)) .. "\n")
for _ = 1, 260 do step() end
-- 2) the flood: C's (or D's) land along water, within reach
reload()
local ft, fo = -1, 0
for _, o in { C, D } do
	local b = border_tile(A, o)
	local bx, by = b % W, b // W
	local bd = math.huge
	for t = 0, N - 1, 5 do
		if buffer.readi32(owner, t * 4) == o and in_reach(t) then
			local d = (t % W - bx) ^ 2 + (t // W - by) ^ 2
			if d < bd and t % W > 60 and t % W < W - 60 and t // W > 40 and t // W < H - 40 and sim:flood_ok(t, o) then
				-- (land around it, not a sliver of coast)
				local land = 0
				for dy = -10, 10, 5 do for dx = -10, 10, 5 do if buffer.readi32(owner, (t + dy * W + dx) * 4) == o then land += 1 end end end
				if land >= 14 then bd, ft, fo = d, t, o end
			end
		end
	end
	if ft >= 0 then break end
end
p("SCENE", sim.tick, "flood", ft, sim.o_name[fo])
p("LOG", "flood " .. tostring(sim:launch_nuke(A, "flood", ft)) .. "\n")
for _ = 1, 200 do step() end
-- 3) the starvation siege on D, where its Farms are
reload()
local bt2 = border_tile(A, D)
local d1 = solid(D, bt2, 150)
local bestf, bn = d1, 0
for _, s in sim.struct_list do
	if not s.dead and s.kind == Defs.S_FARM and s.owner == D and in_reach(s.tile) then
		local n = 0
		for _, s2 in sim.struct_list do
			if not s2.dead and s2.kind == Defs.S_FARM and s2.owner == D and sim.range_d2(s.tile, s2.tile) < 900 then n += 1 end
		end
		if n > bn then bn, bestf = n, s.tile end
	end
end
p("SCENE", sim.tick, "starve", bestf, sim.o_name[D])
p("LOG", "starve " .. tostring(sim:launch_nuke(A, "starve", bestf)) .. " farms near " .. bn .. "\n")
for _ = 1, 200 do step() end
-- 4) the traitors in C
reload()
sim.o_gold[C] = math.max(sim.o_gold[C], 3000000)
local c2 = inside(C, bt, 60)
p("SCENE", sim.tick, "traitor", c2, sim.o_name[C])
p("LOG", "traitor " .. tostring(sim:launch_nuke(A, "traitor", c2)) .. "\n")
for _ = 1, 280 do step() end
p("END", sim.tick)
print(table.concat(out, "\n"))
