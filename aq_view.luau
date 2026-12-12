--!strict
-- aq_view.luau: widget rendering, hover card, Sources list and ordering; part of the host half, required once by host.luau.
type ClaudeWindow = {
	used_pct: number,
	resets_at_ms: number?,
	resets_at_raw: string?,
}
type ScopedWindow = {
	name: string, -- the server's label, e.g. a model name
	window: ClaudeWindow,
}
type ClaudeSample = {
	ok: boolean,
	expired: boolean,
	five_hour: ClaudeWindow?,
	seven_day: ClaudeWindow?,
	scoped: { ScopedWindow }?,
	observed_ms: number,
	wsl: boolean?, -- the login came from the WSL home (`wsl` in config.json)
	refused: boolean?, -- with `expired`: the server refused the token (HTTP 401/403), not a local check
}
type AgyEntry = {
	pool: string,
	window: string,
	pool_label: string,
	window_label: string,
	used_pct: number?,
	remaining_pct: number?,
	disabled: boolean,
	na: boolean,
	resets_at_ms: number?,
	resets_at_raw: string?,
}
type AgySample = {
	ok: boolean,
	entries: { AgyEntry },
	by_key: { [string]: AgyEntry },
	raw: string,
	observed_ms: number,
	wsl: boolean?, -- the numbers came from `agy` run inside WSL
}
type CreditFields = {
	balance: number?, -- remaining, in `currency`
	total: number?, -- purchased / limit the balance is part of
	currency: string?, -- "USD" (default) or "CNY"; every amount of the sample is in it
	used: number?,
	status: string?, -- key status; anything but "active" is a warning
	limit: number?, -- spending limit, shown as-is
	note: string?, -- short qualifier, e.g. "key limit"
}
type CreditSample = {
	ok: boolean,
	balance: number?,
	total: number?,
	used: number?,
	status: string?,
	limit: number?,
	note: string?,
	currency: string?, -- nil (samples saved before 0.10.0 too) is USD
	observed_ms: number,
}
type CreditEndpoint = {
	url: string,
	parse: (body: any) -> (CreditFields?, string?),
}
type CreditProvider = {
	id: string, -- also the kv key prefix (`<id>_api_key`) and the block row id (`<id>-credit`)
	name: string,
	icon: string,
	logo: string?, -- name in icons/providers/ when it differs from the id
	env: { string }, -- key variable names, tried in order
	endpoints: { CreditEndpoint },
	header: string,
	scheme: string, -- "" sends the bare key
	poll_ms: number,
	widget: string?, -- id of its own widget, registered at load
}
type Window = { label: string, used_pct: number?, resets_at_ms: number?, status: string?, blocking: boolean?, len_ms: number?, side: boolean? }
type SubSample = {
	ok: boolean,
	expired: boolean?, -- the login expired; with `ok`, the windows are the last good ones
	windows: { Window },
	blocked: boolean?, -- the vendor reports that ordinary usage is not allowed right now
	plan: string?,
	wsl: boolean?, -- the login file came from the WSL home (`wsl` in config.json)
	stale: boolean?, -- the last refresh failed; these are the earlier numbers
	observed_ms: number,
}
type SubOutcome = {
	kind: string,
	windows: { Window }?,
	blocked: boolean?,
	plan: string?,
	wsl: boolean?, -- the login file came from the WSL home
	err: string?,
	transient: boolean?,
	soft: boolean?, -- a "none" that may be a passing failure: an error instead when the source has answered before
	remember: string?, -- Copilot: the hosts.yml signature to remember with a "none" (see copilot_gh_token)
}
type SubProvider = {
	id: string, -- pin id (`pin-sub-<id>`), history id, widget id, block card key
	name: string,
	logo: string, -- icons/providers/<logo>.svg, drawn by styles.css for the `logo-<logo>` tone word
	icon: string, -- Tern icon for the bar, widget and block card
	env: { string }?, -- API key variables (found like the credit keys); otherwise `detect` decides
	detect: (() -> boolean)?,
	fetch: (key: string?, done: (SubOutcome) -> ()) -> (),
	parse: (body: any) -> SubOutcome, -- the vendor's answer (decoded JSON) to an outcome
	login_hint: string,
	stale_ok: boolean?, -- keep showing the last good numbers while the login is expired
}
return function(env: any)
local clamp, credit_state, cut_bytes, decode_json_safe, detected, format_countdown, gate, kv_get, kv_set, latest, now_epoch_ms, PLATFORM = env.clamp, env.credit_state, env.cut_bytes, env.decode_json_safe, env.detected, env.format_countdown, env.gate, env.kv_get, env.kv_set, env.latest, env.now_epoch_ms, env.PLATFORM
local polls, refresh_ui, round, rt, sub_by_id, SUB_PROVIDERS, sub_state, sub_visible, subs_cfg, widget_tone_for_pct, WSL_PENDING_ID = env.polls, env.refresh_ui, env.round, env.rt, env.sub_by_id, env.SUB_PROVIDERS, env.sub_state, env.sub_visible, env.subs_cfg, env.widget_tone_for_pct, env.WSL_PENDING_ID
-- === Rendering (pure formatters, <= 4 ms) ===

local function shown_pct(used_pct: number): number
	local used_r = round(used_pct)
	if rt.display_mode == "left" then
		return 100 - used_r
	end
	return used_r
end

local function format_pct_text(used_pct: number): string
	local pct = shown_pct(used_pct)
	if rt.display_mode == "left" then
		return string.format("%d%% left", pct)
	end
	return string.format("%d%% used", pct)
end

-- The widget bar's shorter form; the card and block spell out "used".
local function bar_pct_text(used_pct: number): string
	return string.format("%d%%", shown_pct(used_pct))
end

local WINDOW_MS: { [string]: number } = { ["5h"] = 5 * 3600 * 1000, ["7d"] = 7 * 86400 * 1000 }

-- `blocking`: once exhausted it stops the whole source (Claude), unlike one spent pool among several (agy).
-- `side`: shown as a row but never the headline while another window exists (Synthetic's Search 1h).

local function claude_windows(c: ClaudeSample): { Window }
	local out: { Window } = {}
	if c.five_hour then
		table.insert(out, { label = "5h", used_pct = c.five_hour.used_pct, resets_at_ms = c.five_hour.resets_at_ms, blocking = true, len_ms = WINDOW_MS["5h"] })
	end
	if c.seven_day then
		table.insert(out, { label = "7d", used_pct = c.seven_day.used_pct, resets_at_ms = c.seven_day.resets_at_ms, blocking = true, len_ms = WINDOW_MS["7d"] })
	end
	-- A spent model limit leaves the other models usable, so these never block.
	for _, m in ipairs(c.scoped or {}) do
		table.insert(out, { label = m.name .. " 7d", used_pct = m.window.used_pct, resets_at_ms = m.window.resets_at_ms, len_ms = WINDOW_MS["7d"] })
	end
	return out
end

local function agy_windows(a: AgySample): { Window }
	local out: { Window } = {}
	for _, e in ipairs(a.entries) do
		local status = if e.disabled then "disabled" elseif e.na or e.used_pct == nil then "n/a" else nil
		table.insert(out, {
			label = e.pool_label .. " " .. e.window_label,
			used_pct = if status then nil else e.used_pct,
			resets_at_ms = e.resets_at_ms,
			status = status,
			len_ms = WINDOW_MS[e.window],
		})
	end
	return out
end

-- The window that binds first: an exhausted blocking one (the latest to reset), else the fullest one
-- that still has room, else an exhausted pool.
local function binding_window(windows: { Window }): Window?
	local blocked: Window? = nil
	local open: Window? = nil
	local spent: Window? = nil
	local side: Window? = nil
	for _, w in ipairs(windows) do
		local pct = w.used_pct
		if pct ~= nil and w.side then
			side = side or w
		elseif pct ~= nil then
			if pct >= 99.9 then
				if w.blocking then
					if blocked == nil or (w.resets_at_ms or 0) > (blocked.resets_at_ms or 0) then
						blocked = w
					end
				else
					spent = spent or w
				end
			elseif open == nil or pct > (open.used_pct :: number) then
				open = w
			end
		end
	end
	return blocked or open or spent or side
end

-- e.g. "81% 7d 3d5h", as Tern's own usage widget reads.
local function window_summary(w: Window, now_ms: number, source: string?): string
	local label = if source then source .. " " .. w.label else w.label
	local text = bar_pct_text(w.used_pct :: number) .. " " .. label
	local cd = format_countdown(w.resets_at_ms, now_ms)
	if cd then
		text ..= " · " .. cd
	end
	return text
end

-- Where the clock stands in a window, in the same direction as the shown percentage.
local function pace_pct(w: Window, now_ms: number): number?
	if w.resets_at_ms == nil or w.len_ms == nil then
		return nil
	end
	local elapsed = clamp(100 - (w.resets_at_ms - now_ms) / w.len_ms * 100, 0, 100)
	return round(if rt.display_mode == "left" then 100 - elapsed else elapsed)
end

-- A card row has no gauge field, so the row's tone carries the numbers and styles.css draws them:
-- "aq p<fill> [t<tick>] [warn|error]".
local function gauge_tone(used_pct: number, tick: number?): string
	local tone = "aq p" .. tostring(clamp(shown_pct(used_pct), 0, 100))
	if tick then
		tone ..= " t" .. tostring(tick)
	end
	local level = widget_tone_for_pct(used_pct)
	if level then
		tone ..= " " .. level
	end
	return tone
end

-- Rows have no icon field either: a "logo-<id>" tone word lets styles.css draw the provider's logo.
local function head_row(name: string, logo: string?): WidgetCardRow
	return { label = name, text = " ", tone = if logo then "head logo-" .. logo else "head" }
end

-- `tag` marks where the numbers came from ("WSL"), after the name.
local function window_rows(source: string, windows: { Window }, now_ms: number, logo: string?, tag: string?): { WidgetCardRow }
	local rows: { WidgetCardRow } = { head_row(if tag then source .. " · " .. tag else source, logo or string.lower(source)) }
	for _, w in ipairs(windows) do
		if w.status then
			table.insert(rows, { label = w.label, text = w.status, tone = "muted" })
		else
			local cd = format_countdown(w.resets_at_ms, now_ms)
			table.insert(rows, {
				label = w.label .. " · " .. format_pct_text(w.used_pct :: number),
				text = if cd then "Resets in " .. cd else " ",
				tone = gauge_tone(w.used_pct :: number, pace_pct(w, now_ms)),
			})
		end
	end
	return rows
end

-- `problem`: a failure that needs the user (sources.claude_problem with a hint) or a rate limit (its retry time),
-- noted under earlier numbers in `tone`. A rate limit is noted under "Login expired" too.
local function claude_rows(c: ClaudeSample, now_ms: number, problem: string?, tone: string?): { WidgetCardRow }
	local retry: WidgetCardRow? = if c.expired and problem and tone == "muted" then { label = problem, text = " ", tone = "muted" } else nil
	if not c.ok then
		local rows: { WidgetCardRow } = { { label = "Claude", text = if c.expired then "Login expired" else "Unavailable", tone = "warn logo-claude" } }
		if retry then
			table.insert(rows, retry)
		end
		return rows
	end
	local rows = window_rows("Claude", claude_windows(c), now_ms, nil, if c.wsl then "WSL" else nil)
	if c.expired then
		table.insert(rows, { label = "Login expired", text = "showing earlier numbers", tone = "warn" })
		if retry then
			table.insert(rows, retry)
		end
	elseif problem then
		table.insert(rows, { label = problem, text = "showing earlier numbers", tone = tone or "warn" })
	end
	return rows
end

local function agy_rows(a: AgySample, now_ms: number): { WidgetCardRow }
	return window_rows("Antigravity", agy_windows(a), now_ms, nil, if a.wsl then "WSL" else nil)
end

-- "Login expired" for a CLI login, "Key rejected" for an API key.
local function sub_expired_text(p: SubProvider): string
	return if p.env then "Key rejected" else "Login expired"
end

local function sub_rows(p: SubProvider, s: SubSample, now_ms: number): { WidgetCardRow }
	local logo = "logo-" .. p.logo
	if not s.ok then
		return { { label = p.name, text = if s.expired then sub_expired_text(p) else "Unavailable", tone = "warn " .. logo } }
	end
	local rows = window_rows(p.name, s.windows, now_ms, p.logo, if s.wsl then "WSL" else nil)
	-- A note row under the windows: the title row's right side holds the bar's pin mark.
	if s.blocked then
		table.insert(rows, { label = "Usage limit reached", text = " ", tone = "error" })
	elseif s.expired then
		table.insert(rows, { label = sub_expired_text(p), text = "showing earlier numbers", tone = "warn" })
	elseif s.stale then
		table.insert(rows, { label = "Refresh failed", text = "showing earlier numbers", tone = "warn" })
	end
	return rows
end

-- An amount in a sample's currency: "$" for USD (also nil or unknown: samples saved before 0.10.0 have none), "¥"
-- for CNY. The minus sign goes before the symbol; amounts that round to zero print without one (never "$-0.00").
local function format_money(n: number, currency: string?): string
	local sign = if currency == "CNY" then "¥" else "$"
	if math.abs(n) < 0.005 then
		return sign .. "0.00"
	end
	return (if n < 0 then "-" .. sign else sign) .. string.format("%.2f", math.abs(n))
end

-- A sample worth showing: ok with a balance or (balance-less) usage.
local function credit_usable(s: CreditSample): boolean
	return s.ok and (s.balance ~= nil or s.used ~= nil)
end

local function credit_healthy(s: CreditSample): boolean
	return credit_usable(s) and (s.status == nil or s.status == "active") and (s.balance == nil or s.balance > 0)
end

local function credit_amount(s: CreditSample): string
	if s.balance ~= nil then
		return format_money(s.balance, s.currency) .. " left"
	end
	return format_money(s.used or 0, s.currency) .. " used"
end

-- The qualifiers after the amount: total, a key that is not active, spending limit, note.
local function credit_details(s: CreditSample): { string }
	local out: { string } = {}
	if s.balance ~= nil and s.total ~= nil then
		table.insert(out, "of " .. format_money(s.total, s.currency))
	end
	if s.status ~= nil and s.status ~= "active" then
		table.insert(out, "key " .. s.status)
	end
	if s.limit ~= nil then
		table.insert(out, "limit " .. tostring(s.limit))
	end
	if s.note ~= nil then
		table.insert(out, s.note)
	end
	return out
end

-- The amount and what follows it, worded the same for every provider in the cards and the block:
-- "$X left", or "$X of $Y left" when the provider reports a total.
local function credit_figures(s: CreditSample): (string, { string })
	local details = credit_details(s)
	if s.balance ~= nil and s.total ~= nil then
		table.remove(details, 1) -- the "of $Y" detail, folded into the amount
		return format_money(s.balance, s.currency) .. " of " .. format_money(s.total, s.currency) .. " left", details
	end
	return credit_amount(s), details
end

local function credit_rows(p: CreditProvider, s: CreditSample): { WidgetCardRow }
	if not credit_usable(s) then
		return { { label = p.name, text = "Credit unavailable", tone = "warn credit logo-" .. (p.logo or p.id) } }
	end
	local tone: string? = if credit_healthy(s) then nil else "warn"
	if s.balance ~= nil and s.total ~= nil and s.total > 0 then
		tone = gauge_tone(clamp(100 - s.balance / s.total * 100, 0, 100), nil)
		-- An inactive key stays flagged even when plenty of credit is left.
		if not credit_healthy(s) and not string.find(tone :: string, " warn", 1, true) and not string.find(tone :: string, " error", 1, true) then
			tone = (tone :: string) .. " warn"
		end
	end
	-- Only a provider that reports a total gets a gauge.
	local amount, parts = credit_figures(s)
	table.insert(parts, 1, amount)
	local logo = "logo-" .. (p.logo or p.id)
	local words = if tone then tone .. " credit " .. logo else "credit " .. logo
	return { { label = p.name, text = table.concat(parts, " · "), tone = words } }
end

local function any_sub_visible(): boolean
	for id in pairs(sub_state) do
		if sub_visible(id) then
			return true
		end
	end
	return false
end

local function any_detected(): boolean
	return detected.claude or detected.agy or next(credit_state) ~= nil or any_sub_visible()
end

local function credit_sample(id: string): CreditSample?
	local st = credit_state[id]
	return if st then st.sample else nil
end

-- The Used | Left switch and refresh; styles.css moves this row into the card's header. It goes second:
-- an older copy of this plugin on an attached host styles the buttons of a card's first row as a switch,
-- and Tern installs that host's sheet in this window too.
local function tools_row(): WidgetCardRow
	return {
		id = "tools",
		text = " ",
		tone = "tools mode-" .. rt.display_mode,
		actions = {
			{ id = "used", label = "Used" },
			{ id = "left", label = "Left" },
			{ id = "refresh", label = "Refresh" },
		},
	}
end

-- Samples behind the `graph` widget style: one point per new poll, kept across reloads.
local HISTORY_KV_KEY = "history"
local HISTORY_MAX = 120

type History = { at: number, values: { number } }

local function load_history(): { [string]: History }
	local raw = kv_get(HISTORY_KV_KEY)
	if type(raw) == "string" then
		local decoded = decode_json_safe(raw)
		if type(decoded) == "table" then
			return decoded :: any
		end
	end
	return {}
end

local history: { [string]: History } = load_history()

local function save_history()
	pcall(function()
		tern.kv.set(HISTORY_KV_KEY, tern.json.encode(history))
	end)
end

local function record(id: string, windows: { Window }, observed_ms: number): boolean
	local top = binding_window(windows)
	if not top then
		return false
	end
	local h = history[id] or { at = 0, values = {} }
	if observed_ms <= h.at then
		return false
	end
	h.at = observed_ms
	table.insert(h.values, clamp((top.used_pct :: number) / 100, 0, 1))
	while #h.values > HISTORY_MAX do
		table.remove(h.values, 1)
	end
	history[id] = h
	return true
end

local function record_history()
	local all: { Window } = {}
	local newest = 0
	local changed = false
	local c = latest.claude
	if c and c.ok then
		local windows = claude_windows(c)
		changed = record("claude", windows, c.observed_ms) or changed
		for _, w in ipairs(windows) do
			table.insert(all, w)
		end
		newest = math.max(newest, c.observed_ms)
	end
	local a = latest.agy
	if a then
		local windows = agy_windows(a)
		changed = record("agy", windows, a.observed_ms) or changed
		for _, w in ipairs(windows) do
			table.insert(all, w)
		end
		newest = math.max(newest, a.observed_ms)
	end
	for _, p in ipairs(SUB_PROVIDERS) do
		local st = sub_state[p.id]
		local smp = if st and not st.hidden then st.sample else nil
		if smp and smp.ok and not smp.expired then
			changed = record(p.id, smp.windows, smp.observed_ms) or changed
			for _, w in ipairs(smp.windows) do
				table.insert(all, w)
			end
			newest = math.max(newest, smp.observed_ms)
		end
	end
	if newest > 0 then
		changed = record("agents", all, newest) or changed
	end
	if changed then
		save_history()
	end
end

local function series(id: string): { number }?
	local h = history[id]
	if not h or rt.display_mode ~= "left" then
		return if h then h.values else nil
	end
	local out: { number } = {}
	for i, v in ipairs(h.values) do
		out[i] = 1 - v
	end
	return out
end

-- Tern keeps a card's first 32 rows; past that, say how many were cut.
local MAX_CARD_ROWS = 32

local function add_tools(rows: { WidgetCardRow })
	table.insert(rows, math.min(2, #rows + 1), tools_row())
	if #rows > MAX_CARD_ROWS then
		local keep = MAX_CARD_ROWS - 1 -- room for the note
		local cut = #rows - keep
		while #rows > keep do
			table.remove(rows)
		end
		table.insert(rows, { label = string.format("+%d more", cut), text = "see the Agent quota block", tone = "muted" })
	end
end

-- The user's order of the two groups, per machine: kv `order` = { sub = { ids }, api = { ids } }. A group with no
-- saved list keeps the built-in order (Claude, agy, the registry; the built-in credit providers, then config.json's).
-- The hover card moves a provider up or down past its visible neighbour (`up`, `down` on the `pin-sub-<id>` /
-- `api:<id>` rows); the block drags its cards (`order-sub`, `order-api`). Both save the whole group as known at
-- that moment, hidden ids included: a source without numbers, or one disconnected and connected again, keeps its
-- saved place. An id the plugin did not know when the list was saved (a provider added to config.json later, or a
-- source new in a later plugin version) goes after the saved ones, in the built-in order; a saved id that is not
-- known here is skipped.
local order: {
	KV: string,
	shown: { [string]: { string } },
	merge: (defaults: { string }, saved: any) -> { string },
	move: (list: { string }, visible: { string }, id: string, step: number) -> { string }?,
	move_to: (list: { string }, visible: { string }, id: string, index: number) -> { string }?,
	arrange: (items: { any }, id_of: (any) -> string, list: { string }) -> { any },
	get: (group: string) -> { string },
	credits: () -> { CreditProvider },
	apply: (group: string, visible: { string }?, id: string, step: number?, index: number?) -> (),
	buttons: (row: WidgetCardRow, name: string, at: number, count: number) -> (),
} = {
	KV = "order",
	-- What the hover card and the block showed last, per group ("card-sub", "block-api", …): the visible ids a move
	-- is counted among.
	shown = {},
	merge = function(_d: { string }, _s: any): { string }
		return {}
	end,
	move = function(_l: { string }, _v: { string }, _id: string, _step: number): { string }?
		return nil
	end,
	move_to = function(_l: { string }, _v: { string }, _id: string, _index: number): { string }?
		return nil
	end,
	arrange = function(items: { any }, _f: (any) -> string, _l: { string }): { any }
		return items
	end,
	get = function(_g: string): { string }
		return {}
	end,
	credits = function(): { CreditProvider }
		return {}
	end,
	apply = function(_g: string, _v: { string }?, _id: string, _step: number?, _index: number?) end,
	buttons = function(_r: WidgetCardRow, _n: string, _at: number, _count: number) end,
}
do
	-- The defaults with the saved ids first (strings known in the defaults, each once), then the rest in default order.
	order.merge = function(defaults: { string }, saved: any): { string }
		local known: { [string]: boolean } = {}
		for _, id in ipairs(defaults) do
			known[id] = true
		end
		local out: { string } = {}
		local used: { [string]: boolean } = {}
		if type(saved) == "table" then
			for _, id in ipairs(saved) do
				if type(id) == "string" and known[id] and not used[id] then
					used[id] = true
					table.insert(out, id)
				end
			end
		end
		for _, id in ipairs(defaults) do
			if not used[id] then
				used[id] = true
				table.insert(out, id)
			end
		end
		return out
	end

	-- Moves `id` from `from` to `to` (positions in `vis`, the visible ids in list order), then puts it next to the
	-- visible neighbour it passed: before it going up, after it going down. Hidden ids keep their places.
	local function place(list: { string }, vis: { string }, id: string, from: number, to: number): { string }?
		if to == from then
			return nil
		end
		local passed = vis[to]
		local out = table.clone(list)
		table.remove(out, table.find(out, id) :: number)
		local at = table.find(out, passed) :: number
		table.insert(out, if to < from then at else at + 1, id)
		return out
	end

	-- The visible ids that are in the list, each once, in list order.
	local function visible_in(list: { string }, visible: { string }): { string }
		local want: { [string]: boolean } = {}
		for _, id in ipairs(visible) do
			want[id] = true
		end
		local vis: { string } = {}
		for _, id in ipairs(list) do
			if want[id] then
				want[id] = false
				table.insert(vis, id)
			end
		end
		return vis
	end

	-- One step up (-1) or down (+1) among the visible ids; nil at an end or for an id that is not visible.
	order.move = function(list: { string }, visible: { string }, id: string, step: number): { string }?
		local vis = visible_in(list, visible)
		local from = table.find(vis, id)
		if not from then
			return nil
		end
		local to = from + (if step < 0 then -1 else 1)
		if to < 1 or to > #vis then
			return nil
		end
		return place(list, vis, id, from, to)
	end

	-- To index `index` (from 0, as a drag reports it) among the visible ids.
	order.move_to = function(list: { string }, visible: { string }, id: string, index: number): { string }?
		local vis = visible_in(list, visible)
		local from = table.find(vis, id)
		if not from or type(index) ~= "number" or index ~= index then
			return nil
		end
		return place(list, vis, id, from, math.clamp(math.floor(index) + 1, 1, #vis))
	end

	-- The items in list order (an item whose id is not in the list keeps its turn after them). Stable.
	order.arrange = function(items: { any }, id_of: (any) -> string, list: { string }): { any }
		local rank: { [string]: number } = {}
		for i, id in ipairs(list) do
			rank[id] = i
		end
		local keyed: { { any } } = {}
		for i, item in ipairs(items) do
			table.insert(keyed, { rank[id_of(item)] or (#list + i), item })
		end
		table.sort(keyed, function(a: { any }, b: { any }): boolean
			return a[1] < b[1]
		end)
		local out: { any } = {}
		for i, k in ipairs(keyed) do
			out[i] = k[2]
		end
		return out
	end

	local function defaults(group: string): { string }
		local ids: { string } = {}
		if group == "sub" then
			ids = { "claude", "agy" }
			for _, p in ipairs(SUB_PROVIDERS) do
				table.insert(ids, p.id)
			end
		else
			for _, p in ipairs(rt.credit_providers) do
				table.insert(ids, p.id)
			end
		end
		return ids
	end

	local function saved(): { [string]: any }
		local v = kv_get(order.KV)
		return if type(v) == "table" then v else {}
	end

	-- Read from kv once per group and kept: the hover card asks several times per draw, and a draw has only a few
	-- milliseconds. Only a move (`order.apply`) writes the key, and it drops the kept lists.
	local kept: { [string]: { string } } = {}

	order.get = function(group: string): { string }
		local was = kept.api
		if group == "api" and was then
			-- The kept list is a permutation of the provider ids it was built from. Another set (a config provider
			-- that arrived after the load warm-up) drops it, so it is rebuilt from the saved order.
			local same = #was == #rt.credit_providers
			for _, p in ipairs(rt.credit_providers) do
				same = same and table.find(was, p.id) ~= nil
			end
			if not same then
				kept.api = nil
			end
		end
		local list = kept[group]
		if not list then
			list = order.merge(defaults(group), saved()[group])
			kept[group] = list
		end
		return table.clone(list)
	end

	-- The credit providers in the user's order.
	order.credits = function(): { CreditProvider }
		return order.arrange(rt.credit_providers, function(p: CreditProvider): string
			return p.id
		end, order.get("api"))
	end

	-- A move up or down (`step`) or to a position (`index`) within the group, among `visible`: what that view showed
	-- last. An id it did not show (a click on a card drawn before a change) changes nothing; with no view drawn yet in
	-- this VM, the whole group counts. Saves the whole group and redraws; the other group's saved list stays as it is.
	order.apply = function(group: string, visible: { string }?, id: string, step: number?, index: number?)
		local list = order.get(group)
		if visible and not table.find(visible, id) then
			return
		end
		local vis = visible or list
		local new = if step then order.move(list, vis, id, step) elseif index then order.move_to(list, vis, id, index) else nil
		if not new then
			return
		end
		local all = saved()
		local value: { [string]: any } = {}
		for _, g in ipairs({ "sub", "api" }) do
			value[g] = if g == group then new elseif type(all[g]) == "table" then all[g] else nil
		end
		kv_set(order.KV, value)
		table.clear(kept)
		refresh_ui()
	end

	-- Move up / Move down before the row's pick button (styles.css finds the pick button as the last one), only when
	-- the group shows two or more; `mv-first` / `mv-last` dim the arrow that has nowhere to go.
	order.buttons = function(row: WidgetCardRow, name: string, at: number, count: number)
		local acts = row.actions
		if count < 2 or not acts then
			return
		end
		-- A button's label is at most 64 characters: a long name is cut, at a character's start.
		local cut = math.min(#name, 50)
		while cut > 0 and cut < #name and string.byte(name, cut + 1) // 64 == 2 do
			cut -= 1
		end
		local short = string.sub(name, 1, cut)
		table.insert(acts, 1, { id = "up", label = "Move " .. short .. " up" })
		table.insert(acts, 2, { id = "down", label = "Move " .. short .. " down" })
		row.tone = (if row.tone then row.tone .. " " else "") .. "mv" .. (if at == 1 then " mv-first" else "") .. (if at == count then " mv-last" else "")
	end
end

-- The bar shows one subscription and one API balance. The user picks each in the card, by clicking a subscription's
-- title row or a provider's credit row.
local PIN_SUB_KEY = "pin_sub"
local PIN_API_KEY = "pin_api"

local function read_pin(key: string, fresh: boolean?): string?
	local v = kv_get(key, fresh)
	return if type(v) == "string" then v else nil
end

local function set_pin(key: string, value: string)
	kv_set(key, value)
	refresh_ui()
end

local function sub_available(id: string): boolean
	if id == "claude" then
		return detected.claude
	elseif id == "agy" then
		return detected.agy
	end
	return sub_visible(id)
end

-- The pinned subscription if it is on this machine, else the first one found in the user's order (by default Claude,
-- agy, then the registry).
local function shown_sub(): string?
	local pinned = read_pin(PIN_SUB_KEY)
	if pinned and sub_available(pinned) then
		return pinned
	end
	-- Picked by itself only once it has shown numbers here.
	local c = latest.claude
	for _, id in ipairs(order.get("sub")) do
		if id == "claude" then
			-- A Keychain failure, no answer, a rate limit or a server error can leave no sample, but the bar says it
			-- (render_agents, with sources.claude_problem's text), as for an expired login.
			local k = rt.last_claude_err or ""
			local problem = c == nil and (string.sub(k, 1, 9) == "keychain_" or k == "net" or k == "http_429" or string.match(k, "^http_5%d%d$") ~= nil)
			if detected.claude and ((c and c.ok) or ((c or problem) and subs_cfg.seen.claude)) then
				return "claude"
			end
		elseif id == "agy" then
			if detected.agy and latest.agy then
				return "agy"
			end
		else
			local st = sub_state[id]
			if sub_visible(id) and st and st.sample and (st.sample.ok or subs_cfg.seen[id]) then
				return id
			end
		end
	end
	return nil
end

local function sub_title_name(id: string): string?
	if id == "claude" then
		return "Claude"
	elseif id == "agy" then
		return "Antigravity"
	end
	local p = sub_by_id[id]
	return if p then p.name else nil
end

-- The pinned provider if it has answered, else the first with money left, else the first that answered (in the
-- user's order).
local function shown_api(): CreditProvider?
	local pinned = read_pin(PIN_API_KEY)
	local funded: CreditProvider? = nil
	local first: CreditProvider? = nil
	for _, p in ipairs(order.credits()) do
		local s = credit_sample(p.id)
		if s then
			if p.id == pinned then
				return p
			end
			first = first or p
			if not funded and credit_usable(s) and (s.balance or 0) >= 0.005 then
				funded = p
			end
		end
	end
	return funded or first
end

-- Makes a card row selectable: styles.css stretches its one button over the whole row.
local function pickable(row: WidgetCardRow, id: string, name: string, picked: boolean): WidgetCardRow
	row.id = id
	row.tone = (if row.tone then row.tone .. " " else "") .. "pick" .. (if picked then " picked" else "")
	-- A button's label is at most 64 characters: "Show " and " in the bar" leave 48 bytes for the name.
	row.actions = { { id = "pin", label = "Show " .. cut_bytes(name, 48) .. " in the bar" } }
	return row
end

-- A subscription section is picked by its title row; the rows under it are plain, with no hover highlight.
local function pickable_section(rows: { WidgetCardRow }, id: string, name: string, picked: boolean)
	if rows[1] then
		pickable(rows[1], id, name, picked)
	end
end

-- One subscription's rows in the card, and what its one-row form shows when the card runs out of rows.
type CardSection = { id: string, name: string, logo: string, rows: { WidgetCardRow }, windows: { Window }, note: string?, note_tone: string?, observed: number?, tag: string? }

-- The one-row form: the binding window's figures beside the logo, still selectable.
local function compact_row(sec: CardSection, now_ms: number): WidgetCardRow
	local top = binding_window(sec.windows)
	if not top then
		return sec.rows[1]
	end
	local cd = format_countdown(top.resets_at_ms, now_ms)
	-- A limit reached, an expired login or a failed refresh replaces the countdown.
	return {
		label = sec.name .. (if sec.tag then " · " .. sec.tag else "") .. " · " .. top.label .. " · " .. format_pct_text(top.used_pct :: number),
		text = sec.note or (if cd then "Resets in " .. cd else " "),
		tone = gauge_tone(top.used_pct :: number, pace_pct(top, now_ms)) .. " head logo-" .. sec.logo .. (if sec.note_tone then " " .. sec.note_tone else ""),
	}
end

-- Tern keeps 32 rows: sections other than the one in the bar fold to one row each, last first, until the card
-- fits, so every subscription stays selectable.
local function fit_sections(sections: { CardSection }, other_rows: number, shown: string?, now_ms: number)
	local total = other_rows + 1 -- the tools row
	for _, sec in ipairs(sections) do
		total += #sec.rows
	end
	for i = #sections, 1, -1 do
		if total <= MAX_CARD_ROWS then
			break
		end
		local sec = sections[i]
		if sec.id ~= shown and #sec.rows > 1 then
			total -= #sec.rows - 1
			sec.rows = { compact_row(sec, now_ms) }
		end
	end
end

-- === Sources: connecting and disconnecting subscriptions and API credit providers ===
-- Before a source is connected only stat checks run (gate.found) and, for API-key sources, whether a key name is set
-- (gate.keyed / gate.keyname). Connect asks to Confirm with a line saying what the source reads, runs and sends; only
-- Confirm (while that Connect is pending, at most 60 s) writes kv `connected`. Disconnect writes kv `disconnected`
-- and forgets the source's numbers, history, pin and "seen" mark. Row ids: `src-head` (Done), `src-sum` (Manage),
-- `src:<id>` (Connect, Disconnect), `ask:<id>` (Confirm, Cancel); `src-wsl`, `src-wsl-ask` (the WSL fallback row).
type SourceInfo = { id: string, name: string, logo: string?, does: string, credit: boolean? }
local sources: {
	list: { SourceInfo },
	PENDING_MS: number,
	info: (id: string) -> SourceInfo?,
	count: () -> number,
	status: (id: string) -> (string, string?),
	rows: (connected: number) -> { WidgetCardRow },
	summary: (connected: number) -> WidgetCardRow,
	missing: () -> ({ WidgetCardRow }, { WidgetCardRow }),
	act: (row: string, act: string) -> boolean,
	block: (connected: number) -> Node,
	claude_problem: () -> (string?, string?, string?),
	api_logo: (p: CreditProvider?) -> boolean,
} = {
	list = {
		{ id = "claude", name = "Claude", logo = "claude", does = "Reads Claude Code's login (~/.claude/.credentials.json, else the login saved in macOS (Keychain)) and sends its token to api.anthropic.com every 5 min." },
		{ id = "agy", name = "Antigravity", logo = "antigravity", does = "Runs `agy --print /usage` every 5 min and reads what it prints (in WSL through wsl.exe when Windows has no agy). The plugin sends nothing itself." },
		{ id = "codex", name = "Codex", logo = "openai-codex", does = "Runs `codex app-server` every 5 min to read your rate limits; the CLI may renew its login and writes under ~/.codex (in WSL through wsl.exe when Windows has no login)." },
		{ id = "copilot", name = "Copilot", logo = "github-copilot", does = "Reads the Copilot editor login or `gh auth token` and sends it to api.github.com as VS Code Copilot Chat every 5 min." },
		{ id = "gemini", name = "Gemini", logo = "gemini", does = "Reads ~/.gemini/oauth_creds.json and sends its token to cloudcode-pa.googleapis.com as Gemini CLI every 5 min." },
		{ id = "kimi", name = "Kimi Code", logo = "kimi-code", does = "Sends your Kimi API key (environment, shell files, key_files, key_command or kv) to api.kimi.com every 5 min." },
		{ id = "zai", name = "Z.ai", logo = "zai", does = "Sends your Z.ai API key (environment, shell files, key_files, key_command or kv) to api.z.ai every 5 min." },
		{ id = "minimax", name = "MiniMax", logo = "minimax-code", does = "Sends your MiniMax API key (environment, shell files, key_files, key_command or kv) to api.minimax.io every 5 min." },
		{ id = "ollama", name = "Ollama Cloud", logo = "ollama", does = "Sends your Ollama API key (environment, shell files, key_files, key_command or kv) to ollama.com every 5 min." },
		{ id = "synthetic", name = "Synthetic", logo = "synthetic", does = "Sends your Synthetic API key (environment, shell files, key_files, key_command or kv) to api.synthetic.new every 5 min." },
		{ id = "opencode-go", name = "OpenCode Go", logo = "opencode", does = "Sends your OpenCode Go API key (environment, shell files, key_files, key_command or kv) to opencode.ai every 5 min." },
	},
	PENDING_MS = 60 * 1000,
	info = function(_id: string): SourceInfo?
		return nil
	end,
	count = function(): number
		return 0
	end,
	status = function(_id: string): (string, string?)
		return "", nil
	end,
	rows = function(_n: number): { WidgetCardRow }
		return {}
	end,
	summary = function(_n: number): WidgetCardRow
		return { text = " " }
	end,
	missing = function(): ({ WidgetCardRow }, { WidgetCardRow })
		return {}, {}
	end,
	act = function(_row: string, _act: string): boolean
		return false
	end,
	block = function(_n: number): Node
		return tern.ui.node("col", {}, {})
	end,
	-- Claude's last failed ask, worded for the card, block, bar widget and Sources list: (text, tone, hint). A hint
	-- (what to do) marks a failure that needs the user, shown also over earlier numbers; the others retry by
	-- themselves. nil for no failure, an expired login (its sample says so) and failures without their own text.
	claude_problem = function(): (string?, string?, string?)
		local k = rt.last_claude_err
		if k == "keychain_denied" then
			return "Mac blocked the Claude login", "warn", "Click Allow when your Mac asks, then refresh."
		elseif k == "keychain_timeout" then
			return "Mac's prompt went unanswered", "warn", "Click Allow within 10 s, then refresh."
		elseif k == "keychain_bad" or k == "keychain_run" or k == "keychain_error" then
			return "Couldn't read the Claude login", "warn", "Refresh to try again."
		elseif k == "http_429" then
			-- Refresh waits too (refresh_now), so say when the next ask goes out (muted: also shown over earlier numbers).
			local wait = polls.wait("claude")
			if wait > 0 then
				local now_ms = now_epoch_ms()
				return "Rate limited, retrying in " .. tostring(format_countdown(now_ms + wait + 59999, now_ms)), "muted", nil
			end
			return "Rate limited, retrying…", "muted", nil
		elseif k == "net" then
			return "Can't reach Anthropic, retrying later…", "warn", nil
		elseif k and string.match(k, "^http_5%d%d$") then
			return "Anthropic server error (HTTP " .. string.sub(k, 6) .. "), retrying later…", "warn", nil
		end
		return nil, nil, nil
	end,
	api_logo = function(_p: CreditProvider?): boolean
		return false
	end,
}
do
	-- Whether window.luau draws API provider `p`'s logo in the bar (the files it looks for; relative to the plugin's
	-- directory: a linked plugin's `tern.plugin.dir` may be a verbatim UNC path, see window.luau). Each file is asked
	-- once per load, as window.luau does (README: reload after adding a logo): on a linked plugin under
	-- \\wsl.localhost one tern.fs.exists takes milliseconds, and the widget draw that asks has 4 ms.
	local logo_files: { [string]: boolean } = {}
	local function logo_file(rel: string): boolean
		local known = logo_files[rel]
		if known == nil then
			local ok_fs, there = pcall(tern.fs.exists, "icons/" .. rel)
			if not ok_fs then
				return false
			end
			known = there == true
			logo_files[rel] = known
		end
		return known
	end
	sources.api_logo = function(p: CreditProvider?): boolean
		if not p then
			return false
		end
		local logo = p.logo or p.id
		local ruled = string.match(logo, "^[%w%-]+$") ~= nil and string.match(logo, "%-dark$") == nil
		return (ruled and logo_file("providers/" .. logo .. ".svg")) or (logo == "openrouter" and logo_file("openrouter.svg")) or (logo == "opengateway" and logo_file("opengateway-light.svg"))
	end

	-- The credit provider behind a lower-case source id (built-in or from config.json).
	local function provider(id: string): CreditProvider?
		for _, p in ipairs(rt.credit_providers) do
			if string.lower(p.id) == id then
				return p
			end
		end
		return nil
	end

	-- A credit provider's line: what is sent, to which host, how often. The variable name, never the value.
	local function credit_info(p: CreditProvider): SourceInfo
		local id = string.lower(p.id)
		local host = string.match(p.endpoints[1].url, "^https?://([^/?#]+)") or "?"
		local name = gate.keyname[id]
		local what = if name == "key_command" then "the key your key_command prints"
			elseif name and string.sub(name, 1, 3) == "kv " then "the key in plugin kv " .. string.sub(name, 4)
			elseif name then "your " .. name
			else "your API key"
		local header = if string.lower(p.header) ~= "authorization" then " in header " .. p.header else ""
		local mins = math.floor(p.poll_ms / 60000)
		return {
			id = id,
			name = p.name,
			logo = p.logo or p.id,
			does = string.format("Sends %s%s to %s every %d min (balance only).", what, header, host, mins),
			credit = true,
		}
	end

	sources.info = function(id: string): SourceInfo?
		for _, info in ipairs(sources.list) do
			if info.id == id then
				return info
			end
		end
		local p = provider(id)
		return if p then credit_info(p) else nil
	end

	-- Connected sources, subscriptions and credit providers.
	sources.count = function(): number
		local n = 0
		for id in pairs(gate.on) do
			if sources.info(id) then
				n += 1
			end
		end
		return n
	end

	-- A connected source's state, worded for the Sources list and the card: (text, tone).
	local function connected_status(id: string): (string, string?)
		if id == "claude" then
			local c = latest.claude
			local problem, problem_tone, hint = sources.claude_problem()
			if c and c.ok then
				if c.expired then
					return "Login expired", "warn"
				elseif problem and hint then
					return problem, "warn"
				end
				return "Connected", "ok"
			elseif c then
				return if c.expired then "Login expired" else "Unavailable", "warn"
			elseif problem then
				return problem, problem_tone
			elseif rt.last_claude_err then
				return "Error: " .. tostring(rt.last_claude_msg), "warn"
			end
			return if detected.claude then "Checking…" else "No Claude Code login found", if detected.claude then "muted" else "warn"
		elseif id == "agy" then
			if not detected.agy then
				return "agy not found", "warn"
			elseif latest.agy then
				return "Connected", "ok"
			elseif rt.last_agy_err then
				return "Error: " .. tostring(rt.last_agy_msg), "warn"
			end
			return "Checking…", "muted"
		end
		local cp = provider(id)
		if cp and not sub_by_id[id] or (cp and subs_cfg.off[id]) then
			local cst = credit_state[cp.id]
			if not cst then
				return "No API key found", "warn"
			elseif cst.sample and credit_usable(cst.sample) then
				return "Connected", "ok"
			elseif cst.sample then
				return "Credit unavailable", "warn"
			end
			return "Checking…", "muted"
		end
		local p = sub_by_id[id]
		local st = sub_state[id]
		if not st then
			return if p and p.env then "No API key found" else "No login found", "warn"
		end
		local smp = st.sample
		if smp and smp.ok then
			if smp.blocked then
				return "Limit reached", "error"
			elseif smp.expired then
				return sub_expired_text(p), "warn"
			end
			return "Connected", "ok"
		elseif st.last_err == "none" then
			return "Login required", "warn"
		elseif smp and smp.expired then
			return sub_expired_text(p), "warn"
		elseif st.last_err then
			return "Error: " .. tostring(st.last_msg), "warn"
		end
		return "Checking…", "muted"
	end

	sources.status = function(id: string): (string, string?)
		local credit = provider(id) ~= nil and (not gate.ids[id] or subs_cfg.off[id] == true)
		if gate.on[id] then
			return connected_status(id)
		elseif gate.off[id] then
			return "Off in config.json", "muted"
		elseif credit and gate.keyname[id] == "key_command" then
			return "Configured (key command)", nil
		elseif credit and gate.keyname[id] then
			return "API key found", nil
		elseif not credit and gate.found[id] then
			return "Detected", nil
		elseif not credit and gate.keyed[id] then
			return "API key found", nil
		end
		return "", nil
	end

	local function new_count(): number
		local _, disconnected = gate.clicks()
		local n = 0
		local function check(id: string)
			if not gate.on[id] and not gate.off[id] and not disconnected[id] then
				local text = sources.status(id)
				if text == "Detected" or text == "API key found" or text == "Configured (key command)" then
					n += 1
				end
			end
		end
		for id in pairs(gate.ids) do
			check(id)
		end
		for _, p in ipairs(rt.credit_providers) do
			check(string.lower(p.id))
		end
		return n
	end

	local function logo_word(info: SourceInfo): string
		return if info.logo then " logo-" .. info.logo else ""
	end

	-- Card rows over 200 characters are dropped by Tern: an error message or a long line is cut instead.
	local function clip(text: string): string
		return if #text > 200 then cut_bytes(text, 197) .. "…" else text
	end

	local function pending_for(id: string): boolean
		local pd = gate.pending
		return pd ~= nil and pd.id == id and now_epoch_ms() < pd.until_ms
	end

	-- The list: a section of subscriptions and one of API credit, one row per source that is connected, detected,
	-- keyed or off in config.json. A source not found here is left out (README lists what each one needs); with
	-- nothing to list, one line says so.
	sources.rows = function(connected: number): { WidgetCardRow }
		local rows: { WidgetCardRow } = {}
		table.insert(rows, {
			id = "src-head",
			label = if connected == 0 then "Connect your sources" else "Sources",
			text = " ",
			tone = "head src-head",
			actions = if connected > 0 then { { id = "done", label = "Done" } } else nil,
		})
		if gate.broken then
			table.insert(rows, { label = "config.json has a problem: every source is off", text = "see Tern's log", tone = "warn src-note" })
			return rows
		end
		local subs: { SourceInfo } = {}
		for _, info in ipairs(sources.list) do
			-- A config provider that took a subscription's id stands in for it (as an API credit provider).
			if not (subs_cfg.off[info.id] and provider(info.id)) then
				table.insert(subs, info)
			end
		end
		local credits: { SourceInfo } = {}
		for _, p in ipairs(rt.credit_providers) do
			table.insert(credits, credit_info(p))
		end
		local listed = 0
		for _, group in ipairs({ { title = "Subscriptions", items = subs }, { title = "API credit", items = credits } }) do
			local head_at = #rows + 1
			local any = false
			for _, info in ipairs(group.items) do
				local text, tone = sources.status(info.id)
				if text ~= "" then
					listed += 1
					any = true
					local button: { id: string, label: string }? = nil
					if gate.on[info.id] then
						button = { id = "disconnect", label = "Disconnect" }
					elseif not gate.off[info.id] and not pending_for(info.id) then
						button = { id = "connect", label = "Connect" }
					end
					table.insert(rows, {
						id = "src:" .. info.id,
						label = clip(info.name),
						text = clip(text),
						tone = "src" .. (if tone then " " .. tone else "") .. logo_word(info),
						actions = if button then { button } else nil,
					})
					if pending_for(info.id) then
						table.insert(rows, {
							id = "ask:" .. info.id,
							label = clip(info.does),
							text = " ",
							tone = "src-ask",
							actions = { { id = "confirm", label = "Confirm" }, { id = "cancel", label = "Cancel" } },
						})
					end
				end
			end
			if any then
				table.insert(rows, head_at, { label = group.title, text = " ", tone = "src-group" })
			end
		end
		if listed == 0 then
			table.insert(rows, 2, { label = "No logins or API keys detected", text = " ", tone = "muted src-note" })
		end
		-- Windows only: one row, On or Off (default off without a `wsl` key in config.json). Not a source: no Disconnect, no
		-- history.
		if PLATFORM.wsl then
			local on = rt.wsl_root ~= nil
			table.insert(rows, { label = "WSL", text = " ", tone = "src-group" })
			table.insert(rows, {
				id = "src-wsl",
				label = "WSL fallback",
				text = if on then "On · " .. clip(rt.wsl_distro or "") elseif rt.wsl_note then clip(rt.wsl_note) else "Off",
				tone = if on then "src ok" elseif rt.wsl_note then "src warn" else "src muted",
				actions = if on then { { id = "disable", label = "Turn off" } } elseif not pending_for(WSL_PENDING_ID) then { { id = "enable", label = "Turn on" } } else nil,
			})
			if pending_for(WSL_PENDING_ID) then
				table.insert(rows, {
					id = "src-wsl-ask",
					label = if rt.wsl_configured ~= nil
						then clip("Reads the login files under \\\\wsl.localhost\\" .. (rt.wsl_cfg_distro or "") .. " and runs agy and codex there with wsl.exe when Windows has none; this may start that distro.")
						else "Tries the usual distro names under \\\\wsl.localhost, may start a WSL distro, and checks whether login files exist there. Once on, agy and codex run there with wsl.exe when Windows has none.",
					text = " ",
					tone = "src-ask",
					actions = { { id = "confirm", label = "Confirm" }, { id = "cancel", label = "Cancel" } },
				})
			end
		end
		return rows
	end

	-- The last row of the usual card.
	sources.summary = function(connected: number): WidgetCardRow
		local fresh = new_count()
		return {
			id = "src-sum",
			label = string.format("Sources · %d connected", connected) .. (if fresh > 0 then string.format(" · %d new", fresh) else ""),
			text = " ",
			tone = "src-sum",
			actions = { { id = "manage", label = "Manage" } },
		}
	end

	-- Connected sources with no numbers to show yet (checking, no subscription, an expired login, an error): one row
	-- each, so a source the user turned on never just stays invisible. Not selectable for the bar. Subscriptions come
	-- first, then API credit providers, whose rows look like the other credit rows; each group in the user's order.
	sources.missing = function(): ({ WidgetCardRow }, { WidgetCardRow })
		local rows: { WidgetCardRow } = {}
		local credits: { WidgetCardRow } = {}
		local function add(info: SourceInfo, shown: boolean)
			if gate.on[info.id] and not shown then
				local text, tone = connected_status(info.id)
				local into, kind = rows, "head "
				if info.credit then
					into, kind = credits, "credit "
				end
				table.insert(into, { label = clip(info.name), text = clip(text), tone = kind .. (tone or "muted") .. logo_word(info) })
			end
		end
		local subs = order.arrange(sources.list, function(info: SourceInfo): string
			return info.id
		end, order.get("sub"))
		for _, info: SourceInfo in ipairs(subs) do
			local id = info.id
			if not (subs_cfg.off[id] and provider(id)) then
				local shown = false
				if id == "claude" then
					shown = detected.claude
				elseif id == "agy" then
					shown = latest.agy ~= nil
				else
					local st = sub_state[id]
					shown = st ~= nil and not st.hidden and st.sample ~= nil
				end
				add(info, shown)
			end
		end
		for _, p in ipairs(order.credits()) do
			local st = credit_state[p.id]
			add(credit_info(p), st ~= nil and st.sample ~= nil)
		end
		return rows, credits
	end
end

local function render_agents(): WidgetView?
	local now_ms = now_epoch_ms()
	local rows: { WidgetCardRow } = {}
	local sub = shown_sub()
	local api = shown_api()
	local sections: { CardSection } = {}

	local c = latest.claude
	local claude_section: { WidgetCardRow } = {}
	local claude_problem, claude_tone, claude_hint = sources.claude_problem()
	if c then
		local noted = if claude_hint or claude_tone == "muted" then claude_problem else nil
		claude_section = claude_rows(c, now_ms, noted, claude_tone)
	elseif detected.claude then
		local text = claude_problem or (if rt.last_claude_err then "Couldn't fetch usage" else "Fetching usage…")
		local tone = claude_tone or (if rt.last_claude_err then "warn" else "muted")
		claude_section = { { label = "Claude", text = text, tone = tone .. " logo-claude" } }
	end
	if #claude_section > 0 then
		table.insert(sections, { id = "claude", name = "Claude", logo = "claude", rows = claude_section, windows = if c and c.ok then claude_windows(c) else {}, observed = if c and c.ok then c.observed_ms else nil, tag = if c and c.ok and c.wsl then "WSL" else nil })
	end

	local a = latest.agy
	if a then
		table.insert(sections, { id = "agy", name = "Antigravity", logo = "antigravity", rows = agy_rows(a, now_ms), windows = agy_windows(a), observed = a.observed_ms, tag = if a.wsl then "WSL" else nil })
	end

	for _, p in ipairs(SUB_PROVIDERS) do
		local st = sub_state[p.id]
		local smp = if st and not st.hidden then st.sample else nil
		if smp then
			local note: string?, note_tone: string? = nil, nil
			if smp.ok and smp.blocked then
				note, note_tone = "Limit reached", "error"
			elseif smp.ok and smp.expired then
				note, note_tone = sub_expired_text(p), "warn"
			elseif smp.ok and smp.stale then
				note, note_tone = "Refresh failed", "warn"
			end
			table.insert(sections, { id = p.id, name = p.name, logo = p.logo, rows = sub_rows(p, smp, now_ms), windows = if smp.ok then smp.windows else {}, note = note, note_tone = note_tone, observed = if smp.ok then smp.observed_ms else nil, tag = if smp.ok and smp.wsl then "WSL" else nil })
		end
	end

	-- Both groups in the user's order; what each shows is what a move up or down is counted among.
	sections = order.arrange(sections, function(sec: CardSection): string
		return sec.id
	end, order.get("sub")) :: { CardSection }
	local sub_ids: { string } = {}
	for i, sec in ipairs(sections) do
		sub_ids[i] = sec.id
	end
	order.shown["card-sub"] = sub_ids
	local credits = order.credits()
	local api_ids: { string } = {}
	for _, p in ipairs(credits) do
		if credit_sample(p.id) then
			table.insert(api_ids, p.id)
		end
	end
	order.shown["card-api"] = api_ids

	local credit_rows_all: { WidgetCardRow } = {}
	for _, p in ipairs(credits) do
		local s = credit_sample(p.id)
		if s then
			if #credit_rows_all == 0 then
				table.insert(credit_rows_all, { label = "API credit", text = " ", tone = "head aq-group aq-split" })
			end
			for i, r in ipairs(credit_rows(p, s)) do
				if s.ok and polls.stale(s.observed_ms, now_ms) then
					r.text = r.text .. " · " .. polls.ago(s.observed_ms, now_ms)
					r.tone = (if r.tone then r.tone .. " " else "") .. "stale"
				end
				table.insert(credit_rows_all, pickable(r, "api:" .. p.id, p.name, api ~= nil and api.id == p.id))
				if i == 1 then
					order.buttons(r, p.name, table.find(api_ids, p.id) :: number, #api_ids)
				end
			end
		end
	end

	-- With nothing connected the card is the Sources list (first run); otherwise the "Subscriptions" group (sections,
	-- then subscriptions still without numbers), the "API credit" group (the same order) and one
	-- "Sources · N connected [Manage]" row.
	local connected = sources.count()
	if gate.managing or connected == 0 then
		rows = sources.rows(connected)
		if connected == 0 then
			for _, r in ipairs(credit_rows_all) do
				table.insert(rows, r)
			end
		end
	else
		local waiting, waiting_credit = sources.missing()
		for _, r in ipairs(waiting_credit) do
			if #credit_rows_all == 0 then
				table.insert(credit_rows_all, { label = "API credit", text = " ", tone = "head aq-group aq-split" })
			end
			table.insert(credit_rows_all, r)
		end
		local titled = #sections > 0 or #waiting > 0
		fit_sections(sections, #credit_rows_all + #waiting + (if titled then 2 else 1), sub, now_ms)
		-- Numbers older than polls.STALE_MS say how old they are, and the section is dimmed.
		for _, sec in ipairs(sections) do
			if sec.observed and polls.stale(sec.observed, now_ms) then
				local age = "stale · " .. polls.ago(sec.observed, now_ms)
				sec.rows[1].text = age
				for _, r in ipairs(sec.rows) do
					r.tone = (if r.tone then r.tone .. " " else "") .. "stale"
				end
			end
		end
		if titled then
			table.insert(rows, { label = "Subscriptions", text = " ", tone = "head aq-group" })
			-- The first row under the title takes no hairline of its own.
			local first = if sections[1] then sections[1].rows[1] else waiting[1]
			first.tone = (if first.tone then first.tone .. " " else "") .. "aq-under"
		end
		for i, sec in ipairs(sections) do
			pickable_section(sec.rows, "pin-sub-" .. sec.id, sec.name, sub == sec.id)
			order.buttons(sec.rows[1], sec.name, i, #sections)
			for _, r in ipairs(sec.rows) do
				table.insert(rows, r)
			end
		end
		for _, r in ipairs(waiting) do
			table.insert(rows, r)
		end
		for _, r in ipairs(credit_rows_all) do
			table.insert(rows, r)
		end
		table.insert(rows, sources.summary(connected))
	end
	add_tools(rows)
	if not any_detected() then
		return { text = "No agents", icon = "gauge", tone = "muted", card = rows }
	end

	local parts: { string } = {}
	local windows: { Window } = {}
	local icon = "gauge"
	local failed = false
	local blocked = false
	if sub == "claude" then
		icon = "app-claude"
		if c and c.ok then
			windows = claude_windows(c)
			-- A Keychain refusal keeps the numbers (the login may still be good) in the warning tone.
			failed = c.expired or claude_hint ~= nil
		elseif c then
			failed = true
			table.insert(parts, if c.expired then "Login expired" else "Unavailable")
		else
			-- Short texts here (the card, block and Sources list word them in full); a blip that retries by itself
			-- (no network, a server error, a rate limit) stays muted, a Keychain failure warns.
			local k = rt.last_claude_err or ""
			local keychain = string.sub(k, 1, 9) == "keychain_"
			local short = if k == "net" then "Offline"
				elseif k == "http_429" then "Rate limited"
				elseif string.match(k, "^http_5%d%d$") then "Server error"
				elseif k == "keychain_denied" then "Mac blocked login"
				elseif k == "keychain_timeout" then "No answer"
				elseif keychain then "Login unreadable"
				else nil
			failed = claude_tone == "warn" and (keychain or short == nil)
			table.insert(parts, short or claude_problem or "…")
		end
	elseif sub == "agy" then
		icon = "provider-google-antigravity"
		if a and a.ok then
			windows = agy_windows(a)
		else
			failed = a ~= nil
			table.insert(parts, if a then "Unavailable" else "…")
		end
	elseif sub then
		local p = sub_by_id[sub]
		local st = sub_state[sub]
		local smp = if st then st.sample else nil
		icon = p.icon
		if smp and smp.ok then
			windows = smp.windows
			failed = smp.expired == true
			blocked = smp.blocked == true
		elseif smp then
			failed = true
			table.insert(parts, if smp.expired then sub_expired_text(p) else "Unavailable")
		else
			table.insert(parts, "…")
		end
	end
	-- Old numbers are dimmed (the card and block say their age; the bar does not); past polls.OLD_MS "stale" in
	-- their place.
	local observed: number? = nil
	if sub == "claude" and c and c.ok then
		observed = c.observed_ms
	elseif sub == "agy" and a then
		observed = a.observed_ms
	elseif sub and sub_state[sub] and sub_state[sub].sample then
		observed = (sub_state[sub].sample :: SubSample).observed_ms
	end
	local dim = false
	if #windows > 0 and polls.old(observed, now_ms) then
		windows = {}
		table.insert(parts, "stale")
		dim = true
	end
	local top = binding_window(windows)
	if top then
		local text = bar_pct_text(top.used_pct :: number)
		dim = dim or polls.stale(observed, now_ms)
		table.insert(parts, text)
	end
	local head = table.concat(parts, " · ")
	if api then
		local s = credit_sample(api.id) :: CreditSample
		if credit_usable(s) and polls.old(s.observed_ms, now_ms) then
			table.insert(parts, "stale")
			dim = true
		elseif credit_usable(s) then
			local text = if s.balance ~= nil then format_money(s.balance, s.currency) else credit_amount(s)
			dim = dim or polls.stale(s.observed_ms, now_ms)
			table.insert(parts, text)
			failed = failed or not credit_healthy(s)
		else
			table.insert(parts, "Unavailable")
			failed = true
		end
	end

	local used = if top then top.used_pct else nil
	local tone = widget_tone_for_pct(used)
	if blocked then
		tone = "error"
	elseif not tone and failed then
		tone = "warn"
	elseif not tone and dim then
		tone = "aq-old" -- not "muted" (also "No agents"): styles.css fades this one
	end
	-- window.luau reads the title: the widget has no attribute for its icon, and no second icon for the balance.
	local named: { string } = {}
	local title_name = if sub then sub_title_name(sub) else nil
	if title_name then
		table.insert(named, title_name)
	end
	if api then
		local logo = api.logo or api.id
		-- With the logo file here, an em space before the API figure holds the logo, and the title names the text
		-- before it (`‹42%›`): the window's sheet sets that text, unseen, before the logo to place it. Only a fixed
		-- set of texts has a rule (window.luau); others keep the logo after the figures.
		local n = tonumber(string.match(head, "^(%d+)%%$"))
		local fixed = head == "" or (n ~= nil and n <= 100) or head == "…" or head == "stale" or head == "Unavailable" or head == "Login expired" or head == "Key rejected"
		-- The API branch above added exactly one part, the last.
		if fixed and sources.api_logo(api) then
			parts[#parts] = "\u{2003}\u{2002}" .. parts[#parts]
			table.insert(named, "‹" .. head .. "› API:" .. logo)
		else
			table.insert(named, "API:" .. logo)
		end
	end
	return {
		text = if #parts > 0 then table.concat(parts, " · ") else "Unavailable",
		icon = icon,
		title = if #named > 0 then "Agent quota · " .. table.concat(named, " · ") else nil,
		tone = tone,
		value = if used ~= nil then clamp(shown_pct(used) / 100, 0, 1) else nil,
		series = if sub then series(sub) else nil,
		card = rows,
	}
end

local function quota_view(id: string, icon: string, windows: { Window }, rows: { WidgetCardRow }): WidgetView
	local now_ms = now_epoch_ms()
	add_tools(rows)
	local top = binding_window(windows)
	local used = if top then top.used_pct else nil
	return {
		text = if top then window_summary(top, now_ms) else "n/a",
		icon = icon,
		tone = widget_tone_for_pct(used),
		value = if used ~= nil then clamp(shown_pct(used) / 100, 0, 1) else nil,
		series = series(id),
		card = rows,
	}
end

local function render_claude(): WidgetView?
	if not detected.claude then
		return { text = if gate.on.claude then "Not detected" else "Not connected", icon = "provider-anthropic", tone = "muted" }
	end
	local c = latest.claude
	local problem, problem_tone, hint = sources.claude_problem()
	-- Detected, but no answer yet (the first ask failed, or is still on its way).
	if not c then
		return { text = problem or "No usage yet", icon = "provider-anthropic", tone = problem_tone or "muted" }
	end
	local now_ms = now_epoch_ms()
	if not c.ok then
		local rows = claude_rows(c, now_ms, problem, problem_tone)
		add_tools(rows)
		return {
			text = if c.expired then "Login expired" else "Unavailable",
			icon = "provider-anthropic",
			tone = "warn",
			card = rows,
		}
	end
	local noted = if hint or problem_tone == "muted" then problem else nil
	local view = quota_view("claude", "provider-anthropic", claude_windows(c), claude_rows(c, now_ms, noted, problem_tone))
	if (c.expired or hint ~= nil) and not view.tone then
		view.tone = "warn"
	end
	return view
end

local function render_agy(): WidgetView?
	if not detected.agy then
		return { text = if gate.on.agy then "Not detected" else "Not connected", icon = "provider-google-antigravity", tone = "muted" }
	end
	local a = latest.agy
	if not a then
		return { text = "No usage yet", icon = "provider-google-antigravity", tone = "muted" }
	end
	return quota_view("agy", "provider-google-antigravity", agy_windows(a), agy_rows(a, now_epoch_ms()))
end

local function render_sub(p: SubProvider): WidgetView?
	local st = sub_state[p.id]
	if not st or st.hidden then
		return { text = if not gate.on[p.id] then "Not connected" elseif st then "No usage yet" else "Not detected", icon = p.icon, tone = "muted" }
	end
	local smp = st.sample
	if not smp then
		return nil
	end
	local now_ms = now_epoch_ms()
	if not smp.ok then
		local rows = sub_rows(p, smp, now_ms)
		add_tools(rows)
		return { text = if smp.expired then sub_expired_text(p) else "Unavailable", icon = p.icon, tone = "warn", card = rows }
	end
	local view = quota_view(p.id, p.icon, smp.windows, sub_rows(p, smp, now_ms))
	if smp.blocked then
		view.tone = "error"
	elseif smp.expired and not view.tone then
		view.tone = "warn"
	end
	return view
end

local function render_credit(p: CreditProvider): WidgetView?
	local st = credit_state[p.id]
	if not st then
		return { text = if gate.on[string.lower(p.id)] then "Not detected" else "Not connected", icon = p.icon, tone = "muted" }
	end
	local s = st.sample
	if not s then
		return nil
	end
	local card = credit_rows(p, s)
	add_tools(card)
	if not credit_usable(s) then
		return { text = "Unavailable", icon = p.icon, tone = "warn", card = card }
	end
	return {
		text = credit_amount(s),
		icon = p.icon,
		tone = if credit_healthy(s) then nil else "warn",
		card = card,
	}
end

env.on_samples = record_history

env.agy_windows, env.any_detected, env.claude_windows, env.credit_figures, env.credit_healthy, env.credit_usable, env.format_pct_text, env.history, env.order, env.pace_pct, env.PIN_API_KEY, env.PIN_SUB_KEY = agy_windows, any_detected, claude_windows, credit_figures, credit_healthy, credit_usable, format_pct_text, history, order, pace_pct, PIN_API_KEY, PIN_SUB_KEY
env.read_pin, env.render_agents, env.render_agy, env.render_claude, env.render_credit, env.render_sub, env.save_history, env.set_pin, env.shown_api, env.shown_pct, env.shown_sub, env.sources = read_pin, render_agents, render_agy, render_claude, render_credit, render_sub, save_history, set_pin, shown_api, shown_pct, shown_sub, sources
env.sub_expired_text = sub_expired_text
end
