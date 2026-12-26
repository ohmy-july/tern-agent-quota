#!/bin/sh
# usage: tests/claude-limits.sh (needs `tern` on PATH; Unix). Loads a copy of the plugin in a headless Tern with a
# scratch HOME and a stub `claude`, and checks the Claude card and the commands run: the limits request alone when it
# answers, `claude -p /usage` after it when it does not. All numbers are made up; no real CLI or account is used.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tern=$(command -v tern) || { echo "tests/claude-limits.sh: tern not found on PATH" >&2; exit 1; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"

cat > "$T/bin/claude" <<'STUB'
#!/bin/sh
in=$(cat)
echo "$* < $in" >> "$AQ_LOG"
w() { printf '{"utilization":%s,"resets_at":"2030-01-02T03:00:00+00:00"}' "$1"; }
case "$1 $2" in
"-p --input-format")
	sonnet=null
	case "$AQ_MODE" in
	error) echo '{"type":"control_response","response":{"subtype":"error","error":"Unsupported control request subtype"}}'; exit 0 ;;
	nolimits) echo '{"type":"control_response","response":{"subtype":"success","response":{"rate_limits":null}}}'; exit 0 ;;
	crash) exit 1 ;;
	hang) exec sleep 60 ;; # exec: no child left holding stdout, which would delay the timeout
	sonnet) sonnet=$(w 78) ;;
	esac
	echo '{"type":"system","subtype":"init"}'
	rows='{},{},{}'
	[ "$AQ_MODE" != extra ] || rows='{},{},{},{"kind":"weekly_scoped"}'
	printf '{"type":"control_response","response":{"subtype":"success","response":{"rate_limits":{"five_hour":%s,"seven_day":%s,"seven_day_sonnet":%s,"model_scoped":[{"display_name":"Fable","utilization":56,"resets_at":null}],"limits":[%s]}}}}\n' "$(w 12)" "$(w 34)" "$sonnet" "$rows"
	;;
"-p /usage")
	echo 'You are currently using your subscription to power your Claude Code usage'
	echo 'Current session: 12% used · resets Jan 2, 3am (UTC)'
	echo 'Current week (all models): 34% used · resets Jan 2, 3am (UTC)'
	[ "$AQ_MODE" != sonnet ] || echo 'Current week (Sonnet only): 78% used'
	echo 'Current week (Fable): 56% used'
	;;
esac
STUB
chmod +x "$T/bin/claude"

fail=0
for mode in ok error nolimits crash sonnet extra hang; do
	R=$T/$mode
	mkdir -p "$R/pkg" "$R/home" "$R/cfg" "$R/run"
	chmod 700 "$R/run"
	cp -r "$root/host.luau" "$root/window.luau" "$root/lib" "$root/plugin.toml" "$root/styles.css" "$R/pkg/"
	echo '{"enable":["claude"]}' > "$R/pkg/config.json"
	# hang: passes only if the limits request times out before `plugins expect` gives up (20 s).
	printf 'ready\nwait 1500\npalette "Agent quota"\nkey Enter\nwait 3000\n' > "$R/card.txt"
	for text in '12%' '34%' 'Fable 7d' '56%' 'Resets in'; do
		echo "plugins expect \"$text\"" >> "$R/card.txt"
	done
	[ "$mode" != sonnet ] || echo 'plugins expect "Sonnet only 7d"' >> "$R/card.txt"
	: > "$R/claude.log"
	if ! env -i HOME="$R/home" PATH="$T/bin:/usr/bin:/bin" SHELL=/bin/sh LANG=C.UTF-8 TERN_CONFIG_DIR="$R/cfg" \
		XDG_CONFIG_HOME="$R/cfg" XDG_STATE_HOME="$R/cfg" XDG_DATA_HOME="$R/cfg" XDG_RUNTIME_DIR="$R/run" \
		TERN_DAEMON_SOCKET="$R/run/d.sock" AQ_LOG="$R/claude.log" AQ_MODE="$mode" \
		"$tern" plugin test "$R/pkg" "$R/card.txt" --out "$R/out" > "$R/tern.log" 2>&1; then
		echo "FAIL $mode: card"; tail -n 5 "$R/tern.log"; fail=1
	fi
	limits=$(grep -c '^-p --input-format .*"subtype":"get_usage","skip_behaviors":true' "$R/claude.log" || true)
	text=$(grep -c '^-p /usage ' "$R/claude.log" || true)
	want_text=$limits
	[ "$mode" != ok ] || want_text=0
	if [ "$limits" -eq 0 ] || [ "$text" -ne "$want_text" ]; then
		echo "FAIL $mode: $limits limits requests, $text /usage runs"; fail=1
	else
		echo "ok   $mode: $limits limits requests, $text /usage runs"
	fi
done
exit $fail
