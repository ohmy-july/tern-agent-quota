--!strict
-- Provider logos are other companies' artwork and are not in the repository (see README, Logos). A rule that names
-- a missing file paints nothing and is logged by Tern, and a logo rule also hides the Tern icon it replaces, so the
-- logo rules are written here, at load, only for the files that are present. Without them Tern's own icons show.
-- (Only the window half can add a sheet at run time; a remote host's plugins never run here, and their sheets could
-- not load these files anyway.)

local function has(rel: string): boolean
	local ok, found = pcall(tern.fs.exists, tern.plugin.dir .. "/" .. rel)
	return ok and found == true
end

local rules: { string } = {}
local ROW = ".wgc[data-widget^='agent-quota/'] .wgc-plugin-row[data-tone~='logo-%s'] .wgc-k"

-- A card row's logo: `logo-<id>` tone word, the light file, an optional dark tint.
local function row_logo(id: string, light: string, dark: string?, size: string?)
	local sel = string.format(ROW, id)
	table.insert(rules, string.format("%s { padding-left: 23px; background: url(%s) left center / %s no-repeat; }", sel, light, size or "17px 17px"))
	if dark then
		table.insert(rules, string.format("[data-theme='dark'] %s { background-image: url(%s); }", sel, dark))
	end
end

for _, id in ipairs({ "claude", "antigravity", "openrouter" }) do
	if has("icons/" .. id .. ".svg") then
		row_logo(id, "icons/" .. id .. ".svg", nil, nil)
	end
end

-- Tern's Claude icon is monochrome: the bar shows the brand-coloured mark while Claude is the shown subscription.
if has("icons/claude.svg") then
	table.insert(rules, "#widgetbar .wg[data-widget='agent-quota/agents'][title$='Claude'] .wg-ico { background: url(icons/claude.svg) center / contain no-repeat; }")
	table.insert(rules, "#widgetbar .wg[data-widget='agent-quota/agents'][title$='Claude'] .wg-ico > * { visibility: hidden; }")
end

-- OpenGateway has no icon in Tern's set: its logo replaces the generic one in its widget, card and block card.
if has("icons/opengateway-light.svg") then
	local dark = if has("icons/opengateway-dark.svg") then "icons/opengateway-dark.svg" else nil
	row_logo("opengateway", "icons/opengateway-light.svg", dark, "19px auto")
	local ico = "#widgetbar .wg[data-widget='agent-quota/credit'] .wg-ico, .wgc[data-widget='agent-quota/credit'] .wgc-ico, [data-surface='plugin.agent-quota.quota'] [data-role='aq-credit-opengateway'] .sf-card-ic"
	table.insert(rules, ico .. " { background: url(icons/opengateway-light.svg) center / contain no-repeat; }")
	table.insert(rules, "#widgetbar .wg[data-widget='agent-quota/credit'] .wg-ico > *, .wgc[data-widget='agent-quota/credit'] .wgc-ico > *, [data-surface='plugin.agent-quota.quota'] [data-role='aq-credit-opengateway'] .sf-card-ic > * { visibility: hidden; }")
	if dark then
		local dark_ico = "[data-theme='dark'] #widgetbar .wg[data-widget='agent-quota/credit'] .wg-ico, [data-theme='dark'] .wgc[data-widget='agent-quota/credit'] .wgc-ico, [data-theme='dark'] [data-surface='plugin.agent-quota.quota'] [data-role='aq-credit-opengateway'] .sf-card-ic"
		table.insert(rules, dark_ico .. " { background-image: url(" .. dark .. "); }")
	end
end

-- icons/providers/<id>.svg (plus <id>-dark.svg): subscriptions and config providers whose id or `logo` matches.
local ok_list, names = pcall(tern.fs.list, tern.plugin.dir .. "/icons/providers")
if ok_list and type(names) == "table" then
	for _, file in ipairs(names) do
		local id = string.match(file, "^([%w%-]+)%.svg$")
		if id and not string.match(id, "%-dark$") then
			local dark = id .. "-dark.svg"
			row_logo(id, "icons/providers/" .. file, if has("icons/providers/" .. dark) then "icons/providers/" .. dark else nil, nil)
		end
	end
end

tern.css("logos", table.concat(rules, "\n"))
