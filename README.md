<h1 align="center">claude-loops</h1>

<p align="center">
  <em>Run Claude Code on cron with a daily spend cap, a pause switch and a failure breaker. Bash, one folder, no daemon.</em>
</p>

---

## The problem

`claude -p` in a crontab works on the first day. Then one of these happens:

- A loop gets stuck in a retry and spends all night.
- The login expires and every tick fails, every 15 minutes, until you look.
- You hit the subscription's usage limit and the loops keep hammering it.
- You lend the laptop to someone and the loops keep running.
- You cannot say what yesterday cost, or which loop cost it.

claude-loops is a small bash library that every loop script sources. It puts a
gate in front of each run and a ledger behind it. It is for a person who runs
Claude Code headless (`claude -p`) from cron on a Linux machine of their own.

Read this before the first real run: by default a run skips every permission
check. See [Limits](#limits).

## Install

Linux only. Needs bash, jq, python3, awk, GNU date, `column`, and the Claude
Code CLI logged in for the user that owns the crontab. The `watchdog` example
also needs curl, and `git-digest` needs git.

```bash
git clone https://github.com/Ormus-Solutions/claude-loops && bash claude-loops/install.sh
```

It copies the kit to `~/loops` (or `$LOOPS_DIR`) and prints the cron block to
add. Without `LOOPS_DIR` in the environment, the library and the `loops`
command use the folder they are installed in. It does not edit the crontab; you paste the block with `crontab -e`.
Running it again replaces `lib/` and `bin/` and leaves your config files and
loop folders as they are.

## Try it without spending anything

`tests/fake-claude` stands in for the CLI: it calls no model and prints one
fixed result with a cost of 0.25. Use a new shell: the lines below put the
fake `claude` first on its `PATH`. From the clone:

```bash
export LOOPS_DIR=/tmp/loops-demo
bash install.sh
mkdir -p /tmp/loops-demo/fakebin && cp tests/fake-claude /tmp/loops-demo/fakebin/claude
export PATH="/tmp/loops-demo/fakebin:$PATH"
echo "ERROR disk /data is 97% full" > /tmp/loops-demo/app.log
echo /tmp/loops-demo/app.log > $LOOPS_DIR/log-triage/logs.txt
```

One run, then the ledger:

```
$ $LOOPS_DIR/log-triage/run.sh
[2026-12-25 03:08:51] log-triage: claude run done (rc=0, cost=$0.25, is_error=false, log=/tmp/loops-demo/logs/log-triage/2026-12-25_030851.json)
[2026-12-25 03:08:51] log-triage: ALERT findings in /tmp/loops-demo/log-triage/reports/2026-12-25_030851.md
$ $LOOPS_DIR/bin/loops ledger
TIME      LOOP        COST  BILLING
03:08:51  log-triage  0.25  notional

  notional (subscription, no invoice)  $0.25
  api (real money)                     $0.00
  TOTAL                                $0.25
```

A cap below what was spent, then the pause switch:

```
$ echo "ERROR again" >> /tmp/loops-demo/app.log
$ LOOPS_BUDGET_CAP=0.10 $LOOPS_DIR/log-triage/run.sh
[2026-12-25 03:08:51] log-triage: skipped (budget cap hit: $0.2500 / $0.10 today)
$ $LOOPS_DIR/bin/loops pause
Loops PAUSED. Resume with: loops resume
$ $LOOPS_DIR/log-triage/run.sh
[2026-12-25 03:08:51] log-triage: skipped (loops paused: 'loops resume' or rm /tmp/loops-demo/PAUSED)
$ $LOOPS_DIR/bin/loops status
State: PAUSED (since 2026-12-25 03:08:51)
Stopped after repeated failures: none
Waiting on a usage limit reset:  none
Spend today: $0.25 / $30
  notional (subscription): $0.25
  api (real money):        $0.00

Loops (last tick, last claude run):
  git-digest             tick never                run never
  log-triage             tick 2026-12-25 03:08:51  run 2026-12-25_030851
  watchdog               tick never                run never
```

## What you get

| Part | What it does |
|---|---|
| `guard <loop>` | Skips the run when loops are paused, when the loop was stopped by the breaker, while a usage limit wait is open, on battery, or when today's spend reached the cap |
| `run_claude <loop> <prompt>` | Runs `claude -p`, saves the run's JSON, writes its cost to the ledger, prints the result text |
| Ledger | One TSV per day: `time, loop, usd, billing source` |
| Daily cap | USD over all loops, default 30, `LOOPS_BUDGET_CAP` in the environment or in `loops.conf` |
| Floors | A loop named in `floors.conf` still runs past the cap while its own spend is under its floor |
| Failure breaker | 3 failed runs in a row stop that loop until `loops resume <loop>` |
| Usage limit wait | A usage limit is not a failure: the loop waits for the reset time read from the output |
| Strict profile | One switch starts every run without your MCP servers, hooks, plugins and settings |
| Per-loop fences | `LOOP_TOOLS`, `LOOP_ALLOW`, `LOOP_MCP`, `LOOP_NO_SEND` |
| Notify hook | One program of yours, run with the loop name and the text |
| `loops` | `status`, `pause`, `resume`, `ledger`, `rank` |
| 3 example loops | `watchdog` (no model), `git-digest`, `log-triage` |

## Write a loop

A loop is a folder with a `run.sh` and a cron line that calls it.

```bash
#!/usr/bin/env bash
source "${LOOPS_DIR:-$HOME/loops}/lib/common.sh"

guard my-loop || exit 0

LOOP_TOOLS="Read,Glob,Grep" run_claude my-loop "List the TODO comments under $HOME/src." \
    > "$LOOPS_DIR/my-loop/last.md"
```

`guard` goes first. Do the cheap work in bash before `run_claude` and exit
early when there is nothing to do: `git-digest` calls no model on a day with no
commits, `log-triage` calls none when the logs did not grow.

Sourcing the library turns on `set -euo pipefail` and `IFS=$'\n\t'` in your
script.

## How it works

```
~/loops/
  lib/common.sh        the library
  bin/loops            the control command
  loops.conf           settings (optional, from loops.conf.example)
  floors.conf          per-loop floors (optional, from floors.conf.example)
  PAUSED               exists while loops are paused
  ledger/2026-12-25.tsv
  logs/<loop>/         one JSON per run, stderr.log, cron.log, state files
  <loop>/run.sh        one folder per loop
```

**guard** checks, in this order, and logs the reason for a skip:

1. `PAUSED` exists.
2. `logs/<loop>/.paused` exists (the breaker stopped this loop).
3. `logs/<loop>/.limit_until` holds a time that has not come yet.
4. An AC adapter named `AC`, `ACAD` or `ADP*` under `/sys/class/power_supply` says it is offline. A machine with no such adapter runs.
5. The sum of today's ledger is at or over the cap, unless the loop has a floor in `floors.conf` and its own sum today is under it.

**run_claude** builds the argument list, runs `claude -p ... --output-format json`,
keeps the JSON in `logs/<loop>/<date>_<time>.json` and appends one ledger row
with `total_cost_usd`. Then it judges the run:

- A non-zero exit, `"is_error": true` or an empty result is a failure. The count is kept in `logs/<loop>/.fail_streak`; at `LOOP_MAX_FAILS` (default 3) the loop is stopped and the notify hook says so. A good run sets the count back to zero.
- If the output matches a usage limit message, the run is not counted. The reset time is read from the text when it is there (an epoch, an ISO time or "resets 3am"); otherwise the loop waits `LOOP_LIMIT_COOLOFF_S` seconds (default 3600). The notify hook fires once per wait.

**The ledger's fourth column** is the billing source. `run_claude` writes
`notional`: on a subscription, `total_cost_usd` is what the work would have
cost at API prices, and no invoice follows. A script of yours that spends real
money on a key can write its own row with `ledger_add <loop> <usd> api`, and
`loops ledger` shows the two sums apart. The cap counts both.

### Knobs

Set these as environment variables on the `run_claude` call.

| Variable | Effect |
|---|---|
| `LOOP_MODEL` | `--model`. Default `sonnet` |
| `LOOP_MAX_TURNS` | `--max-turns`. Default 40; empty leaves the flag out; a `--max-turns` among your own arguments wins |
| `LOOP_TOOLS` | `--tools`: the built-in tools the run may use, for example `Read,Glob,Grep`. Set but empty means no built-in tools. It does not touch MCP tools: those stay unless the run is strict |
| `LOOP_ALLOW` | Newline-separated allow rules. The run uses `--permission-mode dontAsk` instead of bypass, so what is not allowed is denied |
| `LOOP_MCP` | Strict only: names of the MCP servers in `~/.claude.json` to load, separated by spaces. A name that is not there stops the run |
| `LOOP_NO_SEND` | `1` adds `lib/no-send-guard.sh` as a `PreToolUse` hook and merges your own `--settings` into it, so they cannot replace it. This repo ships no such file; the run is refused until you put an executable hook there |
| `LOOP_STRICT` | `0` or `1` for this call, over `RUN_CLAUDE_STRICT` |
| `LOOP_MAX_FAILS` | Failed runs in a row that stop the loop. Default 3 |
| `LOOP_LIMIT_COOLOFF_S` | Seconds to wait after a usage limit with no readable reset time. Default 3600 |

`loops.conf` holds the machine's settings: `LOOPS_BUDGET_CAP`,
`RUN_CLAUDE_STRICT`, `LOOPS_NOTIFY_CMD` and `LOOPS_PATH` (folders to put first
on `PATH` when cron cannot find `claude`).

**Strict** (`RUN_CLAUDE_STRICT=1`) adds `--strict-mcp-config` and
`--setting-sources ""`. Strict, or any of `LOOP_TOOLS`, `LOOP_ALLOW` and
`LOOP_NO_SEND`, also removes these tools with `--disallowedTools`: Monitor,
SendMessage, ListAgents, PushNotification, RemoteTrigger, Workflow,
CronCreate, CronDelete, CronList, ScheduleWakeup, DesignSync, Artifact,
ArtifactComments, ArtifactData.

**Notify hook.** Set `LOOPS_NOTIFY_CMD` to one program (a path or a command
name, no arguments). It is run as `<program> <loop> <text>` when a run fails,
when a loop is stopped, when a usage limit wait starts, and when a loop calls
`loop_alert <loop> <text>`. Its output goes to `logs/<loop>/notify.log`. If it
fails, the loop goes on.

### The example loops

| Loop | Model | What it does |
|---|---|---|
| `watchdog` | none | Fetches each URL in `urls.tsv` with curl and alerts when the HTTP status is not the expected one |
| `git-digest` | yes, strict, no built-in tools | Reads `git log` of the repos in `repos.txt` for the last 24 hours and writes a digest to `reports/<date>.md` |
| `log-triage` | yes, strict, no built-in tools | Sends the lines appended to the files in `logs.txt` since the last run; an answer other than `OK` becomes a report and an alert |

Both model loops pass their input as text, because commit messages and log
lines are written by others. Each call sets `LOOP_TOOLS=""`, `LOOP_STRICT=1`
and an empty `LOOP_MCP`, whatever `loops.conf` and the environment say. Its
argument list then holds `--tools ""`, `--strict-mcp-config` and
`--setting-sources ""`, and no `--mcp-config`: no built-in tool, and no MCP
server or settings file from your set-up. A test asserts that list.
`claude --help` (2.1.358) names what these flags leave in: "built-in MCP
servers" under `--strict-mcp-config`, and `--setting-sources` covers the user,
project and local settings only, not settings managed by an administrator.
The run still passes `--dangerously-skip-permissions`.

## Limits

- **By default a run skips every permission check.** Without `LOOP_ALLOW`, `run_claude` passes `--dangerously-skip-permissions`, because nobody is there to answer a prompt. The model can then do what your user can do. `LOOP_TOOLS` and the strict profile take tools and settings away, but they do not turn the checks back on: a run with them and without `LOOP_ALLOW` still has the flag. Only `LOOP_ALLOW` replaces it with `--permission-mode dontAsk`.
- **Linux only.** It uses GNU `date -d`, `/sys/class/power_supply` and `column`.
- **Tested with a fake `claude`, on bash 5.3.** No test in this repo calls a model. The argument lists that the strict profile and the fences produce were also given to Claude Code 2.1.358 without a login: its parser took them. What those flags do inside a logged-in run is Claude Code's behaviour, not something this repo tests.
- **A managed MCP file stops every strict run.** Where an administrator has set a managed MCP file (`managed-mcp.json`), Claude Code 2.1.358 refuses a run that passes `--strict-mcp-config` ("You cannot use --strict-mcp-config when an enterprise MCP config is present"), so `git-digest`, `log-triage` and any loop of yours with the strict profile fail there, and the breaker stops each one after 3 failed runs in a row.
- **The cap is checked before a run, not during it.** A run that starts under the cap can end over it. `LOOP_MAX_TURNS` is the only limit on one run.
- **No hook for `LOOP_NO_SEND` is shipped.** The knob and the settings merge are tested with a stand-in hook.
- **On a subscription the ledger is notional.** It measures use, not an invoice. `run_claude` writes `notional` on every row, also when Claude Code is billed on an API key; the amount still counts toward the cap.
- **Only `run_claude` writes the ledger.** Spend outside it is counted only if your script calls `ledger_add`.
- **No locks.** Two loops that start in the same minute both pass the cap check, and nothing stops two runs of the same loop from overlapping. A run's JSON file is named to the second.
- **The usage limit is found by matching text.** If Claude Code words it differently, the run counts as a failure and the breaker stops the loop after 3.
- **The battery check knows three adapter names** (`AC`, `ACAD`, `ADP*`). With another name the machine is treated as having no adapter, and loops run on battery.
- **Days are local time**, and nothing prunes `logs/` or `ledger/`.

## Tests

```bash
bash scripts/check.sh
```

It runs shellcheck on 9 files and 49 tests: each skip reason of `guard`, the
ledger rows and sums, the cap and floor arithmetic at their boundaries, the
argument list for every knob, the breaker, the usage limit wait, the notify
hook, the `loops` command, the installer and the three example loops.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). To report a security problem, see
[SECURITY.md](SECURITY.md).

## License

MIT. See [LICENSE](LICENSE).
