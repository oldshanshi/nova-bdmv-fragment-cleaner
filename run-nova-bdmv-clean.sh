#!/usr/bin/env bash
# ---------------------------------------------------------------------
# run-nova-bdmv-clean.sh - Linux / macOS host wrapper
#
# Pushes nova-bdmv-fragment-clean.sh to the device and runs it as root.
#
#   ./run-nova-bdmv-clean.sh                          # auto-detect device
#   ./run-nova-bdmv-clean.sh --serial 192.168.1.50:5555 --dry-run
#   ./run-nova-bdmv-clean.sh --serial emulator-5554 --rescan
#   ./run-nova-bdmv-clean.sh -- --name-regex '^[0-9][0-9][0-9][0-9][0-9][.]m2ts$'
#
# Anything after -- is forwarded to the device-side script verbatim.
# ---------------------------------------------------------------------
set -euo pipefail

SERIAL=""
ADB_SERVER_PORT=""
REMOTE=/data/local/tmp/nova-bdmv-fragment-clean.sh
DEVICE_ARGS=()

usage() {
	sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
	echo "options:"
	echo "  --serial SERIAL            adb serial (default: the only attached device)"
	echo "  --adb-server-port PORT     override ANDROID_ADB_SERVER_PORT"
	echo "  --pkg NAME                 Nova package name"
	echo "  --backup-dir DIR           device-side backup directory"
	echo "  --dry-run                  only scan and report"
	echo "  --rescan                   relaunch Nova afterwards"
	echo "  --size-max BYTES           hide fragments smaller than this (default 200 MB)"
	echo "  --no-triggers              do not install the rescan guard triggers"
	echo "  -- ARGS...                 extra arguments for the device script"
	exit "${1:-0}"
}

while [ $# -gt 0 ]; do
	case "$1" in
	--serial) SERIAL=$2; shift 2 ;;
	--adb-server-port) ADB_SERVER_PORT=$2; shift 2 ;;
	--pkg) DEVICE_ARGS+=("--pkg" "$2"); shift 2 ;;
	--backup-dir) DEVICE_ARGS+=("--backup-dir" "$2"); shift 2 ;;
	--dry-run) DEVICE_ARGS+=("--dry-run"); shift ;;
	--rescan) DEVICE_ARGS+=("--rescan"); shift ;;
	--size-max) DEVICE_ARGS+=("--size-max" "$2"); shift 2 ;;
	--no-triggers) DEVICE_ARGS+=("--no-triggers"); shift ;;
	--help | -h) usage 0 ;;
	--) shift; DEVICE_ARGS+=("$@"); break ;;
	*) echo "unknown option: $1" >&2; usage 2 ;;
	esac
done

command -v adb >/dev/null 2>&1 || { echo "adb not found in PATH" >&2; exit 1; }
[ -n "$ADB_SERVER_PORT" ] && export ANDROID_ADB_SERVER_PORT=$ADB_SERVER_PORT

here=$(cd "$(dirname "$0")" && pwd)
local_script=$here/nova-bdmv-fragment-clean.sh
[ -f "$local_script" ] || { echo "device script not found: $local_script" >&2; exit 1; }

if [ -z "$SERIAL" ]; then
	mapfile -t devices < <(adb devices | awk 'NR > 1 && $2 == "device" { print $1 }')
	[ "${#devices[@]}" -eq 1 ] || {
		echo "expected exactly one attached device, found ${#devices[@]}; use --serial" >&2
		exit 1
	}
	SERIAL=${devices[0]}
fi

case "$SERIAL" in *:*) adb connect "$SERIAL" >/dev/null ;; esac
[ "$(adb -s "$SERIAL" get-state 2>/dev/null)" = "device" ] || {
	echo "device $SERIAL is not ready" >&2
	exit 1
}

echo "== device $SERIAL =="
echo "== push $local_script -> $REMOTE =="
adb -s "$SERIAL" push "$local_script" "$REMOTE" >/dev/null

echo "== run as root =="
exec adb -s "$SERIAL" shell "su -c 'sh $REMOTE ${DEVICE_ARGS[*]-}'"
