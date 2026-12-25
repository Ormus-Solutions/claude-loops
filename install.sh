#!/usr/bin/env bash
# install.sh: copies the kit into the loops folder (LOOPS_DIR, default ~/loops)
# and prints the cron block to add. It never edits the crontab.
# Safe to run again: lib/ and bin/ are replaced, your config files and loop
# folders are left as they are.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="${LOOPS_DIR:-$HOME/loops}"

for dep in jq python3 awk; do
    command -v "$dep" >/dev/null 2>&1 || { echo "install: $dep is missing" >&2; exit 1; }
done
[[ "$(uname -s)" == "Linux" ]] || echo "install: this kit is written for Linux (date -d, /sys power state)" >&2

mkdir -p "$DEST/lib" "$DEST/bin" "$DEST/ledger" "$DEST/logs"
cp "$SRC"/lib/*.sh "$DEST/lib/"
cp "$SRC/bin/loops" "$DEST/bin/loops"
chmod +x "$DEST/bin/loops"
cp "$SRC"/conf/*.example "$DEST/"

for src in "$SRC"/examples/*/; do
    name=$(basename "$src")
    mkdir -p "$DEST/logs/$name"
    if [[ -e "$DEST/$name" ]]; then
        echo "kept      $DEST/$name (already there)"
    else
        cp -r "$src" "$DEST/$name"
        echo "installed $DEST/$name"
    fi
done

cat <<TXT

claude-loops is in $DEST
Control it with: $DEST/bin/loops status

Nothing is scheduled yet. Give each loop its list file (see the .example
beside its run.sh), then add this block with "crontab -e":

LOOPS_DIR=$DEST
*/30 * * * * $DEST/watchdog/run.sh >> $DEST/logs/watchdog/cron.log 2>&1
0 7 * * * $DEST/git-digest/run.sh >> $DEST/logs/git-digest/cron.log 2>&1
15 * * * * $DEST/log-triage/run.sh >> $DEST/logs/log-triage/cron.log 2>&1
TXT
