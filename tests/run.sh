#!/usr/bin/env bash
# shellcheck disable=SC2016  # the tests compare literal "$" text
# Tests for claude-loops. Plain bash, no model: "claude" is tests/fake-claude.
# Every test runs in its own shell with a new HOME and LOOPS_DIR under a
# temporary folder. Usage: bash tests/run.sh [name-filter]
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/claude-loops-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
FILTER="${1:-}"
PASS=0
FAIL=0

# ---- helpers (run inside a test's shell) -----------------------------------
die() { echo "    $*" >&2; exit 1; }
eq() { [[ "$1" == "$2" ]] || die "expected [$2], got [$1]${3:+ ($3)}"; }
has() { grep -qF -- "$2" "$1" || die "[$2] not in $1: $(head -c 600 "$1")"; }
hasnt() { if grep -qF -- "$2" "$1"; then die "[$2] should not be in $1"; fi; }
exists() { [[ -e "$1" ]] || die "missing: $1"; }
absent() { [[ ! -e "$1" ]] || die "should not exist: $1"; }
today() { date +%F; }
rows() { if [[ -f "$LEDGER_DIR/$(today).tsv" ]]; then wc -l < "$LEDGER_DIR/$(today).tsv" | tr -d ' '; else echo 0; fi; }
# argv_after FLAG: the argument that follows FLAG in the fake claude's argv
argv_after() { awk -v f="$1" 'p { print; exit } $0 == f { p = 1 }' "$FAKE_CLAUDE_ARGV"; }
# spend LOOP USD: one ledger row written by hand
spend() { mkdir -p "$LOOPS_DIR/ledger"; printf '09:00:00\t%s\t%s\tnotional\n' "$1" "$2" >> "$LOOPS_DIR/ledger/$(today).tsv"; }
lib() {
    # shellcheck disable=SC1091
    source "$LOOPS_DIR/lib/common.sh"
}
# skips LOOP TEXT: guard must skip and log TEXT
skips() {
    if guard "$1" 2> "$T/guard.log"; then die "guard let $1 run"; fi
    has "$T/guard.log" "$2"
}
runs() {
    guard "$1" 2> "$T/guard.log" || die "guard skipped $1: $(cat "$T/guard.log")"
}

# ---- setup: a new machine ---------------------------------------------------
setup() {
    T="$ROOT/$1"
    mkdir -p "$T/h" "$T/bin" "$T/power"
    export HOME="$T/h"
    export LOOPS_DIR="$T/h/loops"
    export LOOPS_POWER_DIR="$T/power"
    mkdir -p "$LOOPS_DIR"
    cp -r "$REPO/lib" "$REPO/bin" "$LOOPS_DIR/"
    cp "$REPO/tests/fake-claude" "$T/bin/claude"
    export PATH="$T/bin:/usr/bin:/bin"
    export FAKE_CLAUDE_ARGV="$T/argv"
    unset LOOPS_BUDGET_CAP LOOPS_NOTIFY_CMD LOOPS_PATH RUN_CLAUDE_STRICT \
          LOOP_TOOLS LOOP_ALLOW LOOP_MCP LOOP_NO_SEND LOOP_STRICT LOOP_MODEL \
          LOOP_MAX_TURNS LOOP_MAX_FAILS LOOP_LIMIT_COOLOFF_S \
          FAKE_CLAUDE_JSON FAKE_CLAUDE_RC FAKE_CLAUDE_ERR FAKE_CLAUDE_MCP
    cd "$T" || exit 1
}
# notify_on: a notify program that appends "loop|text" to $T/notified
notify_on() {
    printf '#!/usr/bin/env bash\nprintf "%%s|%%s\\n" "$1" "$2" >> "%s"\n' "$T/notified" > "$T/bin/notify"
    chmod +x "$T/bin/notify"
    export LOOPS_NOTIFY_CMD="$T/bin/notify"
}

# ---- guard ------------------------------------------------------------------
test_guard_runs_on_a_clean_machine() {
    lib; runs demo
    exists "$LOOPS_DIR/logs/demo/.heartbeat"
}
test_guard_skip_paused() {
    lib; date > "$LOOPS_DIR/PAUSED"
    skips demo "skipped (loops paused"
    exists "$LOOPS_DIR/logs/demo/.heartbeat"
}
test_guard_skip_stopped_by_breaker() {
    lib; mkdir -p "$LOOPS_DIR/logs/demo"; date > "$LOOPS_DIR/logs/demo/.paused"
    skips demo "skipped (stopped after repeated failures"
    runs other
}
test_guard_skip_usage_limit_wait() {
    lib; mkdir -p "$LOOPS_DIR/logs/demo"
    echo $(( $(date +%s) + 600 )) > "$LOOPS_DIR/logs/demo/.limit_until"
    echo "resets 3am" > "$LOOPS_DIR/logs/demo/.limit"
    skips demo "skipped (usage limit: resets 3am; waits until"
}
test_guard_usage_limit_wait_ends() {
    lib; mkdir -p "$LOOPS_DIR/logs/demo"
    echo $(( $(date +%s) - 5 )) > "$LOOPS_DIR/logs/demo/.limit_until"
    echo "resets 3am" > "$LOOPS_DIR/logs/demo/.limit"
    runs demo
    absent "$LOOPS_DIR/logs/demo/.limit_until"
    absent "$LOOPS_DIR/logs/demo/.limit"
}
test_guard_skip_on_battery() {
    lib; mkdir -p "$T/power/AC"; echo 0 > "$T/power/AC/online"
    skips demo "skipped (on battery)"
    echo 1 > "$T/power/AC/online"
    runs demo
}
test_guard_skip_on_battery_other_adapter_names() {
    lib; mkdir -p "$T/power/ADP1"; echo 0 > "$T/power/ADP1/online"
    skips demo "skipped (on battery)"
    rm -r "$T/power/ADP1"; mkdir -p "$T/power/ACAD"; echo 0 > "$T/power/ACAD/online"
    skips demo "skipped (on battery)"
}
test_guard_skip_cap_reached() {
    lib; spend a 10; spend b 19.99
    runs demo
    spend c 0.01
    skips demo 'skipped (budget cap hit: $30.0000 / $30 today)'
}
test_guard_cap_from_conf_file() {
    echo 'LOOPS_BUDGET_CAP=2' > "$LOOPS_DIR/loops.conf"
    lib; eq "$BUDGET_CAP_USD" 2
    spend a 1.99; runs demo
    spend a 0.01; skips demo 'budget cap hit: $2.0000 / $2 today'
}
test_guard_cap_env_wins_over_conf() {
    echo 'LOOPS_BUDGET_CAP=50' > "$LOOPS_DIR/loops.conf"
    export LOOPS_BUDGET_CAP=1.5
    lib; eq "$BUDGET_CAP_USD" 1.5
    spend a 1.5
    skips demo 'budget cap hit: $1.5000 / $1.5 today'
}
test_guard_floor_runs_past_the_cap() {
    export LOOPS_BUDGET_CAP=5
    printf '# comment\nlate 2\nbad x\n' > "$LOOPS_DIR/floors.conf"
    lib; spend early 5; spend late 1.99
    runs late
    has "$T/guard.log" 'over the cap ($6.9900/$5) but under its floor ($1.9900/$2): running'
    skips early "budget cap hit"
    skips bad "budget cap hit"
    spend late 0.01
    skips late 'budget cap hit: $7.0000 / $5 today'
}

# ---- ledger and cap arithmetic -----------------------------------------------
test_ledger_add_row_format() {
    lib; ledger_add demo 0.25; ledger_add paid 1.5 api
    f="$LEDGER_DIR/$(today).tsv"
    eq "$(wc -l < "$f" | tr -d ' ')" 2
    grep -qE $'^[0-9]{2}:[0-9]{2}:[0-9]{2}\tdemo\t0\\.25\tnotional$' "$f" || die "row 1: $(head -1 "$f")"
    grep -qE $'^[0-9]{2}:[0-9]{2}:[0-9]{2}\tpaid\t1\\.5\tapi$' "$f" || die "row 2: $(tail -1 "$f")"
}
test_ledger_sums() {
    lib
    eq "$(budget_spent_today)" 0 "no ledger file"
    eq "$(budget_spent_today_loop demo)" 0 "no ledger file"
    ledger_add demo 0.25; ledger_add demo 0.5; ledger_add other 1; ledger_add demo 1e-2
    eq "$(budget_spent_today)" 1.7600
    eq "$(budget_spent_today_loop demo)" 0.7600
    eq "$(budget_spent_today_loop other)" 1.0000
    eq "$(budget_spent_today_loop nobody)" 0.0000
}
test_ledger_other_days_do_not_count() {
    lib; mkdir -p "$LEDGER_DIR"
    printf '09:00:00\tdemo\t99\tnotional\n' > "$LEDGER_DIR/$(date -d yesterday +%F).tsv"
    eq "$(budget_spent_today)" 0
    runs demo
}
test_loop_floor_parsing() {
    lib; eq "$(loop_floor demo)" "" "no floors file"
    printf '# demo 9\ndemo 2.5\ndemo 7\nword abc\n' > "$LOOPS_DIR/floors.conf"
    eq "$(loop_floor demo)" 2.5
    eq "$(loop_floor word)" ""
    eq "$(loop_floor none)" ""
}

# ---- run_claude ---------------------------------------------------------------
test_run_claude_writes_json_and_ledger() {
    lib; out=$(run_claude demo "say hi" 2> "$T/err") || die "rc $?"
    eq "$out" "fake result"
    eq "$(rows)" 1
    eq "$(cut -f2-4 "$LEDGER_DIR/$(today).tsv")" $'demo\t0.25\tnotional'
    json=$(ls "$LOOPS_DIR/logs/demo"/*.json); eq "$(jq -r .total_cost_usd "$json")" 0.25
    eq "$(sed -n 1,2p "$FAKE_CLAUDE_ARGV" | paste -sd' ')" "-p say hi"
    eq "$(argv_after --model)" sonnet
    eq "$(argv_after --output-format)" json
    eq "$(argv_after --max-turns)" 40
    has "$FAKE_CLAUDE_ARGV" "--dangerously-skip-permissions"
    hasnt "$FAKE_CLAUDE_ARGV" "--strict-mcp-config"
    hasnt "$FAKE_CLAUDE_ARGV" "--disallowedTools"
    hasnt "$FAKE_CLAUDE_ARGV" "--tools"
    absent "$LOOPS_DIR/logs/demo/.fail_streak"
}
test_run_claude_model_turns_and_caller_args() {
    lib; LOOP_MODEL=opus run_claude demo "x" --max-turns 7 --append-system-prompt "be brief" > /dev/null 2>&1 || die "rc $?"
    eq "$(argv_after --model)" opus
    eq "$(grep -c -- '^--max-turns$' "$FAKE_CLAUDE_ARGV")" 1
    eq "$(argv_after --max-turns)" 7
    eq "$(argv_after --append-system-prompt)" "be brief"
    LOOP_MAX_TURNS="" run_claude demo "x" > /dev/null 2>&1 || die "rc $?"
    hasnt "$FAKE_CLAUDE_ARGV" "--max-turns"
}
test_run_claude_strict_profile() {
    lib; LOOP_STRICT=1 run_claude demo "x" --strict-mcp-config --setting-sources user > /dev/null 2>&1 || die "rc $?"
    eq "$(grep -c -- '^--strict-mcp-config$' "$FAKE_CLAUDE_ARGV")" 1
    eq "$(grep -c -- '^--setting-sources$' "$FAKE_CLAUDE_ARGV")" 1
    eq "$(argv_after --setting-sources)" ""
    hasnt "$FAKE_CLAUDE_ARGV" "user"
    eq "$(argv_after --disallowedTools)" "$LOOP_DENY_TOOLS"
    hasnt "$FAKE_CLAUDE_ARGV" "--mcp-config"
}
test_run_claude_strict_from_conf_and_override() {
    echo 'RUN_CLAUDE_STRICT=1' > "$LOOPS_DIR/loops.conf"
    lib; run_claude demo "x" > /dev/null 2>&1 || die "rc $?"
    has "$FAKE_CLAUDE_ARGV" "--strict-mcp-config"
    LOOP_STRICT=0 run_claude demo "x" --setting-sources user > /dev/null 2>&1 || die "rc $?"
    hasnt "$FAKE_CLAUDE_ARGV" "--strict-mcp-config"
    eq "$(argv_after --setting-sources)" user
}
test_run_claude_loop_tools() {
    lib; LOOP_TOOLS="Read,Glob" run_claude demo "x" > /dev/null 2>&1 || die "rc $?"
    eq "$(argv_after --tools)" "Read,Glob"
    eq "$(argv_after --disallowedTools)" "$LOOP_DENY_TOOLS"
    hasnt "$FAKE_CLAUDE_ARGV" "--strict-mcp-config"
    LOOP_TOOLS="" run_claude demo "x" > /dev/null 2>&1 || die "rc $?"
    has "$FAKE_CLAUDE_ARGV" "--tools"
    eq "$(argv_after --tools)" ""
}
test_run_claude_loop_allow() {
    lib; LOOP_ALLOW=$'Read(//etc/os-release)\n\nBash(git log:*)' run_claude demo "x" > /dev/null 2>&1 || die "rc $?"
    eq "$(grep -A3 -- '^--allowedTools$' "$FAKE_CLAUDE_ARGV" | paste -sd'|')" \
       "--allowedTools|Read(//etc/os-release)|Bash(git log:*)|--permission-mode"
    eq "$(argv_after --permission-mode)" dontAsk
    hasnt "$FAKE_CLAUDE_ARGV" "--dangerously-skip-permissions"
    has "$FAKE_CLAUDE_ARGV" "--disallowedTools"
}
test_run_claude_loop_mcp() {
    echo '{"mcpServers":{"docs":{"command":"docs-server"},"mail":{"command":"mail-server"}},"other":1}' > "$HOME/.claude.json"
    export FAKE_CLAUDE_MCP="$T/mcp.json"
    lib; LOOP_STRICT=1 LOOP_MCP="docs" run_claude demo "x" > /dev/null 2>&1 || die "rc $?"
    eq "$(jq -c . "$T/mcp.json")" '{"mcpServers":{"docs":{"command":"docs-server"}}}'
    absent "$(argv_after --mcp-config)"
    # not strict: LOOP_MCP does nothing
    LOOP_MCP="docs" run_claude demo "x" > /dev/null 2>&1 || die "rc $?"
    hasnt "$FAKE_CLAUDE_ARGV" "--mcp-config"
}
test_run_claude_loop_mcp_unknown_name_stops_the_run() {
    echo '{"mcpServers":{"docs":{"command":"docs-server"}}}' > "$HOME/.claude.json"
    lib; if LOOP_STRICT=1 LOOP_MCP="docs nope" run_claude demo "x" > /dev/null 2> "$T/err"; then die "ran"; fi
    absent "$FAKE_CLAUDE_ARGV"
    eq "$(jq -r .subtype "$LOOPS_DIR/logs/demo"/*.json)" loop-mcp-missing
    has "$LOOPS_DIR/logs/demo/stderr.log" "LOOP_MCP names not in ~/.claude.json: nope"
    eq "$(cut -f3 "$LEDGER_DIR/$(today).tsv")" 0
}
test_run_claude_no_send_without_the_guard_file_is_refused() {
    lib; absent "$LOOPS_DIR/lib/no-send-guard.sh"
    if LOOP_NO_SEND=1 run_claude demo "x" > /dev/null 2> "$T/err"; then die "ran"; fi
    absent "$FAKE_CLAUDE_ARGV"
    eq "$(jq -r .subtype "$LOOPS_DIR/logs/demo"/*.json)" no-send-guard-missing
}
test_run_claude_no_send_hook_cannot_be_replaced() {
    printf '#!/usr/bin/env bash\nexit 0\n' > "$LOOPS_DIR/lib/no-send-guard.sh"; chmod +x "$LOOPS_DIR/lib/no-send-guard.sh"
    lib; LOOP_NO_SEND=1 run_claude demo "x" \
        --settings '{"disableAllHooks":true,"permissions":{"deny":["Read(**/.env)"]},"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"mine"}]}]}}' \
        > /dev/null 2>&1 || die "rc $?"
    eq "$(grep -c -- '^--settings$' "$FAKE_CLAUDE_ARGV")" 1
    s=$(argv_after --settings)
    eq "$(jq -r '.hooks.PreToolUse[0].hooks[0].command' <<<"$s")" "$LOOPS_DIR/lib/no-send-guard.sh"
    eq "$(jq -r '.hooks.PreToolUse[0].matcher' <<<"$s")" "*"
    eq "$(jq -r '.hooks.PreToolUse[1].hooks[0].command' <<<"$s")" mine
    eq "$(jq -r '.permissions.deny[0]' <<<"$s")" "Read(**/.env)"
    eq "$(jq -r 'has("disableAllHooks")' <<<"$s")" false
    has "$FAKE_CLAUDE_ARGV" "--disallowedTools"
}
test_run_claude_no_send_bad_caller_settings_stop_the_run() {
    printf '#!/usr/bin/env bash\nexit 0\n' > "$LOOPS_DIR/lib/no-send-guard.sh"; chmod +x "$LOOPS_DIR/lib/no-send-guard.sh"
    lib; if LOOP_NO_SEND=1 run_claude demo "x" --settings '{not json' > /dev/null 2>&1; then die "ran"; fi
    absent "$FAKE_CLAUDE_ARGV"
    eq "$(jq -r .subtype "$LOOPS_DIR/logs/demo"/*.json)" caller-settings-unparseable
}
test_run_claude_failure_breaker() {
    notify_on; lib; export FAKE_CLAUDE_RC=1
    for want in 1 2; do
        if run_claude demo "x" > /dev/null 2>&1; then die "rc 0"; fi
        eq "$(cat "$LOOPS_DIR/logs/demo/.fail_streak")" "$want"
        absent "$LOOPS_DIR/logs/demo/.paused"
        runs demo
        sleep 1   # the run's JSON file is named to the second
    done
    if run_claude demo "x" > /dev/null 2>&1; then die "rc 0"; fi
    exists "$LOOPS_DIR/logs/demo/.paused"
    skips demo "stopped after repeated failures"
    eq "$(wc -l < "$T/notified" | tr -d ' ')" 3
    eq "$(sed -n 1p "$T/notified")" "demo|run failed: success (rc=1)"
    eq "$(sed -n 3p "$T/notified")" "demo|stopped after 3 failures in a row: success (rc=1). Resume: loops resume demo"
    eq "$(rows)" 3
    "$LOOPS_DIR/bin/loops" resume demo > /dev/null
    runs demo
    absent "$LOOPS_DIR/logs/demo/.fail_streak"
}
test_run_claude_max_fails_knob_and_reset_on_success() {
    lib
    if FAKE_CLAUDE_RC=1 run_claude demo "x" > /dev/null 2>&1; then die "rc 0"; fi
    eq "$(cat "$LOOPS_DIR/logs/demo/.fail_streak")" 1
    sleep 1
    run_claude demo "x" > /dev/null 2>&1 || die "rc $?"
    absent "$LOOPS_DIR/logs/demo/.fail_streak"
    sleep 1
    if LOOP_MAX_FAILS=1 FAKE_CLAUDE_RC=1 run_claude demo "x" > /dev/null 2>&1; then die "rc 0"; fi
    exists "$LOOPS_DIR/logs/demo/.paused"
}
test_run_claude_error_result_counts_as_failure() {
    lib; export FAKE_CLAUDE_JSON='{"is_error":true,"result":"Not logged in","subtype":"success","total_cost_usd":0}'
    out=$(run_claude demo "x" 2> "$T/err"); eq "$?" 0 "rc follows the claude exit status"
    eq "$out" "Not logged in"
    eq "$(cat "$LOOPS_DIR/logs/demo/.fail_streak")" 1
    has "$T/err" "FAILURE (rc=0, is_error=true"
}
test_run_claude_empty_result_counts_as_failure() {
    lib; export FAKE_CLAUDE_JSON='{"is_error":false,"result":"","total_cost_usd":0.1}'
    run_claude demo "x" > /dev/null 2>&1
    eq "$(cat "$LOOPS_DIR/logs/demo/.fail_streak")" 1
    eq "$(cut -f3 "$LEDGER_DIR/$(today).tsv")" 0.1 "a failed run still costs"
}
test_run_claude_output_that_is_not_json() {
    lib; export FAKE_CLAUDE_JSON='Segmentation fault' FAKE_CLAUDE_RC=139
    if run_claude demo "x" > /dev/null 2>&1; then die "rc 0"; fi
    eq "$(cut -f3 "$LEDGER_DIR/$(today).tsv")" 0
    eq "$(cat "$LOOPS_DIR/logs/demo/.fail_streak")" 1
    FAKE_CLAUDE_JSON='' run_claude other "x" > /dev/null 2>&1
    eq "$(awk -F'\t' '$2 == "other" { print $3 }' "$LEDGER_DIR/$(today).tsv")" 0
}
test_run_claude_usage_limit_waits_and_does_not_count() {
    notify_on; lib
    export FAKE_CLAUDE_JSON='{"is_error":true,"result":"You'"'"'ve hit your usage limit","total_cost_usd":0}' FAKE_CLAUDE_RC=1
    if LOOP_LIMIT_COOLOFF_S=900 run_claude demo "x" > /dev/null 2> "$T/err"; then die "rc 0"; fi
    absent "$LOOPS_DIR/logs/demo/.fail_streak"
    absent "$LOOPS_DIR/logs/demo/.paused"
    until=$(cat "$LOOPS_DIR/logs/demo/.limit_until"); now=$(date +%s)
    (( until > now + 880 && until <= now + 900 )) || die "until=$until now=$now"
    skips demo "skipped (usage limit: usage limit; waits until"
    eq "$(cat "$T/notified")" "demo|usage limit hit (usage limit); waiting for the reset, the loop is not stopped"
    sleep 1
    if run_claude demo "x" > /dev/null 2>&1; then die "rc 0"; fi
    eq "$(wc -l < "$T/notified" | tr -d ' ')" 1 "one alert per wait"
}
test_run_claude_usage_limit_reset_time_from_stderr() {
    lib; reset=$(( $(date +%s) + 7200 ))
    export FAKE_CLAUDE_JSON='' FAKE_CLAUDE_RC=1 FAKE_CLAUDE_ERR="Claude AI usage limit reached|resets at $reset"
    if run_claude demo "x" > /dev/null 2>&1; then die "rc 0"; fi
    eq "$(cat "$LOOPS_DIR/logs/demo/.limit_until")" "$reset"
}
test_run_claude_without_claude_on_path() {
    if PATH="/usr/local/bin:/usr/bin:/bin" command -v claude > /dev/null 2>&1; then
        echo "    (not run: a real claude is in a system folder)"; return 0
    fi
    rm "$T/bin/claude"
    lib; run_claude demo "x" > /dev/null 2> "$T/err"; eq "$?" 127
    eq "$(jq -r .subtype "$LOOPS_DIR/logs/demo"/*.json)" claude-not-found
}

# ---- notify hook ----------------------------------------------------------------
test_loop_alert_runs_the_notify_command() {
    notify_on; lib; loop_alert demo "two words" 2> "$T/err"
    eq "$(cat "$T/notified")" "demo|two words"
    has "$T/err" "demo: ALERT two words"
}
test_loop_alert_without_a_command_only_logs() {
    lib; loop_alert demo "quiet" 2> "$T/err" || die "rc $?"
    has "$T/err" "demo: ALERT quiet"
}
test_loop_alert_failing_command_does_not_fail_the_loop() {
    export LOOPS_NOTIFY_CMD="$T/bin/nothing-here"
    lib; loop_alert demo "x" 2> "$T/err" || die "rc $?"
    has "$T/err" "notify command failed"
}

# ---- the loops command -------------------------------------------------------------
test_cli_pause_resume_status() {
    L="$LOOPS_DIR/bin/loops"
    "$L" status > "$T/out"; has "$T/out" "State: active"; has "$T/out" 'Spend today: $0 / $30'; has "$T/out" "none yet"
    "$L" pause > "$T/out"; has "$T/out" "Loops PAUSED"
    exists "$LOOPS_DIR/PAUSED"
    "$L" > "$T/out"; has "$T/out" "State: PAUSED (since "
    lib; skips demo "loops paused"
    "$L" resume > /dev/null; absent "$LOOPS_DIR/PAUSED"; runs demo
}
test_cli_status_lists_loops_and_states() {
    L="$LOOPS_DIR/bin/loops"; lib
    mkdir -p "$LOOPS_DIR/idle"; echo '#!/bin/sh' > "$LOOPS_DIR/idle/run.sh"
    runs demo; run_claude demo "x" > /dev/null 2>&1; spend paid 2; sed -i '$ s/notional$/api/' "$LEDGER_DIR/$(today).tsv"
    mkdir -p "$LOOPS_DIR/logs/broken" "$LOOPS_DIR/logs/waiting"
    date > "$LOOPS_DIR/logs/broken/.paused"; echo x > "$LOOPS_DIR/logs/waiting/.limit"
    LOOPS_BUDGET_CAP=12 "$L" status > "$T/out" 2> "$T/err"; eq "$(cat "$T/err")" "" "stderr"
    has "$T/out" "Stopped after repeated failures: broken (loops resume <loop>)"
    has "$T/out" "Waiting on a usage limit reset:  waiting"
    has "$T/out" 'Spend today: $2.25 / $12'
    has "$T/out" '  notional (subscription): $0.25'
    has "$T/out" '  api (real money):        $2.00'
    grep -qE "^  demo +tick $(today) [0-9:]{8}  run $(today)_[0-9]{6}$" "$T/out" || die "demo row: $(cat "$T/out")"
    grep -qE "^  idle +tick never +run never$" "$T/out" || die "idle row: $(cat "$T/out")"
}
test_cli_finds_its_folder_without_loops_dir() {
    mv "$LOOPS_DIR" "$T/elsewhere"; ln -s "$T/elsewhere/bin/loops" "$T/bin/loops"
    unset LOOPS_DIR
    loops pause > /dev/null; exists "$T/elsewhere/PAUSED"; absent "$HOME/loops"
    loops status > "$T/out"; has "$T/out" "State: PAUSED"
    # a loop script that names the folder gets the same root from the library
    mkdir "$T/elsewhere/demo"
    printf '#!/usr/bin/env bash\nsource "%s/lib/common.sh"\nguard demo || exit 0\n' "$T/elsewhere" > "$T/elsewhere/demo/run.sh"
    bash "$T/elsewhere/demo/run.sh" 2> "$T/err"; has "$T/err" "rm $T/elsewhere/PAUSED"
}
test_cli_resume_one_loop() {
    L="$LOOPS_DIR/bin/loops"; d="$LOOPS_DIR/logs/demo"; mkdir -p "$d"
    touch "$d/.paused" "$d/.fail_streak" "$d/.limit" "$d/.limit_until"; date > "$LOOPS_DIR/PAUSED"
    "$L" resume demo > "$T/out"; has "$T/out" "Loop demo resumed."
    absent "$d/.paused"; absent "$d/.fail_streak"; absent "$d/.limit"; absent "$d/.limit_until"
    exists "$LOOPS_DIR/PAUSED"
    if "$L" resume ../x 2> /dev/null; then die "took a path"; fi
}
test_cli_ledger() {
    L="$LOOPS_DIR/bin/loops"
    "$L" ledger > "$T/out"; has "$T/out" "No spend recorded today."
    mkdir -p "$LOOPS_DIR/ledger"
    printf '09:00:00\tdemo\t0.25\tnotional\n09:05:00\told\t0.5\n09:10:00\tpaid\t1.5\tapi\n' > "$LOOPS_DIR/ledger/$(today).tsv"
    "$L" ledger > "$T/out" 2> "$T/err"; eq "$(cat "$T/err")" "" "stderr"
    grep -qE '^TIME +LOOP +COST +BILLING$' "$T/out" || die "header: $(head -1 "$T/out")"
    grep -qE '^09:00:00 +demo +0\.25 +notional$' "$T/out" || die "row"
    has "$T/out" '  notional (subscription, no invoice)  $0.75'
    has "$T/out" '  api (real money)                     $1.50'
    has "$T/out" '  TOTAL                                $2.25'
}
test_cli_rank() {
    L="$LOOPS_DIR/bin/loops"; mkdir -p "$LOOPS_DIR/ledger" "$LOOPS_DIR/quiet"; echo '#!/bin/sh' > "$LOOPS_DIR/quiet/run.sh"
    "$L" rank > "$T/out"; has "$T/out" "(0 of 7 dates have a ledger file)"; has "$T/out" 'TOTAL $0.00'
    printf '09:00:00\tsmall\t1\tnotional\n09:05:00\tbig\t2.5\tnotional\n09:06:00\tbig\t0\tnotional\n09:07:00\tbad\tn/a\n' > "$LOOPS_DIR/ledger/$(today).tsv"
    printf '09:00:00\tsmall\t0.5\tnotional\n' > "$LOOPS_DIR/ledger/$(date -d 'today -2 day' +%F).tsv"
    printf '09:00:00\tsmall\t100\tnotional\n' > "$LOOPS_DIR/ledger/$(date -d 'today -9 day' +%F).tsv"
    "$L" rank > "$T/out" 2> "$T/err"; eq "$(cat "$T/err")" "" "stderr"
    has "$T/out" "Loop spend, ledger $(date -d 'today -6 day' +%F) to $(today) (2 of 7 dates have a ledger file)"
    eq "$(sed -n 3p "$T/out" | tr -s ' ')" ' big $2.50 62.5% 2 1'
    eq "$(sed -n 4p "$T/out" | tr -s ' ')" ' small $1.50 37.5% 2 0'
    has "$T/out" 'TOTAL $4.00'
    has "$T/out" "Loops with no ledger rows in this window: quiet"
    "$L" rank 1 > "$T/out"; has "$T/out" 'TOTAL $3.50'
    "$L" rank 10 > "$T/out"; has "$T/out" 'TOTAL $104.00'
    if "$L" rank zero 2> /dev/null; then die "took a word"; fi
    if "$L" nonsense 2> /dev/null; then die "took a word"; fi
}

# ---- install and the example loops ----------------------------------------------------
install_kit() {
    rm -rf "$LOOPS_DIR"
    printf '#!/usr/bin/env bash\ntouch "%s"\n' "$T/crontab-was-called" > "$T/bin/crontab"; chmod +x "$T/bin/crontab"
    bash "$REPO/install.sh" > "$T/install.out" 2>&1 || die "install failed: $(cat "$T/install.out")"
}
test_install_prints_the_cron_block_and_leaves_the_crontab_alone() {
    install_kit
    for f in lib/common.sh bin/loops watchdog/run.sh git-digest/run.sh log-triage/run.sh loops.conf.example floors.conf.example; do
        exists "$LOOPS_DIR/$f"
    done
    has "$T/install.out" "LOOPS_DIR=$LOOPS_DIR"
    has "$T/install.out" "*/30 * * * * $LOOPS_DIR/watchdog/run.sh >> $LOOPS_DIR/logs/watchdog/cron.log 2>&1"
    eq "$(grep -c "^[0-9*/]* [0-9*] \* \* \* $LOOPS_DIR/" "$T/install.out")" 3
    absent "$T/crontab-was-called"
    absent "$LOOPS_DIR/loops.conf"
    # a second run keeps what the user changed
    echo "mine" > "$LOOPS_DIR/watchdog/urls.tsv"
    bash "$REPO/install.sh" > "$T/install2.out" 2>&1 || die "second install failed"
    has "$T/install2.out" "kept      $LOOPS_DIR/watchdog"
    eq "$(cat "$LOOPS_DIR/watchdog/urls.tsv")" mine
    "$LOOPS_DIR/bin/loops" status > "$T/out"; has "$T/out" "State: active"; has "$T/out" "watchdog"
}
test_example_watchdog() {
    install_kit; notify_on; export LEDGER_DIR="$LOOPS_DIR/ledger"
    printf '#!/usr/bin/env bash\nfor a in "$@"; do u="$a"; done\ncase "$u" in *down*) exit 7;; *moved*) printf 301;; *) printf 200;; esac\n' > "$T/bin/curl"; chmod +x "$T/bin/curl"
    "$LOOPS_DIR/watchdog/run.sh" 2> "$T/err" || die "rc $?"; has "$T/err" "watchdog: no $LOOPS_DIR/watchdog/urls.tsv"
    printf '# comment\nhttps://up.example/\t200\n' > "$LOOPS_DIR/watchdog/urls.tsv"
    "$LOOPS_DIR/watchdog/run.sh" 2> "$T/err" || die "rc $?"
    has "$T/err" "watchdog: ok https://up.example/ (200)"; absent "$T/notified"
    printf 'https://moved.example/\t200\nhttps://down.example/\t200\n' >> "$LOOPS_DIR/watchdog/urls.tsv"
    "$LOOPS_DIR/watchdog/run.sh" 2> "$T/err" || die "rc $?"
    eq "$(cat "$T/notified")" $'watchdog|https://moved.example/ -> 301 (expected 200)\nhttps://down.example/ -> 000 (expected 200)'
    eq "$(rows)" 0 "the watchdog calls no model"
    "$LOOPS_DIR/bin/loops" pause > /dev/null; rm "$T/notified"
    "$LOOPS_DIR/watchdog/run.sh" 2> "$T/err" || die "rc $?"; has "$T/err" "skipped (loops paused"; absent "$T/notified"
}
test_example_git_digest() {
    install_kit; export LEDGER_DIR="$LOOPS_DIR/ledger"
    "$LOOPS_DIR/git-digest/run.sh" 2> "$T/err" || die "rc $?"; has "$T/err" "git-digest: no $LOOPS_DIR/git-digest/repos.txt"
    git init -q "$T/repo"; echo one > "$T/repo/a.txt"; git -C "$T/repo" add a.txt
    git -C "$T/repo" -c user.name=Test -c user.email=nobody commit -q -m "add the first file"
    printf '# repos\n%s\n%s\n' "$T/repo" "$T/not-a-repo" > "$LOOPS_DIR/git-digest/repos.txt"
    "$LOOPS_DIR/git-digest/run.sh" 2> "$T/err" || die "rc $?: $(cat "$T/err")"
    eq "$(cat "$LOOPS_DIR/git-digest/reports/$(today).md")" "fake result"
    eq "$(cut -f2-4 "$LEDGER_DIR/$(today).tsv")" $'git-digest\t0.25\tnotional'
    has "$T/err" "git-digest: cannot read $T/not-a-repo"
    has "$FAKE_CLAUDE_ARGV" "add the first file"; has "$FAKE_CLAUDE_ARGV" "=== repo: repo ==="
    eq "$(argv_after --tools)" ""; eq "$(argv_after --max-turns)" 1
    # nothing in the window: no model call
    rm "$FAKE_CLAUDE_ARGV"
    DIGEST_SINCE="2099-01-01" "$LOOPS_DIR/git-digest/run.sh" 2> "$T/err" || die "rc $?"
    has "$T/err" "git-digest: no commits since 2099-01-01"; absent "$FAKE_CLAUDE_ARGV"; eq "$(rows)" 1
    # a failed run leaves no half report
    rm "$LOOPS_DIR/git-digest/reports/$(today).md"; sleep 1
    if FAKE_CLAUDE_RC=1 "$LOOPS_DIR/git-digest/run.sh" 2> /dev/null; then die "rc 0"; fi
    absent "$LOOPS_DIR/git-digest/reports/$(today).md"; absent "$LOOPS_DIR/git-digest/reports/$(today).md.tmp"
}
test_example_log_triage() {
    install_kit; notify_on; export LEDGER_DIR="$LOOPS_DIR/ledger"; R="$LOOPS_DIR/log-triage"
    "$R/run.sh" 2> "$T/err" || die "rc $?"; has "$T/err" "log-triage: no $R/logs.txt"
    printf 'boot ok\n' > "$T/app.log"; printf '%s\n' "$T/app.log" > "$R/logs.txt"
    FAKE_CLAUDE_JSON='{"is_error":false,"result":"OK","total_cost_usd":0.01}' "$R/run.sh" 2> "$T/err" || die "rc $?"
    has "$T/err" "log-triage: nothing to report"; has "$FAKE_CLAUDE_ARGV" "boot ok"; eq "$(rows)" 1
    absent "$R/reports"; absent "$T/notified"
    # no new lines: no model call
    rm "$FAKE_CLAUDE_ARGV"; "$R/run.sh" 2> "$T/err" || die "rc $?"
    has "$T/err" "log-triage: no new lines"; absent "$FAKE_CLAUDE_ARGV"; eq "$(rows)" 1
    # only the new lines go to the model; a finding is reported
    printf 'disk full\n' >> "$T/app.log"; sleep 1
    "$R/run.sh" 2> "$T/err" || die "rc $?"
    has "$FAKE_CLAUDE_ARGV" "disk full"; hasnt "$FAKE_CLAUDE_ARGV" "boot ok"; eq "$(argv_after --tools)" ""
    eq "$(cat "$R"/reports/*.md)" "fake result"
    grep -q "^log-triage|findings in $R/reports/" "$T/notified" || die "notified: $(cat "$T/notified")"
    # a failed run reads the same lines again
    printf 'oom\n' >> "$T/app.log"; sleep 1
    if FAKE_CLAUDE_RC=1 "$R/run.sh" 2> /dev/null; then die "rc 0"; fi
    sleep 1; "$R/run.sh" 2> /dev/null || die "rc $?"; has "$FAKE_CLAUDE_ARGV" "oom"
    # a file that got shorter is read from its start
    printf 'fresh\n' > "$T/app.log"; sleep 1; "$R/run.sh" 2> /dev/null || die "rc $?"; has "$FAKE_CLAUDE_ARGV" "fresh"
}
# The exact flags the two model examples give claude: no built-in tool, and
# strict with an empty LOOP_MCP, so no MCP server of the user's set-up is
# loaded, whatever loops.conf and the environment say.
test_example_model_loops_keep_mcp_servers_out() {
    install_kit; export LEDGER_DIR="$LOOPS_DIR/ledger"
    echo '{"mcpServers":{"mail":{"command":"mail-server"}}}' > "$HOME/.claude.json"
    echo 'RUN_CLAUDE_STRICT=0' > "$LOOPS_DIR/loops.conf"
    export LOOP_STRICT=0 LOOP_MCP=mail
    want="--model|sonnet|--output-format|json|--strict-mcp-config|--setting-sources||--disallowedTools"
    want+="|Monitor,SendMessage,ListAgents,PushNotification,RemoteTrigger,Workflow,CronCreate,CronDelete,CronList,ScheduleWakeup,DesignSync,Artifact,ArtifactComments,ArtifactData"
    want+="|--tools||--dangerously-skip-permissions|--max-turns|1"
    git init -q "$T/repo"; echo one > "$T/repo/a.txt"; git -C "$T/repo" add a.txt
    git -C "$T/repo" -c user.name=Test -c user.email=nobody commit -q -m "add the first file"
    printf '%s\n' "$T/repo" > "$LOOPS_DIR/git-digest/repos.txt"
    printf 'boot ok\n' > "$T/app.log"; printf '%s\n' "$T/app.log" > "$LOOPS_DIR/log-triage/logs.txt"
    for l in git-digest log-triage; do
        rm -f "$FAKE_CLAUDE_ARGV"
        "$LOOPS_DIR/$l/run.sh" 2> "$T/err" || die "$l rc $?: $(cat "$T/err")"
        eq "$(head -n 1 "$FAKE_CLAUDE_ARGV")" "-p" "$l"
        # the prompt is the second argument; the 14 lines after it are all the flags
        eq "$(tail -n 14 "$FAKE_CLAUDE_ARGV" | paste -sd'|')" "$want" "$l"
        eq "$(grep -c -- '^--' "$FAKE_CLAUDE_ARGV")" 8 "$l"
    done
}
test_cap_stops_an_example_loop() {
    install_kit; export LEDGER_DIR="$LOOPS_DIR/ledger"; R="$LOOPS_DIR/log-triage"
    printf 'line\n' > "$T/app.log"; printf '%s\n' "$T/app.log" > "$R/logs.txt"
    "$R/run.sh" 2> /dev/null || die "rc $?"; eq "$(rows)" 1
    printf 'more\n' >> "$T/app.log"
    LOOPS_BUDGET_CAP=0.2 "$R/run.sh" 2> "$T/err" || die "rc $?"
    has "$T/err" 'log-triage: skipped (budget cap hit: $0.2500 / $0.2 today)'; eq "$(rows)" 1
}

# ---- runner ------------------------------------------------------------------
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
    [[ -z "$FILTER" || "$t" == *"$FILTER"* ]] || continue
    if ( setup "$t"; "$t" ) > "$ROOT/$t.out" 2>&1; then
        PASS=$((PASS + 1)); echo "ok   $t"
        grep '(not run' "$ROOT/$t.out" || true
    else
        FAIL=$((FAIL + 1)); echo "FAIL $t"; sed 's/^/    /' "$ROOT/$t.out" | tail -15
    fi
done
echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 && "$PASS" -gt 0 ]]
