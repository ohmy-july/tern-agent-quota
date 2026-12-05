<div align="center">

# tern-agent-quota

**Your coding-agent quotas and API credit, right in Tern's widget bar.**

Tern에서 구독제 LLM 사용량과 API 크레딧 잔액을 한눈에 보는 플러그인

[![License: 0BSD](https://img.shields.io/badge/license-0BSD-blue.svg)](LICENSE)
![Tern plugin](https://img.shields.io/badge/Tern-plugin-8A2BE2)
![Luau](https://img.shields.io/badge/Luau-00A2FF)

[Features](#-features) · [Install](#-install) · [Supported sources](#-supported-sources) · [Privacy](#-what-it-reads-and-sends) · [Configuration](#-configuration)

</div>

---

## ✨ Features

- 🔍 **Auto-detection**: subscriptions and API keys found on your machine show up by themselves; nothing is polled for the rest.
- 📊 **Gauges at a glance**: usage per window, reset countdown, and a tick for how much of the window has elapsed.
- 📌 **Pick what the bar shows**: one subscription and one API balance, chosen with a click in the hover card.
- 🔁 **Used / Left** switch and one-click refresh.
- 🌗 Light and dark themes.
- 🧩 **Extensible**: add your own balance API in `config.json`.

## 🚀 Install

```sh
tern plugin install github.com/ohmy-july/tern-agent-quota
```

or, from a clone, use it in place (edits reload automatically):

```sh
git clone https://github.com/ohmy-july/tern-agent-quota
tern plugin link ./tern-agent-quota
```

Then open the command palette → **Edit widgets…** and add **Agent quota**.

> [!NOTE]
> Provider logos are not included in this repository (see [Logos](#-logos)).

## 🔌 Supported sources

| Subscriptions | API credit |
| - | - |
| Claude (Claude Code) | OpenGateway |
| Antigravity (`agy`) | OpenRouter |
| Codex | any provider you add in `config.json` |
| GitHub Copilot | |
| Gemini CLI | |
| Kimi Code | |
| Z.ai GLM Coding Plan | |
| MiniMax Coding/Token Plan | |

> [!IMPORTANT]
> These rely on each tool's own usage endpoints, several of them undocumented, so any of them may stop working without notice. Gemini CLI, Kimi, Z.ai and MiniMax have been tested with sample responses only. This project is not affiliated with any of these companies; check that each service's terms allow this use.

## 🔐 What it reads and sends

Everything runs on your machine. To show usage, the plugin:

- reads the logins of Claude Code, GitHub Copilot / GitHub CLI (including the macOS Keychain) and Gemini CLI, and the API keys of the other sources, and sends each only to that vendor (a custom provider's key goes to the URL you configure);
- runs `agy` and `codex app-server` when those tools are installed;
- looks for API keys in your environment and shell files, and runs your login shell in the background when a credit-provider key is still missing (after loading and on *Refresh*).

Turn any subscription off with `"disable"` in [`config.json`](#-configuration), and the login-shell capture with `"shell_env": false`.

## 🧱 Widgets and views

| Widget | Shows |
| - | - |
| `agent-quota/agents` — *Agent quota* | Every detected source in one widget; the hover card lists them all (also config providers). |
| `agent-quota/claude` — *Claude quota* | Claude 5h/7d usage. |
| `agent-quota/agy` — *Antigravity (agy) quota* | agy pools. |
| `agent-quota/codex`, `/copilot`, `/gemini`, `/kimi`, `/zai`, `/minimax` — *… quota* | That subscription's windows. |
| `agent-quota/credit` — *OpenGateway credit* | OpenGateway balance. |
| `agent-quota/openrouter` — *OpenRouter credit* | OpenRouter balance. |

<details>
<summary><b>How the block, hover card and bar behave</b></summary>

The **Agent quota** block (palette) shows one card per source with a meter for each window; `r` refreshes, and Tab or the *Used / Left* control switches the display. Claude also lists the server's per-model weekly limits (e.g. Fable). The hover cards show a gauge per window with its name and percentage above the left end, the reset countdown above the right end and a tick for how much of the window has elapsed, scroll when taller than the window (Tern keeps 32 rows per card; past that a `+N more` row points to the block); their header has a *Used* | *Left* switch and a refresh (round arrow) button. Cards only accept text rows, so `host.luau` encodes the gauge in each row's tone and `styles.css` draws it.

The quota widgets offer the `bar`, `ring`, `graph` (one point per poll, up to 120) and `text` styles. The widget text names the fullest window that still has room, with its reset countdown (e.g. `81% 7d · 3d 5h`; in *Left* mode the number is what remains); an exhausted Claude window takes precedence. The combined widget shows two things only, one subscription and one API balance (`11% · $5.38` beside the subscription's logo), however many providers are connected; its gauge follows that subscription. In its hover card, click anywhere in a subscription's section or on a provider's credit row to show that one; the checked rows are the current picks, remembered per machine. Until you pick, Claude (else agy, else the first other subscription found) and the first provider with money left are shown. When the sources need more than the 32 rows a card keeps, the sections other than the one in the bar fold to a single row (their fullest window), last first, so each stays selectable; only beyond that are rows cut (`+N more`).

</details>

## 🎨 Logos

Provider logos are **not included in this repository**: they are other companies' artwork and trademarks. `styles.css` looks for them at `icons/claude.svg`, `icons/antigravity.svg`, `icons/openrouter.svg`, `icons/opengateway-{light,dark}.svg` and `icons/providers/<id>.svg` (plus `-dark.svg` tints); put your own copies there. Without them those logos stay blank, including the Claude logo in the widget bar; everything else works. The gauge and refresh icons are part of the repository. A custom provider gets the logo matching its `id`, or the one named by an optional `logo` field (e.g. `"logo": "deepseek"`); without a match it keeps the generic icon.

## ⚙️ Configuration

<details>
<summary><b>config.json (optional)</b></summary>

`config.json`, JSON, looked up in this order (the first one found is used):

1. the plugin's data directory — on macOS `~/Library/Application Support/Tern/plugin-data/agent-quota/config.json` (kept across reinstalls);
2. the plugin directory itself (handy for a `tern plugin link`ed checkout).

```json
{
	"key_files": ["~/.config/llm-keys.env"],
	"key_command": { "opengateway": ["/opt/homebrew/bin/op", "read", "op://Private/OpenGateway/key"] },
	"extra_env": { "openrouter": ["OPENROUTER_MANAGEMENT_KEY"] },
	"providers": [
		{
			"id": "acme",
			"name": "Acme AI",
			"env": ["ACME_API_KEY"],
			"url": "https://api.acme.example/v1/balance",
			"balance": "data.balance"
		}
	]
}
```

- `key_command` — per provider id, a command (a list of arguments, run without a shell; use absolute paths) whose first word of output is the key: 1Password, `pass`, `security find-generic-password -w …`.
- `shell_env` — `false` stops the login shell capture.
- `disable` — subscription source ids to turn off: `claude`, `agy`, `codex`, `copilot`, `gemini`, `kimi`, `zai`, `minimax` (e.g. `["agy"]`: `agy` is never run). A source that is off is not looked for at all: no credential file or Keychain read, no process, no key search, no request.
- `key_files` — extra files with `export NAME=value` / `NAME=value` lines, searched last. Paths must be absolute or start with `~/`.
- `extra_env` — additional variable names per provider id; they are tried before the built-in names in every source.
- `providers` — custom credit providers, shown in the combined widget and the block (no dedicated widget):
  - `id` (letters, digits, `_`, `-`; not a built-in id), `name`, optional `logo` (a file name in `icons/providers/`);
  - `env` — key variable names (looked up like the built-in ones);
  - `url` — `https://` (or `http://localhost` / `http://127.0.0.1`), fetched with `GET` every 5 minutes;
  - `balance` — dot path to the remaining balance in the JSON response (`data.balance`; numeric segments index arrays from 1), or `total` and `used` paths and the balance is `total − used`;
  - `header` (default `Authorization`) and `scheme` (default `Bearer`; `""` sends the bare key).

Changes are picked up at the next detection pass (within 3 minutes); invalid entries are skipped with a one-time warning in Tern's log.

</details>

## 📚 Reference

<details>
<summary><b>Detection and key lookup</b></summary>

Detection re-runs every 3 minutes (no reload needed). An undetected source is not polled and has no row; its own widget shows `not detected`; with nothing detected the combined widget shows `no agents detected`.

- **Claude** — `~/.claude/.credentials.json` exists, or a `claude` binary is found (see *Binaries*), or (macOS) the login Keychain has a `Claude Code-credentials` item. The OAuth token is read from the file first, then the Keychain, and sent only to `api.anthropic.com`.
- **agy** — an `agy` binary is found.
- **Subscriptions** — see the table under *Subscriptions: credentials and endpoints*: a CLI login file (only checked for existence at detection time), or an API key found the same way as the credit keys below. A login whose account has no such subscription (e.g. `gh` signed in without Copilot, an API-key Codex login) shows nothing.
- **Credit providers** — an API key is found, looking in this order and taking the first hit:
  1. Tern's own process environment (`OPENGATEWAY_API_KEY`, `OPENROUTER_API_KEY`, …);
  2. `export NAME=value` (or `NAME=value`) lines in `~/.profile`, `~/.zshenv`, `~/.zprofile`, `~/.zshrc`, `~/.bash_profile`, `~/.bashrc` — literal values only; values using `$(…)` or backticks are skipped because they cannot be evaluated;
  3. the plugin kv entry `<provider id>_api_key` (e.g. `opengateway_api_key`);
  4. the extra key files listed in the config file (same line format, e.g. a `.env` file);
  5. what your login shell exports. For keys the sources above miss, the plugin runs `$SHELL -l -i` in the background (the capture Tern itself uses, with `TERN_ENV_CAPTURE=1` set), so values computed by your startup files (`export X="$(…)"`, `source ~/.secrets`) are found without any configuration. It keeps only the provider key names, runs once after the plugin loads and again on *Refresh* (or when the set of names changes), and is not available on Windows. `"shell_env": false` turns it off.

A `key_command` entry in the config file overrides all of these for one provider.

*Refresh* (the card's round arrow, the block's `r`) also runs a detection pass, so a CLI installed or signed in a moment ago appears on the next refresh; the 3-minute detection timer is not duplicated.

*Binaries* are looked up in `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin` and Tern's `PATH`.

Keys are only sent to their provider's balance endpoint; they are never logged or shown.

### Limits of Tern's host environment

The plugin runs in Tern's daemon, which may not have your shell's environment (started from the Dock or as a login item). That is what the shell capture and `key_command` are for. A key that only appears after you answer a prompt needs `key_command` or `key_files`. Tern's file API refuses symlinks when reading with a size cap, so a symlinked `~/.zshrc` (e.g. managed by stow) is skipped as a text source; the shell capture still reads it.

</details>

<details>
<summary><b>Subscriptions: credentials and endpoints</b></summary>

Each one is an entry in `SUB_PROVIDERS` in `host.luau` (id, name, logo, detection, fetch, parser); polling (every 5 min, doubling up to 15 min on 429/5xx/network errors), the card section, the block card, the bar pick (`pin-sub-<id>`) and the graph history are generic. The plugin itself only reads credentials belonging to another tool, never writes or refreshes them: when such a token has expired the source shows *Login expired* (*Key rejected* for an API key) until that tool signs in again. Codex is the exception in effect, not in the plugin: its numbers come from running the Codex CLI (`codex app-server`), and the CLI may renew its own token and writes its usual state (sessions, logs, databases) under `~/.codex` while it runs. Tokens the plugin reads are sent only to the fixed vendor host below, in request headers, and are never logged or shown.

A source shows up only once it has answered with numbers; until then an expired login, a rejected key or an error keeps it hidden and out of the bar. After a first success (remembered across reloads in the plugin kv `sub_seen`), an expired login shows *Login expired* and a failed refresh keeps the earlier numbers marked *Refresh failed*. Codex errors are reduced to fixed wording: "authentication required" (no ChatGPT login) hides it, "failed to fetch" is a passing failure (a 401 inside it means *Login expired*). An answer that normally means "no subscription" (Copilot 403/404, a non-zero MiniMax status) counts as a failure for a source that has answered before. When Copilot answers "no Copilot" to the GitHub CLI's token, the plugin remembers that (the user name and a checksum of `hosts.yml` without its token lines, in kv `copilot_gh_none`) and does not read gh's Keychain item or send that token again until *Refresh* or a change to `hosts.yml`; an editor-plugin token rejected with 401 falls back to the GitHub CLI's.

| Source | Detected when | Credential | Asks |
| - | - | - | - |
| Codex | a `codex` binary and `$CODEX_HOME/auth.json` (default `~/.codex`) exist | none read by the plugin: it runs `codex app-server` (stdio JSON-RPC: `initialize`, `account/rateLimits/read`), which uses — and may refresh — the CLI's own login and writes its state under `~/.codex`; the plugin stops it after the answer (20 s limit; also stopped on unload) | the Codex CLI, which calls OpenAI |
| GitHub Copilot | `~/.config/github-copilot/apps.json` or `hosts.json` (Copilot editor plugins), or `~/.config/gh/hosts.yml` (GitHub CLI) exists | `oauth_token` from those files, else gh's Keychain item `gh:github.com` (macOS) | `GET https://api.github.com/copilot_internal/user` |
| Gemini CLI | `~/.gemini/oauth_creds.json` exists | its `access_token` while unexpired (Gemini CLI renews it while it runs; the plugin keeps the last numbers meanwhile) | `POST https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist`, `…:retrieveUserQuota` |
| Kimi Code | `KIMI_CODE_API_KEY` or `KIMI_API_KEY` | that key | `GET https://api.kimi.com/coding/v1/usages` |
| Z.ai GLM Coding Plan | `ZAI_API_KEY` or `Z_AI_API_KEY` | that key | `GET https://api.z.ai/api/monitor/usage/quota/limit` |
| MiniMax Coding/Token Plan | `MINIMAX_CODE_API_KEY`, `MINIMAX_CODING_API_KEY` or `MINIMAX_API_KEY` | that key | `GET https://api.minimax.io/v1/token_plan/remains` |

The API-key sources use the same key sources, `key_command`, `extra_env` and plugin kv entry (`kimi_api_key`, `zai_api_key`, `minimax_api_key`) as the credit providers, but the variable names are tried in the listed order across all sources (a `MINIMAX_CODE_API_KEY` in `~/.zshrc` beats a `MINIMAX_API_KEY` in Tern's environment); a missing subscription key does not start the login-shell capture by itself, though the capture includes these names when it runs. A custom balance provider in `providers` whose `id` is one of the subscription ids (`codex`, `copilot`, `gemini`, `kimi`, `zai`, `minimax`) keeps working; that built-in subscription is then off (logged once), so the provider's `key_command`, `extra_env` and kv key never reach the subscription's vendor. Window labels come from the reported window length (`300` minutes → `5h`, `10080` → `7d`, `43200` → `30d`); Codex accounts with several rate-limit buckets prefix each window with the bucket's name. Codex shows the error tone when it reports that ordinary usage is not allowed.

Not supported: **Cursor** (its login token lives in Cursor's live SQLite state database, which the reference implementation reads only through a private copy, and the reference implementations disagree on the usage endpoint), the **Kimi Code CLI** login (reusing it requires creating a device-id file in Kimi's directory; use a Kimi Code API key), and the China-region hosts of Kimi, Z.ai/BigModel and MiniMax. Methods were taken from [oh-my-pi `packages/ai/src/usage`](https://github.com/can1357/oh-my-pi/tree/main/packages/ai/src/usage), [CodexBar `docs/`](https://github.com/steipete/CodexBar/tree/main/docs) and [Quotio](https://github.com/nguyenphutrong/quotio) (`apps/cli/src/providers/catalog`).

</details>

<details>
<summary><b>Credit providers</b></summary>

| Provider | Key variable | Endpoint | Shown |
| - | - | - | - |
| OpenGateway | `OPENGATEWAY_API_KEY` | `GET https://apis.opengateway.ai/v1/credits` | balance, key status, spending limit (polled every 2 min) |
| OpenRouter | `OPENROUTER_API_KEY` | `GET https://openrouter.ai/api/v1/credits`, then `GET https://openrouter.ai/api/v1/key` | see below (polled every 5 min) |

**OpenRouter.** [`/credits`](https://openrouter.ai/docs/api-reference/get-credits) returns the account's `total_credits` and `total_usage`; the plugin shows `total_credits − total_usage` as the balance. That endpoint requires a [management key](https://openrouter.ai/docs/guides/overview/auth/management-api-keys). With an ordinary inference key it answers 401/403 and the plugin falls back to [`/key`](https://openrouter.ai/docs/api-reference/limits), which describes only that key: if the key has a credit limit, `limit_remaining` is shown as the balance (`· key limit`); otherwise only the key's all-time `usage` is shown (`$x used · key has no limit`). To see the account balance, put a management key in a variable of your choice and add it via `extra_env` (below).

Errors are logged once per distinct problem (Tern log, `WARN`), not on every poll. HTTP 429, 5xx and network errors double the poll interval up to 15 minutes (honouring a numeric `Retry-After`); a success resets it. A 401/403 marks the provider `credit unavailable` until the key changes or works again.

### Not supported yet (no documented balance API)

- **OpenCode Console / Zen** — the [Console API](https://opencode.ai/docs/console/api/) documents models, inference, batches, providers and a [usage export](https://opencode.ai/docs/console/api/usage-export/) (CSV spend history, owner/admin keys), but no balance endpoint; the balance is only shown in the Console UI ([billing](https://opencode.ai/docs/console/billing/)).
- **openclaude** ([Twigpine/openclaude](https://github.com/Twigpine/openclaude)) — a terminal client for other providers; it has no account or balance of its own. Configure the upstream provider instead (e.g. OpenRouter).
- **opencodex** ([lidge-jun/opencodex](https://github.com/lidge-jun/opencodex)) — a local proxy. Its [management API](https://opencodex.me/reference/management-api/) (local port, separate admin token) documents `GET /api/quota-pool` with per-account subscription windows, not a prepaid balance, and the docs do not spell out the response fields. It would need its own source type, not a registry entry.

</details>

<details>
<summary><b>Adding a built-in provider</b></summary>

In `host.luau`, section *Credit providers (registry)*:

1. Write a parser `function(body: any): (CreditFields?, string?)` that returns `{ balance = …, total = …, used = …, status = …, limit = …, note = … }` (at least `balance` or `used`) or `nil, "what was missing"`.
2. Add an entry to `BUILTIN_PROVIDERS`: `id`, `name`, `icon` (a Tern icon name), `env`, `endpoints = { { url = …, parse = … } }` (later endpoints are tried on 401/403), `header`, `scheme`, `poll_ms`, and optionally `widget` (an id for a dedicated widget).

Detection, polling, backoff, error de-duplication and rendering are shared. Only add providers whose balance endpoint is publicly documented.

</details>

## 📄 License

[0BSD](LICENSE): use, change and redistribute freely, no attribution needed. It covers the code and the gauge and refresh icons, not any provider logo you add.
