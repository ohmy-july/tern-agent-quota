--!strict
-- aq_subs.luau: subscription provider registry and polling; part of the host half, required once by host.luau.
type CreditFields = {
	balance: number?, -- remaining, in `currency`
	total: number?, -- purchased / limit the balance is part of
	currency: string?, -- "USD" (default) or "CNY"; every amount of the sample is in it
	used: number?,
	status: string?, -- key status; anything but "active" is a warning
	limit: number?, -- spending limit, shown as-is
	note: string?, -- short qualifier, e.g. "key limit"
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
return function(env: any)
local BUILTIN_PROVIDERS, cancel_timer, clamp, command_runs, command_values, config_warn, credit_state, decode_json_safe, drop_credit, FETCH_TIMEOUT_MS, find_bin, find_key = env.BUILTIN_PROVIDERS, env.cancel_timer, env.clamp, env.command_runs, env.command_values, env.config_warn, env.credit_state, env.decode_json_safe, env.drop_credit, env.FETCH_TIMEOUT_MS, env.find_bin, env.find_key
local gate, home_dir, KEYCHAIN_TIMEOUT_MS, kv_api_key, kv_get, kv_set, load_config, login_file, lookup, name_set, now_epoch_ms, num = env.gate, env.home_dir, env.KEYCHAIN_TIMEOUT_MS, env.kv_api_key, env.kv_get, env.kv_set, env.load_config, env.login_file, env.lookup, env.name_set, env.now_epoch_ms, env.num
local parse_iso_ms, path_exists, PLATFORM, polls, read_env_files, read_file_safe, refresh_quota_blocks, refresh_ui, rt, run_key_command, set_credit_key, trim = env.parse_iso_ms, env.path_exists, env.PLATFORM, env.polls, env.read_env_files, env.read_file_safe, env.refresh_quota_blocks, env.refresh_ui, env.rt, env.run_key_command, env.set_credit_key, env.trim
local warn_once, wsl_apply, WSL_GH_HOSTS_REL, wsl_path, wslcli = env.warn_once, env.wsl_apply, env.WSL_GH_HOSTS_REL, env.wsl_path, env.wslcli
-- === Subscription providers (registry) ===
-- Coding-plan subscriptions beyond Claude and agy. Each entry: how it is found (cheap stat checks in `detect`,
-- or API key names in `env` resolved like the credit keys), and `fetch`, which asks the vendor once and answers
-- with a SubOutcome. Polling, backoff, the card section, the block card, the bar and the history are generic.
-- Credentials owned by other tools are only read: never written, never refreshed. An expired token shows
-- "Login expired" until that tool signs in again. Tokens go only to the vendor's fixed host, via tern.fetch
-- headers (never argv, log lines or card text).

local SUB_POLL_MS = 300 * 1000
local SUB_BACKOFF_MAX_MS = 900 * 1000
-- A login without the subscription is asked again only this often (and on Refresh).
local SUB_NONE_POLL_MS = 1800 * 1000

-- `off`: sources not turned on (not in `enable`, in `disable`, or taken by a custom balance provider with the same
-- id), set each detection pass. `seen`: sources that have answered with numbers on this machine (kv, survives
-- reloads). `gh_block`: why `gh auth token` gave nothing, in memory until Refresh, so it is not asked again.
local subs_cfg: { off: { [string]: boolean }, seen: { [string]: boolean }, gh_none_key: string, seen_key: string, gh_block: string? } = {
	off = {},
	seen = {},
	gh_none_key = "copilot_gh_none",
	seen_key = "sub_seen",
	gh_block = nil,
}
env.claude_seen = function()
	if not subs_cfg.seen.claude then
		subs_cfg.seen.claude = true
		kv_set(subs_cfg.seen_key, subs_cfg.seen)
	end
end
do
	-- Keys of earlier versions: a remembered `disable` list and a failed gh Keychain read. Never read again.
	kv_set("disable_last", nil)
	kv_set("copilot_gh_keychain_failed", nil)
	local v = kv_get(subs_cfg.seen_key)
	if type(v) == "table" then
		for id, flag in pairs(v) do
			if type(id) == "string" and flag == true then
				subs_cfg.seen[id] = true
			end
		end
	end
end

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

-- kind: "ok" (windows), "none" (no subscription on this login: the section hides),
-- "expired" (sign in again), "error" (`err` is a short, secret-free reason; `transient` backs off), "pending" (a
-- symlinked login file is still being resolved: no outcome; links.settle asks again).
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

type SubState = {
	key: string?,
	sample: SubSample?,
	timer: TimerHandle?,
	in_flight: boolean,
	delay_ms: number,
	hidden: boolean, -- true until the vendor answers with a subscription
	last_err: string?,
	last_msg: string?,
	wsl: boolean?, -- the last numbers shown came from the WSL home (kept when a later answer drops the sample)
}

-- The registry and its fetchers. Inside a block: a Luau function has at most 200 locals.
local SUB_PROVIDERS: { SubProvider } = {}
-- The running `codex app-server`, stopped on unload.
local codex_proc: { child: any, wsl: boolean? } = { child = nil, wsl = nil }
local stop_child: (child: any) -> ()
do
local CODEX_TIMEOUT_MS = 20000
local CODEX_KILL_GRACE_MS = 3000

local function window_label_for_mins(mins: number): string
	local m = math.floor(mins + 0.5)
	if m > 0 and m % 1440 == 0 then
		return string.format("%dd", m // 1440)
	elseif m > 0 and m % 60 == 0 then
		return string.format("%dh", m // 60)
	end
	return string.format("%dm", math.max(m, 0))
end

-- Epoch seconds or milliseconds (both appear in these APIs) to milliseconds.
local function epoch_ms(v: any): number?
	local n = num(v)
	if n == nil or n <= 0 then
		return nil
	end
	return if n < 1e12 then n * 1000 else n
end

local function time_ms(v: any): number?
	if type(v) == "string" then
		local iso = parse_iso_ms(v)
		if iso then
			return iso
		end
		-- GitHub sends a date-only reset; it rolls over at 00:00 UTC.
		if string.match(v, "^%d%d%d%d%-%d%d%-%d%d$") then
			return parse_iso_ms(v .. "T00:00:00Z")
		end
	end
	return epoch_ms(v)
end

local function pct_window(label: string, used_pct: number, resets_at_ms: number?, len_ms: number?, blocking: boolean?): Window
	return { label = label, used_pct = clamp(used_pct, 0, 100), resets_at_ms = resets_at_ms, len_ms = len_ms, blocking = blocking }
end

-- The common answer handling: nil for a 2xx with a JSON body (returned second), else the outcome.
local function http_outcome(res: FetchResult): (SubOutcome?, any)
	if res.error then
		return { kind = "error", err = "fetch failed: " .. tostring(res.error), transient = true }, nil
	end
	if res.status == 429 or res.status >= 500 then
		return { kind = "error", err = "HTTP " .. tostring(res.status), transient = true }, nil
	end
	if res.status == 401 then
		return { kind = "expired", err = "HTTP 401" }, nil
	end
	if res.status < 200 or res.status >= 300 then
		return { kind = "error", err = "HTTP " .. tostring(res.status) }, nil
	end
	local body = decode_json_safe(res.body)
	if body == nil then
		return { kind = "error", err = "response is not JSON" }, nil
	end
	return nil, body
end

local function sub_fetch(id: string, url: string, opts: { [string]: any }, done: (SubOutcome) -> (), parse: (any) -> SubOutcome)
	if not gate.enabled(id) then
		done({ kind = "none" })
		return
	end
	opts.timeout_ms = FETCH_TIMEOUT_MS
	local ok = pcall(tern.fetch, url, opts, function(res: FetchResult)
		local out, body = http_outcome(res)
		if out then
			done(out)
			return
		end
		local ok_parse, parsed = pcall(parse, body)
		done(if ok_parse then parsed else { kind = "error", err = "unexpected response shape" })
	end)
	if not ok then
		-- The raised message may quote a header, so it is not passed on.
		done({ kind = "error", err = "request rejected by tern.fetch" })
	end
end

-- --- Codex: `codex app-server` (stdio JSON-RPC), the same rate limits the Codex CLI shows ---

local function codex_home(): string?
	local env_home = tern.getenv("CODEX_HOME")
	if type(env_home) == "string" and env_home ~= "" then
		return env_home
	end
	local home = home_dir()
	return if home then home .. PLATFORM.codex_home_rel else nil
end

-- One rate-limit bucket's windows; `prefix` names the bucket when there are several.
local function codex_bucket_windows(b: any, prefix: string?, blocking: boolean, out: { Window })
	-- Indexed, not ipairs: a bucket may have only `secondary` (ipairs would stop at the missing `primary`).
	for _, key in ipairs({ "primary", "secondary" }) do
		local w = b[key]
		if type(w) == "table" and type(w.usedPercent) == "number" then
			local mins = num(w.windowDurationMins)
			local label = if mins then window_label_for_mins(mins) else "limit"
			if prefix then
				label = prefix .. " " .. label
			end
			table.insert(out, pct_window(label, w.usedPercent, epoch_ms(w.resetsAt), if mins then mins * 60000 else nil, blocking))
		end
	end
end

local function parse_codex_reply(msg: any): SubOutcome
	local r = msg.result
	if type(r) ~= "table" then
		-- Codex's own wording is matched but never shown or logged.
		local e: any = if type(msg.error) == "table" then msg.error else {}
		local text = if type(e.message) == "string" then string.lower(e.message) else ""
		local code = num(e.code)
		-- Not signed in with ChatGPT (e.g. an API-key login): no plan limits, the section hides.
		if code == -32600 and string.find(text, "authentication required", 1, true) then
			return { kind = "none" }
		end
		-- The CLI reached its backend and failed: keep the last numbers and retry later.
		if string.find(text, "failed to fetch", 1, true) then
			if string.find(text, "%f[%d]401%f[%D]") then
				return { kind = "expired", err = "ChatGPT sign-in rejected" }
			end
			return { kind = "error", err = "rate limit lookup failed (network or server)", transient = true }
		end
		return { kind = "error", err = "app-server answered with an error" .. (if code then " (code " .. tostring(code) .. ")" else "") }
	end
	local default: any = if type(r.rateLimits) == "table" then r.rateLimits else nil
	local buckets: { any } = {}
	if type(r.rateLimitsByLimitId) == "table" then
		local ids: { string } = {}
		for id, b in pairs(r.rateLimitsByLimitId) do
			if type(id) == "string" and type(b) == "table" then
				table.insert(ids, id)
			end
		end
		table.sort(ids)
		local default_id = if default and type(default.limitId) == "string" then default.limitId else nil
		if default_id and r.rateLimitsByLimitId[default_id] then
			table.insert(buckets, r.rateLimitsByLimitId[default_id])
		end
		for _, id in ipairs(ids) do
			if id ~= default_id then
				table.insert(buckets, r.rateLimitsByLimitId[id])
			end
		end
	end
	if #buckets == 0 and default then
		buckets = { default }
	end
	local windows: { Window } = {}
	for i, b in ipairs(buckets) do
		local prefix: string? = nil
		if #buckets > 1 then
			prefix = if type(b.limitName) == "string" and b.limitName ~= "" then b.limitName elseif type(b.limitId) == "string" then b.limitId else "limit " .. tostring(i)
		end
		-- Only the account's main bucket stops Codex when spent.
		codex_bucket_windows(b, prefix, i == 1, windows)
	end
	if #windows == 0 then
		return { kind = "none" }
	end
	local plan_src: any = default or buckets[1]
	return {
		kind = "ok",
		windows = windows,
		blocked = r.ordinaryUsageAllowed == false,
		plan = if type(plan_src.planType) == "string" then plan_src.planType else nil,
	}
end

stop_child = function(child: any)
	pcall(function()
		child:close_stdin()
	end)
	pcall(function()
		child:kill()
	end)
end

-- What runs `codex app-server`: a CLI that is found, in Windows or (WSL fallback on) in the WSL home, preferring one
-- with a login file (`auth.json`, only checked to exist) and Windows over WSL. A CLI without a login still counts: its
-- own answer ("authentication required") then hides the section, as for an API-key login. Second value: it is the WSL one.
function wslcli.codex(): ({ string }?, boolean)
	local bin = find_bin("codex")
	local dir = codex_home()
	local win_login = bin ~= nil and dir ~= nil and path_exists(dir .. "/auth.json")
	local linux_bin = wslcli.bin("codex", "codex")
	local auth = wsl_path("/.codex/auth.json", "codex")
	local wsl_login = linux_bin ~= nil and auth ~= nil and path_exists(auth)
	if win_login or (bin ~= nil and not wsl_login) then
		return { bin :: string, "app-server" }, false
	end
	if linux_bin ~= nil then
		return wslcli.argv(linux_bin, { "app-server" }, "codex"), true
	end
	return nil, false
end

-- Codex answers only while its stdin stays open, so it is spawned, asked, and stopped once the answer (id 2)
-- is in. The plugin never reads ~/.codex/auth.json; app-server uses the CLI's own login.
local function fetch_codex(_key: string?, done: (SubOutcome) -> ())
	if not gate.enabled("codex") then
		done({ kind = "none" })
		return
	end
	local argv, from_wsl = wslcli.codex()
	if not argv then
		done({ kind = "none" })
		return
	end
	local finished = false
	local exited = false
	local child: any = nil
	local guard: TimerHandle? = nil
	local function finish(out: SubOutcome)
		if finished then
			return
		end
		finished = true
		cancel_timer(guard)
		guard = nil
		if from_wsl then
			out.wsl = true
		end
		local c = child
		if c and not exited then
			stop_child(c)
			tern.timer(CODEX_KILL_GRACE_MS, function()
				if not exited then
					pcall(function()
						c:kill("kill")
					end)
				end
			end)
		end
		done(out)
	end
	local ok, res = pcall(tern.process.spawn, argv, {
		cwd = home_dir(),
		-- Lines carry account details: they are parsed, never logged.
		stdout = function(line: string)
			if finished then
				return
			end
			local ok_dec, msg = pcall(tern.json.decode, line)
			if ok_dec and type(msg) == "table" and msg.id == 2 and msg.method == nil then
				finish(parse_codex_reply(msg))
			end
		end,
		stderr = function(_line: string) end,
		exit = function(r: any)
			exited = true
			if codex_proc.child == child then
				codex_proc.child = nil
			end
			finish({ kind = "error", err = "app-server ended before answering (status " .. tostring(r.status) .. ")" })
		end,
	})
	if not ok then
		done({ kind = "error", err = "could not start codex app-server" })
		return
	end
	child = res
	codex_proc.child = res
	codex_proc.wsl = from_wsl
	guard = tern.timer(CODEX_TIMEOUT_MS, function()
		guard = nil
		finish({ kind = "error", err = "app-server did not answer in time", transient = true })
	end)
	local requests = {
		{ id = 1, method = "initialize", params = { clientInfo = { name = "agent-quota", version = "0.1" } } },
		{ method = "initialized" },
		{ id = 2, method = "account/rateLimits/read" },
	}
	local ok_write = pcall(function()
		for _, m in ipairs(requests) do
			res:write(tern.json.encode(m) .. "\n")
		end
	end)
	if not ok_write then
		finish({ kind = "error", err = "could not write to codex app-server" })
	end
end

-- --- GitHub Copilot: api.github.com/copilot_internal/user with an existing GitHub login ---

local COPILOT_USAGE_URL = "https://api.github.com/copilot_internal/user"

-- Copilot editor plugins: { "github.com" | "github.com:<client>": { oauth_token } }.
local function copilot_editor_token(text: string): string?
	local obj = decode_json_safe(text)
	if type(obj) ~= "table" then
		return nil
	end
	local keys: { string } = {}
	for k in pairs(obj) do
		if type(k) == "string" and (k == "github.com" or string.sub(k, 1, 11) == "github.com:") then
			table.insert(keys, k)
		end
	end
	table.sort(keys)
	for _, k in ipairs(keys) do
		local e = obj[k]
		if type(e) == "table" and type(e.oauth_token) == "string" and e.oauth_token ~= "" then
			return e.oauth_token
		end
	end
	return nil
end

-- GitHub CLI hosts.yml, github.com only: (user, oauth_token). Newer gh keeps the token in the Keychain.
-- Only keys directly under `github.com:` count (not `users.<name>.oauth_token`).
local function gh_host(text: string): (string?, string?)
	local in_github = false
	local base: number? = nil
	local user: string?, token: string? = nil, nil
	for raw in string.gmatch(text, "[^\n]+") do
		local line = string.gsub(raw, "\r$", "")
		local t = trim(line)
		local indent = #(string.match(line, "^(%s*)") or "")
		if t ~= "" and string.sub(t, 1, 1) ~= "#" then
			if indent == 0 then
				in_github = t == "github.com:"
				base = nil
			elseif in_github and base == nil then
				base = indent
			end
			if in_github and indent > 0 and indent == base then
				local u = string.match(t, "^user:%s*(.-)%s*$")
				if u then
					u = string.gsub(u, "^[\"']", "")
					u = string.gsub(u, "[\"']$", "")
					if string.match(u, "^[%w%-_]+$") then
						user = u
					end
				end
				local tok = string.match(t, "^oauth_token:%s*(.-)%s*$")
				if tok and token == nil then
					tok = string.gsub(tok, "^[\"']", "")
					tok = string.gsub(tok, "[\"']$", "")
					if tok ~= "" then
						token = tok
					end
				end
			end
		end
	end
	return user, token
end

-- GitHub CLI hosts.yml candidates, best first (empty without a home).
local function gh_hosts_paths(): { string }
	local home = home_dir()
	return if home then PLATFORM.gh_hosts(home) else {}
end

-- The hosts.yml to read, and whether it is the WSL home's: the first Windows candidate that exists; with none of
-- them and a `wsl` setting, the WSL one if it exists; else the best Windows one.
local function gh_hosts_path(): (string?, boolean)
	local path, from_wsl = login_file(gh_hosts_paths(), WSL_GH_HOSTS_REL, "copilot")
	return path, from_wsl
end

-- The Copilot editor plugins' token files (apps.json, hosts.json) first, then the GitHub CLI's hosts.yml candidates.
local function copilot_paths(): { string }
	local home = home_dir()
	if not home then
		return {}
	end
	local out: { string } = {}
	for _, rel in ipairs(PLATFORM.copilot_editor_rels) do
		table.insert(out, home .. rel)
	end
	for _, p in ipairs(gh_hosts_paths()) do
		table.insert(out, p)
	end
	return out
end

local function copilot_window(label: string, snap: any, reset_ms: number?): Window?
	if type(snap) ~= "table" or snap.unlimited == true then
		return nil
	end
	local ent = num(snap.entitlement)
	local rem = num(snap.remaining)
	if ent == -1 or rem == -1 or ent == 0 then
		return nil -- unlimited lanes and token-billing placeholders carry no personal allowance
	end
	if ent and rem and ent > 0 and rem >= 0 and rem <= ent then
		return pct_window(label, (ent - rem) / ent * 100, reset_ms, nil, nil)
	end
	local left = num(snap.percent_remaining)
	if left then
		return pct_window(label, 100 - left, reset_ms, nil, nil)
	end
	return nil
end

local function parse_copilot(body: any): SubOutcome
	if type(body) ~= "table" then
		return { kind = "error", err = "unexpected response shape" }
	end
	local reset_ms = time_ms(body.quota_reset_date) or time_ms(body.limited_user_reset_date)
	local windows: { Window } = {}
	local snaps = if type(body.quota_snapshots) == "table" then body.quota_snapshots else {}
	for _, pair in ipairs({ { "premium_interactions", "Premium" }, { "chat", "Chat" }, { "completions", "Completions" } }) do
		local w = copilot_window(pair[2], snaps[pair[1]], reset_ms)
		if w then
			table.insert(windows, w)
		end
	end
	if #windows == 0 then
		local limited = if type(body.limited_user_quotas) == "table" then body.limited_user_quotas else {}
		local monthly = if type(body.monthly_quotas) == "table" then body.monthly_quotas else {}
		for _, pair in ipairs({ { "chat", "Chat" }, { "completions", "Completions" } }) do
			local lim = num(monthly[pair[1]])
			local rem = num(limited[pair[1]])
			if lim and rem and lim > 0 then
				table.insert(windows, pct_window(pair[2], (lim - rem) / lim * 100, reset_ms, nil, nil))
			end
		end
	end
	-- No Copilot, an ended subscription or an unlimited/organisation lane: nothing personal to meter.
	if #windows == 0 then
		return { kind = "none" }
	end
	return { kind = "ok", windows = windows, plan = if type(body.copilot_plan) == "string" then body.copilot_plan else nil }
end

-- The Copilot editor plugins' token (apps.json, then hosts.json), if any, and whether a read is pending.
local function copilot_editor_file_token(): (string?, boolean)
	if not gate.enabled("copilot") then
		return nil, false
	end
	local paths = copilot_paths()
	for i = 1, #PLATFORM.copilot_editor_rels do
		if paths[i] then
			local text, _, pending = read_file_safe(paths[i])
			if pending then
				return nil, true
			end
			local tok = if text then copilot_editor_token(text) else nil
			if tok then
				return tok, false
			end
		end
	end
	return nil, false
end

-- What identifies the GitHub CLI login without its token: the user and the size and a checksum of hosts.yml
-- with any `oauth_token` line left out. Stored with a "no Copilot" answer, so the gh token is not read
-- (Keychain) or sent again until Refresh or a change to hosts.yml.
local function gh_signature(text: string, user: string?): string
	local sum, n = 0, 0
	for raw in string.gmatch(text, "[^\n]+") do
		if not string.find(raw, "oauth_token", 1, true) then
			for i = 1, #raw do
				sum = (sum * 31 + string.byte(raw, i)) % 2147483647
			end
			n += #raw + 1
		end
	end
	return string.format("%s:%d:%d", user or "", n, sum)
end

-- The GitHub CLI's token: hosts.yml, else what `gh auth token` prints (newer gh keeps it in the system keyring;
-- gh reads it there itself, so the plugin never touches gh's Keychain item). The output goes to the pipe only: never
-- logged, shown or stored. `done(token, signature, failed)`; no token when the remembered "no Copilot" signature
-- still matches. gh missing, not signed in, timed out or failing: no token, and gh is not asked again until Refresh.
-- `done`'s fourth argument is true for a token read from the WSL home's hosts.yml; that file is never followed by
-- `gh auth token` (that would be the Windows login, not the WSL one). The fifth is true while a symlinked hosts.yml
-- is still being resolved.
local function copilot_gh_token(done: (string?, string?, string?, boolean?, boolean?) -> ())
	if not gate.enabled("copilot") then
		done(nil, nil)
		return
	end
	local path, from_wsl = gh_hosts_path()
	local yml: string?, pending = nil, false
	if path then
		local text, _, waits = read_file_safe(path)
		yml, pending = text, waits
	end
	if pending then
		done(nil, nil, nil, nil, true)
		return
	end
	if not yml then
		done(nil, nil)
		return
	end
	local user, tok = gh_host(yml)
	local sig = gh_signature(yml, user)
	local remembered = kv_get(subs_cfg.gh_none_key)
	if remembered == sig then
		done(nil, nil)
		return
	end
	if tok then
		done(tok, sig, nil, from_wsl)
		return
	end
	if not user or from_wsl then
		done(nil, nil)
		return
	end
	if subs_cfg.gh_block then
		-- "not signed in" is no fallback at all; anything else is a failure that keeps the numbers.
		done(nil, nil, if subs_cfg.gh_block == "not signed in" then nil else subs_cfg.gh_block)
		return
	end
	local bin = find_bin("gh")
	if not bin then
		subs_cfg.gh_block = "not signed in"
		done(nil, nil)
		return
	end
	local argv = { bin, "auth", "token", "--hostname", "github.com" }
	local ok = pcall(tern.process.run, argv, { timeout_ms = KEYCHAIN_TIMEOUT_MS }, function(res)
		local raw = if res.status == 0 and not res.timed_out then trim(res.stdout) else ""
		if raw ~= "" and not string.find(raw, "%s") then
			done(raw, sig)
			return
		end
		-- gh's own wording is matched, never shown or logged.
		local err = string.lower(res.stderr or "")
		if res.timed_out then
			subs_cfg.gh_block = "gh auth token timed out"
		elseif string.find(err, "no oauth token", 1, true) or string.find(err, "not logged in", 1, true) then
			subs_cfg.gh_block = "not signed in"
			done(nil, nil)
			return
		else
			subs_cfg.gh_block = "gh auth token failed (status " .. tostring(res.status) .. ")"
		end
		done(nil, nil, subs_cfg.gh_block)
	end)
	if not ok then
		subs_cfg.gh_block = "gh could not be started"
		done(nil, nil, subs_cfg.gh_block)
	end
end

local function ask_copilot(tok: string, done: (SubOutcome) -> ())
	sub_fetch("copilot", COPILOT_USAGE_URL, {
		headers = {
			["Authorization"] = "token " .. tok,
			["Accept"] = "application/json",
			["Editor-Version"] = "vscode/1.96.2",
			["Editor-Plugin-Version"] = "copilot-chat/0.26.7",
			["User-Agent"] = "GitHubCopilotChat/0.26.7",
			["X-Github-Api-Version"] = "2025-04-01",
		},
	}, function(out)
		-- 403/404 usually mean the login has no Copilot; after earlier numbers they count as a failure.
		if out.kind == "error" and (out.err == "HTTP 403" or out.err == "HTTP 404") then
			done({ kind = "none", soft = true, err = out.err })
		else
			done(out)
		end
	end, parse_copilot)
end

-- The editor plugin's token first; when it is missing or rejected (401), the GitHub CLI's.
local function fetch_copilot(_key: string?, done: (SubOutcome) -> ())
	if not gate.enabled("copilot") then
		done({ kind = "none" })
		return
	end
	local function with_gh(fallback: SubOutcome)
		copilot_gh_token(function(tok, sig, failed, from_wsl, pending)
			if pending then
				done({ kind = "pending" })
				return
			elseif failed and fallback.kind == "expired" then
				-- The editor token was rejected: say so, whatever happened to the gh fallback.
				done(fallback)
				return
			elseif failed then
				-- Not "no Copilot": keep the numbers (an error), gh is not asked again until Refresh.
				done({ kind = "error", err = "GitHub CLI: " .. failed })
				return
			elseif not tok then
				done(fallback)
				return
			end
			ask_copilot(tok, function(out)
				if from_wsl then
					out.wsl = true
				end
				if out.kind == "none" then
					-- A "no Copilot" answer for gh is remembered (unless it is a soft one after earlier numbers)...
					if not (out.soft and subs_cfg.seen.copilot) then
						out.remember = sig
					end
					-- ...but after the editor token was rejected, the source still reports that expiry.
					if fallback.kind == "expired" then
						if out.remember then
							kv_set(subs_cfg.gh_none_key, out.remember)
						end
						done(fallback)
						return
					end
				end
				done(out)
			end)
		end)
	end
	local editor, pending = copilot_editor_file_token()
	if pending then
		done({ kind = "pending" })
		return
	elseif not editor then
		with_gh({ kind = "none" })
		return
	end
	ask_copilot(editor, function(out)
		if out.kind == "expired" then
			with_gh(out)
		else
			done(out)
		end
	end)
end

-- --- Gemini CLI: Code Assist quota with the CLI's own OAuth token (~/.gemini/oauth_creds.json) ---

local GEMINI_LOAD_URL = "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
local GEMINI_QUOTA_URL = "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota"

-- The OAuth file and whether it is the WSL home's: the Windows file if it exists; else, with a `wsl` setting, the WSL
-- one if it exists; else the Windows path (nil without a home).
local function gemini_creds_path(): (string?, boolean)
	local home = home_dir()
	local path, from_wsl = login_file(if home then { home .. PLATFORM.gemini_creds_rel } else {}, PLATFORM.gemini_creds_rel, "gemini")
	return path, from_wsl
end

local function parse_gemini(body: any): SubOutcome
	if type(body) ~= "table" or type(body.buckets) ~= "table" then
		return { kind = "none" }
	end
	-- One row per model: its tightest bucket.
	local by_model: { [string]: { rem: number, reset: number? } } = {}
	for _, b: any in ipairs(body.buckets) do
		if type(b) == "table" and type(b.modelId) == "string" and b.modelId ~= "" then
			local rem = num(b.remainingFraction)
			if rem and rem >= 0 and rem <= 1 then
				local cur = by_model[b.modelId]
				if not cur or rem < cur.rem then
					by_model[b.modelId] = { rem = rem, reset = time_ms(b.resetTime) }
				end
			end
		end
	end
	local names: { string } = {}
	for name in pairs(by_model) do
		table.insert(names, name)
	end
	if #names == 0 then
		return { kind = "none" }
	end
	table.sort(names)
	local windows: { Window } = {}
	for _, name in ipairs(names) do
		local m = by_model[name]
		table.insert(windows, pct_window(name, (1 - m.rem) * 100, m.reset, nil, nil))
	end
	return { kind = "ok", windows = windows }
end

local function fetch_gemini(_key: string?, finish: (SubOutcome) -> ())
	if not gate.enabled("gemini") then
		finish({ kind = "none" })
		return
	end
	local path, from_wsl = gemini_creds_path()
	local function done(out: SubOutcome)
		if from_wsl then
			out.wsl = true
		end
		finish(out)
	end
	local text: string?, pending = nil, false
	if path then
		local raw, _, waits = read_file_safe(path)
		text, pending = raw, waits
	end
	if pending then
		finish({ kind = "pending" })
		return
	end
	local creds = if text then decode_json_safe(text) else nil
	-- Decode errors are not passed on: their text could quote the file.
	if type(creds) ~= "table" or type(creds.access_token) ~= "string" or creds.access_token == "" then
		done({ kind = "expired", err = "no usable token in Gemini CLI credentials" })
		return
	end
	local expiry = num(creds.expiry_date)
	if expiry then
		local expiry_s = if expiry >= 1e11 then expiry / 1000 else expiry
		-- Gemini CLI renews its own token while it runs; the plugin never refreshes it.
		if expiry_s <= os.time() + 60 then
			done({ kind = "expired", err = "Gemini CLI token expired (renews when gemini runs)" })
			return
		end
	end
	local headers = { ["Authorization"] = "Bearer " .. creds.access_token, ["Content-Type"] = "application/json" }
	local function quota(project: string?)
		sub_fetch("gemini", GEMINI_QUOTA_URL, {
			method = "POST",
			headers = headers,
			body = if project then tern.json.encode({ project = project }) else "{}",
		}, function(out)
			if out.kind == "error" and (out.err == "HTTP 403" or out.err == "HTTP 404") then
				done({ kind = "none" })
			else
				done(out)
			end
		end, parse_gemini)
	end
	local ok = pcall(tern.fetch, GEMINI_LOAD_URL, {
		method = "POST",
		headers = headers,
		body = tern.json.encode({ metadata = { ideType = "GEMINI_CLI", pluginType = "GEMINI" } }),
		timeout_ms = FETCH_TIMEOUT_MS,
	}, function(res: FetchResult)
		if res.status == 401 then
			done({ kind = "expired", err = "HTTP 401" })
			return
		end
		local project: string? = nil
		local body = if not res.error and res.status >= 200 and res.status < 300 then decode_json_safe(res.body) else nil
		if type(body) == "table" then
			local p = body.cloudaicompanionProject or body.cloudAiCompanionProject
			if type(p) == "table" then
				p = p.id
			end
			if type(p) == "string" and string.match(p, "^[%w%-]+$") then
				project = p
			end
		end
		-- The project only selects the quota lane; the quota call decides whether there is one.
		quota(project)
	end)
	if not ok then
		done({ kind = "error", err = "request rejected by tern.fetch" })
	end
end

-- --- Kimi Code: api.kimi.com/coding/v1/usages with a Kimi Code API key ---

local function kimi_window_label(w: any): string?
	if type(w) ~= "table" then
		return nil
	end
	local d = num(w.duration)
	local unit = if type(w.timeUnit) == "string" then string.upper(w.timeUnit) else ""
	if not d or d <= 0 then
		return nil
	end
	if string.find(unit, "MINUTE", 1, true) then
		return window_label_for_mins(d)
	elseif string.find(unit, "HOUR", 1, true) then
		return window_label_for_mins(d * 60)
	elseif string.find(unit, "DAY", 1, true) then
		return window_label_for_mins(d * 1440)
	end
	return nil
end

local function kimi_reset(d: any): number?
	for _, k in ipairs({ "resetTime", "resetAt", "reset_time", "reset_at" }) do
		local v = time_ms(d[k])
		if v then
			return v
		end
	end
	return nil
end

local function kimi_detail(label: string, d: any, len_ms: number?): Window?
	if type(d) ~= "table" then
		return nil
	end
	local limit = num(d.limit)
	local used = num(d.used)
	local rem = num(d.remaining)
	if used == nil and rem ~= nil and limit ~= nil then
		used = limit - rem
	end
	if not limit or limit <= 0 or used == nil then
		return nil
	end
	return pct_window(label, used / limit * 100, kimi_reset(d), len_ms, true)
end

local function parse_kimi(body: any): SubOutcome
	if type(body) ~= "table" then
		return { kind = "error", err = "unexpected response shape" }
	end
	local windows: { Window } = {}
	if type(body.limits) == "table" then
		for i, item: any in ipairs(body.limits) do
			if type(item) == "table" then
				local label = kimi_window_label(item.window) or ("Limit " .. tostring(i))
				local d = if type(item.detail) == "table" then item.detail else item
				local mins = if type(item.window) == "table" then num(item.window.duration) else nil
				local w = kimi_detail(label, d, nil)
				if w then
					if mins and string.find(string.upper(tostring(item.window.timeUnit)), "MINUTE", 1, true) then
						w.len_ms = mins * 60000
					end
					table.insert(windows, w)
				end
			end
		end
	end
	-- The plan's weekly request quota.
	local weekly = kimi_detail("7d", body.usage, 7 * 86400 * 1000)
	if weekly then
		table.insert(windows, weekly)
	end
	if type(body.usages) == "table" and not body.usages[1] then
		local keys: { string } = {}
		for k in pairs(body.usages) do
			if type(k) == "string" and k ~= "limit_5h" then
				table.insert(keys, k)
			end
		end
		table.sort(keys)
		for _, k in ipairs(keys) do
			local v = body.usages[k]
			local ratio = if type(v) == "table" then num(v.used_ratio) else nil
			if ratio then
				local label = if k == "limit_month_total" then "Monthly total" elseif k == "limit_month_code" then "Monthly code" else k
				table.insert(windows, pct_window(label, ratio * 100, kimi_reset(v), nil, nil))
			end
		end
	end
	-- `{}`: the key has no Kimi Code plan.
	if #windows == 0 then
		return { kind = "none" }
	end
	return { kind = "ok", windows = windows }
end

local function fetch_kimi(key: string?, done: (SubOutcome) -> ())
	if not key then
		done({ kind = "none" })
		return
	end
	sub_fetch("kimi", "https://api.kimi.com/coding/v1/usages", {
		headers = { ["Authorization"] = "Bearer " .. key, ["Accept"] = "application/json" },
	}, done, parse_kimi)
end

-- --- Z.ai GLM Coding Plan: api.z.ai/api/monitor/usage/quota/limit with a z.ai API key ---

-- Only the units both reference implementations agree on (3 = hours, 6 = weeks) name a window.
local function zai_window(unit: number?, count: number?): (string?, number?)
	local n = if count and count > 0 then count else 1
	if unit == 3 then
		return window_label_for_mins(n * 60), n * 3600 * 1000
	elseif unit == 6 then
		return window_label_for_mins(n * 10080), n * 7 * 86400 * 1000
	end
	return nil, nil
end

local function parse_zai(body: any): SubOutcome
	if type(body) ~= "table" then
		return { kind = "error", err = "unexpected response shape" }
	end
	if body.success ~= true then
		local msg = if type(body.msg) == "string" then string.lower(body.msg) else ""
		-- `{ code = 500, msg = "当前用户不存在coding plan" }`: the key has no Coding Plan.
		if string.find(msg, "coding plan", 1, true) or string.find(msg, "coding%s*plan") then
			return { kind = "none" }
		end
		return { kind = "error", err = "quota API code " .. tostring(body.code) }
	end
	local data = if type(body.data) == "table" then body.data else {}
	local limits = if type(data.limits) == "table" then data.limits else {}
	local windows: { Window } = {}
	for _, l: any in ipairs(limits) do
		if type(l) == "table" and (l.type == "TOKENS_LIMIT" or l.type == "CREDIT_LIMIT" or l.type == "TIME_LIMIT") then
			local total = num(l.usage)
			local cur = num(l.currentValue)
			local rem = num(l.remaining)
			local pct = num(l.percentage)
			if total and total > 0 and cur == nil and rem ~= nil then
				cur = total - rem
			end
			if total and total > 0 and cur ~= nil then
				pct = cur / total * 100
			end
			if pct then
				local label, len_ms = zai_window(num(l.unit), num(l.number))
				local mcp = l.type == "TIME_LIMIT"
				if mcp then
					label = if label then "MCP " .. label else "MCP"
				end
				local reset = epoch_ms(l.nextResetTime)
				-- A reset further away than the window itself is a server clock/zone slip: no countdown then.
				if reset and len_ms and reset > now_epoch_ms() + len_ms + 60000 then
					reset = nil
				end
				table.insert(windows, pct_window(label or "Quota", pct, reset, len_ms, not mcp))
			end
		end
	end
	if #windows == 0 then
		return { kind = "none" }
	end
	local plan = data.planName or data.level
	return { kind = "ok", windows = windows, plan = if type(plan) == "string" then plan else nil }
end

local function fetch_zai(key: string?, done: (SubOutcome) -> ())
	if not key then
		done({ kind = "none" })
		return
	end
	sub_fetch("zai", "https://api.z.ai/api/monitor/usage/quota/limit", {
		headers = { ["Authorization"] = "Bearer " .. key, ["Accept"] = "application/json" },
	}, done, parse_zai)
end

-- --- MiniMax Token/Coding Plan: api.minimax.io/v1/token_plan/remains with a MiniMax API key ---

local MINIMAX_EXHAUSTED = 2
local MINIMAX_UNLIMITED = 3

local function parse_minimax(body: any): SubOutcome
	if type(body) ~= "table" then
		return { kind = "error", err = "unexpected response shape" }
	end
	-- MiniMax answers 200 for every key; a non-zero status_code means it has no plan (or was rejected).
	local base = if type(body.base_resp) == "table" then body.base_resp else {}
	if num(base.status_code) ~= 0 or type(body.model_remains) ~= "table" then
		return { kind = "none", soft = true, err = "MiniMax status " .. tostring(num(base.status_code)) }
	end
	local buckets: { any } = {}
	for _, b: any in ipairs(body.model_remains) do
		if type(b) == "table" and type(b.model_name) == "string" and trim(b.model_name) ~= "" then
			-- Both windows "unlimited" with zero totals: a model outside the plan.
			local outside = num(b.current_interval_total_count) == 0 and num(b.current_weekly_total_count) == 0
				and num(b.current_interval_status) == MINIMAX_UNLIMITED and num(b.current_weekly_status) == MINIMAX_UNLIMITED
			if not outside then
				table.insert(buckets, b)
			end
		end
	end
	local windows: { Window } = {}
	for _, b in ipairs(buckets) do
		local prefix = if #buckets > 1 then trim(b.model_name) .. " " else ""
		for _, spec in ipairs({
			{ "start_time", "end_time", "current_interval_remaining_percent", "current_interval_status" },
			{ "weekly_start_time", "weekly_end_time", "current_weekly_remaining_percent", "current_weekly_status" },
		}) do
			local left = num(b[spec[3]])
			local status = num(b[spec[4]])
			local used = if status == MINIMAX_EXHAUSTED then 100 elseif left then 100 - left else nil
			if used ~= nil and status ~= MINIMAX_UNLIMITED then
				local s, e = epoch_ms(b[spec[1]]), epoch_ms(b[spec[2]])
				local len = if s and e and e > s then e - s else nil
				local label = if len then window_label_for_mins(len / 60000) elseif spec[1] == "start_time" then "interval" else "7d"
				table.insert(windows, pct_window(prefix .. label, used, e, len, true))
			end
		end
	end
	if #windows == 0 then
		return { kind = "none" }
	end
	return { kind = "ok", windows = windows }
end

local function fetch_minimax(key: string?, done: (SubOutcome) -> ())
	if not key then
		done({ kind = "none" })
		return
	end
	sub_fetch("minimax", "https://api.minimax.io/v1/token_plan/remains", {
		headers = { ["Authorization"] = "Bearer " .. key, ["Accept"] = "application/json" },
	}, done, parse_minimax)
end

-- --- Ollama Cloud: ollama.com/api/balance with an Ollama API key ---

-- Two shapes (CodexBar Plugins/ollama-api.ts; ai-usagebar src/ollama/types.rs and its captured fixtures):
-- `{ included = { session = { remaining_percent, resets_at }, weekly = { … } }, purchased = { balance_usd } }`, where
-- remaining_percent is what is LEFT (100 = nothing used) and resets_at is ISO, or the monthly dollar allowance
-- `{ included = { allowance_usd, balance_usd, period = { from, until } } }`. Session/weekly win when both are sent.
-- Purchased credits are a balance, not a window, and are not shown.
local function parse_ollama(body: any): SubOutcome
	if type(body) ~= "table" then
		return { kind = "error", err = "unexpected response shape" }
	end
	local inc: any = if type(body.included) == "table" then body.included else {}
	local windows: { Window } = {}
	for _, spec in ipairs({ { key = "session", mins = 300 }, { key = "weekly", mins = 10080 } }) do
		local w = inc[spec.key]
		local left = if type(w) == "table" then num(w.remaining_percent) else nil
		if left then
			table.insert(windows, pct_window(window_label_for_mins(spec.mins), 100 - left, time_ms(w.resets_at), spec.mins * 60000, true))
		end
	end
	if #windows == 0 then
		local allowance, balance = num(inc.allowance_usd), num(inc.balance_usd)
		if allowance and allowance > 0 and balance then
			local period: any = if type(inc.period) == "table" then inc.period else {}
			local from, to = time_ms(period.from), time_ms(period["until"])
			local len = if from and to and to > from then to - from else nil
			table.insert(windows, pct_window("Monthly", (allowance - balance) / allowance * 100, to, len, true))
		end
	end
	-- No `included` (a purchased-only account): no plan to show.
	if #windows == 0 then
		return { kind = "none" }
	end
	return { kind = "ok", windows = windows }
end

local function fetch_ollama(key: string?, done: (SubOutcome) -> ())
	if not key then
		done({ kind = "none" })
		return
	end
	sub_fetch("ollama", "https://ollama.com/api/balance", {
		headers = { ["Authorization"] = "Bearer " .. key, ["Accept"] = "application/json" },
	}, done, parse_ollama)
end

-- --- Synthetic: api.synthetic.new/v2/quotas with a Synthetic API key ---

-- Shapes from Synthetic's own client (synthetic-lab/octofriend source/utils/quota.ts) and CodexBar Plugins/synthetic.js,
-- at the root or under `data`. Current plans: `planWeeklyLimit = { percentRemaining, nextRegenAt, nextRegenPercent }`,
-- percentRemaining in percentage points LEFT (0-100, also below 1). Older plans: `rollingFiveHourLimit = { remaining,
-- max, nextTickAt }` and `weeklyTokenLimit = { percentRemaining, maxCredits = "$36.00", remainingCredits, nextRegenAt }`
-- (from the credits when both parse, else percentRemaining as points: unverified, CodexBar reads a value <= 1 there as
-- a fraction). `search.hourly = { limit, requests, renewsAt }`. The quota regenerates in steps: the time shown is the
-- next step (nextRegenAt, nextTickAt), not the end of a window, so these windows get no length (no pace mark).
local function parse_synthetic(body: any): SubOutcome
	if type(body) ~= "table" then
		return { kind = "error", err = "unexpected response shape" }
	end
	local data: any = if type(body.data) == "table" then body.data else {}
	local function slot(k: string): any
		local v = body[k]
		if type(v) ~= "table" then
			v = data[k]
		end
		return if type(v) == "table" then v else nil
	end
	local function money(v: any): number?
		return num(if type(v) == "string" then (string.gsub(v, "[%$,]", "")) else v)
	end
	local windows: { Window } = {}
	local plan = slot("planWeeklyLimit")
	local plan_left = if plan then num(plan.percentRemaining) else nil
	if plan and plan_left then
		table.insert(windows, pct_window("7d", 100 - plan_left, time_ms(plan.nextRegenAt), nil, true))
	else
		local rolling = slot("rollingFiveHourLimit")
		local max = if rolling then num(rolling.max) else nil
		local rem = if rolling then num(rolling.remaining) else nil
		if rolling and max and max > 0 and rem then
			table.insert(windows, pct_window("5h", (max - rem) / max * 100, time_ms(rolling.nextTickAt), nil, true))
		end
		local weekly = slot("weeklyTokenLimit")
		if weekly then
			local max_c, rem_c = money(weekly.maxCredits), money(weekly.remainingCredits)
			local left = num(weekly.percentRemaining)
			local used = if max_c and max_c > 0 and rem_c then (max_c - rem_c) / max_c * 100 elseif left then 100 - left else nil
			if used then
				table.insert(windows, pct_window("7d", used, time_ms(weekly.nextRegenAt), nil, true))
			end
		end
	end
	local search = slot("search")
	local hourly: any = if search and type(search.hourly) == "table" then search.hourly else nil
	local limit = if hourly then num(hourly.limit) else nil
	local requests = if hourly then num(hourly.requests) else nil
	if hourly and limit and limit > 0 and requests then
		local sw = pct_window("Search 1h", requests / limit * 100, time_ms(hourly.renewsAt), nil, false)
		sw.side = true
		table.insert(windows, sw)
	end
	if #windows == 0 then
		return { kind = "none" }
	end
	return { kind = "ok", windows = windows }
end

local function fetch_synthetic(key: string?, done: (SubOutcome) -> ())
	if not key then
		done({ kind = "none" })
		return
	end
	sub_fetch("synthetic", "https://api.synthetic.new/v2/quotas", {
		headers = { ["Authorization"] = "Bearer " .. key, ["Accept"] = "application/json" },
	}, done, parse_synthetic)
end

-- --- OpenCode Go: opencode.ai/zen/go/v1/usage with an OpenCode API key ---

-- `{ usage = { rolling = { status = "ok" | "rate-limited", percent, resetsAt }, weekly = { … }, monthly = { … } } }`
-- (ai-usagebar src/opencode_go/types.rs and vendor.rs; GCMP src/quota/parsers/opencodeUsage.ts). percent is what is
-- USED (0-100); resetsAt is ISO. rolling is the 5-hour window, weekly resets Monday 00:00 UTC, monthly follows the
-- subscription date (no fixed length). A "rate-limited" window marks the source as at its limit (unverified).
local function parse_opencode_go(body: any): SubOutcome
	if type(body) ~= "table" then
		return { kind = "error", err = "unexpected response shape" }
	end
	if body.error ~= nil then
		return { kind = "error", err = "usage API answered with an error" }
	end
	if type(body.usage) ~= "table" then
		return { kind = "none" }
	end
	local specs: { { key: string, label: string, len: number? } } = {
		{ key = "rolling", label = "5h", len = 5 * 3600 * 1000 },
		{ key = "weekly", label = "7d", len = 7 * 86400 * 1000 },
		{ key = "monthly", label = "Monthly", len = nil },
	}
	local windows: { Window } = {}
	local limited = false
	for _, spec in ipairs(specs) do
		local w = body.usage[spec.key]
		local used = if type(w) == "table" then num(w.percent) else nil
		if used then
			table.insert(windows, pct_window(spec.label, used, time_ms(w.resetsAt), spec.len, true))
			limited = limited or w.status == "rate-limited"
		end
	end
	if #windows == 0 then
		return { kind = "none" }
	end
	return { kind = "ok", windows = windows, blocked = limited }
end

local function fetch_opencode_go(key: string?, done: (SubOutcome) -> ())
	if not key then
		done({ kind = "none" })
		return
	end
	-- A key without a Go plan is answered HTTP 403 (EntitlementError): no plan, like Kimi's, not an error.
	sub_fetch("opencode-go", "https://opencode.ai/zen/go/v1/usage", {
		headers = { ["Authorization"] = "Bearer " .. key, ["Accept"] = "application/json" },
	}, function(out: SubOutcome)
		if out.kind == "error" and out.err == "HTTP 403" then
			-- soft: after earlier numbers a 403 (CDN, proxy, geo) counts as a failure and keeps them, as for Copilot.
			done({ kind = "none", soft = true, err = out.err })
		else
			done(out)
		end
	end, parse_opencode_go)
end

SUB_PROVIDERS = ({
	{
		id = "codex",
		name = "Codex",
		logo = "openai-codex",
		icon = "provider-openai-codex",
		-- The CLI and its login file, in Windows or in the WSL home; the file is only checked, never read.
		detect = function(): boolean
			return wslcli.codex() ~= nil
		end,
		fetch = fetch_codex,
		parse = parse_codex_reply,
		login_hint = "Sign in again with `codex login`, then refresh.",
	},
	{
		id = "copilot",
		name = "Copilot",
		logo = "github-copilot",
		icon = "provider-github-copilot",
		detect = function(): boolean
			for _, p in ipairs(copilot_paths()) do
				if path_exists(p) then
					return true
				end
			end
			-- No Windows file at all: with a `wsl` setting, the WSL home's hosts.yml.
			local wsl_hosts = wsl_path(WSL_GH_HOSTS_REL, "copilot")
			return wsl_hosts ~= nil and path_exists(wsl_hosts)
		end,
		fetch = fetch_copilot,
		parse = parse_copilot,
		login_hint = "Sign in again with `gh auth login` or your Copilot editor plugin, then refresh.",
	},
	{
		id = "gemini",
		name = "Gemini",
		logo = "gemini",
		icon = "provider-gemini",
		detect = function(): boolean
			local p = gemini_creds_path()
			return p ~= nil and path_exists(p)
		end,
		fetch = fetch_gemini,
		parse = parse_gemini,
		login_hint = "Run `gemini` once to renew its sign-in, then refresh.",
		stale_ok = true,
	},
	{
		id = "kimi",
		name = "Kimi Code",
		logo = "kimi-code",
		icon = "provider-kimi-code",
		env = { "KIMI_CODE_API_KEY", "KIMI_API_KEY" },
		fetch = fetch_kimi,
		parse = parse_kimi,
		login_hint = "Check the Kimi Code API key, then refresh.",
	},
	{
		id = "zai",
		name = "Z.ai",
		logo = "zai",
		icon = "provider-zai",
		env = { "ZAI_API_KEY", "Z_AI_API_KEY" },
		fetch = fetch_zai,
		parse = parse_zai,
		login_hint = "Check the z.ai API key, then refresh.",
	},
	{
		id = "minimax",
		name = "MiniMax",
		logo = "minimax-code",
		icon = "provider-minimax-code",
		env = { "MINIMAX_CODE_API_KEY", "MINIMAX_CODING_API_KEY", "MINIMAX_API_KEY" },
		fetch = fetch_minimax,
		parse = parse_minimax,
		login_hint = "Check the MiniMax API key, then refresh.",
	},
	{
		id = "ollama",
		name = "Ollama Cloud",
		logo = "ollama",
		icon = "provider-ollama",
		env = { "OLLAMA_API_KEY" },
		fetch = fetch_ollama,
		parse = parse_ollama,
		login_hint = "Check the Ollama API key, then refresh.",
	},
	{
		id = "synthetic",
		name = "Synthetic",
		logo = "synthetic",
		icon = "provider-synthetic",
		env = { "SYNTHETIC_API_KEY" },
		fetch = fetch_synthetic,
		parse = parse_synthetic,
		login_hint = "Check the Synthetic API key, then refresh.",
	},
	{
		id = "opencode-go",
		name = "OpenCode Go",
		logo = "opencode",
		icon = "provider-opencode",
		-- Only this variable and the plugin's own key sources; OpenCode's auth.json is not read.
		env = { "OPENCODE_GO_API_KEY" },
		fetch = fetch_opencode_go,
		parse = parse_opencode_go,
		login_hint = "Check the OpenCode Go API key, then refresh.",
	},
} :: { SubProvider })
end

local sub_by_id: { [string]: SubProvider } = {}
for _, p in ipairs(SUB_PROVIDERS) do
	sub_by_id[p.id] = p
end

-- Exists while the provider is detected (its CLI login or API key is present).
local sub_state: { [string]: SubState } = {}

local function sub_visible(id: string): boolean
	local st = sub_state[id]
	return st ~= nil and not st.hidden
end

local poll_sub: (id: string) -> ()
local apply_sub_outcome: (p: SubProvider, st: SubState, out: SubOutcome) -> ()
do
local function set_sub_error(p: SubProvider, st: SubState, err_key: string, msg: string)
	st.last_msg = msg
	local prev = st.last_err
	st.last_err = err_key
	warn_once(prev, err_key, p.id, msg)
end

local function schedule_sub(id: string, st: SubState)
	if rt.unloaded or sub_state[id] ~= st then
		return
	end
	cancel_timer(st.timer)
	polls.arm(st, st.delay_ms, poll_sub, id)
end

apply_sub_outcome = function(p: SubProvider, st: SubState, out: SubOutcome)
	local now_ms = now_epoch_ms()
	local had_ok = st.sample ~= nil and (st.sample :: SubSample).ok
	-- An answer that usually means "no subscription" is a failure once this source has shown numbers.
	if out.kind == "none" and out.soft and (had_ok or subs_cfg.seen[p.id]) then
		out = ({ kind = "error", err = out.err or "answer without usage" } :: SubOutcome)
	end
	if out.kind == "ok" then
		st.delay_ms = SUB_POLL_MS
		st.last_err = nil
		st.last_msg = nil
		st.hidden = false
		st.sample = { ok = true, windows = out.windows or {}, blocked = out.blocked, plan = out.plan, wsl = out.wsl, observed_ms = now_ms }
		st.wsl = out.wsl
		if not subs_cfg.seen[p.id] then
			subs_cfg.seen[p.id] = true
			kv_set(subs_cfg.seen_key, subs_cfg.seen)
		end
		refresh_ui()
	elseif out.kind == "none" then
		st.delay_ms = SUB_NONE_POLL_MS
		if st.last_err ~= "none" then
			st.last_err = "none"
			tern.log.info("agent-quota: " .. p.id .. " login found, but no subscription usage to show")
		end
		if out.remember then
			kv_set(subs_cfg.gh_none_key, out.remember)
		end
		st.last_msg = nil
		local was_shown = not st.hidden
		st.hidden = true
		st.sample = nil
		if was_shown then
			refresh_ui()
		end
	elseif out.kind == "expired" then
		st.delay_ms = SUB_POLL_MS
		set_sub_error(p, st, "expired", "login expired" .. (if out.err then " (" .. out.err .. ")" else ""))
		local was_shown = not st.hidden
		-- A source that never showed numbers here stays hidden (and out of the bar) while its login is expired.
		st.hidden = not subs_cfg.seen[p.id]
		if p.stale_ok and had_ok then
			local prev = st.sample :: SubSample
			prev.expired = true
		else
			st.sample = { ok = false, expired = true, windows = {}, observed_ms = now_ms }
		end
		if was_shown or not st.hidden then
			refresh_ui()
		end
	else
		local msg = out.err or "unknown error"
		set_sub_error(p, st, "err:" .. msg, msg)
		if out.transient then
			st.delay_ms = math.min(st.delay_ms * 2, SUB_BACKOFF_MAX_MS)
		else
			st.delay_ms = SUB_POLL_MS
		end
		-- The last good numbers stay, marked stale; a section that never answered stays hidden.
		if had_ok then
			local prev = st.sample :: SubSample
			prev.stale = true
			refresh_ui()
		else
			refresh_quota_blocks()
		end
	end
end

poll_sub = function(id: string)
	local p = sub_by_id[id]
	local st = sub_state[id]
	if rt.unloaded or not p or not st or st.in_flight then
		return
	end
	-- Detection drops a source that left `enable`; until then it is not asked.
	if not gate.enabled(id) then
		return
	end
	st.in_flight = true
	local answered = false
	local ok = pcall(p.fetch, st.key, function(out: SubOutcome)
		if answered then
			return
		end
		answered = true
		st.in_flight = false
		if rt.unloaded or sub_state[id] ~= st then
			return
		end
		-- A symlinked login file still being resolved: nothing armed, nothing noted, so the detection pass that
		-- links.settle runs asks again at the due time (set_sub_present).
		if out.kind == "pending" then
			return
		end
		-- Asked with a WSL login (Claude's is dropped in fetch_claude_usage) that was turned off meanwhile.
		if out.wsl and rt.wsl_root == nil then
			schedule_sub(id, st)
			return
		end
		-- apply_sub_outcome redraws; an error there must not keep the next ask from being armed.
		local ok_apply, apply_err = pcall(apply_sub_outcome, p, st, out)
		if not ok_apply then
			tern.log.warn("agent-quota: " .. id .. " outcome failed: " .. tostring(apply_err))
		end
		-- No good numbers left (no subscription, an expired login): the saved ones go too, so a reload does not
		-- show them again.
		local smp = st.sample
		local good = smp ~= nil and smp.ok == true
		polls.note(id, st.delay_ms, if good then smp else nil, not good)
		schedule_sub(id, st)
		-- The Sources list and the connected-but-empty rows show every outcome, also one that keeps a source hidden.
		refresh_ui()
	end)
	if not ok and not answered then
		answered = true
		st.in_flight = false
		set_sub_error(p, st, "raise", "fetch raised")
		schedule_sub(id, st)
	end
end
end

-- (Un)detects one provider; a changed API key asks again at once. True when the set of sources changed.
local function set_sub_present(p: SubProvider, present: boolean, key: string?): boolean
	local st = sub_state[p.id]
	if not present then
		if not st then
			return false
		end
		cancel_timer(st.timer)
		sub_state[p.id] = nil
		tern.log.info("agent-quota: " .. p.id .. " no longer detected")
		return true
	end
	if st then
		if st.key ~= key then
			st.key = key
			poll_sub(p.id)
		elseif not st.timer and not st.in_flight then
			-- A chain that stopped (an ask refused at the gate) starts again at its saved due time.
			local wait = polls.wait(p.id)
			polls.resume(st, wait, poll_sub, p.id)
		end
		return false
	end
	local fresh: SubState = { key = key, in_flight = false, delay_ms = SUB_POLL_MS, hidden = true }
	sub_state[p.id] = fresh
	tern.log.info("agent-quota: detected " .. p.id)
	-- After a reload: the saved numbers show, and the vendor is asked when the next ask is due.
	local wait, saved = polls.wait(p.id)
	if type(saved) == "table" and saved.ok == true and type(saved.windows) == "table" and type(saved.observed_ms) == "number" then
		fresh.sample = saved :: any
		fresh.wsl = (saved :: any).wsl
		fresh.hidden = false
	end
	polls.resume(fresh, wait, poll_sub, p.id)
	return true
end

-- Stat checks only (no reads, no processes): runs with every detection pass and on Refresh.
local function detect_subs(): boolean
	local changed = false
	for _, p in ipairs(SUB_PROVIDERS) do
		if p.detect then
			-- A source that is off is not even looked for.
			local ok, found = true, false
			if gate.on[p.id] and not subs_cfg.off[p.id] then
				ok, found = pcall(p.detect)
			end
			if set_sub_present(p, ok and found == true, nil) then
				changed = true
			end
		end
	end
	return changed
end

-- Reads the config, shell files and key files once, then (un)detects every provider. While a symlinked one is still
-- being resolved (read_file_safe), no key is set or unset: links.settle runs the pass again.
local function detect_credit_providers(): boolean
	local cfg = load_config(true)
	if cfg.pending then
		return false
	end
	wsl_apply(cfg.wsl_root, cfg.wsl_distro)
	local list: { CreditProvider } = {}
	local by_id: { [string]: CreditProvider } = {}
	local wanted: { [string]: boolean } = {}
	local function add(p: CreditProvider)
		local extra = cfg.extra_env[p.id]
		if extra and #extra > 0 then
			-- Copy: built-in entries stay untouched; extra names are tried first.
			local env = table.clone(extra)
			for _, n in ipairs(p.env) do
				table.insert(env, n)
			end
			local copy = table.clone(p)
			copy.env = env
			p = copy
		end
		table.insert(list, p)
		by_id[p.id] = p
		for _, n in ipairs(p.env) do
			wanted[n] = true
		end
	end
	for _, p in ipairs(BUILTIN_PROVIDERS) do
		add(p)
	end
	for _, p in ipairs(cfg.providers) do
		add(p)
	end
	rt.credit_providers = list
	rt.credit_by_id = by_id
	-- Subscription sources that are off: not turned on in config.json, or taken by a custom balance provider (it keeps
	-- the id, its key_command/extra_env/kv key; the built-in subscription is off so none of them reach that vendor).
	-- An API-key subscription that is off is not looked for: its names, kv key and key_command are left alone.
	local off: { [string]: boolean } = {}
	for id in pairs(gate.ids) do
		if not cfg.on[id] then
			off[id] = true
		end
	end
	-- Raw ids, so an entry that fails validation still turns the built-in source off.
	for _, raw_id in ipairs(cfg.provider_ids) do
		local id = string.lower(raw_id)
		local sp = sub_by_id[id]
		if sp then
			off[id] = true
			config_warn("provider id '" .. raw_id .. "' is also the built-in " .. sp.name .. " subscription; keeping the custom provider, the built-in source is off")
		end
	end
	subs_cfg.off = off
	-- Subscriptions that authenticate with an API key share the same key search. One that is off is only checked for
	-- whether a key is there (the Sources list says "API key found"): in the files and environment read for the credit
	-- keys anyway, never with its key_command, and nothing of it is kept.
	local sub_keys: { { sub: SubProvider, env: { string } } } = {}
	local sub_dropped = false
	for _, sp in ipairs(SUB_PROVIDERS) do
		local names = sp.env
		if names then
			local env = table.clone(cfg.extra_env[sp.id] or {})
			for _, n in ipairs(names) do
				table.insert(env, n)
			end
			for _, n in ipairs(env) do
				wanted[n] = true
			end
			if off[sp.id] then
				sub_dropped = set_sub_present(sp, false, nil) or sub_dropped
			end
			table.insert(sub_keys, { sub = sp, env = env })
		end
	end

	local home = home_dir()
	local profile_paths: { string } = {}
	local key_paths: { string } = {}
	if home then
		for _, rel in ipairs(PLATFORM.profile_rels) do
			table.insert(profile_paths, home .. rel)
		end
	end
	for _, f in ipairs(cfg.key_files) do
		if (string.sub(f, 1, 2) == "~/" or (PLATFORM.dir_sep ~= "/" and string.sub(f, 1, 2) == "~\\")) and home then
			table.insert(key_paths, home .. "/" .. string.sub(f, 3))
		elseif PLATFORM.is_abs(f) then
			table.insert(key_paths, f)
		else
			config_warn("key file " .. f .. (if PLATFORM.dir_sep == "/" then " must be absolute or start with ~/" else " must be absolute or start with ~/ or ~\\"))
		end
	end
	local profiles, profiles_pending = read_env_files(profile_paths, wanted, false)
	local extra, extra_pending = read_env_files(key_paths, wanted, true)
	if profiles_pending or extra_pending then
		return sub_dropped
	end

	local changed = false
	for id in pairs(command_values) do
		if not cfg.key_command[id] then
			command_values[id] = nil
		end
	end
	local keyname: { [string]: string } = {}
	for _, p in ipairs(list) do
		local gid = string.lower(p.id)
		local argv = cfg.key_command[p.id]
		if not cfg.on[gid] then
			-- Not connected: only which name is set, for the Sources list (no request, no key_command, and the value
			-- is neither kept nor shown). Its state and saved numbers go.
			if argv then
				keyname[gid] = "key_command"
			end
			for _, name in ipairs(p.env) do
				if not keyname[gid] and name_set(name, profiles, extra) then
					keyname[gid] = name
				end
			end
			if not keyname[gid] and kv_api_key(p.id) then
				keyname[gid] = "kv " .. p.id .. "_api_key"
			end
			if set_credit_key(p, nil) then
				changed = true
			end
			if not cfg.broken then
				polls.drop("credit:" .. p.id)
			end
			continue
		end
		if argv then
			run_key_command(p.id, argv)
		end
		local key = find_key(p, profiles, extra)
		if key then
			-- Which name it came from, for the Sources line (never the value).
			keyname[gid] = if command_values[p.id] then "key_command" else p.env[1]
			for _, name in ipairs(p.env) do
				if name_set(name, profiles, extra) then
					keyname[gid] = if command_values[p.id] then "key_command" else name
					break
				end
			end
		end
		-- After a reload a key that comes from a key_command may wait for that run's cooldown; meanwhile the saved
		-- numbers stay (key "": shown, not asked).
		if not key then
			local cmd_run = command_runs[p.id]
			local cooling = argv ~= nil and not (cmd_run and cmd_run.done)
			local _, saved = polls.wait("credit:" .. p.id)
			if cooling and type(saved) == "table" and saved.ok == true then
				key = ""
			end
		end
		if set_credit_key(p, key) then
			changed = true
		end
	end
	-- Name first, then source: an earlier name wins wherever it is set (MiniMax: the Coding Plan key over a
	-- general one).
	local function sub_key(id: string, names: { string }): string?
		if command_values[id] then
			return command_values[id]
		end
		for _, name in ipairs(names) do
			local v = tern.getenv(name)
			if type(v) == "string" and v ~= "" then
				return v
			end
			local found = lookup(profiles, { name }) or lookup(extra, { name })
			if found then
				return found
			end
		end
		return kv_api_key(id)
	end
	if sub_dropped then
		changed = true
	end
	local keyed: { [string]: boolean } = {}
	for _, sk in ipairs(sub_keys) do
		local id = sk.sub.id
		if off[id] then
			for _, name in ipairs(sk.env) do
				if name_set(name, profiles, extra) then
					keyed[id] = true
				end
			end
			if kv_api_key(id) then
				keyed[id] = true
			end
		else
			local argv = cfg.key_command[id]
			if argv then
				run_key_command(id, argv)
			end
			local key = sub_key(id, sk.env)
			keyed[id] = key ~= nil
			if set_sub_present(sk.sub, key ~= nil, key) then
				changed = true
			end
		end
	end
	gate.keyed = keyed
	gate.keyname = keyname
	for id in pairs(credit_state) do
		if not by_id[id] and drop_credit(id) then
			changed = true
		end
	end
	return changed
end

env.redetect_keys = function()
	if rt.unloaded then
		return
	end
	local ok, changed = pcall(detect_credit_providers)
	if not ok then
		config_warn("credit detection failed: " .. tostring(changed))
	elseif changed then
		refresh_ui()
	end
end

env.codex_proc, env.detect_credit_providers, env.detect_subs, env.poll_sub, env.set_sub_present, env.stop_child, env.sub_by_id, env.SUB_POLL_MS, env.SUB_PROVIDERS, env.sub_state, env.sub_visible, env.subs_cfg = codex_proc, detect_credit_providers, detect_subs, poll_sub, set_sub_present, stop_child, sub_by_id, SUB_POLL_MS, SUB_PROVIDERS, sub_state, sub_visible, subs_cfg
end
