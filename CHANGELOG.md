# Changelog

All notable changes to this plugin are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [0.4.1] - 2026-12-07

### Changed

- The hover card's gauges fill from the left when it opens and move from the old length to the new one on **Used | Left**.
- The header buttons light up under the pointer (not the selected side of **Used | Left**), and the card's selectable rows show the normal cursor instead of the hand.

## [0.4.0] - 2026-12-06

### Added

- **Opt-in WSL fallback on Windows.** A `wsl` setting in `config.json` (`{ "distro": "Ubuntu", "home": "/home/you" }`) lets Claude (`.claude/.credentials.json`), Gemini CLI (`.gemini/oauth_creds.json`) and the GitHub CLI login used for Copilot (`.config/gh/hosts.yml`) fall back to the files of that WSL home, read through `\\wsl.localhost\<distro>`. The Windows files come first; the WSL path is only looked at when the Windows file is missing (Claude: or has no usable token), so nothing touches WSL without the setting. Numbers from there are marked **WSL** on the card and in the block. Touching the path starts a stopped distro, which is why it is opt-in. Nothing is run (no `wsl.exe`), distros and homes are never discovered, Codex, `agy` and the API-key sources are not affected, and the files are only read. An invalid `wsl` value is skipped with a warning in Tern's log; on macOS and Linux the setting is ignored with a warning.

## [0.3.0] - 2026-12-06

### Added

- **Windows support.** The home directory is `HOME`, else `USERPROFILE`; `PATH` is split on `;` and programs are looked up as `name.exe`, `name.cmd` and `name.bat`; extra binary directories are `~\.local\bin`, `%LOCALAPPDATA%\Microsoft\WinGet\Links` and `%APPDATA%\npm`; the GitHub CLI's `hosts.yml` is read from `%APPDATA%\GitHub CLI\` (then `~/.config/gh/`); `key_files` accept `C:\...` paths and `~\`. Before this, nothing was detected on Windows.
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

[0.4.0]: https://github.com/ohmy-july/tern-agent-quota/compare/7351a54...main
[0.3.0]: https://github.com/ohmy-july/tern-agent-quota/compare/169472f...7351a54
[0.2.0]: https://github.com/ohmy-july/tern-agent-quota/compare/1c027a3...169472f
[0.1.0]: https://github.com/ohmy-july/tern-agent-quota/tree/1c027a3
