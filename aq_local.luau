--!strict
-- aq_local.luau: Claude and Antigravity (agy) polling and local state; part of the host half, required once by host.luau.
type ClaudeWindow = {
	used_pct: number,
	resets_at_ms: number?,
	resets_at_raw: string?,
}
type ScopedWindow = {
	name: string, -- the server's label, e.g. a model name
	window: ClaudeWindow,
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
return function(env: any)
local AGY_ARGS, AGY_POLL_MS, AGY_TIMEOUT_MS, cancel_timer, clamp, CLAUDE_BACKOFF_MAX_MS, CLAUDE_BETA_HEADER, CLAUDE_KEYCHAIN_SERVICE, CLAUDE_POLL_MS, CLAUDE_USAGE_URL, decode_json_safe, detected = env.AGY_ARGS, env.AGY_POLL_MS, env.AGY_TIMEOUT_MS, env.cancel_timer, env.clamp, env.CLAUDE_BACKOFF_MAX_MS, env.CLAUDE_BETA_HEADER, env.CLAUDE_KEYCHAIN_SERVICE, env.CLAUDE_POLL_MS, env.CLAUDE_USAGE_URL, env.decode_json_safe, env.detected
local env_nonempty, FETCH_TIMEOUT_MS, gate, home_dir, KEYCHAIN_TIMEOUT_MS, kv_get, kv_set, latest, links, native_path, now_epoch_ms, parse_iso_ms = env.env_nonempty, env.FETCH_TIMEOUT_MS, env.gate, env.home_dir, env.KEYCHAIN_TIMEOUT_MS, env.kv_get, env.kv_set, env.latest, env.links, env.native_path, env.now_epoch_ms, env.parse_iso_ms
local PLATFORM, polls, read_file_safe, refresh_quota_blocks, refresh_ui, rt, split_tabs, trim, warn_once, WSL_GH_HOSTS_REL, wsl_path, wsl_root_for = env.PLATFORM, env.polls, env.read_file_safe, env.refresh_quota_blocks, env.refresh_ui, env.rt, env.split_tabs, env.trim, env.warn_once, env.WSL_GH_HOSTS_REL, env.wsl_path, env.wsl_root_for
-- === Claude ===

local function set_claude_error(err_key: string, msg: string)
	rt.last_claude_msg = msg
	local prev = rt.last_claude_err
	rt.last_claude_err = err_key
	warn_once(prev, err_key, "claude", msg)
end

local function clear_claude_error()
	rt.last_claude_err = nil
end

local function parse_claude_window(raw: any): ClaudeWindow?
	if type(raw) ~= "table" then
		return nil
	end
	if type(raw.utilization) ~= "number" then
		return nil
	end
	local resets_raw = if type(raw.resets_at) == "string" then raw.resets_at else nil
	return {
		used_pct = clamp(raw.utilization, 0, 100),
		resets_at_ms = parse_iso_ms(resets_raw),
		resets_at_raw = resets_raw,
	}
end

-- Per-model (or per-surface) weekly limits: `limits` rows of kind "weekly_scoped", labelled by the
-- server's display name; older responses carry fixed `seven_day_<model>` keys instead.
local function parse_scoped_windows(body: any): { ScopedWindow }
	local out: { ScopedWindow } = {}
	if type(body.limits) == "table" then
		for _, row: any in ipairs(body.limits) do
			if type(row) == "table" and row.kind == "weekly_scoped" and type(row.percent) == "number" then
				local scope: any = if type(row.scope) == "table" then row.scope else {}
				local named: any = if type(scope.model) == "table" then scope.model else scope.surface
				local name = if type(named) == "table" then named.display_name else nil
				if type(name) == "string" and name ~= "" then
					local window = parse_claude_window({ utilization = row.percent, resets_at = row.resets_at })
					if window then
						table.insert(out, { name = name, window = window })
					end
				end
			end
		end
	end
	if #out == 0 then
		for _, legacy in ipairs({ { "seven_day_opus", "Opus" }, { "seven_day_sonnet", "Sonnet" } }) do
			local window = parse_claude_window(body[legacy[1]])
			if window then
				table.insert(out, { name = legacy[2], window = window })
			end
		end
	end
	return out
end

local schedule_claude: () -> ()
local poll_claude_again: (boolean?, boolean?) -> () -- poll_claude, set below it (for an answer dropped after WSL fallback Off)
local claude_expired: (err_key: string, msg: string) -> ()
-- Marks Claude as having answered on this machine (kv `sub_seen`, shared with the registry sources).
-- env.claude_seen: set by aq_subs

-- Returns a usable access token from credentials JSON, or (nil, error key, message).
local function claude_token_from(creds_raw: string): (string?, string?, string?)
	local creds, dec_err = decode_json_safe(creds_raw)
	if type(creds) ~= "table" then
		return nil, "bad_creds_json", "credentials JSON invalid (" .. tostring(dec_err) .. ")"
	end
	local oauth = creds.claudeAiOauth
	local token = if type(oauth) == "table" then oauth.accessToken else nil
	local expires_at = if type(oauth) == "table" then oauth.expiresAt else nil
	if type(token) ~= "string" or token == "" then
		return nil, "missing_token", "OAuth accessToken missing"
	end
	if type(expires_at) == "number" and expires_at <= now_epoch_ms() then
		return nil, "expired_local", "OAuth accessToken expired"
	end
	return token, nil, nil
end

-- The last good usage sample (percentages and reset times only), shown after a reload
-- while the endpoint is rate limiting.
local CLAUDE_KV_KEY = "claude_last"
local CLAUDE_RESTORE_MAX_MS = 30 * 60 * 1000

local function restore_claude()
	if not gate.enabled("claude") then
		return
	end
	local raw = kv_get(CLAUDE_KV_KEY)
	if type(raw) ~= "string" then
		return
	end
	local saved = decode_json_safe(raw)
	if type(saved) == "table" and saved.ok == true and type(saved.observed_ms) == "number" and now_epoch_ms() - saved.observed_ms < CLAUDE_RESTORE_MAX_MS then
		latest.claude = saved :: any
	end
end

-- `manual`: asked by Refresh.
local function fetch_claude_usage(token: string, from_wsl: boolean, manual: boolean?)
	if not gate.enabled("claude") then
		return
	end
	-- No answer, a rate limit or a server error: the earlier numbers stay, and the next ask backs off (at least
	-- Retry-After). The error key says which (sources.claude_problem words it).
	local function transient(err_key: string, msg: string, headers: any)
		local had = rt.last_claude_err
		local prev = latest.claude
		set_claude_error(err_key, msg)
		-- The server refused this same token before (401/403): it stays "Login expired" (a 429 still notes its retry
		-- time, and Refresh waits for it). Expired by a local check (missing, lapsed): a token from a new login was
		-- sent, so the marker goes; it would hide this failure.
		if prev and prev.expired and not prev.refused then
			if prev.ok then
				prev.expired = false
			else
				latest.claude = nil
			end
			had = nil
		end
		-- A Refresh that fails keeps the delay (clicks do not grow the backoff; the next ask is that delay from now); only Retry-After can lengthen it.
		local next_delay = if manual
			then math.max(rt.claude_delay_ms, polls.backoff(0, CLAUDE_BACKOFF_MAX_MS, headers))
			else polls.backoff(rt.claude_delay_ms, CLAUDE_BACKOFF_MAX_MS, headers)
		if next_delay ~= rt.claude_delay_ms then
			rt.claude_delay_ms = next_delay
			tern.log.info(string.format("agent-quota: claude %s; next poll in %d s", msg, math.floor(rt.claude_delay_ms / 1000)))
		end
		schedule_claude()
		-- A different failure changes the Sources list's text too.
		if had ~= err_key then
			refresh_ui()
		else
			refresh_quota_blocks()
		end
	end
	rt.claude_in_flight = true
	local ok_fetch = pcall(tern.fetch, CLAUDE_USAGE_URL, {
		headers = {
			["Authorization"] = "Bearer " .. token,
			["anthropic-beta"] = CLAUDE_BETA_HEADER,
		},
		timeout_ms = FETCH_TIMEOUT_MS,
	}, function(res)
		rt.claude_in_flight = false
		if rt.unloaded or not detected.claude then
			return
		end
		-- Asked with the WSL login, which was turned off meanwhile: the answer is dropped.
		if from_wsl and rt.wsl_root == nil then
			-- Asked again at once (not past a rate-limit backoff), so the card does not wait for the next poll.
			if rt.claude_delay_ms <= CLAUDE_POLL_MS then
				poll_claude_again(false, manual)
			else
				schedule_claude()
			end
			return
		end
		local cb_now = now_epoch_ms()
		if res.error then
			transient("net", "fetch failed: " .. tostring(res.error), res.headers)
			return
		elseif res.status == 429 then
			transient("http_429", "HTTP 429 (rate limited)", res.headers)
			return
		elseif res.status >= 500 then
			transient("http_" .. tostring(res.status), "HTTP " .. tostring(res.status) .. " (server error)", res.headers)
			return
		end
		if res.status == 401 or res.status == 403 then
			claude_expired("auth_" .. tostring(res.status), "HTTP " .. tostring(res.status) .. " (login expired)")
			return
		end
		if res.status < 200 or res.status >= 300 then
			set_claude_error("http_" .. tostring(res.status), "HTTP " .. tostring(res.status))
			schedule_claude()
			refresh_quota_blocks()
			return
		end

		rt.claude_delay_ms = CLAUDE_POLL_MS

		local body, body_err = decode_json_safe(res.body)
		if type(body) ~= "table" then
			set_claude_error("bad_body", "JSON decode failed: " .. tostring(body_err))
			schedule_claude()
			refresh_quota_blocks()
			return
		end

		local five_hour = parse_claude_window(body.five_hour)
		local seven_day = parse_claude_window(body.seven_day)
		if not five_hour and not seven_day then
			set_claude_error("no_windows", "response missing five_hour and seven_day")
			schedule_claude()
			refresh_quota_blocks()
			return
		end

		clear_claude_error()
		env.claude_seen()
		latest.claude = {
			ok = true,
			expired = false,
			five_hour = five_hour,
			seven_day = seven_day,
			scoped = parse_scoped_windows(body),
			observed_ms = cb_now,
			wsl = if from_wsl then true else nil,
		}
		pcall(function()
			tern.kv.set(CLAUDE_KV_KEY, tern.json.encode(latest.claude))
		end)
		-- The next ask is armed before the redraw, so a drawing error cannot end the poll chain.
		schedule_claude()
		refresh_ui()
	end)
	if not ok_fetch then
		rt.claude_in_flight = false
		-- The raised message may quote the header, so it is not logged.
		transient("net", "request rejected by tern.fetch (invalid header)", nil)
	end
end

-- Login missing or expired. A rate-limit backoff ends here too: the next answer comes from a new login. Earlier
-- numbers stay, marked expired; a Claude that never answered here gets no numbers and (see shown_sub) is not put in
-- the bar by itself, so a machine with only the `claude` binary shows no warning there. The numbers saved for a
-- reload (kv `claude_last`) go: a reload would show them as current.
claude_expired = function(err_key: string, msg: string)
	set_claude_error(err_key, msg)
	kv_set(CLAUDE_KV_KEY, nil)
	rt.claude_delay_ms = CLAUDE_POLL_MS
	local prev = latest.claude
	local refused = string.sub(err_key, 1, 5) == "auth_"
	if prev and prev.ok then
		prev.expired = true
		prev.refused = refused
	else
		latest.claude = { ok = false, expired = true, refused = refused, observed_ms = now_epoch_ms() }
	end
	schedule_claude()
	refresh_ui()
end

-- Token from ~/.claude/.credentials.json first, then the macOS login Keychain
-- (Claude Code's storage on macOS; `security ... -w` prints the JSON to the pipe, never logged).
local function poll_claude(local_only: boolean?, manual: boolean?)
	if rt.unloaded or rt.claude_in_flight or not detected.claude then
		return
	end
	-- Before any credential is read: a source taken out of `enable` stops here; detection then drops it.
	if not gate.enabled("claude") then
		return
	end
	local home = home_dir()
	if not home then
		claude_expired("no_home", PLATFORM.home_missing .. " not set; login expired")
		return
	end

	local file_err_key, file_err_msg = "no_creds", "credentials missing or unreadable"
	local creds_raw, read_err, pending = read_file_safe(home .. PLATFORM.claude_creds_rel)
	if pending then
		-- A symlinked login file still being resolved: not missing. The next detection pass (links.settle) asks again.
		if local_only then
			links.claude_local = true
		end
		return
	end
	if creds_raw then
		local token, err_key, err_msg = claude_token_from(creds_raw)
		if token then
			if not local_only then
				fetch_claude_usage(token, false, manual)
			end
			return
		end
		file_err_key, file_err_msg = err_key or file_err_key, err_msg or file_err_msg
	else
		file_err_msg = file_err_msg .. " (" .. tostring(read_err) .. ")"
	end

	-- Only here, with the Windows file missing or without a usable token, and only with a `wsl` setting: the WSL
	-- home's credentials file (read only).
	local wsl_creds = wsl_path(PLATFORM.claude_creds_rel, "claude")
	if wsl_creds then
		local wsl_raw = read_file_safe(wsl_creds)
		if wsl_raw then
			local token, err_key, err_msg = claude_token_from(wsl_raw)
			if token then
				if not local_only then
					fetch_claude_usage(token, true, manual)
				end
				return
			end
			if not creds_raw then
				file_err_key, file_err_msg = err_key or file_err_key, "WSL: " .. (err_msg or file_err_msg)
			end
		end
	end

	if not PLATFORM.keychain then
		claude_expired(file_err_key, file_err_msg)
		return
	end
	if local_only then
		return -- the Keychain is asked by the timer, not here
	end
	-- The Keychain refused, or its prompt went unanswered: the login is not known to be expired, so the earlier
	-- numbers stay (also those saved for a reload) and the next ask comes at the usual time.
	local function keychain_failed(err_key: string, msg: string)
		set_claude_error(err_key, msg)
		-- An earlier "Login expired" would hide this: without numbers it goes; earlier numbers stay, unmarked, under
		-- the Keychain's text. The next login read says again whether it expired.
		local prev = latest.claude
		if prev and not prev.ok then
			latest.claude = nil
		elseif prev then
			prev.expired = false
		end
		schedule_claude()
		refresh_ui()
	end
	rt.claude_in_flight = true
	local argv = { "security", "find-generic-password", "-s", CLAUDE_KEYCHAIN_SERVICE, "-w" }
	local ok, err = pcall(tern.process.run, argv, { timeout_ms = KEYCHAIN_TIMEOUT_MS }, function(res)
		rt.claude_in_flight = false
		if rt.unloaded or not detected.claude then
			return
		end
		if res.timed_out then
			keychain_failed("keychain_timeout", string.format("keychain: no answer in %d s", KEYCHAIN_TIMEOUT_MS // 1000))
		elseif res.status == 0 then
			-- stdout holds the login: never logged. Its own error is reported (an expired token is "Login expired").
			local token, err_key, err_msg = claude_token_from(trim(res.stdout))
			if token then
				fetch_claude_usage(token, false, manual)
			elseif err_key == "bad_creds_json" then
				keychain_failed("keychain_bad", "keychain: login item is not valid JSON")
			else
				claude_expired(err_key or "missing_token", "keychain: " .. tostring(err_msg))
			end
		elseif res.status == 44 then
			-- errSecItemNotFound: no Claude Code login in the Keychain either.
			claude_expired(file_err_key, file_err_msg .. "; keychain: no Claude Code item")
		elseif res.status == 128 or res.status == 51 or res.status == 36 then
			-- The low byte of userCanceled (-128), authFailed (-25293) or interactionNotAllowed (-25308): refused at
			-- the prompt, or no prompt could be shown. Only the exit code is logged.
			keychain_failed("keychain_denied", "keychain: access refused (security exit " .. tostring(res.status) .. ")")
		else
			-- Any other exit (a signal, another error): not a refusal by the user.
			keychain_failed("keychain_error", "keychain: security failed (exit " .. tostring(res.status) .. ")")
		end
	end)
	if not ok then
		rt.claude_in_flight = false
		keychain_failed("keychain_run", "keychain: security did not start (" .. links.err_line(err) .. ")")
	end
end
poll_claude_again = poll_claude

-- === Antigravity (agy) ===

local function set_agy_error(err_key: string, msg: string)
	rt.last_agy_msg = msg
	local prev = rt.last_agy_err
	rt.last_agy_err = err_key
	warn_once(prev, err_key, "agy", msg)
end

local function clear_agy_error()
	rt.last_agy_err = nil
end

local function parse_agy(stdout: string, observed_ms: number): AgySample?
	local entries: { AgyEntry } = {}
	local by_key: { [string]: AgyEntry } = {}

	for raw_line in string.gmatch(stdout, "[^\n]+") do
		local line = string.gsub(raw_line, "\r$", "")
		if trim(line) ~= "" then
			local cols = split_tabs(line)
			local pool_raw = trim(cols[1] or "")
			local win_raw = trim(cols[2] or "")
			local val_raw = trim(cols[3] or "")
			local reset_raw = trim(cols[4] or "")

			if pool_raw ~= "" and win_raw ~= "" and val_raw ~= "" then
				local pool_lc = string.lower(pool_raw)
				local win_lc = string.lower(win_raw)

				local pool_id = pool_lc
				local pool_label = pool_raw
				if string.find(pool_lc, "gemini", 1, true) then
					pool_id = "gemini"
					pool_label = "Gemini"
				elseif string.find(pool_lc, "claude", 1, true) or string.find(pool_lc, "gpt", 1, true) then
					pool_id = "claude_gpt"
					pool_label = "Claude/GPT"
				end

				local win_id = win_lc
				local win_label = win_raw
				if string.find(win_lc, "five hour", 1, true) or string.find(win_lc, "5h", 1, true) then
					win_id = "5h"
					win_label = "5h"
				elseif string.find(win_lc, "weekly", 1, true) or string.find(win_lc, "7d", 1, true) then
					win_id = "7d"
					win_label = "7d"
				end

				local val_clean = trim(string.gsub(val_raw, "%%$", ""))
				local rem_num = tonumber(val_clean)
				local disabled = string.lower(val_raw) == "disabled"
				local used_pct: number? = nil
				local rem_pct: number? = nil
				local na = false
				if rem_num ~= nil then
					local clamped_rem = clamp(rem_num, 0, 100)
					rem_pct = clamped_rem
					used_pct = 100 - clamped_rem
				elseif not disabled then
					na = true
				end

				local resets_at_raw = if reset_raw ~= "" then reset_raw else nil
				local entry: AgyEntry = {
					pool = pool_id,
					window = win_id,
					pool_label = pool_label,
					window_label = win_label,
					used_pct = used_pct,
					remaining_pct = rem_pct,
					disabled = disabled,
					na = na,
					resets_at_ms = parse_iso_ms(resets_at_raw),
					resets_at_raw = resets_at_raw,
				}
				table.insert(entries, entry)
				by_key[pool_id .. "_" .. win_id] = entry
			end
		end
	end

	if #entries == 0 then
		return nil
	end

	-- Order consistently: Gemini 5h, Gemini 7d, Claude/GPT 7d, Claude/GPT 5h, plus any others.
	local preferred_order = { "gemini_5h", "gemini_7d", "claude_gpt_7d", "claude_gpt_5h" }
	local ordered: { AgyEntry } = {}
	local seen: { [AgyEntry]: boolean } = {}
	for _, k in ipairs(preferred_order) do
		local e = by_key[k]
		if e then
			table.insert(ordered, e)
			seen[e] = true
		end
	end
	for _, e in ipairs(entries) do
		if not seen[e] then
			table.insert(ordered, e)
		end
	end

	return {
		ok = true,
		entries = ordered,
		by_key = by_key,
		raw = stdout,
		observed_ms = observed_ms,
	}
end

local function path_exists(path: string): boolean
	local ok, exists = pcall(tern.fs.exists, path)
	return ok and exists == true
end

-- A login file that may live in Windows or in the WSL home. Returns the path to use, whether it is the WSL home's,
-- and whether it exists: the first Windows candidate that exists; with none of them and a `wsl` setting for `id`, the
-- WSL one (`wsl_rel` under the WSL home) if it exists; else the first Windows candidate (nil with none), not found.
local function login_file(win_candidates: { string }, wsl_rel: string, id: string): (string?, boolean, boolean)
	for _, p in ipairs(win_candidates) do
		if path_exists(p) then
			return p, false, true
		end
	end
	local wsl_file = wsl_path(wsl_rel, id)
	if wsl_file and path_exists(wsl_file) then
		return wsl_file, true, true
	end
	return win_candidates[1], false, false
end

-- A CLI that lives in the WSL home (agy, codex), run through `wsl.exe` when Windows has none. Only with the WSL
-- fallback on, only for a source that is not off in config.json, and only when the Windows binary is missing (the
-- caller checks that first). The binary is found by listing folders under `\\wsl.localhost` (a listing does not follow a symlink); nothing is run to find it;
-- it is then started as `wsl.exe -d <distro> --cd ~ -e env PATH=<its dir>:<usual CLI dirs>:<system dirs> <binary> <args>`, with no
-- shell, so a Node CLI finds the `node` that sits beside it or in the newest nvm folder.
-- One table: the main chunk is near Luau's limit of 200 local variables.
local wslcli = {}

function wslcli.home(): string?
	local root, distro = rt.wsl_root, rt.wsl_distro
	if root == nil or distro == nil then
		return nil
	end
	local prefix = "\\\\wsl.localhost\\" .. distro
	local rest = string.sub(root, #prefix + 1)
	local home = string.gsub(rest, "\\", "/")
	if home == "" then
		return nil
	end
	return home
end

-- The folders a CLI is looked for in, below the WSL home (also put on its PATH, so a Node CLI finds `node`).
wslcli.rels = { "/.local/bin", "/.npm-global/bin", "/.bun/bin", "/.volta/bin", "/.cargo/bin", "/bin" }

-- The `bin` folders of the nvm-installed Node versions in the WSL home (Linux paths), newest first.
function wslcli.nvm_dirs(id: string): { string }
	local out: { string } = {}
	local home = wslcli.home()
	local nvm_rel = "/.nvm/versions/node"
	local vdir = wsl_path(nvm_rel, id)
	if home == nil or vdir == nil then
		return out
	end
	local ok_list, versions = pcall(tern.fs.list, vdir)
	if ok_list and type(versions) == "table" then
		-- Newest first by version number (`v20.19.0` after `v22.1.0`, not by string order); a name that is no version goes last.
		local names: { string } = {}
		for _, v in ipairs(versions) do
			table.insert(names, tostring(v))
		end
		local function key(v: string): number
			local a, b, c = string.match(v, "^v?(%d+)%.(%d+)%.(%d+)")
			if a == nil then
				return -1
			end
			return (tonumber(a) :: number) * 1e8 + (tonumber(b) :: number) * 1e4 + (tonumber(c) :: number)
		end
		table.sort(names, function(x: string, y: string): boolean
			local kx, ky = key(x), key(y)
			if kx ~= ky then
				return kx > ky
			end
			return x < y
		end)
		for _, v in ipairs(names) do
			table.insert(out, home .. nvm_rel .. "/" .. v .. "/bin")
		end
	end
	return out
end

-- The Linux path of `name` in the WSL home, or nil.
function wslcli.bin(name: string, id: string): string?
	local home = wslcli.home()
	if home == nil then
		return nil
	end
	-- The folder is listed and the name looked for in it: a CLI there is often a symlink to an absolute Linux path
	-- (`~/.local/bin/codex`), which a stat from Windows follows into a path that does not exist.
	local function present(rel: string): boolean
		local dir = wsl_path(rel, id)
		if dir == nil then
			return false
		end
		local ok_list, names = pcall(tern.fs.list, dir)
		if ok_list and type(names) == "table" then
			for _, n in ipairs(names) do
				if n == name then
					return true
				end
			end
		end
		return false
	end
	for _, rel in ipairs(wslcli.rels) do
		if present(rel) then
			return home .. rel .. "/" .. name
		end
	end
	for _, dir in ipairs(wslcli.nvm_dirs(id)) do
		local rel = string.sub(dir, #home + 1)
		if present(rel) then
			return dir .. "/" .. name
		end
	end
	return nil
end

-- The command line that runs `linux_bin` with `args` inside the fallback distro. PATH: the CLI's own folder, the usual
-- CLI folders of the WSL home and the newest nvm `bin` (a Node CLI needs `node`), then the system folders.
function wslcli.argv(linux_bin: string, args: { string }, id: string): { string }?
	local sysroot = env_nonempty("SystemRoot")
	local distro = rt.wsl_distro
	local home = wslcli.home()
	local dir = string.match(linux_bin, "^(.*)/[^/]+$")
	if distro == nil or sysroot == nil or home == nil or dir == nil then
		return nil
	end
	local path: { string } = { dir }
	for _, rel in ipairs(wslcli.rels) do
		table.insert(path, home .. rel)
	end
	local nvm = wslcli.nvm_dirs(id)
	if nvm[1] then
		table.insert(path, nvm[1])
	end
	table.insert(path, "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
	local argv = {
		sysroot .. "\\System32\\wsl.exe", "-d", distro, "--cd", "~", "-e", "env",
		"PATH=" .. table.concat(path, ":"),
		linux_bin,
	}
	for _, a in ipairs(args) do
		table.insert(argv, a)
	end
	return argv
end

-- Turn on without a valid `wsl` key (only after Confirm). The root `\\wsl.localhost` cannot be listed on Windows, so a
-- short fixed list of the usual distro names is probed (`<name>\home`, which starts a stopped distro): the (distro,
-- home) whose home has a known login file (stat only; nothing is read here). Exactly one is used; several or none are
-- not guessed. Nothing is run.
local WSL_DISTRO_NAMES = {
	"Ubuntu", "Ubuntu-24.04", "Ubuntu-22.04", "Ubuntu-20.04", "Debian", "kali-linux",
	"openSUSE-Tumbleweed", "openSUSE-Leap-15.6", "archlinux", "FedoraLinux-42",
}
local WSL_LOGIN_RELS = { "/.claude/.credentials.json", "/.gemini/oauth_creds.json", WSL_GH_HOSTS_REL, "/.codex/auth.json", "/.local/bin/agy" }
local function wsl_discover(): ({ distro: string, home: string }?, string?)
	local hits: { { distro: string, home: string } } = {}
	for _, d in ipairs(WSL_DISTRO_NAMES) do
		if wsl_root_for(d, "/home/x") then
			local ok_h, homes = pcall(tern.fs.list, "\\\\wsl.localhost\\" .. d .. "\\home")
			if ok_h and type(homes) == "table" then
				for _, h in ipairs(homes) do
					if type(h) == "string" and h ~= "." and h ~= ".." then
						local home = "/home/" .. h
						local root = wsl_root_for(d, home)
						if root then
							for _, rel in ipairs(WSL_LOGIN_RELS) do
								if path_exists(root .. (string.gsub(rel, "/", "\\"))) then
									table.insert(hits, { distro = d, home = home })
									break
								end
							end
						end
					end
				end
			end
		end
	end
	if #hits == 1 then
		return hits[1], nil
	end
	return nil, if #hits > 1 then "Several WSL homes found; set wsl in config.json" else "No WSL login found; set wsl in config.json if your distro has another name"
end

-- Where a CLI is found, by name: a hit is kept while the file is still there, a miss for 10 minutes (Refresh forgets
-- both), so the directory scans do not run on every pass. The absolute path is what gets run, with no PATH of the
-- plugin's: the process keeps the PATH Tern gives it, so a Node CLI still finds `node`.
local bin_cache: { [string]: { path: string?, at: number } } = {}

local function find_bin(name: string): string?
	local now_ms = now_epoch_ms()
	local hit = bin_cache[name]
	if hit and hit.path and path_exists(hit.path) then
		return hit.path
	elseif hit and not hit.path and now_ms - hit.at < 600 * 1000 then
		return nil
	end
	local dirs: { string } = {}
	local home = home_dir()
	if home then
		for _, rel in ipairs(PLATFORM.bin_dirs_home) do
			table.insert(dirs, home .. rel)
		end
		local versions_rel = PLATFORM.node_versions_rel
		if versions_rel then
			local ok_list, versions = pcall(tern.fs.list, home .. versions_rel)
			if ok_list and type(versions) == "table" then
				for i = #versions, 1, -1 do
					table.insert(dirs, home .. versions_rel .. "/" .. versions[i] .. "/bin")
				end
			end
		end
	end
	for _, e in ipairs(PLATFORM.bin_dirs_env) do
		local base = env_nonempty(e.env)
		if base then
			table.insert(dirs, base .. e.rel)
		end
	end
	for _, d in ipairs(PLATFORM.bin_dirs_abs) do
		table.insert(dirs, d)
	end
	for d in string.gmatch(tern.getenv("PATH") or "", "[^" .. PLATFORM.path_sep .. "]+") do
		if PLATFORM.dir_sep ~= "/" then
			-- Windows PATH entries may be quoted or end in a backslash.
			d = string.gsub(d, '^"(.*)"$', "%1")
			d = string.gsub(d, "[/\\]+$", "")
		end
		if d ~= "" then
			table.insert(dirs, d)
		end
	end
	for _, d in ipairs(dirs) do
		for _, suffix in ipairs(PLATFORM.exe_suffixes) do
			local p = native_path(d .. "/" .. name .. suffix)
			if path_exists(p) then
				bin_cache[name] = { path = p, at = now_ms }
				return p
			end
		end
	end
	bin_cache[name] = { path = nil, at = now_ms }
	return nil
end

-- What runs `agy`: the Windows binary, else (WSL fallback on) the one in the WSL home. Second value: it is the WSL one.
function wslcli.agy(): ({ string }?, boolean)
	local bin = find_bin("agy")
	if bin then
		local argv = { bin }
		for _, arg in ipairs(AGY_ARGS) do
			table.insert(argv, arg)
		end
		return argv, false
	end
	local linux_bin = wslcli.bin("agy", "agy")
	if linux_bin then
		return wslcli.argv(linux_bin, AGY_ARGS, "agy"), true
	end
	return nil, false
end

local function poll_agy()
	if rt.unloaded or rt.agy_in_flight or not detected.agy then
		return
	end
	-- Checked on every run, so agy stops at once when it leaves `enable` (or enters `disable`).
	if not gate.enabled("agy") then
		return
	end
	rt.agy_in_flight = true

	local argv, from_wsl = wslcli.agy()
	if not argv then
		rt.agy_in_flight = false
		return
	end

	local ok, err = pcall(tern.process.run, argv, { timeout_ms = AGY_TIMEOUT_MS, cwd = if from_wsl then home_dir() else nil }, function(res)
		rt.agy_in_flight = false
		if rt.unloaded or not detected.agy then
			return
		end
		-- WSL fallback turned off while this run was going: its answer is dropped.
		if from_wsl and rt.wsl_root == nil then
			return
		end
		if res.timed_out or res.status ~= 0 then
			polls.note("agy", AGY_POLL_MS, nil)
			set_agy_error(
				"proc_" .. tostring(res.status) .. "_" .. tostring(res.timed_out),
				string.format("command failed (status=%d, timed_out=%s)", res.status, tostring(res.timed_out))
			)
			refresh_quota_blocks()
			return
		end

		local parsed = parse_agy(res.stdout, now_epoch_ms())
		if not parsed then
			set_agy_error("empty_parse", "no usage rows parsed from stdout")
			refresh_quota_blocks()
			return
		end

		clear_agy_error()
		parsed.wsl = if from_wsl then true else nil
		latest.agy = parsed
		polls.note("agy", AGY_POLL_MS, { ok = true, entries = parsed.entries, by_key = parsed.by_key, raw = "", observed_ms = parsed.observed_ms, wsl = parsed.wsl })
		refresh_ui()
	end)

	if not ok then
		rt.agy_in_flight = false
		set_agy_error("spawn_err", "spawn failed: " .. links.err_line(err))
		refresh_quota_blocks()
	end
end

schedule_claude = function()
	if rt.unloaded or not detected.claude then
		return
	end
	cancel_timer(rt.claude_timer)
	rt.claude_timer = nil
	polls.note("claude", rt.claude_delay_ms, nil)
	rt.claude_timer = tern.timer(rt.claude_delay_ms, function()
		rt.claude_timer = nil
		if rt.unloaded then
			return
		end
		poll_claude()
	end)
end

local function schedule_agy()
	if rt.unloaded or not detected.agy then
		return
	end
	rt.agy_timer = tern.timer(AGY_POLL_MS, function()
		rt.agy_timer = nil
		if rt.unloaded then
			return
		end
		poll_agy()
		schedule_agy()
	end)
end
env.bin_cache, env.CLAUDE_KV_KEY, env.find_bin, env.login_file, env.path_exists, env.poll_agy, env.poll_claude, env.restore_claude, env.schedule_agy, env.wsl_discover, env.wslcli = bin_cache, CLAUDE_KV_KEY, find_bin, login_file, path_exists, poll_agy, poll_claude, restore_claude, schedule_agy, wsl_discover, wslcli
end
