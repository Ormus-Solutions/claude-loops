# Contributing

## The gate

```bash
bash scripts/check.sh
```

It must end with `check: OK`. It runs shellcheck (required) on every script
and then `tests/run.sh`. Read the counts, not only the exit status.

## Rules

- A change in behaviour comes with a test in `tests/run.sh` that fails without it.
- Tests never call a model and never touch the real home: each one gets a new `HOME` and `LOOPS_DIR` under a temporary folder, and `claude` is `tests/fake-claude`.
- Nothing in this repo edits a crontab or sends a message. The installer prints; the notify hook runs the user's own program.
- No machine names, addresses, accounts or personal paths in code, tests or docs. Settings come from the environment or `loops.conf`.
- A statement in the README is one you ran. A count in the README equals the count in the files.
- Bash for Linux. New dependencies need a reason.

## Commits

`type(scope): summary` in the imperative, lower case, no trailing period, 72
characters at most. Types: feat, fix, refactor, perf, docs, test, style, chore,
build, ci, revert. The body says why. No emoji and no tool footers.
