#!/usr/bin/env bash
# watchdog: checks that each URL in urls.tsv answers with the expected HTTP
# status. Bash only, no model, no cost. Silent when all is well; one alert
# through the notify hook when something is off.
# shellcheck source=lib/common.sh
source "${LOOPS_DIR:-$HOME/loops}/lib/common.sh"

guard watchdog || exit 0

URLS="$LOOPS_DIR/watchdog/urls.tsv"   # url<TAB>expected status, "#" starts a comment
if [[ ! -f "$URLS" ]]; then
    log "watchdog: no $URLS (copy urls.tsv.example and edit it)"
    exit 0
fi

problems=""
while IFS=$'\t' read -r url expect; do
    [[ -z "$url" || "$url" == \#* ]] && continue
    code=$(curl -sS -o /dev/null -m 20 -w '%{http_code}' "$url" 2>/dev/null || true)
    code=${code:-000}
    if [[ "$code" != "$expect" ]]; then
        problems+="$url -> $code (expected $expect)"$'\n'
        log "watchdog: PROBLEM $url -> $code (expected $expect)"
    else
        log "watchdog: ok $url ($code)"
    fi
done < "$URLS"

if [[ -n "$problems" ]]; then
    loop_alert watchdog "${problems%$'\n'}"
fi
