<div align="center">

# tern-agent-quota

**Usage limits and API credit in Tern's widget bar, through the CLIs and API keys you already have. No [omp](https://github.com/can1357/oh-my-pi) needed.**

Tern에서 구독제 LLM 사용량과 API 크레딧 잔액을 한눈에 보는 플러그인 (omp 없이 동작)

Claude Code · Codex · GitHub Copilot · Antigravity · OpenRouter · OpenGateway · [and more](#-supported-sources)

![Agent quota hover card above Tern's widget bar, dark theme, with sample numbers](docs/screenshot.png)

[![License: 0BSD](https://img.shields.io/badge/license-0BSD-blue.svg)](LICENSE)
![Tern plugin](https://img.shields.io/badge/Tern-plugin-8A2BE2)

[Install](#-install) · [Supported sources](#-supported-sources) · [Privacy](#-what-it-reads-and-sends) · [Configuration](docs/reference.md#%EF%B8%8F-configuration) · [Changelog](CHANGELOG.md)

</div>

---

## ✨ Features

- 🔌 **Opt-in**: no login or key is used and nothing is sent until you connect a source, and the card first says what it will read, run and send.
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

Then open the command palette → **Edit widgets…** and add **Agent quota**. Rest the pointer on it, click **Connect** next to a source, read what it will do, then **Confirm**:

![The Sources list asking to confirm Copilot before its command is run, light theme](docs/sources.png)

Use Tern 0.9.57 or later (checked on 0.9.60); on Tern 0.9.55 and 0.9.56 the hover card's header is see-through.

To run it from a clone instead (edits reload automatically):

```sh
git clone https://github.com/ohmy-july/tern-agent-quota
tern plugin link ./tern-agent-quota
```

You can also turn sources on in [`config.json`](docs/reference.md#%EF%B8%8F-configuration) instead of clicking:

```json
{ "enable": ["claude", "codex", "copilot", "openrouter"] }
```

## 🔌 Supported sources

| Subscriptions | API credit |
| - | - |
| Claude (Claude Code) | OpenRouter |
| Codex | OpenGateway |
| GitHub Copilot (`gh`) | |
| Antigravity (`agy`) | |

**Also supported, not checked against live accounts:**

| Subscriptions | API credit |
| - | - |
| Grok (`grok`) | DeepSeek |
| Kimi Code | Moonshot (Kimi API) |
| MiniMax Coding/Token Plan | SiliconFlow |
| Ollama Cloud | PPIO |
| Synthetic | Novita AI |
| OpenCode Go | Vercel AI Gateway |
| | any provider you add in `config.json` |

Kimi, Z.ai and MiniMax have been tested with sample responses only; Ollama Cloud, Synthetic and OpenCode Go follow other open-source clients; the six API credit providers follow their providers' documentation (see [Reference](docs/reference.md#-reference)). See also the [Disclaimer](#%EF%B8%8F-disclaimer).

A source missing from the list? See [what each one needs to be found](docs/reference.md#-connecting-sources).

## 🔐 What it reads and sends

- **Before you connect**, the plugin only checks which CLIs and login files exist and which API keys are set (it reads your shell files and `key_files` for the names). Nothing is sent. The only program that can run is `realpath`, for a symlinked file.
- **Claude, Codex, Grok, Copilot and Antigravity** are asked by running their official CLIs (`claude`, `codex`, `grok`, `gh`, `agy`). The plugin never reads their tokens or the macOS Keychain. The CLIs run every 5 minutes while connected; the Codex CLI **may renew its own login and writes its usual state under `~/.codex`**.
- **API keys** go only in request headers to that provider's host. The plugin never logs, shows or writes them to disk. Exception: a custom `header` you configure is sent again if that endpoint redirects ([warning](docs/reference.md#%EF%B8%8F-configuration)).
- **Disconnect** stops a source at once and deletes its saved numbers.

Exact commands, hosts, key locations and stored data: [what it reads and sends](docs/reference.md#-what-it-reads-and-sends) and [keys and storage](docs/reference.md#-where-keys-come-from-and-what-is-stored).

## ⚙️ More

[Widgets and styles](docs/reference.md#-widgets-and-views) · [`config.json`](docs/reference.md#%EF%B8%8F-configuration) (key commands, WSL, your own credit API) · [Logos](docs/reference.md#-logos) · [Endpoints and adding a provider](docs/reference.md#-reference)

## ⚠️ Disclaimer

- This is an unofficial, community project. It is not affiliated with, endorsed by, or sponsored by Tern, Anthropic, Google, OpenAI, GitHub, or any other provider mentioned here. All product names and trademarks belong to their owners.
- Several sources are read through undocumented endpoints or by running a vendor's CLI. They can change or break at any time.
- Using them may be restricted by a provider's terms of service, and could lead to rate limits or account restrictions. Check the terms yourself before enabling a source.
- Numbers shown may be delayed or wrong. Rely on the provider's own dashboard for billing and limits.
- The code in this repository was written entirely by LLMs (AI coding agents) under human direction, and its reviews were done by LLMs too. Read it before you run it.
- The software is provided "as is", without warranty of any kind. Use it at your own risk.

## 📄 License

[0BSD](LICENSE): use, change and redistribute freely, no attribution needed. It covers the code and the gauge and refresh icons, not the provider logos: those are trademarks of their owners, drawn by [LobeHub](https://github.com/lobehub/lobe-icons) (MIT, [notice](icons/LICENSE-lobehub.txt)).
