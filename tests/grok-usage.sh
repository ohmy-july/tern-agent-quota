#!/bin/sh
# usage: tests/grok-usage.sh (needs `tern` on PATH; Unix). Loads a copy of the plugin in a headless Tern with a
# scratch HOME and a stub `grok`, and checks the Grok card, Sources list and command invoked across valid,
# partial, missing-field, error and auth-failure outputs. All numbers are made up; no real CLI or account is used.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tern=$(command -v tern) || { echo "tests/grok-usage.sh: tern not found on PATH" >&2; exit 1; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"

cat > "$T/bin/grok" <<'STUB'
#!/bin/sh
echo "$*" >> "$AQ_LOG"
case "$AQ_MODE" in
ok)
	echo '{"status":"ok","plan":"SuperGrok","period":"weekly","usedPercent":20,"resetsAt":"2030-01-05T00:00:00Z","payAsYouGo":false,"partialFailure":null}'
	;;
missing_optional)
	echo '{"status":"ok","usedPercent":45}'
	;;
missing_used)
	echo '{"status":"ok","plan":"Free","payAsYouGo":true}'
	;;
missing_status)
	echo '{"period":"weekly","usedPercent":20}'
	;;
error_status)
	echo '{"status":"error","error":"internal secret detail"}'
	;;
partial_failure)
	echo '{"status":"ok","period":"weekly","usedPercent":20,"partialFailure":"upstream timeout"}'
	;;
unauth)
	echo '{"status":"unauthenticated"}'
	;;
bad_json)
	echo 'not json at all'
	;;
exit_auth)
	echo 'Error: not logged in' >&2
	exit 1
	;;
esac
STUB
chmod +x "$T/bin/grok"

fail=0
for mode in ok missing_optional missing_used missing_status error_status partial_failure unauth bad_json exit_auth; do
	R=$T/$mode
	mkdir -p "$R/pkg" "$R/home" "$R/cfg" "$R/run"
	chmod 700 "$R/run"
	cp -r "$root/host.luau" "$root/window.luau" "$root/lib" "$root/plugin.toml" "$root/styles.css" "$R/pkg/"
	echo '{"enable":["grok"]}' > "$R/pkg/config.json"
	printf 'ready\nwait 1500\npalette "Agent quota"\nkey Enter\nwait 2000\n' > "$R/card.txt"
	case "$mode" in
	ok)
		for text in 'Grok' '7d' '20% used' 'Resets in' 'Connected'; do
			echo "plugins expect \"$text\"" >> "$R/card.txt"
		done
		;;
	missing_optional)
		for text in 'Grok' 'Quota' '45% used' 'Connected'; do
			echo "plugins expect \"$text\"" >> "$R/card.txt"
		done
		;;
	missing_used)
		echo 'plugins expect "Login required"' >> "$R/card.txt"
		;;
	missing_status)
		echo 'plugins expect "Error: unexpected response shape"' >> "$R/card.txt"
		;;
	error_status)
		echo 'plugins expect "Error: grok usage status: error"' >> "$R/card.txt"
		;;
	partial_failure)
		echo 'plugins expect "Error: grok usage partial failure"' >> "$R/card.txt"
		;;
	unauth | exit_auth)
		echo 'plugins expect "Login expired"' >> "$R/card.txt"
		;;
	bad_json)
		echo 'plugins expect "Error: response is not JSON"' >> "$R/card.txt"
		;;
	esac
	: > "$R/grok.log"
	if ! env -i HOME="$R/home" PATH="$T/bin:/usr/bin:/bin" SHELL=/bin/sh LANG=C.UTF-8 TERN_CONFIG_DIR="$R/cfg" \
		XDG_CONFIG_HOME="$R/cfg" XDG_STATE_HOME="$R/cfg" XDG_DATA_HOME="$R/cfg" XDG_RUNTIME_DIR="$R/run" \
		TERN_DAEMON_SOCKET="$R/run/d.sock" AQ_LOG="$R/grok.log" AQ_MODE="$mode" \
		"$tern" plugin test "$R/pkg" "$R/card.txt" --out "$R/out" > "$R/tern.log" 2>&1; then
		echo "FAIL $mode: card"; tail -n 10 "$R/tern.log"; fail=1
		continue
	fi
	if [ "$mode" = error_status ] && grep -q 'internal secret detail' "$R/tern.log" 2>/dev/null; then
		echo "FAIL $mode: leaked vendor error text"; fail=1
		continue
	fi
	runs=$(grep -c '^usage --json$' "$R/grok.log" || true)
	if [ "$runs" -eq 0 ]; then
		echo "FAIL $mode: expected grok usage --json call, got 0"; fail=1
	else
		echo "ok   $mode: $runs usage --json call(s)"
	fi
done
exit $fail
