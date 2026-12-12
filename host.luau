--!strict
-- host.luau: requires the modules in load order, then registers the widgets and events.
local env: any = {}
require("./aq_core")(env)
require("./aq_local")(env)
require("./aq_credit")(env)
require("./aq_subs")(env)
require("./aq_view")(env)
require("./aq_control")(env)
require("./aq_block")(env)
local any_detected, BUILTIN_PROVIDERS, cancel_timer, codex_proc, credit_state, DETECT_MS, detect_once, order, PIN_API_KEY, PIN_SUB_KEY, refresh_now, refresh_ui = env.any_detected, env.BUILTIN_PROVIDERS, env.cancel_timer, env.codex_proc, env.credit_state, env.DETECT_MS, env.detect_once, env.order, env.PIN_API_KEY, env.PIN_SUB_KEY, env.refresh_now, env.refresh_ui
local render_agents, render_agy, render_claude, render_credit, render_sub, rt, set_pin, shown_api, shown_sub, sources, stop_child, SUB_PROVIDERS = env.render_agents, env.render_agy, env.render_claude, env.render_credit, env.render_sub, env.rt, env.set_pin, env.shown_api, env.shown_sub, env.sources, env.stop_child, env.SUB_PROVIDERS
local sub_state, TICK_MS, toggle_display, warn_once = env.sub_state, env.TICK_MS, env.toggle_display, env.warn_once
-- === Scheduling & Widgets ===



tern.chrome.widget("agents", {
	name = "Agent quota",
	description = "Every detected source: Claude, Antigravity (agy), Codex, Copilot, Gemini, Kimi Code, Z.ai, MiniMax, Ollama Cloud, Synthetic, OpenCode Go and credit-balance providers",
	icon = "gauge",
	styles = { "bar", "ring", "graph", "text" },
	render = function()
		return render_agents()
	end,
})

tern.chrome.widget("claude", {
	name = "Claude quota",
	description = "Claude OAuth 5h and 7d usage",
	icon = "provider-anthropic",
	styles = { "bar", "ring", "graph", "text" },
	render = function()
		return render_claude()
	end,
})

tern.chrome.widget("agy", {
	name = "Antigravity (agy) quota",
	description = "Antigravity Gemini and Claude/GPT usage",
	icon = "provider-google-antigravity",
	styles = { "bar", "ring", "graph", "text" },
	render = function()
		return render_agy()
	end,
})

-- Each registry subscription has its own widget too, like Claude and agy.
for _, p in ipairs(SUB_PROVIDERS) do
	local function sub_widget(icon: string)
		tern.chrome.widget(p.id, {
			name = p.name .. " quota",
			description = p.name .. " subscription usage",
			icon = icon,
			styles = { "bar", "ring", "graph", "text" },
			render = function()
				return render_sub(p)
			end,
		})
	end
	-- An unknown icon name (a Tern build without it) raises: retry once with the generic icon, never abort the load.
	if not pcall(sub_widget, p.icon) then
		warn_once(nil, "icon", p.id, "widget icon `" .. p.icon .. "` rejected, using sparkle")
		sub_widget("sparkle")
	end
end

-- Built-in providers with a `widget` id get their own widget (`credit` is OpenGateway's, kept for existing bars).
for _, p in ipairs(BUILTIN_PROVIDERS) do
	local widget_id = p.widget
	if widget_id then
		tern.chrome.widget(widget_id, {
			name = p.name .. " credit",
			description = p.name .. " USD credit balance",
			icon = p.icon,
			styles = { "text" },
			render = function()
				return render_credit(p)
			end,
		})
	end
end

tern.on("widget_action", function(ev: WidgetActionEvent): boolean?
	if type(ev) ~= "table" or type(ev.row) ~= "string" then
		return nil
	end
	if string.sub(ev.row, 1, 4) == "src-" or string.sub(ev.row, 1, 4) == "src:" or string.sub(ev.row, 1, 4) == "ask:" then
		return if sources.act(ev.row, ev.act) then true else nil
	end
	if ev.act == "pin" then
		local sub_id = string.match(ev.row, "^pin%-sub%-([%w%-]+)$")
		local api_id = string.match(ev.row, "^api:(.+)$")
		if sub_id then
			set_pin(PIN_SUB_KEY, sub_id)
			return true
		elseif api_id then
			set_pin(PIN_API_KEY, api_id)
			return true
		end
		return nil
	end
	if ev.act == "up" or ev.act == "down" then
		local sub_id = string.match(ev.row, "^pin%-sub%-([%w%-]+)$")
		local api_id = string.match(ev.row, "^api:(.+)$")
		local step = if ev.act == "up" then -1 else 1
		if sub_id then
			order.apply("sub", order.shown["card-sub"], sub_id, step, nil)
			return true
		elseif api_id then
			order.apply("api", order.shown["card-api"], api_id, step, nil)
			return true
		end
		return nil
	end
	if ev.row ~= "tools" then
		return nil
	end
	if ev.act == "used" or ev.act == "left" then
		toggle_display(ev.act)
		return true
	elseif ev.act == "refresh" then
		refresh_now()
		return true
	end
	return nil
end)

tern.on("unload", function()
	rt.unloaded = true
	rt.quota_blocks = {}
	cancel_timer(rt.tick_timer)
	rt.tick_timer = nil
	cancel_timer(rt.claude_timer)
	rt.claude_timer = nil
	for _, st in pairs(credit_state) do
		cancel_timer(st.timer)
		st.timer = nil
	end
	cancel_timer(rt.agy_timer)
	rt.agy_timer = nil
	cancel_timer(rt.detect_timer)
	rt.detect_timer = nil
	for _, st in pairs(sub_state) do
		cancel_timer(st.timer)
		st.timer = nil
	end
	if codex_proc.child then
		stop_child(codex_proc.child)
		codex_proc.child = nil
	end
end)


-- One pass now, then every DETECT_MS; a single timer, however often Refresh runs a pass in between.
local function run_detection()
	if rt.unloaded then
		return
	end
	detect_once()
	cancel_timer(rt.detect_timer)
	rt.detect_timer = tern.timer(DETECT_MS, function()
		rt.detect_timer = nil
		run_detection()
	end)
end

local function tick()
	rt.tick_timer = tern.timer(TICK_MS, function()
		if rt.unloaded then
			return
		end
		if any_detected() then
			refresh_ui()
		end
		tick()
	end)
end

run_detection()
tick()
-- The hover card's first draw follows the load: the saved order, the bar picks and the picked provider's logo file
-- are read here, under the load's 2 s budget, not in that draw (detection has read `connected` and `disconnected`).
order.get("sub")
shown_sub()
sources.api_logo(shown_api())
