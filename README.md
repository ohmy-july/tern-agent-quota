<div align="center">

# tern-agent-quota

**Your coding-agent quotas and API credit, right in Tern's widget bar.**

Tern에서 구독제 LLM 사용량과 API 크레딧 잔액을 한눈에 보는 플러그인

Claude · Antigravity · Codex · GitHub Copilot · Gemini CLI · Kimi Code · Z.ai · MiniMax · Ollama Cloud · Synthetic · OpenCode Go, plus OpenGateway, OpenRouter, DeepSeek, Moonshot, SiliconFlow, PPIO, Novita AI, Vercel AI Gateway and your own credit APIs

![Agent quota hover card above Tern's widget bar, dark theme](docs/screenshot.png)

[![License: 0BSD](https://img.shields.io/badge/license-0BSD-blue.svg)](LICENSE)
![Tern plugin](https://img.shields.io/badge/Tern-plugin-8A2BE2)

[Install](#-install) · [Supported sources](#-supported-sources) · [Privacy](#-what-it-reads-and-sends) · [Configuration](#%EF%B8%8F-configuration) · [Changelog](CHANGELOG.md)

</div>

---

## ✨ Features

- 🔌 **Opt-in**: no login or key is used and nothing is sent until you connect a source; before that the plugin only checks which login files and CLIs exist and which keys are set in `config.json`, Tern's environment, shell files, `key_files` or kv `<id>_api_key` (`realpath` runs for a file Tern's bounded read refuses, usually a symlink, at most once per detection pass). Two clicks, and the card first says what it will read, run and send.
- 📊 **Gauges at a glance**: usage per window, reset countdown and a tick for elapsed time, with a *Used* / *Left* switch and one-click refresh.
- 📌 **Pick what the bar shows**: one subscription and one API balance, chosen with a click in the hover card.
- ↕️ **Your order**: move subscriptions and API credit providers up or down in the hover card, or drag their cards in the block.
- 🕰️ **Honest numbers**: values older than 20 minutes are dimmed and show their age; a reload shows the last numbers instead of asking every vendor again.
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

Then open the command palette → **Edit widgets…** and add **Agent quota**. Rest the pointer on it: the card starts as **Connect your sources**. Click **Connect** next to a source, read what it will do, then **Confirm**. Each source says what it will read, run and send before you confirm it:

![The Sources list asking to confirm Antigravity before its command is run, light theme](docs/sources.png)

You can also turn sources on in [`config.json`](#%EF%B8%8F-configuration) instead of clicking:

```json
{ "enable": ["claude", "codex", "copilot", "openrouter"] }
```

API credit providers (OpenGateway, OpenRouter, DeepSeek, Moonshot, SiliconFlow, PPIO, Novita AI, Vercel AI Gateway, and any you add in `config.json`) are connected the same way: a key you have set is sent only after you connect its provider.

## 🔌 Supported sources

| Subscriptions | API credit |
| - | - |
| Claude (Claude Code) | OpenGateway |
| Antigravity (`agy`) | OpenRouter |
| Codex | DeepSeek |
| GitHub Copilot | Moonshot (Kimi API) |
| Gemini CLI | SiliconFlow |
| Kimi Code | PPIO |
| Z.ai GLM Coding Plan | Novita AI |
| MiniMax Coding/Token Plan | Vercel AI Gateway |
| Ollama Cloud | any provider you add in `config.json` |
| Synthetic | |
| OpenCode Go | |

Gemini CLI, Kimi, Z.ai and MiniMax have been tested with sample responses only; Ollama Cloud, Synthetic and OpenCode Go follow other open-source clients (unverified against live accounts, see [Reference](#-reference)); DeepSeek, Moonshot, SiliconFlow, PPIO, Novita AI and Vercel AI Gateway follow their providers' documentation and have not been checked against live accounts. See also the [Disclaimer](#%EF%B8%8F-disclaimer).

## 🔗 Connecting sources

**First run.** With nothing connected, the hover card (and the **Agent quota** block) is the Sources list, in two groups, *Subscriptions* and *API credit*: one row per source found on this machine, with its state and a button. A source that is not found is not listed (see the table below for what each one needs); with none found, the list says *No logins or API keys detected*.

**Connect** shows, under the row, what that source reads, runs and where it sends it (for an API key: the host it goes to, never its value; a credit provider also names the variable it was found in, e.g. *Sends your OPENROUTER_API_KEY to openrouter.ai every 5 min*, while the six API-key subscriptions show fixed text such as *Sends your Kimi API key (environment, shell files, key_files, key_command or kv) to api.kimi.com every 5 min*), with **Confirm** and **Cancel**. Only **Confirm** turns it on, and only while that Connect is waiting (at most 60 seconds, one source at a time; a reload cancels it). The list stays open so you see *Checking…* turn into numbers or a reason.

On Windows the Sources list also has a **WSL fallback** row; see `wsl` under [Configuration](#%EF%B8%8F-configuration).

**Disconnect** turns a source off at once (no confirmation: it only stops things, and connecting again is two clicks). Its timer stops, a Codex process it started is stopped, a late answer is dropped, and its saved numbers, graph history, bar pick and "has answered before" mark are deleted. It stays off across reloads, also when `config.json` lists it in `enable`; **Connect** again undoes that.

<details>
<summary><b>States, after connecting, and what turns a source on</b></summary>

**States.** *Detected* (its login file or CLI exists), *API key found* (a key with one of its variable names is set), *Configured (key command)* (a credit provider whose key comes from a `key_command`, which is not run before connecting), *Off in config.json* (listed in `disable`; no button), and once connected *Checking…*, *Connected*, *Login expired* / *Key rejected*, *Login required*, *Unavailable*, *Credit unavailable*, *No login found* / *No API key found* (*No Claude Code login found*), Claude's own reasons (e.g. *Mac blocked the Claude login*, *Can't reach Anthropic, retrying later…*), or *Error: …*.

**After connecting,** the card is the usual one (numbers first), in two groups, *Subscriptions* and *API credit*, with one more row at the bottom: *Sources · N connected* (and *· M new* when a found source is not connected yet) with **Manage**, which opens the list again; **Done** closes it. The list stays open until **Done**: Tern tells a plugin nothing when its card opens or closes, so the plugin cannot reset it when the card is closed and opened again. A connected source that has no numbers yet (checking, no subscription, an expired login) keeps a one-line row in its group, so it never just disappears. The bar picks a subscription by itself only once it has shown numbers.

**What turns a source on:** (`enable` in config.json, or a confirmed Connect) minus Disconnect minus `disable` in config.json. `disable` always wins, buttons included. A Connect of a provider from `config.json` is tied to the host of its `url`: when the host changes, the provider is off until you connect it again (`enable` needs no new click: the config is the consent). If any existing `config.json` cannot be parsed, is not a JSON object, has an `enable`/`disable` that is not a list of strings or an unknown id (known: the built-in subscriptions and credit providers, and the `providers[].id` of the config files), every source, API credit included, is off whatever was clicked, and the card says so.

</details>

<details>
<summary><b>Why isn't a source listed? (what each one needs to be found)</b></summary>

Before a source is connected only these checks run: whether a file exists, and for API-key sources whether a key with one of its names is set in the places below (the shell files are read for the names; the value is neither kept nor shown). Nothing is sent, and no CLI or command is run; the only thing that can run is `realpath`, for a symlinked config, shell or key file, as in the *Opt-in* feature above.

| Source | Listed when | Searched |
| - | - | - |
| Claude | `~/.claude/.credentials.json` exists, or a `claude` binary is found | binaries: see *Binaries* below |
| Antigravity | an `agy` binary is found | binaries |
| Codex | a `codex` binary is found (with or without a login: without one, Codex answers *authentication required* and its section stays hidden; a login file, `$CODEX_HOME/auth.json`, default `~/.codex/auth.json`, only decides which copy is used when Windows and WSL both have one) | binaries |
| Copilot | `~/.config/github-copilot/apps.json` or `hosts.json`, or `~/.config/gh/hosts.yml` exists | — |
| Gemini | `~/.gemini/oauth_creds.json` exists | — |
| Kimi Code | `KIMI_CODE_API_KEY` or `KIMI_API_KEY` is set | Tern's environment, shell files, `key_files`, kv `kimi_api_key` (not `key_command`) |
| Z.ai | `ZAI_API_KEY` or `Z_AI_API_KEY` is set | as Kimi (kv `zai_api_key`) |
| MiniMax | `MINIMAX_CODE_API_KEY`, `MINIMAX_CODING_API_KEY` or `MINIMAX_API_KEY` is set | as Kimi (kv `minimax_api_key`) |
| Ollama Cloud | `OLLAMA_API_KEY` is set | as Kimi (kv `ollama_api_key`) |
| Synthetic | `SYNTHETIC_API_KEY` is set | as Kimi (kv `synthetic_api_key`) |
| OpenCode Go | `OPENCODE_GO_API_KEY` is set | as Kimi (kv `opencode-go_api_key`); OpenCode's own `auth.json` is not read |
| OpenGateway | `OPENGATEWAY_API_KEY` is set | Tern's environment, shell files, `key_files`, kv `opengateway_api_key` |
| OpenRouter | `OPENROUTER_API_KEY` (or an `extra_env` name) is set | as OpenGateway (kv `openrouter_api_key`) |
| DeepSeek, Moonshot, SiliconFlow, PPIO, Novita AI, Vercel AI Gateway | `DEEPSEEK_API_KEY`, `MOONSHOT_API_KEY`, `SILICONFLOW_API_KEY`, `PPIO_API_KEY`, `NOVITA_API_KEY`, `AI_GATEWAY_API_KEY` (or an `extra_env` name) is set | as OpenGateway (kv `<id>_api_key`, e.g. `deepseek_api_key`) |
| a config provider | one of its `env` names is set, or it has a `key_command` (*Configured (key command)*) | as OpenGateway (kv `<id>_api_key`) |

*Binaries* are looked for in `~/.local/bin`, `~/.volta/bin`, `~/.bun/bin`, `~/.local/share/mise/shims`, `~/.asdf/shims`, `~/Library/pnpm`, `~/.npm-global/bin`, every `~/.nvm/versions/node/*/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin` and Tern's `PATH` (results cached; *Refresh* looks again). A Claude Code whose login lives only in the macOS Keychain and whose `claude` binary is elsewhere is not listed: add `"claude"` to `enable`.

**Per OS.** Everything that differs between systems sits in one `PLATFORM` section near the top of `aq_core.luau`.

| | macOS | Linux | Windows |
| - | - | - | - |
| Home directory | `$HOME` | `$HOME` | `%USERPROFILE%` (where the CLIs keep their files), else `%HOME%` |
| `PATH` separator, program names | `:`, `name` | `:`, `name` | `;`, `name.exe`, `name.cmd`, `name.bat` |
| Extra binary dirs (besides `PATH`) | the list above | the list above | `~\.local\bin`, `%LOCALAPPDATA%\Microsoft\WinGet\Links`, `%APPDATA%\npm` |
| Claude login | `~/.claude/.credentials.json`, else the Keychain | `~/.claude/.credentials.json` | `%USERPROFILE%\.claude\.credentials.json` |
| Codex | `$CODEX_HOME` or `~/.codex` | same | `%CODEX_HOME%` or `%USERPROFILE%\.codex` |
| GitHub CLI `hosts.yml` | `~/.config/gh/hosts.yml` | `~/.config/gh/hosts.yml` | `%APPDATA%\GitHub CLI\hosts.yml`, then `~/.config/gh/hosts.yml` |
| Copilot editor files, Gemini | `~/.config/github-copilot/*.json`, `~/.gemini/oauth_creds.json` | same | same paths under `%USERPROFILE%` (not confirmed on Windows) |
| `wsl` setting (fallback to a WSL home for Claude, Gemini, `hosts.yml`, `agy`, Codex) | ignored | ignored | `\\wsl.localhost\<distro>` + `home`, see [Configuration](#%EF%B8%8F-configuration) |
| Plugin data / `config.json` | see [Configuration](#%EF%B8%8F-configuration) | | |

The macOS Keychain is only consulted on macOS. `key_files` entries may start with `~/` (on Windows also `~\`) or be absolute (`C:\...`, `C:/...` on Windows). Only macOS has the `security` command; on Linux and Windows every lookup is a plain existence check.

</details>

## 🔐 What it reads and sends

Everything runs on your machine. Per source, once connected (subscriptions, then API credit providers):

| Source | Reads | Runs | Sends to (as) |
| - | - | - | - |
| Claude | `~/.claude/.credentials.json`, else the `Claude Code-credentials` item of the macOS login Keychain (`security … -w`; to find a login with no file or binary, `security` without `-w`, which prints no secret) | `security`; `realpath` for a login file Tern's bounded read refuses (usually a symlink) | `api.anthropic.com/api/oauth/usage`, every 5 min |
| Antigravity | what `agy` prints | `agy --print /usage --output-format text`, every 5 min (with the [WSL fallback](#%EF%B8%8F-configuration) on and no `agy` in Windows, inside WSL through `wsl.exe`) | nothing (agy itself talks to Google) |
| Codex | what the app-server answers (the plugin never reads `~/.codex/auth.json`) | `codex app-server`, every 5 min, stopped after the answer (with the [WSL fallback](#%EF%B8%8F-configuration) on, inside WSL through `wsl.exe` when Windows has no Codex CLI, or only one without a login file while the WSL one has a login file). The CLI uses and **may renew its own login and writes its usual state under `~/.codex`** | nothing (the CLI talks to OpenAI) |
| Copilot | `oauth_token` from `~/.config/github-copilot/apps.json` / `hosts.json`; else `~/.config/gh/hosts.yml`, else what `gh auth token --hostname github.com` prints (gh may refresh a near-expiry token of its own) | `gh auth token` (only when hosts.yml has a user but no token); `realpath` for a login file Tern's bounded read refuses (usually a symlink) | `api.github.com/copilot_internal/user`, identifying as **VS Code Copilot Chat** |
| Gemini | `~/.gemini/oauth_creds.json` (`access_token`) | `realpath` if Tern's bounded read refuses that file (usually a symlink) | `cloudcode-pa.googleapis.com` (`loadCodeAssist`, `retrieveUserQuota`), identifying as **Gemini CLI** |
| Kimi / Z.ai / MiniMax | your API key ([key sources](#-where-keys-come-from-and-what-is-stored)) | its `key_command`, if you set one; `realpath` for a shell or key file Tern's bounded read refuses (usually a symlink) | `api.kimi.com`, `api.z.ai`, `api.minimax.io` |
| Ollama Cloud / Synthetic / OpenCode Go | your API key, as Kimi | as Kimi | `ollama.com/api/balance`, `api.synthetic.new/v2/quotas`, `opencode.ai/zen/go/v1/usage`, every 5 min |
| OpenGateway | your key | its `key_command`, if set; `realpath` as above | `apis.opengateway.ai/v1/credits`, every 2 min |
| OpenRouter | your key | its `key_command`, if set; `realpath` as above | `openrouter.ai/api/v1/credits`, then `/api/v1/key`, every 5 min |
| DeepSeek, Moonshot, SiliconFlow, PPIO, Novita AI, Vercel AI Gateway | your key | its `key_command`, if set; `realpath` as above | `api.deepseek.com`, `api.moonshot.cn`, `api.siliconflow.cn`, `api.ppio.com`, `api.novita.ai`, `ai-gateway.vercel.sh` (see [Credit providers](#-reference)), every 5 min |
| a config provider | your key | its `key_command`, if set; `realpath` as above | the `url` you configured (host shown when connecting), every 5 min |

Tokens and keys go only in request headers to the hosts above. They are never logged, shown, or written to disk by the plugin (see the next section for what is written). A login owned by another tool is only read; the plugin never writes or refreshes it (Codex's and gh's own renewals above are those tools' doing).

## 🔑 Where keys come from and what is stored

**Where an API key is read from** (connected credit providers; the API-key subscriptions differ, see below the table), first hit wins:

| Order | Source | Notes |
| - | - | - |
| 1 | `key_command` in config.json | a command you name (e.g. 1Password, `pass`); its first word of output. Runs only once its source is connected, then at most every 10 minutes across reloads, and on *Refresh*. |
| 2 | Tern's own environment | a Tern started from the Dock has few variables |
| 3 | shell files: `~/.profile`, `~/.zshenv`, `~/.zprofile`, `~/.zshrc`, `~/.bash_profile`, `~/.bashrc` | `export NAME=value` / `NAME=value` lines with a literal value. A value the shell would expand (`$VAR`, `${…}`, `$(…)`, backticks; bare or in double quotes) is skipped; inside single quotes it is literal. On macOS and Linux a file Tern's bounded read refuses (usually a symlink) is resolved with `realpath` and its target read (a regular file of at most 512 KiB); on Windows it is skipped. The files are only read, never run: for a key your startup files compute, use `key_command` or `key_files`. |
| 4 | plugin kv `<id>_api_key` (e.g. `openrouter_api_key`) | **plain text** in Tern's plugin data folder. The plugin only reads it; you set it. |
| 5 | `key_files` in config.json | same line format, e.g. a `.env` file |

Kimi Code, Z.ai, MiniMax, Ollama Cloud, Synthetic and OpenCode Go use a different order: `key_command` first, then for each variable name in turn Tern's environment, the shell files and `key_files`, and the kv `<id>_api_key` last. An earlier name wins wherever it is set.

Other tools' logins (Claude, Copilot, gh, Gemini) are read from their own files, the Keychain or `gh` as listed above.

**What the plugin writes** (plugin kv, a plain JSON file in Tern's data folder; `config.json` is only read):

| kv key | Holds |
| - | - |
| `connected`, `disconnected` | the source ids you confirmed or disconnected (written only by those buttons); for a config provider, the host its Connect was for |
| `claude_last` | Claude's last percentages and reset times |
| `polls` | per source: when it was last asked, when it is next due, and its last numbers (percentages, reset times, balances); for `key_command` runs only a time and what was run (the command's arguments from your config) |
| `history` | the graph's points (one percentage per poll, 120 per source) |
| `sub_seen` | which sources have shown numbers here |
| `copilot_gh_none` | the GitHub CLI user plus a checksum of `hosts.yml` without its token lines, after Copilot said "no Copilot" for it |
| `wsl_off`, `wsl_found` | `wsl_off`: `true` after **Turn off** on the WSL fallback row when `config.json` has `wsl` (absent: on); `wsl_found`: the WSL distro and home found by **Turn on** without a `wsl` setting |
| `pin_sub`, `pin_api`, `display` | your bar picks and the Used / Left choice |
| `order` | your order of the subscriptions and of the API credit providers: `{ sub = { ids }, api = { ids } }` (absent: the built-in order) |

No token or key is ever written. Tern's encrypted secret store (`tern.secrets`) is only available to a plugin's window half, while all reading and polling here happens in the host half (where your panes run), so keys are not stored at all, only looked up. Older versions' `disable_last` and `copilot_gh_keychain_failed` keys are deleted at load.

## 🧱 Widgets and views

| Widget | Shows |
| - | - |
| `agent-quota/agents` — *Agent quota* | Every connected source in one widget; the hover card lists them all (also config providers) and holds the Sources list. |
| `agent-quota/claude` — *Claude quota* | Claude 5h/7d usage. |
| `agent-quota/agy` — *Antigravity (agy) quota* | agy pools. |
| `agent-quota/codex`, `/copilot`, `/gemini`, `/kimi`, `/zai`, `/minimax`, `/ollama`, `/synthetic`, `/opencode-go` — *… quota* | That subscription's windows. |
| `agent-quota/credit` — *OpenGateway credit* | OpenGateway balance. |
| `agent-quota/openrouter` — *OpenRouter credit* | OpenRouter balance. |

![The Agent quota widget in its bar, ring, graph and text styles](docs/styles.png)

The quota widgets offer the `bar`, `ring`, `graph` and `text` styles; the credit widgets only `text`.

A subscription widget reads `Not connected` until you connect it, then `Not detected` while its login or key is missing and `No usage yet` until it has numbers (Claude's says why instead when its last ask failed, e.g. `Mac blocked the Claude login`); a credit widget reads `Not connected`, then `Not detected` without a key. With nothing to show the combined widget reads `No agents` (its card still holds the Sources list).

<details>
<summary><b>How the block, hover card and bar behave</b></summary>

The **Agent quota** block (palette) shows one card per source with a meter for each window, then the Sources card with the same buttons and the same Connect → Confirm step (first, when nothing is connected); `r` refreshes, and Tab or the *Used / Left* control switches the display. Claude also lists the server's per-model weekly limits. The hover cards show a gauge per window with its name and percentage above the left end, the reset countdown above the right end and a tick for how much of the window has elapsed, and scroll when taller than the window (Tern keeps 32 rows per card; past that a `+N more` row points to the block). Their header has a *Used* | *Left* switch and a refresh (round arrow) button, and stays in place while the rows scroll under it. A gauge's fill grows from the left when the card opens and moves from the old length to the new one on *Used* | *Left*; numbers that change while the card is open are drawn at once. In the *API credit* group a low or unusable balance is coloured on its amount (and gauge, when the provider reports a total), not on the provider's name. Cards only accept text rows, so `aq_view.luau` encodes the gauge in each row's tone and `styles.css` draws it.

The `graph` style keeps one point per poll, up to 120. The widget text names the fullest window that still has room, with its reset countdown (e.g. `81% 7d · 3d 5h`; in *Left* mode the number is what remains); an exhausted Claude window takes precedence. The combined widget shows two things only, one subscription and one API balance (`11% · $5.38` beside the subscription's logo); its gauge follows that subscription. In its hover card, click a subscription's title row or a provider's credit row to show that one; the pinned rows are the current picks, remembered per machine. Until you pick, the first subscription that has shown numbers and the first provider with money left are shown, both in your order (see **Order** below; by default the order of [Supported sources](#-supported-sources): Claude, else agy, else the others, and the built-in credit providers in the order of that table's API credit column, then your `providers`); a pick always wins over the order. When the sources need more than the 32 rows a card keeps, the sections other than the one in the bar fold to a single row (their fullest window), last first in the order shown, so each stays selectable.

**Order.** The *Subscriptions* group and the *API credit* group each keep their own order; the groups themselves stay where they are (subscriptions first). In the hover card, rest the pointer on a subscription's title row or a provider's credit row: two small arrows at its right end move it up or down past the next one shown (the first row's up arrow and the last row's down arrow are dimmed and do nothing); a click elsewhere on the row still picks it for the bar, and the picked row carries a pin at its right end. In the **Agent quota** block, drag a card to another place within its group. Both save the same order, per machine (kv `order`), and every view follows it: the card's sections and credit rows, the rows of connected sources still without numbers, the block's cards and the bar's choice when nothing is picked (the Sources list keeps its fixed order). A move counts among the sources shown and saves the whole group, the ones not shown included (not connected, no numbers yet): they keep their places, and a source you disconnect and connect again comes back to its saved place. A source the plugin did not know when you saved (a provider added to `config.json` later, or one new in a later version) goes after the saved ones, in the built-in order. With no saved order everything is in the built-in order, as before 0.8.0.

**Old numbers.** Numbers older than 20 minutes (above every poll interval and its backoff ceiling of 15 minutes) show their age: `stale · 2h ago` on the card section, which is dimmed, `Last updated 2h ago.` in the block. The bar only dims them (a warning or error colour stays as it is) and leaves the age to the card. Older than 24 hours the bar shows `stale` in their place.

**Reloads.** The plugin remembers when each source was last asked and its last numbers (kv `polls`). After a reload (or a plugin edit with `tern plugin link`) it shows those numbers and asks each source only when its next poll is due, keeping any backoff. *Refresh* asks every source now, at most every 15 s (a source backing off after a rate limit or an outage is left alone; Claude waits only while rate limited).

</details>

## ⚙️ Configuration

<details>
<summary><b>config.json (optional)</b></summary>

`config.json`, JSON, in either or both of:

1. the plugin's data directory, `<state>/plugin-data/agent-quota/config.json` (kept across reinstalls), where `<state>` is Tern's state directory:

   | OS | `config.json` |
   | - | - |
   | macOS | `~/Library/Application Support/Tern/plugin-data/agent-quota/config.json` |
   | Linux | `$XDG_STATE_HOME/tern/plugin-data/agent-quota/config.json` (default `~/.local/state/tern/plugin-data/agent-quota/config.json`) |
   | Windows | `%LOCALAPPDATA%\Tern\plugin-data\agent-quota\config.json` (e.g. `C:\Users\you\AppData\Local\Tern\plugin-data\agent-quota\config.json`) |

   With `TERN_CONFIG_DIR` set, Tern uses `$TERN_CONFIG_DIR/plugin-data/agent-quota/` on every OS; `tern.plugin.data` is always that folder;
2. the plugin directory itself (handy for a `tern plugin link`ed checkout).

`enable` and `disable` of both files are merged; for every other setting the first file found is used.

```json
{
	"enable": ["claude", "codex", "copilot"],
	"disable": ["agy"],
	"key_files": ["~/.config/llm-keys.env"],
	"wsl": { "distro": "Ubuntu", "home": "/home/you" },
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

- `enable` — source ids to turn on, like a confirmed Connect: `claude`, `agy`, `codex`, `copilot`, `gemini`, `kimi`, `zai`, `minimax`, `ollama`, `synthetic`, `opencode-go`, `opengateway`, `openrouter`, `deepseek`, `moonshot`, `siliconflow`, `ppio`, `novita`, `vercel-ai-gateway`, or a `providers[].id`. A `providers` entry whose id is one of the six credit ids added in 0.10.0 (`deepseek`, `moonshot`, `siliconflow`, `ppio`, `novita`, `vercel-ai-gateway`) is skipped with a warning, and while it exists its `enable`, `extra_env` and `key_command` for that id are ignored (only when they are in the same config file as the entry); rename the entry, and remove or rename that id in `enable`, `extra_env` and `key_command` too, because they then refer to the built-in source. An entry with a subscription id such as `kimi` is not skipped: see below. Case does not matter. A Disconnect in the card still wins.
- `disable` — ids (same set) that stay off whatever is clicked or enabled (e.g. `["agy"]`: `agy` is never run). A source that is off is not read, run or asked; it is only shown as *Off in config.json* when found.
- `key_command` — per provider id, a command (a list of arguments, run without a shell; use absolute paths) whose first word of output is the key: 1Password, `pass`, `security find-generic-password -w …`. For a subscription id it runs only once that source is connected.
- `key_files` — extra files with `export NAME=value` / `NAME=value` lines, searched last for credit providers (for the API-key subscriptions, Kimi Code to OpenCode Go, the stored key comes after them). Paths must be absolute or start with `~/` (on Windows also `~\` or `C:\...`).
- `wsl` — Windows only: `{ "distro": "Ubuntu", "home": "/home/you" }`. When Windows has no login file for Claude, Gemini or the GitHub CLI (Copilot), the plugin also looks in that WSL home, read through `\\wsl.localhost\<distro>\…`: `.claude/.credentials.json`, `.gemini/oauth_creds.json` and `.config/gh/hosts.yml`. `agy` and Codex are found there too and run through `wsl.exe` (see below). A value that came from there is marked **WSL** on its card (`Claude · WSL`).
  - The Sources list has a **WSL fallback** row (*On · <distro>* / *Off*) with **Turn off** / **Turn on**, so you need not edit `config.json` each time. Off stops all reads of the WSL path at once and drops the numbers and graph history of the sources whose numbers came from WSL. **Turn on** asks to **Confirm**. With a valid `wsl` setting the row is on by default, that setting is the one used, and Off is saved as kv `wsl_off`. Without one, the row is off; after **Confirm** the plugin tries these distro names, in order, under `\\wsl.localhost` (Windows cannot list that root): `Ubuntu`, `Ubuntu-24.04`, `Ubuntu-22.04`, `Ubuntu-20.04`, `Debian`, `kali-linux`, `openSUSE-Tumbleweed`, `openSUSE-Leap-15.6`, `archlinux`, `FedoraLinux-42`. It lists `/home` of each (which starts a stopped distro) and uses the one home that has one of the login files above, or `~/.codex/auth.json`, or `agy` in `~/.local/bin` (only checked to exist; kv `wsl_found`, forgotten by **Turn off**). Several or none are not guessed: set `wsl` here then. That probing happens only after Turn on + Confirm, never in a detection pass and never while it is off. On macOS and Linux there is no row, and the setting is ignored (noted in Tern's log at info level, so a config shared between machines is fine).
  - The row sits below the source groups. It is not a source: no history is kept, and its state is per machine (kv). **Turn off** acts at once; **Turn on** asks to **Confirm**, as a Connect. With a valid `wsl` setting, **Confirm** says it reads the login files under `\\wsl.localhost\<distro>`, runs `agy` and `codex` there with `wsl.exe` when Windows has none, and may start that distro. Without one, it says it tries the usual distro names under `\\wsl.localhost`, may start a WSL distro, and checks whether login files exist there (they are not read yet); once on, `agy` and `codex` run there with `wsl.exe` when Windows has none. With several homes the row says *Several WSL homes found; set wsl in config.json*, with none *No WSL login found; set wsl in config.json if your distro has another name*, and stays off.
  - The Windows files come first and are checked as before; the WSL path is not touched while the Windows file exists. For Claude it is also used when the Windows file has no usable token (expired or invalid). A WSL `hosts.yml` is used for its token only: `gh auth token` is not run for it.
  - **Touching that path starts the distro if it is stopped**, and detection looks at it on every pass while the Windows file is missing. A source listed in `disable` never touches it. That is why it is off unless you turn it on (or give `wsl`). The only thing it runs inside WSL is `agy` and `codex` (below), through `wsl.exe`: `agy` when Windows has none, Codex by the rule in the next item; it finds distros and homes itself only after Turn on + Confirm without a `wsl` setting, by probing a few usual distro names.
  - **`agy` and Codex**: when Windows has no `agy`, or no Codex CLI (one with a login file, `%USERPROFILE%\.codex\auth.json` or `%CODEX_HOME%`, wins over one without), and the fallback is on, the plugin looks for the CLI under the WSL home (`~/.local/bin`, `~/.npm-global/bin`, `~/.bun/bin`, `~/.volta/bin`, `~/.cargo/bin`, `~/bin`, `~/.nvm/versions/node/*/bin`; the folders are listed, which also finds a CLI that is a symlink, and nothing is run to find it) and runs it with `wsl.exe -d <distro> --cd ~ -e env PATH=<its folder>:<the usual folders>:<newest nvm bin>:<system folders> <cli> …` (no shell, so your shell startup files are not read: put the CLI in one of those folders). Its PATH is the CLI's own folder, those folders and the newest `~/.nvm` Node `bin`, then the system folders, so a Node CLI needs its `node` in one of them. Turn off stops a Codex that is running there; an `agy` run already started (at most 45 s) finishes on its own and its answer is dropped. For Codex a copy with `~/.codex/auth.json` in the WSL home is preferred to a Windows copy without a login (a `CODEX_HOME` set inside WSL is not read). `wsl.exe` runs as your distro's default user. The card is marked **WSL**; Turn off drops those numbers. As for any source, nothing runs until you connect it.
  - Numbers belong to an account, not to a machine: this only matters when Windows has no login, or a different account from the one you use in WSL. The API-key sources are not looked up in WSL. The login files are only read; nothing is written or refreshed by the plugin (Codex run inside WSL may renew its own login there, as it may in Windows).
  - `distro` may use letters, digits, `.`, `_` and `-`, and must not start with `.`; `home` is an absolute Unix path (starts with `/`, no `..`, no backslash). An invalid value is skipped with a one-time warning; on macOS and Linux the setting is ignored (a note at info level in Tern's log, once per load).
- `extra_env` — additional variable names per provider id; they are tried before the built-in names in every source.
- `providers` — custom credit providers, shown in the combined widget and the block (no dedicated widget) once connected (or listed in `enable`):
  - `id` (letters, digits, `_`, `-`, at most 58 characters; not `claude`, `agy`, `shell` or the id of a built-in credit provider: `opengateway`, `openrouter`, `deepseek`, `moonshot`, `siliconflow`, `ppio`, `novita`, `vercel-ai-gateway`; the id of a subscription such as `kimi` is allowed, see below), `name`, optional `logo` (a file name in `icons/providers/`);
  - `env` — key variable names (looked up like the built-in ones);
  - `url` — `https://`, or `http://localhost` / `http://127.0.0.1` (any port); no user info (`user@host`). Fetched with `GET` every 5 minutes;
  - `balance` — dot path to the remaining balance in the JSON response (`data.balance`; numeric segments index arrays from 1), or `total` and `used` paths and the balance is `total − used`;
  - `header` (default `Authorization`) and `scheme` (default `Bearer`; `""` sends the bare key);
  - `currency` — `"USD"` (default, shown as `$`) or `"CNY"` (shown as `¥`); case does not matter; another value is shown as USD, with a one-time warning.

> [!WARNING]
> Tern follows redirects (up to 10) and drops only an `Authorization` header when it does. A custom `header` such as `X-API-Key` is sent again to wherever the endpoint redirects, and the plugin cannot turn redirects off. Use a custom header only with an endpoint you trust not to redirect elsewhere.

A provider whose `id` is one of the subscription ids (for example `kimi`; also `ollama`, `synthetic` and `opencode-go`, new in 0.11.0) keeps working as a credit provider and takes that id's `extra_env`, `key_command` and stored key; that subscription is then off (logged once).

Changes are picked up at the next detection pass (within 3 minutes) or on *Refresh*; invalid entries are skipped with a one-time warning in Tern's log.

</details>

## 🎨 Logos

Logos are optional and not included in this repository: they are other companies' artwork and trademarks.

- **Where to put them**: your own copies, in the plugin folder on each machine (`tern plugin dir` shows where; the files are not shared between machines by the repository), at `icons/claude.svg`, `icons/antigravity.svg`, `icons/openrouter.svg`, `icons/opengateway-{light,dark}.svg` and `icons/providers/<id>.svg` (plus `-dark.svg` tints).
- **Where to get them**: most of the provider artwork is available as SVG under the MIT licence in the npm package [`@lobehub/icons-static-svg`](https://www.npmjs.com/package/@lobehub/icons-static-svg) (the licence covers that drawing, not the brands' trademarks). Several ids are named differently there, for example `anthropic` is `claude`, `amazon-bedrock` is `bedrock`, `google-vertex` is `vertexai`. Check each brand's own logo rules before you use or share a copy.
- **Loading**: `window.luau` adds a style rule only for the logo files present, at load; reload the plugin after adding some.
- **Without them**: Tern's own icons show (the bar, the OpenGateway widget, the block) and card rows simply have no logo. The gauge and refresh icons are part of the repository and inlined in `styles.css`.
- **In widgets**: with its logo file, the `credit` widget wears OpenGateway's mark, and the combined **Agent quota** widget shows the picked API provider's logo before its balance (also in the **Edit widgets…** previews). The host leaves an em space there only when it has that logo file; a percentage outside 0–100 keeps the logo after the figures, and a window without the logo file shows the em space empty.
- **Built-in providers without a widget** (DeepSeek, Moonshot, SiliconFlow, PPIO, Novita AI, Vercel AI Gateway): `icons/providers/<id>.svg`, and `icons/providers/vercel.svg` for Vercel AI Gateway (lobehub names: `deepseek-color`, `moonshot`, `siliconcloud-color`, `ppio-color`, `novita-color`, `vercel`). With the file, the block card also uses Tern's `provider-<id>` icon, as for a custom provider.
- **Ollama Cloud, Synthetic, OpenCode Go**: card-row logos from `icons/providers/ollama.svg`, `synthetic.svg` and `opencode.svg` (lobehub's `ollama` and `opencode` are single-colour, `currentColor`: give the file a fill and add a `-dark.svg` tint, as for `zai`; lobehub has no Synthetic mark). Their widgets and block cards always use Tern's `provider-ollama`, `provider-synthetic` and `provider-opencode` icons.
- **Custom providers**: a custom provider gets the logo matching its `id`, or the one named by an optional `logo` field (e.g. `"logo": "deepseek"`); without a match it keeps the generic icon.
- **Remote hosts**: logos come from the local plugin folder, so a window attached to a remote host shows Tern's icons for that host's plugin.

## 📚 Reference

<details>
<summary><b>Detection</b></summary>

Detection re-runs every 3 minutes (no reload needed), and on *Refresh* (the card's round arrow, the block's `r`), so a CLI installed or signed in a moment ago appears; the 3-minute timer is not duplicated. A connected source that is not found is not polled. Before connecting, see [what each source needs](#-connecting-sources).

- **Claude** (connected) — the credentials file or the `claude` binary; otherwise on macOS, `security find-generic-password -s "Claude Code-credentials"` (no `-w`). The token comes from the file first, then the Keychain.
- **Credit providers** (connected) — an API key is found ([order](#-where-keys-come-from-and-what-is-stored)).

### Limits of Tern's host environment

The plugin runs in Tern's daemon, which may not have your shell's environment (started from the Dock or as a login item). The plugin does not run your shell to get it: it only reads literal assignments from the [shell files](#-where-keys-come-from-and-what-is-stored). For a key your startup files compute (`export X="$(…)"`, a `source`d vault) or one that needs a prompt, use `key_command` (a command that prints the key) or write it to a file listed in `key_files`. Processes the plugin starts get the PATH Tern builds from your shell's startup files; a Node CLI installed with a version manager that this PATH does not cover may still miss `node`.

</details>

<details>
<summary><b>Subscriptions: credentials and endpoints</b></summary>

Each one is an entry in `SUB_PROVIDERS` in `aq_subs.luau` (id, name, logo, detection, fetch, parser), plus a line in the Sources list (`sources.list` in `aq_view.luau`) saying what Connect does; polling (every 5 min, doubling up to 15 min on 429/5xx/network errors), the card section, the block card, the bar pick (`pin-sub-<id>`), its place in the order (its place in `SUB_PROVIDERS`; after the sources of an order saved before it existed, until the user moves it) and the graph history are generic. When a login has expired the source shows *Login expired* (*Key rejected* for an API key) until that tool signs in again; Gemini keeps its earlier numbers, marked (as does Claude), the others drop them.

Codex errors are reduced to fixed wording: "authentication required" (no ChatGPT login) means *Login required*, "failed to fetch" is a passing failure (a 401 inside it means *Login expired*). An answer that normally means "no subscription" (Copilot 403/404, a non-zero MiniMax status) counts as a failure for a source that has answered before. When Copilot answers "no Copilot" to the GitHub CLI's token, the plugin remembers that (kv `copilot_gh_none`) and does not ask gh or send that token again until *Refresh* or a change to `hosts.yml`. When `gh auth token` fails (not signed in, timed out), gh is not asked again until *Refresh*; earlier numbers stay. An editor-plugin token rejected with 401 falls back to the GitHub CLI's.

| Source | Credential | Asks |
| - | - | - |
| Codex | none read by the plugin: `codex app-server` (stdio JSON-RPC: `initialize`, `account/rateLimits/read`) uses the CLI's own login; stopped after the answer (20 s limit; also on unload and Disconnect) | the Codex CLI, which calls OpenAI |
| GitHub Copilot | `oauth_token` from the editor plugins' files, else gh's `hosts.yml`, else `gh auth token --hostname github.com` | `GET https://api.github.com/copilot_internal/user` |
| Gemini CLI | `access_token` while unexpired (Gemini CLI renews it while it runs) | `POST https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist`, `…:retrieveUserQuota` |
| Kimi Code | the API key | `GET https://api.kimi.com/coding/v1/usages` |
| Z.ai GLM Coding Plan | the API key | `GET https://api.z.ai/api/monitor/usage/quota/limit` |
| MiniMax Coding/Token Plan | the API key | `GET https://api.minimax.io/v1/token_plan/remains` |
| Ollama Cloud | the API key (`OLLAMA_API_KEY`, from ollama.com/settings/keys) | `GET https://ollama.com/api/balance` |
| Synthetic | the API key (`SYNTHETIC_API_KEY`) | `GET https://api.synthetic.new/v2/quotas` |
| OpenCode Go | the API key (`OPENCODE_GO_API_KEY`) | `GET https://opencode.ai/zen/go/v1/usage` |

For the API-key sources the variable names are tried in the listed order across all key sources (a `MINIMAX_CODE_API_KEY` in `~/.zshrc` beats a `MINIMAX_API_KEY` in Tern's environment). Window labels come from the reported window length (`300` minutes → `5h`, `10080` → `7d`, `43200` → `30d`); Codex accounts with several rate-limit buckets prefix each window with the bucket's name. Codex shows the error tone when it reports that ordinary usage is not allowed.

The three added in 0.11.0 follow other open-source clients, not vendor documentation, and are **unverified** against live accounts (a JSON answer of another shape hides the section, Sources reads *Login required* and polling drops to every 30 minutes; an answer that is not a JSON object shows an error):

- **Ollama Cloud** ([CodexBar `ollama-api.ts`](https://github.com/steipete/CodexBar/blob/main/Sources/CodexBarCore/Resources/Plugins/ollama-api.ts), [ai-usagebar `src/ollama`](https://github.com/akitaonrails/ai-usagebar/tree/main/src/ollama) and its captured answers): `included.session` and `included.weekly` give `remaining_percent` (what is left) and `resets_at`, shown as `5h` and `7d`; an account on the dollar allowance gets one `Monthly` window instead, `(allowance_usd − balance_usd) / allowance_usd`, resetting at `included.period.until`. Purchased credits (`purchased.balance_usd`) are not shown.
- **Synthetic** ([Synthetic's own octofriend `quota.ts`](https://github.com/synthetic-lab/octofriend/blob/main/octofriend/source/utils/quota.ts), [CodexBar `synthetic.js`](https://github.com/steipete/CodexBar/blob/main/Sources/CodexBarCore/Resources/Plugins/synthetic.js)), at the top level or under `data`: `planWeeklyLimit.percentRemaining` (percentage points left, also below 1) as `7d`; without it the older `rollingFiveHourLimit` (`remaining` of `max`) as `5h` and `weeklyTokenLimit` (`remainingCredits` of `maxCredits`, else `percentRemaining` as points: unverified) as `7d`; and `search.hourly` (`requests` of `limit`) as `Search 1h`, which does not count as the plan's limit (it stays a row, but is never the bar, headline or graph value while another window exists). The weekly quota regenerates in steps, so the time shown is the next step (`nextRegenAt`, `nextTickAt`; `renewsAt` for search), not a full reset, and these windows get no pace mark.
- **OpenCode Go** ([ai-usagebar `src/opencode_go`](https://github.com/akitaonrails/ai-usagebar/tree/main/src/opencode_go), [GCMP `opencodeUsage.ts`](https://github.com/VicBilibily/GCMP/blob/main/src/quota/parsers/opencodeUsage.ts)): `usage.rolling`, `usage.weekly` and `usage.monthly`, each `{ status, percent, resetsAt }`, with `percent` the share used, shown as `5h`, `7d` and `Monthly`. A window with status `rate-limited` shows *Limit reached* (unverified). A key without a Go plan is answered HTTP 403: that counts as no subscription (the source hides; after earlier numbers it counts as a failure and keeps them), while 401 still reads *Key rejected*. Only `OPENCODE_GO_API_KEY` and the plugin's usual key sources are used: OpenCode's own `auth.json` / `opencode.db` login is not read.

Not supported: **Cursor** (its login token lives in Cursor's live SQLite state database, and the reference implementations disagree on the usage endpoint), the **Kimi Code CLI** login (reusing it requires creating a device-id file in Kimi's directory; use a Kimi Code API key), the China-region hosts of Kimi, Z.ai/BigModel and MiniMax, and **ClinePass** and **Mistral** (no documented usage route). Methods were taken from [oh-my-pi `packages/ai/src/usage`](https://github.com/can1357/oh-my-pi/tree/main/packages/ai/src/usage), [CodexBar `docs/`](https://github.com/steipete/CodexBar/tree/main/docs) and [Quotio](https://github.com/nguyenphutrong/quotio) (`apps/cli/src/providers/catalog`).

</details>

<details>
<summary><b>Credit providers</b></summary>

The response shapes of the DeepSeek, Moonshot, SiliconFlow, PPIO, Novita and Vercel AI Gateway sources, and of Ollama Cloud, Synthetic and OpenCode Go (above), come from vendor documentation and open-source trackers and were never checked with a live account.

| Provider | Key variable | Endpoint | Shown |
| - | - | - | - |
| OpenGateway | `OPENGATEWAY_API_KEY` | `GET https://apis.opengateway.ai/v1/credits` | balance, key status, spending limit (polled every 2 min) |
| OpenRouter | `OPENROUTER_API_KEY` | `GET https://openrouter.ai/api/v1/credits`, then `GET https://openrouter.ai/api/v1/key` | see below (polled every 5 min) |
| DeepSeek | `DEEPSEEK_API_KEY` | `GET https://api.deepseek.com/user/balance` | `total_balance` of the USD entry of `balance_infos` when above zero, else the first entry above zero, else USD (or the first valid; negative entries only when no entry is zero or above); `key unavailable` when `is_available` is false |
| Moonshot (Kimi API) | `MOONSHOT_API_KEY` | `GET https://api.moonshot.cn/v1/users/me/balance` | `data.available_balance`, CNY |
| SiliconFlow | `SILICONFLOW_API_KEY` | `GET https://api.siliconflow.cn/v1/user/info` | `data.totalBalance`, CNY |
| PPIO | `PPIO_API_KEY` | `GET https://api.ppio.com/openapi/v1/billing/balance/detail` | `availableBalance` ÷ 10000, CNY |
| Novita AI | `NOVITA_API_KEY` | `GET https://api.novita.ai/openapi/v1/billing/balance/detail` | `availableBalance` ÷ 10000, USD |
| Vercel AI Gateway | `AI_GATEWAY_API_KEY` | `GET https://ai-gateway.vercel.sh/v1/credits` | `balance`, USD |

Moonshot and SiliconFlow use the China endpoints (`api.moonshot.cn`, `api.siliconflow.cn`) and CNY; a key from the international platform is expected to be refused (401) there, per the vendors' documentation, so for it add a `providers` entry with another id and the `.ai` / `.com` url.

All of them send `Authorization: Bearer <key>`, and the six added in 0.10.0 are polled every 5 min. **Currency**: amounts print as `$` (USD) or `¥` (CNY), per provider or per answer (DeepSeek); a config provider says which with `currency`. Nothing is converted, so a USD and a CNY balance are never added up or compared.

**OpenRouter.** [`/credits`](https://openrouter.ai/docs/api-reference/get-credits) returns the account's `total_credits` and `total_usage`; the plugin shows `total_credits − total_usage` as the balance. That endpoint requires a [management key](https://openrouter.ai/docs/guides/overview/auth/management-api-keys). With an ordinary inference key it answers 401/403 and the plugin falls back to [`/key`](https://openrouter.ai/docs/api-reference/limits), which describes only that key: if the key has a credit limit, `limit_remaining` is shown as the balance (`· key limit`); otherwise only the key's all-time `usage` is shown (`$x used · key has no limit`). To see the account balance, put a management key in a variable of your choice and add it via `extra_env`.

Errors are logged once per distinct problem (Tern log, `WARN`), not on every poll. HTTP 429, 5xx and network errors double the poll interval up to 15 minutes (honouring a numeric `Retry-After`); a success resets it. A 401/403 shows `Credit unavailable` until the key changes or works again.

### Not supported yet (no documented balance API)

Also left out on purpose: **xAI** (its balance needs a management key and a team id), **DeepInfra, StepFun, Kilo, Tripo, ElevenLabs, Venice** (the unit or the auth of their balance answer is not verified), **Anthropic, OpenAI** (their admin-key cost reports are spend, not a balance), and anything that needs request signing or cookies. A provider whose answer has the balance at a fixed JSON path can still be added as a config provider.

- **OpenCode Console / Zen** — the [Console API](https://opencode.ai/docs/console/api/) documents models, inference, batches, providers and a [usage export](https://opencode.ai/docs/console/api/usage-export/) (CSV spend history, owner/admin keys), but no balance endpoint; the balance is only shown in the Console UI ([billing](https://opencode.ai/docs/console/billing/)).
- **openclaude** ([Twigpine/openclaude](https://github.com/Twigpine/openclaude)) — a terminal client for other providers; it has no account or balance of its own. Configure the upstream provider instead (e.g. OpenRouter).
- **opencodex** ([lidge-jun/opencodex](https://github.com/lidge-jun/opencodex)) — a local proxy. Its [management API](https://opencodex.me/reference/management-api/) (local port, separate admin token) documents `GET /api/quota-pool` with per-account subscription windows, not a prepaid balance, and the docs do not spell out the response fields. It would need its own source type, not a registry entry.

</details>

<details>
<summary><b>Adding a built-in provider</b></summary>

1. In `aq_credit.luau` (section *Credit providers (registry)*), write a parser `function(body: any): (CreditFields?, string?)` that returns `{ balance = …, total = …, used = …, status = …, limit = …, note = …, currency = … }` (at least `balance` or `used`; `currency` is `"CNY"` or nil for USD) or `nil, "what was missing"`.
2. Add the id to `gate.credit_ids` in `aq_core.luau` (without it a new id in `enable` turns every source off, as an unknown entry). In `aq_credit.luau`, add an entry to `BUILTIN_PROVIDERS`: `id`, `name`, `icon` (a Tern icon name), `env`, `endpoints = { { url = …, parse = … } }` (later endpoints are tried on 401/403), `header`, `scheme`, `poll_ms`, and optionally `widget` (an id for a dedicated widget).

Detection, polling, backoff, error de-duplication and rendering are shared. Lua allows 200 top-level locals per function, and each module (`aq_*.luau`) has its own (`aq_subs.luau` and `aq_view.luau` use the most, about 90 and 80), so put new code in the module of its area; if a module nears the limit, put the code in fields of existing tables. The modules never `require` each other: `host.luau` requires each one once and they share values through the table they are all called with. Only add providers whose balance endpoint is publicly documented.

</details>

## ⚠️ Disclaimer

- This is an unofficial, community project. It is not affiliated with, endorsed by, or sponsored by Tern, Anthropic, Google, OpenAI, GitHub, or any other provider mentioned here. All product names and trademarks belong to their owners.
- Several sources are read through undocumented endpoints or by reusing another tool's login. They can change or break at any time.
- Using them may be restricted by a provider's terms of service, and could lead to rate limits or account restrictions. Check the terms yourself before enabling a source.
- Numbers shown may be delayed or wrong. Rely on the provider's own dashboard for billing and limits.
- The code in this repository was written entirely by LLMs (AI coding agents) under human direction, and its reviews were done by LLMs too. Read it before you run it.
- The software is provided "as is", without warranty of any kind. Use it at your own risk.

## 📄 License

[0BSD](LICENSE): use, change and redistribute freely, no attribution needed. It covers the code and the gauge and refresh icons, not any provider logo you add.
