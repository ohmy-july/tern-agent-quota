--!strict
-- aq_block.luau: Agent quota block rendering and handlers; part of the host half, required once by host.luau.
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
type CreditState = {
	key: string,
	sample: CreditSample?,
	timer: TimerHandle?,
	in_flight: boolean,
	delay_ms: number,
	endpoint: number,
	last_err: string?,
}
type QuotaBlockState = {}
type Window = { label: string, used_pct: number?, resets_at_ms: number?, status: string?, blocking: boolean?, len_ms: number?, side: boolean? }
return function(env: any)
local agy_windows, clamp, claude_windows, credit_figures, credit_healthy, credit_state, credit_usable, detected, format_countdown, format_pct_text, latest, now_epoch_ms = env.agy_windows, env.clamp, env.claude_windows, env.credit_figures, env.credit_healthy, env.credit_state, env.credit_usable, env.detected, env.format_countdown, env.format_pct_text, env.latest, env.now_epoch_ms
local order, pace_pct, polls, refresh_now, rt, shown_pct, sources, sub_expired_text, SUB_PROVIDERS, sub_state, toggle_display, widget_tone_for_pct = env.order, env.pace_pct, env.polls, env.refresh_now, env.rt, env.shown_pct, env.sources, env.sub_expired_text, env.SUB_PROVIDERS, env.sub_state, env.toggle_display, env.widget_tone_for_pct
do -- === Quota Block ===
-- Built from Tern's own kinds only (no stylesheet), laid out like its usage cards.

local function keyed(node: any, key: string): any
	local p = node.p or {}
	p.key = key
	node.p = p
	return node
end

local function level_tone(used_pct: number): string?
	local tone = widget_tone_for_pct(used_pct)
	return if tone == "warn" then "warning" else tone
end

-- One window: its name and percentage (left) and the reset (right) above a full-width meter.
local function window_node(w: Window, now_ms: number, key: string): Node
	local ui = tern.ui
	local used = w.used_pct
	local title = ui.node("text", { key = "name", spans = { ui.span(w.label, "strong") } })
	if used == nil then
		return ui.node("row", { key = key, gap = "sm", align = "baseline" }, {
			title,
			ui.node("row", { key = "space", grow = 1 }),
			ui.node("text", { key = "status", spans = { ui.span(w.status or "n/a", "muted") } }),
		})
	end
	local level = level_tone(used)
	local tick = pace_pct(w, now_ms)
	local cd = format_countdown(w.resets_at_ms, now_ms)
	return ui.node("col", { key = key, gap = "xs" }, {
		ui.node("row", { key = "top", gap = "xs", align = "baseline" }, {
			title,
			ui.node("text", { key = "pct", spans = { ui.span("· ", "muted"), ui.span(format_pct_text(used), if level then "mono " .. level else "mono") } }),
			ui.node("row", { key = "space", grow = 1 }),
			ui.node("text", { key = "reset", spans = { ui.span(if cd then "Resets in " .. cd else "", "muted") } }),
		}),
		ui.node("meter", {
			key = "meter",
			value = clamp(shown_pct(used) / 100, 0, 1),
			tone = level or "muted",
			marks = if tick then { { at = tick / 100, title = if rt.display_mode == "left" then "time left in this window" else "time elapsed in this window" } } else nil,
		}),
	})
end

local function source_card(key: string, icon: string, name: string, meta: string?, children: { Node }, tone: string?): Node
	return tern.ui.node("card", { key = key, role = "aq-" .. key, icon = icon, head = name, meta = meta, tone = tone }, children)
end

local function note_node(text: string, key: string): Node
	return tern.ui.node("text", { key = key, spans = { tern.ui.span(text, "muted") } })
end

local function error_card(key: string, icon: string, name: string, title: string, detail: string?): Node
	local children: { Node } = { note_node(title, "title") }
	if detail then
		table.insert(children, keyed(tern.ui.code(detail), "detail"))
	end
	table.insert(children, tern.ui.node("row", { key = "actions" }, {
		tern.ui.button("Retry", { key = "retry", size = "sm", icon = "refresh", actions = { click = "refresh" } }),
	}))
	return source_card(key, icon, name, nil, children, "error")
end

local function loading_card(key: string, icon: string, name: string, text: string): Node
	return source_card(key, icon, name, nil, { tern.ui.node("shimmer", { key = "wait", text = text }) }, nil)
end

local SECTION_SCROLL_AFTER = 3
local SECTION_MAX_H = "11lines"

local function quota_card(key: string, icon: string, name: string, windows: { Window }, observed_ms: number, stale: string?, now_ms: number, meta: string?): Node
	local children: { Node } = {}
	for i, w in ipairs(windows) do
		table.insert(children, window_node(w, now_ms, "w" .. tostring(i)))
	end
	-- More than a few windows scroll inside their own card.
	if #children > SECTION_SCROLL_AFTER then
		children = { tern.ui.node("scroll", { key = "windows", gap = "sm", variant = "bar", max = { h = SECTION_MAX_H } }, children) }
	end
	if not stale and polls.stale(observed_ms, now_ms) then
		stale = "Last updated " .. polls.ago(observed_ms, now_ms) .. "."
	end
	if stale then
		table.insert(children, tern.ui.node("text", { key = "stale", spans = { tern.ui.span(stale, "warning") } }))
	end
	return source_card(key, icon, name, meta, children, nil)
end

local function credit_card(p: CreditProvider, st: CreditState, now_ms: number): Node
	local ui = tern.ui
	local key = "credit-" .. p.id
	local s = st.sample
	if not s then
		if st.last_err then
			return error_card(key, p.icon, p.name, "Couldn't fetch the balance. Details are in Tern's log.", nil)
		end
		return loading_card(key, p.icon, p.name, "Fetching balance…")
	end
	if not credit_usable(s) then
		return error_card(key, p.icon, p.name, "Credit unavailable. Check the API key; details are in Tern's log.", nil)
	end
	local figure, details = credit_figures(s)
	if polls.stale(s.observed_ms, now_ms) then
		table.insert(details, "updated " .. polls.ago(s.observed_ms, now_ms))
	end
	local head: { any } = { ui.span(figure, if credit_healthy(s) then "strong" else "strong warning") }
	if #details > 0 then
		table.insert(head, ui.span("  " .. table.concat(details, " · "), "muted"))
	end
	local amount = ui.node("text", { key = "amount", spans = head })
	local children: { Node } = { amount }
	if s.balance ~= nil and s.total ~= nil and s.total > 0 then
		local used = clamp(100 - s.balance / s.total * 100, 0, 100)
		local level = level_tone(used)
		children = {
			ui.node("row", { key = "top", gap = "sm", align = "baseline", justify = "between" }, {
				amount,
				ui.node("text", { key = "pct", spans = { ui.span(format_pct_text(used), if level then "mono " .. level else "mono") } }),
			}),
			ui.node("meter", { key = "meter", value = clamp(shown_pct(used) / 100, 0, 1), tone = level or "muted" }),
		}
	end
	return source_card(key, p.icon, p.name, nil, children, nil)
end

-- A screen block's `main` doesn't scroll by itself, so the cards get the pane's height under the header.
local HEADER_LINES = 5

local function body_lines(cx: BlockCx): number
	return math.max(6, cx.rows - HEADER_LINES)
end

-- The Sources list as a block card: each card row becomes a line with its buttons (`src <row> <button>` actions).
sources.block = function(connected: number): Node
	local ui = tern.ui
	local lines: { Node } = {}
	for i, r in ipairs(sources.rows(connected)) do
		if i > 1 then
			local tone = r.tone or ""
			local spans = { ui.span(r.label or "", if string.find(tone, "src-ask", 1, true) then "muted" else "strong") }
			if r.text and r.text ~= " " then
				local level = if string.find(tone, "warn", 1, true) or string.find(tone, "error", 1, true) then "warning" elseif string.find(tone, " ok", 1, true) then "success" else "muted"
				table.insert(spans, ui.span("  " .. r.text, level))
			end
			local kids: { Node } = { ui.node("text", { key = "t", spans = spans }), ui.node("row", { key = "space", grow = 1 }) }
			for j, a in ipairs(r.actions or {}) do
				table.insert(kids, ui.button(a.label, { key = "b" .. tostring(j), size = "sm", actions = { click = "src " .. tostring(r.id) .. " " .. a.id } }))
			end
			table.insert(lines, ui.node("row", { key = "r" .. tostring(i), gap = "sm", align = "center" }, kids))
		end
	end
	local head = if connected == 0 then "Connect your sources" else "Sources"
	return source_card("sources", "gauge", head, string.format("%d connected", connected), lines, nil)
end

local function render_quota_block(cx: BlockCx): BlockView
	local ui = tern.ui
	local now_ms = now_epoch_ms()
	-- The subscriptions' cards (keyed by source id), then the credit providers' (`credit-<id>`).
	local subs: { Node } = {}

	if detected.claude then
		local c = latest.claude
		local problem, problem_tone, hint = sources.claude_problem()
		-- A rate limit over an expired login: when the next ask goes out.
		local retry = if c and c.expired and problem and problem_tone == "muted" then " " .. problem .. (if string.sub(problem, -3) == "…" then "" else ".") else ""
		if c and c.ok then
			local note = if c.expired
				then "Login expired; showing earlier numbers. Sign in again with Claude Code, then refresh." .. retry
				elseif problem and hint then problem .. "; showing earlier numbers. " .. hint
				elseif problem and problem_tone == "muted" then problem .. "; showing earlier numbers."
				else nil
			table.insert(subs, quota_card("claude", "provider-anthropic", "Claude", claude_windows(c), c.observed_ms, note, now_ms, if c.wsl then "WSL" else nil))
		elseif c then
			local title = if c.expired then "Login expired. Sign in again with Claude Code, then refresh." .. retry else "Couldn't fetch usage."
			table.insert(subs, error_card("claude", "provider-anthropic", "Claude", title, rt.last_claude_msg))
		elseif problem and problem_tone == "muted" then
			-- A rate limit: the next ask comes by itself.
			table.insert(subs, loading_card("claude", "provider-anthropic", "Claude", problem))
		elseif problem then
			local title = if hint then problem .. ". " .. hint else problem
			table.insert(subs, error_card("claude", "provider-anthropic", "Claude", title, rt.last_claude_msg))
		elseif rt.last_claude_err then
			table.insert(subs, error_card("claude", "provider-anthropic", "Claude", "Couldn't fetch usage.", rt.last_claude_msg))
		else
			table.insert(subs, loading_card("claude", "provider-anthropic", "Claude", "Fetching usage…"))
		end
	end

	if detected.agy then
		local a = latest.agy
		if a then
			local stale = if rt.last_agy_err then "Last refresh failed; showing earlier numbers." else nil
			table.insert(subs, quota_card("agy", "provider-google-antigravity", "Antigravity", agy_windows(a), a.observed_ms, stale, now_ms, if a.wsl then "WSL" else nil))
		elseif rt.last_agy_err then
			table.insert(subs, error_card("agy", "provider-google-antigravity", "Antigravity", "Couldn't read agy usage.", rt.last_agy_msg))
		else
			table.insert(subs, loading_card("agy", "provider-google-antigravity", "Antigravity", "Fetching usage…"))
		end
	end

	for _, p in ipairs(SUB_PROVIDERS) do
		local st = sub_state[p.id]
		local smp = if st and not st.hidden then st.sample else nil
		if st and smp and smp.ok then
			local note: string? = nil
			if smp.blocked then
				note = "Usage limit reached."
			elseif smp.expired then
				note = sub_expired_text(p) .. "; showing earlier numbers. " .. p.login_hint
			elseif st.last_err then
				note = "Last refresh failed; showing earlier numbers."
			end
			local meta = smp.plan
			if smp.wsl then
				meta = if meta then meta .. " · WSL" else "WSL"
			end
			table.insert(subs, quota_card(p.id, p.icon, p.name, smp.windows, smp.observed_ms, note, now_ms, meta))
		elseif st and smp then
			local title = if smp.expired then sub_expired_text(p) .. ". " .. p.login_hint else "Couldn't fetch usage."
			table.insert(subs, error_card(p.id, p.icon, p.name, title, st.last_msg))
		end
	end

	-- A group of two or more cards is one container whose cards can be dragged into another order; the release sends
	-- `order-sub` or `order-api` (handled in the block's event). A single card stands alone, with its own key.
	subs = order.arrange(subs, function(n: any): string
		return n.p.key
	end, order.get("sub"))
	local credits: { Node } = {}
	for _, p in ipairs(order.credits()) do
		local st = credit_state[p.id]
		if st then
			table.insert(credits, credit_card(p, st, now_ms))
		end
	end
	local cards: { Node } = {}
	for _, g in ipairs({ { group = "sub", list = subs, skip = 0 }, { group = "api", list = credits, skip = #"credit-" } }) do
		local ids: { string } = {}
		for i, n: any in ipairs(g.list) do
			ids[i] = string.sub(n.p.key, g.skip + 1)
		end
		order.shown["block-" .. g.group] = ids
		if #g.list > 1 then
			local box: Node = ui.node("col", { key = "order-" .. g.group, gap = "md", drag = "order-" .. g.group }, g.list)
			table.insert(cards, box)
		elseif g.list[1] then
			table.insert(cards, g.list[1])
		end
	end

	local head = ui.node("row", { key = "head", justify = "between", align = "center", gap = "md", wrap = true }, {
		ui.node("text", { key = "title", spans = { ui.span("Agent quota", "title") } }),
		ui.node("row", { key = "controls", gap = "sm", align = "center" }, {
			ui.node("tabs", {
				key = "mode",
				variant = "segmented",
				active = rt.display_mode,
				items = { { id = "used", label = "Used" }, { id = "left", label = "Left" } },
			}),
			ui.button(nil, { key = "refresh", icon = "refresh", variant = "quiet", title = "Refresh (R)", aria = "Refresh", actions = { click = "refresh" } }),
		}),
	})

	-- The same Sources list as the hover card's, with the same two steps: first when nothing is connected, else last.
	local connected = sources.count()
	local src_card = sources.block(connected)
	if connected == 0 then
		table.insert(cards, 1, src_card)
	else
		table.insert(cards, src_card)
	end

	local body: Node
	if #cards > 0 then
		body = ui.node("col", { key = "sources", gap = "md" }, cards)
	else
		body = ui.node("empty", {
			key = "sources",
			icon = "gauge",
			title = "No agents detected",
			text = "Sign in to a coding agent CLI you turned on in config.json (`enable`), or set a provider API key.",
		})
	end

	return {
		-- The header stays put; the cards scroll when the pane is too short for them.
		main = ui.node("col", { gap = "lg", max = { w = "80ch" } }, {
			head,
			ui.node("scroll", { key = "body", variant = "bar", max = { h = body_lines(cx) .. "lines" } }, { body }),
		}),
	}
end

tern.block.define("quota", {
	font = "sans",
	init = function(cx: BlockCx, _args: { string }, _saved: any): QuotaBlockState
		rt.quota_blocks[cx.pane] = cx
		return {}
	end,
	title = function(_state: QuotaBlockState): string?
		return "Agent quota"
	end,
	-- The cards' scroll height follows the pane.
	resize = function(_state: QuotaBlockState, _cols: number, _rows: number, cx: BlockCx)
		cx:render()
	end,
	view = function(_state: QuotaBlockState, cx: BlockCx): BlockView
		return render_quota_block(cx)
	end,
	event = function(_state: QuotaBlockState, ev: any, _cx: BlockCx)
		if ev.ev == "action" and ev.act == "refresh" then
			refresh_now()
		elseif ev.ev == "action" and type(ev.act) == "string" and string.sub(ev.act, 1, 4) == "src " then
			local row, act = string.match(ev.act, "^src (%S+) (%a+)$")
			if row and act then
				sources.act(row, act)
			end
		elseif ev.ev == "action" and (ev.act == "order-sub" or ev.act == "order-api") and type(ev.item) == "string" then
			-- A dragged card: `item` is the container's id, a dot and the card's key; `value` its new index from 0.
			local group = string.sub(ev.act, 7)
			local prefix = (if type(ev.id) == "string" then ev.id else "") .. "."
			local key = if string.sub(ev.item, 1, #prefix) == prefix then string.sub(ev.item, #prefix + 1) else string.match(ev.item, "([^.]+)$")
			local id = if group == "api" and key then string.match(key, "^credit%-(.+)$") else key
			if id and type(ev.value) == "number" then
				order.apply(group, order.shown["block-" .. group], id, nil, ev.value)
			end
		elseif ev.ev == "select" then
			toggle_display(ev.item)
		end
	end,
	key = function(_state: QuotaBlockState, key: any, _cx: BlockCx): boolean
		if key.ctrl or key.meta or key.alt then
			return false
		end
		if key.name == "r" then
			refresh_now()
			return true
		elseif key.name == "tab" then
			toggle_display(nil)
			return true
		end
		return false
	end,
})

tern.on("pane_exited", function(ev: PaneExitedEvent)
	rt.quota_blocks[ev.pane] = nil
end)
end
end
