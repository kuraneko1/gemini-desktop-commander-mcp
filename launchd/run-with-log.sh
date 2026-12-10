#!/bin/sh
# launchd wrapper: rotate the log at (re)start, then exec the service.
#
# Usage: run-with-log.sh <logfile> <command> [args...]
#
# launchd's StandardOutPath grows without bound, so each LaunchAgent starts
# through this script: if <logfile> is larger than 10 MiB it is moved to
# <logfile>.old (replacing the previous one), then <command> is exec'd with
# stdout/stderr appended to <logfile>. exec keeps the PID, so launchd still
# supervises (KeepAlive) and signals the real process.
# Paths and arguments are passed as separate argv entries: no quoting issues.
set -u

MAX_BYTES=10485760

if [ $# -lt 2 ]; then
  echo "Usage: $0 <logfile> <command> [args...]" >&2
  exit 64
fi

log=$1
shift

if [ -f "$log" ]; then
  size=$(wc -c < "$log" 2>/dev/null | tr -d ' ')
  case "$size" in
    ''|*[!0-9]*) size=0 ;;
  esac
  if [ "$size" -gt "$MAX_BYTES" ]; then
    mv -f "$log" "$log.old" 2>/dev/null || :
  fi
fi

exec "$@" >> "$log" 2>&1
