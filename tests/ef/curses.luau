-- Empires Front (2026-11-26): the curses (Core/SimCurses), fired from a Siege Workshop: the wolf pack,
-- the flood, the starvation siege and the traitors. Each strikes the nation whose land it lands on,
-- is limited to Rules.LIMITED_USES a match at a price half again dearer each time, spares a new
-- player, and the AI sends them.
-- usage: luau curses.luau (from tests/ef)
task = { spawn = function(f, ...) f(...) end, wait = function() end }
local WorldMap = require("../../src/shared/Core/WorldMap")
WorldMap.put_data("rome", require("./rome_raw"))
local Sim = require("../../src/shared/Core/Sim")
local Defs = require("../../src/shared/Core/Defs")
local Ev = require("../../src/shared/Core/Ev")
local Rules = require("../../src/shared/Core/Rules")
local SimAI = require("../../src/shared/Core/SimAI")
local fails = 0
local function expect(c, w)
	print((if c then "  ok   " else "FAIL ") .. w)
	if not c then fails += 1 end
end
local readi32 = buffer.readi32

expect(Defs.NUKE_KIND_COUNT == 15, "fifteen munitions")
for _, k in { "wolves", "flood", "starve", "traitor" } do
	local n = Defs.nuke_kind_from_name(k)
	expect(n >= 11 and Defs.SIEGE_KINDS[n] and Defs.CURSE_KINDS[n] and Rules.NUKE_LAUNCHER[n] == Defs.S_SILO, k .. ": a curse a Siege Workshop fires")
	expect(Rules.NUKE_INTERCEPT_P[n] == 0 and Rules.LIMITED_USES[n] == 5 and Rules.siege_reload(n) == 900, k .. ": no tower stops it, five a match, 90 s to reload")
	expect(Rules.siege_cost(k, 0.5, 1) == math.floor(Rules.nuke_cost(k) * 1.5), k .. ": half again dearer after a use, whatever the land")
end

local sim = Sim.new(WorldMap.get("rome"), { seed = 21, difficulty = 1, tribes = 60, max_humans = 0 })
for _ = 1, 2000 do sim:step() end
local R = sim.R
local A, best = 0, 0
for o = 1, sim.owner_total do
	if sim.o_alive[o] == 1 and sim.o_kind[o] == Defs.KIND_NATION and sim.o_tiles[o] > best then A, best = o, sim.o_tiles[o] end
end
for o = 1, sim.owner_total do
	sim.o_ai[o] = 0
end
sim.o_gold[A] += 1e10
local base_step = sim.step
sim.step = function(self: any, ...)
	self.o_troops[A] = math.max(self.o_troops[A], self.o_cap[A] * 0.9)
	return base_step(self, ...)
end
local reach = R.launch_range(Defs.N_WOLVES)
-- workshops spread over A's land
local sites = {}
for t = 0, sim.N - 1, 7 do
	if readi32(sim.owner, t * 4) == A and sim:valid_site(A, Defs.S_SILO, t) then
		local far = true
		for _, s in sites do
			if sim.range_d2(s, t) < 900 then far = false break end
		end
		if far and sim:try_build(A, "silo", t) then
			table.insert(sites, t)
			if #sites >= 6 then break end
		end
	end
end
expect(#sites >= 3, "Siege Workshops up (" .. #sites .. ")")
for _ = 1, 120 do sim:step() end
Rules.SIEGE_UNLOCK_TICKS = 100
sim.playing_since = sim.tick - 101

-- what the clients hear
local curse_ev = {}
local ev_real = sim.ev
sim.ev = function(self2, e)
	if e[1] == Ev.CURSE then
		table.insert(curse_ev, e)
	end
	return ev_real(self2, e)
end
local function evs(kind, phase)
	local n = 0
	for _, e in curse_ev do
		if e[3] == kind and (phase == nil or e[5] == phase) then n += 1 end
	end
	return n
end
local function in_reach(u)
	for _, s in sites do
		if sim.range_d2(s, u) <= (reach - 4) ^ 2 then return true end
	end
	return false
end
--- an enemy nation's tile within reach (`pred` on it, if given), a big one first
local function enemy_tile(pred: any?, not_owner: number?)
	local bestt, bests = -1, 0
	for u = 0, sim.N - 1, 5 do
		local o = readi32(sim.owner, u * 4)
		if o > 0 and o ~= A and o ~= not_owner and sim.o_kind[o] == Defs.KIND_NATION and not sim:allied(A, o) and sim.o_tiles[o] > 300 and in_reach(u) and (pred == nil or pred(u, o)) then
			if sim.o_tiles[o] > bests then bestt, bests = u, sim.o_tiles[o] end
		end
	end
	return bestt
end
local function land(uid_count_before)
	for _ = 1, 600 do
		sim:step()
		if #sim.nukes == 0 then return true end
	end
	return false
end
local function reload_all()
	for _, s in sim:structs_of(A, Defs.S_SILO) do s.shots = {} end
end

expect(not sim:launch_nuke(A, "wolves", sites[1]), "no curse on your own land")
local free = -1
for u = 0, sim.N - 1, 3 do
	if readi32(sim.owner, u * 4) == 0 and sim.map:is_contestable(u) and in_reach(u) then free = u break end
end
expect(free < 0 or not sim:launch_nuke(A, "traitor", free), "nor on no one's land")

-- ---------------------------------------------------------------------------------------------
-- the wolf pack
-- ---------------------------------------------------------------------------------------------
local wt = enemy_tile()
local W1 = readi32(sim.owner, wt * 4)
expect(wt >= 0, "a target for the wolves: " .. (sim.o_name[W1] or "?"))
sim.o_troops[W1] = math.max(sim.o_troops[W1], 80000)
local g0 = sim.o_gold[A]
expect(sim:launch_nuke(A, "wolves", wt), "the wolves are loosed")
expect(g0 - sim.o_gold[A] == Rules.curse_cost("wolves", 0) and sim:siege_uses(A, Defs.N_WOLVES) == 1, "at their first price, one use")
expect(land(), "they reached the land")
expect(#sim.packs == 1 and #sim.packs[1].tiles == Rules.WOLVES_PACKS, "three packs roam")
local flow0 = sim.dbg_flow[W1 * 5 + 3]
local farm_hp = 0
for _ = 1, 200 do sim:step() end
local lost = sim.dbg_flow[W1 * 5 + 3] - flow0
expect(lost > 0, string.format("its troops fall to them (%d in 20 s)", lost))
local onland = true
for _, p in sim.packs[1].tiles do
	if p >= 0 and readi32(sim.owner, p * 4) ~= W1 then onland = false end
end
expect(onland, "the packs stay on its land")
expect(evs(Defs.N_WOLVES, 1) >= 40, "the clients see them move (" .. evs(Defs.N_WOLVES, 1) .. " steps)")
for _ = 1, Rules.WOLVES_TICKS do sim:step() end
expect(#sim.packs == 0 and evs(Defs.N_WOLVES, 2) == 1, "and they leave when their time is up")

-- ---------------------------------------------------------------------------------------------
-- the flood
-- ---------------------------------------------------------------------------------------------
reload_all()
local dry = enemy_tile(function(u, o) return not sim:flood_ok(u, o) end)
if dry >= 0 then
	expect(not sim:launch_nuke(A, "flood", dry), "no flood far from water")
end
local ft = enemy_tile(function(u, o) return sim:flood_ok(u, o) end)
local F1 = readi32(sim.owner, ft * 4)
expect(ft >= 0, "a target near water for the flood: " .. (sim.o_name[F1] or "?"))
local tiles0 = sim.o_tiles[F1]
local fo0 = sim.fallout_count
expect(sim:launch_nuke(A, "flood", ft), "the dikes are broken")
expect(land(), "the flood landed")
for _ = 1, 120 do sim:step() end
local drowned = 0
for t = 0, sim.N - 1 do
	local f = buffer.readu8(sim.flags, t)
	if bit32.band(f, Defs.F_FLOOD) ~= 0 then
		drowned += 1
		if bit32.band(f, Defs.F_FALLOUT) == 0 or readi32(sim.owner, t * 4) ~= 0 then drowned = -1e9 end
	end
end
expect(drowned > 20, "the land drowned: free scorched land under water (" .. drowned .. " tiles)")
expect(sim.o_tiles[F1] < tiles0 and tiles0 - sim.o_tiles[F1] <= math.floor(tiles0 * Rules.FLOOD_MAX_SHARE) + 60, string.format("%s lost land, at most its share (%d -> %d)", sim.o_name[F1], tiles0, sim.o_tiles[F1]))
expect(#sim.floods == 0 and evs(Defs.N_FLOOD, 2) == 1, "the water stopped rising")
for _ = 1, Rules.SCORCH_TICKS + 20 do sim:step() end
local left = 0
for t = 0, sim.N - 1 do
	if bit32.band(buffer.readu8(sim.flags, t), Defs.F_FLOOD) ~= 0 then left += 1 end
end
expect(left == 0, "and drained away with the scorch (" .. left .. " left)")

-- ---------------------------------------------------------------------------------------------
-- the starvation siege
-- ---------------------------------------------------------------------------------------------
reload_all()
local st = enemy_tile(nil, nil)
local S1 = readi32(sim.owner, st * 4)
sim.o_troops[S1] = math.min(sim.o_troops[S1], sim.o_cap[S1] * 0.3)
local inc0 = sim:_income_of(S1)
expect(sim:launch_nuke(A, "starve", st), "an army marches to lay siege")
expect(land(), "the siege is laid")
expect(sim:is_starving(S1), sim.o_name[S1] .. " starves")
expect(math.abs(sim:_income_of(S1) - inc0 * (1 - Rules.STARVE_GOLD_CUT)) < inc0 * 0.1 + 1, string.format("its income falls by half (%.0f -> %.0f)", inc0, sim:_income_of(S1)))
local tr0 = sim.o_troops[S1]
for _ = 1, 100 do sim:step() end
expect(sim.o_troops[S1] < tr0, string.format("its army shrinks, none raised (%d -> %d)", tr0, sim.o_troops[S1]))
local snap = sim:snapshot()
expect(snap.starve ~= nil and #snap.starve == 1 and snap.starve[1][1] == S1, "the snapshot lists the siege")
for _ = 1, Rules.STARVE_TICKS do sim:step() end
expect(not sim:is_starving(S1) and #sim.starve_list == 0 and evs(Defs.N_STARVE, 2) == 1, "the siege lifts when its time is up")

-- ---------------------------------------------------------------------------------------------
-- the traitors
-- ---------------------------------------------------------------------------------------------
reload_all()
local tt = enemy_tile()
local T1 = readi32(sim.owner, tt * 4)
sim.o_gold[T1] = 2000000
local land1 = sim.o_tiles[T1]
local owners0 = sim.owner_total
local ga = sim.o_gold[A]
expect(sim:launch_nuke(A, "traitor", tt), "the traitors ride out")
local paid = ga - sim.o_gold[A]
expect(land(), "they arrived")
expect(sim.o_gold[A] - (ga - paid) >= 2000000 * Rules.TRAITOR_GOLD - 1, "they bring a share of its treasury")
for _ = 1, Rules.TRAITOR_LAND_TICKS + 20 do sim:step() end
local rid = 0
for o = owners0 + 1, sim.owner_total do
	if sim.o_alive[o] == 1 then rid = o end
end
expect(rid > 0 and string.find(sim.o_name[rid], "Free") == 1, "a province broke away: " .. (sim.o_name[rid] or "?"))
expect(rid > 0 and sim.o_tiles[rid] > 0 and sim.o_tiles[T1] < land1, string.format("with its land (%d tiles; %d -> %d)", rid > 0 and sim.o_tiles[rid] or 0, land1, sim.o_tiles[T1]))
expect(rid > 0 and sim:allied(A, rid), "allied to the one who paid the traitors")
expect(evs(Defs.N_TRAITOR, 2) == 1, "the clients saw it done")

-- ---------------------------------------------------------------------------------------------
-- limits, the snapshot, new players
-- ---------------------------------------------------------------------------------------------
sim.o_curse_used[Defs.N_WOLVES][A] = 5
reload_all()
expect(not sim:launch_nuke(A, "wolves", enemy_tile()), "five wolf packs a match, no more")
local rows = sim:snapshot().plague_uses
local mine = nil
for _, r in rows do
	if r[1] == A then mine = r end
end
expect(mine ~= nil and mine[4] == 5 and mine[5] == 1 and mine[6] == 1 and mine[7] == 1, "the snapshot carries the curses' uses")
local rk = readi32(sim.owner, enemy_tile() * 4)
sim.o_rookie[rk] = 1
local rkt = enemy_tile(function(_, o) return o == rk end)
expect(not sim:launch_nuke(A, "starve", rkt), "a new player is safe from them")
sim.o_rookie[rk] = 0

-- a curse whose target tile was lost meanwhile (drowned by a flood that got there first) strikes the
-- target's land nearest it; one landing on an ally (the traitors' free nation) spares it
do
	local wt2 = enemy_tile(function(u, o) return o ~= T1 and o ~= S1 end)
	local V = readi32(sim.owner, wt2 * 4)
	sim:set_owner(wt2, 0)
	local n = { uid = 999001, kind = Defs.N_STARVE, owner = A, to_tile = wt2, target_owner = V }
	sim:_curse_land(n)
	expect(sim:is_starving(V) and n.to_tile ~= wt2, "a lost target tile: the siege falls on " .. sim.o_name[V] .. "'s land nearest it")
	local ally = rid
	if ally > 0 and sim.o_alive[ally] == 1 and sim:allied(A, ally) then
		local at = -1
		for t = 0, sim.N - 1 do
			if readi32(sim.owner, t * 4) == ally then at = t break end
		end
		local before = #sim.packs
		sim:_curse_land({ uid = 999002, kind = Defs.N_WOLVES, owner = A, to_tile = at, target_owner = ally })
		expect(#sim.packs == before, "an ally is spared")
	end
end

-- the AI sends them
local ai = SimAI.new(sim)
local seen = {}
for i = 1, 60 do
	local k = ai:_pick_curse(sim, A, T1, function() return true end)
	if k >= 0 then seen[k] = true end
end
local n = 0
for k in seen do
	n += 1
	expect(Defs.CURSE_KINDS[k], "the AI picks " .. Defs.NUKE_NAMES[k])
end
expect(n >= 2, "the AI picks among the curses (" .. n .. ")")

print(if fails == 0 then "all ok" else fails .. " FAILED")
