--!strict
-- Provider logos are other companies' artwork and are not in the repository (see docs/reference.md, Logos). A rule that names
-- a missing file paints nothing and is logged by Tern, and a logo rule also hides the Tern icon it replaces, so the
-- logo rules are written here, at load, only for the files that are present. Without them Tern's own icons show.
-- (Only the window half can add a sheet at run time; a remote host's plugins never run here, and their sheets could
-- not load these files anyway.)

local function has(rel: string): boolean
	-- Relative to the plugin's directory: a linked plugin's `tern.plugin.dir` can be a verbatim `\\?\UNC\...` path, where
	-- a `/` joined onto it is not a separator.
	local ok, found = pcall(tern.fs.exists, rel)
	return ok and found == true
end

local rules: { string } = {}
local ROW = ".wgc[data-widget^='agent-quota/'] .wgc-plugin-row[data-tone~='logo-%s'] .wgc-k"

-- A card row's logo: `logo-<id>` tone word, the light file, an optional dark tint.
local function row_logo(id: string, light: string, dark: string?, size: string?)
	local sel = string.format(ROW, id)
	table.insert(rules, string.format("%s { padding-left: 20px; background: url(%s) left center / %s no-repeat; }", sel, light, size or "14px 14px"))
	if dark then
		table.insert(rules, string.format("[data-theme='dark'] %s { background-image: url(%s); }", sel, dark))
	end
end

for _, id in ipairs({ "claude", "antigravity", "openrouter" }) do
	if has("icons/" .. id .. ".svg") then
		row_logo(id, "icons/" .. id .. ".svg")
	end
end

-- Widget rules leave out `#widgetbar`, so the previews in the widget editor get the logos too.

-- Tern's Claude icon is monochrome: the widget shows the brand-coloured mark while Claude is the shown subscription.
if has("icons/claude.svg") then
	table.insert(rules, ".wg[data-widget='agent-quota/agents'][title^='Agent quota · Claude'] .wg-ico { background: url(icons/claude.svg) center / contain no-repeat; }")
	table.insert(rules, ".wg[data-widget='agent-quota/agents'][title^='Agent quota · Claude'] .wg-ico > * { visibility: hidden; }")
end

-- The combined widget has one icon, the subscription's. The API figure it shows gets its logo before it: the title
-- ends in `API:<logo>`, and the host leaves an em space before the figure and names the text before it, `‹42%›`. That
-- text, set unseen in the same font from the text's left edge, places the logo in the em space: one rule per text the
-- host names (lib/view.luau, render_agents). Without a name the logo follows the figures.
local AGENTS = ".wg[data-widget='agent-quota/agents']"
local LEFT = AGENTS .. "[title*='› API:'] .wg-v"
table.insert(rules, LEFT .. " { position: relative; }")
table.insert(rules, LEFT .. "::after { position: absolute; left: 0; top: 0; bottom: 0; white-space: pre; color: transparent; padding-right: 1em; background-position: right center; background-size: 1em auto; background-repeat: no-repeat; }")
-- Keep in sync with `fixed` in lib/view.luau (render_agents).
local heads = { "", "…", "stale", "Unavailable", "Login expired", "Key rejected" }
for n = 0, 100 do
	table.insert(heads, tostring(n) .. "%")
end
for _, head in ipairs(heads) do
	table.insert(rules, string.format("%s[title*='‹%s› API:'] .wg-v::after { content: '%s'; }", AGENTS, head, if head == "" then "" else head .. " · "))
end

-- A later rule for the same logo wins, as with the card rows.
local function api_logo(id: string, light: string, dark: string?)
	local before = string.format("%s[title$='› API:%s'] .wg-v::after", AGENTS, id)
	local after = string.format("%s[title$='API:%s']:not([title*='› API:'])::after", AGENTS, id)
	table.insert(rules, string.format("%s { background-image: url(%s); }", before, light))
	table.insert(rules, string.format("%s { content: ''; flex: none; width: 15px; height: 13px; background: url(%s) center / contain no-repeat; }", after, light))
	-- The editor's preview tile is narrow: a shorter bar there keeps the balance from being cut off.
	table.insert(rules, string.format(".wg-pv %s[title$='API:%s'] .wg-bar { width: 20px; }", AGENTS, id))
	if dark then
		table.insert(rules, string.format("[data-theme='dark'] %s, [data-theme='dark'] %s { background-image: url(%s); }", before, after, dark))
	end
end

if has("icons/openrouter.svg") then
	api_logo("openrouter", "icons/openrouter.svg")
end

-- OpenGateway's icon elements (widget, hover card, block card), as a selector list: each one prefixed and suffixed.
local OG_ICONS = {
	".wg[data-widget='agent-quota/credit'] .wg-ico",
	".wgc[data-widget='agent-quota/credit'] .wgc-ico",
	"[data-surface='plugin.agent-quota.quota'] [data-role='aq-credit-opengateway'] .sf-card-ic",
}
local function og(prefix: string, suffix: string): string
	local parts: { string } = {}
	for _, sel in ipairs(OG_ICONS) do
		table.insert(parts, prefix .. sel .. suffix)
	end
	return table.concat(parts, ", ")
end

-- OpenGateway has no icon in Tern's set: its logo replaces the generic one in its widget, card and block card.
if has("icons/opengateway-light.svg") then
	local dark = if has("icons/opengateway-dark.svg") then "icons/opengateway-dark.svg" else nil
	row_logo("opengateway", "icons/opengateway-light.svg", dark, "15px auto")
	api_logo("opengateway", "icons/opengateway-light.svg", dark)
	table.insert(rules, og("", "") .. " { background: url(icons/opengateway-light.svg) center / contain no-repeat; }")
	table.insert(rules, og("", " > *") .. " { visibility: hidden; }")
	if dark then
		table.insert(rules, og("[data-theme='dark'] ", "") .. " { background-image: url(" .. dark .. "); }")
	end
end

-- icons/providers/<id>.svg (plus <id>-dark.svg): subscriptions and config providers whose id or `logo` matches.
local ok_list, names = pcall(tern.fs.list, "icons/providers")
if ok_list and type(names) == "table" then
	for _, file in ipairs(names) do
		local id = string.match(file, "^([%w%-]+)%.svg$")
		if id and not string.match(id, "%-dark$") then
			local dark = id .. "-dark.svg"
			local dark_file = if has("icons/providers/" .. dark) then "icons/providers/" .. dark else nil
			row_logo(id, "icons/providers/" .. file, dark_file)
			api_logo(id, "icons/providers/" .. file, dark_file)
		end
	end
end

tern.css("logos", table.concat(rules, "\n"))
