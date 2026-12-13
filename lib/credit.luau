--!strict
-- lib/credit.luau: API credit provider registry, key lookup and polling; part of the host half, required once by host.luau.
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
return function(env: any)
local cancel_timer, CREDIT_BACKOFF_MAX_MS, CUSTOM_POLL_MS, cut_bytes, decode_json_safe, FETCH_TIMEOUT_MS, gate, home_dir, kv_api_key, kv_get, now_epoch_ms, path_exists = env.cancel_timer, env.CREDIT_BACKOFF_MAX_MS, env.CUSTOM_POLL_MS, env.cut_bytes, env.decode_json_safe, env.FETCH_TIMEOUT_MS, env.gate, env.home_dir, env.kv_api_key, env.kv_get, env.now_epoch_ms, env.path_exists
local PLATFORM, polls, read_file_safe, refresh_quota_blocks, refresh_ui, rt, trim, warn_once, wsl_root_for = env.PLATFORM, env.polls, env.read_file_safe, env.refresh_quota_blocks, env.refresh_ui, env.rt, env.trim, env.warn_once, env.wsl_root_for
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
rt.credit_providers = BUILTIN_PROVIDERS
rt.credit_by_id = {}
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
						elseif id == "gemini" and not known(id) then
							config_warn(path .. ": 'gemini' is no longer a source; ignored")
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
-- env.redetect_keys: set by lib/subs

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
				env.redetect_keys()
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
		env.redetect_keys()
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
	local p = rt.credit_by_id[id]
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

env.BUILTIN_PROVIDERS, env.command_runs, env.command_values, env.config_warn, env.credit_state, env.drop_credit, env.expire_key_runs, env.find_key, env.load_config, env.lookup, env.name_set, env.num = BUILTIN_PROVIDERS, command_runs, command_values, config_warn, credit_state, drop_credit, expire_key_runs, find_key, load_config, lookup, name_set, num
env.poll_credit, env.read_env_files, env.run_key_command, env.set_credit_key = poll_credit, read_env_files, run_key_command, set_credit_key
end
