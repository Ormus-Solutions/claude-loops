# Security

## Report a problem

If the repository's Security tab offers "Report a vulnerability", use it. If
it does not, open an issue that says only that you have a security report and
leave the details out until a maintainer answers.

Fixes go to `main`. There are no releases and no older versions that get a
fix.

## What to know before you run it

These are the design, not bugs. Each one is from the code.

- A run without `LOOP_ALLOW` gets `--dangerously-skip-permissions`
  (`run_claude` in `lib/common.sh`). The model can then do what your user can
  do. See Limits in the README.
- `loops.conf` is sourced as bash by the library. Whoever can write that file
  runs code as the user that owns the crontab. The same holds for each
  `run.sh`.
- `LOOPS_NOTIFY_CMD` is run as a program with the loop name and the alert
  text as its two arguments. The text can hold the failure reason read from
  the run's JSON, or what a loop passes to `loop_alert`.
- With `LOOP_MCP`, the named server entries of `~/.claude.json` are written
  to a temporary file under `$TMPDIR` (or `/tmp`), created with umask 077 and
  removed after the run. Those entries can hold tokens.
- Each run's JSON and `stderr.log` stay under `logs/<loop>/`. Nothing prunes
  them. They hold what the model answered and what the CLI printed.
- The library and the `loops` command make no network call of their own. The
  Claude Code CLI does, and the `watchdog` example calls curl on the URLs you
  list.
- `git-digest` and `log-triage` send text written by others (commit messages,
  log lines) to the model. They run it with no built-in tools
  (`LOOP_TOOLS=""`) and strict with an empty `LOOP_MCP`, so the argument list
  holds `--strict-mcp-config` and `--setting-sources ""` and no MCP server or
  settings file from your set-up is loaded. `claude --help` says
  `--strict-mcp-config` keeps "built-in MCP servers", and `--setting-sources`
  does not cover settings managed by an administrator. Where an administrator
  has set a managed MCP file (`managed-mcp.json`), Claude Code 2.1.358 refuses
  a run that passes `--strict-mcp-config`, so both loops fail there and the
  breaker stops them after 3 failed runs in a row. `LOOP_TOOLS` alone
  leaves the MCP tools of your set-up in. A loop of yours that reads such text
  and has tools can be steered by it.
