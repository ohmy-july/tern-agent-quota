--!strict
-- Configuration constants. Edit and run `tern plugin reload agent-quota` to apply.
local CLAUDE_USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
local CLAUDE_BETA_HEADER = "oauth-2025-04-20"

local CLAUDE_KEYCHAIN_SERVICE = "Claude Code-credentials"
local KEYCHAIN_TIMEOUT_MS = 10000

-- === Per-OS facts ===
-- Everything that differs between macOS, Linux and Windows lives in this one section, keyed by `tern.runtime.os`;
-- the code below asks `PLATFORM` and never looks at the OS itself. macOS and Linux share the Unix values. A path
-- is a home-relative suffix written with `/` (Windows' file APIs and `tern.fs` accept it; `PLATFORM.native` turns
-- a path into the OS's own separators where it is run as a program).
--   Verified on a Windows PC: ~/.claude/.credentials.json, ~/.codex, %APPDATA%\GitHub CLI\hosts.yml (gh's config
--   dir on Windows), ~/.local/bin, %LOCALAPPDATA%\Microsoft\WinGet\Links.
--   Kept as on Unix, unverified on Windows: ~/.gemini/oauth_creds.json, ~/.config/github-copilot/*.json, the
--   shell files in `profile_rels`.
type Platform = {
	keychain: boolean, -- the macOS login Keychain is a credential store here
	wsl: boolean, -- the `wsl` setting of config.json applies (see WSL below)
	home_vars: { string }, -- environment variables tried in order for the home directory
	home_missing: string, -- what a missing home is called in messages
	path_sep: string, -- separator between PATH entries
	dir_sep: string, -- the OS's own directory separator
	exe_suffixes: { string }, -- appended to a program name when looking for it ("" = the bare name)
	bin_dirs_home: { string }, -- extra program directories under the home directory
	bin_dirs_env: { { env: string, rel: string } }, -- ... under the directory an environment variable names
	bin_dirs_abs: { string }, -- ... at absolute paths
	node_versions_rel: string?, -- under home: one directory per Node version, each with a `bin` (nvm)
	claude_creds_rel: string, -- Claude Code's credentials file, under home
	codex_home_rel: string, -- Codex's data directory, under home (CODEX_HOME overrides it)
	gemini_creds_rel: string, -- Gemini CLI's OAuth file, under home
	copilot_editor_rels: { string }, -- Copilot editor plugins' token files (apps.json, hosts.json), under home
	gh_hosts: (home: string) -> { string }, -- GitHub CLI hosts.yml candidates, best first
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

local function unix_platform(keychain: boolean): Platform
	return {
		keychain = keychain,
		wsl = false,
		home_vars = { "HOME" },
		home_missing = "HOME",
		path_sep = ":",
		dir_sep = "/",
		exe_suffixes = { "" },
		-- Tern may be launched from the Dock without the login PATH, so also look in the usual install dirs and
		-- those of the common version managers (Volta, Bun, mise, asdf, pnpm, npm's prefix); every nvm Node too.
		bin_dirs_home = { "/.local/bin", "/.volta/bin", "/.bun/bin", "/.local/share/mise/shims", "/.asdf/shims", "/Library/pnpm", "/.npm-global/bin" },
		bin_dirs_env = {},
		bin_dirs_abs = { "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin" },
		node_versions_rel = "/.nvm/versions/node",
		claude_creds_rel = "/.claude/.credentials.json",
		codex_home_rel = "/.codex",
		gemini_creds_rel = "/.gemini/oauth_creds.json",
		copilot_editor_rels = { "/.config/github-copilot/apps.json", "/.config/github-copilot/hosts.json" },
		gh_hosts = function(home: string): { string }
			return { home .. "/.config/gh/hosts.yml" }
		end,
		profile_rels = { "/.profile", "/.zshenv", "/.zprofile", "/.zshrc", "/.bash_profile", "/.bashrc" },
		is_abs = function(path: string): boolean
			return string.sub(path, 1, 1) == "/"
		end,
	}
end

local PLATFORMS: { [string]: Platform } = {
	macos = unix_platform(true),
	linux = unix_platform(false),
	windows = {
		keychain = false,
		wsl = true,
		-- USERPROFILE first: Claude Code, Codex, gh and Gemini CLI keep their files there and ignore HOME on
		-- Windows. HOME is only a fallback; one in the MSYS form (`/c/Users/x`) is skipped by home_dir.
		home_vars = { "USERPROFILE", "HOME" },
		home_missing = "HOME/USERPROFILE",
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
		claude_creds_rel = "/.claude/.credentials.json",
		codex_home_rel = "/.codex",
		gemini_creds_rel = "/.gemini/oauth_creds.json",
		copilot_editor_rels = { "/.config/github-copilot/apps.json", "/.config/github-copilot/hosts.json" },
		gh_hosts = function(home: string): { string }
			local out: { string } = {}
			local appdata = env_nonempty("APPDATA")
			if appdata then
				table.insert(out, appdata .. "/GitHub CLI/hosts.yml")
			end
			table.insert(out, home .. "/.config/gh/hosts.yml")
			return out
		end,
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
-- Disconnect handlers, and gate.enabled before each poll sends) and where a pin is cleared (forget_source). Never on the draw.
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
-- `"wsl": { "distro": "Ubuntu", "home": "/home/you" }` in config.json lets the file-based sources (Claude's
-- credentials file, Gemini CLI's OAuth file, the GitHub CLI's hosts.yml) fall back to the files of a WSL distro, read
-- through `\\wsl.localhost\<distro>`. The distro and home are given in config.json, or found once after Turn on + Confirm
-- (see below, by trying the usual distro names); never otherwise. The login files are only read (the plugin writes
-- nothing there); the one thing run is `agy` and `codex` (see wslcli), through `wsl.exe`, when Windows has none. Touching that path starts a stopped distro, which is why it is opt-in, and why it is only
-- looked at when the Windows file is missing (Claude: or gives no usable token). Read only: no token is written
-- back or refreshed. `wsl_root` stays nil until a valid key or a found home turns it on, so no code path below touches a WSL path before then.
-- On Windows the Sources list has a "WSL fallback" row (On/Off), config or not. With a valid `wsl` key, that key wins:
-- default on, Off is kv `wsl_off`, `wsl_root` is then nil too, and `wsl_configured` keeps the root to turn it on again.
-- Without the key it is off, and Turn on + Confirm looks for the one WSL home that has a login file (wsl_discover,
-- only then; nothing under `\\wsl.localhost` is probed while off or in a detection pass) and keeps it in kv `wsl_found`.
type RtState = { wsl_root: string?, wsl_configured: string?, wsl_distro: string?, wsl_cfg_distro: string?, wsl_note: string?, detect_timer: TimerHandle?, claude_timer: TimerHandle?, agy_timer: TimerHandle?, claude_delay_ms: number, claude_in_flight: boolean, agy_in_flight: boolean, unloaded: boolean, last_claude_err: string?, last_agy_err: string?, last_claude_msg: string?, last_agy_msg: string?, tick_timer: TimerHandle?, last_manual_ms: number, display_mode: string }
-- Mutable chunk-scope state lives in this one table (a main chunk may hold only 200 register locals); a field the type marks optional starts nil.
-- rt.wsl_cfg_distro: the distro of a valid `wsl` key, kept while it is Off (for the Confirm line)
-- rt.wsl_note: why the last Turn on found nothing (shown on the row; memory only)
local rt: RtState = { claude_in_flight = false, agy_in_flight = false, unloaded = false, claude_delay_ms = 0, last_manual_ms = 0, display_mode = "used" } -- claude_delay_ms and display_mode are set again where they used to be declared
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

local AGY_ARGS = { "--print", "/usage", "--output-format", "text" }

-- Optional user config: the plugin's data dir (survives reinstalls), then the plugin dir. The first one found
-- gives the settings; the `enable`/`disable` lists of both are merged (see gate.scan).
local CONFIG_NAME = "config.json"
-- Subscription sources are opt-in: `gate.enabled(id)` (defined with the config reader below) is checked right
-- before every credential read, Keychain or process run and request of a source. `on`, `broken`, `off`, `found` and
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
	ids = { claude = true, agy = true, codex = true, copilot = true, gemini = true, kimi = true, zai = true, minimax = true,
		ollama = true, synthetic = true, ["opencode-go"] = true },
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
	-- Built-in API credit providers (config providers are known by their `providers[].id`).
	credit_ids = {
		opengateway = true,
		openrouter = true,
		deepseek = true,
		moonshot = true,
		siliconflow = true,
		ppio = true,
		novita = true,
		["vercel-ai-gateway"] = true,
	},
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
local AGY_TIMEOUT_MS = 45000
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

	-- Howard Hinnant civil-from-days inverse (UTC)
	local y = year - (if month <= 2 then 1 else 0)
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local doy = math.floor((153 * (month + (if month > 2 then -3 else 9)) + 2) / 5) + day - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	local days = era * 146097 + doe - 719468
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
local quota_blocks: { [number]: BlockCx } = {}

local function prune_quota_blocks()
	local ok, panes = pcall(tern.pane.list)
	if not ok or type(panes) ~= "table" then
		return
	end
	local live: { [number]: boolean } = {}
	for _, p: any in ipairs(panes) do
		live[p.pane] = true
	end
	for pane_id in pairs(quota_blocks) do
		if not live[pane_id] then
			quota_blocks[pane_id] = nil
		end
	end
end

local function refresh_quota_blocks()
	if rt.unloaded then
		return
	end
	prune_quota_blocks()
	for _, block_cx in pairs(quota_blocks) do
		pcall(function()
			block_cx:render()
		end)
	end
end

local on_samples: (() -> ())? = nil

local function refresh_ui()
	if on_samples then
		on_samples()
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
	claude_local: boolean, -- a local-only Claude read (poll_claude(true)) was pending: run again at settle
	settle: () -> (),
	err_line: (e: any) -> string,
} = {
	TTL_MS = DETECT_MS - 10 * 1000, -- below DETECT_MS: `at` is stamped when the answer lands, so every pass re-checks
	by_path = {},
	pending = {},
	dirty = false,
	restored = false,
	claude_local = false,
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
local claude_seen: () -> ()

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
		claude_seen()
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

-- === Credit providers (registry) ===

local function num(v: any): number?
	if type(v) == "number" then
		return if v == v and v ~= math.huge and v ~= -math.huge then v else nil
	elseif type(v) == "string" and (string.match(v, "^%s*[+-]?%d+%.?%d*[eE][+-]?%d+%s*$") or string.match(v, "^%s*[+-]?%.%d+[eE][+-]?%d+%s*$") or string.match(v, "^%s*[+-]?%d+%.?%d*%s*$") or string.match(v, "^%s*[+-]?%.%d+%s*$")) then
		local n = tonumber(v)
		return if n and n == n and n ~= math.huge and n ~= -math.huge then n else nil
	end
	return nil
end

-- https://apis.opengateway.ai/v1/credits -> { balance, key = { status, spending_limit } }
local function parse_opengateway(body: any): (CreditFields?, string?)
	if type(body) ~= "table" or type(body.balance) ~= "number" then
		return nil, "response missing balance"
	end
	local key_info = if type(body.key) == "table" then body.key else nil
	return {
		balance = body.balance,
		status = if key_info and type(key_info.status) == "string" then key_info.status else "unknown",
		limit = if key_info and type(key_info.spending_limit) == "number" then key_info.spending_limit else nil,
	}, nil
end

-- https://openrouter.ai/docs/api-reference/get-credits (management key):
-- { data = { total_credits, total_usage } }
local function parse_openrouter_credits(body: any): (CreditFields?, string?)
	local d: any = if type(body) == "table" then body.data else nil
	if type(d) ~= "table" or type(d.total_credits) ~= "number" or type(d.total_usage) ~= "number" then
		return nil, "response missing data.total_credits/total_usage"
	end
	return { balance = d.total_credits - d.total_usage, total = d.total_credits, used = d.total_usage }, nil
end

-- https://openrouter.ai/docs/api-reference/limits (any key): { data = { limit, limit_remaining, usage } };
-- limit/limit_remaining are null (dropped by the decoder) for keys without a credit limit.
local function parse_openrouter_key(body: any): (CreditFields?, string?)
	local d: any = if type(body) == "table" then body.data else nil
	if type(d) ~= "table" then
		return nil, "response missing data"
	end
	if type(d.limit_remaining) == "number" then
		return { balance = d.limit_remaining, total = num(d.limit), note = "key limit" }, nil
	elseif type(d.usage) == "number" then
		return { used = d.usage, note = "key has no limit" }, nil
	end
	return nil, "response missing data.limit_remaining/usage"
end

-- Built-in providers. Adding one = one entry here plus a parser above; detection, polling, backoff,
-- the combined widget and the block rows are generic. Add a `widget` id for a dedicated widget.
local BUILTIN_PROVIDERS: { CreditProvider } = {
	{
		id = "opengateway",
		name = "OpenGateway",
		icon = "sparkle",
		env = { "OPENGATEWAY_API_KEY" },
		endpoints = { { url = "https://apis.opengateway.ai/v1/credits", parse = parse_opengateway } },
		header = "Authorization",
		scheme = "Bearer",
		poll_ms = 120 * 1000,
		widget = "credit",
	},
	{
		id = "openrouter",
		name = "OpenRouter",
		icon = "provider-openrouter",
		env = { "OPENROUTER_API_KEY" },
		-- Account balance needs a management key; a regular key falls back to its own limit/usage.
		endpoints = {
			{ url = "https://openrouter.ai/api/v1/credits", parse = parse_openrouter_credits },
			{ url = "https://openrouter.ai/api/v1/key", parse = parse_openrouter_key },
		},
		header = "Authorization",
		scheme = "Bearer",
		poll_ms = 300 * 1000,
		widget = "openrouter",
	},
	-- The providers below have no widget of their own and no icon in this table: `sparkle`, or Tern's
	-- `provider-<logo>` once icons/providers/<logo>.svg is here (set at load, below), as for a config provider.
	-- Their parsers follow the providers' API docs (the shapes are in the comments; not checked against live
	-- accounts). Numeric strings are accepted (`num`).
	{
		id = "deepseek",
		name = "DeepSeek",
		icon = "sparkle",
		env = { "DEEPSEEK_API_KEY" },
		-- { is_available, balance_infos = { { currency = "CNY" | "USD", total_balance = "1.00", … } } }
		endpoints = {
			{
				url = "https://api.deepseek.com/user/balance",
				parse = function(body: any): (CreditFields?, string?)
					local infos: any = if type(body) == "table" then body.balance_infos else nil
					local pick: any = nil
					if type(infos) == "table" then
						-- Valid entries only. The USD one when it holds money, else the first with money, else USD or the first.
						local first, usd, funded, neg: any = nil, nil, nil, nil
						for _, info: any in ipairs(infos) do
							local v = if type(info) == "table" then num(info.total_balance) else nil
							if v ~= nil and v < 0 then
								neg = neg or info
							elseif v ~= nil then
								first = first or info
								if string.upper(tostring(info.currency)) == "USD" then
									usd = usd or info
									if v > 0 then
										funded = info
										break
									end
								elseif v > 0 then
									funded = funded or info
								end
							end
						end
						pick = funded or usd or first or neg
					end
					local balance = if pick then num(pick.total_balance) else nil
					if balance == nil then
						return nil, "response missing balance_infos[].total_balance"
					end
					return {
						balance = balance,
						currency = if string.upper(tostring(pick.currency)) == "CNY" then "CNY" else "USD",
						status = if body.is_available == false then "unavailable" else nil,
					},
						nil
				end,
			},
		},
		header = "Authorization",
		scheme = "Bearer",
		poll_ms = 300 * 1000,
	},
	{
		id = "moonshot",
		name = "Moonshot (Kimi API)",
		icon = "sparkle",
		env = { "MOONSHOT_API_KEY" },
		-- { data = { available_balance, voucher_balance, cash_balance } }, CNY
		endpoints = {
			{
				url = "https://api.moonshot.cn/v1/users/me/balance",
				parse = function(body: any): (CreditFields?, string?)
					local d: any = if type(body) == "table" then body.data else nil
					local balance = if type(d) == "table" then num(d.available_balance) else nil
					if balance == nil then
						return nil, "response missing data.available_balance"
					end
					return { balance = balance, currency = "CNY" }, nil
				end,
			},
		},
		header = "Authorization",
		scheme = "Bearer",
		poll_ms = 300 * 1000,
	},
	{
		id = "siliconflow",
		name = "SiliconFlow",
		icon = "sparkle",
		env = { "SILICONFLOW_API_KEY" },
		-- { data = { totalBalance = "…", … } }, CNY
		endpoints = {
			{
				url = "https://api.siliconflow.cn/v1/user/info",
				parse = function(body: any): (CreditFields?, string?)
					local d: any = if type(body) == "table" then body.data else nil
					local balance = if type(d) == "table" then num(d.totalBalance) else nil
					if balance == nil then
						return nil, "response missing data.totalBalance"
					end
					return { balance = balance, currency = "CNY" }, nil
				end,
			},
		},
		header = "Authorization",
		scheme = "Bearer",
		poll_ms = 300 * 1000,
	},
	{
		id = "ppio",
		name = "PPIO",
		icon = "sparkle",
		env = { "PPIO_API_KEY" },
		-- { availableBalance = "…" } in 1/10000 CNY
		endpoints = {
			{
				url = "https://api.ppio.com/openapi/v1/billing/balance/detail",
				parse = function(body: any): (CreditFields?, string?)
					local units = if type(body) == "table" then num(body.availableBalance) else nil
					if units == nil then
						return nil, "response missing availableBalance"
					end
					return { balance = units / 10000, currency = "CNY" }, nil
				end,
			},
		},
		header = "Authorization",
		scheme = "Bearer",
		poll_ms = 300 * 1000,
	},
	{
		id = "novita",
		name = "Novita AI",
		icon = "sparkle",
		env = { "NOVITA_API_KEY" },
		-- { availableBalance = "…" } in 1/10000 USD
		endpoints = {
			{
				url = "https://api.novita.ai/openapi/v1/billing/balance/detail",
				parse = function(body: any): (CreditFields?, string?)
					local units = if type(body) == "table" then num(body.availableBalance) else nil
					if units == nil then
						return nil, "response missing availableBalance"
					end
					return { balance = units / 10000 }, nil
				end,
			},
		},
		header = "Authorization",
		scheme = "Bearer",
		poll_ms = 300 * 1000,
	},
	{
		id = "vercel-ai-gateway",
		name = "Vercel AI Gateway",
		icon = "sparkle",
		logo = "vercel",
		env = { "AI_GATEWAY_API_KEY" },
		-- { balance = "…", total_used = "…" }, USD
		endpoints = {
			{
				url = "https://ai-gateway.vercel.sh/v1/credits",
				parse = function(body: any): (CreditFields?, string?)
					local balance = if type(body) == "table" then num(body.balance) else nil
					if balance == nil then
						return nil, "response missing balance"
					end
					return { balance = balance, used = num(body.total_used) }, nil
				end,
			},
		},
		header = "Authorization",
		scheme = "Bearer",
		poll_ms = 300 * 1000,
	},
}

local RESERVED_IDS: { [string]: boolean } = { claude = true, agy = true, shell = true }
for _, p in ipairs(BUILTIN_PROVIDERS) do
	RESERVED_IDS[p.id] = true
	-- The widget-less built-ins take Tern's `provider-<logo>` icon only with the logo file here, like a config provider.
	if p.widget == nil and p.icon == "sparkle" then
		local logo = p.logo or p.id
		if path_exists("icons/providers/" .. logo .. ".svg") then
			p.icon = "provider-" .. logo
		end
	end
end

-- Current registry (built-ins + config providers), rebuilt every detection pass.
local credit_providers: { CreditProvider } = BUILTIN_PROVIDERS
local credit_by_id: { [string]: CreditProvider } = {}
local credit_state: { [string]: CreditState } = {}

-- Config problems are logged once per distinct message per load.
local config_warned: { [string]: boolean } = {}

local function config_warn(msg: string)
	if not config_warned[msg] then
		config_warned[msg] = true
		tern.log.warn("agent-quota: config " .. msg)
	end
end

-- Same once-only rule, at info level: a note, not a problem.
local function config_note(msg: string)
	if not config_warned[msg] then
		config_warned[msg] = true
		tern.log.info("agent-quota: config " .. msg)
	end
end

local function valid_env_name(name: any): boolean
	return type(name) == "string" and string.match(name, "^[%a_][%w_]*$") ~= nil
end

local function string_list(raw: any): { string }
	local out: { string } = {}
	if type(raw) == "table" then
		for _, v in ipairs(raw) do
			if type(v) == "string" and v ~= "" then
				table.insert(out, v)
			end
		end
	end
	return out
end

local function json_path(root: any, path: string): any
	local cur = root
	for seg in string.gmatch(path, "[^%.]+") do
		if type(cur) ~= "table" then
			return nil
		end
		local idx = tonumber(seg)
		cur = if idx then cur[idx] else cur[seg]
	end
	return cur
end

-- A config `providers` entry: { id, name?, logo?, env, url, balance? | total+used, header?, scheme?, currency? }.
local function custom_provider(e: any): (CreditProvider?, string?)
	if type(e) ~= "table" then
		return nil, "providers entry is not an object"
	end
	local id: any = e.id
	-- At most 58 characters: card row ids built from it (`ask:<id>`, `api:<id>`) may be 64.
	if type(id) ~= "string" or not string.match(id, "^[%w_-]+$") or #id > 58 then
		return nil, "provider id must match [A-Za-z0-9_-]+ (at most 58 characters)"
	end
	if RESERVED_IDS[string.lower(id)] then
		return nil, "provider id '" .. id .. "' is reserved"
	end
	-- The authority (between `://` and the first `/`, `?` or `#`) may not carry userinfo: `http://localhost:1@evil/`
	-- would otherwise pass as localhost. Plain http only to this machine: exactly localhost or 127.0.0.1, any port.
	local url = e.url
	local scheme, authority = nil, nil
	if type(url) == "string" then
		scheme, authority = string.match(url, "^(https?)://([^/?#]*)")
	end
	local host = if authority then string.gsub(authority, ":%d+$", "") else nil
	if
		type(url) ~= "string"
		or not authority
		or authority == ""
		or string.find(authority, "[@\\%s]")
		or (scheme == "http" and host ~= "localhost" and host ~= "127.0.0.1")
	then
		return nil, id .. ": url must be https:// (or http://localhost, http://127.0.0.1) without user info"
	end
	local env: { string } = {}
	for _, n in ipairs(string_list(e.env)) do
		if valid_env_name(n) then
			table.insert(env, n)
		end
	end
	if #env == 0 then
		return nil, id .. ": env must list at least one variable name"
	end
	local bal_path = if type(e.balance) == "string" then e.balance else nil
	local tot_path = if type(e.total) == "string" then e.total else nil
	local used_path = if type(e.used) == "string" then e.used else nil
	if not bal_path and not (tot_path and used_path) then
		return nil, id .. ": set balance, or total and used (JSON paths)"
	end
	-- "USD" (default) or "CNY"; anything else is shown as USD.
	local cur_in: any = if type(e.currency) == "string" then string.upper(e.currency) else e.currency
	local currency: string? = if cur_in == "CNY" then "CNY" else nil
	if cur_in ~= nil and cur_in ~= "CNY" and cur_in ~= "USD" then
		config_warn(id .. ": currency must be \"USD\" or \"CNY\"; using USD")
	end
	local function parse(body: any): (CreditFields?, string?)
		local total = if tot_path then num(json_path(body, tot_path)) else nil
		local used = if used_path then num(json_path(body, used_path)) else nil
		local balance = if bal_path then num(json_path(body, bal_path)) else nil
		if balance == nil and total ~= nil and used ~= nil then
			balance = total - used
		end
		if balance == nil then
			return nil, "balance not found at configured path"
		end
		return { balance = balance, total = total, used = used, currency = currency }, nil
	end
	-- `logo` (default: the id) picks one of the local logo files (`icons/providers/<logo>.svg`), named like Tern's own provider icons.
	local logo: string = if type(e.logo) == "string" and string.match(e.logo, "^[%w%-]+$") then e.logo else id
	local ok_logo, has_logo = pcall(tern.fs.exists, "icons/providers/" .. logo .. ".svg")
	local known = ok_logo and has_logo == true
	return {
		id = id,
		logo = if known then logo else nil,
		name = if type(e.name) == "string" and e.name ~= "" then cut_bytes(e.name, 60) else id,
		icon = if known then "provider-" .. logo else "sparkle",
		env = env,
		endpoints = { { url = url, parse = parse } },
		header = if type(e.header) == "string" and e.header ~= "" then e.header else "Authorization",
		scheme = if type(e.scheme) == "string" then e.scheme else "Bearer",
		poll_ms = CUSTOM_POLL_MS,
	},
		nil
end

type Config = {
	broken: boolean,
	key_command: { [string]: { string } },
	key_files: { string },
	wsl_root: string?, -- `wsl` setting: the UNC root of the WSL home (Windows only; see WSL)
	wsl_distro: string?, -- its distro name (for the Sources row)
	extra_env: { [string]: { string } },
	providers: { CreditProvider },
	on: { [string]: boolean }, -- subscription sources turned on (gate.scan: every config file, merged, fail-closed)
	provider_ids: { string }, -- raw `providers[].id`, valid or not
	pending: boolean, -- a symlinked config.json is still being resolved (gate.scan): nothing here is known yet
}

-- What turns a source on: `(config enable ∪ kv connected) − kv disconnected − config disable`, for subscription
-- sources and API credit providers (built-in and config `providers`, by lower-case id). Every existing config.json
-- (data dir and plugin dir) is read and their lists are merged; `disable` always wins, also over a click. A Connect
-- of a config provider holds the host of its `url` and lapses when that host changes; `enable` is consent by itself.
-- Fail closed: an existing file that cannot be read or parsed as an object, an `enable`/`disable` that is not a list
-- of strings or an id that is none of the above leaves every source off, whatever was clicked. kv
-- `connected`/`disconnected` are written only by the Confirm and Disconnect handlers; no other kv key (older
-- versions' included) can turn anything on. Compatibility: up to 0.2.0 there was also a source `shell` (a login-shell
-- capture, setting `shell_env`). A `shell_env` of any value, `shell` in `enable`/`disable` and an old kv Connect of it
-- are ignored (they neither turn anything on nor count as errors); the id stays reserved (RESERVED_IDS).
-- Returns (on, broken, off in config, pending). Pending: a symlinked config.json is still being resolved
-- (read_file_safe); until then every source is off, quietly (no warning), as if broken.
gate.scan = function(fresh: boolean?): ({ [string]: boolean }, boolean, { [string]: boolean }, boolean)
	-- One file as a JSON object, or nil (and whether its read is pending). A top level that is not an object (`[]`
	-- decodes to an empty table too, so the text is checked) does not count.
	local function read_object(path: string): (any?, boolean)
		local text, _, pending = read_file_safe(path)
		if not text then
			return nil, pending
		end
		if string.sub(text, 1, 3) == "\239\187\191" then
			text = string.sub(text, 4)
		end
		if not string.match(text, "^%s*{") then
			return nil, false
		end
		local raw = decode_json_safe(text)
		return if type(raw) == "table" then raw else nil, false
	end
	local on: { [string]: boolean } = {}
	local off: { [string]: boolean } = {}
	local bad = false
	local raws: { { path: string, raw: any } } = {}
	-- Config providers: lower-case id -> the host of its url (first file wins, as for the providers themselves).
	local hosts: { [string]: string } = {}
	local pending = false
	for _, path in ipairs(gate.paths) do
		if path_exists(path) then
			local raw, waits = read_object(path)
			if waits then
				pending = true
			elseif raw == nil then
				bad = true
				config_warn(path .. " could not be read as a JSON object")
			else
				table.insert(raws, { path = path, raw = raw })
				if type(raw.providers) == "table" then
					for _, e: any in ipairs(raw.providers) do
						if type(e) == "table" and type(e.id) == "string" and e.id ~= "" then
							local id = string.lower(e.id)
							if hosts[id] == nil then
								local host = if type(e.url) == "string" then string.match(e.url, "^https?://([^/?#]*)") else nil
								hosts[id] = string.lower(host or "")
							end
						end
					end
				end
			end
		end
	end
	if pending then
		return {}, true, {}, true
	end
	gate.hosts = hosts
	local function known(id: string): boolean
		-- `shell` is never known, also when a (rejected) `providers` entry carries that id: no consent carries over.
		return id ~= "shell" and (gate.ids[id] == true or gate.credit_ids[id] == true or hosts[id] ~= nil)
	end
	for _, item in ipairs(raws) do
		local path, raw = item.path, item.raw
		for _, field in ipairs({ "enable", "disable" }) do
			local list = raw[field]
			if list ~= nil then
				local n = 0
				if type(list) == "table" then
					for _ in pairs(list) do
						n += 1
					end
				end
				if type(list) ~= "table" or n ~= #list then
					bad = true
					config_warn(path .. ": " .. field .. " must be a list of source ids")
				else
					for _, v in ipairs(list) do
						local id = if type(v) == "string" then string.lower(trim(v)) else nil
						if id == "shell" then
							config_warn(path .. ": 'shell' in " .. field .. " is no longer a source; ignored")
						elseif id and known(id) then
							if field == "enable" then
								-- A config entry with a built-in's id does not consent to the built-in (its key would go
								-- to another host than the entry's url); a Connect click on the built-in does.
								if not (gate.new_ids[id] and hosts[id] ~= nil) then
									on[id] = true
								end
							else
								off[id] = true
							end
						else
							bad = true
							config_warn(path .. ": unknown " .. field .. " entry " .. (if type(v) == "string" then "'" .. v .. "'" else type(v)))
						end
					end
				end
			end
		end
		if raw.shell_env ~= nil then
			config_warn(path .. ": shell_env is no longer used; ignored")
		end
	end
	if bad then
		config_warn("config.json has a problem: every source (subscriptions, API credit) is off until it is fixed")
		return {}, true, {}, false
	end
	local connected, disconnected = gate.clicks(fresh)
	for id, consent in pairs(connected) do
		-- A config provider's Connect holds its url's host; another host (or a provider no longer configured) needs a
		-- new Connect.
		local custom = hosts[id] ~= nil and not gate.credit_ids[id]
		if known(id) and ((custom and consent == hosts[id]) or (not custom and consent == true)) then
			on[id] = true
		end
	end
	for id in pairs(disconnected) do
		on[id] = nil
	end
	for id in pairs(off) do
		on[id] = nil
	end
	return on, false, off, false
end

gate.enabled = function(id: string): boolean
	local on = gate.scan(true)
	return on[string.lower(id)] == true
end

-- kv `connected` and `disconnected`: { [id] = true | "<host>" } (a config provider's Connect holds its url's host),
-- written only by the Confirm and Disconnect handlers.
gate.clicks = function(fresh: boolean?): ({ [string]: any }, { [string]: any })
	local out: { { [string]: any } } = {}
	for i, key in ipairs({ "connected", "disconnected" }) do
		local set: { [string]: any } = {}
		local raw = kv_get(key, fresh)
		if type(raw) == "table" then
			for id, flag in pairs(raw) do
				if type(id) == "string" and string.match(id, "^[%w_%-]+$") and (flag == true or type(flag) == "string") then
					set[string.lower(id)] = flag
				end
			end
		end
		out[i] = set
	end
	return out[1], out[2]
end

local function load_config(fresh: boolean?): Config
	local on, broken, _, pending = gate.scan(fresh)
	local cfg: Config = { key_command = {}, key_files = {}, extra_env = {}, providers = {}, on = on, broken = broken, provider_ids = {}, pending = pending }
	if pending then
		return cfg
	end
	for _, path in ipairs(gate.paths) do
		if path_exists(path) then
			local text, read_err, waits = read_file_safe(path)
			if waits then
				cfg.pending, cfg.broken = true, true
				return cfg
			elseif not text then
				config_warn(path .. " unreadable (" .. tostring(read_err) .. ")")
				return cfg
			end
			if string.sub(text, 1, 3) == "\239\187\191" then
				text = string.sub(text, 4)
			end
			local raw, dec_err = decode_json_safe(text)
			if type(raw) ~= "table" then
				config_warn(path .. " is not a JSON object (" .. tostring(dec_err) .. ")")
				return cfg
			end
			cfg.key_files = string_list(raw.key_files)
			if raw.wsl ~= nil then
				if not PLATFORM.wsl then
					-- Info only: a config shared between machines is fine.
					config_note(path .. ": wsl is only used on Windows; ignored")
				elseif type(raw.wsl) ~= "table" then
					config_warn(path .. ": wsl must be an object with distro and home; skipped")
				else
					local root, why = wsl_root_for(raw.wsl.distro, raw.wsl.home)
					if root then
						cfg.wsl_root = root
						cfg.wsl_distro = raw.wsl.distro
					else
						config_warn(path .. ": wsl skipped: " .. tostring(why))
					end
				end
			end
			if type(raw.key_command) == "table" then
				for id, argv in pairs(raw.key_command) do
					local list = string_list(argv)
					if type(id) == "string" and #list > 0 then
						cfg.key_command[id] = list
					else
						config_warn("key_command entries must be non-empty argument lists")
					end
				end
			end
			if type(raw.extra_env) == "table" then
				for id, names in pairs(raw.extra_env) do
					if type(id) == "string" then
						local list: { string } = {}
						for _, n in ipairs(string_list(names)) do
							if valid_env_name(n) then
								table.insert(list, n)
							end
						end
						cfg.extra_env[id] = list
					end
				end
			end
			local seen: { [string]: boolean } = {}
			if type(raw.providers) == "table" then
				for _, e in ipairs(raw.providers) do
					if type(e) == "table" and type(e.id) == "string" then
						table.insert(cfg.provider_ids, e.id)
					end
					local p, err = custom_provider(e)
					local eid: string? = if type(e) == "table" and type(e.id) == "string" then e.id else nil
					local cid = if eid then string.lower(eid) else nil
					if not p and cid and gate.new_ids[cid] then
						-- Renamed ids: the built-in now answers to this id. Nothing set for it in this file (enable,
						-- extra_env, key_command) may send a key to the built-in's host instead of the entry's url.
						config_warn(
							"provider id '" .. tostring(eid) .. "' is now a built-in source (renamed ids): rename your entry, and remove or rename the same id in enable, extra_env and key_command too (they now refer to the built-in). "
								.. "Until then they are ignored, so no key is sent to the built-in host; use Connect in Sources to turn the built-in on"
						)
						for _, tbl in ipairs({ cfg.key_command, cfg.extra_env }) do
							for k in pairs(tbl) do
								if string.lower(k) == cid then
									tbl[k] = nil
								end
							end
						end
					elseif p and seen[string.lower(p.id)] then
						config_warn("duplicate provider id '" .. p.id .. "'")
					elseif p then
						seen[string.lower(p.id)] = true
						table.insert(cfg.providers, p)
					else
						config_warn(err or "invalid provider entry")
					end
				end
			end
			return cfg
		end
	end
	return cfg
end

-- `[export ]NAME=value` lines for the wanted names; the last literal value wins. A value the shell would expand
-- (`$VAR`, `${…}`, `$(…)` or backticks, bare or in double quotes) cannot be evaluated here and is skipped; inside
-- single quotes they are literal and kept.
local function parse_env_assignments(text: string, wanted: { [string]: boolean }): { [string]: string }
	local found: { [string]: string } = {}
	for raw_line in string.gmatch(text, "[^\n]+") do
		local line = string.gsub(raw_line, "\r$", "")
		local name, rest = string.match(line, "^%s*export%s+([%a_][%w_]*)=(.*)$")
		if not name then
			name, rest = string.match(line, "^%s*([%a_][%w_]*)=(.*)$")
		end
		if name and rest and wanted[name] then
			local quote, quoted = string.match(rest, "^([\"'])(.-)%1")
			local val = quoted or string.match(rest, "^([^%s#\"']+)")
			local literal = quote == "'" or (val ~= nil and not string.find(val, "[%$`\\]"))
			if val and val ~= "" and literal then
				found[name] = val
			end
		end
	end
	return found
end

-- Also whether a file's read is pending (a symlink still being resolved): then its keys are not known yet.
local function read_env_files(paths: { string }, wanted: { [string]: boolean }, warn_missing: boolean): ({ { [string]: string } }, boolean)
	local maps: { { [string]: string } } = {}
	local pending = false
	for _, path in ipairs(paths) do
		if path_exists(path) then
			local text, err, waits = read_file_safe(path)
			if text then
				table.insert(maps, parse_env_assignments(text, wanted))
			elseif waits then
				pending = true
			elseif warn_missing then
				config_warn("key file " .. path .. " unreadable (" .. tostring(err) .. ")")
			end
		elseif warn_missing then
			config_warn("key file " .. path .. " not found")
		end
	end
	return maps, pending
end

local function lookup(maps: { { [string]: string } }, names: { string }): string?
	for _, m in ipairs(maps) do
		for _, name in ipairs(names) do
			local v = m[name]
			if v then
				return v
			end
		end
	end
	return nil
end

-- Whether a variable name is set to a non-empty value in the environment, a shell profile or a key file.
local function name_set(name: string, profiles: { { [string]: string } }, extra: { { [string]: string } }): boolean
	local v = tern.getenv(name)
	return (type(v) == "string" and v ~= "") or lookup(profiles, { name }) ~= nil or lookup(extra, { name }) ~= nil
end

-- Keys that only exist once a program has run: the user's `key_command`s. They run in the background; their
-- results are cached and picked up by the next detection pass.
local KEY_RUN_TIMEOUT_MS = 10000

-- Each runs once per load, again on Refresh or when its input (`signature`) changes; never on a timer, since a
-- vault may prompt.
type KeyRun = { done: boolean?, signature: string?, running: boolean, forced: boolean?, retry: TimerHandle? }

local command_values: { [string]: string } = {}
local command_runs: { [string]: KeyRun } = {}
local redetect_keys: () -> ()

-- Not more often than every 10 minutes across reloads either (kv `polls`, `run:<id>`), unless Refresh asked or the
-- input changed; a run held back is tried again when its cooldown ends.
local function key_run_due(run: KeyRun, signature: string, cool_id: string): boolean
	if run.running or (run.done and run.signature == signature) then
		return false
	end
	local wait, saved = polls.wait(cool_id)
	if wait > 0 and not run.forced and not run.done and type(saved) == "table" and saved.signature == signature then
		if not run.retry then
			run.retry = tern.timer(wait + 1000, function()
				run.retry = nil
				redetect_keys()
			end)
		end
		return false
	end
	run.forced = nil
	polls.note(cool_id, 10 * 60 * 1000, { signature = signature })
	return true
end

-- Cached values stay in use until a newer run replaces them.
local function expire_key_runs()
	for _, run in pairs(command_runs) do
		run.done = false
		run.forced = true
	end
end

local function run_for_key(run: KeyRun, signature: string, what: string, argv: { string }, apply: (string) -> boolean)
	run.running = true
	run.signature = signature
	local function done()
		run.running = false
		run.done = true
	end
	local ok = pcall(tern.process.run, argv, { timeout_ms = KEY_RUN_TIMEOUT_MS, cwd = home_dir() }, function(res)
		done()
		if rt.unloaded then
			return
		end
		-- Output holds secrets: only the outcome is ever logged.
		if res.status ~= 0 or not apply(res.stdout) then
			config_warn(what .. " gave no keys (status " .. tostring(res.status) .. ", timed out " .. tostring(res.timed_out) .. ")")
			return
		end
		redetect_keys()
	end)
	if not ok then
		done()
		config_warn(what .. " could not start")
	end
end

local function run_key_command(id: string, argv: { string })
	-- Only for a source that is on: a key_command may prompt, and its output is a key.
	if not gate.enabled(id) then
		return
	end
	local run = command_runs[id]
	if not run then
		run = ({ running = false } :: KeyRun)
		command_runs[id] = run
	end
	local signature = table.concat(argv, "\0")
	if not key_run_due(run, signature, "run:" .. id) then
		return
	end
	run_for_key(run, signature, "key_command for " .. id, argv, function(out)
		if not gate.enabled(id) then
			return false
		end
		local value = string.match(out, "^%s*([^%s]+)")
		command_values[id] = value
		return value ~= nil
	end)
end

-- key_command -> Tern's env -> shell profile files -> plugin kv `<id>_api_key` -> config key files.
local function find_key(p: { id: string, env: { string } }, profiles: { { [string]: string } }, extra: { { [string]: string } }): string?
	if command_values[p.id] then
		return command_values[p.id]
	end
	for _, name in ipairs(p.env) do
		local v = tern.getenv(name)
		if type(v) == "string" and v ~= "" then
			return v
		end
	end
	local from_profile = lookup(profiles, p.env)
	if from_profile then
		return from_profile
	end
	local kv_val = kv_api_key(p.id)
	if kv_val then
		return kv_val
	end
	return lookup(extra, p.env)
end

local function set_credit_error(p: CreditProvider, st: CreditState, err_key: string, msg: string)
	local prev = st.last_err
	st.last_err = err_key
	warn_once(prev, err_key, p.id, msg)
end

local poll_credit: (id: string) -> ()

-- The saved numbers follow the sample: good ones are kept for a reload, and none (a rejected key) clears them.
local function schedule_credit(id: string, st: CreditState)
	if rt.unloaded or credit_state[id] ~= st then
		return
	end
	cancel_timer(st.timer)
	local s = st.sample
	local good = s ~= nil and s.ok == true
	polls.note("credit:" .. id, st.delay_ms, if good then s else nil, not good)
	polls.arm(st, st.delay_ms, poll_credit, id)
end

-- Keeps the last good sample on transient failures. The next ask is armed before the redraw, so a drawing error
-- cannot end the poll chain.
local function credit_failed(id: string, st: CreditState, now_ms: number)
	local had_ok = st.sample ~= nil and (st.sample :: CreditSample).ok
	if not had_ok then
		st.sample = { ok = false, observed_ms = now_ms }
	end
	schedule_credit(id, st)
	if had_ok then
		refresh_quota_blocks()
	else
		refresh_ui()
	end
end

poll_credit = function(id: string)
	local p = credit_by_id[id]
	local st = credit_state[id]
	if rt.unloaded or not p or not st or st.in_flight or st.key == "" then
		return
	end
	-- Right before the key leaves: a provider that was disconnected (or left `enable`) is not asked.
	if not gate.enabled(p.id) then
		return
	end
	if st.endpoint > #p.endpoints then
		st.endpoint = 1
	end
	local ep = p.endpoints[st.endpoint]
	local auth = if p.scheme ~= "" then p.scheme .. " " .. st.key else st.key
	st.in_flight = true
	local ok_fetch = pcall(tern.fetch, ep.url, {
		headers = { [p.header] = auth },
		timeout_ms = FETCH_TIMEOUT_MS,
	}, function(res: FetchResult)
		st.in_flight = false
		if rt.unloaded or credit_state[id] ~= st then
			return
		end
		local cb_now = now_epoch_ms()
		if res.error or res.status == 429 or res.status >= 500 then
			st.delay_ms = polls.backoff(st.delay_ms, CREDIT_BACKOFF_MAX_MS, res.headers)
			if res.error then
				set_credit_error(p, st, "net:" .. tostring(res.error), "fetch failed: " .. tostring(res.error))
			else
				set_credit_error(p, st, "http_" .. tostring(res.status), "HTTP " .. tostring(res.status))
			end
			credit_failed(id, st, cb_now)
			return
		end
		st.delay_ms = p.poll_ms
		if (res.status == 401 or res.status == 403) and st.endpoint < #p.endpoints then
			st.endpoint += 1
			poll_credit(id)
			return
		end
		if res.status == 401 or res.status == 403 then
			set_credit_error(p, st, "auth_" .. tostring(res.status), "HTTP " .. tostring(res.status) .. " (key <set> rejected)")
			st.sample = { ok = false, observed_ms = cb_now }
			schedule_credit(id, st)
			refresh_ui()
			return
		end
		if res.status < 200 or res.status >= 300 then
			set_credit_error(p, st, "http_" .. tostring(res.status), "HTTP " .. tostring(res.status))
			credit_failed(id, st, cb_now)
			return
		end

		local body, dec_err = decode_json_safe(res.body)
		local fields: CreditFields?, parse_err: string? = nil, nil
		if body ~= nil then
			fields, parse_err = ep.parse(body)
		end
		if not fields then
			set_credit_error(p, st, "bad_body", "unexpected response: " .. tostring(parse_err or dec_err))
			credit_failed(id, st, cb_now)
			return
		end

		st.last_err = nil
		st.sample = {
			ok = true,
			balance = fields.balance,
			total = fields.total,
			used = fields.used,
			status = fields.status,
			limit = fields.limit,
			note = fields.note,
			currency = fields.currency,
			observed_ms = cb_now,
		}
		schedule_credit(id, st)
		refresh_ui()
	end)
	if not ok_fetch then
		st.in_flight = false
		-- The raised message may quote the header, so it is not logged.
		set_credit_error(p, st, "fetch_raise", "request rejected by tern.fetch (invalid URL or header)")
		credit_failed(id, st, now_epoch_ms())
	end
end

local function drop_credit(id: string): boolean
	local st = credit_state[id]
	if not st then
		return false
	end
	cancel_timer(st.timer)
	credit_state[id] = nil
	tern.log.info("agent-quota: " .. id .. " no longer detected")
	return true
end

-- Starts polling a provider whose key appeared; a changed key restarts at its first endpoint.
local function set_credit_key(p: CreditProvider, key: string?): boolean
	if not key then
		return drop_credit(p.id)
	end
	local st = credit_state[p.id]
	if st then
		if st.key ~= key then
			local was_waiting = st.key == ""
			st.key = key
			st.endpoint = 1
			-- A key that arrived after a reload's wait: ask now unless the saved due time is still ahead.
			if was_waiting and not st.timer then
				poll_credit(p.id)
			end
		elseif key ~= "" and not st.timer and not st.in_flight then
			-- A chain that stopped (an ask refused at the gate) starts again at its saved due time.
			local wait = polls.wait("credit:" .. p.id)
			polls.resume(st, wait, poll_credit, p.id)
		end
		return false
	end
	local wait, saved = polls.wait("credit:" .. p.id)
	local fresh: CreditState = { key = key, in_flight = false, delay_ms = p.poll_ms, endpoint = 1 }
	credit_state[p.id] = fresh
	tern.log.info("agent-quota: detected " .. p.id)
	if type(saved) == "table" and saved.ok == true and type(saved.observed_ms) == "number" then
		fresh.sample = saved :: any
	end
	if key ~= "" then
		polls.resume(fresh, wait, poll_credit, p.id)
	end
	return true
end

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
claude_seen = function()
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
	credit_providers = list
	credit_by_id = by_id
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

redetect_keys = function()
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
type Window = { label: string, used_pct: number?, resets_at_ms: number?, status: string?, blocking: boolean?, len_ms: number?, side: boolean? }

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
			for _, p in ipairs(credit_providers) do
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
			local same = #was == #credit_providers
			for _, p in ipairs(credit_providers) do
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
		return order.arrange(credit_providers, function(p: CreditProvider): string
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
		for _, p in ipairs(credit_providers) do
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
		for _, p in ipairs(credit_providers) do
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
		for _, p in ipairs(credit_providers) do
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

on_samples = record_history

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
		for _, p in ipairs(credit_providers) do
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
		for _, cp in ipairs(credit_providers) do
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
		quota_blocks[cx.pane] = cx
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
	quota_blocks[ev.pane] = nil
end)
end
-- === Scheduling & Widgets ===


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
	quota_blocks = {}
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
