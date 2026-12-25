# shellcheck shell=bash
# claude-loops shared library. Sourced by every run.sh; not executable on its own.
#
# Sourcing it turns on "set -euo pipefail" and IFS=$'\n\t' in the loop script.

set -euo pipefail
IFS=$'\n\t'

LOOPS_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The root folder: LOOPS_DIR from the environment, else the folder this
# library is installed in (the installer's default is ~/loops).
LOOPS_DIR="${LOOPS_DIR:-$(dirname "$LOOPS_LIB")}"
LEDGER_DIR="$LOOPS_DIR/ledger"
PAUSE_FILE="$LOOPS_DIR/PAUSED"
# Per-loop floors: "loop usd" lines. A floored loop may run past the daily cap
# while its OWN spend today is under its floor, so a late loop is not starved
# by the loops that ran before it.
FLOORS_FILE="$LOOPS_DIR/floors.conf"
# Optional settings file, sourced as bash: LOOPS_BUDGET_CAP, RUN_CLAUDE_STRICT,
# LOOPS_NOTIFY_CMD, LOOPS_PATH. A value from the environment wins over the
# file for the cap, so one run can be given more room without an edit.
LOOPS_CONF="$LOOPS_DIR/loops.conf"
_loops_env_cap="${LOOPS_BUDGET_CAP:-}"
if [[ -f "$LOOPS_CONF" ]]; then
    # shellcheck disable=SC1090
    source "$LOOPS_CONF"
fi
BUDGET_CAP_USD="${_loops_env_cap:-${LOOPS_BUDGET_CAP:-30}}"
unset _loops_env_cap
RUN_CLAUDE_STRICT="${RUN_CLAUDE_STRICT:-0}"
# Where the AC adapter state is read. Only tests point this elsewhere.
LOOPS_POWER_DIR="${LOOPS_POWER_DIR:-/sys/class/power_supply}"
# Built-in tools run_claude removes from every strict or fenced run: Monitor
# runs shell commands outside the Bash tool; SendMessage, ListAgents,
# PushNotification and RemoteTrigger reach other Claude sessions or devices;
# Workflow, Cron* and ScheduleWakeup start work outside this run; DesignSync
# and Artifact* publish to claude.ai.
LOOP_DENY_TOOLS="Monitor,SendMessage,ListAgents,PushNotification,RemoteTrigger,Workflow,CronCreate,CronDelete,CronList,ScheduleWakeup,DesignSync,Artifact,ArtifactComments,ArtifactData"

# cron starts jobs with a short PATH. Keep what is there, then add the usual
# places; put the folder that holds claude (and node, if claude needs it) in
# LOOPS_PATH when it is somewhere else.
export PATH="${LOOPS_PATH:+$LOOPS_PATH:}$PATH:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2; }

# beat <loop>: touch a heartbeat that proves the loop's script started, whether
# or not it went on to run. guard calls it first; "loops status" reads it.
beat() {
    local loop="$1"
    mkdir -p "$LOOPS_DIR/logs/$loop"
    touch "$LOOPS_DIR/logs/$loop/.heartbeat" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# guard <loop>: returns 1 (skip this run) unless every condition holds:
#   1. no PAUSED file                      (loops pause / loops resume)
#   2. the loop was not stopped by the failure breaker (loops resume <loop>)
#   3. no usage limit wait is open for the loop
#   4. the machine is on AC power, when it has an AC adapter
#   5. today's ledger sum is under the cap, or the loop is under its floor
# Each skip writes one log line with its reason.
# ---------------------------------------------------------------------------
guard() {
    local loop="$1"
    beat "$loop"

    if [[ -f "$PAUSE_FILE" ]]; then
        log "$loop: skipped (loops paused: 'loops resume' or rm $PAUSE_FILE)"
        return 1
    fi

    # Written by run_claude after LOOP_MAX_FAILS failed runs in a row.
    if [[ -f "$LOOPS_DIR/logs/$loop/.paused" ]]; then
        log "$loop: skipped (stopped after repeated failures: 'loops resume $loop')"
        return 1
    fi

    # Written by run_claude when a subscription usage limit is hit: the loop
    # waits for the reset and the failure breaker is not touched.
    local limit_file="$LOOPS_DIR/logs/$loop/.limit_until"
    if [[ -f "$limit_file" ]]; then
        local until_ts now_ts
        until_ts=$(tr -dc '0-9' < "$limit_file" 2>/dev/null || true)
        now_ts=$(date +%s)
        if [[ "$until_ts" =~ ^[0-9]+$ ]] && (( now_ts < until_ts )); then
            local label=""
            [[ -f "$LOOPS_DIR/logs/$loop/.limit" ]] && label=$(cat "$LOOPS_DIR/logs/$loop/.limit" 2>/dev/null || true)
            log "$loop: skipped (usage limit${label:+: $label}; waits until $(date -d "@$until_ts" '+%F %T' 2>/dev/null || echo "$until_ts"))"
            return 1
        fi
        rm -f "$limit_file" "$LOOPS_DIR/logs/$loop/.limit"
    fi

    # The adapter's name differs between machines (AC, ACAD, ADP1...). The
    # first one found decides. A machine with none (a desktop, a server) runs.
    local _ac
    for _ac in "$LOOPS_POWER_DIR"/AC/online \
               "$LOOPS_POWER_DIR"/ACAD/online \
               "$LOOPS_POWER_DIR"/ADP*/online; do
        [[ -f "$_ac" ]] || continue
        if [[ "$(cat "$_ac")" != "1" ]]; then
            log "$loop: skipped (on battery)"
            return 1
        fi
        break
    done

    local spent
    spent=$(budget_spent_today)
    if awk -v s="$spent" -v c="$BUDGET_CAP_USD" 'BEGIN{exit !(s >= c)}'; then
        local floor
        floor=$(loop_floor "$loop")
        if [[ -n "$floor" ]]; then
            local own
            own=$(budget_spent_today_loop "$loop")
            if awk -v o="$own" -v f="$floor" 'BEGIN{exit !(o < f)}'; then
                log "$loop: over the cap (\$$spent/\$$BUDGET_CAP_USD) but under its floor (\$$own/\$$floor): running"
                return 0
            fi
        fi
        log "$loop: skipped (budget cap hit: \$$spent / \$$BUDGET_CAP_USD today)"
        return 1
    fi

    return 0
}

budget_spent_today() {
    local f
    f="$LEDGER_DIR/$(date +%F).tsv"
    [[ -f "$f" ]] || { echo 0; return; }
    awk -F'\t' '{s+=$3} END{printf "%.4f", s+0}' "$f"
}

budget_spent_today_loop() {  # $1 = loop name
    local f
    f="$LEDGER_DIR/$(date +%F).tsv"
    [[ -f "$f" ]] || { echo 0; return; }
    awk -F'\t' -v l="$1" '$2==l{s+=$3} END{printf "%.4f", s+0}' "$f"
}

loop_floor() {  # $1 = loop name; prints its floor in USD, nothing if it has none
    [[ -f "$FLOORS_FILE" ]] || return 0
    awk -v l="$1" '$1==l && $2 ~ /^[0-9.]+$/ {print $2; exit}' "$FLOORS_FILE"
}

# ledger_add <loop> <cost> [source]
#
# Appends "time<TAB>loop<TAB>usd<TAB>source" to ledger/<date>.tsv.
# source is the BILLING source, not the model:
#   notional  claude -p on a logged-in subscription. total_cost_usd is what the
#             work would have cost at API list prices; no invoice follows.
#             This is the default, and what run_claude writes.
#   api       a real key against a real account. This is money.
# A row with no 4th field is read as "notional".
ledger_add() {
    local loop="$1" cost="$2" source="${3:-notional}"
    mkdir -p "$LEDGER_DIR"
    printf '%s\t%s\t%s\t%s\n' "$(date '+%T')" "$loop" "$cost" "$source" \
        >> "$LEDGER_DIR/$(date +%F).tsv"
}

# ---------------------------------------------------------------------------
# run_claude <loop> <prompt> [extra claude args...]
# Runs "claude -p" headless, saves the run's JSON under logs/<loop>/, adds its
# cost to the ledger and prints the result text on stdout.
#
# Per-loop knobs, set as env vars on the call:
#   LOOP_MODEL=..     model alias or id (default: sonnet).
#   LOOP_MAX_TURNS=.. --max-turns (default: 40; empty leaves the flag out).
#   LOOP_TOOLS=..     built-in tools only (--tools), e.g. "Read,Glob,Grep".
#                     Set but empty means no built-in tools. MCP tools
#                     stay unless the run is strict.
#   LOOP_ALLOW=..     newline-separated allow rules. The run leaves bypass for
#                     --permission-mode dontAsk: what is not allowed is denied,
#                     never prompted.
#   LOOP_NO_SEND=1    add lib/no-send-guard.sh as a PreToolUse hook. The run
#                     is refused when that file is missing or not executable.
#   LOOP_MCP="a b"    strict only: the ~/.claude.json MCP servers to load. All
#                     others stay off. A name that is not there stops the run.
#   LOOP_STRICT=0|1   override RUN_CLAUDE_STRICT (loops.conf) for this call.
#   LOOP_MAX_FAILS=.. failed runs in a row that stop the loop (default: 3).
#   LOOP_LIMIT_COOLOFF_S=..  seconds to wait after a usage limit whose reset
#                     time cannot be read from the output (default: 3600).
# Strict adds --strict-mcp-config (no user, plugin or claude.ai MCP servers)
# and --setting-sources "" (no user hooks, plugins or permission defaults).
# Strict or fenced (LOOP_TOOLS, LOOP_ALLOW or LOOP_NO_SEND set),
# --disallowedTools removes LOOP_DENY_TOOLS. With LOOP_NO_SEND, the caller's
# --settings are merged with the hook into ONE --settings JSON, so a caller's
# flag cannot replace the hook.
# Without LOOP_ALLOW the run uses --dangerously-skip-permissions: nobody is
# there to answer a prompt.
# ---------------------------------------------------------------------------
run_claude() {
    local loop="$1" prompt="$2"
    shift 2
    mkdir -p "$LOOPS_DIR/logs/$loop"
    local out_json
    out_json="$LOOPS_DIR/logs/$loop/$(date +%F_%H%M%S).json"
    local err_log="$LOOPS_DIR/logs/$loop/stderr.log"
    local rc=0

    local strict="${LOOP_STRICT:-$RUN_CLAUDE_STRICT}" fenced=0 stop="" guard_json="" mcp_file="" a s
    local -a safe=() pass=() settings=() allow=()
    # ${VAR+x}: LOOP_TOOLS="" is a real setting (no built-in tools).
    if [[ "${LOOP_NO_SEND:-0}" == "1" || -n "${LOOP_TOOLS+x}" || -n "${LOOP_ALLOW:-}" ]]; then
        fenced=1
    fi
    if [[ "${LOOP_NO_SEND:-0}" == "1" ]]; then
        if [[ -x "$LOOPS_LIB/no-send-guard.sh" ]]; then
            guard_json=$(jq -nc --arg g "$LOOPS_LIB/no-send-guard.sh" \
                '{hooks: {PreToolUse: [{matcher: "*", hooks: [{type: "command", command: $g}]}]}}')
        else
            stop="no-send-guard-missing"
        fi
    fi

    # Caller args. Strict owns --strict-mcp-config and --setting-sources, so
    # the caller's copies are dropped (no duplicate flags). With the hook on,
    # caller --settings are pulled out and merged below.
    while (( $# )); do
        a="$1"
        shift
        case "$a" in
            --settings|--settings=*)
                if [[ -z "$guard_json" ]]; then
                    pass+=("$a")
                    if [[ "$a" == --settings && $# -gt 0 ]]; then pass+=("$1"); shift; fi
                elif [[ "$a" == --settings ]]; then
                    settings+=("${1-}")
                    (( $# )) && shift
                else
                    settings+=("${a#--settings=}")
                fi
                ;;
            --strict-mcp-config)
                [[ "$strict" == "1" ]] || pass+=("$a")
                ;;
            --setting-sources|--setting-sources=*)
                if [[ "$strict" != "1" ]]; then
                    pass+=("$a")
                    if [[ "$a" == --setting-sources && $# -gt 0 ]]; then pass+=("$1"); shift; fi
                elif [[ "$a" == --setting-sources ]]; then
                    (( $# )) && shift
                fi
                ;;
            *)
                pass+=("$a")
                ;;
        esac
    done

    if [[ -n "$guard_json" ]]; then
        local merged="$guard_json"
        for s in "${settings[@]}"; do
            if [[ "$s" != \{* && -f "$s" ]]; then s=$(cat "$s"); fi
            # hooks and permission lists are concatenated, everything else is
            # a deep merge; disableAllHooks can never switch the hook off.
            if ! merged=$(jq -nc --argjson a "$merged" --argjson b "$s" '
                ($a * $b)
                | .hooks = ([($a.hooks // {}), ($b.hooks // {})] | map(to_entries[])
                            | group_by(.key) | map({key: .[0].key, value: (map(.value) | add)})
                            | from_entries)
                | .permissions = (($a.permissions // {}) * ($b.permissions // {}))
                | .permissions.allow = ((($a.permissions.allow // []) + ($b.permissions.allow // [])) | unique)
                | .permissions.deny = ((($a.permissions.deny // []) + ($b.permissions.deny // [])) | unique)
                | del(.disableAllHooks)
                | if .permissions.allow == [] then del(.permissions.allow) else . end
                | if .permissions.deny == [] then del(.permissions.deny) else . end
                | if .permissions == {} then del(.permissions) else . end
            ' 2>>"$err_log"); then
                stop="caller-settings-unparseable"
                break
            fi
        done
        guard_json="$merged"
    fi

    if [[ "$strict" == "1" ]]; then
        safe+=(--strict-mcp-config --setting-sources "")
        if [[ -n "${LOOP_MCP:-}" ]]; then
            mcp_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/loop-mcp.XXXXXX")
            # Server tokens live in this file, never on argv.
            if ! jq --arg n "$LOOP_MCP" '
                ($n | split(" ") | map(select(. != ""))) as $want
                | (.mcpServers // {}) as $all
                | ($want - ($all | keys)) as $missing
                | if $missing != [] then error("LOOP_MCP names not in ~/.claude.json: " + ($missing | join(" "))) else . end
                | {mcpServers: ($all | with_entries(select(.key as $k | $want | any(.[]; . == $k))))}
            ' "$HOME/.claude.json" > "$mcp_file" 2>>"$err_log"; then
                stop="loop-mcp-missing"
            fi
            safe+=(--mcp-config "$mcp_file")
        fi
    fi
    if [[ "$strict" == "1" || "$fenced" == "1" ]]; then
        safe+=(--disallowedTools "$LOOP_DENY_TOOLS")
    fi
    if [[ -n "${LOOP_TOOLS+x}" ]]; then
        safe+=(--tools "$LOOP_TOOLS")
    fi
    if [[ -n "${LOOP_ALLOW:-}" ]]; then
        mapfile -t allow < <(grep -v '^[[:space:]]*$' <<<"$LOOP_ALLOW")
        safe+=(--allowedTools "${allow[@]}" --permission-mode dontAsk)
    else
        safe+=(--dangerously-skip-permissions)
    fi
    if [[ -n "$guard_json" ]]; then
        safe+=(--settings "$guard_json")
    fi
    local has_max_turns=0 _arg
    for _arg in "${pass[@]}"; do
        if [[ "$_arg" == "--max-turns" || "$_arg" == --max-turns=* ]]; then
            has_max_turns=1
            break
        fi
    done
    if [[ "$has_max_turns" == "0" && -n "${LOOP_MAX_TURNS-40}" ]]; then
        safe+=(--max-turns "${LOOP_MAX_TURNS-40}")
    fi

    local err_offset=0
    [[ -f "$err_log" ]] && err_offset=$(wc -c < "$err_log" 2>/dev/null || echo 0)

    if [[ -n "$stop" ]]; then
        log "$loop: not running claude ($stop)"
        printf '{"result":"","is_error":true,"total_cost_usd":0,"subtype":"%s"}\n' "$stop" > "$out_json"
        rc=1
    elif command -v claude >/dev/null 2>&1; then
        claude -p "$prompt" \
            --model "${LOOP_MODEL:-sonnet}" \
            --output-format json \
            "${safe[@]}" \
            "${pass[@]}" > "$out_json" 2>>"$err_log" || rc=$?
    else
        log "$loop: claude is not on PATH (set LOOPS_PATH in $LOOPS_CONF)"
        printf '{"result":"","is_error":true,"total_cost_usd":0,"subtype":"claude-not-found"}\n' > "$out_json"
        rc=127
    fi
    if [[ -n "$mcp_file" ]]; then rm -f "$mcp_file"; fi

    local cost result is_err
    cost=$(jq -r '.total_cost_usd // 0' "$out_json" 2>/dev/null || echo 0)
    [[ "$cost" =~ ^[0-9]*\.?[0-9]+([eE][-+]?[0-9]+)?$ ]] || cost=0
    result=$(jq -r '.result // empty' "$out_json" 2>/dev/null || true)
    is_err=$(jq -r 'if .is_error == true then "true" else "false" end' "$out_json" 2>/dev/null || echo true)
    [[ -n "$is_err" ]] || is_err=true
    ledger_add "$loop" "$cost" notional
    log "$loop: claude run done (rc=$rc, cost=\$$cost, is_error=$is_err, log=$out_json)"

    # A hard exit, an error result or no output at all is a failed run.
    # LOOP_MAX_FAILS of them in a row (default 3) stop the loop: guard skips it
    # until 'loops resume <loop>'. A dead login would otherwise fail on every
    # cron tick. A usage limit is not a failure: the loop waits for the reset.
    local streak_file="$LOOPS_DIR/logs/$loop/.fail_streak"
    local limit_file="$LOOPS_DIR/logs/$loop/.limit"
    local limit_until_file="$LOOPS_DIR/logs/$loop/.limit_until"
    if [[ "$rc" -ne 0 || "$is_err" == "true" || -z "$result" ]]; then
        local limit_hit=""
        limit_hit=$(python3 - "$out_json" "$err_log" "$err_offset" "${LOOP_LIMIT_COOLOFF_S:-3600}" <<'PY' 2>/dev/null || true
import datetime, json, re, sys, time
from pathlib import Path

out_p, err_p, off, cooloff = Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
chunks = []
if out_p.is_file():
    raw = out_p.read_text(errors="replace")
    chunks.append(raw)
    try:
        obj = json.loads(raw)
        if isinstance(obj, dict):
            for k in ("result", "error", "message", "subtype", "api_error_status"):
                if obj.get(k):
                    chunks.append(str(obj[k]))
    except ValueError:
        pass
if err_p.is_file():
    with err_p.open("rb") as fh:
        fh.seek(max(0, off))
        chunks.append(fh.read(32768).decode("utf-8", errors="replace"))
text = "\n".join(chunks)
PAT = re.compile(
    r"(?i)(?:you['\u2019]?ve hit your (?:usage )?limit|claude ai usage limit|usage limit reached"
    r"|out of extra usage|quota exceeded|rate_limit_error)"
)
if not PAT.search(text):
    sys.exit(0)
now = int(time.time())
until = now + max(60, cooloff)
label = "usage limit"
m_epoch = re.search(r"(?i)reset(?:s|[_ ]at)?[^0-9]{0,12}(1[789]\d{8})\b", text)
m_iso = re.search(r"(?i)reset(?:s|[_ ]at)?[^0-9]{0,12}(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2})?(?:Z|[+-]\d{2}:?\d{2}))", text)
m_hm = re.search(r"(?i)resets?\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?\b", text)
if m_epoch:
    until = max(now + 60, int(m_epoch.group(1)))
    label = f"resets @{until}"
elif m_iso:
    dt = datetime.datetime.fromisoformat(m_iso.group(1).replace("Z", "+00:00"))
    until = max(now + 60, int(dt.timestamp()))
    label = f"resets {m_iso.group(1)}"
elif m_hm:
    hh = int(m_hm.group(1))
    mm = int(m_hm.group(2) or 0)
    ap = (m_hm.group(3) or "").lower()
    if ap == "pm" and hh < 12:
        hh += 12
    elif ap == "am" and hh == 12:
        hh = 0
    local_now = datetime.datetime.now().astimezone()
    cand = local_now.replace(hour=hh % 24, minute=mm % 60, second=0, microsecond=0)
    if cand.timestamp() <= now:
        cand += datetime.timedelta(days=1)
    until = max(now + 60, int(cand.timestamp()))
    label = m_hm.group(0).strip()
print(f"{until}\t{label}")
PY
)
        if [[ -n "$limit_hit" ]]; then
            local until_ts="${limit_hit%%$'\t'*}"
            local limit_label="${limit_hit#*$'\t'}"
            local was_limited=0
            [[ -f "$limit_file" ]] && was_limited=1
            printf '%s\n' "$until_ts" > "$limit_until_file"
            printf '%s\n' "$limit_label" > "$limit_file"
            log "$loop: LIMIT ($limit_label, until=$until_ts): waiting for the reset, failure count unchanged"
            if [[ "$was_limited" == "0" ]]; then
                loop_alert "$loop" "usage limit hit (${limit_label}); waiting for the reset, the loop is not stopped" || true
            fi
        else
            local why prev max
            why=$(jq -r '.subtype // .api_error_status // "no result"' "$out_json" 2>/dev/null || echo "crash")
            prev=$(cat "$streak_file" 2>/dev/null || true)
            [[ "$prev" =~ ^[0-9]+$ ]] || prev=0
            max="${LOOP_MAX_FAILS:-3}"
            [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=3
            printf '%s\n' "$((prev + 1))" > "$streak_file"
            log "$loop: FAILURE (rc=$rc, is_error=$is_err, why=$why, in a row=$((prev + 1)))"
            if (( prev + 1 >= max )); then
                date '+%F %T' > "$LOOPS_DIR/logs/$loop/.paused"
                log "$loop: STOPPED after $((prev + 1)) failures in a row"
                loop_alert "$loop" "stopped after $((prev + 1)) failures in a row: ${why} (rc=${rc}). Resume: loops resume $loop" || true
            else
                loop_alert "$loop" "run failed: ${why} (rc=${rc})" || true
            fi
        fi
    else
        rm -f "$streak_file" "$limit_file" "$limit_until_file"
    fi

    printf '%s' "$result"
    return "$rc"
}

# ---------------------------------------------------------------------------
# loop_alert <loop> <detail>: the one notify hook. Logs the alert, then runs
# the program named in LOOPS_NOTIFY_CMD (one path or command name, no
# arguments) as:  $LOOPS_NOTIFY_CMD <loop> <detail>
# Its output goes to logs/<loop>/notify.log. Unset: the alert is only logged.
# A failing notify program never fails the loop.
# ---------------------------------------------------------------------------
loop_alert() {
    local loop="$1" detail="$2"
    log "$loop: ALERT $detail"
    [[ -n "${LOOPS_NOTIFY_CMD:-}" ]] || return 0
    mkdir -p "$LOOPS_DIR/logs/$loop"
    if ! "$LOOPS_NOTIFY_CMD" "$loop" "$detail" >>"$LOOPS_DIR/logs/$loop/notify.log" 2>&1; then
        log "$loop: notify command failed ($LOOPS_NOTIFY_CMD)"
    fi
    return 0
}
