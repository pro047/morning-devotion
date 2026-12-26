#!/bin/bash
# Checks that the app can reach and open every devotion post, using the app's own Swift code.
#   scripts/audit-posts/run.sh                    posts since 2020/08/20
#   scripts/audit-posts/run.sh --from 2026/12/24  only newer posts (faster)
# Pages are kept in ~/Library/Caches/morning-devotion-audit, so later runs only download new posts.
# Exit code: 0 = nothing new, 1 = new problems found, 2 = the check itself could not run.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="${APP_SOURCES:-$HERE/../../MorningDevotion/Devotion}"
CACHE="${AUDIT_CACHE:-$HOME/Library/Caches/morning-devotion-audit}"
FROM="2020/08/20"
while [ $# -gt 0 ]; do
  case "$1" in
    --from) [ $# -ge 2 ] || { echo "--from 뒤에 날짜가 필요합니다 (예: 2026/12/24)" >&2; exit 2; }; FROM="$2"; shift 2 ;;
    *) echo "사용법: $0 [--from yyyy/MM/dd]" >&2; exit 2 ;;
  esac
done
BIN="$(mktemp -d)"
trap 'rm -rf "$BIN"' EXIT
echo "앱 코드를 빌드하는 중…"
swiftc -O -swift-version 5 -suppress-warnings -o "$BIN/audit" "$HERE/main.swift" "$APP"/*.swift || exit 2
"$BIN/audit" "$CACHE" "$FROM"
