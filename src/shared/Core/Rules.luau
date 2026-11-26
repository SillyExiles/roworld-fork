--!native
-- Port of scripts/core/rules.gd: every balance number and formula of the simulation. Numbers are
-- stated in full-size-tile units and scaled to the map's own tiles (see the map-scale conversion
-- below). The Sim charges exactly
-- what these functions return, so the UI and renderer may call them for costs, caps, incomes and
-- ranges.
--
-- Map-scale conversion: one of our tiles is K_LIN full-resolution full-size tiles across (per map:
-- map.k_lin, 1.0 unless the importer resampled the map to its tile budget, see WorldMap).
--   * a tile COUNT fed to a formula is multiplied by K_AREA (our tile is K_AREA full-size tiles);
--   * a full-size DISTANCE (ranges, radii, speeds in tiles/tick) is divided by K_LIN to get our tiles;
--   * an attack border length is multiplied by K_LIN;
--   * conquering one of our tiles costs K_AREA full-size tiles worth of troops and attack time, so the
--     same land AREA falls per second on every map. Time is never scaled (10 ticks/s).
-- Economy numbers are per player, not per tile, and are used unscaled. With K_LIN = 1 every number
-- is used as written.
--
-- Per-map rules: this module is the K_LIN = 1 table; Rules.for_map(map) / Rules.for_k(k_lin) return
-- the (cached) table built for another scale — same API, scaled constants. The Sim keeps its map's
-- table in `sim.R`; GameState in `state.rules`.
-- Geometry comes from the map (flat grid and its metrics): place_site takes the map,
-- near_structures / warship_port / placement read state.map.
-- Units: troops and gold are plain numbers (format with Defs.format_troops); time in ticks.
--
-- Luau conventions: tables indexed by an enum (BUILD_TICKS[Defs.S_CITY], ATTACK_MAG[terrain code],
-- NUKE_*[Defs.N_*], NATION_*[difficulty]) are keyed by the enum value (0-based). Functions that
-- returned a Vector2 return two numbers (nuke_radii → inner, outer). PackedFloat32Array constants
-- are rounded to float32 like the Godot version.
local Defs = require("./Defs")
local Eras = require("../Data/Eras")

local f32 = Defs.f32
local function f32t(values: { number }): { [number]: number }
	local out = {}
	for i, v in ipairs(values) do
		out[i - 1] = f32(v)
	end
	return out
end
local function zt(values: { any }): { [number]: any }
	local out = {}
	for i, v in ipairs(values) do
		out[i - 1] = v
	end
	return out
end

local function clampi(v: number, lo: number, hi: number): number
	if v < lo then
		return lo
	elseif v > hi then
		return hi
	end
	return v
end

local trunc = Defs.trunc

--- Builds the rules table for maps whose tiles are `K_LIN` full-size tiles across.
local function build(K_LIN: number, into: any?): any
	-- (Empires Front: `into` rebuilds a cached table in place, so every closure below keeps
	-- referring to the table the other modules hold: rebuild_for_era)
	local Rules: any = into or {}
	Rules.TICK_RATE = 10
	--- Full-size tiles per one of our tiles, linear and by area (the map's k_lin).
	Rules.K_LIN = K_LIN
	Rules.K_AREA = K_LIN * K_LIN
	local K_AREA = Rules.K_AREA
	--- Our tiles per tile of the original 1024 x 512 Earth grid (2000 / 1024 full-size tiles), where the
	--- AI heuristics were tuned: distances in those tiles scale by
	--- LEGACY_LIN, tile counts by LEGACY_AREA.
	Rules.LEGACY_LIN = (2000.0 / 1024.0) / K_LIN
	Rules.LEGACY_AREA = Rules.LEGACY_LIN * Rules.LEGACY_LIN

	-- ---------------------------------------------------------------------------------------------
	-- Spawning (startManpower, startingGold, minDistanceBetweenPlayers)
	-- ---------------------------------------------------------------------------------------------
	--- Spawn: a start claims the free land within euclidean distance 4 full-size tiles of the corner
	--- of the start tile (the disc is centred there) — nations, tribes and humans alike.
	Rules.SPAWN_RADIUS = 4.0 / K_LIN
	Rules.SPAWN_RADIUS_AI = Rules.SPAWN_RADIUS
	Rules.SPAWN_RADIUS_HUMAN = Rules.SPAWN_RADIUS
	--- Tribes spawn at least this far from any claimed tile: minDistanceBetweenPlayers 30 full-size tiles.
	Rules.TRIBE_SPAWN_MIN_DIST = 30.0 / K_LIN
	--- Nation spawn: a nation starts on free land within +-25 full-size tiles of its
	--- manifest coordinates (50 tries; mountains are skipped half the time).
	Rules.NATION_SPAWN_DELTA = 25.0 / K_LIN
	--- Default tribe count: 400 on every map (public lobbies, the
	--- singleplayer and private-lobby defaults; only half-size "compact" maps use 100).
	Rules.DEFAULT_TRIBES = 400
	--- Solo: countdown after the player's first pick.
	Rules.SOLO_COUNTDOWN_TICKS = 50
	--- Multiplayer default spawn phase length (config.spawn_ticks overrides).
	Rules.DEFAULT_SPAWN_TICKS = 200
	--- startManpower: humans 25k, tribes 10k, nations by difficulty (see NATION_START_TROOPS).
	Rules.START_TROOPS_HUMAN = 25000.0
	Rules.START_TROOPS_TRIBE = 10000.0
	--- startingGold: 0 by default.
	Rules.START_GOLD = 0.0
	--- Late joiners start with this fraction of the median nation's troops (never below START_TROOPS_HUMAN / 2).
	Rules.LATE_JOIN_TROOP_FRACTION = 0.4
	--- Spawn shield (2026-10-30; matches with other people, not solo): for this many ticks from its
	--- nation's first tick in play (the start of PLAYING, or a late joiner's landing) no one may attack
	--- a person, by land or by boat (the AI leaves them be too). One who attacks a person or a nation
	--- loses their own (tribes don't count). A start is about 50 full-size tiles, under
	--- ANNEX_BELOW_FULL_TILES, so it fell whole to the first tile any attack took: on the first tick of
	--- play 119 troops took a nation of 26,646.
	Rules.SPAWN_SHIELD_TICKS = 300

	-- ---------------------------------------------------------------------------------------------
	-- Difficulty: Relaxed / Standard / Brutal (index = config.difficulty: 0 / 1 / 2)
	-- ---------------------------------------------------------------------------------------------
	--- maxTroops nation multiplier. Kept as doubles, not float32 (the
	--- Godot version's float32 packing made 0.9 x 10 = 8.99999 and truncated to 8).
	Rules.NATION_TROOP_MULT = zt({ 0.5, 0.75, 1.0 })
	--- troopIncreaseRate nation multiplier.
	Rules.NATION_GROWTH_MULT = zt({ 0.9, 0.95, 1.0 })
	--- startManpower for nations.
	Rules.NATION_START_TROOPS = zt({ 12500.0, 18750.0, 25000.0 })

	-- ---------------------------------------------------------------------------------------------
	-- Troops (maxTroops, troopIncreaseRate, cityTroopIncrease)
	-- ---------------------------------------------------------------------------------------------
	Rules.CITY_TROOPS = 250000.0
	--- Empires Front (2026-11-01, balance): city levels past CITY_FULL_LEVELS add CITY_EXTRA_MULT of
	--- CITY_TROOPS each, so a conqueror holding 70 cities doesn't field 17M more troops than everyone.
	Rules.CITY_FULL_LEVELS = 15
	Rules.CITY_EXTRA_MULT = 0.5
	function Rules.city_troops(levels: number): number
		local n = math.max(levels, 0)
		local full = math.min(n, Rules.CITY_FULL_LEVELS)
		return (full + (n - full) * Rules.CITY_EXTRA_MULT) * Rules.CITY_TROOPS
	end
	--- Tribes: maxTroops / 3, growth x 0.5.
	Rules.TRIBE_CAP_DIV = 3.0
	Rules.TRIBE_GROWTH_MULT = 0.5

	local KIND_NATION = Defs.KIND_NATION
	local KIND_TRIBE = Defs.KIND_TRIBE
	local KIND_HUMAN = Defs.KIND_HUMAN

	function Rules.start_troops(kind: number, difficulty: number): number
		if kind == KIND_TRIBE then
			return Rules.START_TROOPS_TRIBE
		elseif kind == KIND_NATION then
			return Rules.NATION_START_TROOPS[clampi(difficulty, 0, 2)]
		end
		return Rules.START_TROOPS_HUMAN
	end

	--- maxTroops = 2 * (numTiles^0.6 * 1000 + 50000) + cities * 250k, numTiles in full-size tiles.
	function Rules.max_troops(kind: number, tiles: number, cities: number, difficulty: number): number
		local m = 2.0 * ((math.max(tiles, 0) * K_AREA) ^ 0.6 * 1000.0 + 50000.0) + Rules.city_troops(cities)
		if kind == KIND_TRIBE then
			return m / 3.0
		end
		if kind == KIND_NATION then
			return m * Rules.NATION_TROOP_MULT[clampi(difficulty, 0, 2)]
		end
		return m
	end

	--- troopIncreaseRate: toAdd = (10 + troops^0.73 / 4) *
	--- (1 - troops/max) [tribes x0.5, nations by difficulty]; the result is min(troops + toAdd, max) -
	--- troops, so troops above the cap snap to it. This is the float the UI shows; each tick adds it
	--- as whole troops, which truncates it (see troop_growth_applied).
	function Rules.troop_growth(kind: number, troops: number, cap: number, difficulty: number): number
		local add = (10.0 + math.max(troops, 0.0) ^ 0.73 / 4.0) * (1.0 - troops / math.max(cap, 1.0))
		if kind == KIND_TRIBE then
			add *= 0.5
		elseif kind == KIND_NATION then
			add *= Rules.NATION_GROWTH_MULT[clampi(difficulty, 0, 2)]
		end
		return math.min(troops + add, cap) - troops
	end

	--- What one tick really adds: troops grow in whole troops, a positive rate adds
	--- floor(x) and a negative rate removes floor(-x), i.e. the rate
	--- truncated toward zero.
	function Rules.troop_growth_applied(kind: number, troops: number, cap: number, difficulty: number): number
		return trunc(Rules.troop_growth(kind, troops, cap, difficulty))
	end

	-- ---------------------------------------------------------------------------------------------
	-- Gold (goldAdditionRate, conquerGoldAmount)
	-- ---------------------------------------------------------------------------------------------
	--- goldAdditionRate: 100 per tick for humans and nations, 50 for tribes.
	Rules.GOLD_PER_TICK = 100.0
	Rules.TRIBE_GOLD_PER_TICK = 50.0

	function Rules.gold_per_tick(kind: number): number
		return if kind == KIND_TRIBE then 50.0 else 100.0
	end

	--- Passive gold per second (goldAdditionRate x 10). Trade ships, trains and conquests come on top.
	--- (Signature kept for the UI; territory and factories don't change it.)
	function Rules.passive_income(kind: number, tiles: number, _factories: number?, _difficulty: number?): number
		if tiles > 0 then
			return Rules.gold_per_tick(kind) * 10.0
		end
		return 0.0
	end

	--- Empires Front (2026-11-01, economy balance): taxes. A nation or player also earns LAND_INCOME
	--- gold a second per 1% of the map it holds (tribes none), so land pays all match long and not
	--- only ports and trains.
	Rules.LAND_INCOME = 400.0
	function Rules.land_income(kind: number, share: number): number
		if kind == KIND_TRIBE or share <= 0 then
			return 0.0
		end
		return Rules.LAND_INCOME * share * 100.0
	end

	--- Empires Front (2026-11-07, economy balance: the leader ran away with the trade and sat on its gold)
	--- A. Trade (ships, carts) pays less to big traders: past TRADE_FREE levels of finished Ports and
	--- Factories, each delivery pays 1 / (1 + TRADE_FALLOFF x the levels over). More always earns more
	--- (TRADE_FALLOFF < 1 / TRADE_FREE), just less and less a level: 10 levels 91%, 20 63%, 40 38%.
	Rules.TRADE_FREE = 8
	Rules.TRADE_FALLOFF = 0.05
	function Rules.trade_mult(levels: number): number
		local over = math.max(0, levels - Rules.TRADE_FREE)
		return 1.0 / (1.0 + Rules.TRADE_FALLOFF * over)
	end
	--- B. Catching up: once the biggest nation holds CATCHUP_FROM of the map, a nation or player with
	--- under CATCHUP_RATIO of its land earns up to CATCHUP_GOLD more a second (all of it with almost no
	--- land, none at CATCHUP_RATIO). Early on, when everyone is small, nobody gets it.
	Rules.CATCHUP_FROM = 0.08
	Rules.CATCHUP_RATIO = 0.25
	Rules.CATCHUP_GOLD = 1500.0
	function Rules.catchup_income(kind: number, share: number, max_share: number): number
		if kind == KIND_TRIBE or max_share < Rules.CATCHUP_FROM or share <= 0 then
			return 0.0
		end
		local f = math.clamp((Rules.CATCHUP_RATIO - share / max_share) / Rules.CATCHUP_RATIO, 0, 1)
		return Rules.CATCHUP_GOLD * f
	end
	--- C. Upkeep: past UPKEEP_FREE_LEVELS levels of finished buildings, each level more costs
	--- UPKEEP_PER_LEVEL gold a second (taken from the income; the treasury never goes below 0).
	Rules.UPKEEP_FREE_LEVELS = 40
	Rules.UPKEEP_PER_LEVEL = 30.0
	function Rules.upkeep(kind: number, levels: number): number
		if kind == KIND_TRIBE then
			return 0.0
		end
		return Rules.UPKEEP_PER_LEVEL * math.max(0, levels - Rules.UPKEEP_FREE_LEVELS)
	end

	--- conquerGoldAmount: conquering a nation or tribe takes all its gold, a human half of it.
	function Rules.conquer_gold(victim_kind: number, victim_gold: number): number
		return victim_gold * (if victim_kind == KIND_HUMAN then 0.5 else 1.0)
	end

	-- ---------------------------------------------------------------------------------------------
	-- Structures (costs, structureMinDist, defensePost*, SAM*, Silo*)
	-- ---------------------------------------------------------------------------------------------
	--- structureMinDist 15 full-size tiles: a site is valid only when no structure lies closer than
	--- STRUCT_MIN_DIST tiles (euclidean, map.range_d2). STRUCT_SPACING is that distance rounded up.
	Rules.STRUCT_MIN_DIST = 15.0 / K_LIN
	Rules.STRUCT_SPACING = math.ceil(15.0 / K_LIN)
	Rules.WARSHIP_KIND_NAME = "warship"
	--- defensePostRange 30 full-size tiles; inside it a post multiplies mag x5 (defensePostDefenseBonus) and
	--- tileCost x3 (defensePostSpeedBonus).
	Rules.DEFENSE_RANGE_FULL = 30.0
	Rules.DEFENSE_POST_MAG = 5.0
	Rules.DEFENSE_POST_COST = 3.0
	--- Integer radius of the defense-post coverage map (ceil of defense_range()) at level 1.
	Rules.DEFENSE_RADIUS = math.ceil(30.0 / K_LIN)
	--- (Empires Front 2026-11-07) A Defense Post levels up to DEFENSE_MAX_LEVEL; each level past the
	--- first guards DEFENSE_RANGE_STEP_FULL more full-size tiles around it (30, 34, 38, 42, 46).
	Rules.DEFENSE_MAX_LEVEL = 5
	Rules.DEFENSE_RANGE_STEP_FULL = 4.0
	--- Integer radius of the widest post's coverage (a post at DEFENSE_MAX_LEVEL): structure searches.
	Rules.DEFENSE_RADIUS_MAX = math.ceil((30.0 + 4.0 * (5 - 1)) / K_LIN)
	--- SAMCooldown / SiloCooldown: 90 ticks per missile; a SAM or silo holds `level` missiles.
	Rules.SAM_COOLDOWN_TICKS = 90
	--- (Empires Front 2026-11-06: a Siege Workshop reloads for SIEGE_RELOAD_TICKS: see below)
	Rules.SILO_COOLDOWN_TICKS = 600
	--- samUpgradeDuration (SAMCooldown / 2): after an upgrade the SAM's range grows to the new level's
	--- over this many ticks.
	Rules.SAM_UPGRADE_TICKS = 45
	--- constructionDuration (ticks), index = Defs.S_*: city 2 s, port 5 s, factory 2 s,
	--- defense post 5 s, SAM 30 s, silo 10 s. A structure under construction blocks placement and
	--- counts for prices but does nothing and can't be upgraded.
	--- (Arsenal: artillery 8 s, airfield 10 s, railgun 15 s.)
	--- (Empires Front: farm 6 s, mine 4 s, market 6 s, forge 6 s, border wall 6 s, barracks 5 s; temple 8 s,
	--- palace 20 s, fortress 12 s, university 10 s.)
	Rules.BUILD_TICKS = zt({ 20, 50, 20, 50, 300, 100, 80, 100, 150, 60, 60, 40, 60, 60, 50, 80, 200, 120, 100 })
	--- Upgradable: city, port, factory, SAM and silo gain levels; defense posts don't (nor
	--- the Arsenal's structures). (Empires Front 2026-11-01: nor the Temple, Palace, Fortress and
	--- University: one building, one level, so their caps are real caps.)
	--- (2026-11-06: nor the Watchtower and the Siege Workshop: capped, one level each)
	--- (2026-11-07: the Watchtower levels up again: a shot more and a little more reach a level, and from
	--- SAM_HEAVY_LEVEL it stops what nothing else does)
	--- (2026-11-07: and the Defense Post, up to DEFENSE_MAX_LEVEL: a little more land guarded a level)
	Rules.UPGRADABLE = zt({ 1, 1, 1, 1, 1, 0, 0, 0, 0, 1, 1, 1, 1, 0, 1, 0, 0, 0, 0 })
	--- The highest level one structure of a kind may reach (nil: no such cap).
	Rules.MAX_LEVELS = {
		[Defs.S_DEFENSE] = Rules.DEFENSE_MAX_LEVEL,
	}
	function Rules.max_level(kind: number): number?
		return Rules.MAX_LEVELS[kind]
	end
	--- Empires Front (2026-10-31) Border Wall: when finished it raises stones on every tile of the
	--- owner's frontier (own land next to someone else's land) within WALL_RADIUS_FULL full-size tiles
	--- (Defs.F_WALL). Taking a walled tile costs the attacker WALL_MAG x the troops and WALL_COST x
	--- the time; the stones fall with the tile.
	Rules.WALL_RADIUS_FULL = 36.0
	--- (v9 balance: a wall and a defense post don't stack any more; the time cost 5 -> 4 so walled
	--- frontiers fall slowly, not never)
	Rules.WALL_MAG = 6.0
	Rules.WALL_COST = 4.0
	--- Barracks: each level adds BARRACKS_GROWTH to the troop growth rate (up to BARRACKS_MAX_LEVELS
	--- levels count); the troop cap is unchanged.
	Rules.BARRACKS_GROWTH = 0.2
	Rules.BARRACKS_MAX_LEVELS = 5
	--- Empires Front (2026-10-31): at most BARRACKS_LIMIT Barracks per player in a match (captured
	--- ones count; upgrading one you hold is always allowed).
	Rules.BARRACKS_LIMIT = 4
	--- (2026-11-01) at most FORGE_LIMIT Forges per player (their four tiers are levels: upgrade one)
	Rules.FORGE_LIMIT = 2

	--- (2026-11-01) the empire's ecosystem: at most 3 Temples, 1 Palace, 2 Fortresses, 2 Universities
	Rules.TEMPLE_LIMIT = 3
	Rules.PALACE_LIMIT = 1
	Rules.FORTRESS_LIMIT = 2
	Rules.UNIVERSITY_LIMIT = 2

	--- (2026-11-01, balance) caps on the buildings that, stacked by one rich or conquering player, made
	--- matches lopsided: Mines and Markets (an ore monopoly: a conqueror held 44 Mines and 26 Markets),
	--- Farms (73 of them). STRUCT_LIMITS: structures a player may hold
	--- (captured ones count: one over the cap is razed when taken); LEVEL_LIMITS: their levels
	--- together (upgrades stop there too). Warships have no cap.
	Rules.STRUCT_LIMITS = {
		[Defs.S_BARRACKS] = Rules.BARRACKS_LIMIT,
		[Defs.S_FORGE] = Rules.FORGE_LIMIT,
		[Defs.S_TEMPLE] = Rules.TEMPLE_LIMIT,
		[Defs.S_PALACE] = Rules.PALACE_LIMIT,
		[Defs.S_FORTRESS] = Rules.FORTRESS_LIMIT,
		[Defs.S_UNIVERSITY] = Rules.UNIVERSITY_LIMIT,
		[Defs.S_MINE] = 8,
		[Defs.S_MARKET] = 3,
		[Defs.S_FARM] = 6,
		-- (2026-11-06) the siege weapons' workshops (each reloads on its own; 15 a player), and the towers
		-- that shoot their shots down
		[Defs.S_SILO] = 15,
		[Defs.S_SAM] = 4,
	}
	Rules.LEVEL_LIMITS = {
		-- (2026-11-07: the Watchtowers' levels, 40 in all: four towers at 10, or fewer higher)
		[Defs.S_SAM] = 40,
		[Defs.S_MINE] = 16,
		[Defs.S_MARKET] = 6,
		[Defs.S_FARM] = 12,
	}

	--- (2026-11-05) A Defense Post on hills or mountains rises into a Fortress: a Defense Post built
	--- within RAISE_SNAP_FULL tiles of one's own finished post there raises that post (at a Fortress's
	--- price, within FORTRESS_LIMIT) instead of building a second one. The Fortress has no button of its
	--- own any more.
	Rules.RAISE_SNAP_FULL = 15.0
	function Rules.raise_snap(): number
		return Rules.RAISE_SNAP_FULL / K_LIN
	end

	--- The client's view of it (GameState data): the sid and tile of `id`'s finished Defense Post on
	--- hills or mountains nearest `tile` within raise_snap(), or nil.
	function Rules.raise_post(state: any, id: number, tile: number): (number?, number?)
		local map = state.map
		if map == nil or map.terrain == nil or tile < 0 then
			return nil, nil
		end
		local r = Rules.raise_snap()
		local best, bt, bd = nil, nil, r * r
		for _, st in state.structures do
			if
				st.owner == id
				and st.kind == Defs.S_DEFENSE
				and (st.active_tick or 0) <= (state.tick or 0)
				and buffer.readu8(map.terrain, st.tile) >= Defs.T_HIGHLAND
			then
				local d = map.range_d2(st.tile, tile)
				if d <= bd then
					best, bt, bd = st.sid, st.tile, d
				end
			end
		end
		return best, bt
	end

	--- How many structures of `kind` one player may hold (nil: no limit).
	function Rules.struct_limit(kind: number): number?
		return Rules.STRUCT_LIMITS[kind]
	end

	--- How many levels of `kind` one player may hold in all (nil: no limit).
	function Rules.level_limit(kind: number): number?
		return Rules.LEVEL_LIMITS[kind]
	end

	--- Whether `count` structures with `levels` levels of `kind` leave room for one more structure
	--- (`upgrade` false) or one more level (`upgrade` true).
	function Rules.under_limit(kind: number, count: number, levels: number, upgrade: boolean): boolean
		local lim = Rules.STRUCT_LIMITS[kind]
		if not upgrade and lim ~= nil and count >= lim then
			return false
		end
		local lv = Rules.LEVEL_LIMITS[kind]
		return lv == nil or levels < lv
	end

	--- The player-facing line for a reached limit on `kind_name`.
	function Rules.limit_text(kind_name: string): string
		local kind = Defs.struct_kind_from_name(kind_name)
		local title = Defs.STRUCT_TITLES[kind] or kind_name
		local lim, lv = Rules.STRUCT_LIMITS[kind], Rules.LEVEL_LIMITS[kind]
		if lim ~= nil and lv ~= nil then
			return string.format("%s limit reached: at most %d per player, %d levels in all", title, lim, lv)
		elseif lim ~= nil then
			local up = if Rules.UPGRADABLE[kind] == 1 then " (upgrade one instead)" else ""
			return string.format("%s limit reached: at most %d per player%s", title, lim, up)
		end
		return string.format("%s limit reached: at most %d levels per player", title, lv or 0)
	end

	-- ---------------------------------------------------------------------------------------------
	-- Empires Front (2026-11-01): the ecosystem's numbers (Farms, Temples, the Palace, Fortresses,
	-- Universities). Reaches in full-size tiles (OUR tiles: / K_LIN).
	-- ---------------------------------------------------------------------------------------------
	--- Farm: the troop cap grows FARM_CAP per farm power (a level, times its land: FARM_TERRAIN, and x
	--- FARM_BLESSED within a Temple's reach), FARM_POWER_MAX powers at most.
	Rules.FARM_CAP = 0.03
	Rules.FARM_POWER_MAX = 15.0
	Rules.FARM_BLESSED = 1.5
	Rules.FARM_TERRAIN = { [Defs.T_PLAINS] = 1.25, [Defs.T_HIGHLAND] = 1.0, [Defs.T_MOUNTAIN] = 0.5, [Defs.T_TUNDRA] = 0.6, [Defs.T_ICECAP] = 0.3 }
	function Rules.farm_mult(power: number): number
		return 1.0 + Rules.FARM_CAP * math.clamp(power, 0, Rules.FARM_POWER_MAX)
	end
	--- Temple: its reach (grows a little each level), the calm it brings to a province in reach, and the
	--- calm every Temple level brings the whole empire (TEMPLE_EMPIRE_MAX at most).
	Rules.TEMPLE_RANGE_FULL = 60.0
	Rules.TEMPLE_RANGE_LEVEL_FULL = 10.0
	Rules.CALM_TEMPLE = 20.0
	Rules.TEMPLE_EMPIRE_CALM = 4.0
	Rules.TEMPLE_EMPIRE_MAX = 12.0
	function Rules.temple_range(level: number?): number
		return (Rules.TEMPLE_RANGE_FULL + Rules.TEMPLE_RANGE_LEVEL_FULL * math.max((level or 1) - 1, 0)) / K_LIN
	end
	--- Palace: +PALACE_TAX on the land's taxes; no province within its reach revolts; the whole empire
	--- PALACE_EMPIRE_CALM calmer. Lost (it is razed when taken): the conqueror loots PALACE_LOOT of
	--- the owner's gold and the empire is shaken (Core/SimRevolts).
	Rules.PALACE_TAX = 0.3
	Rules.PALACE_RANGE_FULL = 90.0
	Rules.PALACE_EMPIRE_CALM = 8.0
	Rules.PALACE_LOOT = 0.25
	function Rules.palace_range(): number
		return Rules.PALACE_RANGE_FULL / K_LIN
	end
	--- Fortress: a great Defense Post on high ground (hills or mountains): FORTRESS_RANGE_FULL reach,
	--- attackers lose FORTRESS_MAG x the troops and take FORTRESS_COST x the time; its garrison calms
	--- the province around it (CALM_FORTRESS). Razed when taken.
	Rules.FORTRESS_RANGE_FULL = 48.0
	Rules.FORTRESS_MAG = 7.5
	Rules.FORTRESS_COST = 4.5
	Rules.CALM_FORTRESS = 15.0
	function Rules.fortress_range(): number
		return Rules.FORTRESS_RANGE_FULL / K_LIN
	end
	Rules.FORTRESS_RADIUS = math.ceil(Rules.FORTRESS_RANGE_FULL / K_LIN)
	--- University: +UNI_INCOME gold income per weighted level (taxes, the land's and the base's, and the
	--- Markets' sales), x UNI_NEAR_TEMPLE within a Temple's reach or x UNI_NEAR_PALACE within the Palace's;
	--- UNI_MAX at most.
	Rules.UNI_INCOME = 0.10 -- (one level each since 2026-11-01: was 0.05 a level)
	Rules.UNI_NEAR_TEMPLE = 1.25
	Rules.UNI_NEAR_PALACE = 1.5
	Rules.UNI_MAX = 0.3
	function Rules.uni_mult(power: number): number
		return 1.0 + math.clamp(Rules.UNI_INCOME * power, 0, Rules.UNI_MAX)
	end

	--- Border Wall reach in OUR tiles (euclidean, map.range_d2).
	function Rules.wall_radius(): number
		return Rules.WALL_RADIUS_FULL / K_LIN
	end

	--- Troop growth multiplier for `levels` finished barracks levels.
	function Rules.barracks_mult(levels: number): number
		return 1.0 + Rules.BARRACKS_GROWTH * math.clamp(levels, 0, Rules.BARRACKS_MAX_LEVELS)
	end
	--- Build search radius (15 full-size tiles): a build click floods the builder's own
	--- connected land within this range and builds on the nearest tile with no structure closer than
	--- STRUCT_MIN_DIST. radiusPortSpawn (20 full-size tiles, manhattan) limits where a port may snap to the coast.
	Rules.PLACE_SEARCH_R = 15.0 / K_LIN
	Rules.PORT_SPAWN_MANHATTAN = 20.0 / K_LIN
	--- Per-owner "constructed" counters (units ever built): index Defs.S_* for structures,
	--- BUILT_WARSHIP for warships.
	Rules.BUILT_WARSHIP = 23
	Rules.BUILT_SLOTS = 24
	--- samRange(level) = 150 - 480 / (level + 5) full-size tiles (level 1 = 70).
	Rules.SAM_MAX_RANGE_FULL = 150.0
	--- Integer SAM range at level 1 (our tiles), for callers that want a constant.
	Rules.SAM_RADIUS = math.ceil(70.0 / K_LIN)

	--- Defense-post protection radius in OUR tiles (euclidean, map.range_d2) for a post of `level`
	--- (default 1; DEFENSE_RANGE_STEP_FULL more a level, up to DEFENSE_MAX_LEVEL).
	function Rules.defense_range(level: number?): number
		local l = math.clamp(math.floor(level or 1), 1, Rules.DEFENSE_MAX_LEVEL)
		return (30.0 + Rules.DEFENSE_RANGE_STEP_FULL * (l - 1)) / K_LIN
	end

	--- SAM interception range in OUR tiles for a SAM of `level` (euclidean, map.range_d2).
	function Rules.sam_range(level: number?): number
		local l = level or 1
		return (150.0 - 480.0 / (math.max(l, 1) + 5)) / K_LIN
	end

	--- Gold cost of the next structure (or level) of `kind_name`. `owned_count` is the owner's
	--- cost count (see cost_count_kinds / cost_of). Upgrading costs the same as building.
	--- For "warship": min(warships owned, warships ever built). Returns -1 for unknown kinds.
	function Rules.build_cost(kind_name: string, owned_count: number): number
		local n = math.max(owned_count, 0)
		if kind_name == "city" or kind_name == "port" or kind_name == "factory" then
			-- (Empires Front 2026-11-01, balance: past the 4th, +250k each up to 4M instead of 1M
			-- for ever, so gold piled up can't buy them by the dozen)
			if n < 4 then
				return 125000 * 2 ^ n
			end
			return math.min(4000000, 1000000 + 250000 * (n - 3))
		elseif kind_name == "defense" then
			return math.min(250000, 50000 * (n + 1))
		elseif kind_name == "sam" then
			-- (Empires Front 2026-11-06: the Watchtower, 300k a tower more each, 1.2M at most: it stops only
			-- the fire now)
			return math.min(1200000, 300000 * (n + 1))
		elseif kind_name == "silo" then
			-- (Empires Front 2026-11-06: Siege Workshops, 1M and 500k more for each one after, 3M at most)
			return math.min(3000000, 1000000 + 500000 * n)
		elseif kind_name == "warship" then
			return math.min(1000000, 250000 * (n + 1))
		elseif kind_name == "artillery" then
			return math.min(750000, 150000 * (n + 1))
		elseif kind_name == "airfield" then
			return math.min(1500000, 500000 * (n + 1))
		elseif kind_name == "railgun" then
			return math.min(7500000, 2500000 * (n + 1))
		elseif kind_name == "farm" then
			return math.min(500000, 75000 * (n + 1))
		elseif kind_name == "mine" then
			return math.min(1000000, 150000 * (n + 1))
		elseif kind_name == "market" then
			return math.min(2400000, 300000 * 2 ^ math.min(n, 3))
		elseif kind_name == "forge" then
			-- each level (a new Forge or an upgrade) opens the era's next tier: Data/Eras forge
			return math.min(4000000, 400000 * 2 ^ math.min(n, 4))
		elseif kind_name == "wall" then
			return math.min(400000, 100000 * (n + 1))
		elseif kind_name == "barracks" then
			return math.min(1600000, 200000 * 2 ^ math.min(n, 3))
		elseif kind_name == "temple" then
			return math.min(2000000, 250000 * 2 ^ math.min(n, 3))
		elseif kind_name == "palace" then
			return 1000000
		elseif kind_name == "fortress" then
			return math.min(1400000, 350000 * (n + 1))
		elseif kind_name == "university" then
			return math.min(3200000, 400000 * 2 ^ math.min(n, 3))
		end
		return -1
	end

	--- Structure kinds (Defs.S_*) whose owned counts add up to the count build_cost() expects (1-based list).
	function Rules.cost_count_kinds(kind_name: string): { number }
		local k = Defs.struct_kind_from_name(kind_name)
		if k >= 0 then
			return { k }
		end
		return {}
	end

	function Rules.build_cost_kind(kind: number, owned_count: number): number
		if kind < 0 or kind >= Defs.STRUCT_KIND_COUNT then
			return -1
		end
		return Rules.build_cost(Defs.STRUCT_NAMES[kind], owned_count)
	end

	function Rules.is_upgradable(kind: number): boolean
		return kind >= 0 and kind < Defs.STRUCT_KIND_COUNT and Rules.UPGRADABLE[kind] == 1
	end

	--- SAM range (our tiles) `ticks_since_upgrade` after being raised to `level` (ramps over
	--- SAM_UPGRADE_TICKS from the previous level's range: a dynamic SAM range).
	function Rules.sam_range_at(level: number, ticks_since_upgrade: number): number
		local r = Rules.sam_range(level)
		if level <= 1 or ticks_since_upgrade >= Rules.SAM_UPGRADE_TICKS then
			return r
		end
		local r0 = Rules.sam_range(level - 1)
		return r0 + (r - r0) * math.max(ticks_since_upgrade, 0) / Rules.SAM_UPGRADE_TICKS
	end

	--- THE placement algorithm (upgrade a structure in reach, or else find a land or coastal site
	--- among the valid tiles near the click), shared by the Sim and by previews on a GameState.
	--- `map` gives the grid and metrics, `owner_grid` (i32 buffer) / `coastal` (u8 buffer) are the tile
	--- arrays, `now` the current tick,
	--- and `near` every structure (any owner) within PLACE_SEARCH_R + STRUCT_MIN_DIST of `tile` as
	--- 1-based rows {sid, kind, owner, tile, level, active_tick}, sorted by sid.
	--- Returns {tile = int, upgrade_sid = int, reason = string}:
	--- * the clicked tile must be `id`'s ("not_own");
	--- * upgradable kinds: if the nearest structure of that kind within STRUCT_MIN_DIST of the click is
	---   `id`'s and finished, the click upgrades it (upgrade_sid, tile = its tile);
	--- * otherwise flood `id`'s 4-connected land within PLACE_SEARCH_R of the click, keep tiles with no
	---   structure closer than STRUCT_MIN_DIST and take the one nearest the click (ports: coastal tiles
	---   within PORT_SPAWN_MANHATTAN, nearest by manhattan distance) — "no_room" / "no_coast" if none.
	function Rules.place_site(
		map: any,
		owner_grid: buffer,
		coastal: buffer,
		id: number,
		kind: number,
		tile: number,
		near: { { number } },
		now: number
	): { tile: number, upgrade_sid: number, reason: string }
		local out = { tile = -1, upgrade_sid = 0, reason = "" }
		local W = map.W
		local N = map.N
		local range_d2 = map.range_d2
		local geo_manhattan = map.geo_manhattan
		if tile < 0 or tile >= N or kind < 0 or kind >= Defs.STRUCT_KIND_COUNT then
			out.reason = "invalid"
			return out
		end
		if buffer.readi32(owner_grid, tile * 4) ~= id then
			out.reason = "not_own"
			return out
		end
		local md2 = Rules.STRUCT_MIN_DIST * Rules.STRUCT_MIN_DIST
		if Rules.is_upgradable(kind) then
			local best: { number }? = nil
			local bd = 0.0
			for _, row in near do
				if row[2] ~= kind then
					continue
				end
				local d = range_d2(row[4], tile)
				if d > md2 then
					continue
				end
				if best == nil or d < bd or (d == bd and row[1] < (best :: { number })[1]) then
					best = row
					bd = d
				end
			end
			if best ~= nil and best[3] == id and best[6] <= now then
				-- (2026-11-07) a structure at its kind's highest level (MAX_LEVELS) takes no more
				local top = Rules.MAX_LEVELS[kind]
				if top ~= nil and best[5] >= top then
					out.reason = "max_level"
					return out
				end
				out.tile = best[4]
				out.upgrade_sid = best[1]
				return out
			end
		end
		local r2 = Rules.PLACE_SEARCH_R * Rules.PLACE_SEARCH_R
		local seen: { [number]: boolean } = { [tile] = true }
		local stack = { tile }
		local flood = { tile }
		while #stack > 0 do
			local t = stack[#stack]
			stack[#stack] = nil
			local x = t % W
			local n1 = if t >= W then t - W else -1
			local n2 = if t < N - W then t + W else -1
			local n3 = if x > 0 then t - 1 else -1
			local n4 = if x < W - 1 then t + 1 else -1
			for k = 1, 4 do
				local n = if k == 1 then n1 elseif k == 2 then n2 elseif k == 3 then n3 else n4
				if n < 0 or seen[n] or buffer.readi32(owner_grid, n * 4) ~= id or range_d2(tile, n) >= r2 then
					continue
				end
				seen[n] = true
				table.insert(flood, n)
				table.insert(stack, n)
			end
		end
		local port = kind == Defs.S_PORT
		local pick = -1
		local pd = 0.0
		local mine = kind == Defs.S_MINE
		-- (2026-11-01: a Fortress stands on high ground too)
		local heights = kind == Defs.S_FORTRESS
		for _, t in flood do
			if port and (buffer.readu8(coastal, t) == 0 or geo_manhattan(tile, t) > Rules.PORT_SPAWN_MANHATTAN) then
				continue
			end
			-- Empires Front: a mine digs into hills or mountains
			if (mine or heights) and buffer.readu8(map.terrain, t) < Defs.T_HIGHLAND then
				continue
			end
			local blocked = false
			for _, row in near do
				if range_d2(row[4], t) < md2 then
					blocked = true
					break
				end
			end
			if blocked then
				continue
			end
			local d = if port then geo_manhattan(tile, t) else range_d2(tile, t)
			if pick < 0 or d < pd then
				pick = t
				pd = d
			end
		end
		if pick < 0 then
			out.reason = if port then "no_coast" elseif mine then "no_hills" elseif heights then "no_heights" else "no_room"
			return out
		end
		out.tile = pick
		return out
	end

	--- Structure rows {sid, kind, owner, tile, level, active_tick} of a GameState within the reach
	--- place_site() needs around `tile`, sorted by sid.
	function Rules.near_structures(state: any, tile: number): { { number } }
		local range_d2 = state.map.range_d2
		local reach = Rules.PLACE_SEARCH_R + Rules.STRUCT_MIN_DIST + 1.0
		local r2 = reach * reach
		local out = {}
		for _, s in state.structures do
			if range_d2(tile, s.tile) <= r2 or range_d2(s.tile, tile) <= r2 then
				table.insert(out, { s.sid, s.kind, s.owner, s.tile, s.level, s.active_tick })
			end
		end
		table.sort(out, function(a, b)
			return a[1] < b[1]
		end)
		return out
	end

	--- Cost count for `id` and `kind_name` from a GameState (see build_cost()).
	function Rules.cost_count_of(state: any, id: number, kind_name: string): number
		if kind_name == "warship" then
			return math.min(state:count_units(id, Defs.U_WARSHIP), state:built_count(id, Rules.BUILT_WARSHIP))
		end
		local n = 0
		for _, k in Rules.cost_count_kinds(kind_name) do
			n += math.min(state:struct_level_sum(id, k), state:built_count(id, k))
		end
		return n
	end

	--- Gold the next `kind_name` (structure, level or warship) costs `id` right now (nukes:
	--- nuke_cost with the match's MIRV count).
	function Rules.cost_of(state: any, id: number, kind_name: string): number
		local nk = Defs.nuke_kind_from_name(kind_name)
		if nk >= 0 then
			-- (Empires Front 2026-11-06: a siege weapon costs a big empire more, siege_cost)
			if Defs.SIEGE_KINDS[nk] and state.land_share ~= nil then
				local uses = if state.siege_uses ~= nil then state:siege_uses(id, nk) else 0
				return Rules.siege_cost(kind_name, state:land_share(id), uses)
			end
			return Rules.nuke_cost(kind_name, state.mirvs_launched)
		end
		return Rules.build_cost(kind_name, Rules.cost_count_of(state, id, kind_name))
	end

	--- Build preview on client data, using exactly the Sim's algorithm (place_site). Returns
	--- {ok = bool, tile = snapped tile or -1, upgrade_sid = sid or 0, cost = gold, reason = ""} with
	--- reason one of "" / "not_own" / "no_room" / "no_coast" / "no_port" / "gold" / "invalid".
	--- Warships: tile is the port they launch from (nearest own finished port on the clicked water
	--- body, or nearest own finished port when a land tile is clicked).
	function Rules.placement(
		state: any,
		id: number,
		kind_name: string,
		tile: number
	): { ok: boolean, tile: number, upgrade_sid: number, cost: number, reason: string }
		local R = Rules.for_map(state.map)
		if R ~= Rules then
			return R.placement(state, id, kind_name, tile)
		end
		local out = { ok = false, tile = -1, upgrade_sid = 0, cost = Rules.cost_of(state, id, kind_name), reason = "" }
		-- (2026-11-05) a Defense Post on one's own post on the hills: it rises into a Fortress
		local raise_sid, raise_tile = nil, nil
		if kind_name == "defense" then
			raise_sid, raise_tile = Rules.raise_post(state, id, tile)
		end
		if raise_sid ~= nil then
			out.tile = raise_tile :: number
			out.upgrade_sid = raise_sid
			out.into = "fortress"
			out.cost = Rules.cost_of(state, id, "fortress")
			if not Rules.under_limit(Defs.S_FORTRESS, state:count_structures(id, Defs.S_FORTRESS), 0, false) then
				out.reason = "limit"
				out.limit_kind = "fortress"
			end
		elseif kind_name == "warship" then
			local p = Rules.warship_port(state, id, tile)
			out.tile = p
			out.reason = if p >= 0 then "" else "no_port"
		else
			local kind = Defs.struct_kind_from_name(kind_name)
			local r = Rules.place_site(
				state.map,
				state.owner,
				state.map.coastal,
				id,
				kind,
				tile,
				Rules.near_structures(state, tile),
				state.tick
			)
			out.tile = r.tile
			out.upgrade_sid = r.upgrade_sid
			out.reason = r.reason
			-- Empires Front: per-player caps on some kinds (STRUCT_LIMITS, LEVEL_LIMITS)
			if
				r.reason == ""
				and not Rules.under_limit(
					kind,
					state:count_structures(id, kind),
					state:struct_level_sum(id, kind),
					r.upgrade_sid ~= 0
				)
			then
				out.tile = -1
				out.reason = "limit"
			end
		end
		local o = state.owners[id]
		if out.reason == "" and (o == nil or o.gold < out.cost) then
			out.reason = "gold"
		end
		out.ok = out.reason == ""
		return out
	end

	--- Port a warship ordered at `tile` launches from (GameState data; the Sim uses the same rule):
	--- the nearest (manhattan) finished own port on the clicked water body, or on any body when a land
	--- tile is clicked. -1 if none.
	function Rules.warship_port(state: any, id: number, tile: number): number
		local body = -1
		local map = state.map
		local geo_manhattan = map.geo_manhattan
		if tile >= 0 and tile < map.N and buffer.readu8(map.terrain, tile) <= Defs.T_LAKE then
			body = buffer.readu16(map.water_body, tile * 2)
		end
		local best = -1
		local bd = 0.0
		for _, s in state.structures do
			if s.owner ~= id or s.kind ~= Defs.S_PORT or s.active_tick > state.tick then
				continue
			end
			if body >= 0 and buffer.readu16(map.coast_body, s.tile * 2) ~= body then
				continue
			end
			local d = if tile >= 0 then geo_manhattan(tile, s.tile) else 0.0
			if best < 0 or d < bd or (d == bd and s.tile < best) then
				best = s.tile
				bd = d
			end
		end
		return best
	end

	-- ---------------------------------------------------------------------------------------------
	-- Roads & trains (trainStationMin/MaxRange, trainGold, trainSpawnRate, train speed 2)
	-- ---------------------------------------------------------------------------------------------
	--- trainStationMin/MaxRange: stations link to stations 15..110 full-size tiles away (our tiles below).
	Rules.ROAD_MIN_TILES = 15.0 / K_LIN
	Rules.ROAD_MAX_TILES = 110.0 / K_LIN
	--- Rail network: a new station first snaps onto any railroad in the 4-tile grid cells within
	--- stationRadius 3 of it (splitting the railroad there); otherwise it links to every station in
	--- range it isn't already within maxConnectionDistance (4) hops of. A railroad's tile path must be
	--- shorter than railroadMaxSize (trainStationMaxRange x 1.4142).
	--- (in full-size tiles: SimStructures keys its rail grid by full-size-tile cells)
	Rules.RAIL_SNAP_FULL = 3
	Rules.RAIL_CELL_FULL = 4
	Rules.RAIL_LINK_HOPS = 4
	Rules.RAIL_MAX_PATH = 110.0 * 1.4142 / K_LIN
	--- Rail paths: A* on the half-resolution minimap (maps coarser than full resolution use their
	--- own grid), 4-neighbour steps, water / shoreline steps cost 1 + 5, a turn +3, heuristic weight 2;
	--- water is entered only from or into shoreline (rails bridge narrow straits, never open sea).
	Rules.RAIL_MINIMAP = if K_LIN < 1.5 then 2 else 1
	Rules.RAIL_WATER_PENALTY = 5
	Rules.RAIL_TURN_PENALTY = 3
	Rules.RAIL_HEURISTIC_W = 2
	--- Trains move 2 full-size tiles per tick.
	Rules.TRUCK_TPT_X100 = trunc(100.0 * K_LIN / 2.0)
	--- Safety cap on trains in flight per factory (on top of the trainSpawnRate throttle).
	Rules.TRUCKS_PER_FACTORY = 6
	--- A train: an engine + 5 cars (units counted by trainSaturation), and at least 10
	--- ticks between two trains from one factory.
	Rules.TRAIN_UNITS = 6
	Rules.TRAIN_COOLDOWN_TICKS = 10

	--- trainGold(rel, citiesVisited): self 10k / ally 35k / other 25k, minus 5k per stop beyond the
	--- 9th, at least 5k. Paid to the train's owner and (if different) to the station's owner, at city
	--- and port stops only.
	--- (Empires Front 2026-11-01, economy balance: trains and trade ships pay TRADE_SCALE of OpenFront's
	--- amounts. Unscaled they made ~95% of all gold and a leader sat on 50M+ by the 14th minute.)
	Rules.TRADE_SCALE = 0.6
	function Rules.train_gold(rel: string, stops_visited: number): number
		local base = 25000.0
		if rel == "self" then
			base = 10000.0
		elseif rel == "ally" then
			base = 35000.0
		end
		return math.max(5000.0, base - 5000.0 * math.max(0, stops_visited - 9)) * Rules.TRADE_SCALE
	end

	function Rules.sigmoid(value: number, decay_rate: number, midpoint: number): number
		return 1.0 / (1.0 + math.exp(-decay_rate * (value - midpoint)))
	end
	local sigmoid = Rules.sigmoid

	--- trainSaturation(units): world-wide spawn throttle by train units (TRAIN_UNITS per train).
	function Rules.train_saturation(units: number): number
		local boost = 1.0 + 0.5 * math.exp(-units / 30.0)
		local damping = 1.0 - sigmoid(units, math.log(2.0) / 100.0, 560.0)
		local plateau = 0.25 * (1.0 - sigmoid(units, math.log(2.0) / 150.0, 900.0))
		return boost * math.max(damping, plateau)
	end

	--- trainSpawnRate: each factory spawns a train with probability 1 / rate per tick.
	function Rules.train_spawn_rate(owner_factories: number, train_units: number): number
		local rate = (owner_factories + 10) * 15.0
		return math.max(1, math.floor(rate / Rules.train_saturation(train_units)))
	end

	-- ---------------------------------------------------------------------------------------------
	-- Attacks (attackLogic + tunables)
	-- ---------------------------------------------------------------------------------------------
	--- terrainAttackBase by our terrain code (ocean, lake, plains, highland, mountain, tundra, icecap):
	--- mag (bloodiness) and tileCost (slowness). Tundra uses the highland numbers.
	-- Empires Front (2026-10-31): hills and above all mountains are natural walls: taking a mountain
	-- tile costs an attacker almost 5x the troops and 5x the time of a plain (hills about 2x), so ranges
	-- such as the Alps, the Zagros or the Andes become real frontiers. (Base game: 100 / 120, 20 / 25.)
	Rules.ATTACK_MAG = f32t({ 80.0, 80.0, 80.0, 150.0, 380.0, 100.0, 80.0 })
	Rules.ATTACK_TILE_COST = f32t({ 16.5, 16.5, 16.5, 30.0, 80.0, 20.0, 16.5 })
	--- Attack-front priority terrain magnitude (plains 1 / highland 1.5 / mountain 2).
	Rules.PRIORITY_MAG = f32t({ 1.0, 1.0, 1.0, 2.0, 4.0, 1.5, 1.0 })
	Rules.LARGE_TERRITORY_MIDPOINT = 300000.0
	Rules.LARGE_TERRITORY_STEEPNESS = 2.5
	Rules.LARGE_ATTACKER_DEPTH = 0.7
	Rules.LARGE_DEFENDER_DEPTH = 0.3
	Rules.LARGE_ATTACKER_SPEED_DEPTH = 0.73
	Rules.BOT_DEFENDER_LOSS_MULT = 0.7
	Rules.TERRA_NULLIUS_COST_SCALE = 2000.0
	Rules.TERRA_NULLIUS_MIN_COST = 5.0
	Rules.TERRA_NULLIUS_MAX_COST = 100.0
	Rules.ATTACKER_LOSS_BASE = 0.463
	Rules.ATTACKER_LOSS_PER_DENSITY = 0.0039
	Rules.SPEED_COST_DIVISOR = 8.55
	--- Each attack tick: borderSize = the attack's border length + a random jitter whose upper
	--- bound 5 is exclusive, so the jitter is 0..4 (rand % BORDER_JITTER).
	Rules.BORDER_JITTER = 5
	--- Queueing a front tile: priority = (random 0..6 + 10) * (1 - 0.5 n + mag / 2)
	--- + ticks, n = the attacker's 4-neighbours of the queued tile (before the tile being conquered
	--- changes hands), mag = PRIORITY_MAG. The random part is 10..16.
	Rules.PRIORITY_BASE = 10
	Rules.PRIORITY_RAND = 7
	--- malusForRetreat: retreating from a player attack loses 25 %.
	Rules.RETREAT_MALUS = 0.25
	Rules.RETREAT_KEEP = 1.0 - 0.25
	--- Retreat delay: a retreat order freezes the attack and brings the troops home
	--- 20 ticks later (the attack still advances on the tick after the order).
	Rules.RETREAT_DELAY_TICKS = 20
	--- Annexation: a player under 100 full-size tiles is annexed by the attacker. A person's nation
	--- only once the attack has more troops left than its army at home (2026-10-30: the first tile of
	--- any attack took a start whole, whatever its army; SPAWN_SHIELD_TICKS).
	Rules.ANNEX_BELOW_FULL_TILES = 100.0
	--- Performance guard: at most ~572 full-size tiles (this many of our tiles) per
	--- attack per tick; see tests/growth_rules.luau for when it binds.
	Rules.MAX_TILES_PER_TICK = math.max(1, math.floor(572.0 / K_AREA))
	Rules.ATTACK_UPDATE_TICKS = 10
	--- attackRatio default (the troop slider starts at 20 %); the Sim's fallback when an
	--- attack / boat intent carries no ratio.
	Rules.DEFAULT_ATTACK_RATIO = 0.2

	local LOG_MID = math.log(300000.0)

	--- largeTerritoryBonus: logistic in log(full-size tiles), ~1 for small, 1 - depth for huge territories.
	function Rules.large_territory_bonus(src_tiles: number, depth: number): number
		return 1.0 - depth * sigmoid(math.log(math.max(src_tiles, 1.0)), 2.5, LOG_MID)
	end

	--- falloutDefenseModifier(ratio): 5 - 2 * ratio (ratio = fallout tiles / land tiles).
	function Rules.fallout_modifier(fallout_ratio: number): number
		return 5.0 - clampi(fallout_ratio, 0.0, 1.0) * 2.0
	end

	--- attackLogic against terra nullius: troops lost per full-size tile per unit of mag (tribes / 10, others / 5).
	function Rules.neutral_loss_per_mag(attacker_kind: number): number
		return 1.0 / (if attacker_kind == KIND_TRIBE then 10.0 else 5.0)
	end

	-- ---------------------------------------------------------------------------------------------
	-- Naval (boatMaxNumber, boatAttackAmount, transports / trade ships 1 tile/tick, tradeShipGold,
	-- tradeShipSpawnRate, warship*)
	-- ---------------------------------------------------------------------------------------------
	--- Transports and trade ships move 1 full-size tile per tick.
	Rules.TRANSPORT_TPT_X100 = trunc(100.0 * K_LIN)
	Rules.TRADE_TPT_X100 = trunc(100.0 * K_LIN)
	--- boatMaxNumber: 3 transports at sea per player. The AI (nations, tribes, bot players) keeps it.
	Rules.MAX_BOATS_PER_OWNER = 3
	--- A person's transports at sea (raised to 10 on 2026-10-10).
	Rules.MAX_BOATS_PLAYER = 10
	--- boatAttackAmount / AI boat attacks: troops / 5.
	Rules.BOAT_ATTACK_FRACTION = 0.2
	--- Boat orders that need a path search, per owner per second (extra orders are rejected).
	Rules.BOAT_SEARCHES_PER_S = 2
	--- Shore probes (boat reach and AI boat attacks on unclaimed land): every
	--- 10th shore tile of an owner (a count along its border, scaled like a border length) looks 5 full-size
	--- tiles across the water in each direction whose first step is water (rivers up to 4 wide).
	Rules.SHORE_PROBE_EVERY = math.max(1, math.floor(10.0 / K_LIN + 0.5))
	Rules.SHORE_PROBE_DIST = math.max(2, math.floor(5.0 / K_LIN + 0.5))
	--- tradeShipShortRangeDebuff 300 full-size tiles (manhattan) — closer ports get no bonus weight.
	Rules.TRADE_SHORT_RANGE_FULL = 300.0
	-- Warships (warship*, warship and shell stats) -------------------------------------------------
	--- maxHealth 1000; +20 % per veterancy level (max 3), which also scales shell damage +20 %.
	Rules.WARSHIP_HP = 1000
	Rules.WARSHIP_MAX_VET = 3
	Rules.WARSHIP_VET_HP_PCT = 20
	Rules.WARSHIP_VET_DMG_PCT = 20
	--- Veterancy: the final blow on an enemy warship is +1 level at once (partial progress wiped);
	--- otherwise 10 transports sunk OR 25 trade ships captured (or a mix) fill a level.
	Rules.WARSHIP_VET_TRANSPORTS = 10
	Rules.WARSHIP_VET_TRADES = 25
	--- Shell damage 250 x roll: multiplier 200 / 225 / 250 / 275 / 300 (%, /250).
	Rules.SHELL_DAMAGE = 250
	--- warshipShellAttackRate: a warship fires when more than 20 ticks passed since its last shell at a
	--- warship (it does not reload between transports).
	Rules.WARSHIP_FIRE_TICKS = 20
	--- warshipTargettingRange 130, warshipPatrolRange 100, warshipDockingRange 5 full-size tiles.
	Rules.WARSHIP_RANGE_FULL = 130.0
	Rules.WARSHIP_PATROL_FULL = 100.0
	Rules.WARSHIP_DOCK_FULL = 5.0
	Rules.WARSHIP_RANGE = trunc(130.0 / K_LIN)
	Rules.WARSHIP_PATROL_RADIUS = trunc(100.0 / K_LIN)
	--- Healing: +1 HP per tick within 150 full-size tiles of an own port (warshipPassiveHealing[Range]);
	--- docked: the port's level x 5 HP per tick shared by the ships docked there
	--- (warshipPortHealingBonusPerLevel); a port docks at most `level` ships.
	Rules.WARSHIP_PASSIVE_HEAL = 1
	Rules.WARSHIP_PASSIVE_HEAL_FULL = 150.0
	Rules.WARSHIP_PORT_HEAL_PER_LEVEL = 5
	--- Repair retreat below 75 % of (veterancy-adjusted) max health (warshipRetreatHealthPercent); a
	--- retreating ship switches port when another is within 0.75 x the squared distance
	--- (warshipPortSwitchThreshold); no retreat for 50 ticks after a manual move.
	Rules.WARSHIP_RETREAT_PCT = 75
	Rules.WARSHIP_RETREAT_FRAC = 0.75
	Rules.WARSHIP_PORT_SWITCH = 0.75
	Rules.WARSHIP_MANUAL_NO_RETREAT_TICKS = 50
	--- Speeds: 1 full-size tile per tick (2 while chasing a trade ship) — ticks per our tile x100.
	Rules.WARSHIP_TPT_X100 = trunc(100.0 * K_LIN)
	Rules.WARSHIP_HUNT_TPT_X100 = trunc(50.0 * K_LIN)
	--- Shells fly 3 full-size tiles per tick (air path) and fizzle if the target is gone or friendly.
	Rules.SHELL_SPEED_FULL = 3.0
	--- A trade ship sailing along a shore is safe from warships for 20 ticks
	--- (safeFromPiratesCooldownMax).
	Rules.SAFE_FROM_PIRATES_TICKS = 20
	--- Defense posts can shell transports / warships within 75 full-size tiles every 100 ticks;
	--- this targeting is off by default (Sim config
	--- "defense_posts_shoot" turns it on).
	Rules.DEFENSE_POST_SHOOTS = false
	Rules.DEFENSE_POST_SHELL_TICKS = 100
	Rules.DEFENSE_POST_TARGET_FULL = 75.0
	--- Build-click snap radius (the build search radius), for the UI.
	Rules.BUILD_SNAP_RADIUS = 15.0 / K_LIN

	--- Max health of a warship with `vet` veterancy (maxHealthWithVeterancy).
	function Rules.warship_max_hp(vet: number): number
		return 1000 * (100 + clampi(vet, 0, 3) * 20) // 100
	end

	--- Shell damage for a die `roll` in 1..5 and the shooter's veterancy.
	function Rules.shell_damage(roll: number, vet: number): number
		local mult = (clampi(roll, 1, 5) - 1) * 25 + 200
		if vet > 0 then
			mult = Defs.idiv(mult * (100 + vet * 20), 100)
		end
		return trunc(Defs.round(250 / 250.0 * mult))
	end

	--- Ticks a shell needs to cover `dist_tiles` of our tiles.
	function Rules.shell_flight_ticks(dist_tiles: number): number
		return math.max(1, trunc(math.ceil(dist_tiles * K_LIN / 3.0)))
	end

	--- Targeting range of warships in our tiles (euclidean, map.range_d2).
	function Rules.warship_range(): number
		return 130.0 / K_LIN
	end

	--- Transports an owner may have at sea at once (boatMaxNumber; a `player`: MAX_BOATS_PLAYER).
	function Rules.max_boats(_tiles: number?, player: boolean?): number
		return if player then Rules.MAX_BOATS_PLAYER else Rules.MAX_BOATS_PER_OWNER
	end

	--- tradeShipGold(dist): 75000 / (1 + e^(-0.03 (dist - 300))) + 50 dist, dist = full-size tiles sailed.
	function Rules.trade_gold(path_tiles: number): number
		local d = path_tiles * K_LIN
		return (75000.0 / (1.0 + math.exp(-0.03 * (d - 300.0))) + 50.0 * d) * Rules.TRADE_SCALE
	end

	--- Empires Front (2026-11-01, balance): port levels an owner holds at full trade (see ports_tick).
	Rules.PORT_FULL_LEVELS = 8

	--- tradeShipSaturation(ships): world-wide spawn throttle.
	function Rules.trade_saturation(ships: number): number
		local boost = 1.0 + 0.45 * math.exp(-ships / 120.0)
		local damping = 1.0 - sigmoid(ships, math.log(2.0) / 50.0, 330.0)
		local plateau = 0.25 * (1.0 - sigmoid(ships, math.log(2.0) / 100.0, 800.0))
		return boost * math.max(damping, plateau)
	end

	--- tradeShipSpawnRate: every 10 ticks each port spawns with probability 1 / rate (pity timer).
	function Rules.trade_spawn_rate(rejections: number, ships: number): number
		return math.max(1, math.floor(100.0 / (rejections + 1) / Rules.trade_saturation(ships)))
	end

	-- ---------------------------------------------------------------------------------------------
	-- Nukes (index = Defs.N_*; nukeMagnitudes, nukeSpeed, nukeDeathFactor, costs,
	-- nukeAllianceBreakThreshold, MIRV warheads)
	-- ---------------------------------------------------------------------------------------------
	--- Atom 750k, hydrogen 5M, MIRV 25M (+15M per MIRV launched in the match; see nuke_cost()).
	--- (Arsenal: mega 2.5M, scattershot 3.75M; a shell, an air strike and a railgun slug are free —
	--- their battery, airfield or railgun is the price.)
	--- (2026-11-26: the curses, Core/SimCurses: wolves 2M, flood 3M, starvation siege 2.5M, traitors 3.5M;
	--- the era's in Data/Eras)
	Rules.NUKE_COST = zt({ 750000, 5000000, 25000000, 0, 2500000, 3750000, 0, 0, 0, 1200000, 9000000, 2000000, 3000000, 2500000, 3500000 })
	Rules.MIRV_COST_STEP = 15000000
	--- nukeMagnitudes (full-size tiles): atom 12/30, hydrogen 80/100, warhead 12/18 (inner / outer).
	--- (Arsenal: mega = twice an atom bomb's radii, four times its ground; scattershot's own crater is
	--- an atom bomb's; a shell, an air strike and a slug have one blast disc and take no land.)
	--- (the plague: no blast; its outer radius is only the target ring)
	--- (2026-11-26, the curses: no blast. The wolves' and the traitors' outer radius is only the target
	--- ring; the flood's is how far from where it lands the water reaches, its inner radius how far
	--- inland; the starvation siege's how far round it the Farms burn.)
	Rules.NUKE_INNER_FULL = f32t({ 12.0, 80.0, 0.0, 12.0, 24.0, 12.0, 0.0, 0.0, 0.0, 0.0, 5.0, 0.0, 12.0, 0.0, 0.0 })
	Rules.NUKE_OUTER_FULL = f32t({ 30.0, 100.0, 0.0, 18.0, 60.0, 30.0, 1.5, 15.0, 5.0, 4.0, 12.0, 8.0, 40.0, 30.0, 12.0 })
	--- Outer blast radius in our tiles (UI displays trunc(NUKE_RADIUS[kind])).
	Rules.NUKE_RADIUS = f32t({
		30.0 / K_LIN,
		100.0 / K_LIN,
		0.0,
		18.0 / K_LIN,
		60.0 / K_LIN,
		30.0 / K_LIN,
		1.5 / K_LIN,
		15.0 / K_LIN,
		5.0 / K_LIN,
		4.0 / K_LIN,
		9.0 / K_LIN,
		8.0 / K_LIN,
		40.0 / K_LIN,
		30.0 / K_LIN,
		12.0 / K_LIN,
	})
	--- SAMs always hit what they can reach; the MIRV carrier itself can't be intercepted (nor can a
	--- shell, an air strike or a slug).
	--- (Empires Front 2026-11-06: a Watchtower stops only the fire (the hydrogen kind); the bombard (the
	--- atom kind) and the plague can't be stopped, only softened by Walls, Fortresses and Temples.)
	--- (2026-11-07: nor the rain of fire arrows)
	--- (2026-11-26: nor the curses: no tower stops a wolf pack, a flood, an army or a spy)
	Rules.NUKE_INTERCEPT_P = f32t({ 0.0, 1.0, 0.0, 1.0, 1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 })
	--- (2026-11-07) A Watchtower of SAM_HEAVY_LEVEL or more also stops one shot of the weapons nothing
	--- else stops (SAM_HEAVY_KINDS: the bombard, the plague; and of a rain of fire arrows, every sheaf
	--- of the volley falling within its reach on its owner's or its friends' land), then waits
	--- SAM_HEAVY_RELOAD ticks before it can again.
	Rules.SAM_HEAVY_LEVEL = 10
	Rules.SAM_HEAVY_RELOAD = 1200
	Rules.SAM_HEAVY_KINDS = { [Defs.N_ATOM] = true, [Defs.N_PLAGUE] = true }
	function Rules.sam_heavy_ready(s: any, tick: number): boolean
		return (s.level or 1) >= Rules.SAM_HEAVY_LEVEL
			and (s.heavy_tick == nil or s.heavy_tick + Rules.SAM_HEAVY_RELOAD <= tick)
	end
	--- (2026-11-07) A bombard razes its inner circle and BOMBARD_OUTER_P of the ring beyond (was a half).
	Rules.BOMBARD_OUTER_P = 0.7
	--- defaultSamMissileSpeed 12 full-size tiles/tick (manhattan time to reach); a bomb or warhead can be
	--- targeted only within defaultNukeTargetableRange (150 full-size tiles) of its target or of its launch point.
	Rules.SAM_MISSILE_SPEED_FULL = 12.0
	Rules.NUKE_TARGETABLE_FULL = 150.0
	--- nukeSpeed (full-size tiles per tick): atom / hydrogen 10, MIRV 15, warhead 22.
	--- (Arsenal: mega / scattershot 10 like the bombs; shell 6, air strike 8, slug 80.)
	--- (2026-11-26: the wolves run 4, the flood 7, the besieging army marches 5, the spies ride 6)
	Rules.NUKE_SPEED_FULL = f32t({ 10.0, 10.0, 15.0, 22.0, 10.0, 10.0, 6.0, 8.0, 80.0, 6.0, 12.0, 4.0, 7.0, 5.0, 6.0 })
	--- MIRV: 350 warheads within 1500 full-size tiles of the aim, on the target's land.
	Rules.MIRV_WARHEADS = 350
	Rules.MIRV_SPREAD = trunc(1500.0 / K_LIN)
	--- nukeAllianceBreakThreshold: 100 weighted full-size tiles (inner 1, outer 0.5) of an ally's land.
	Rules.NUKE_ALLIANCE_BREAK_FULL = 100.0

	-- ---------------------------------------------------------------------------------------------
	-- Empires Front (2026-11-06): the siege weapons (Core/SimNukes). The Siege Workshop (the silo: up to
	-- STRUCT_LIMITS a player, each weapon reloading on its own) fires the era's bombard (atom), fire (hydrogen) and
	-- the plague.
	-- ---------------------------------------------------------------------------------------------
	--- None flies before SIEGE_UNLOCK_TICKS of war (from the start of PLAYING).
	Rules.SIEGE_UNLOCK_TICKS = 3600
	--- Land a bombard or a fire scorches is free and scorched for SCORCH_TICKS (attacks into it are slow,
	--- Rules.fallout_modifier), then it is plain free land again.
	Rules.SCORCH_TICKS = 1200
	--- Fire: it spreads from where it lands to its outer radius over FIRE_SPREAD_TICKS; a tile within the
	--- inner radius burns with FIRE_BURN_INNER, one beyond it with FIRE_BURN_OUTER (a bombard razes the
	--- inner radius and half of the ring at once).
	Rules.FIRE_SPREAD_TICKS = 60
	--- (2026-11-07: fiercer, 0.95 and 0.6 from 0.8 and 0.4)
	Rules.FIRE_BURN_INNER = 0.95
	Rules.FIRE_BURN_OUTER = 0.6
	--- (2026-11-07) Every fire's front is ragged: how far it reaches is shrunk along FIRE_LOBES
	--- ({ waves around, amplitude }, each turned at random) and by up to FIRE_JITTER a tile.
	Rules.FIRE_LOBES = { { 3, 0.18 }, { 5, 0.1 }, { 8, 0.06 } }
	Rules.FIRE_JITTER = 0.12
	--- Walls and Fortresses: a tile behind a Border Wall's stones or within its owner's Fortress's reach
	--- burns / is razed with PROTECT_MULT of the chance, and a building there survives with PROTECT_SAVE.
	Rules.PROTECT_MULT = 0.5
	Rules.PROTECT_SAVE = 0.5
	--- The plague: the nation it lands on is sick for PLAGUE_TICKS and loses PLAGUE_LOSS_PER_S of its
	--- troops a second (x its severity). Every PLAGUE_SPREAD_GAP ticks a nation sick for at least
	--- PLAGUE_SPREAD_AFTER passes it to each neighbour with PLAGUE_SPREAD_P (x the neighbour's severity),
	--- for PLAGUE_SPREAD_TICKS; the launcher too, if it borders the sick. A nation that had it is immune
	--- for PLAGUE_IMMUNE_TICKS after. Each Temple cuts the severity by PLAGUE_TEMPLE_CUT, down to
	--- PLAGUE_MIN_SEVERITY.
	--- (2026-11-06, balance: no Watchtower stops it now, so it is milder: about 29% of the troops over its
	--- 75 s, was about 42% over 90 s, and a little less catching)
	--- (2026-11-06, the plague made deadly: nothing eases it (no Temple, no immunity against a direct hit);
	--- the struck nation loses 0.5% of its troops a second for 30 s (about 14%), raises none for a minute,
	--- and the land it spreads over breaks away as a free nation (PLAGUE_LAND_*). It costs a fortune that
	--- doubles with each use, PLAGUE_MAX_USES a player a match. Its neighbours catch it at
	--- PLAGUE_SPREAD_SEV, troops only.)
	--- (2026-11-07, harsher on the nation struck: sick a minute (about 26% of the troops at 0.5% a
	--- second), no troops raised for 90 s, PLAGUE_GOLD_LOSS of its treasury lost at once, 45% of its
	--- land breaking away over PLAGUE_LAND_TICKS, and the garrison of that land going with it.)
	Rules.PLAGUE_TICKS = 600
	Rules.PLAGUE_LAND_TICKS = 300
	Rules.PLAGUE_GOLD_LOSS = 0.25
	Rules.PLAGUE_SPREAD_TICKS = 200
	Rules.PLAGUE_LOSS_PER_S = 0.005
	Rules.PLAGUE_SPREAD_GAP = 100
	Rules.PLAGUE_SPREAD_AFTER = 100
	Rules.PLAGUE_SPREAD_P = 0.25
	Rules.PLAGUE_SPREAD_SEV = 0.5
	--- A nation the plague takes raises no new troops for PLAGUE_HALT_TICKS from then (x its severity).
	Rules.PLAGUE_HALT_TICKS = 900
	Rules.PLAGUE_IMMUNE_TICKS = 1800
	Rules.PLAGUE_TEMPLE_CUT = 0.0
	Rules.PLAGUE_MIN_SEVERITY = 1.0
	--- The struck nation's land the plague spreads over from where it landed (in PLAGUE_TICKS, its
	--- connected land only) and that breaks away as an independent nation: this share of its land, at
	--- least PLAGUE_LAND_MIN tiles.
	Rules.PLAGUE_LAND_SHARE = 0.45
	Rules.PLAGUE_LAND_MIN = 30
	--- (2026-11-07) Its shape (SimNukes._blight_key): lobes { waves around, strength } warp the distance
	--- by angle, so it reaches out in a few tendrils; PLAGUE_JITTER tiles of noise rag its edge. The free
	--- nation's colour is PLAGUE_TINT of the plague's green; PLAGUE_FX_TILES of each step's tiles go to
	--- the clients for the effects (Ev.BLIGHT).
	Rules.PLAGUE_LOBES = { { 2, 0.22 }, { 3, 0.3 }, { 5, 0.2 }, { 8, 0.1 } }
	Rules.PLAGUE_JITTER = 2.0
	Rules.PLAGUE_NOISE = { { 40, 6, 0.18 }, { 13, 3, 0.07 }, { 5, 1.5, 0.02 } }
	Rules.PLAGUE_TINT = 0.35
	Rules.PLAGUE_FX_TILES = 5
	--- Each player may send the plague this many times a match; each costs PLAGUE_COST_GROWTH x the last.
	--- (2026-11-07: 5 times, each half again dearer; were 2, doubling)
	Rules.PLAGUE_MAX_USES = 5
	Rules.PLAGUE_COST_GROWTH = 1.5

	--- (2026-11-06) The plague's price after `uses` of it by the player: the era's, doubled each time.
	function Rules.plague_cost(uses: number?): number
		return math.floor(Rules.nuke_cost("plague") * Rules.PLAGUE_COST_GROWTH ^ math.max(0, uses or 0))
	end

	--- (2026-11-07) The rain of fire arrows: when it lands, fire falls on every nation that isn't the
	--- launcher's ally or teammate (nor a new player): FIRERAIN_STRIKES_MIN..MAX fires each (one more a
	--- FIRERAIN_TILES_PER of its land), half of them on its buildings, over FIRERAIN_TICKS; each burns
	--- like a small Fire (nuke radii of N_FIRERAIN, FIRE_BURN_*: the land burns free, the buildings
	--- burn down) and spares the launcher's friends. At most FIRERAIN_STRIKES_ALL fires in all. Like
	--- the plague, FIRERAIN_MAX_USES a player a match, its price doubling (FIRERAIN_COST_GROWTH).
	--- (2026-11-07, a bit more destructive and dearer: 4-16 fires a nation, one more a 1,000 tiles, 300
	--- in all, wider fires (Data/Eras) and a price half as high again)
	Rules.FIRERAIN_TICKS = 100
	Rules.FIRERAIN_STRIKES_MIN = 4
	Rules.FIRERAIN_STRIKES_MAX = 16
	Rules.FIRERAIN_TILES_PER = 1000
	Rules.FIRERAIN_STRIKES_ALL = 300
	--- (where its fires fall on a nation's land: near its buildings, its capital, and tiles along its
	--- border, at most this many of the border looked at)
	Rules.FIRERAIN_BORDER_WALK = 3000
	--- (2026-11-07: 5 times a match, each half again dearer; were 2, doubling)
	Rules.FIRERAIN_MAX_USES = 5
	Rules.FIRERAIN_COST_GROWTH = 1.5
	--- (2026-11-07, like RoWorld's nuke, that leaves nothing standing) The rain is a volley: every fire
	--- is a sheaf of arrows shot at once from the launcher's Siege Workshop nearest it (Ev.VOLLEY: the
	--- clients draw them flying), FIRERAIN_FLIGHT_K x a bombard's time in the air (FIRERAIN_FLIGHT_MIN
	--- ..MAX ticks, + up to FIRERAIN_STAGGER so they don't all land at once). Where it lands it blows a
	--- crater, its inner radius razed whole (FIRERAIN_BURN_INNER) with the buildings in it, and its fire
	--- spreads, ragged (FIRE_LOBES), to its outer radius over FIRERAIN_SPREAD_TICKS, burning
	--- FIRERAIN_BURN_OUTER of the land it passes: left waste. On a nation of FIRERAIN_FREE_MIN_TILES or
	--- more, FIRERAIN_FREE_SHARE of its fires (those not on its buildings) set the burned land beyond
	--- the crater free instead, as one independent nation rising out of the flames.
	Rules.FIRERAIN_FLIGHT_K = 0.6
	Rules.FIRERAIN_FLIGHT_MIN = 25
	Rules.FIRERAIN_FLIGHT_MAX = 110
	Rules.FIRERAIN_STAGGER = 25
	Rules.FIRERAIN_SPREAD_TICKS = 80
	Rules.FIRERAIN_BURN_INNER = 1.0
	Rules.FIRERAIN_BURN_OUTER = 0.6
	Rules.FIRERAIN_FREE_SHARE = 0.35
	Rules.FIRERAIN_FREE_MIN_TILES = 1200
	--- (at most this many rise a rain: on its biggest victims; each is a new AI nation to run)
	Rules.FIRERAIN_FREE_MAX = 8
	--- (2026-11-07) The rain humbles the strong: a nation holding FIRERAIN_STRONG_SHARE of the map's
	--- land or more (and FIRERAIN_STRONG_MIN_TILES) takes FIRERAIN_STRONG_MULT x the fires (up to
	--- FIRERAIN_STRONG_MAX), loses FIRERAIN_STRONG_TROOPS of its army over the fires that land (a fire a
	--- Watchtower shoots down spares its share), and FIRERAIN_STRONG_UPRISINGS of its fires each set off
	--- an uprising: from where it lands, FIRERAIN_STRONG_UPRISE_SHARE of its land breaks away as a free
	--- nation over FIRERAIN_STRONG_UPRISE_TICKS (the garrison goes with it).
	Rules.FIRERAIN_STRONG_SHARE = 0.1
	Rules.FIRERAIN_STRONG_MIN_TILES = 3000
	Rules.FIRERAIN_STRONG_MULT = 1.75
	Rules.FIRERAIN_STRONG_MAX = 30
	Rules.FIRERAIN_STRONG_TROOPS = 0.3
	Rules.FIRERAIN_STRONG_UPRISINGS = 3
	Rules.FIRERAIN_STRONG_UPRISE_SHARE = 0.07
	Rules.FIRERAIN_STRONG_UPRISE_TICKS = 200
	--- (and its army raises no troops for FIRERAIN_STRONG_HALT_TICKS from an uprising on: its losses stick)
	Rules.FIRERAIN_STRONG_HALT_TICKS = 600
	--- (its colour: the old empire's, FIRERAIN_FREE_TINT of the way to ash-orange)
	Rules.FIRERAIN_FREE_TINT = 0.35
	--- Ticks a volley's arrows fly from `from_tile` to `to_tile` (W x H map).
	function Rules.firerain_flight(W: number, H: number, from_tile: number, to_tile: number): number
		local arc = Rules.munition_arc(W, H, from_tile, to_tile, Defs.N_FIRERAIN)
		return math.clamp(
			math.floor(Rules.nuke_arc_ticks(arc, Defs.N_FIRERAIN) * Rules.FIRERAIN_FLIGHT_K),
			Rules.FIRERAIN_FLIGHT_MIN,
			Rules.FIRERAIN_FLIGHT_MAX
		)
	end
	function Rules.firerain_cost(uses: number?): number
		return math.floor(Rules.nuke_cost("firerain") * Rules.FIRERAIN_COST_GROWTH ^ math.max(0, uses or 0))
	end
	--- The weapons a player may fire only so often a match: Defs.N_* -> uses allowed.
	Rules.LIMITED_USES = {
		[Defs.N_PLAGUE] = Rules.PLAGUE_MAX_USES,
		[Defs.N_FIRERAIN] = Rules.FIRERAIN_MAX_USES,
		[Defs.N_WOLVES] = 5,
		[Defs.N_FLOOD] = 5,
		[Defs.N_STARVE] = 5,
		[Defs.N_TRAITOR] = 5,
	}

	-- ---------------------------------------------------------------------------------------------
	-- (2026-11-26) The curses (Core/SimCurses): the dark arts of medieval war, fired from a Siege
	-- Workshop at a nation's land like the plague (no tower stops them, a new player is safe from them,
	-- aimed at an ally they break the alliance). Each LIMITED_USES a player a match, CURSE_COST_GROWTH x
	-- dearer each time.
	-- ---------------------------------------------------------------------------------------------
	Rules.CURSE_COST_GROWTH = 1.5
	--- A curse whose target lost the land it was aimed at while it flew (drowned, taken) strikes the
	--- target's land nearest it within CURSE_RETARGET full-size tiles.
	Rules.CURSE_RETARGET = 25.0
	--- The wolf pack: WOLVES_PACKS packs roam the struck nation's land for WOLVES_TICKS, each moving
	--- WOLVES_STRIDE_FULL tiles every WOLVES_STEP ticks (a ragged walk over its land, turning away from
	--- its edges); while they roam it loses WOLVES_BITE of its troops a second for each pack, and every
	--- Farm within WOLVES_MAUL_FULL of a pack takes WOLVES_MAUL_DMG (the herds: it loses a level at 0
	--- health, or is torn down at level 1).
	Rules.WOLVES_TICKS = 600
	Rules.WOLVES_PACKS = 3
	Rules.WOLVES_STEP = 10
	Rules.WOLVES_STRIDE_FULL = 4.0
	Rules.WOLVES_BITE = 0.0018
	Rules.WOLVES_MAUL_FULL = 7.0
	Rules.WOLVES_MAUL_DMG = 220
	--- The flood (the dikes broken): from the water (sea, lake or river) within its outer radius of where
	--- it lands, the water rises over the struck nation's land up to its inner radius inland, one tile
	--- deeper every FLOOD_WAVE ticks: the land drowns (free, waste: scorched land for Rules.SCORCH_TICKS,
	--- Defs.F_FLOOD), the buildings on it are swept away, and the troops on it drown (the nation keeps
	--- ((left / before) ^ FLOOD_TROOP_POW) of its army). At most FLOOD_MAX_SHARE of its land.
	Rules.FLOOD_WAVE = 5
	Rules.FLOOD_TROOP_POW = 3.0
	Rules.FLOOD_MAX_SHARE = 0.3
	--- The starvation siege: the struck nation raises no troops for STARVE_TICKS, loses STARVE_LOSS_PER_S
	--- of its army a second, its gold income falls by STARVE_GOLD_CUT, and the Farms within the siege's
	--- outer radius of where it lands burn (torn down).
	Rules.STARVE_TICKS = 900
	Rules.STARVE_LOSS_PER_S = 0.003
	Rules.STARVE_GOLD_CUT = 0.5
	--- The traitors: the province where they land breaks away (TRAITOR_LAND_SHARE of the nation's land,
	--- at least Rules.PLAGUE_LAND_MIN tiles, over TRAITOR_LAND_TICKS) as a free nation, the launcher's
	--- ally when alliances allow, its garrison going with it; and they bring the launcher
	--- TRAITOR_GOLD of the nation's treasury.
	Rules.TRAITOR_LAND_SHARE = 0.18
	Rules.TRAITOR_LAND_TICKS = 150
	Rules.TRAITOR_GOLD = 0.15
	--- The free nation's colour: the old empire's, TRAITOR_TINT of the way to the traitors' purple.
	Rules.TRAITOR_TINT = 0.4
	--- (2026-11-26) A curse's price after `uses` of it by the player: the era's, half again dearer each time.
	function Rules.curse_cost(kind_name: string, uses: number?): number
		return math.floor(Rules.nuke_cost(kind_name) * Rules.CURSE_COST_GROWTH ^ math.max(0, uses or 0))
	end

	--- (2026-11-06) Each Siege Workshop reloads each weapon on its own: a bombard fired leaves its fire
	--- and its plague loaded. SIEGE_RELOAD ticks per weapon (index Defs.N_*): the bombard 40 s, fire
	--- 75 s, the plague 2 minutes. Five workshops fire five of each before any of them waits.
	--- (2026-11-26: the curses 90 s each)
	Rules.SIEGE_RELOAD = {
		[Defs.N_ATOM] = 400,
		[Defs.N_HYDROGEN] = 750,
		[Defs.N_PLAGUE] = 1200,
		[Defs.N_FIRERAIN] = 1200,
		[Defs.N_WOLVES] = 900,
		[Defs.N_FLOOD] = 900,
		[Defs.N_STARVE] = 900,
		[Defs.N_TRAITOR] = 900,
	}
	function Rules.siege_reload(kind: number): number
		return Rules.SIEGE_RELOAD[kind] or Rules.RELOAD_TICKS[Defs.S_SILO]
	end
	--- A structure's `shots` queue holds the tick each shot fired; a Siege Workshop's also tells which
	--- weapon in the fraction: tick + kind / SHOT_KIND_DIV (exact in a double; a plain tick is a bombard).
	Rules.SHOT_KIND_DIV = 16
	function Rules.shot_value(tick: number, kind: number): number
		return tick + kind / Rules.SHOT_KIND_DIV
	end
	function Rules.shot_tick(v: number): number
		return math.floor(v)
	end
	function Rules.shot_kind(v: number): number
		return math.floor((v - math.floor(v)) * Rules.SHOT_KIND_DIV + 0.5)
	end
	--- How long shot `v` of a structure of kind `skind` reloads.
	function Rules.shot_reload(skind: number, v: number): number
		if skind == Defs.S_SILO then
			return Rules.siege_reload(Rules.shot_kind(v))
		end
		return Rules.RELOAD_TICKS[skind] or 0
	end
	--- Shots of a structure of kind `skind` still reloading at `tick` (a Siege Workshop's: of weapon
	--- `nkind` only, unless nil), and the ticks until the first of them is loaded again (0: none).
	function Rules.shots_busy(shots: { number }?, skind: number, tick: number, nkind: number?): (number, number)
		local busy, first = 0, math.huge
		for _, v in shots or {} do
			if skind == Defs.S_SILO and nkind ~= nil and Rules.shot_kind(v) ~= nkind then
				continue
			end
			local left = Rules.shot_tick(v) + Rules.shot_reload(skind, v) - tick
			if left > 0 then
				busy += 1
				first = math.min(first, left)
			end
		end
		return busy, if busy > 0 then first else 0
	end
	--- (2026-11-06, balance) War costs a big empire more: a siege weapon costs x (1 + SIEGE_SHARE_COST x
	--- the launcher's share of the map), rounded to 1k: x1.25 at 10%, x1.75 at 30%, x2.25 at 50%. Gold
	--- piled up by a runaway leader pays for its wars; a small nation fires at the base price.
	Rules.SIEGE_SHARE_COST = 2.5
	--- (The plague and the rain of fire arrows aren't scaled: each doubles with the player's uses of it,
	--- passed as `plague_uses`: plague_cost / firerain_cost.)
	function Rules.siege_cost(kind_name: string, share: number?, plague_uses: number?): number
		local base = Rules.nuke_cost(kind_name)
		local k = Defs.nuke_kind_from_name(kind_name)
		if base <= 0 or not Defs.SIEGE_KINDS[k] then
			return base
		end
		if k == Defs.N_PLAGUE then
			return Rules.plague_cost(plague_uses)
		elseif k == Defs.N_FIRERAIN then
			return Rules.firerain_cost(plague_uses)
		elseif Defs.CURSE_KINDS[k] then
			return Rules.curse_cost(kind_name, plague_uses)
		end
		-- (the share in whole percents, so the price shown and the price paid agree while borders move)
		local pct = math.floor(math.clamp(tonumber(share) or 0, 0, 1) * 100)
		local mult = 1.0 + Rules.SIEGE_SHARE_COST * pct / 100
		return math.floor(base * mult / 1000 + 0.5) * 1000
	end

	--- The plague's severity on a nation with `temples` finished Temples.
	function Rules.plague_severity(temples: number): number
		return math.max(Rules.PLAGUE_MIN_SEVERITY, 1.0 - Rules.PLAGUE_TEMPLE_CUT * math.max(temples, 0))
	end

	--- Ticks until the siege weapons may fly (0: they may), from when PLAYING began.
	function Rules.siege_unlock_left(playing_since: number?, tick: number): number
		local ps = tonumber(playing_since) or -1
		if ps < 0 then
			return Rules.SIEGE_UNLOCK_TICKS
		end
		return math.max(0, ps + Rules.SIEGE_UNLOCK_TICKS - tick)
	end

	--- (inner, outer) blast radii in OUR tiles for nuke kind `kind`; MIRV: (0, spread).
	--- (GDScript returned Vector2(inner, outer).)
	function Rules.nuke_radii(kind: number): (number, number)
		if kind == Defs.N_MIRV then
			return 0.0, Rules.MIRV_SPREAD
		end
		if kind < 0 or kind >= Defs.NUKE_KIND_COUNT then
			return 0.0, 0.0
		end
		return Rules.NUKE_INNER_FULL[kind] / K_LIN, Rules.NUKE_OUTER_FULL[kind] / K_LIN
	end

	--- Gold cost of a nuke; the MIRV grows by 15M for every MIRV already launched in the match.
	function Rules.nuke_cost(kind_name: string, mirvs_launched: number?): number
		local k = Defs.nuke_kind_from_name(kind_name)
		if k < 0 or k == Defs.N_WARHEAD or k == Defs.N_SHELL then
			return -1
		end
		if k == Defs.N_MIRV then
			return Rules.NUKE_COST[k] + Rules.MIRV_COST_STEP * math.max(mirvs_launched or 0, 0)
		end
		return Rules.NUKE_COST[k]
	end

	--- Flight time in ticks over `dist_tiles` of OUR tiles at nukeSpeed.
	function Rules.nuke_flight_ticks(dist_tiles: number, kind: number?): number
		local speed = Rules.NUKE_SPEED_FULL[clampi(kind or Defs.N_ATOM, 0, Defs.NUKE_KIND_COUNT - 1)]
		return math.max(1, trunc(math.ceil(dist_tiles * K_LIN / speed)))
	end

	--- The nuke flight path, a parabola-like arc:
	--- a cubic Bezier from the silo's tile centre to the target's, its control
	--- points a quarter and three quarters along, raised by max(dist / 3, 50 full-size tiles) toward the top of
	--- the map (clamped to it), flown at constant speed along the curve. The Sim's trajectory (what SAMs
	--- intercept) and the renderer's nuke both come from this arc, so a nuke seen crossing a SAM is one
	--- the SAM can reach (2026-09-29: a SAM shoots down the nukes that pass over it; the Sim
	--- flew a straight line under the drawn arc).
	--- nuke_arc builds its arc-length table (NUKE_ARC_SAMPLES segments); nuke_arc_at the point at
	--- arc-length fraction s in [0, 1] (tile units, map space); nuke_arc_ticks the flight time.
	Rules.NUKE_ARC_MIN_HEIGHT_FULL = 50.0
	Rules.NUKE_ARC_SAMPLES = 96
	function Rules.nuke_arc(W: number, H: number, from_tile: number, to_tile: number): any
		local sx, sy = from_tile % W + 0.5, from_tile // W + 0.5
		local dx, dy = to_tile % W + 0.5, to_tile // W + 0.5
		local ddx, ddy = dx - sx, dy - sy
		local dist = math.sqrt(ddx * ddx + ddy * ddy)
		local hmax = math.max(dist / 3, Rules.NUKE_ARC_MIN_HEIGHT_FULL / K_LIN)
		local p1x, p1y = sx + ddx / 4, math.clamp(sy + ddy / 4 - hmax, 0, H - 1)
		local p2x, p2y = sx + ddx * 3 / 4, math.clamp(sy + ddy * 3 / 4 - hmax, 0, H - 1)
		local n = Rules.NUKE_ARC_SAMPLES
		local xs, ys, lens = table.create(n + 1), table.create(n + 1), table.create(n + 1)
		local total = 0.0
		local px, py = sx, sy
		for i = 0, n do
			local t = i / n
			local u = 1 - t
			local a, b, c, d = u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t
			local x = a * sx + b * p1x + c * p2x + d * dx
			local y = a * sy + b * p1y + c * p2y + d * dy
			if i > 0 then
				total += math.sqrt((x - px) * (x - px) + (y - py) * (y - py))
			end
			xs[i + 1], ys[i + 1], lens[i + 1] = x, y, total
			px, py = x, y
		end
		return { xs = xs, ys = ys, lens = lens, length = total }
	end

	function Rules.nuke_arc_at(arc: any, s: number): (number, number)
		local xs, ys, lens = arc.xs, arc.ys, arc.lens
		local total = arc.length
		if total <= 0 then
			return xs[1], ys[1]
		end
		local want = math.clamp(s, 0, 1) * total
		local lo, hi = 1, #lens
		while hi - lo > 1 do
			local mid = (lo + hi) // 2
			if lens[mid] < want then
				lo = mid
			else
				hi = mid
			end
		end
		local seg = lens[hi] - lens[lo]
		local f = if seg > 0 then (want - lens[lo]) / seg else 0
		return xs[lo] + (xs[hi] - xs[lo]) * f, ys[lo] + (ys[hi] - ys[lo]) * f
	end

	--- Ticks to fly `arc`: a nuke moves nukeSpeed full-size tiles along the curve per tick.
	function Rules.nuke_arc_ticks(arc: any, kind: number?): number
		local speed = Rules.NUKE_SPEED_FULL[clampi(kind or Defs.N_ATOM, 0, Defs.NUKE_KIND_COUNT - 1)]
		return math.max(1, trunc(math.ceil(arc.length * K_LIN / speed)))
	end

	-- ---------------------------------------------------------------------------------------------
	-- The Arsenal (2026-10-04: units unlocked with Stars or Robux, Data/Arsenal). Numbers
	-- are in full-size tiles like everything above.
	-- ---------------------------------------------------------------------------------------------
	--- Munitions that fly a straight line (a shell, a bomber's run, a railgun slug); the others fly
	--- the nuke arc (nuke_arc).
	Rules.NUKE_FLAT = zt({ false, false, false, false, false, false, true, true, true, false, false, false, false, false, false })
	--- The structure a munition leaves from (Defs.S_*): bombs a silo, an air strike an airfield, a slug
	--- a railgun. (Shells are fired by the battery itself; warheads come off a MIRV or a scattershot.)
	Rules.NUKE_LAUNCHER = zt({
		Defs.S_SILO,
		Defs.S_SILO,
		Defs.S_SILO,
		-1,
		Defs.S_SILO,
		Defs.S_SILO,
		Defs.S_ARTILLERY,
		Defs.S_AIRFIELD,
		Defs.S_RAILGUN,
		Defs.S_SILO,
		Defs.S_SILO,
		Defs.S_SILO,
		Defs.S_SILO,
		Defs.S_SILO,
		Defs.S_SILO,
	})
	--- A structure that fires reloads for this long per shot (index Defs.S_*; 0: it doesn't fire).
	--- SAMCooldown / SiloCooldown 90; an airfield rearms for 30 s, a railgun reloads for 25 s. A battery
	--- rolls its own gap per shot (ARTILLERY_GAP_*).
	--- (Empires Front 2026-11-06: a Siege Workshop reloads for a minute between shots)
	Rules.RELOAD_TICKS = zt({ 0, 0, 0, 0, 90, 600, 0, 300, 250, 0, 0, 0, 0 })
	--- What the Rapid Reload unlock makes of every reload of its owner's.
	Rules.RAPID_RELOAD_MULT = 0.5
	--- Artillery: a battery shells whatever isn't its owner's or an ally's within 45 tiles, every 4 to
	--- 7 s (a new battery waits one gap first; with nothing in range it looks again every 2 s).
	Rules.ARTILLERY_RANGE_FULL = 45.0
	Rules.ARTILLERY_GAP_MIN = 40
	Rules.ARTILLERY_GAP_MAX = 70
	Rules.ARTILLERY_IDLE_TICKS = 20
	Rules.ARTILLERY_SAMPLES = 24
	--- A shell kills 2.88 % of the army whose land it hits (at least 1,440, at most 19,200) and does
	--- 150 damage to the structures within 1.5 tiles.
	Rules.SHELL_KILL_FRAC = 0.0288
	Rules.SHELL_KILL_MIN = 1440.0
	Rules.SHELL_KILL_MAX = 19200.0
	--- Air strike: an airfield reaches 156 tiles; the bombs fall on a 15-tile disc and kill, per army
	--- with land under it, 60 troops per tile hit up to 6 % of that army; structures take 600.
	Rules.AIRFIELD_RANGE_FULL = 156.0
	Rules.AIRSTRIKE_KILL_PER_TILE = 60.0
	Rules.AIRSTRIKE_KILL_FRAC = 0.06
	--- Railgun: no range limit; a 5-tile disc, 150 troops per tile up to 4 % of the army; structures
	--- take 1000 (a level).
	Rules.SLUG_KILL_PER_TILE = 150.0
	Rules.SLUG_KILL_FRAC = 0.04
	--- Damage a munition does to each structure in its disc (index Defs.N_*).
	Rules.STRIKE_DAMAGE = zt({ 0, 0, 0, 0, 0, 0, 150, 600, 1000, 0 })
	--- Health of a structure (index Defs.S_*), only ever lowered by a shell, an air strike or a slug:
	--- at 0 it loses a level and is whole again, or is destroyed at level 1.
	Rules.STRUCT_HP = zt({ 1000, 1000, 1000, 600, 1000, 1000, 600, 800, 1000, 800, 800, 1000, 1000 })
	--- Scattershot: 4 to 6 warheads come down 28 to 46 tiles around the aim point.
	Rules.SCATTER_MIN = 4
	Rules.SCATTER_MAX = 6
	Rules.SCATTER_NEAR_FULL = 28.0
	Rules.SCATTER_FAR_FULL = 46.0
	--- Reinforcements: 100,000 gold brings a fifth of the troop cap (never past the cap), every 30 s.
	Rules.REINFORCE_COST = 100000.0
	Rules.REINFORCE_FRACTION = 0.20
	Rules.REINFORCE_COOLDOWN_TICKS = 300

	--- Empires Front (2026-11-01): what a rebel province is worth (Core/SimRevolts: the price of buying
	--- it back). Land: LAND_VALUE gold per 1% of the map, times the land's terrain (TERRAIN_VALUE: the
	--- mountains' ore, the plains' farms; tundra and ice are worth little). Troops: TROOP_VALUE gold a
	--- troop (what Reinforcements cost, about). Buildings: STRUCT_VALUE of what their levels cost to
	--- build. Rounded to 1,000, at least REBEL_PRICE_MIN.
	Rules.LAND_VALUE = 600000.0
	Rules.TERRAIN_VALUE = { [Defs.T_PLAINS] = 1.0, [Defs.T_HIGHLAND] = 1.15, [Defs.T_MOUNTAIN] = 1.3, [Defs.T_TUNDRA] = 0.6, [Defs.T_ICECAP] = 0.3 }
	Rules.TROOP_VALUE = 0.5
	Rules.STRUCT_VALUE = 0.5
	Rules.REBEL_PRICE_MIN = 25000.0
	local function k1000(v: number): number
		return math.floor(v / 1000 + 0.5) * 1000
	end
	--- (total, land, troops, buildings) gold: `share` of the map held, its mean terrain value, the
	--- troops on it and the build cost of the structure levels on it.
	function Rules.province_value(share: number, terrain: number, troops: number, structs_gold: number): (number, number, number, number)
		local land = k1000(Rules.LAND_VALUE * math.max(share, 0) * 100.0 * math.max(terrain, 0))
		local tg = k1000(math.max(troops, 0) * Rules.TROOP_VALUE)
		local bg = k1000(math.max(structs_gold, 0) * Rules.STRUCT_VALUE)
		return math.max(Rules.REBEL_PRICE_MIN, land + tg + bg), land, tg, bg
	end
	--- Crushing a revolt in time (SimRevolts.CRUSH_TICKS) pays this share of the price the rebels
	--- asked when they rose, between REBEL_CRUSH_MIN and REBEL_CRUSH_MAX.
	Rules.REBEL_CRUSH_RATE = 0.75
	Rules.REBEL_CRUSH_MIN = 50000.0
	Rules.REBEL_CRUSH_MAX = 1500000.0
	function Rules.rebel_crush_gold(price: number): number
		local v = math.clamp(price * Rules.REBEL_CRUSH_RATE, Rules.REBEL_CRUSH_MIN, Rules.REBEL_CRUSH_MAX)
		return math.floor(v / 1000 + 0.5) * 1000
	end

	function Rules.artillery_range(): number
		return 45.0 / K_LIN
	end

	--- Reach of the structure a munition leaves from, in OUR tiles (0: no limit).
	function Rules.launch_range(kind: number): number
		if kind == Defs.N_AIRSTRIKE then
			return 156.0 / K_LIN
		elseif kind == Defs.N_SHELL then
			return 45.0 / K_LIN
		end
		return 0.0
	end

	--- A munition's flight path: the nuke arc for the bombs, a straight line for a shell, an air
	--- strike and a slug (same table shape, so nuke_arc_at / nuke_arc_ticks work on both).
	function Rules.munition_arc(W: number, H: number, from_tile: number, to_tile: number, kind: number?): any
		if kind == nil or not Rules.NUKE_FLAT[kind] then
			return Rules.nuke_arc(W, H, from_tile, to_tile)
		end
		local sx, sy = from_tile % W + 0.5, from_tile // W + 0.5
		local dx, dy = to_tile % W + 0.5, to_tile // W + 0.5
		local len = math.sqrt((dx - sx) * (dx - sx) + (dy - sy) * (dy - sy))
		return { xs = { sx, dx }, ys = { sy, dy }, lens = { 0.0, len }, length = len }
	end

	--- Troops a strike (shell / air strike / slug) kills of an army of `troops` with `src_tiles`
	--- full-size tiles of land under the blast.
	function Rules.strike_kill(kind: number, troops: number, src_tiles: number): number
		local t = math.max(troops, 0.0)
		if kind == Defs.N_SHELL then
			return math.min(t, clampi(math.floor(t * 0.0288), 1440.0, 19200.0))
		elseif kind == Defs.N_AIRSTRIKE then
			return math.floor(math.min(t, src_tiles * 60.0, t * 0.06))
		elseif kind == Defs.N_SLUG then
			return math.floor(math.min(t, src_tiles * 150.0, t * 0.04))
		end
		return 0.0
	end

	--- Troops one Reinforcements call brings an army of `troops` under `cap`.
	function Rules.reinforce_troops(troops: number, cap: number): number
		return math.max(0, math.min(math.floor(cap * 0.20), math.floor(cap) - math.floor(troops)))
	end

	--- nukeDeathFactor for a warhead, per full-size tile: 500 * (1 - e^(-2 * excess / max)).
	function Rules.warhead_death(troops: number, max_troops: number): number
		local m = math.max(max_troops, 1.0)
		local excess = math.max(0.0, troops - 0.03 * m)
		return 500.0 * (1.0 - math.exp(-2.0 * excess / m))
	end

	-- ---------------------------------------------------------------------------------------------
	-- Diplomacy & victory (traitor*, win share)
	-- ---------------------------------------------------------------------------------------------
	--- allianceRequestDuration 20 s: a request is rejected once
	--- more than this many ticks passed since it was made.
	Rules.ALLY_REQUEST_TICKS = 200
	--- allianceRequestCooldown 30 s: a player can't send a new request to
	--- the same player until this many ticks after the previous (answered or expired) one was made.
	Rules.ALLY_REQUEST_COOLDOWN_TICKS = 300
	--- allianceDuration 5 min: an alliance expires this many ticks after it was formed
	--- or last renewed (expiresAt <= ticks: it ends, no traitor penalty).
	Rules.ALLIANCE_TICKS = 3000
	--- allianceExtensionPromptOffset 30 s: renewal can be asked in the last 300
	--- ticks; once both allies asked, the alliance is extended: expiresAt = now + ALLIANCE_TICKS.
	Rules.ALLIANCE_EXTEND_WINDOW_TICKS = 300
	--- Empires Front (2026-11-05): what an alliance is worth.
	---   * ALLY_INCOME: each ally (ALLY_INCOME_MAX at most) adds this share to the gold income;
	---   * ALLIED_VICTORY: off (2026-11-06): allies don't win together; a win is one nation's own
	---     land (Sim._allied_victory stays for a mode that wants it).
	Rules.ALLY_INCOME = 0.05
	Rules.ALLY_INCOME_MAX = 3
	Rules.ALLIED_VICTORY = false
	--- traitorDuration 30 s; traitors take x0.5 attacker losses (traitorDefenseDebuff) and x0.8 attack
	--- time (traitorSpeedDebuff) when attacked.
	Rules.TRAITOR_TICKS = 300
	Rules.TRAITOR_DEFENSE_DEBUFF = 0.5
	Rules.TRAITOR_SPEED_DEBUFF = 0.8
	--- Owners are hostile for this long after one attacked the other.
	Rules.HOSTILE_TICKS = 600
	--- Nukes leave a much longer grudge.
	Rules.NUKE_GRUDGE_TICKS = 3000
	Rules.AI_MAX_ALLIES = 3
	--- (Empires Front 2026-11-05) In a free-for-all every player and bot holds at most ALLY_MAX
	--- alliances at once: a request, an answer or a new alliance past it is refused. In a team game
	--- there are no alliances at all: the team is the alliance (SimState.form_alliance).
	Rules.ALLY_MAX = 3
	function Rules.ally_full(count: number?): boolean
		return (count or 0) >= Rules.ALLY_MAX
	end
	--- Win share: 80 % of the land that is not fallout.
	Rules.WIN_SHARE = 0.8

	-- ---------------------------------------------------------------------------------------------
	-- Human protection (our AI behaviour layer; index = difficulty)
	-- ---------------------------------------------------------------------------------------------
	--- No AI attacks a human before this many ticks after PLAYING starts. Each AI adds its own
	--- random delay (0..HUMAN_GRACE_JITTER) plus HUMAN_GRACE_PER_TILE per tile of distance beyond
	--- HUMAN_GRACE_NEAR tiles, so wars trickle in instead of starting on one tick.
	Rules.HUMAN_GRACE_TICKS = zt({ 3000, 1800, 1200 })
	Rules.HUMAN_GRACE_JITTER = 900
	Rules.HUMAN_GRACE_NEAR = 40
	Rules.HUMAN_GRACE_PER_TILE = 3
	Rules.HUMAN_GRACE_MAX_EXTRA = 1200
	--- Empires Front (2026-11-03): a player's first ROOKIE_MATCHES matches (solo and public) protect them
	--- more: every AI waits ROOKIE_GRACE_MULT times as long before it may attack them, and at most
	--- ROOKIE_MAX_WARS AI fight them at once.
	Rules.ROOKIE_MATCHES = 3
	Rules.ROOKIE_GRACE_MULT = 2.0
	Rules.ROOKIE_MAX_WARS = 1
	--- At most this many AI nations may be at war with one human at once (tribes don't count).
	Rules.MAX_AI_WARS_ON_HUMAN = zt({ 1, 2, 3 })
	--- The smart bot players of a public match (Sim.SMART_BOTS, playing at Sim.SMART_SKILL) are no
	--- harsher towards players than this difficulty's AI: its grace above, its limit on wars, how
	--- often it passes a player over as a target (SimAI.HUMAN_SKIP). They were the one AI of a public
	--- match that came for a player after 3 minutes instead of 5, passed one over 1 time in 4 instead
	--- of 3 in 4, and joined a war another AI already had on one (made a little easier for
	--- public matches on 2026-10-05). The rest of them stays as it was: their troops,
	--- their pace, their wars on the AI. Also the difficulty of a public match's "Protected" countdown.
	Rules.SMART_VS_PLAYERS = 0
	--- Endgame capitulation (AI nations only): after CAPITULATE_AGE ticks of play, a nation
	--- holding less than CAPITULATE_SHARE of the land that is attacked by an owner with
	--- CAPITULATE_RATIO times its troops surrenders all its land (and gold) to that attacker.
	Rules.CAPITULATE_AGE = 12000
	Rules.CAPITULATE_SHARE = 0.02
	Rules.CAPITULATE_RATIO = 8.0
	Rules.CAPITULATE_GAP = 300

	--- Earliest tick (counted from the start of PLAYING) at which any AI may attack a human —
	--- for a "protected" countdown in the UI. Counter-attacks against a human who attacks first are
	--- always allowed.
	function Rules.human_grace_ticks(difficulty: number): number
		return Rules.HUMAN_GRACE_TICKS[clampi(difficulty, 0, 2)]
	end

	-- ---------------------------------------------------------------------------------------------
	-- Empires Front: the active era's balance (Data/Eras rules), over the numbers above
	-- ---------------------------------------------------------------------------------------------
	local era = Eras.current()
	local er = if era ~= nil then era.rules else nil
	if er ~= nil then
		for kind_name, v in er.nuke or {} do
			local k = Defs.nuke_kind_from_name(kind_name)
			if k >= 0 then
				Rules.NUKE_INNER_FULL[k] = f32(v[1])
				Rules.NUKE_OUTER_FULL[k] = f32(v[2])
				Rules.NUKE_RADIUS[k] = f32(v[2] / K_LIN)
				if v[3] ~= nil then
					Rules.NUKE_SPEED_FULL[k] = f32(v[3])
				end
				if v[4] ~= nil then
					Rules.NUKE_COST[k] = v[4]
				end
			end
		end
		if er.mirv_warheads then
			Rules.MIRV_WARHEADS = er.mirv_warheads
		end
		if er.mirv_spread_full then
			Rules.MIRV_SPREAD = trunc(er.mirv_spread_full / K_LIN)
		end
		-- (2026-11-06: a Siege Workshop always has a reach: the era's, else 650 full-size tiles)
		local silo_r = er.silo_range_full or 650
		local air_r = er.airstrike_range_full or 156.0
		local art_r = er.artillery_range_full or 45.0
		local rail_r = er.railgun_range_full or 0
		Rules.AIRFIELD_RANGE_FULL = air_r
		Rules.ARTILLERY_RANGE_FULL = art_r
		function Rules.artillery_range(): number
			return art_r / K_LIN
		end
		function Rules.launch_range(kind: number): number
			if kind == Defs.N_AIRSTRIKE then
				return air_r / K_LIN
			elseif kind == Defs.N_SHELL then
				return art_r / K_LIN
			elseif kind == Defs.N_SLUG then
				return rail_r / K_LIN
			elseif Rules.NUKE_LAUNCHER[kind] == Defs.S_SILO then
				return silo_r / K_LIN
			end
			return 0.0
		end
		local ws_r = er.warship_range_full or 130.0
		Rules.WARSHIP_RANGE_FULL = ws_r
		Rules.WARSHIP_RANGE = trunc(ws_r / K_LIN)
		function Rules.warship_range(): number
			return ws_r / K_LIN
		end
		local hp = er.warship_hp or 1000
		Rules.WARSHIP_HP = hp
		function Rules.warship_max_hp(vet: number): number
			return hp * (100 + clampi(vet, 0, 3) * 20) // 100
		end
		local ws = er.warship_speed or 1.0
		Rules.WARSHIP_TPT_X100 = math.max(1, trunc(100.0 * K_LIN * ws))
		Rules.WARSHIP_HUNT_TPT_X100 = math.max(1, trunc(50.0 * K_LIN * ws))
		local bs = er.boat_speed or 1.0
		Rules.TRANSPORT_TPT_X100 = math.max(1, trunc(100.0 * K_LIN * bs))
		Rules.TRADE_TPT_X100 = math.max(1, trunc(100.0 * K_LIN * bs))
		local sk = er.sam_range or 0.6
		function Rules.sam_range(level: number?): number
			local l = level or 1
			return sk * (150.0 - 480.0 / (math.max(l, 1) + 5)) / K_LIN
		end
	end

	--- The Forge's bonus of an owner whose finished Forges add up to `levels` levels: (attack,
	--- defence) fractions and the tiers open (Data/Eras forge).
	function Rules.forge_bonus(levels: number): (number, number, number)
		return Eras.forge_bonus(levels)
	end

	return Rules
end

local cache: { [number]: any } = {}

--- Rules scaled for maps whose tiles are `k_lin` full-size tiles across (cached per value).
local function for_k(k_lin: number?): any
	local k = tonumber(k_lin) or 1.0
	if k <= 0 or k ~= k then
		k = 1.0
	end
	local r = cache[k]
	if r == nil then
		r = build(k)
		cache[k] = r
		r.for_k = for_k
		r.for_map = function(map: any): any
			return for_k(if map ~= nil then map.k_lin else nil)
		end
	end
	return r
end

local base = for_k(1.0)

--- Empires Front: rebuilds every cached rules table in place for the active era (Data/Eras.active,
--- set by Core/Era). Modules keep their references: the tables' contents change, not the tables.
function base.rebuild_for_era()
	for k, r in cache do
		local fk, fm, rb = r.for_k, r.for_map, r.rebuild_for_era
		table.clear(r)
		build(k, r)
		r.for_k, r.for_map, r.rebuild_for_era = fk, fm, rb
	end
end

return base
