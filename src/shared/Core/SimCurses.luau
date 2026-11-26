--!native
-- Empires Front (2026-11-26): the curses, the dark arts of medieval war (mixin of the flattened Sim
-- class, like SimNukes). A Siege Workshop fires them like the plague, at a nation's land (no tower
-- stops them; a new player is safe from them; aimed at an ally they break the alliance: SimNukes
-- launch_nuke), each Rules.LIMITED_USES a player a match, half again dearer each time
-- (Rules.curse_cost):
--   * the wolf pack (Defs.N_WOLVES): Rules.WOLVES_PACKS packs roam the struck nation's land for
--     Rules.WOLVES_TICKS, its troops falling to them and its Farms' herds mauled (_packs_tick);
--   * the flood (Defs.N_FLOOD): the dikes broken, the water from a sea, lake or river near where it
--     lands rises over the nation's land, a tile deeper each Rules.FLOOD_WAVE ticks: the land drowns
--     (scorched land drawn as water, Defs.F_FLOOD), its buildings swept away, its troops drowned
--     (_floods_tick);
--   * the starvation siege (Defs.N_STARVE): the nation raises no troops and loses some each second,
--     its income halved, the Farms round where it lands burned (_starve_tick, Sim._income_of);
--   * the traitors (Defs.N_TRAITOR): the province where they land breaks away as a free nation, the
--     launcher's ally, and they bring the launcher a share of the treasury (SimNukes._blight_start,
--     style "traitor").
-- Every step is told to the clients as Ev.CURSE (uid, kind, victim, phase 0 landed / 1 step / 2 over,
-- tile, then the kind's own: a pack's last tile and number; tiles drowned; the siege's end tick, who laid
-- it and the Farms it burned; the gold the traitors stole and who paid them, then the free nation and
-- tiles it took): Map/FxLayer.curse draws them.

local Defs = require("./Defs")
local Ev = require("./Ev")
local Rules = require("./Rules")
local SimState = require("./SimState")
local NumberFormat = require("./NumberFormat")

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readi32 = buffer.readi32

local filled = SimState.filled
local MAXO = Defs.MAX_OWNERS

local N_WOLVES = Defs.N_WOLVES
local N_FLOOD = Defs.N_FLOOD
local N_STARVE = Defs.N_STARVE
local N_TRAITOR = Defs.N_TRAITOR
local CURSE_KINDS = Defs.CURSE_KINDS
local F_FALLOUT = Defs.F_FALLOUT
local F_FLOOD = Defs.F_FLOOD
local S_FARM = Defs.S_FARM

local SimCurses = {}

--- Phases of Ev.CURSE.
SimCurses.LANDED = 0
SimCurses.STEP = 1
SimCurses.OVER = 2

function SimCurses.install(C)
	function C:_init_curses()
		-- how many times each player sent each curse (Rules.LIMITED_USES)
		self.o_curse_used = {} :: { [number]: { number } }
		for k in CURSE_KINDS do
			self.o_curse_used[k] = filled(MAXO, 0)
		end
		-- the wolf packs roaming, the floods rising
		self.packs = {} :: { any }
		self.floods = {} :: { any }
		-- the starvation siege on each owner: until when, who laid it; the besieged in a list
		self.o_starve_until = filled(MAXO, 0)
		self.o_starve_src = filled(MAXO, 0)
		self.starve_list = {} :: { number }
	end

	--- How many times `id` sent curse `kind` this match.
	function C:curse_uses(id: number, kind: number): number
		local u = self.o_curse_used[kind]
		return if u ~= nil then u[id] or 0 else 0
	end

	--- A curse sent: one more use (the clients hear it as Ev.PLAGUE_USES, by kind).
	function C:_curse_used(id: number, kind: number)
		local u = self.o_curse_used[kind]
		if u == nil then
			return
		end
		u[id] += 1
		self:ev({ Ev.PLAGUE_USES, id, u[id], kind })
	end

	--- Whether `id` is under a starvation siege now (it raises no troops, its income is cut).
	function C:is_starving(id: number): boolean
		return (self.o_starve_until[id] or 0) > self.tick
	end

	--- Whether a flood aimed at tile `t` (on `victim`'s land) finds water to rise from: a sea, lake or
	--- river tile within the flood's outer radius that touches `victim`'s land.
	function C:flood_ok(t: number, victim: number): boolean
		if t < 0 or t >= self.N or victim <= 0 then
			return false
		end
		local _, outer = self.R.nuke_radii(N_FLOOD)
		local map = self.map
		local owner = self.owner
		local W = self.W
		local NW = self.N - W
		for _, w in self:disk_tiles(t, outer, false) do
			if not map:is_water(w) then
				continue
			end
			local x = w % W
			if
				(x > 0 and readi32(owner, (w - 1) * 4) == victim)
				or (x < W - 1 and readi32(owner, (w + 1) * 4) == victim)
				or (w >= W and readi32(owner, (w - W) * 4) == victim)
				or (w < NW and readi32(owner, (w + W) * 4) == victim)
			then
				return true
			end
		end
		return false
	end

	--- The tile of `o`'s land nearest `t` within `r` tiles (-1: none).
	function C:_curse_retarget(t: number, o: number, r: number): number
		local owner = self.owner
		local range_d2 = self.range_d2
		local best, bd = -1, math.huge
		for _, u in self:disk_tiles(t, r, true) do
			if readi32(owner, u * 4) == o then
				local d = range_d2(t, u)
				if d < bd then
					best, bd = u, d
				end
			end
		end
		return best
	end

	--- A curse landing on tile n.to_tile: it strikes whoever holds that land now. (Land its target
	--- lost meanwhile, drowned or taken: the target's land nearest it, within Rules.CURSE_RETARGET.)
	--- An ally or a teammate of the launcher is spared (a curse aimed at an ally broke the alliance
	--- when it left).
	function C:_curse_land(n: any)
		local to = n.to_tile
		local victim = readi32(self.owner, to * 4)
		local tg = n.target_owner
		if victim ~= tg and tg > 0 and tg ~= n.owner and self.o_alive[tg] == 1 then
			local near = self:_curse_retarget(to, tg, Rules.CURSE_RETARGET / self.R.K_LIN)
			if near >= 0 then
				to, victim = near, tg
				n.to_tile = near
			end
		end
		local kind = n.kind
		local title = string.lower(Defs.NUKE_TITLES[kind])
		self:ev({ Ev.BOOM, n.uid, kind, to, 3, n.owner })
		if victim <= 0 or victim == n.owner or self.o_alive[victim] ~= 1 or self:allied(n.owner, victim) then
			self:msg(n.owner, Defs.MSG_INFO, string.format("The %s found no one to strike", title))
			return
		end
		-- (a new player never suffers them)
		if self.o_rookie[victim] == 1 then
			self:msg(n.owner, Defs.MSG_INFO, string.format("%s is new to war: the %s spared them", self.o_name[victim], title))
			return
		end
		self:add_grudge(victim, n.owner, Rules.NUKE_GRUDGE_TICKS)
		if kind == N_WOLVES then
			self:_wolves_land(n, victim)
		elseif kind == N_FLOOD then
			self:_flood_land(n, victim)
		elseif kind == N_STARVE then
			self:_starve_land(n, victim)
		elseif kind == N_TRAITOR then
			self:_traitor_land(n, victim)
		end
	end

	-- =========================================================================================
	-- The wolf pack
	-- =========================================================================================

	function C:_wolves_land(n: any, victim: number)
		local to = n.to_tile
		local rng = self.rng
		local pk = {
			uid = n.uid,
			victim = victim,
			src = n.owner,
			until_tick = self.tick + Rules.WOLVES_TICKS,
			tiles = {} :: { number },
			angs = {} :: { number },
		}
		local base = rng:randf() * math.pi * 2
		for i = 1, Rules.WOLVES_PACKS do
			pk.tiles[i] = to
			pk.angs[i] = base + (i - 1) * math.pi * 2 / Rules.WOLVES_PACKS
		end
		table.insert(self.packs, pk)
		self:ev({ Ev.CURSE, n.uid, N_WOLVES, victim, SimCurses.LANDED, to, Rules.WOLVES_PACKS })
		local o_name = self.o_name
		self:msg(victim, Defs.MSG_ALERT, string.format("%s loosed wolf packs on your land! They hunt your troops and your herds", o_name[n.owner]))
		self:msg(n.owner, Defs.MSG_INFO, string.format("Your wolf packs hunt in %s", o_name[victim]))
		self:msg_others(victim, Defs.MSG_INFO, string.format("Wolves roam the land of %s", o_name[victim]))
	end

	--- Where a pack at `p` heading `ang` goes next on `victim`'s land: `stride` tiles on, turning a
	--- little at random; away from the land's edge when the way ahead isn't the victim's. -1: nowhere.
	function C:_pack_next(p: number, ang: number, stride: number, victim: number): (number, number)
		local W, H = self.W, self.H
		local owner = self.owner
		local rng = self.rng
		local x0, y0 = p % W, p // W
		local a0 = ang + (rng:randf() - 0.5) * 1.2
		for i = 0, 7 do
			-- (straight on first, then ever wider turns either way)
			local turn = (if i % 2 == 0 then 1 else -1) * ((i + 1) // 2) * math.pi / 4
			local a = a0 + turn
			local x = math.floor(x0 + math.cos(a) * stride + 0.5)
			local y = math.floor(y0 + math.sin(a) * stride + 0.5)
			if x >= 0 and x < W and y >= 0 and y < H then
				local t = y * W + x
				if readi32(owner, t * 4) == victim then
					return t, a
				end
			end
		end
		return if readi32(owner, p * 4) == victim then p else -1, ang + math.pi
	end

	--- Each Rules.WOLVES_STEP ticks every pack moves on, the nation loses troops to it, and the Farms
	--- near it lose their herds; the packs scatter when their time is up or their prey's land is gone.
	function C:_packs_tick()
		local list = self.packs
		local tick = self.tick
		local i = 1
		while i <= #list do
			local pk = list[i]
			local victim = pk.victim
			local over = tick >= pk.until_tick or self.o_alive[victim] ~= 1 or self.o_tiles[victim] <= 0
			if not over and (tick - pk.until_tick) % Rules.WOLVES_STEP == 0 then
				local stride = math.max(1, Rules.WOLVES_STRIDE_FULL / self.R.K_LIN)
				local maul = Rules.WOLVES_MAUL_FULL / self.R.K_LIN
				local m2 = maul * maul
				local r = math.ceil(maul)
				local alive = 0
				for j = 1, #pk.tiles do
					local p = pk.tiles[j]
					if p < 0 then
						continue
					end
					local q, a = self:_pack_next(p, pk.angs[j], stride, victim)
					pk.tiles[j], pk.angs[j] = q, a
					if q < 0 then
						continue
					end
					alive += 1
					-- (each pack: a bite of the army, Rules.WOLVES_BITE a second)
					local loss = self.o_troops[victim] * Rules.WOLVES_BITE * Rules.WOLVES_STEP / Rules.TICK_RATE
					self.dbg_flow[victim * 5 + 3] += loss
					self.o_troops[victim] -= loss
					for _, s in self:structs_in_box(q, r, r, S_FARM) do
						if not s.dead and s.owner == victim and self.range_d2(q, s.tile) <= m2 then
							self:damage_struct(s, Rules.WOLVES_MAUL_DMG, pk.src)
						end
					end
					self:ev({ Ev.CURSE, pk.uid, N_WOLVES, victim, SimCurses.STEP, q, p, j })
				end
				over = alive == 0
			end
			if over then
				list[i] = list[#list]
				list[#list] = nil
				self:ev({ Ev.CURSE, pk.uid, N_WOLVES, victim, SimCurses.OVER, pk.tiles[1] or -1 })
				if self.o_alive[victim] == 1 then
					self:msg(victim, Defs.MSG_GOOD, "The wolves have left your land")
				end
				continue
			end
			i += 1
		end
	end

	-- =========================================================================================
	-- The flood
	-- =========================================================================================

	function C:_flood_land(n: any, victim: number)
		local to = n.to_tile
		local inner, outer = self.R.nuke_radii(N_FLOOD)
		local map = self.map
		local owner = self.owner
		local W = self.W
		local NW = self.N - W
		local fl = {
			uid = n.uid,
			victim = victim,
			src = n.owner,
			at = to,
			reach2 = outer * outer,
			depth = 0,
			max_depth = math.max(1, math.floor(inner + 0.5)),
			front = {} :: { number },
			seen = {} :: { [number]: boolean },
			taken = 0,
			budget = math.max(Rules.PLAGUE_LAND_MIN, math.floor(self.o_tiles[victim] * Rules.FLOOD_MAX_SHARE)),
			before = self.o_tiles[victim],
		}
		-- (the shore first: the victim's land that touches the water within reach)
		local range_d2 = self.range_d2
		local function seed(u: number)
			if not fl.seen[u] and readi32(owner, u * 4) == victim and range_d2(to, u) <= fl.reach2 then
				fl.seen[u] = true
				table.insert(fl.front, u)
			end
		end
		for _, w in self:disk_tiles(to, outer, false) do
			if map:is_water(w) then
				local x = w % W
				if x > 0 then seed(w - 1) end
				if x < W - 1 then seed(w + 1) end
				if w >= W then seed(w - W) end
				if w < NW then seed(w + W) end
			end
		end
		local o_name = self.o_name
		if #fl.front == 0 then
			self:msg(n.owner, Defs.MSG_INFO, string.format("The flood found no water near %s's land", o_name[victim]))
			self:ev({ Ev.CURSE, n.uid, N_FLOOD, victim, SimCurses.OVER, to })
			return
		end
		table.insert(self.floods, fl)
		self:ev({ Ev.CURSE, n.uid, N_FLOOD, victim, SimCurses.LANDED, to })
		self:msg(victim, Defs.MSG_ALERT, string.format("%s broke the dikes: the water rises over your land!", o_name[n.owner]))
		self:msg(n.owner, Defs.MSG_INFO, string.format("The flood rises over the land of %s", o_name[victim]))
		self:msg_others(victim, Defs.MSG_INFO, string.format("A flood drowns the land of %s", o_name[victim]))
	end

	--- Drowns tile `t`: scorched land (SimNukes._scorch, for Rules.SCORCH_TICKS) that is water.
	function C:_drown(t: number)
		local flags = self.flags
		local f = readu8(flags, t)
		if bit32.band(f, F_FALLOUT) ~= 0 then
			if bit32.band(f, F_FLOOD) == 0 then
				f = bit32.bor(f, F_FLOOD)
				writeu8(flags, t, f)
				table.insert(self.d_flags, t * 256 + f)
			end
		else
			-- (_scorch tells the clients the new flags, the water with them)
			writeu8(flags, t, bit32.bor(f, F_FLOOD))
		end
		self:_scorch(t)
	end

	--- Each Rules.FLOOD_WAVE ticks every flood rises a tile further inland over its victim's land
	--- (within its reach of where it landed, up to its depth and Rules.FLOOD_MAX_SHARE of the land).
	function C:_floods_tick()
		local list = self.floods
		if (self.tick % Rules.FLOOD_WAVE) ~= 0 then
			return
		end
		local owner = self.owner
		local W = self.W
		local NW = self.N - W
		local range_d2 = self.range_d2
		local i = 1
		while i <= #list do
			local fl = list[i]
			local victim = fl.victim
			local took = {}
			local nxt = {}
			local function push(u: number)
				if not fl.seen[u] and readi32(owner, u * 4) == victim and range_d2(fl.at, u) <= fl.reach2 then
					fl.seen[u] = true
					table.insert(nxt, u)
				end
			end
			for _, t in fl.front do
				if fl.taken >= fl.budget then
					break
				end
				if readi32(owner, t * 4) ~= victim then
					continue
				end
				self:set_owner(t, 0)
				self:_drown(t)
				fl.taken += 1
				table.insert(took, t)
				local x = t % W
				if x > 0 then push(t - 1) end
				if x < W - 1 then push(t + 1) end
				if t >= W then push(t - W) end
				if t < NW then push(t + W) end
			end
			fl.depth += 1
			fl.front = nxt
			-- (the troops on the drowned land drown with it)
			if #took > 0 and self.o_tiles[victim] >= 0 then
				local before = self.o_tiles[victim] + #took
				local f = (self.o_tiles[victim] / math.max(1, before)) ^ Rules.FLOOD_TROOP_POW
				local lost = self.o_troops[victim] * (1 - f)
				self.dbg_flow[victim * 5 + 3] += lost
				self.o_troops[victim] -= lost
				if self.o_tiles[victim] <= 0 then
					self.o_killer[victim] = fl.src
				end
			end
			local done = fl.depth >= fl.max_depth or #nxt == 0 or fl.taken >= fl.budget or self.o_alive[victim] ~= 1
			local e = { Ev.CURSE, fl.uid, N_FLOOD, victim, if done then SimCurses.OVER else SimCurses.STEP, fl.at }
			local m = math.min(#took, Rules.PLAGUE_FX_TILES)
			for j = 1, m do
				table.insert(e, took[math.max(1, math.floor(j * #took / m))])
			end
			self:ev(e)
			if done then
				list[i] = list[#list]
				list[#list] = nil
				if fl.taken > 0 and self.o_alive[victim] == 1 then
					self:msg(victim, Defs.MSG_BAD, string.format("The flood drowned %d tiles of your land", fl.taken))
				end
				continue
			end
			i += 1
		end
	end

	-- =========================================================================================
	-- The starvation siege
	-- =========================================================================================

	function C:_starve_land(n: any, victim: number)
		local to = n.to_tile
		local tick = self.tick
		local was = self.o_starve_until[victim] > tick
		local u = math.max(self.o_starve_until[victim], tick + Rules.STARVE_TICKS)
		self.o_starve_until[victim] = u
		self.o_starve_src[victim] = n.owner
		-- (no troops raised meanwhile: the plague's halt, Sim's growth)
		self.o_plague_halt[victim] = math.max(self.o_plague_halt[victim], u)
		if not was then
			table.insert(self.starve_list, victim)
		end
		-- (the Farms round where it landed burn)
		local _, outer = self.R.nuke_radii(N_STARVE)
		local r = math.ceil(outer)
		local r2 = outer * outer
		local burned = 0
		local e = { Ev.CURSE, n.uid, N_STARVE, victim, SimCurses.LANDED, to, u, n.owner }
		for _, s in self:structs_in_box(to, r, r, S_FARM) do
			if not s.dead and s.owner == victim and self.range_d2(to, s.tile) <= r2 then
				-- (the clients see the first few burn: Map/FxLayer.curse_landed)
				if burned < 8 then
					table.insert(e, s.tile)
				end
				self:destroy_struct(s)
				burned += 1
			end
		end
		self:ev(e)
		local o_name = self.o_name
		self:msg(
			victim,
			Defs.MSG_ALERT,
			string.format("%s lays siege to your land: your army starves and raises no troops for %d s", o_name[n.owner], math.ceil((u - tick) / Rules.TICK_RATE))
		)
		if burned > 0 then
			self:msg(victim, Defs.MSG_BAD, string.format("The besiegers burned %d of your Farms", burned))
		end
		self:msg(n.owner, Defs.MSG_INFO, string.format("Your army lays siege to %s", o_name[victim]))
		self:msg_others(victim, Defs.MSG_INFO, string.format("%s starves under siege", o_name[victim]))
	end

	--- The besieged lose troops each tick; the siege lifts when its time is up.
	function C:_starve_tick()
		local list = self.starve_list
		local tick = self.tick
		local o_troops = self.o_troops
		local i = 1
		while i <= #list do
			local o = list[i]
			if tick >= self.o_starve_until[o] or self.o_alive[o] ~= 1 then
				self.o_starve_until[o] = 0
				list[i] = list[#list]
				list[#list] = nil
				self:ev({ Ev.CURSE, 0, N_STARVE, o, SimCurses.OVER, -1, 0, 0 })
				if self.o_alive[o] == 1 then
					self:msg(o, Defs.MSG_GOOD, "The siege is lifted: your army eats again")
				end
				continue
			end
			local loss = o_troops[o] * Rules.STARVE_LOSS_PER_S / Rules.TICK_RATE
			self.dbg_flow[o * 5 + 3] += loss
			o_troops[o] -= loss
			i += 1
		end
	end

	--- Snapshot rows of the besieged: { owner, until_tick, who laid it }.
	function C:starve_rows(): { { number } }
		local out = {}
		for _, o in self.starve_list do
			table.insert(out, { o, self.o_starve_until[o], self.o_starve_src[o] })
		end
		table.sort(out, function(a, b)
			return a[1] < b[1]
		end)
		return out
	end

	-- =========================================================================================
	-- The traitors
	-- =========================================================================================

	function C:_traitor_land(n: any, victim: number)
		local to = n.to_tile
		local o_name = self.o_name
		-- (they bring the launcher a share of the treasury)
		local stolen = math.floor(self.o_gold[victim] * Rules.TRAITOR_GOLD)
		if stolen > 0 then
			self.o_gold[victim] -= stolen
			self.o_gold[n.owner] += stolen
		end
		self:_blight_start(victim, to, n.owner, {
			traitor = true,
			uid = n.uid,
			share = Rules.TRAITOR_LAND_SHARE,
			ticks = Rules.TRAITOR_LAND_TICKS,
		})
		self:ev({ Ev.CURSE, n.uid, N_TRAITOR, victim, SimCurses.LANDED, to, stolen, n.owner })
		self:msg(victim, Defs.MSG_ALERT, string.format("Traitors bought by %s raise a province against you!", o_name[n.owner]))
		if stolen > 0 then
			self:msg(victim, Defs.MSG_BAD, string.format("The traitors fled with %s of your gold", NumberFormat.render_number(stolen)))
			self:msg(n.owner, Defs.MSG_GOOD, string.format("Your traitors bring you %s gold from %s", NumberFormat.render_number(stolen), o_name[victim]))
		else
			self:msg(n.owner, Defs.MSG_INFO, string.format("Your traitors raise a province of %s", o_name[victim]))
		end
	end

	--- The free nation the traitors raise on `b.victim`'s land (tile `t`): "Free <province>", in the
	--- traitors' purple (Rules.TRAITOR_TINT), allied to the one who paid them when alliances allow.
	function C:_traitor_nation(b: any, t: number): number
		local victim = b.victim
		local rid, name, pname = self:_free_nation(victim, t, 150, 60, 200, Rules.TRAITOR_TINT)
		if rid <= 0 then
			return -1
		end
		local src = b.src
		if src > 0 and self.o_alive[src] == 1 and not self:allied(src, victim) then
			if self:form_alliance(rid, src) then
				self:msg(src, Defs.MSG_GOOD, string.format("%s, raised by your traitors, is your ally", name))
			end
		end
		self:msg(victim, Defs.MSG_BAD, string.format("Traitors hand over %s: %s is independent", pname, name))
		self:msg_others(victim, Defs.MSG_INFO, string.format("Traitors tear %s from %s", name, self.o_name[victim]))
		return rid
	end

	-- =========================================================================================
	-- Tick (from SimNukes.nukes_tick)
	-- =========================================================================================

	function C:_curses_tick()
		if #self.packs > 0 then
			self:_packs_tick()
		end
		if #self.floods > 0 then
			self:_floods_tick()
		end
		if #self.starve_list > 0 then
			self:_starve_tick()
		end
	end
end

return SimCurses
