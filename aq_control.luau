--!strict
-- aq_control.luau: user actions, refresh, detection and WSL fallback control; part of the host half, required once by host.luau.
return function(env: any)
local bin_cache, cancel_timer, CLAUDE_KEYCHAIN_SERVICE, CLAUDE_KV_KEY, CLAUDE_POLL_MS, codex_proc, command_runs, command_values, config_warn, credit_state, detect_credit_providers, detect_subs = env.bin_cache, env.cancel_timer, env.CLAUDE_KEYCHAIN_SERVICE, env.CLAUDE_KV_KEY, env.CLAUDE_POLL_MS, env.codex_proc, env.command_runs, env.command_values, env.config_warn, env.credit_state, env.detect_credit_providers, env.detect_subs
local detected, DISPLAY_KV_KEY, expire_key_runs, find_bin, gate, history, home_dir, KEYCHAIN_TIMEOUT_MS, kv_set, latest, links, load_config = env.detected, env.DISPLAY_KV_KEY, env.expire_key_runs, env.find_bin, env.gate, env.history, env.home_dir, env.KEYCHAIN_TIMEOUT_MS, env.kv_set, env.latest, env.links, env.load_config
local login_file, MANUAL_REFRESH_MIN_MS, now_epoch_ms, PIN_API_KEY, PIN_SUB_KEY, PLATFORM, poll_agy, poll_claude, poll_credit, poll_sub, polls, read_pin = env.login_file, env.MANUAL_REFRESH_MIN_MS, env.now_epoch_ms, env.PIN_API_KEY, env.PIN_SUB_KEY, env.PLATFORM, env.poll_agy, env.poll_claude, env.poll_credit, env.poll_sub, env.polls, env.read_pin
local refresh_ui, restore_claude, rt, save_history, schedule_agy, set_sub_present, sources, stop_child, SUB_POLL_MS, SUB_PROVIDERS, sub_state, subs_cfg = env.refresh_ui, env.restore_claude, env.rt, env.save_history, env.schedule_agy, env.set_sub_present, env.sources, env.stop_child, env.SUB_POLL_MS, env.SUB_PROVIDERS, env.sub_state, env.subs_cfg
local wsl_apply, wsl_discover, WSL_FOUND_KV, WSL_OFF_KV, WSL_PENDING_ID, wslcli = env.wsl_apply, env.wsl_discover, env.WSL_FOUND_KV, env.WSL_OFF_KV, env.WSL_PENDING_ID, env.wslcli
-- === Actions ===

local function toggle_display(mode: string?)
	local next_mode = mode or (if rt.display_mode == "left" then "used" else "left")
	if next_mode ~= "used" and next_mode ~= "left" then
		return
	end
	rt.display_mode = next_mode
	kv_set(DISPLAY_KV_KEY, next_mode)
	refresh_ui()
end

-- One detection pass (defined with the detection timer below).
local detect_once: () -> ()

-- Looks for newly installed or signed-in sources, then polls every detected source now. Sources backing off
-- after a rate limit or outage are left alone, except Claude: it waits only while rate limited (the card says until
-- when); a Keychain failure, an expired login, no answer or a server error is asked again now.
local function refresh_now()
	local now_ms = now_epoch_ms()
	if now_ms - rt.last_manual_ms >= MANUAL_REFRESH_MIN_MS then
		rt.last_manual_ms = now_ms
		expire_key_runs()
		-- Refresh asks Copilot again with the GitHub CLI's token even after a "no Copilot" answer.
		kv_set(subs_cfg.gh_none_key, nil)
		subs_cfg.gh_block = nil
		table.clear(bin_cache)
		-- Symlinks are resolved again in the background; the known answers are used meanwhile.
		for _, link in pairs(links.by_path) do
			link.at = 0
		end
		detect_once()
		if not (rt.last_claude_err == "http_429" and polls.wait("claude") > 0) then
			poll_claude(false, true)
		end
		poll_agy()
		for _, p in ipairs(rt.credit_providers) do
			local st = credit_state[p.id]
			if st and st.delay_ms <= p.poll_ms then
				poll_credit(p.id)
			end
		end
		for _, p in ipairs(SUB_PROVIDERS) do
			local st = sub_state[p.id]
			if st and (st.delay_ms <= SUB_POLL_MS or st.hidden) then
				poll_sub(p.id)
			end
		end
	end
	refresh_ui()
end

-- The Sources buttons (hover card and block). Rows: `src-head` (Done), `src-sum` (Manage), `src:<id>` (Connect,
-- Disconnect), `ask:<id>` (Confirm, Cancel), `src-wsl` (Turn on, Turn off), `src-wsl-ask` (Confirm, Cancel). Returns true when it took the click.
sources.act = function(row: string, act: string): boolean
	local function save_clicks(id: string, connect: boolean)
		local connected, disconnected = gate.clicks(true)
		-- A config provider's consent holds the host its key goes to (see gate.scan).
		local custom = gate.hosts[id] ~= nil and not gate.credit_ids[id]
		connected[id] = if not connect then nil elseif custom then gate.hosts[id] else true
		disconnected[id] = if connect then nil else true
		kv_set("connected", connected)
		kv_set("disconnected", disconnected)
	end
	-- Disconnect: what the source left behind goes, and work still in flight is stopped or its answer dropped
	-- (callbacks check that the source is still detected; detection then drops its state and timers).
	local function forget_source(id: string)
		if read_pin(PIN_SUB_KEY, true) == id then
			kv_set(PIN_SUB_KEY, nil)
		end
		if subs_cfg.seen[id] then
			subs_cfg.seen[id] = nil
			kv_set(subs_cfg.seen_key, subs_cfg.seen)
		end
		if history[id] then
			history[id] = nil
			save_history()
		end
		command_values[id] = nil
		command_runs[id] = nil
		polls.drop(id)
		polls.drop("run:" .. id)
		if id == "claude" then
			kv_set(CLAUDE_KV_KEY, nil)
			latest.claude = nil
		elseif id == "codex" and codex_proc.child then
			stop_child(codex_proc.child)
			codex_proc.child = nil
		elseif id == "copilot" then
			kv_set(subs_cfg.gh_none_key, nil)
			subs_cfg.gh_block = nil
		end
		-- An API credit provider: its pick, saved balance and key_command result.
		for _, cp in ipairs(rt.credit_providers) do
			if string.lower(cp.id) == id then
				if read_pin(PIN_API_KEY, true) == cp.id then
					kv_set(PIN_API_KEY, nil)
				end
				polls.drop("credit:" .. cp.id)
				polls.drop("run:" .. cp.id)
				command_values[cp.id] = nil
				command_runs[cp.id] = nil
			end
		end
	end
	-- Confirm waits at most PENDING_MS for the one pending id (a source, or the WSL row).
	local function start_pending(id: string)
		local until_ms = now_epoch_ms() + sources.PENDING_MS
		gate.pending = { id = id, until_ms = until_ms }
		tern.timer(sources.PENDING_MS, function()
			local cur = gate.pending
			if not rt.unloaded and cur and cur.id == id and cur.until_ms == until_ms then
				gate.pending = nil
				refresh_ui()
			end
		end)
	end
	-- WSL fallback Off: `wsl_root` goes nil at once (no WSL path is built from here on), the numbers that came from
	-- there are dropped and work in flight is ignored (see fetch_claude_usage; a dropped source state ends its calls).
	-- Returns true when Claude's numbers came from WSL (and were dropped).
	local function wsl_turn_off(): boolean
		-- `wsl_off` only matters with a `wsl` key; the found home is forgotten either way.
		if rt.wsl_configured ~= nil then
			kv_set(WSL_OFF_KV, true)
		end
		kv_set(WSL_FOUND_KV, nil)
		rt.wsl_root, rt.wsl_distro, rt.wsl_note = nil, nil, nil
		tern.log.info("agent-quota: WSL fallback off")
		-- A `codex app-server` still running inside WSL is stopped; its answer would be dropped anyway.
		if codex_proc.child and codex_proc.wsl then
			stop_child(codex_proc.child)
			codex_proc.child = nil
		end
		local dropped_history = false
		local c = latest.claude
		local claude_wsl = c ~= nil and c.wsl == true
		if claude_wsl then
			latest.claude = nil
			rt.last_claude_err = nil
			kv_set(CLAUDE_KV_KEY, nil)
			if history.claude then
				history.claude = nil
				dropped_history = true
			end
		end
		local ag = latest.agy
		if ag ~= nil and ag.wsl == true then
			latest.agy = nil
			rt.last_agy_err = nil
			polls.drop("agy")
			if history.agy then
				history.agy = nil
				dropped_history = true
			end
		end
		for _, p in ipairs(SUB_PROVIDERS) do
			local st = sub_state[p.id]
			if st and ((st.sample and st.sample.wsl) or st.wsl) then
				polls.drop(p.id)
				set_sub_present(p, false, nil)
				if history[p.id] then
					history[p.id] = nil
					dropped_history = true
				end
			end
		end
		if dropped_history then
			save_history()
		end
		return claude_wsl
	end
	if row == "src-sum" and act == "manage" then
		gate.managing = true
	elseif row == "src-wsl" and act == "disable" then
		if not PLATFORM.wsl then
			return true
		end
		gate.pending = nil
		local claude_wsl = wsl_turn_off()
		detect_once()
		-- Only Claude's numbers came from WSL: ask again now, unless it is backing off after a rate limit.
		if claude_wsl and detected.claude and rt.claude_delay_ms <= CLAUDE_POLL_MS then
			poll_claude()
		end
	elseif row == "src-wsl" and act == "enable" then
		-- Only on Windows with a config that parses; nothing is listed or touched yet.
		if not PLATFORM.wsl or gate.broken or rt.wsl_root ~= nil then
			return true
		end
		rt.wsl_note = nil
		start_pending(WSL_PENDING_ID)
	elseif row == "src-wsl-ask" and act == "cancel" then
		gate.pending = nil
	elseif row == "src-wsl-ask" and act == "confirm" then
		local wp = gate.pending
		if not (wp and wp.id == WSL_PENDING_ID and now_epoch_ms() < wp.until_ms) then
			refresh_ui()
			return true
		end
		gate.pending = nil
		if not PLATFORM.wsl or gate.broken then
			refresh_ui()
			return true
		end
		gate.managing = true
		-- The config may have changed since the row was drawn: read it again before deciding.
		local cur = load_config(true)
		if cur.broken then
			refresh_ui()
			return true
		end
		-- A just-made Turn on is not overridden by an old Off.
		kv_set(WSL_OFF_KV, nil)
		wsl_apply(cur.wsl_root, cur.wsl_distro)
		if rt.wsl_configured == nil then
			local found, why = wsl_discover()
			if found then
				kv_set(WSL_FOUND_KV, { distro = found.distro, home = found.home })
				wsl_apply(nil, nil)
			else
				rt.wsl_note = why
			end
		end
		if rt.wsl_root ~= nil then
			tern.log.info("agent-quota: WSL fallback on")
			-- Detection looks at the WSL paths again (only where the Windows file is missing) and starts what it finds.
			detect_once()
		end
	elseif row == "src-head" and act == "done" then
		gate.managing = false
		gate.pending = nil
	else
		local kind, id = string.match(row, "^(%a+):([%w_%-]+)$")
		if not id or (kind ~= "src" and kind ~= "ask") or not sources.info(id) then
			return false
		end
		local confirm_row = if kind == "ask" then "-ok" else ""
		local pd = gate.pending
		if act == "connect" and confirm_row == "" then
			-- Only a source that config.json leaves free; nothing runs yet.
			if gate.broken or gate.off[id] or gate.on[id] then
				return true
			end
			start_pending(id)
		elseif act == "cancel" and confirm_row == "-ok" then
			gate.pending = nil
		elseif act == "confirm" and confirm_row == "-ok" then
			-- A Confirm counts only for the Connect waiting on this very source.
			if not (pd and pd.id == id and now_epoch_ms() < pd.until_ms) then
				return true
			end
			gate.pending = nil
			if gate.broken or gate.off[id] then
				return true
			end
			save_clicks(id, true)
			-- The list stays open, so the new source's "Checking…" and its outcome show where it was connected.
			gate.managing = true
			tern.log.info("agent-quota: " .. id .. " connected")
			detect_once()
		elseif act == "disconnect" and confirm_row == "" then
			gate.pending = nil
			save_clicks(id, false)
			tern.log.info("agent-quota: " .. id .. " disconnected")
			forget_source(id)
			detect_once()
		else
			return false
		end
	end
	refresh_ui()
	return true
end

-- === Detection ===

-- Starts polling a newly found source; drops samples/errors/timers of a vanished one.
local function set_detected(name: string, found: boolean)
	if detected[name] == found then
		-- Still found, but nothing armed and nothing on its way (an ask refused at the gate, or an error before its
		-- timer was set): the chain starts again at its saved due time.
		if found and name == "claude" and rt.claude_timer == nil and not rt.claude_in_flight then
			local wait = polls.wait(name)
			if wait > 0 then
				rt.claude_timer = tern.timer(wait, function()
					rt.claude_timer = nil
					if not rt.unloaded then
						poll_claude()
					end
				end)
			else
				poll_claude()
			end
		elseif found and name == "agy" and rt.agy_timer == nil and not rt.agy_in_flight then
			rt.agy_timer = tern.timer(math.max(polls.wait(name), 1000), function()
				rt.agy_timer = nil
				if not rt.unloaded then
					poll_agy()
					schedule_agy()
				end
			end)
		end
		return
	end
	detected[name] = found
	if found then
		tern.log.info("agent-quota: detected " .. name)
		-- After a reload the saved numbers show and the source is asked when its next ask is due, not at once.
		local wait, saved = polls.wait(name)
		if name == "claude" then
			rt.claude_delay_ms = CLAUDE_POLL_MS
			if wait > 0 then
				cancel_timer(rt.claude_timer)
				rt.claude_timer = tern.timer(wait, function()
					rt.claude_timer = nil
					if not rt.unloaded then
						poll_claude()
					end
				end)
				-- Nothing to show while the saved wait runs: a missing or expired login is known without a request.
				if latest.claude == nil then
					poll_claude(true)
				end
			else
				poll_claude()
			end
		else
			-- Numbers that came from WSL are restored even when the next ask is already due: Turn off must find and drop them.
			if type(saved) == "table" and type(saved.entries) == "table" and (wait > 0 or saved.wsl == true) then
				latest.agy = saved :: any
			end
			if wait > 0 then
				rt.agy_timer = tern.timer(wait, function()
					rt.agy_timer = nil
					if not rt.unloaded then
						poll_agy()
						schedule_agy()
					end
				end)
			else
				poll_agy()
				schedule_agy()
			end
		end
	else
		tern.log.info("agent-quota: " .. name .. " no longer detected")
		if name == "claude" then
			cancel_timer(rt.claude_timer)
			rt.claude_timer = nil
			rt.last_claude_err = nil
			latest.claude = nil
		else
			cancel_timer(rt.agy_timer)
			rt.agy_timer = nil
			rt.last_agy_err = nil
			latest.agy = nil
		end
	end
	refresh_ui()
end

-- Claude Code's login file: the Windows one; with a `wsl` setting and none there, the WSL home's (stat only).
local function claude_creds_found(home: string?): boolean
	local _, _, found = login_file(if home then { home .. PLATFORM.claude_creds_rel } else {}, PLATFORM.claude_creds_rel, "claude")
	return found
end

-- Cheap: a few stat calls and file reads (each config, shell and key file read once per pass), and `realpath` for a
-- refused one that exists (read_file_safe). For an enabled Claude, `security` (no -w, no secret) runs only if its
-- credentials file and binary are both absent. While a symlinked config.json is still being resolved the pass does
-- nothing (links.settle runs it again), so no source is dropped meanwhile.
detect_once = function()
	if rt.unloaded then
		return
	end
	local on, broken, off, pending = gate.scan(true)
	if pending then
		return
	end
	-- The numbers saved for a reload, once config.json could be read (before Claude is detected below).
	if not links.restored then
		links.restored = true
		restore_claude()
	end
	gate.on, gate.broken, gate.off = on, broken, off
	-- Guarded so a surprise in user config can never stop the detection timer.
	local ok_credit, credit_res = pcall(detect_credit_providers)
	if not ok_credit then
		config_warn("credit detection failed: " .. tostring(credit_res))
	elseif credit_res then
		refresh_ui()
	end
	-- After detect_credit_providers: that is where the WSL fallback (`wsl_root`) is applied, which `agy` may need.
	set_detected("agy", on.agy == true and wslcli.agy() ~= nil)
	local ok_subs, subs_res = pcall(detect_subs)
	if not ok_subs then
		tern.log.warn("agent-quota: subscription detection failed")
	elseif subs_res then
		refresh_ui()
	end

	-- What a source that is off leaves behind (numbers restored at load, its graph history) goes too.
	local pruned = false
	for id in pairs(history) do
		if not broken and ((gate.ids[id] and not on[id]) or (id == "agents" and next(on) == nil)) then
			history[id] = nil
			pruned = true
		end
	end
	if pruned then
		save_history()
		refresh_ui()
	end
	for id in pairs(gate.ids) do
		if not broken and not on[id] then
			polls.drop(id)
		end
	end

	local home = home_dir()
	local claude_login = claude_creds_found(home)
	if not on.claude then
		-- No Keychain lookup, no polling, and no numbers kept; the login file is only stat'ed, for the Sources list.
		set_detected("claude", false)
		latest.claude = nil
		rt.last_claude_err = nil
		if not broken then
			kv_set(CLAUDE_KV_KEY, nil)
		end
	elseif claude_login or find_bin("claude") then
		set_detected("claude", true)
	elseif not PLATFORM.keychain then
		set_detected("claude", false)
	else
		local argv = { "security", "find-generic-password", "-s", CLAUDE_KEYCHAIN_SERVICE }
		local ok = pcall(tern.process.run, argv, { timeout_ms = KEYCHAIN_TIMEOUT_MS }, function(res)
			if not rt.unloaded then
				set_detected("claude", res.status == 0 and gate.enabled("claude"))
			end
		end)
		if not ok then
			set_detected("claude", false)
		end
	end

	-- For the Sources list: what is installed here, by stat checks only (no reads, no processes, no requests).
	local found: { [string]: boolean } = {}
	found.claude = claude_login or find_bin("claude") ~= nil
	found.agy = wslcli.agy() ~= nil
	for _, p in ipairs(SUB_PROVIDERS) do
		if p.detect then
			local ok_d, hit = pcall(p.detect)
			found[p.id] = ok_d and hit == true
		end
	end
	gate.found = found
end

-- The last `realpath` lookup landed with a new answer (read_file_safe): one detection pass reads config.json, the
-- shell and key files again, and restarts the asks that waited for a login file at their due time (set_detected,
-- set_sub_present). A local-only Claude read that waited runs again too.
links.settle = function()
	if rt.unloaded then
		return
	end
	detect_once()
	if links.claude_local then
		links.claude_local = false
		if latest.claude == nil then
			poll_claude(true)
		end
	end
end
env.detect_once, env.refresh_now, env.toggle_display = detect_once, refresh_now, toggle_display
end
