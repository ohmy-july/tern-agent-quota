# Changelog

All notable changes to this plugin are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- **Grok** subscription source (`grok`, `agent-quota/grok` widget): runs `grok usage --json` every 5 minutes (or inside WSL through `wsl.exe` when Windows has no `grok` and the WSL fallback is on) without reading Grok's login. Parses `status`, `plan`, `period`, `usedPercent`, `resetsAt` and `partialFailure`.

## [0.13.0] - 2026-12-30

### Added

- Provider logos come with the plugin for every built-in source except OpenGateway and Synthetic (from LobeHub's MIT-licensed icon pack, `icons/LICENSE-lobehub.txt`). A file of your own with the same name is replaced without asking (by `git pull` too), so copy yours elsewhere before updating; Vercel AI Gateway's is now `icons/providers/vercel-ai-gateway.svg` (was `vercel.svg`).

### Changed

- The block cards of DeepSeek, Moonshot, SiliconFlow, Novita AI and Vercel AI Gateway always use Tern's own provider icon (before, only with a logo file).
- README: shorter, says up front that omp is not needed, and lists the sources not checked against live accounts separately; the details moved to `docs/reference.md`. New screenshots, with sample numbers. `plugin.toml`: shorter description.

## [0.12.4] - 2026-12-27

### Changed

- Antigravity: `agy usage --json` runs first instead of `agy --print /usage --output-format text`, which skips loading system slash commands and skills and returns `remaining_fraction` (which the plugin rounds to match `agy`'s own integer percentages) and UTC ISO 8601 `reset_time` as JSON. Runtime, CPU and memory are about the same (measured with `agy` 1.6.4 on Linux: 5.3–7.1 s / 277–298 MB vs 5.4–6.8 s / 281–297 MB), as most of the cost is `agy` startup and its `loadCodeAssist` calls. `agy --print /usage --output-format text` still runs when `agy usage --json` gives no usable usage, exits non-zero or has not answered after 20 s, and the first such fallback after a plugin load is logged with its reason. Saved `agy` sample fields (`pool`, `by_key`, entry order) stay the same.

## [0.12.3] - 2026-12-27

### Changed

- Claude: the limits are asked for with the Agent SDK's `get_usage` request (`skip_behaviors`) instead of `claude -p /usage`, which also scanned the local transcripts on every poll (measured with 4.5 GB of them: about 8.5 CPU seconds and 235 MB per poll, now about 0.4 s and 155 MB). `claude -p /usage` still runs when the request gives no limits, including when it has not answered after 10 s, and the first such fallback after a plugin load is logged with its reason; where it never does (an older CLI, a Sonnet-only limit), each poll runs both, about 0.4 CPU seconds more than before. The percentages and countdowns are the same; `claude_last` in `kv.json` now keeps a reset time as ISO 8601 in `resets_at_raw`.

## [0.12.2] - 2026-12-18

### Fixed

- Tern 0.9.55 and later: the hover card's header was see-through, so rows scrolled visibly behind it. It used `--pop-bg`, which Tern removed; it now uses `--bg-6`, Tern's opaque floating face, and keeps `--pop-bg` for Tern 0.9.54 and earlier, which have no `--bg-6`. Tern 0.9.55 and 0.9.56 have neither, so the header stays see-through there. The header rule also outranks an attached host's older copy of this plugin's styles, which would otherwise make it see-through again.

### Changed

- README: the Install section names the Tern versions the plugin is meant for (0.9.57 or later).

## [0.12.1] - 2026-12-13

### Changed

- A custom credit provider's `logo`, or its `id` when `logo` is not set or is rejected, picks a logo file only if it is letters, digits and `-` and does not end in `-dark`, the same rule `window.luau` applies. A `logo` ending in `-dark` now falls back to the `id`; a provider with no accepted `logo` whose `id` has `_` or ends in `-dark` now keeps the generic icon in the block card.
- Internal cleanup, no other behavior change: the text the Sources list shows before Confirm is the `does` field of each `SUB_PROVIDERS` entry (adding a source no longer needs a line in `lib/view.luau`); the logo file rule lives in one place (`provider_logo_path` in `lib/credit.luau`); the detection pass probes each source once and redraws once; `poll_sub` is the only caller of a registry source's `fetch` and checks there that the source is on. The agy sample saved in `kv.json` no longer has `raw` or `remaining_pct`; `pool` and `by_key` stay.

## [0.12.0] - 2026-12-13

### Changed

- **Claude** now reads usage by running `claude -p /usage --no-session-persistence --setting-sources= --output-format text` with `TZ=UTC` (argv, no shell; 30 s timeout; in WSL via `env TZ=UTC`) instead of reading `~/.claude/.credentials.json` or the macOS Keychain and calling `api.anthropic.com`. Parses the session (`5h`), all-models weekly (`7d`) and any per-model weekly lines, parses `(UTC)` reset times directly with Gregorian epoch arithmetic (falling back to the raw text when unparseable or without `(UTC)`), detects login-expired and non-subscription output (stopping automatic polling until *Refresh*, reload or Connect), and backs off up to 15 min on plain CLI failures while keeping earlier numbers. A run that exits 0 with output but no usage lines, no login-expired text and no subscription banner is checked with `claude auth status` (15 s timeout; only `loggedIn` and `authMethod` are read) to tell a logout from a non-subscription login. Detected when a `claude` binary is found; when no `claude` CLI is found, uses the copy bundled with the Claude desktop app (newest version folder that has the binary) before falling back on Windows (with WSL fallback on) to `claude` inside WSL through `wsl.exe`. On Windows, when the app's CLI reports a logout and WSL has `claude`, `claude` in WSL is used until *Refresh*, a reload or turning the WSL fallback off. Numbers from the app's CLI are tagged `App` (`Claude · App`, `Connected · App`) and numbers from WSL `WSL` (`Connected · WSL`); the error detail and the log name the app's CLI or WSL.
- **GitHub Copilot** now reads usage by running `gh api --hostname github.com /copilot_internal/user` (argv, no shell) instead of reading Copilot editor plugin files, `hosts.yml` tokens or `gh auth token` and calling `api.github.com` directly. Decodes stdout through the existing parser, maps HTTP 401 / not-logged-in output to *Login expired*, HTTP 403/404 to no Copilot (or a failure after earlier numbers), and HTTP 429, a 403 rate limit, 5xx, network errors or timeouts to backoff. Detected when a `gh` binary is found; on Windows with WSL fallback on, falls back to `gh` inside WSL through `wsl.exe` when Windows has none.

- The seven modules moved into `lib/` without the `aq_` prefix (`lib/core.luau`, `lib/local.luau`, `lib/credit.luau`, `lib/subs.luau`, `lib/view.luau`, `lib/control.luau`, `lib/block.luau`); `host.luau` and `window.luau` stay at the top. Log lines that print a caught Lua error name the new paths.

### Removed

- **Gemini CLI** source (`gemini` id, `agent-quota/gemini` widget, OAuth token reader and Code Assist requests). A `config.json` that still lists `gemini` in `enable` or `disable` is ignored with a warning.
- Direct reads of Claude, Copilot and GitHub CLI OAuth tokens, macOS Keychain (`security`) lookups, spoofed Copilot editor-plugin headers, and the `copilot_gh_none` cache (cleared at load).

## [0.11.5] - 2026-12-12

### Changed

- Internal split, no behavior change: `host.luau` is now a small entry plus seven modules next to it (`aq_core`, `aq_local`, `aq_credit`, `aq_subs`, `aq_view`, `aq_control`, `aq_block`), which frees the 200 top-level locals limit that new sources kept hitting. Values that change at run time live in one table (`rt`), and three back-references go through an `env` table. On a plugin linked over the WSL share the load takes longer (seven `require` calls; measured 37–100 ms each in a probe, not on this plugin); log lines that print a caught Lua error name the module file instead of `host.luau`.

## [0.11.4] - 2026-12-12

### Fixed

- Documentation only, no code change. README: the Connect line names the variable only for credit providers (the six API-key subscriptions show fixed text); before connecting, `realpath` can run for a symlinked file; Codex runs in WSL when Windows has no Codex CLI, or only one without a login file while the WSL one has one; an unexpected answer from Ollama Cloud, Synthetic or OpenCode Go hides the section (Login required, 30-minute polling); which `providers[].id` values are allowed; the credit-provider table is marked as never checked with a live account and the 401 for an international key is called expected; "Adding a built-in provider" now mentions `gate.credit_ids` and the 200 top-level locals limit. CHANGELOG: the Windows home order (`USERPROFILE`, else `HOME`), the WSL mark is not on the bar, and the version compare links.

## [0.11.3] - 2026-12-12

### Fixed

- Documentation only: the 0.11.1 entry below now says correctly when an outside change of the bar picks (`pin_sub`, `pin_api`) shows up (when the plugin rereads the pin on a Disconnect, or after a reload; a pick made in the plugin replaces it) and that the first draw after a pick, move or Connect/Disconnect makes 1-4 host calls. No code change.

## [0.11.2] - 2026-12-12

### Fixed

- A saved API provider order that contains a provider from `config.json` is no longer cut short or reordered when `config.json` is a symlink or is read after the load (the bar showed the wrong provider and "Move down" did nothing); the order is rebuilt once those providers are known.

## [0.11.1] - 2026-12-12

### Fixed

- The draw of the *Agent quota* widget no longer calls Tern's kv and file system each time. Measured on Windows with 0.11.0 (plugin linked from WSL, `\\wsl.localhost`), a draw cost about 7 ms at the median, about 6 ms of it Tern host calls (kv reads and the logo `fs.exists`). The bar picks, kv `connected` / `disconnected` and the logo files are now read once and kept. `connected` / `disconnected` are read again at each detection pass and before each poll sends, so an outside edit of `kv.json` still counts there; an outside change of `pin_api` / `pin_sub` is not seen until the plugin reads that pin again (any Disconnect rereads `pin_sub`, an API provider's Disconnect rereads `pin_api`) or the plugin is reloaded, and a pick made in the plugin replaces the outside value instead of showing it; reload after adding a logo, as before. The draw makes none of those calls in the steady state (the first draw after a pick, move, Connect/Disconnect or a new provider makes 1-4 calls). Whether Tern counts host calls against the 4 ms `render` budget is unclear (its docs say native time is excluded), so the 5 s pause is only expected to be rarer: issue #4 stays open.

## [0.11.0] - 2026-12-12

### Added

- Three API-key subscriptions, found by their key variable and connected like Kimi Code, Z.ai and MiniMax (same key search order, `extra_env`, `key_command`, kv `<id>_api_key`; every 5 min, `Authorization: Bearer`; each has its own widget): **Ollama Cloud** (`ollama`, `OLLAMA_API_KEY`, `ollama.com/api/balance`): `5h` and `7d` from `included.session` / `included.weekly` `remaining_percent` (what is left), or one `Monthly` window from the dollar allowance (`allowance_usd`, `balance_usd`, `period.until`); **Synthetic** (`synthetic`, `SYNTHETIC_API_KEY`, `api.synthetic.new/v2/quotas`): `7d` from `planWeeklyLimit.percentRemaining` (percentage points left), or the older `rollingFiveHourLimit` / `weeklyTokenLimit` as `5h` / `7d`, plus `Search 1h` from `search.hourly`, with the next regeneration time as the reset time; **OpenCode Go** (`opencode-go`, `OPENCODE_GO_API_KEY`, `opencode.ai/zen/go/v1/usage`): `5h`, `7d` and `Monthly` from `usage.rolling`, `.weekly` and `.monthly` (`percent` used, `resetsAt`), *Limit reached* when a window says `rate-limited`. The response shapes come from other open-source clients (CodexBar, ai-usagebar, Synthetic's octofriend, GCMP) and have not been checked against live accounts. OpenCode's own `auth.json` login is not read. A key without a Go plan (HTTP 403) counts as no subscription, like Kimi's: the source hides and is asked every 30 min (after earlier numbers it counts as a failure and keeps them, as for Copilot); HTTP 401 stays *Key rejected*. `Search 1h` is not the headline while another window exists. An absurd reset time (not finite, or over ~3000 years away) shows no countdown. A widget icon the Tern build rejects falls back to `sparkle` with one warning.
- Their ids can be used in `enable` / `disable`. A `providers` entry with one of these ids keeps working as a credit provider and turns the built-in subscription off, as for `kimi`. The card's *Show … in the bar* and move buttons match a subscription id with a `-` (`opencode-go`); they matched letters only.
- Logos: `icons/providers/ollama.svg`, `synthetic.svg` and `opencode.svg` (local files, not in the repository); the widgets use Tern's `provider-ollama`, `provider-synthetic` and `provider-opencode` icons.

### Not added

- **ClinePass** and **Mistral**: no documented usage route.

## [0.10.0] - 2026-12-12

### Added

- Six built-in API credit providers, each found by its key variable and connected like OpenGateway and OpenRouter (balance only, every 5 min, `Authorization: Bearer`): **DeepSeek** (`DEEPSEEK_API_KEY`, `api.deepseek.com/user/balance`), **Moonshot (Kimi API)** (`MOONSHOT_API_KEY`, `api.moonshot.cn/v1/users/me/balance`), **SiliconFlow** (`SILICONFLOW_API_KEY`, `api.siliconflow.cn/v1/user/info`), **PPIO** (`PPIO_API_KEY`, `api.ppio.com/openapi/v1/billing/balance/detail`), **Novita AI** (`NOVITA_API_KEY`, `api.novita.ai/openapi/v1/billing/balance/detail`) and **Vercel AI Gateway** (`AI_GATEWAY_API_KEY`, `ai-gateway.vercel.sh/v1/credits`). They show in the combined widget, its hover card and the block (no widget of their own). Their ids (`deepseek`, `moonshot`, `siliconflow`, `ppio`, `novita`, `vercel-ai-gateway`) are now reserved: a config provider with one of these ids is skipped with a warning (rename it, or drop it for the built-in one). Moonshot and SiliconFlow use the China endpoints (`api.moonshot.cn`, `api.siliconflow.cn`) and CNY; keys from the international platforms get 401, so use a config provider with another id and the `.ai` / `.com` url for those. The response shapes come from the providers' documentation and have not been checked against live accounts.
- Amounts in yuan. Moonshot, SiliconFlow and PPIO report CNY and show `¥12.34`; DeepSeek shows its USD balance when it is above zero, else the first balance above zero, else USD (or the first valid entry); entries with a negative balance are skipped when any entry is zero or above; `USD`/`CNY` in the response match in any case. A config provider takes an optional `currency`, `"USD"` (default) or `"CNY"`; case does not matter; any other value is shown as USD with a one-time warning.
- With `icons/providers/<id>.svg` present (`vercel.svg` for Vercel AI Gateway), a new provider's card row and the combined widget wear its logo, and its block card uses Tern's `provider-<id>` icon, as for a config provider.
- Deliberately left out (see README, *Not supported yet*): xAI (needs a management key and a team id), DeepInfra, StepFun, Kilo, Tripo, ElevenLabs and Venice (unit or auth not verified), Anthropic and OpenAI (admin-key spend reports, not a balance), and anything that needs request signing or cookies.

### Changed

- Credit amounts are printed in the sample's currency (`$` or `¥`) everywhere they appear: card rows, block cards, the combined widget. Numbers saved for a reload by earlier versions carry no currency and stay USD.
- Upgrade note: if your config has a `providers` entry whose id is now built in (`deepseek`, `moonshot`, `siliconflow`, `ppio`, `novita`, `vercel-ai-gateway`), the entry is now skipped (it worked in 0.9.0), and its `enable`, `extra_env` and `key_command` for that id are ignored too, so its key is not sent to the built-in host as long as the entry and those settings are in the same config file. Rename your entry, and remove or rename the same id in `enable`, `extra_env` and `key_command` too: once the entry is renamed, what is left under the old id refers to the built-in source and would send the key you set there to the built-in host. Use Connect in Sources to turn the built-in on. `opengateway`, `openrouter` and the subscription ids are not affected.
- Numeric strings in provider responses must be decimals (exponent notation such as `1e-5` is fine); `nan`, `inf`, `1e999` and hex are rejected.

## [0.9.0] - 2026-12-12

### Added

- The WSL fallback also covers `agy` and Codex. When Windows has no `agy`, or no Codex CLI, and the fallback is on, the plugin finds the CLI under the WSL home (`~/.local/bin`, `~/.npm-global/bin`, `~/.bun/bin`, `~/.volta/bin`, `~/.cargo/bin`, `~/bin`, `~/.nvm/versions/node/*/bin`; the folders are listed, which also finds a CLI that is a symlink (a stat from Windows follows an absolute Linux link target and misses it), and nothing is run to find it) and runs it through `wsl.exe -d <distro> --cd ~ -e env PATH=… <cli> …`, without a shell. The PATH is the CLI's own folder, those folders, the newest nvm Node `bin` (by version number) and the system folders, so a Node CLI finds its `node`; `agy` runs from the home folder. Windows is checked first, as for the login files. For Codex a CLI is enough; one with a login file (`auth.json`) is preferred, and `CODEX_HOME` set inside WSL is not read.
- The card is marked **WSL** (hover card and block card; the bar text has no mark). **Turn off** drops those numbers and their graph history, stops a `codex app-server` running inside WSL, and ignores the answer of an `agy` run already started (it cannot be stopped; at most 45 s). The saved numbers keep their WSL mark across a reload.
- Codex is detected when its CLI is found, with or without a login file (Windows, WSL, macOS and Linux). A source that answers but has no subscription usage to show (no login, or an API-key login) reads *Login required* in the Sources list; it used to read *No subscription on this login*.
- The Confirm line of the WSL fallback row says that `agy` and `codex` are run there. Turn on without a `wsl` setting also counts `~/.codex/auth.json` and `~/.local/bin/agy` when it looks for the WSL home.

### Fixed

- A plugin linked to a WSL path (`tern plugin link`) lost its logos on Windows, and its plugin-folder `config.json` was ignored: `tern.plugin.dir` is then a verbatim `\\?\UNC\…` path, where a joined `/` is not a separator. The logo files and `config.json` are now named relative to the plugin folder (on Windows; macOS and Linux keep the absolute path).
- **Turn off** of the WSL fallback also drops the numbers and graph history of a source (Copilot, Codex) whose WSL numbers were replaced by an expired-login or no-subscription answer, and after a reload; before, that history stayed.

### Changed

- The plugin used to run nothing inside WSL; with the fallback on it now runs `agy` and `codex` there (this is why the minor version goes up). The user must connect those sources as before.

## [0.8.1] - 2026-12-11

### Fixed

- The Claude and agy widgets read *No usage yet* while their source is detected but has no numbers (a first ask that failed, agy not signed in); before, they went away.
- No subscription, an expired login or a rejected API key now also drops the numbers saved for a reload; before, a reload showed the last good numbers again as if they were current. Gemini, which keeps showing its last numbers while its login is expired, keeps them for a reload too, marked expired.
- A config provider's credit row in the hover card was left out when its id was over 56 characters (its row id passed Tern's 64-character limit); the row id is now `api:<id>`. The row's "Show … in the bar" button cuts a long name to fit 64 characters, and a provider `name` over 60 bytes is cut at a character's start, not inside one.
- A symlinked `config.json`, login file (Claude's `.credentials.json`, Gemini's `oauth_creds.json`, Copilot's `apps.json` / `hosts.json`, `hosts.yml`), shell file or `key_files` entry is read through its link. Tern's bounded `tern.fs.read` refuses symlinks, so a symlinked `config.json` turned every source off, a symlinked login or key file read as missing and a symlinked shell file was skipped. `realpath` (macOS, Linux; run without a shell) runs for any existing absolute path the bounded read refuses (usually a symlink; also a directory, an oversize or unreadable file), at most once per detection pass, and a target it names is read with the same 512 KiB bound, which still refuses a FIFO, a device or an oversize file. Until the first answer for a file nothing is decided from it (no source turned off, no *Login expired*, no warning); then one detection pass reads it, and the sources that waited ask at their due time. Answers, also "not a link", are kept and checked again in the background every 3 minutes and on *Refresh*. When a known target fails to read (the link was pointed elsewhere and the old target is gone), the link is looked up once more and nothing is decided until that answer; only a failure after it counts.
- A source's polling no longer stops for good when an ask is refused at the moment it is due, or when redrawing fails after an answer: the next ask is armed before the redraw, and each detection pass (every 3 minutes) arms one again for a source that is on but has none.
- `config.json` with a UTF-8 byte order mark is read the same way for providers and keys as for `enable`/`disable`.
- A macOS Keychain lookup for the Claude login that is refused or not answered within 10 s now reads *Mac blocked the Claude login* or *Mac's prompt went unanswered* (the block adds what to do), and keeps the earlier numbers (noted in the card and block, in the warning tone in the bar; without numbers the bar shows *Mac blocked login*, *No answer* or *Login unreadable*, as it showed *Login expired*); before, every Keychain failure read *Login expired*. *Login expired* is now kept for a login that is missing or has run out, and a token read from the Keychain reports its own error, not the credentials file's. A Keychain failure over numbers marked *Login expired* shows the Keychain's text instead; the next login read says again whether it expired.
- Claude's usage request no longer reads *Rate limited* for every failure: only HTTP 429 does. No answer reads *Can't reach Anthropic*, and an HTTP 5xx reads *Anthropic server error (HTTP 5xx)*, in the log and, while no numbers are shown, in the card, block, Claude widget and Sources list, and as *Offline* or *Server error* in the agents bar, muted (with earlier numbers these retry quietly, as before). Other failures before the first numbers read *Couldn't fetch usage* in the card instead of *Fetching usage…*. A failure after a locally expired login (missing or lapsed) clears that *Login expired*, since a new login's token was sent; after an HTTP 401/403 it stays.
- Claude honours `Retry-After` on HTTP 429 and 5xx answers the same way as the credit providers: the next ask waits at least that long, at most 15 minutes.
- Only a `security` exit that means the prompt was refused or could not be shown (128, 51, 36: userCanceled, authFailed, interactionNotAllowed) reads *Mac blocked the Claude login*; any other failure, a signal included, reads *Couldn't read the Claude login*.
- *Refresh* asks Claude again after a Keychain failure, an expired login, no answer or a server error, also while the next ask is backed off (at most every 15 s, as for every Refresh); success ends the backoff, and a failed Refresh does not lengthen it (only a `Retry-After` can). While rate limited (HTTP 429) it still waits, and the card says when the next ask goes out (*Rate limited, retrying in 4m*).
- A Claude request that Tern refuses before sending it (`tern.fetch` raises, e.g. on a malformed header) no longer leaves Claude stuck as in progress: it counts as no answer and is asked again with backoff. The raised message is not logged.
- An expired or rejected Claude login (HTTP 401/403, a lapsed token, no login) also drops the numbers saved for a reload (`claude_last`); before, a reload within 30 minutes showed them again as current.
- A long name or status in the Sources list is cut at a character's start, not inside a multi-byte character.
- An HTTP 429 after a login the server refused (HTTP 401/403) counts as a rate limit: *Refresh* waits for it, and the card and block add when the next ask goes out under *Login expired*. Before, it kept the 401/403 and Refresh asked again at once.
- An unpinned Claude that has shown numbers here stays in the agents bar when no answer, an HTTP 429 or a 5xx leaves it without numbers (also right after a login expired by a local check), and the bar says *Offline*, *Rate limited* or *Server error*, muted; before, it went away.
- A file read or JSON decode error, and a `security` or `agy` that could not start, is logged and shown as its first line, without Tern's `runtime error: ` prefix and Lua traceback; before, a warning ran to 8 lines, the card's error detail showed the traceback, and a config warning reached from another call path was logged again.

## [0.8.0] - 2026-12-11

### Added

- **Your own order of the providers.** The *Subscriptions* group and the *API credit* group each take an order of your choosing; the groups stay where they are. In the hover card, a subscription's title row and a provider's credit row show two small arrows at their right end while the pointer is on them: move up, move down (past the next one shown; a group with one source shown has none). In the **Agent quota** block, drag a card to another place in its group. Both save the same order per machine (kv `order` = `{ sub = { ids }, api = { ids } }`), and the card's sections and credit rows, the rows of sources still without numbers, the block's cards and the folding of sections past the card's 32 rows (last first) follow it. A move saves the whole group: sources not shown keep their places, and one disconnected and connected again comes back to its saved place; a source unknown when you saved (a provider added to `config.json` later, or new in a later version) goes after the saved ones, in the built-in order. With no saved order nothing changes.
- With nothing picked for the bar, its subscription is the first in your order that has shown numbers, and its API balance the first provider in your order with money left (before: always Claude, agy, then the others; OpenGateway, OpenRouter, then config providers, which stays the default). A pick still wins.

### Changed

- The mark of the row shown in the bar is a pin now, not a check; while the pointer is on a row with arrows, its text moves in to make room for them.

### Fixed

- The hover card read the saved order from kv several times per draw; it reads it once and keeps it until a move, to stay clear of Tern's 4 ms budget for drawing a card (see the open issue about the pause after a reload).

## [0.7.0] - 2026-12-11

Not released on its own: the provider-order work was numbered 0.7.0 on its branch and renumbered 0.8.0 before it was merged. See 0.8.0.

## [0.6.2] - 2026-12-11

### Changed

- A little more room between the subscriptions in the hover card (6px above each title instead of 4px).

## [0.6.1] - 2026-12-11

### Fixed

- The hover card no longer goes back to the quotas by itself 8 seconds after the last click in the Sources list (0.6.0). It switched while you were still reading the list, and Tern gives a plugin no signal when a card is closed and opened again, so idle time could not stand in for it. The list stays open until **Done**, as before 0.6.0.

## [0.6.0] - 2026-12-11

### Changed

- The hover card goes back to the quotas by itself 8 seconds after the last click in the Sources list (**Manage**), so a card you close and open again shows the quotas, not the list. It stays on the list while a **Confirm** waits. Tern gives a plugin no event when a card opens or closes, so this is idle time, not the close itself (`MANAGE_IDLE_MS` in `host.luau`).

### Fixed

- After a reload, Claude showed *Fetching usage…* for up to 5 minutes (15 after a rate-limit backoff) even when its login was missing or expired, because it waited for its saved next-ask time with nothing to show. Where the credentials file decides (Windows, Linux, the WSL file), a missing or expired login is now found at once, by a local check without a request, and asked again 5 minutes later. With a valid login nothing changes: the request still waits for its saved time. On macOS the Keychain is still asked when that time comes.

### Internal

- Refactor with no change in behaviour: type annotations that silenced the analyzer's noise (17 type errors left, from 69), shared helpers for kv access, timers, login-file probing, once-per-key error logging and the subscription/credit timer arming, and merged duplicate CSS blocks. `window.luau` builds the OpenGateway icon selectors from one helper.

## [0.5.0] - 2026-12-10

### Added

- **WSL fallback switch in the Sources list (Windows only).** The list has a **WSL fallback** row, *On · <distro>* or *Off*, with **Turn off** / **Turn on**; there is no row on macOS and Linux, and the state is per machine (kv). With a valid `wsl` setting in `config.json` that setting wins: on by default as in 0.4.0, Off saved as kv `wsl_off`. Without one the row is off by default; **Turn on** asks to **Confirm** (with a `wsl` setting: it reads the files under `\\wsl.localhost\<distro>` and may start that distro; without one: it tries the usual distro names under `\\wsl.localhost`, may start a WSL distro, and checks whether login files exist there). Without a `wsl` setting it then tries `Ubuntu`, `Ubuntu-24.04`, `Ubuntu-22.04`, `Ubuntu-20.04`, `Debian`, `kali-linux`, `openSUSE-Tumbleweed`, `openSUSE-Leap-15.6`, `archlinux` and `FedoraLinux-42` (the root `\\wsl.localhost` cannot be listed), lists `/home` of each, and uses the one home that has a login file (kv `wsl_found`, forgotten by Turn off). Several homes or none are not guessed: the row says *Several WSL homes found; set wsl in config.json* or *No WSL login found; set wsl in config.json if your distro has another name* and stays off. The name probing happens only after Turn on and Confirm, never in a detection pass; a home that is already on (from config or found earlier) is checked on each pass as before, and nothing runs `wsl.exe`. Off builds no WSL path from then on, drops the numbers and graph history of the sources whose numbers came from WSL (the **WSL** mark goes with them) and ignores an answer still in flight; Claude is asked again at once when its numbers came from WSL (not while it backs off after a rate limit). A source in `disable` never touches WSL.
- On macOS and Linux, a `wsl` setting in `config.json` is ignored with a note at info level in Tern's log, written once per load (it was a warning).

## [0.4.1] - 2026-12-07

### Changed

- The hover card's gauges fill from the left when it opens and move from the old length to the new one on **Used | Left**.
- The header buttons light up under the pointer (not the selected side of **Used | Left**), and the card's selectable rows show the normal cursor instead of the hand.

## [0.4.0] - 2026-12-06

### Added

- **Opt-in WSL fallback on Windows.** A `wsl` setting in `config.json` (`{ "distro": "Ubuntu", "home": "/home/you" }`) lets Claude (`.claude/.credentials.json`), Gemini CLI (`.gemini/oauth_creds.json`) and the GitHub CLI login used for Copilot (`.config/gh/hosts.yml`) fall back to the files of that WSL home, read through `\\wsl.localhost\<distro>`. The Windows files come first; the WSL path is only looked at when the Windows file is missing (Claude: or has no usable token), so nothing touches WSL without the setting. Numbers from there are marked **WSL** on the card and in the block. Touching the path starts a stopped distro, which is why it is opt-in. Nothing is run (no `wsl.exe`), distros and homes are never discovered, Codex, `agy` and the API-key sources are not affected, and the files are only read. An invalid `wsl` value is skipped with a warning in Tern's log; on macOS and Linux the setting is ignored with a warning.

## [0.3.0] - 2026-12-06

### Added

- **Windows support.** The home directory is `USERPROFILE`, else `HOME`; `PATH` is split on `;` and programs are looked up as `name.exe`, `name.cmd` and `name.bat`; extra binary directories are `~\.local\bin`, `%LOCALAPPDATA%\Microsoft\WinGet\Links` and `%APPDATA%\npm`; the GitHub CLI's `hosts.yml` is read from `%APPDATA%\GitHub CLI\` (then `~/.config/gh/`); `key_files` accept `C:\...` paths and `~\`. Before this, nothing was detected on Windows.
- The README lists the per-OS differences (detection paths, `config.json` location on macOS, Linux and Windows).
- With local logo files, the **Agent quota** widget shows the picked API provider's logo before its balance (`42% · [logo] $12.50`).

### Changed

- All per-OS facts (home directory, `PATH` separator, program suffixes, extra binary dirs, which credential stores exist, where other tools keep their files) moved into one `PLATFORM` section at the top of `host.luau`. macOS and Linux behave as before.
- The hover card header (title, **Used | Left**, refresh) stays in place while a long card scrolls.
- Slightly more room between the API provider logo and its balance in the bar; the card's dividers spaced like Tern's own cards and none between one subscription and the next; a shorter elapsed-time tick on the gauges.
- The hover card titles its two groups **Subscriptions** and **API credit**; a connected API provider without numbers is listed under **API credit**.
- Hover card and Sources list: smaller provider logos, roomier source rows, and provider names in the theme's text colour. A low or unusable credit balance is flagged on its amount and gauge, not on the name.
- The **Agent quota** bar no longer writes the age of old numbers (`41% (2h ago)`): it dims them, and the hover card and block say how old they are.

### Removed

- The **Login shell** source: the plugin no longer runs your login shell (`$SHELL -l -i`) to look for API keys, and the `shell_env` setting is gone. Old settings are ignored: a `shell_env` of any value or `"shell"` in `enable`/`disable` left in `config.json` is skipped with a warning in Tern's log (it does not make the config invalid), and an earlier Connect of *Login shell* turns nothing on. `shell` stays reserved as a provider id. Keys written literally in your shell files are still read; for a key your startup files compute, use `key_command` or `key_files`.

### Fixed

- The **Edit widgets…** previews show the local Claude and OpenGateway logos too, not only the widget bar.

## [0.2.0] - 2026-12-05

### Breaking

- **Every subscription source is off until you turn it on**: Claude, Antigravity (`agy`), Codex, Copilot, Gemini, Kimi Code, Z.ai and MiniMax. Before that, nothing of theirs is read, run or sent; only whether their login files or CLIs exist is checked.
- **API credit providers are off until you turn them on**: OpenGateway, OpenRouter and the `providers` in `config.json`. A key you have set is no longer sent until its provider is connected.
- **The login-shell capture is off by default** (`shell_env` now defaults to `false`).
- `disable` no longer has a remembered fallback: older versions' kv `disable_last` is deleted and nothing in kv turns a source on.

**What to do after upgrading:** open the **Agent quota** hover card and click **Connect** → **Confirm** for each source you use, or list them in `config.json`:

```json
{ "enable": ["claude", "codex", "copilot", "openrouter"], "shell_env": true }
```

(`"shell_env": true` only if you relied on keys exported by your login shell.)

### Added

- A Sources list in the hover card and the block, grouped into Subscriptions and API credit: each detected source with its state and Connect / Disconnect. Connect first says what the source reads, runs and where it sends it, and only Confirm (within 60 seconds) turns it on. Disconnect stops the source and deletes its saved numbers, history, bar pick and "seen" mark.
- `enable` in `config.json` (merged across both config files; `disable` always wins). A Connect of a config provider is tied to the host of its `url` and lapses when the host changes.
- Old numbers are marked: older than 20 minutes they show their age and are dimmed in the card, block and bar; older than 24 hours the bar shows `stale` instead.
- Reloads keep the last numbers and each source's next due time (kv `polls`), so a reload does not ask every vendor again. The login shell and `key_command` runs wait 10 minutes across reloads too. *Refresh* still asks at once.
- CLIs are also found in Volta, Bun, mise, asdf, pnpm, npm-global and nvm directories.
- `window.luau`, which adds logo rules only for logo files that are present.
- README: what each source reads, runs and sends; where keys come from and what is stored; what each source needs to be found; a Disclaimer.

### Changed

- In the hover card a subscription is picked for the bar by its title row; the usage rows under it no longer highlight or take clicks.
- Copilot gets the GitHub CLI's token from `gh auth token --hostname github.com` instead of reading gh's macOS Keychain item.
- A value from the login-shell capture now comes before a literal parsed from the shell files.
- `agy` and `codex` run by absolute path with the PATH Tern gives processes (the login shell's), no longer with a PATH the plugin builds.
- Claude: a login that never returned numbers on this machine no longer puts a warning in the bar; after a success, an expired login keeps the earlier numbers, marked.
- Installs without the provider logos show Tern's own icons instead of blank space. The gauge and refresh icons are inlined.
- A subscription widget reads `Not connected` before its source is connected.

### Fixed

- Codex rate limits with only a `secondary` window were not shown.
- Shell-file values such as `$VAR` or `${VAR}` were taken literally as keys.
- Claude's rate-limit backoff did not end on an expired login.
- A reload asked every source again at once.

### Security

- A broken `config.json`, a non-object top level (including `[]`), a mistyped `enable`/`disable`, an unknown id or a non-boolean `shell_env` turns every source (subscriptions and API credit) and the login shell off.
- Every side effect of a source (process runs, Keychain calls, credential reads, key search, `key_command` runs, requests) checks that the source is on right before it happens.
- A custom provider URL with user info (`http://localhost:1@other.host/`) is rejected; plain `http` is allowed only to exactly `localhost` or `127.0.0.1`.

## [0.1.0] - 2026-12-05

First public release (up to commit `1c027a3`).

### Added

- Quota of Claude, Antigravity (`agy`), Codex, GitHub Copilot, Gemini CLI, Kimi Code, Z.ai and MiniMax, found automatically, with gauges, reset countdowns and an elapsed-time tick, in a combined widget, per-source widgets and the **Agent quota** block.
- Credit balance of OpenGateway, OpenRouter and custom providers from `config.json`.
- Bar picks, Used / Left switch, Refresh, graph history.
- `config.json`: `disable`, `shell_env`, `key_files`, `key_command`, `extra_env`, `providers`.

[0.13.0]: https://github.com/ohmy-july/tern-agent-quota/compare/v0.12.4...v0.13.0
[0.12.4]: https://github.com/ohmy-july/tern-agent-quota/compare/v0.12.3...v0.12.4
[0.12.3]: https://github.com/ohmy-july/tern-agent-quota/compare/v0.12.2...v0.12.3
[0.12.2]: https://github.com/ohmy-july/tern-agent-quota/compare/v0.12.1...v0.12.2
[0.12.1]: https://github.com/ohmy-july/tern-agent-quota/compare/11200f0...v0.12.1
[0.12.0]: https://github.com/ohmy-july/tern-agent-quota/compare/5cd237d...11200f0
[0.11.5]: https://github.com/ohmy-july/tern-agent-quota/compare/632eafd...5cd237d
[0.11.4]: https://github.com/ohmy-july/tern-agent-quota/compare/2a06e2b...ef62e66
[0.11.3]: https://github.com/ohmy-july/tern-agent-quota/compare/b8b87cf...2a06e2b
[0.11.2]: https://github.com/ohmy-july/tern-agent-quota/compare/a7bde32...b8b87cf
[0.11.1]: https://github.com/ohmy-july/tern-agent-quota/compare/526822a...a7bde32
[0.11.0]: https://github.com/ohmy-july/tern-agent-quota/compare/2c0bb20...526822a
[0.10.0]: https://github.com/ohmy-july/tern-agent-quota/compare/ff76cd5...2c0bb20
[0.9.0]: https://github.com/ohmy-july/tern-agent-quota/compare/a6ca852...ff76cd5
[0.8.1]: https://github.com/ohmy-july/tern-agent-quota/compare/6230dd7...a6ca852
[0.8.0]: https://github.com/ohmy-july/tern-agent-quota/compare/6314bcd...6230dd7
[0.7.0]: https://github.com/ohmy-july/tern-agent-quota/compare/afe84d6...6314bcd
[0.6.2]: https://github.com/ohmy-july/tern-agent-quota/compare/96aab12...afe84d6
[0.6.1]: https://github.com/ohmy-july/tern-agent-quota/compare/8fb3937...96aab12
[0.6.0]: https://github.com/ohmy-july/tern-agent-quota/compare/b3f46a9...8fb3937
[0.5.0]: https://github.com/ohmy-july/tern-agent-quota/compare/2872a4c...b3f46a9
[0.4.1]: https://github.com/ohmy-july/tern-agent-quota/compare/d04a3cb...2872a4c
[0.4.0]: https://github.com/ohmy-july/tern-agent-quota/compare/7351a54...d04a3cb
[0.3.0]: https://github.com/ohmy-july/tern-agent-quota/compare/169472f...7351a54
[0.2.0]: https://github.com/ohmy-july/tern-agent-quota/compare/1c027a3...169472f
[0.1.0]: https://github.com/ohmy-july/tern-agent-quota/tree/1c027a3
