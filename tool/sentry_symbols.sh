#!/usr/bin/env bash
# Sends a release's crash-report symbols to Sentry (project messages-mobile),
# so its crash reports name our functions, files, lines and types. Sentry keeps
# them for every version.
#
# Usage: tool/sentry_symbols.sh <debug-info dir> <obfuscation map> [<.xcarchive>]
#
# The obfuscation map needs sentry-cli (brew install sentry-cli) and
# ~/.sentryclirc. Never stops a release: anything failing is a warning.
set -uo pipefail
cd "$(dirname "$0")/.."

debug_info="${1:-}" map="${2:-}" archive="${3:-}"
warn() { echo "  ⚠ Sentry: $*" >&2; }

python3 tool/sentry_dsyms.py "$debug_info" || warn "Dart symbols didn't arrive; reports from this build stay unreadable."
if [[ -n "$archive" ]]; then
  python3 tool/sentry_dsyms.py "$archive" || warn "dSYMs didn't arrive; native frames stay unreadable."
fi

[[ -f "$map" ]] || { warn "no obfuscation map at $map"; exit 0; }
command -v sentry-cli >/dev/null || { warn "sentry-cli isn't installed (brew install sentry-cli): type names stay obfuscated."; exit 0; }
# Each processor type's symbols carry their own debug ID: the map goes with each.
sent=0
for symbols in "$debug_info"/*.symbols; do
  [[ -f "$symbols" ]] || continue
  if sentry-cli dart-symbol-map upload --org comeriver-ltd --project messages-mobile "$map" "$symbols" >/dev/null 2>&1; then
    sent=$((sent + 1))
  else
    warn "obfuscation map for $(basename "$symbols") didn't arrive"
  fi
done
echo "Obfuscation map sent to Sentry with $sent symbol file(s)"
exit 0
