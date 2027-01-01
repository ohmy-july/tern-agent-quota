--!strict
-- lib/local.luau: Claude and Antigravity (agy) polling and local state; part of the host half, required once by host.luau.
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
	disabled: boolean,
	na: boolean,
	resets_at_ms: number?,
	resets_at_raw: string?,
}
type AgySample = {
	ok: boolean,
	entries: { AgyEntry },
	by_key: { [string]: AgyEntry }, -- `<pool>_<window>`; with `pool`, read from kv.json by tools outside the plugin
	observed_ms: number,
	wsl: boolean?, -- the numbers came from `agy` run inside WSL
}
return function(env: any)
local CLAUDE_LIMITS_ARGS, CLAUDE_LIMITS_REQUEST, CLAUDE_LIMITS_TIMEOUT_MS = env.CLAUDE_LIMITS_ARGS, env.CLAUDE_LIMITS_REQUEST, env.CLAUDE_LIMITS_TIMEOUT_MS
local AGY_JSON_ARGS, AGY_JSON_TIMEOUT_MS, GROK_ARGS = env.AGY_JSON_ARGS, env.AGY_JSON_TIMEOUT_MS, env.GROK_ARGS
local AGY_ARGS, AGY_POLL_MS, AGY_TIMEOUT_MS, cancel_timer, clamp, CLAUDE_ARGS, CLAUDE_AUTH_ARGS, CLAUDE_AUTH_TIMEOUT_MS, CLAUDE_BACKOFF_MAX_MS, CLAUDE_POLL_MS, CLAUDE_TIMEOUT_MS, COPILOT_ARGS, days_from_civil, decode_json_safe, detected = env.AGY_ARGS, env.AGY_POLL_MS, env.AGY_TIMEOUT_MS, env.cancel_timer, env.clamp, env.CLAUDE_ARGS, env.CLAUDE_AUTH_ARGS, env.CLAUDE_AUTH_TIMEOUT_MS, env.CLAUDE_BACKOFF_MAX_MS, env.CLAUDE_POLL_MS, env.CLAUDE_TIMEOUT_MS, env.COPILOT_ARGS, env.days_from_civil, env.decode_json_safe, env.detected
local env_nonempty, gate, home_dir, kv_get, kv_set, latest, links, native_path, now_epoch_ms, parse_iso_ms, PLATFORM, polls = env.env_nonempty, env.gate, env.home_dir, env.kv_get, env.kv_set, env.latest, env.links, env.native_path, env.now_epoch_ms, env.parse_iso_ms, env.PLATFORM, env.polls
local refresh_quota_blocks, refresh_ui, rt, split_tabs, trim, warn_once, WSL_GH_HOSTS_REL, wsl_path, wsl_root_for = env.refresh_quota_blocks, env.refresh_ui, env.rt, env.split_tabs, env.trim, env.warn_once, env.WSL_GH_HOSTS_REL, env.wsl_path, env.wsl_root_for
-- === Claude ===

local function set_claude_error(err_key: string, msg: string)
	rt.last_claude_msg = msg
	local prev = rt.last_claude_err
	rt.last_claude_err = err_key
	warn_once(prev, err_key, "claude", msg)
end

local function clear_claude_error()
	rt.last_claude_err = nil
	rt.last_claude_msg = nil
end

local CLAUDE_MONTHS: { [string]: number } = {
	jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6,
	jul = 7, aug = 8, sep = 9, oct = 10, nov = 11, dec = 12,
}
local MIDDLE_DOT = "\u{00B7}"

-- Howard Hinnant civil-from-days: UTC days since 1970-01-01 to year, month, day.
local function civil_from_days(days: number): (number, number, number)
	local z = days + 719468
	local era = math.floor(z / 146097)
	local doe = z - era * 146097
	local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
	local y = yoe + era * 400
	local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
	local mp = math.floor((5 * doy + 2) / 153)
	local d = doy - math.floor((153 * mp + 2) / 5) + 1
	local m = mp + (if mp < 10 then 3 else -9)
	return y + (if m <= 2 then 1 else 0), m, d
end

-- Parses UTC reset text printed by `claude -p /usage` under TZ=UTC, e.g. "Dec 13, 3:40am (UTC)" or "Dec 17, 9am (UTC)".
local function parse_claude_reset_ms(raw: string?): number?
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local before_tz = string.match(raw, "^(.-)%s*%(UTC%)%s*$")
	if not before_tz then
		return nil
	end
	local core = trim((string.gsub(trim(before_tz), "^[Aa][Tt]%s+", "")))
	if core == "" then
		return nil
	end
	local now_s = os.time()
	local now_year, now_month, now_day = civil_from_days(math.floor(now_s / 86400))

	local month: number = now_month
	local day: number = now_day
	local explicit_year: number? = nil
	local date_given = false
	local time_part = core

	local mon_s, day_s, rest_after_day = string.match(core, "^(%a+)%s+(%d%d?)%s*(.*)$")
	if mon_s and day_s then
		local m = CLAUDE_MONTHS[string.lower(string.sub(mon_s, 1, 3))]
		local d = tonumber(day_s)
		if not m or not d or d < 1 or d > 31 then
			return nil
		end
		month = m
		day = d
		date_given = true
		local tail = rest_after_day or ""
		local yr_s, after_yr = string.match(tail, "^,%s*(%d%d%d%d)%s*(.*)$")
		if yr_s then
			explicit_year = tonumber(yr_s)
			tail = after_yr or ""
		end
		tail = trim((string.gsub(tail, "^,%s*", "")))
		tail = trim((string.gsub(tail, "^[Aa][Tt]%s+", "")))
		time_part = tail
	end

	local hour: number? = nil
	local min: number? = nil
	local hh_s, mm_s, ampm = string.match(time_part, "^(%d%d?):(%d%d)%s*([AaPp][Mm])$")
	if not hh_s then
		hh_s, ampm = string.match(time_part, "^(%d%d?)%s*([AaPp][Mm])$")
		if hh_s then
			mm_s = "0"
		end
	end
	if hh_s and mm_s and ampm then
		local h = tonumber(hh_s)
		local mn = tonumber(mm_s)
		if not h or not mn or h < 1 or h > 12 or mn < 0 or mn > 59 then
			return nil
		end
		local pm = string.lower(ampm) == "pm"
		if h == 12 then
			h = if pm then 12 else 0
		elseif pm then
			h += 12
		end
		hour = h
		min = mn
	else
		local hh24_s, mm24_s = string.match(time_part, "^(%d%d?):(%d%d)$")
		if hh24_s and mm24_s then
			local h = tonumber(hh24_s)
			local mn = tonumber(mm24_s)
			if not h or not mn or h < 0 or h > 23 or mn < 0 or mn > 59 then
				return nil
			end
			hour = h
			min = mn
		end
	end
	if hour == nil or min == nil then
		return nil
	end
	local hh: number, mi: number = hour :: number, min :: number

	local year: number = explicit_year or now_year
	local function to_epoch(yr: number): number
		return days_from_civil(yr, month, day) * 86400 + hh * 3600 + mi * 60
	end
	local ts = to_epoch(year)
	if date_given then
		if not explicit_year and ts < now_s - 86400 then
			ts = to_epoch(year + 1)
		end
	elseif ts < now_s - 60 then
		ts += 86400
	end
	return math.floor(ts * 1000)
end

local function parse_claude_window_rest(rest: string): ClaudeWindow?
	local parts: { string } = {}
	local start = 1
	while true do
		local idx = string.find(rest, MIDDLE_DOT, start, true)
		if not idx then
			table.insert(parts, (trim(string.sub(rest, start))))
			break
		end
		table.insert(parts, (trim(string.sub(rest, start, idx - 1))))
		start = idx + #MIDDLE_DOT
	end
	local head = parts[1] or ""
	local pct_s = string.match(head, "^(%d+%.?%d*)%%%s*[Uu][Ss][Ee][Dd]")
	local pct = if pct_s then tonumber(pct_s) else nil
	if pct == nil then
		return nil
	end
	local resets_raw: string? = nil
	for i = 2, #parts do
		local r = string.match(parts[i], "^[Rr][Ee][Ss][Ee][Tt][Ss]%s+(.+)$")
		if r and r ~= "" then
			resets_raw = r
			break
		end
	end
	if resets_raw == nil then
		local r = string.match(rest, "[Rr][Ee][Ss][Ee][Tt][Ss]%s+(.+)$")
		if r and r ~= "" then
			resets_raw = trim(r)
		end
	end
	return {
		used_pct = clamp(pct, 0, 100),
		resets_at_ms = parse_claude_reset_ms(resets_raw),
		resets_at_raw = resets_raw,
	}
end

local function parse_claude_output(stdout: string): (ClaudeWindow?, ClaudeWindow?, { ScopedWindow })
	local five_hour: ClaudeWindow? = nil
	local seven_day: ClaudeWindow? = nil
	local scoped: { ScopedWindow } = {}
	for raw_line in string.gmatch(stdout, "[^\n]+") do
		local line = trim((string.gsub(raw_line, "\r$", "")))
		if line ~= "" then
			local sess_rest = string.match(line, "^Current session:%s*(.+)$")
			if sess_rest then
				local w = parse_claude_window_rest(sess_rest)
				if w then
					five_hour = w
				end
			else
				local scope, week_rest = string.match(line, "^Current week %(([^)]+)%):%s*(.+)$")
				if scope and week_rest then
					local w = parse_claude_window_rest(week_rest)
					if w then
						local name = trim(scope)
						if string.lower(name) == "all models" then
							seven_day = w
						elseif name ~= "" then
							table.insert(scoped, { name = name, window = w })
						end
					end
				end
			end
		end
	end
	return five_hour, seven_day, scoped
end

-- The `get_usage` answer (a stream-json `control_response`): the windows `/usage` prints. No windows when there are no
-- limits (logged out, no subscription, a CLI without the request), a Sonnet-only limit is set (only the text command is
-- known to label it) or `limits[]`, the server's rows, has another count: the caller then runs that.
local function parse_claude_limits(stdout: string): (ClaudeWindow?, ClaudeWindow?, { ScopedWindow })
	local function window(v: any): ClaudeWindow?
		if type(v) ~= "table" or type(v.utilization) ~= "number" then
			return nil
		end
		local at: string? = if type(v.resets_at) == "string" then v.resets_at else nil
		return { used_pct = clamp(math.floor(v.utilization), 0, 100), resets_at_ms = parse_iso_ms(at), resets_at_raw = at }
	end
	local scoped: { ScopedWindow } = {}
	for line in string.gmatch(stdout, "[^\n]+") do
		local msg: any = decode_json_safe(line)
		if type(msg) == "table" and msg.type == "control_response" and type(msg.response) == "table" then
			local data: any = msg.response.response
			local limits: any = if type(data) == "table" then data.rate_limits else nil
			if type(limits) ~= "table" or window(limits.seven_day_sonnet) then
				break
			end
			if type(limits.model_scoped) == "table" then
				for _, m: any in ipairs(limits.model_scoped) do
					local w = window(m)
					if w and type(m.display_name) == "string" and m.display_name ~= "" then
						table.insert(scoped, { name = m.display_name, window = w })
					end
				end
			end
			local five_hour, seven_day = window(limits.five_hour), window(limits.seven_day)
			local built = #scoped + (if five_hour then 1 else 0) + (if seven_day then 1 else 0)
			if type(limits.limits) == "table" and #limits.limits ~= built then
				break
			end
			return five_hour, seven_day, scoped
		end
	end
	return nil, nil, scoped
end

local function is_claude_auth_error(stdout: string?, stderr: string?): boolean
	local text = string.lower((stdout or "") .. "\n" .. (stderr or ""))
	return string.find(text, "not logged in", 1, true) ~= nil
		or string.find(text, "/login", 1, true) ~= nil
		or string.find(text, "invalid api key", 1, true) ~= nil
		or string.find(text, "oauth token has expired", 1, true) ~= nil
		or string.find(text, "please log in", 1, true) ~= nil
end

local function has_claude_sub_line(stdout: string): boolean
	for raw_line in string.gmatch(stdout, "[^\n]+") do
		local line = trim((string.gsub(raw_line, "\r$", "")))
		if line ~= "" and string.find(string.lower(line), "you are currently using your subscription", 1, true) ~= nil then
			return true
		end
	end
	return false
end

local schedule_claude: () -> ()
-- Marks Claude as having answered on this machine (kv `sub_seen`, shared with the registry sources).
-- env.claude_seen: set by lib/subs

-- The last good usage sample (percentages and reset times only), restored after a reload.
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

-- Stops automatic Claude polling (logged out or no subscription) until Refresh, reload or Connect.
-- Clears saved `claude_last` and `polls` entry; on expired login earlier numbers stay marked expired, otherwise `latest.claude` is cleared.
local function park_claude(err_key: string, msg: string, expired: boolean)
	set_claude_error(err_key, msg)
	kv_set(CLAUDE_KV_KEY, nil)
	polls.drop("claude")
	rt.claude_delay_ms = CLAUDE_POLL_MS
	rt.claude_nosub_runs = 0
	rt.claude_parked = true
	cancel_timer(rt.claude_timer)
	rt.claude_timer = nil
	local prev = latest.claude
	if expired then
		if prev and prev.ok then
			prev.expired = true
		else
			latest.claude = { ok = false, expired = true, observed_ms = now_epoch_ms() }
		end
	else
		latest.claude = nil
	end
	refresh_ui()
end

local function claude_expired(err_key: string, msg: string)
	park_claude(err_key, msg, true)
end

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

local function agy_map_window(win_raw: string): (string, string, boolean)
	local win_lc = string.lower(win_raw)
	if string.find(win_lc, "five hour", 1, true) or string.find(win_lc, "5h", 1, true) then
		return "5h", "5h", true
	elseif string.find(win_lc, "weekly", 1, true) or string.find(win_lc, "7d", 1, true) then
		return "7d", "7d", true
	end
	return win_lc, win_raw, false
end

local function agy_map_entry(
	pool_raw: string,
	win_raw: string,
	used_pct: number?,
	disabled: boolean,
	na: boolean,
	resets_at_raw: string?
): AgyEntry
	local pool_lc = string.lower(pool_raw)

	local pool_id = pool_lc
	local pool_label = pool_raw
	if string.find(pool_lc, "gemini", 1, true) then
		pool_id = "gemini"
		pool_label = "Gemini"
	elseif string.find(pool_lc, "claude", 1, true) or string.find(pool_lc, "gpt", 1, true) then
		pool_id = "claude_gpt"
		pool_label = "Claude/GPT"
	end

	local win_id, win_label = agy_map_window(win_raw)

	return {
		pool = pool_id,
		window = win_id,
		pool_label = pool_label,
		window_label = win_label,
		used_pct = used_pct,
		disabled = disabled,
		na = na,
		resets_at_ms = parse_iso_ms(resets_at_raw),
		resets_at_raw = resets_at_raw,
	}
end

local function agy_finish(entries: { AgyEntry }, by_key: { [string]: AgyEntry }, observed_ms: number): AgySample?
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
		observed_ms = observed_ms,
	}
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
				local val_clean = trim(string.gsub(val_raw, "%%$", ""))
				local rem_num = tonumber(val_clean)
				local disabled = string.lower(val_raw) == "disabled"
				local rem_pct = if rem_num ~= nil then clamp(rem_num, 0, 100) else nil
				local used_pct: number? = if rem_pct ~= nil then 100 - rem_pct else nil
				local na = rem_pct == nil and not disabled
				local resets_at_raw = if reset_raw ~= "" then reset_raw else nil
				local entry = agy_map_entry(pool_raw, win_raw, used_pct, disabled, na, resets_at_raw)
				table.insert(entries, entry)
				by_key[entry.pool .. "_" .. entry.window] = entry
			end
		end
	end

	return agy_finish(entries, by_key, observed_ms)
end

local function parse_agy_json(stdout: string, observed_ms: number): AgySample?
	local msg: any = decode_json_safe(stdout)
	if type(msg) ~= "table" then
		return nil
	end
	if msg.status ~= nil and msg.status ~= "SUCCESS" then
		return nil
	end
	local cmd: any = msg.command
	if type(cmd) ~= "table" or cmd.name ~= "usage" or type(cmd.data) ~= "table" or type(cmd.data.groups) ~= "table" then
		return nil
	end

	local entries: { AgyEntry } = {}
	local by_key: { [string]: AgyEntry } = {}
	local usable = false

	for _, g: any in ipairs(cmd.data.groups) do
		if type(g) == "table" and type(g.name) == "string" and type(g.buckets) == "table" then
			local pool_raw = trim(g.name)
			if pool_raw ~= "" then
				for _, b: any in ipairs(g.buckets) do
					if type(b) == "table" then
						local name_raw = if type(b.name) == "string" then trim(b.name) else ""
						local win_field = if type(b.window) == "string" then trim(b.window) else ""
						local _, _, known_win = agy_map_window(win_field)
						local win_raw = if known_win then win_field elseif name_raw ~= "" then name_raw else win_field
						if win_raw ~= "" then
							local frac = b.remaining_fraction
							local used_pct: number? = nil
							local disabled = false
							local na = false
							if b.disabled == true then
								disabled = true
							elseif type(frac) == "number" and frac == frac and frac ~= math.huge and frac ~= -math.huge then
								local rem_pct = clamp(math.floor(frac * 100 + 0.5), 0, 100)
								used_pct = 100 - rem_pct
							else
								na = true
							end
							if used_pct ~= nil or disabled then
								usable = true
							end
							local resets_at_raw: string? = if type(b.reset_time) == "string" and b.reset_time ~= "" then b.reset_time else nil
							local entry = agy_map_entry(pool_raw, win_raw, used_pct, disabled, na, resets_at_raw)
							table.insert(entries, entry)
							by_key[entry.pool .. "_" .. entry.window] = entry
						end
					end
				end
			end
		end
	end

	if not usable then
		return nil
	end
	return agy_finish(entries, by_key, observed_ms)
end

local function path_exists(path: string): boolean
	local ok, exists = pcall(tern.fs.exists, path)
	return ok and exists == true
end

-- A CLI that lives in WSL (`claude`, `agy`, `codex`, `gh`), run through `wsl.exe` when Windows has none. Only with the
-- WSL fallback on, only for a source that is not off in config.json, and only when the Windows binary is missing (the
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

-- The Linux path of `name` in the WSL home (or `/usr/bin/gh`), or nil.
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
	if name == "gh" and rt.wsl_root ~= nil and rt.wsl_distro ~= nil and not gate.broken and not gate.off[id] then
		if path_exists("\\\\wsl.localhost\\" .. rt.wsl_distro .. "\\usr\\bin\\gh") then
			return "/usr/bin/gh"
		end
	end
	return nil
end

-- The command line that runs `linux_bin` with `args` inside the fallback distro. PATH: the CLI's own folder, the usual
-- CLI folders of the WSL home and the newest nvm `bin` (a Node CLI needs `node`), then the system folders.
function wslcli.argv(linux_bin: string, args: { string }, id: string, extra_env: { string }?): { string }?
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
	}
	if extra_env then
		for _, assignment in ipairs(extra_env) do
			table.insert(argv, assignment)
		end
	end
	table.insert(argv, "PATH=" .. table.concat(path, ":"))
	table.insert(argv, linux_bin)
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
local WSL_LOGIN_RELS = { "/.claude/.credentials.json", "/.local/bin/claude", WSL_GH_HOSTS_REL, "/.codex/auth.json", "/.local/bin/agy", "/.local/bin/grok" }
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

-- Claude desktop app's bundled `claude` CLI (newest `d.d.d` version folder that has the binary), cached like `find_bin`
-- (a hit is looked for again after 10 minutes, so a newer version folder is picked up).
local function claude_app_bin(): string?
	local spec = PLATFORM.claude_app
	if not spec then
		return nil
	end
	local now_ms = now_epoch_ms()
	local cache_key = "claude-app"
	local hit = bin_cache[cache_key]
	if hit and now_ms - hit.at < 600 * 1000 then
		if not hit.path then
			return nil
		elseif path_exists(hit.path) then
			return hit.path
		end
	end
	local base = if spec.env then env_nonempty(spec.env) else home_dir()
	if not base then
		bin_cache[cache_key] = { path = nil, at = now_ms }
		return nil
	end
	local root = native_path(base .. spec.rel)
	local ok_v, entries = pcall(tern.fs.list, root)
	if not ok_v or type(entries) ~= "table" then
		bin_cache[cache_key] = { path = nil, at = now_ms }
		return nil
	end
	local versions: { { name: string, a: number, b: number, c: number } } = {}
	for _, entry in ipairs(entries) do
		if type(entry) == "string" then
			local a_s, b_s, c_s = string.match(entry, "^(%d+)%.(%d+)%.(%d+)$")
			if a_s and b_s and c_s then
				local a, b, c = tonumber(a_s), tonumber(b_s), tonumber(c_s)
				if a and b and c then
					table.insert(versions, { name = entry, a = a, b = b, c = c })
				end
			end
		end
	end
	if #versions == 0 then
		bin_cache[cache_key] = { path = nil, at = now_ms }
		return nil
	end
	table.sort(versions, function(x: { name: string, a: number, b: number, c: number }, y: { name: string, a: number, b: number, c: number }): boolean
		if x.a ~= y.a then
			return x.a > y.a
		end
		if x.b ~= y.b then
			return x.b > y.b
		end
		if x.c ~= y.c then
			return x.c > y.c
		end
		return x.name < y.name
	end)
	for _, version in ipairs(versions) do
		local ver_dir = native_path(root .. "/" .. version.name)
		local ok_h, hashes = pcall(tern.fs.list, ver_dir)
		if ok_h and type(hashes) == "table" then
			for _, h in ipairs(hashes) do
				if type(h) == "string" and h ~= "." and h ~= ".." then
					local p = native_path(ver_dir .. "/" .. h .. spec.bin)
					if path_exists(p) then
						bin_cache[cache_key] = { path = p, at = now_ms }
						return p
					end
				end
			end
		end
	end
	bin_cache[cache_key] = { path = nil, at = now_ms }
	return nil
end

-- What runs `name` for source `id`: the local binary (for `claude`, also the Claude desktop app's bundled CLI), else (WSL fallback on) the one in WSL.
-- Second value: it is the WSL one. Third: it is the desktop app's bundled CLI. For `claude`, once the app's CLI has answered "logged out"
-- (`rt.claude_app_skip`), the WSL one is preferred over the app's when it exists.
function wslcli.cmd(name: string, id: string, args: { string }, extra_env: { string }?): ({ string }?, boolean, boolean)
	local bin = find_bin(name)
	local from_app = false
	local wsl_bin: string? = nil
	if not bin and name == "claude" and rt.claude_app_skip then
		wsl_bin = wslcli.bin(name, id)
	end
	if not bin and name == "claude" and wsl_bin == nil then
		bin = claude_app_bin()
		from_app = bin ~= nil
	end
	if bin then
		local argv = { bin }
		for _, arg in ipairs(args) do
			table.insert(argv, arg)
		end
		return argv, false, from_app
	end
	if not (name == "claude" and rt.claude_app_skip) then
		wsl_bin = wslcli.bin(name, id)
	end
	if wsl_bin then
		return wslcli.argv(wsl_bin, args, id, extra_env), true, false
	end
	return nil, false, false
end

function wslcli.claude(args: { string }?): ({ string }?, boolean, boolean)
	return wslcli.cmd("claude", "claude", args or CLAUDE_ARGS, { "TZ=UTC" })
end

function wslcli.claude_auth(): ({ string }?, boolean, boolean)
	return wslcli.cmd("claude", "claude", CLAUDE_AUTH_ARGS)
end

function wslcli.copilot(): ({ string }?, boolean, boolean)
	return wslcli.cmd("gh", "copilot", COPILOT_ARGS)
end

function wslcli.grok(): ({ string }?, boolean, boolean)
	return wslcli.cmd("grok", "grok", GROK_ARGS)
end

-- What runs `agy`: the Windows binary, else (WSL fallback on) the one in the WSL home. Second value: it is the WSL one.
function wslcli.agy(args: { string }?): ({ string }?, boolean)
	local argv, from_wsl = wslcli.cmd("agy", "agy", args or AGY_ARGS)
	return argv, from_wsl
end

-- Asks claude for the rate limits and parses stdout. `manual`: asked by Refresh. `text`: with `claude -p /usage`, after
-- the limits request (CLAUDE_LIMITS_ARGS) gave no windows.
local function poll_claude(manual: boolean?, text: boolean?)
	if rt.unloaded or rt.claude_in_flight or not detected.claude or (rt.claude_parked and not manual) then
		return
	end
	if not gate.enabled("claude") then
		return
	end
	local argv, from_wsl, from_app = wslcli.claude(if text then CLAUDE_ARGS else CLAUDE_LIMITS_ARGS)
	if not argv then
		return
	end

	-- Where a run came from, appended to the failure text.
	local function origin_of(app: boolean, wsl: boolean): string
		return if app then " (Claude app's CLI)" elseif wsl then " (WSL)" else ""
	end
	local origin = origin_of(from_app, from_wsl)

	-- A logout answer from the desktop app's CLI: with claude in WSL available, switch to it (until Refresh) instead of parking.
	local function expired_or_try_wsl(answered_by_app: boolean, run_origin: string, err_key: string, msg: string)
		if answered_by_app and not rt.claude_app_skip and wslcli.bin("claude", "claude") ~= nil then
			rt.claude_app_skip = true
			rt.claude_nosub_runs = 0
			rt.claude_in_flight = false
			tern.log.info("agent-quota: claude desktop app CLI not logged in; trying claude in WSL")
			poll_claude(manual)
			return
		end
		claude_expired(err_key, msg .. run_origin)
	end

	local function claude_fail(err_key: string, msg: string, run_origin: string)
		msg ..= run_origin
		local had = rt.last_claude_err
		set_claude_error(err_key, msg)
		local next_delay = if manual
			then rt.claude_delay_ms
			else math.min(rt.claude_delay_ms * 2, CLAUDE_BACKOFF_MAX_MS)
		if next_delay ~= rt.claude_delay_ms then
			rt.claude_delay_ms = next_delay
			tern.log.info(string.format("agent-quota: claude %s; next poll in %d s", msg, math.floor(rt.claude_delay_ms / 1000)))
		end
		schedule_claude()
		if had ~= err_key then
			refresh_ui()
		else
			refresh_quota_blocks()
		end
	end

	local function claude_nosub_or_fail(run_origin: string)
		rt.claude_nosub_runs += 1
		if rt.claude_nosub_runs >= 3 then
			park_claude("no_sub", "usage is only available for a Claude subscription login; parked until Refresh" .. run_origin, false)
			return
		end
		claude_fail("parse", "could not parse usage from claude output", run_origin)
	end

	-- Tells a logout apart from a non-subscription login; only `loggedIn` and `authMethod` are read.
	local function check_claude_auth()
		if not gate.enabled("claude") then
			return
		end
		local auth_argv, auth_from_wsl, auth_from_app = wslcli.claude_auth()
		if not auth_argv then
			claude_nosub_or_fail(origin)
			return
		end
		local auth_origin = origin_of(auth_from_app, auth_from_wsl)
		rt.claude_in_flight = true
		local auth_ok = pcall(tern.process.run, auth_argv, { timeout_ms = CLAUDE_AUTH_TIMEOUT_MS, cwd = home_dir() }, function(auth_res)
			rt.claude_in_flight = false
			if rt.unloaded or not detected.claude then
				return
			end
			-- WSL fallback turned off while this run was going: its answer is dropped.
			if auth_from_wsl and rt.wsl_root == nil then
				if rt.claude_delay_ms <= CLAUDE_POLL_MS then
					poll_claude(manual)
				else
					schedule_claude()
				end
				return
			end
			rt.claude_wsl = auth_from_wsl
			if not auth_res.timed_out and type(auth_res.stdout) == "string" and trim(auth_res.stdout) ~= "" then
				local info: any = decode_json_safe(auth_res.stdout)
				if type(info) == "table" then
					local logged_in, auth_method = info.loggedIn, info.authMethod
					if logged_in == false then
						expired_or_try_wsl(auth_from_app, auth_origin, "auth", "Claude Code not logged in")
						return
					elseif logged_in == true and type(auth_method) == "string" and auth_method ~= "claude.ai" then
						park_claude("no_sub", "usage is only available for a Claude subscription login; parked until Refresh" .. auth_origin, false)
						return
					end
				end
			end
			claude_nosub_or_fail(auth_origin)
		end)
		if not auth_ok then
			rt.claude_in_flight = false
			claude_nosub_or_fail(auth_origin)
		end
	end

	rt.claude_in_flight = true
	local ok, err = pcall(tern.process.run, argv, { timeout_ms = if text then CLAUDE_TIMEOUT_MS else CLAUDE_LIMITS_TIMEOUT_MS, cwd = home_dir(), env = if not from_wsl then { TZ = "UTC" } else nil, stdin = if text then nil else CLAUDE_LIMITS_REQUEST }, function(res)
		rt.claude_in_flight = false
		if rt.unloaded or not detected.claude then
			return
		end
		-- WSL fallback turned off while this run was going: its answer is dropped.
		if from_wsl and rt.wsl_root == nil then
			if rt.claude_delay_ms <= CLAUDE_POLL_MS then
				poll_claude(manual)
			else
				schedule_claude()
			end
			return
		end
		-- Where the last answer came from, kept even when it leaves no sample (a park clears `latest.claude`).
		rt.claude_wsl = from_wsl
		local five_hour: ClaudeWindow?, seven_day: ClaudeWindow?, scoped: { ScopedWindow } = nil, nil, {}
		if not res.timed_out and res.status == 0 then
			local parse = if text then parse_claude_output else parse_claude_limits
			five_hour, seven_day, scoped = parse(res.stdout or "")
		end
		if five_hour or seven_day then
			rt.claude_delay_ms = CLAUDE_POLL_MS
			rt.claude_nosub_runs = 0
			rt.claude_parked = false
			clear_claude_error()
			env.claude_seen()
			latest.claude = {
				ok = true,
				expired = false,
				five_hour = five_hour,
				seven_day = seven_day,
				scoped = scoped,
				observed_ms = now_epoch_ms(),
				wsl = if from_wsl then true else nil,
				app = if from_app then true else nil,
			}
			pcall(function()
				tern.kv.set(CLAUDE_KV_KEY, tern.json.encode(latest.claude))
			end)
			schedule_claude()
			refresh_ui()
			return
		end
		-- No windows from the limits request: the text command, which also tells logout, no subscription and failures apart.
		if not text then
			if not rt.claude_fallback_logged then
				rt.claude_fallback_logged = true
				local why = if res.timed_out then "timed out" elseif res.status ~= 0 then "exit status " .. tostring(res.status) else "no usable limits"
				tern.log.info("agent-quota: claude limits request: " .. why .. "; using /usage (logged once)")
			end
			poll_claude(manual, true)
			return
		end
		if res.timed_out then
			rt.claude_nosub_runs = 0
			claude_fail("timeout", string.format("claude timed out after %d s", CLAUDE_TIMEOUT_MS // 1000), origin)
			return
		end
		if res.status == 0 then
			local stdout = res.stdout or ""
			if is_claude_auth_error(res.stdout, res.stderr) then
				expired_or_try_wsl(from_app, origin, "auth", "Claude Code not logged in")
				return
			end
			if trim(stdout) ~= "" and not has_claude_sub_line(stdout) then
				check_claude_auth()
				return
			end
			rt.claude_nosub_runs = 0
			claude_fail("parse", "could not parse usage from claude output", origin)
			return
		end
		if is_claude_auth_error(res.stdout, res.stderr) then
			expired_or_try_wsl(from_app, origin, "auth", "Claude Code not logged in (exit " .. tostring(res.status) .. ")")
			return
		end
		rt.claude_nosub_runs = 0
		claude_fail("exit_" .. tostring(res.status), "claude failed (exit " .. tostring(res.status) .. ")", origin)
	end)
	if not ok then
		rt.claude_in_flight = false
		rt.claude_nosub_runs = 0
		claude_fail("spawn", "claude did not start (" .. links.err_line(err) .. ")", origin)
	end
end

-- Asks agy for usage and parses stdout. `text`: with `agy --print /usage`, after `agy usage --json` gave no usage.
local function poll_agy(text: boolean?)
	if rt.unloaded or rt.agy_in_flight or not detected.agy then
		return
	end
	-- Checked on every run, so agy stops at once when it leaves `enable` (or enters `disable`).
	if not gate.enabled("agy") then
		return
	end
	rt.agy_in_flight = true

	local argv, from_wsl = wslcli.agy(if text then AGY_ARGS else AGY_JSON_ARGS)
	if not argv then
		rt.agy_in_flight = false
		return
	end

	local timeout_ms = if text then AGY_TIMEOUT_MS else AGY_JSON_TIMEOUT_MS
	local ok, err = pcall(tern.process.run, argv, { timeout_ms = timeout_ms, cwd = if from_wsl then home_dir() else nil }, function(res)
		rt.agy_in_flight = false
		if rt.unloaded or not detected.agy then
			return
		end
		-- WSL fallback turned off while this run was going: its answer is dropped.
		if from_wsl and rt.wsl_root == nil then
			return
		end
		local parsed: AgySample? = nil
		if not res.timed_out and res.status == 0 then
			local stdout = res.stdout or ""
			parsed = if text then parse_agy(stdout, now_epoch_ms()) else parse_agy_json(stdout, now_epoch_ms())
		end
		if not parsed then
			if not text then
				if not rt.agy_fallback_logged then
					rt.agy_fallback_logged = true
					local why = if res.timed_out then "timed out" elseif res.status ~= 0 then "exit status " .. tostring(res.status) else "no usable usage"
					tern.log.info("agent-quota: agy usage --json: " .. why .. "; using --print /usage (logged once)")
				end
				poll_agy(true)
				return
			end
			if res.timed_out or res.status ~= 0 then
				polls.note("agy", AGY_POLL_MS, nil)
				set_agy_error(
					"proc_" .. tostring(res.status) .. "_" .. tostring(res.timed_out),
					string.format("command failed (status=%d, timed_out=%s)", res.status, tostring(res.timed_out))
				)
			else
				set_agy_error("empty_parse", "no usage rows parsed from stdout")
			end
			refresh_quota_blocks()
			return
		end

		clear_agy_error()
		parsed.wsl = if from_wsl then true else nil
		latest.agy = parsed
		polls.note("agy", AGY_POLL_MS, { ok = true, entries = parsed.entries, by_key = parsed.by_key, observed_ms = parsed.observed_ms, wsl = parsed.wsl })
		refresh_ui()
	end)

	if not ok then
		rt.agy_in_flight = false
		set_agy_error("spawn_err", "spawn failed: " .. links.err_line(err))
		refresh_quota_blocks()
	end
end

schedule_claude = function()
	if rt.unloaded or not detected.claude or rt.claude_parked then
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
env.bin_cache, env.CLAUDE_KV_KEY, env.find_bin, env.path_exists, env.poll_agy, env.poll_claude, env.restore_claude, env.schedule_agy, env.wsl_discover, env.wslcli = bin_cache, CLAUDE_KV_KEY, find_bin, path_exists, poll_agy, poll_claude, restore_claude, schedule_agy, wsl_discover, wslcli
end
