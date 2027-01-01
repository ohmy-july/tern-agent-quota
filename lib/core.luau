--!strict
-- lib/core.luau: configuration, platform paths, helpers, gate and shared state; part of the host half, required once by host.luau.
return function(env: any)
-- Configuration constants. Edit and run `tern plugin reload agent-quota` to apply.

-- === Per-OS facts ===
-- Everything that differs between macOS, Linux and Windows lives in this one section, keyed by `tern.runtime.os`;
-- the code below asks `PLATFORM` and never looks at the OS itself. macOS and Linux share the Unix values. A path
-- is a home-relative suffix written with `/` (Windows' file APIs and `tern.fs` accept it; `native_path` turns
-- a path into the OS's own separators where it is run as a program).
--   Verified on a Windows PC: ~/.codex, ~/.local/bin, %LOCALAPPDATA%\Microsoft\WinGet\Links.
--   Kept as on Unix, unverified on Windows: the shell files in `profile_rels`.
type Platform = {
	wsl: boolean, -- the `wsl` setting of config.json applies (see WSL below)
	home_vars: { string }, -- environment variables tried in order for the home directory
	path_sep: string, -- separator between PATH entries
	dir_sep: string, -- the OS's own directory separator
	exe_suffixes: { string }, -- appended to a program name when looking for it ("" = the bare name)
	bin_dirs_home: { string }, -- extra program directories under the home directory
	bin_dirs_env: { { env: string, rel: string } }, -- ... under the directory an environment variable names
	bin_dirs_abs: { string }, -- ... at absolute paths
	node_versions_rel: string?, -- under home: one directory per Node version, each with a `bin` (nvm)
	claude_app: { env: string?, rel: string, bin: string }?, -- Claude desktop app's bundled CLI (`env` or home + `rel` / <ver> / <hash> + `bin`)
	codex_home_rel: string, -- Codex's data directory, under home (CODEX_HOME overrides it)
	profile_rels: { string }, -- shell files scanned for `[export ]NAME=value` key lines, under home
	is_abs: (path: string) -> boolean,
}

local function env_nonempty(name: string): string?
	local v = tern.getenv(name)
	if type(v) == "string" and v ~= "" then
		return v
	end
	return nil
end

local function unix_platform(claude_app: { env: string?, rel: string, bin: string }?): Platform
	return {
		wsl = false,
		home_vars = { "HOME" },
		path_sep = ":",
		dir_sep = "/",
		exe_suffixes = { "" },
		-- Tern may be launched from the Dock without the login PATH, so also look in the usual install dirs and
		-- those of the common version managers (Volta, Bun, mise, asdf, pnpm, npm's prefix); every nvm Node too.
		bin_dirs_home = { "/.local/bin", "/.volta/bin", "/.bun/bin", "/.local/share/mise/shims", "/.asdf/shims", "/Library/pnpm", "/.npm-global/bin" },
		bin_dirs_env = {},
		bin_dirs_abs = { "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin" },
		node_versions_rel = "/.nvm/versions/node",
		claude_app = claude_app,
		codex_home_rel = "/.codex",
		profile_rels = { "/.profile", "/.zshenv", "/.zprofile", "/.zshrc", "/.bash_profile", "/.bashrc" },
		is_abs = function(path: string): boolean
			return string.sub(path, 1, 1) == "/"
		end,
	}
end

local PLATFORMS: { [string]: Platform } = {
	macos = unix_platform({ env = nil :: string?, rel = "/Library/Application Support/Claude/claude-code", bin = "/claude.app/Contents/MacOS/claude" }),
	linux = unix_platform(nil),
	windows = {
		wsl = true,
		-- USERPROFILE first: the CLIs keep their files there and ignore HOME on Windows.
		-- HOME is only a fallback; one in the MSYS form (`/c/Users/x`) is skipped by home_dir.
		home_vars = { "USERPROFILE", "HOME" },
		path_sep = ";",
		dir_sep = "\\",
		exe_suffixes = { ".exe", ".cmd", ".bat" }, -- .cmd/.bat: npm's shims
		bin_dirs_home = { "/.local/bin" },
		bin_dirs_env = {
			{ env = "LOCALAPPDATA", rel = "/Microsoft/WinGet/Links" },
			{ env = "APPDATA", rel = "/npm" },
		},
		bin_dirs_abs = {},
		node_versions_rel = nil,
		claude_app = { env = "APPDATA", rel = "/Claude/claude-code", bin = "/claude.exe" },
		codex_home_rel = "/.codex",
		profile_rels = { "/.profile", "/.zshenv", "/.zprofile", "/.zshrc", "/.bash_profile", "/.bashrc" },
		is_abs = function(path: string): boolean
			-- `C:\...` or `C:/...`, or a UNC path `\\host\share`.
			return string.match(path, "^%a:[/\\]") ~= nil or string.sub(path, 1, 2) == "\\\\"
		end,
	},
}
-- "ios" never runs a host half; anything unknown is treated like Linux.
local PLATFORM: Platform = PLATFORMS[tern.runtime.os] or PLATFORMS.linux

-- A path with the OS's own separators, for a program that is run (file access takes either form).
local function native_path(path: string): string
	if PLATFORM.dir_sep == "/" then
		return path
	end
	return (string.gsub(path, "/", PLATFORM.dir_sep))
end

-- kv reads and writes never throw: a failed read is nil, a failed write is dropped. The keys the hover card reads on
-- every draw (the bar picks, `connected` and `disconnected`) are read once and kept: a kv read is a host call that can
-- take most of a millisecond, and a widget draw has 4 ms. kv_set drops the kept value, so the next read asks kv again.
-- Another writer of kv.json is not seen by the draw (kept value). `fresh` reads kv again and replaces the kept value (a
-- failed read keeps nothing); it is used where consent is decided or written (the detection pass, the Connect and
-- Disconnect handlers, and gate.enabled in every poll: poll_sub, poll_claude, poll_agy, poll_credit) and where a pin is cleared (forget_source). Never on the draw.
local kv_get: (key: string, fresh: boolean?) -> any
local kv_set: (key: string, value: any) -> ()
do
	local KEPT_KEYS: { [string]: boolean } = { pin_sub = true, pin_api = true, connected = true, disconnected = true }
	local kept: { [string]: { value: any } } = {}

	kv_get = function(key: string, fresh: boolean?): any
		if fresh then
			kept[key] = nil
		end
		local hit = kept[key]
		if hit then
			return hit.value
		end
		local ok, v = pcall(tern.kv.get, key)
		if not ok then
			return nil
		end
		if KEPT_KEYS[key] then
			kept[key] = { value = v }
		end
		return v
	end

	kv_set = function(key: string, value: any)
		kept[key] = nil
		pcall(tern.kv.set, key, value)
	end
end

-- Logs a source's failure once per error key: `prev` is the key recorded before this failure. The caller records the
-- new key first, then calls this, so a log call that raises still leaves the key recorded.
local function warn_once(prev: string?, err_key: string, who: string, msg: string)
	if prev ~= err_key then
		tern.log.warn("agent-quota: " .. who .. " " .. msg)
	end
end

-- `<id>_api_key` in kv (the Sources list's "paste a key"): a non-empty string, else nil.
local function kv_api_key(id: string): string?
	local v = kv_get(id .. "_api_key")
	if type(v) == "string" and v ~= "" then
		return v
	end
	return nil
end

-- === WSL (Windows only, opt-in) ===
-- `"wsl": { "distro": "Ubuntu", "home": "/home/you" }` in config.json lets the CLI sources (`claude`, `agy`, `codex`
-- and `gh` for Copilot; see wslcli) fall back to running inside a WSL distro through `wsl.exe` when Windows has none.
-- The distro and home are given in config.json, or found once after Turn on + Confirm (see below, by trying the usual
-- distro names); never otherwise. Touching `\\wsl.localhost\<distro>` starts a stopped distro, which is why it is
-- opt-in, and why it is only looked at when the Windows binary is missing (Codex: or has no login while WSL does).
-- `wsl_root` stays nil until a valid key or a found home turns it on, so no code path below touches a WSL path before then.
-- On Windows the Sources list has a "WSL fallback" row (On/Off), config or not. With a valid `wsl` key, that key wins:
-- default on, Off is kv `wsl_off`, `wsl_root` is then nil too, and `wsl_configured` keeps the root to turn it on again.
-- Without the key it is off, and Turn on + Confirm looks for the one WSL home that has a known CLI or login file
-- (wsl_discover, only then; nothing under `\\wsl.localhost` is probed while off or in a detection pass) and keeps it in kv `wsl_found`.
type RtState = { wsl_root: string?, wsl_configured: string?, wsl_distro: string?, wsl_cfg_distro: string?, wsl_note: string?, detect_timer: TimerHandle?, claude_timer: TimerHandle?, agy_timer: TimerHandle?, claude_delay_ms: number, claude_nosub_runs: number, claude_in_flight: boolean, claude_parked: boolean, claude_app_skip: boolean, claude_fallback_logged: boolean?, claude_wsl: boolean, agy_in_flight: boolean, agy_fallback_logged: boolean?, unloaded: boolean, last_claude_err: string?, last_agy_err: string?, last_claude_msg: string?, last_agy_msg: string?, tick_timer: TimerHandle?, last_manual_ms: number, display_mode: string, quota_blocks: { [number]: BlockCx }, credit_providers: { CreditProvider }, credit_by_id: { [string]: CreditProvider } }
-- Mutable chunk-scope state lives in this one table (a main chunk may hold only 200 register locals); a field the type marks optional starts nil.
-- rt.wsl_cfg_distro: the distro of a valid `wsl` key, kept while it is Off (for the Confirm line)
-- rt.wsl_note: why the last Turn on found nothing (shown on the row; memory only)
local rt: RtState = { claude_in_flight = false, claude_parked = false, claude_app_skip = false, claude_wsl = false, agy_in_flight = false, unloaded = false, claude_delay_ms = 0, claude_nosub_runs = 0, last_manual_ms = 0, display_mode = "used", quota_blocks = {}, credit_providers = {}, credit_by_id = {} } -- claude_delay_ms and display_mode are set again where they used to be declared
local WSL_OFF_KV = "wsl_off"
local WSL_FOUND_KV = "wsl_found" -- { distro, home } found by Turn on, used only without a `wsl` key in config.json
-- `gate.pending.id` of a waiting "turn on" (not a source id shape, so no source can share it).
local WSL_PENDING_ID = "wsl:fallback"
local WSL_GH_HOSTS_REL = "/.config/gh/hosts.yml"

local function wsl_is_off(): boolean
	return kv_get(WSL_OFF_KV) == true
end

-- The UNC root for a distro and a Linux home, or (nil, why it is invalid).
local function wsl_root_for(distro: any, home: any): (string?, string?)
	if type(distro) ~= "string" or string.match(distro, "^[%w_%-][%w%._%-]*$") == nil then
		return nil, "distro must use only letters, digits, '.', '_' and '-', and not start with '.'"
	end
	if
		type(home) ~= "string"
		or string.sub(home, 1, 1) ~= "/"
		or string.find(home, "\\", 1, true) ~= nil
		or string.find(home, "..", 1, true) ~= nil
	then
		return nil, "home must be an absolute Unix path (starts with '/', no '..', no backslash)"
	end
	local trimmed = string.gsub(home, "/+$", "")
	local rest = string.gsub(trimmed, "/+", "\\")
	return "\\\\wsl.localhost\\" .. distro .. rest, nil
end

-- The effective WSL root and distro: `wsl_configured` (from config.json) unless Off; without it the one found by Turn on.
local function wsl_apply(cfg_root: string?, cfg_distro: string?)
	rt.wsl_configured = cfg_root
	rt.wsl_cfg_distro = if cfg_root ~= nil then cfg_distro else nil
	rt.wsl_root, rt.wsl_distro = nil, nil
	if not PLATFORM.wsl then
		return
	end
	if cfg_root ~= nil then
		if not wsl_is_off() then
			rt.wsl_root, rt.wsl_distro = cfg_root, cfg_distro
		end
		return
	end
	local raw = kv_get(WSL_FOUND_KV)
	if type(raw) == "table" then
		local root = wsl_root_for(raw.distro, raw.home)
		if root then
			rt.wsl_root, rt.wsl_distro = root, raw.distro
		end
	end
end

local CLAUDE_ARGS = { "-p", "/usage", "--no-session-persistence", "--setting-sources=", "--output-format", "text" }
-- The same rate limits through the Agent SDK's usage request: `skip_behaviors` leaves out the "What's contributing"
-- part of `/usage`, which scans the local transcripts on every run. CLAUDE_ARGS stays the fallback.
local CLAUDE_LIMITS_ARGS = { "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-session-persistence", "--setting-sources=" }
local CLAUDE_LIMITS_REQUEST = '{"type":"control_request","request_id":"limits","request":{"subtype":"get_usage","skip_behaviors":true}}\n'
local CLAUDE_AUTH_ARGS = { "auth", "status" }
local AGY_JSON_ARGS = { "usage", "--json" }
local AGY_ARGS = { "--print", "/usage", "--output-format", "text" }
local COPILOT_ARGS = { "api", "--hostname", "github.com", "/copilot_internal/user" }
local GROK_ARGS = { "usage", "--json" }

-- Optional user config: the plugin's data dir (survives reinstalls), then the plugin dir. The first one found
-- gives the settings; the `enable`/`disable` lists of both are merged (see gate.scan).
local CONFIG_NAME = "config.json"
-- Subscription sources are opt-in: `gate.enabled(id)` (defined with the config reader below) is checked in each poll
-- function. For a registry source that is once, at the start of poll_sub, the only caller of a registry `fetch`: a new
-- caller must go through poll_sub. Claude, agy and the credit providers check it in their own poll functions. `on`, `broken`, `off`, `found` and
-- `keyed` cache the last detection pass for rendering (no file access while rendering). `pending`: the one source
-- whose Connect waits for Confirm (in memory only, so a reload drops it). `managing`: the hover card shows the
-- Sources list.
type Gate = {
	ids: { [string]: boolean },
	paths: { string },
	scan: (fresh: boolean?) -> ({ [string]: boolean }, boolean, { [string]: boolean }, boolean),
	clicks: (fresh: boolean?) -> ({ [string]: any }, { [string]: any }),
	credit_ids: { [string]: boolean },
	new_ids: { [string]: boolean },
	hosts: { [string]: string },
	keyname: { [string]: string },
	enabled: (id: string) -> boolean,
	on: { [string]: boolean },
	broken: boolean,
	off: { [string]: boolean },
	found: { [string]: boolean },
	keyed: { [string]: boolean },
	pending: { id: string, until_ms: number }?,
	managing: boolean,
}
local gate: Gate = {
	ids = { claude = true, agy = true }, -- lib/subs.luau adds the SUB_PROVIDERS ids
	-- On Windows the plugin's own file is named relative to the plugin directory: a linked plugin's `tern.plugin.dir` can be a
	-- verbatim `\\?\UNC\...` path, where a `/` joined onto it is not a separator. Elsewhere the absolute path is kept
	-- (a symlinked file is looked up by its absolute path).
	paths = { tern.plugin.data .. "/" .. CONFIG_NAME, if PLATFORM.dir_sep ~= "/" then CONFIG_NAME else tern.plugin.dir .. "/" .. CONFIG_NAME },
	scan = function(): ({ [string]: boolean }, boolean, { [string]: boolean }, boolean)
		return {}, true, {}, false
	end,
	clicks = function(): ({ [string]: any }, { [string]: any })
		return {}, {}
	end,
	-- Built-in API credit providers, filled from BUILTIN_PROVIDERS in lib/credit.luau (config providers are known
	-- by their `providers[].id`).
	credit_ids = {},
	-- The credit ids added in 0.10.0: a config entry with one of them may have sent its key to another host.
	new_ids = { deepseek = true, moonshot = true, siliconflow = true, ppio = true, novita = true, ["vercel-ai-gateway"] = true },
	hosts = {},
	-- What was found for a source before it is connected: the variable name, "kv <key>" or "key_command".
	keyname = {},
	enabled = function(_id: string): boolean
		return false
	end,
	on = {},
	broken = false,
	off = {},
	found = {},
	keyed = {},
	pending = nil,
	managing = false,
}

-- A path under the WSL home (`rel` starts with `/`), in Windows form, for source `id`; nil without a `wsl` setting, or
-- while `id` is off in config.json (or config.json is broken). Touching the path can start the distro, so a source
-- that is off never gets one; a source not connected yet still does, so a WSL-only login can be found and connected.
local function wsl_path(rel: string, id: string): string?
	if rt.wsl_root == nil or gate.broken or gate.off[id] then
		return nil
	end
	return rt.wsl_root .. (string.gsub(rel, "/", "\\"))
end

local CLAUDE_POLL_MS = 300 * 1000
local CLAUDE_BACKOFF_MAX_MS = 900 * 1000
local CREDIT_BACKOFF_MAX_MS = 900 * 1000
local CUSTOM_POLL_MS = 300 * 1000
local AGY_POLL_MS = 300 * 1000
local DETECT_MS = 180 * 1000
-- Redraws countdowns and ages between polls.
local TICK_MS = 60 * 1000
local MANUAL_REFRESH_MIN_MS = 15 * 1000
local FETCH_TIMEOUT_MS = 20000
local CLAUDE_TIMEOUT_MS = 30000
-- The limits request gets less, as `/usage` still runs after it.
local CLAUDE_LIMITS_TIMEOUT_MS = 10000
local CLAUDE_AUTH_TIMEOUT_MS = 15000
local AGY_TIMEOUT_MS = 45000
-- The JSON command gets less, as `--print /usage` still runs after it.
local AGY_JSON_TIMEOUT_MS = 20000
local MAX_READ_BYTES = 512 * 1024

local WARN_PCT = 75
local ERROR_PCT = 90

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
	wsl: boolean?, -- the numbers came from `claude` run inside WSL
	app: boolean?, -- the numbers came from the `claude` bundled with the Claude desktop app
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

-- What a balance parser extracts; at least `balance` or `used` is set.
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

-- One balance endpoint; on HTTP 401/403 the next endpoint of the provider is tried.
type CreditEndpoint = {
	url: string,
	parse: (body: any) -> (CreditFields?, string?),
}

-- A prepaid/credit-balance provider (registry entry or user config entry).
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

-- Exists only while the provider is detected (a key was found).
type CreditState = {
	key: string,
	sample: CreditSample?,
	timer: TimerHandle?,
	in_flight: boolean,
	delay_ms: number,
	endpoint: number,
	last_err: string?,
}

type SampleState = {
	claude: ClaudeSample?,
	agy: AgySample?,
}

local latest: SampleState = {}

local function now_epoch_ms(): number
	return math.floor(os.time() * 1000)
end

local function cancel_timer(t: TimerHandle?)
	if t then
		t:cancel()
	end
end

-- Poll bookkeeping that survives a reload (kv `polls`): per source, when it was last asked, when the next ask is due
-- (its backoff included) and its last good numbers (percentages, amounts, reset times; never a token or key). A
-- reload shows those numbers and asks only when the next ask is due, so editing or reloading the plugin does not
-- hammer the vendors. Ids: `claude`, `agy`, registry ids, `credit:<id>`, and `run:<id>` for key_command runs. Also
-- the age rules for numbers shown: older than STALE_MS they are marked with their age and dimmed; older than OLD_MS
-- the bar shows "stale" instead of them.
local polls: {
	KV: string,
	STALE_MS: number,
	OLD_MS: number,
	data: { [string]: { at: number, due: number, sample: any? } },
	note: (id: string, delay_ms: number, sample: any?, clear: boolean?) -> (),
	wait: (id: string) -> (number, any?),
	drop: (id: string) -> (),
	stale: (observed_ms: number?, now_ms: number) -> boolean,
	old: (observed_ms: number?, now_ms: number) -> boolean,
	ago: (observed_ms: number, now_ms: number) -> string,
	arm: (st: { timer: TimerHandle? }, ms: number, poll: (id: string) -> (), id: string) -> (),
	resume: (st: { timer: TimerHandle? }, wait: number, poll: (id: string) -> (), id: string) -> (),
	backoff: (delay_ms: number, max_ms: number, headers: any) -> number,
} = {
	KV = "polls",
	STALE_MS = 20 * 60 * 1000, -- above every poll interval's backoff ceiling (15 min)
	OLD_MS = 24 * 3600 * 1000,
	data = {},
	note = function(_id: string, _delay_ms: number, _sample: any?, _clear: boolean?) end,
	wait = function(_id: string): (number, any?)
		return 0, nil
	end,
	drop = function(_id: string) end,
	stale = function(_o: number?, _n: number): boolean
		return false
	end,
	old = function(_o: number?, _n: number): boolean
		return false
	end,
	ago = function(_o: number, _n: number): string
		return ""
	end,
	arm = function(_st: { timer: TimerHandle? }, _ms: number, _poll: (id: string) -> (), _id: string) end,
	resume = function(_st: { timer: TimerHandle? }, _wait: number, _poll: (id: string) -> (), _id: string) end,
	-- The next ask's delay after a rate limit or an outage: twice `delay_ms`, at most `max_ms`, and at least the
	-- answer's Retry-After (in seconds; also at most `max_ms`) when it has one.
	backoff = function(delay_ms: number, max_ms: number, headers: any): number
		local next_delay = math.min(delay_ms * 2, max_ms)
		local retry_raw = if type(headers) == "table" then headers["retry-after"] else nil
		local retry_s = if type(retry_raw) == "string" then tonumber(retry_raw) else nil
		if retry_s then
			next_delay = math.max(next_delay, math.min(retry_s * 1000, max_ms))
		end
		return next_delay
	end,
}
do
	local raw = kv_get(polls.KV)
	if type(raw) == "string" then
		local ok_dec, decoded = pcall(tern.json.decode, raw)
		if ok_dec and type(decoded) == "table" then
			for id, rec: any in pairs(decoded) do
				if type(id) == "string" and type(rec) == "table" and type(rec.at) == "number" and type(rec.due) == "number" then
					polls.data[id] = { at = rec.at, due = rec.due, sample = if type(rec.sample) == "table" then rec.sample else nil }
				end
			end
		end
	end
	local function save()
		pcall(function()
			tern.kv.set(polls.KV, tern.json.encode(polls.data))
		end)
	end
	-- A nil `sample` keeps the saved one (a failed ask leaves the last good numbers); `clear` drops it (no
	-- subscription, an expired login, a rejected key: nothing a reload should show again).
	polls.note = function(id: string, delay_ms: number, sample: any?, clear: boolean?)
		local now_ms = now_epoch_ms()
		local prev = polls.data[id]
		polls.data[id] = { at = now_ms, due = now_ms + delay_ms, sample = if sample ~= nil then sample elseif prev and not clear then prev.sample else nil }
		save()
	end
	-- (ms until the next ask is due, 0 when it is due now; the saved numbers)
	polls.wait = function(id: string): (number, any?)
		local rec = polls.data[id]
		if not rec then
			return 0, nil
		end
		local now_ms = now_epoch_ms()
		-- A clock that went backwards, or a due time further out than any backoff, is not trusted.
		if rec.at > now_ms or rec.due - now_ms > 30 * 60 * 1000 then
			return 0, rec.sample
		end
		return math.max(0, rec.due - now_ms), rec.sample
	end
	polls.drop = function(id: string)
		if polls.data[id] then
			polls.data[id] = nil
			save()
		end
	end
	polls.stale = function(observed_ms: number?, now_ms: number): boolean
		return observed_ms ~= nil and now_ms - observed_ms > polls.STALE_MS
	end
	polls.old = function(observed_ms: number?, now_ms: number): boolean
		return observed_ms ~= nil and now_ms - observed_ms > polls.OLD_MS
	end
	polls.ago = function(observed_ms: number, now_ms: number): string
		local mins = math.max(0, math.floor((now_ms - observed_ms) / 60000))
		if mins < 60 then
			return string.format("%dm ago", mins)
		elseif mins < 48 * 60 then
			return string.format("%dh ago", mins // 60)
		end
		return string.format("%dd ago", mins // 1440)
	end
	-- A registry or credit source's next ask: `st.timer` calls `poll(id)` in `ms` and is cleared when it fires. A
	-- timer already in the slot is the caller's to cancel.
	polls.arm = function(st: { timer: TimerHandle? }, ms: number, poll: (id: string) -> (), id: string)
		st.timer = tern.timer(ms, function()
			st.timer = nil
			poll(id)
		end)
	end
	-- A source just found asks when its saved next ask is due (`wait`, from polls.wait), at once when that is now.
	polls.resume = function(st: { timer: TimerHandle? }, wait: number, poll: (id: string) -> (), id: string)
		if wait > 0 then
			polls.arm(st, wait, poll, id)
		else
			poll(id)
		end
	end
end
-- Subscription sources found on this machine; refreshed every DETECT_MS by run_detection.
local detected: { [string]: boolean } = { claude = false, agy = false }
-- Poll state lives in `rt` (see RtState): detect_timer, claude_timer and agy_timer are the pending timers,
-- claude_in_flight and agy_in_flight guard a request that is running, unloaded is set by the unload hook,
-- claude_delay_ms is the current Claude poll delay (set from CLAUDE_POLL_MS on the next line),
rt.claude_delay_ms = CLAUDE_POLL_MS
-- last_claude_err and last_agy_err are the last error keys, last_claude_msg and last_agy_msg their texts,
-- tick_timer is the ring tick timer, last_manual_ms the time of the last manual refresh,
-- display_mode the used/left setting (set from kv below, after read_display_mode).

-- The optional fields of RtState start nil; false and 0 come from the constructor.






local DISPLAY_KV_KEY = "display"

local function read_display_mode(): string
	local val = kv_get(DISPLAY_KV_KEY)
	if val == "used" or val == "left" then
		return val
	end
	return "used"
end

rt.display_mode = read_display_mode()

local function round(n: number): number
	return math.floor(n + 0.5)
end

local function clamp(n: number, lo: number, hi: number): number
	if n < lo then
		return lo
	elseif n > hi then
		return hi
	end
	return n
end

local function trim(s: string): string
	local stripped = string.gsub(s, "^%s+", "")
	stripped = string.gsub(stripped, "%s+$", "")
	return stripped
end

-- At most `max` bytes of `s`, cut at a character's start (never inside a UTF-8 sequence).
local function cut_bytes(s: string, max: number): string
	if #s <= max then
		return s
	end
	local cut = max
	while cut > 0 and string.byte(s, cut + 1) // 64 == 2 do
		cut -= 1
	end
	return string.sub(s, 1, cut)
end

-- Howard Hinnant civil-from-days inverse: UTC year/month/day to days since 1970-01-01.
local function days_from_civil(year: number, month: number, day: number): number
	local y = year - (if month <= 2 then 1 else 0)
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local doy = math.floor((153 * (month + (if month > 2 then -3 else 9)) + 2) / 5) + day - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

-- Parse ISO 8601 timestamp (e.g. "2026-11-27T06:00:00Z" or "2026-11-27T06:00:00.253973+00:00")
-- into UTC Unix epoch milliseconds.
local function parse_iso_ms(iso: string?): number?
	if type(iso) ~= "string" or iso == "" then
		return nil
	end
	local y_s, m_s, d_s, hh_s, mm_s, ss_s, rest =
		string.match(iso, "^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
	if not y_s then
		return nil
	end
	local year = tonumber(y_s)
	local month = tonumber(m_s)
	local day = tonumber(d_s)
	local hour = tonumber(hh_s)
	local min = tonumber(mm_s)
	local sec = tonumber(ss_s)
	if not (year and month and day and hour and min and sec) then
		return nil
	end

	local days = days_from_civil(year, month, day)
	local total_sec = days * 86400 + hour * 3600 + min * 60 + sec

	local tail = rest or ""
	local frac_s, after_frac = string.match(tail, "^(%.%d+)(.*)$")
	if frac_s then
		tail = after_frac or ""
	end

	local tz = trim(tail)
	if tz ~= "" and tz ~= "Z" and tz ~= "z" then
		local sign, tzh_s, tzm_s = string.match(tz, "^([+-])(%d%d):?(%d%d)$")
		local tzh = tonumber(tzh_s)
		local tzm = tonumber(tzm_s)
		if not (sign and tzh and tzm) then
			return nil
		end
		local offset_sec = (tzh * 3600 + tzm * 60) * (if sign == "-" then -1 else 1)
		total_sec -= offset_sec
	end

	local frac_ms = 0
	if frac_s and frac_s ~= "" then
		frac_ms = round((tonumber(frac_s) or 0) * 1000)
	end
	return total_sec * 1000 + frac_ms
end

local function format_countdown(resets_at_ms: number?, now_ms: number): string?
	if resets_at_ms == nil then
		return nil
	end
	local diff_ms = resets_at_ms - now_ms
	if diff_ms <= 0 then
		return "0m"
	end
	-- NaN, infinity or a time thousands of years away: no countdown (string.format("%d") would print garbage).
	if not (diff_ms < 1e14) then
		return nil
	end
	local total_min = math.floor(diff_ms / 60000)
	if total_min >= 24 * 60 then
		local days = math.floor(total_min / (24 * 60))
		local hours = math.floor((total_min % (24 * 60)) / 60)
		return if hours > 0 then string.format("%dd %dh", days, hours) else string.format("%dd", days)
	elseif total_min >= 60 then
		local hours = math.floor(total_min / 60)
		local mins = total_min % 60
		return string.format("%dh %dm", hours, mins)
	end
	return string.format("%dm", total_min)
end

local function widget_tone_for_pct(pct: number?): string?
	if pct == nil then
		return nil
	end
	if pct >= ERROR_PCT then
		return "error"
	elseif pct >= WARN_PCT then
		return "warn"
	end
	return nil
end

type QuotaBlockState = {}
rt.quota_blocks = {}

local function prune_quota_blocks()
	local ok, panes = pcall(tern.pane.list)
	if not ok or type(panes) ~= "table" then
		return
	end
	local live: { [number]: boolean } = {}
	for _, p: any in ipairs(panes) do
		live[p.pane] = true
	end
	for pane_id in pairs(rt.quota_blocks) do
		if not live[pane_id] then
			rt.quota_blocks[pane_id] = nil
		end
	end
end

local function refresh_quota_blocks()
	if rt.unloaded or next(rt.quota_blocks) == nil then
		return
	end
	prune_quota_blocks()
	for _, block_cx in pairs(rt.quota_blocks) do
		pcall(function()
			block_cx:render()
		end)
	end
end

-- env.on_samples: set by lib/view (record_history)

local function refresh_ui()
	if env.on_samples then
		env.on_samples()
	end
	tern.chrome.refresh()
	refresh_quota_blocks()
end

local function home_dir(): string?
	for _, var in ipairs(PLATFORM.home_vars) do
		local home = env_nonempty(var)
		-- On Windows a HOME like `/c/Users/x` (Git Bash, MSYS) is not a path tern.fs can use.
		if home and (PLATFORM.dir_sep == "/" or PLATFORM.is_abs(home)) then
			return home
		end
	end
	return nil
end

-- tern.fs.read with a byte bound refuses a path whose last part is a symlink, with the same message as for a FIFO,
-- a device or a directory, and Tern has no call to tell them apart. So a refused path that exists is resolved by
-- `realpath` (argv, no shell; Unix only, absolute paths only) in the background; the target it names is then read
-- with the same bound, which still refuses a FIFO, a device or an oversize file. Until the first answer for a path the
-- read is pending: callers treat it as "not yet" (no broken config, no expired login, no warning), and when the last
-- lookup lands one detection pass (`links.settle`) asks the waiting sources again at their due time. Every answer is
-- kept, also "not a link" (realpath failed or named the path itself), and asked again in the background after
-- `links.TTL_MS` or a Refresh while the old answer is still used. A known target that fails to read (a link pointed
-- elsewhere, its old target gone) is looked up once more first, pending again until that answer lands.
local links: {
	TTL_MS: number,
	by_path: { [string]: { target: string?, at: number, retried: boolean? } }, -- retried: see read_file_safe
	pending: { [string]: boolean },
	dirty: boolean, -- a first answer or a changed one came in: settle when the last lookup lands
	restored: boolean, -- restore_claude ran (at the first detection pass that could read config.json)
	settle: () -> (),
	err_line: (e: any) -> string,
} = {
	TTL_MS = DETECT_MS - 10 * 1000, -- below DETECT_MS: `at` is stamped when the answer lands, so every pass re-checks
	by_path = {},
	pending = {},
	dirty = false,
	restored = false,
	settle = function() end,
	-- A caught Tern error for logs and the UI: its first line, without "runtime error: " (no Lua traceback).
	err_line = function(e: any): string
		local first = string.match(tostring(e), "^[^\n]*") or ""
		return trim((string.gsub(first, "^runtime error: ", "")))
	end,
}

-- (text, error, pending): pending while the first `realpath` answer for a refused path is on its way.
local function read_file_safe(path: string): (string?, string?, boolean)
	local ok, res = pcall(tern.fs.read, path, MAX_READ_BYTES)
	if ok then
		return res, nil, false
	end
	local err = links.err_line(res)
	if PLATFORM.dir_sep ~= "/" or string.sub(path, 1, 1) ~= "/" then
		return nil, err, false
	end
	local ok_ex, exists = pcall(tern.fs.exists, path)
	if not (ok_ex and exists == true) then
		return nil, err, false
	end
	-- Starts a lookup; false when it could not start (the known answer then counts as checked now).
	local function resolve(): boolean
		links.pending[path] = true
		local started = pcall(tern.process.run, { "realpath", path }, { timeout_ms = 2000 }, function(r)
			links.pending[path] = nil
			if rt.unloaded then
				return
			end
			local prev = links.by_path[path]
			local target: string? = nil
			if r.status == 0 and not r.timed_out then
				local out = trim(r.stdout or "")
				if string.sub(out, 1, 1) == "/" and out ~= path then
					target = out
				end
			elseif prev then
				-- A failed re-check keeps the earlier answer.
				target = prev.target
			end
			if prev == nil or prev.target ~= target then
				links.dirty = true
			end
			-- An unchanged answer keeps `retried`, so the same failed read is then an error, not another lookup.
			links.by_path[path] = {
				target = target,
				at = now_epoch_ms(),
				retried = if prev and prev.target == target then prev.retried else nil,
			}
			if links.dirty and next(links.pending) == nil then
				links.dirty = false
				links.settle()
			end
		end)
		if not started then
			links.pending[path] = nil
			local prev = links.by_path[path]
			links.by_path[path] = { target = if prev then prev.target else nil, at = now_epoch_ms(), retried = if prev then prev.retried else nil }
		end
		return started
	end
	local link = links.by_path[path]
	if (link == nil or now_epoch_ms() - link.at >= links.TTL_MS) and not links.pending[path] then
		resolve()
		link = links.by_path[path]
	end
	if link == nil then
		return nil, err, true
	end
	local target = link.target
	if not target then
		return nil, err, false
	end
	local ok_t, res_t = pcall(tern.fs.read, target, MAX_READ_BYTES)
	if not ok_t then
		-- The link may have been pointed elsewhere (its old target gone): looked up once more (or the lookup on its way
		-- counts), pending until it lands, which settles. Only a failure after that is an error.
		if not link.retried then
			link.retried = true
			if links.pending[path] or resolve() then
				links.dirty = true
				return nil, links.err_line(res_t), true
			end
		end
		return nil, links.err_line(res_t), false
	end
	link.retried = nil
	return res_t, nil, false
end

local function decode_json_safe(text: string): (any?, string?)
	local ok, res = pcall(tern.json.decode, text)
	if not ok then
		return nil, links.err_line(res)
	end
	return res, nil
end

local function split_tabs(line: string): { string }
	local cols: { string } = {}
	local start = 1
	while true do
		local idx = string.find(line, "\t", start, true)
		if not idx then
			table.insert(cols, string.sub(line, start))
			break
		end
		table.insert(cols, string.sub(line, start, idx - 1))
		start = idx + 1
	end
	return cols
end

env.CLAUDE_LIMITS_ARGS, env.CLAUDE_LIMITS_REQUEST, env.CLAUDE_LIMITS_TIMEOUT_MS = CLAUDE_LIMITS_ARGS, CLAUDE_LIMITS_REQUEST, CLAUDE_LIMITS_TIMEOUT_MS
env.AGY_JSON_ARGS, env.AGY_JSON_TIMEOUT_MS, env.GROK_ARGS = AGY_JSON_ARGS, AGY_JSON_TIMEOUT_MS, GROK_ARGS
env.AGY_ARGS, env.AGY_POLL_MS, env.AGY_TIMEOUT_MS, env.cancel_timer, env.clamp, env.CLAUDE_ARGS, env.CLAUDE_AUTH_ARGS, env.CLAUDE_AUTH_TIMEOUT_MS, env.CLAUDE_BACKOFF_MAX_MS, env.CLAUDE_POLL_MS, env.CLAUDE_TIMEOUT_MS, env.COPILOT_ARGS, env.CREDIT_BACKOFF_MAX_MS, env.CUSTOM_POLL_MS = AGY_ARGS, AGY_POLL_MS, AGY_TIMEOUT_MS, cancel_timer, clamp, CLAUDE_ARGS, CLAUDE_AUTH_ARGS, CLAUDE_AUTH_TIMEOUT_MS, CLAUDE_BACKOFF_MAX_MS, CLAUDE_POLL_MS, CLAUDE_TIMEOUT_MS, COPILOT_ARGS, CREDIT_BACKOFF_MAX_MS, CUSTOM_POLL_MS
env.cut_bytes, env.days_from_civil, env.decode_json_safe, env.DETECT_MS, env.detected, env.DISPLAY_KV_KEY, env.env_nonempty, env.FETCH_TIMEOUT_MS, env.format_countdown, env.gate, env.home_dir, env.kv_api_key = cut_bytes, days_from_civil, decode_json_safe, DETECT_MS, detected, DISPLAY_KV_KEY, env_nonempty, FETCH_TIMEOUT_MS, format_countdown, gate, home_dir, kv_api_key
env.kv_get, env.kv_set, env.latest, env.links, env.MANUAL_REFRESH_MIN_MS, env.native_path, env.now_epoch_ms, env.parse_iso_ms, env.PLATFORM, env.polls, env.read_file_safe, env.refresh_quota_blocks = kv_get, kv_set, latest, links, MANUAL_REFRESH_MIN_MS, native_path, now_epoch_ms, parse_iso_ms, PLATFORM, polls, read_file_safe, refresh_quota_blocks
env.refresh_ui, env.round, env.rt, env.split_tabs, env.TICK_MS, env.trim, env.warn_once, env.widget_tone_for_pct, env.wsl_apply, env.WSL_FOUND_KV, env.WSL_GH_HOSTS_REL, env.WSL_OFF_KV = refresh_ui, round, rt, split_tabs, TICK_MS, trim, warn_once, widget_tone_for_pct, wsl_apply, WSL_FOUND_KV, WSL_GH_HOSTS_REL, WSL_OFF_KV
env.wsl_path, env.WSL_PENDING_ID, env.wsl_root_for = wsl_path, WSL_PENDING_ID, wsl_root_for
end
