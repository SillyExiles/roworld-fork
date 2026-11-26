--!native
-- Empires Front: every text the player reads, in the words of the era in play (Data/Eras words). The base
-- game names a Warship, an Atom Bomb, a Missile Silo; on the Roman map they are a Quinquereme, an Onager
-- Volley, a Siege Workshop. Rather than touching every label, this watches the PlayerGui's text objects
-- and rewrites their Text when it changes:
--   * one pass per text, longest terms first, matches only on word boundaries (%f), every case of a term
--     (Warship / warship / WARSHIP, and the plural); a replaced word is never matched again;
--   * "a"/"an" before a replaced term follows the new word ("an Atom Bomb" -> "a Fire Rocket");
--   * results are memoised (texts repeat: counters, tooltips), and a text already in the era's words
--     maps to itself, so rewriting Text never loops.
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")

local Airfront = RS:WaitForChild("Airfront")
local Eras = require(Airfront:WaitForChild("Data"):WaitForChild("Eras")) :: any
local Era = require(Airfront:WaitForChild("Core"):WaitForChild("Era")) :: any
-- (2026-11-07) the player's language: before the era's words, the text; after them, the era's names
local Lang = require(script.Parent:WaitForChild("Lang")) :: any

local EraText = {}

type Rule = { find: string, art: string?, pat: string, repl: string, art_new: string }

local rules: { Rule } = {}
local memo: { [string]: string } = {}
local memo_n = 0
local MEMO_MAX = 6000

local function esc(s: string): string
	return (string.gsub(s, "[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

local function plural(s: string): string
	local last = string.sub(s, -1)
	local last2 = string.sub(s, -2)
	if last == "y" and not string.find("aeiou", string.sub(s, -2, -2), 1, true) then
		return string.sub(s, 1, -2) .. "ies"
	elseif last == "s" or last == "x" or last2 == "sh" or last2 == "ch" then
		return s .. "es"
	end
	return s .. "s"
end

local function article_for(word: string): string
	local c = string.lower(string.sub(word, 1, 1))
	return if c == "a" or c == "e" or c == "i" or c == "o" or c == "u" then "an" else "a"
end

local function add(list: { { any } }, a: string, b: string, plain: boolean?, bare: boolean?)
	table.insert(list, { a, b, plain, bare })
end

local function build(id: string?)
	table.clear(rules)
	table.clear(memo)
	memo_n = 0
	local era = Eras.get(id)
	local pairs_: { { string } } = {}
	local src: { { any } } = table.clone(Eras.COMMON_WORDS)
	if era ~= nil then
		for _, w in era.words do
			table.insert(src, w)
		end
	end
	local seen: { [string]: boolean } = {}
	for _, w in src do
		local a, b, bp = w[1], w[2], w[3]
		-- (2026-11-26) a name the same in the plural ("War Dogs", "Ides of March") takes no article:
		-- "with a Wolf Pack" -> "with War Dogs"
		local bare = bp ~= nil and bp == b
		local forms = { { a, b }, { plural(a), bp or plural(b) } }
		for fi, f in forms do
			local x, y = f[1], f[2]
			local variants = { { x, y } }
			-- lower case (not for acronyms like SAM / MIRV)
			if string.lower(x) ~= x and string.upper(x) ~= x then
				table.insert(variants, { string.lower(x), string.lower(y) })
			end
			table.insert(variants, { string.upper(x), string.upper(y) })
			for _, v in variants do
				if not seen[v[1]] then
					seen[v[1]] = true
					add(pairs_, v[1], v[2], nil, bare and fi == 1)
				end
			end
		end
	end
	-- (2026-11-26) the era's names in the player's language: an era word with `pt` / `es` / `ru` names
	-- ({ singular, plural }) puts them in place of the language's own name for the base word (its
	-- translation, Lang), in every case. No English articles there.
	local lc = Lang.code()
	if era ~= nil and lc ~= "en" then
		for _, w in era.words do
			local names = w[lc]
			if type(names) ~= "table" then
				continue
			end
			local forms = { { Lang.tr(w[1]), names[1] }, { Lang.tr(plural(w[1])), names[2] or names[1] } }
			for i, f in forms do
				local x, y = f[1], f[2]
				-- (no translation of the base word: the English rules above have it)
				if x == (if i == 1 then w[1] else plural(w[1])) then
					continue
				end
				local up = if type(Lang.upper) == "function" then Lang.upper else string.upper
				for _, v in { { x, y }, { up(x), up(y) } } do
					if not seen[v[1]] then
						seen[v[1]] = true
						add(pairs_, v[1], v[2], true)
					end
				end
			end
		end
	end
	table.sort(pairs_, function(p, q)
		return #p[1] > #q[1]
	end)
	for _, p in pairs_ do
		local e = esc(p[1])
		table.insert(rules, {
			find = p[1],
			art = if p[3] then nil else "%f[%a]([Aa]n?) " .. e .. "%f[%W]",
			-- (a word's edges in ASCII only: a name in Cyrillic or ending in an accent is matched as it is)
			pat = (if string.find(p[1], "^%w") then "%f[%w]" else "") .. e .. (if string.find(p[1], "%w$") then "%f[%W]" else ""),
			repl = p[2],
			art_new = if p[4] then "" else article_for(p[2]),
		})
	end
end

--- `s` in the active era's words.
function EraText.tr(s: string): string
	local m = memo[s]
	if m ~= nil then
		return m
	end
	local out = s
	-- (2026-11-26: or letters beyond ASCII: an era's names in Russian)
	if #rules > 0 and (string.find(s, "%a%a") or string.find(s, "[\128-\255]")) then
		local tokens: { string } = {}
		for _, r in rules do
			if string.find(out, r.find, 1, true) then
				local repl = r.repl
				local art_new = r.art_new
				if r.art ~= nil then
					out = string.gsub(out, r.art, function(art: string)
						table.insert(tokens, repl)
						if art_new == "" then
							return "\1" .. #tokens .. "\2"
						end
						local a = if string.sub(art, 1, 1) == "A" then (string.upper(string.sub(art_new, 1, 1)) .. string.sub(art_new, 2)) else art_new
						return a .. " \1" .. #tokens .. "\2"
					end)
				end
				out = string.gsub(out, r.pat, function()
					table.insert(tokens, repl)
					return "\1" .. #tokens .. "\2"
				end)
			end
		end
		if #tokens > 0 then
			out = string.gsub(out, "\1(%d+)\2", function(n: string)
				return tokens[tonumber(n) :: number]
			end)
		end
	end
	if memo_n > MEMO_MAX then
		table.clear(memo)
		memo_n = 0
	end
	memo[s] = out
	memo[out] = out
	memo_n += 2
	return out
end

local watched: { [Instance]: boolean } = setmetatable({}, { __mode = "k" }) :: any
--- the text the game last set on an object (before our rewrite), and the text we wrote
local orig: { [Instance]: string } = setmetatable({}, { __mode = "k" }) :: any
local wrote: { [Instance]: string } = setmetatable({}, { __mode = "k" }) :: any

local function fix(obj: any)
	local t = obj.Text
	if type(t) ~= "string" or t == "" or t == wrote[obj] then
		return
	end
	orig[obj] = t
	local n = Lang.terms(EraText.tr(Lang.tr(t)))
	if n ~= t then
		wrote[obj] = n
		obj.Text = n
	end
end

local function watch(obj: Instance)
	if watched[obj] then
		return
	end
	-- (UI/Widgets labels translate their own text, and measure it: "WText")
	if (obj:IsA("TextLabel") or obj:IsA("TextButton")) and obj.Name ~= "WText" then
		watched[obj] = true
		fix(obj)
		obj:GetPropertyChangedSignal("Text"):Connect(function()
			fix(obj)
		end)
	end
end

--- The texts on screen: rewritten from what the game set (a new era, a new language).
local function redo()
	for obj, t in orig do
		if (obj :: any).Parent ~= nil then
			local n = Lang.terms(EraText.tr(Lang.tr(t)))
			wrote[obj] = n
			;(obj :: any).Text = n
		end
	end
end

--- The player's words for a text the game wrote (its language, then the era's names).
function EraText.show(t: string): string
	return Lang.terms(EraText.tr(Lang.tr(t)))
end

function EraText.start()
	build(Era.id())
	-- (UI/Widgets labels: shown in the player's words, measured by them; redrawn when either changes)
	local okw, W = pcall(function()
		return require(script.Parent:WaitForChild("UI"):WaitForChild("Widgets")) :: any
	end)
	local relabel = function() end
	if okw and type(W) == "table" then
		W.translate = EraText.show
		relabel = function()
			W.relabel()
		end
		relabel()
	end
	Era.on_change(function(id: string?)
		build(id)
		redo()
		relabel()
	end)
	Lang.on_change(function()
		-- (2026-11-26: the era's names in the new language too)
		build(Era.id())
		redo()
		relabel()
	end)
	task.spawn(function()
		Lang.apply_default()
	end)
	local pg = Players.LocalPlayer:WaitForChild("PlayerGui")
	for _, d in pg:GetDescendants() do
		watch(d)
	end
	pg.DescendantAdded:Connect(watch)
end

return EraText
