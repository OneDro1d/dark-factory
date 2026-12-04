#!/usr/bin/env bash
# test-df-supervisor-frontier.sh — the supervisor computes the frontier, names a deadlock, and
# stops a mission that is making no progress; and changes NOTHING for a mission without a local
# tickets file.
#
# HOW. The REAL df-supervisor.sh, df-frontier.py and df-render-prompt.py run against a scratch
# kit; only df-preflight.py (which probes the estate) and `claude` are stubbed. The stub records
# the prompt it was born with, and either does nothing (an idle iteration: exit 0, state left at
# CONTINUE, no ticket touched) or appends to the tickets file (a working one). Nothing here
# launches a model.
#
# ⚠️ EACH GUARD ASSERTION HAS ITS CONTROL: "stopped after 2" is paired with "a working mission
# was NOT stopped", and "frontier in the prompt" with "no frontier when there is no tickets file".
#
# Usage: bash boot-kit/scripts/tests/test-df-supervisor-frontier.sh
# Exit:  0 = every case behaves   1 = at least one does not   2 = harness could not run
set -uo pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$(cd "$SELF/.." && pwd)"
for f in df-supervisor.sh df-frontier.py df-render-prompt.py; do
  [ -f "$SCRIPTS/$f" ] || { echo "missing $SCRIPTS/$f"; exit 2; }
done
command -v python3 >/dev/null || { echo "python3 required"; exit 2; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s -- %s\n' "$1" "$2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
has() { if grep -Fq -- "$2" "$3"; then ok "$1"; else bad "$1" "'$2' not in $(basename "$3")"; fi; }
lacks() { if grep -Fq -- "$2" "$3"; then bad "$1" "'$2' unexpectedly in $(basename "$3")"; else ok "$1"; fi; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/supfront.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
WORK="$(cd "$WORK" && pwd -P)"

BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/claude" <<'STUB'
#!/usr/bin/env bash
# $2 is the prompt (the supervisor calls: claude -p "<prompt>" ...)
n=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$COUNT_FILE"
printf '%s' "$2" > "$PROMPT_DIR/prompt-$n.txt"
case "$STUB_MODE" in
  work)  printf 'Evidence line %s\n' "$n" >> "$TICKETS_FILE" ;;
  map)   printf 'frontier note %s\n' "$n" >> "$(dirname "$TICKETS_FILE")/MAP.md" ;;
  crash) exit 1 ;;
esac
printf '{"subtype":"success","is_error":false}\n'
exit 0
STUB
chmod +x "$BIN/claude"
export PATH="$BIN:$PATH"

ticket() {
  printf '## %s — invented ticket %s\n\n**Status:** %s · **Role:** dev · **Effort:** %s · **Blocked By:** %s\n**Claimed By:**\n\n---\n\n' \
    "$1" "$1" "$2" "$3" "$4"
}

mk_kit() { # $1 kit, $2 tickets: "chain" | "cycle" | "none"
  local kit="$1" m="$1/.df/missions/M-TEST"
  mkdir -p "$kit/boot-kit/scripts" "$m" "$kit/prompts"
  for f in df-supervisor.sh df-frontier.py df-render-prompt.py; do cp "$SCRIPTS/$f" "$kit/boot-kit/scripts/"; done
  printf '#!/usr/bin/env python3\nimport sys\nsys.exit(0)\n' > "$kit/boot-kit/scripts/df-preflight.py"
  printf 'NOTES\n' > "$kit/NOTES.md"
  case "$2" in
    chain) { ticket W1 Ready L —; ticket X1 Ready S —; ticket Y1 Ready XL X1; } > "$m/TICKETS.md" ;;
    cycle) { ticket A1 Ready S B1; ticket B1 Ready S A1; } > "$m/TICKETS.md" ;;
  esac
}

run_sup() { # $1 kit, $2 mode, $3 max-iter, [extra supervisor args]
  local kit="$1" mode="$2" max="$3"; shift 3
  STUB_MODE="$mode" COUNT_FILE="$kit/count" PROMPT_DIR="$kit/prompts" \
  TICKETS_FILE="$kit/.df/missions/M-TEST/TICKETS.md" NOTEPAD="$kit" \
    bash "$kit/boot-kit/scripts/df-supervisor.sh" --mission "$kit/.df/missions/M-TEST" \
         --max-iter "$max" "$@" >"$kit/out.txt" 2>&1
}
iters() { cat "$1/count" 2>/dev/null || echo 0; }
state() { cat "$1/.df/missions/M-TEST/state" 2>/dev/null; }

echo "=== 1: an idle mission is stopped after 2 no-progress iterations, not 10 ==="
K="$WORK/k1"; mk_kit "$K" chain; run_sup "$K" idle 10
eq  "1a exactly 2 iterations ran" "$(iters "$K")" "2"
eq  "1b state BLOCKED" "$(state "$K")" "BLOCKED"
has "1c the log says why" "no ticket and no MAP.md change in 2 consecutive iterations" "$K/.df/missions/M-TEST/supervisor.log"
has "1d the prompt carried the computed frontier" "Computed frontier" "$K/prompts/prompt-1.txt"
# X1 (S, with an XL behind it: 2+16) outranks W1 (L alone: 8), though W1 is listed first.
FIRST="$(sed -n '/<frontier>/,/<\/frontier>/p' "$K/prompts/prompt-1.txt" | grep -m1 'critical_path' | awk '{print $1}')"
eq  "1e critical-path order reached the prompt: X1 first" "$FIRST" "X1"

echo "=== 2: CONTROL — a working mission is never stopped by the guard ==="
K="$WORK/k2"; mk_kit "$K" chain; run_sup "$K" work 4
eq    "2a all 4 iterations ran" "$(iters "$K")" "4"
has   "2b it ended on the MAX_ITER backstop" "MAX_ITER=4 reached" "$K/.df/missions/M-TEST/supervisor.log"
lacks "2c the guard did not fire" "without progress" "$K/.df/missions/M-TEST/supervisor.log"

echo "=== 3: a blocking cycle is named in the log and in the prompt ==="
K="$WORK/k3"; mk_kit "$K" cycle; run_sup "$K" idle 10
has "3a log names the deadlock" "DEADLOCK cycle: A1 -> B1 -> A1" "$K/.df/missions/M-TEST/supervisor.log"
has "3b prompt names the deadlock" "DEADLOCK cycle: A1 -> B1 -> A1" "$K/prompts/prompt-1.txt"
eq  "3c a map nobody fixes stops after 2, not 10" "$(iters "$K")" "2"

echo "=== 4: REGRESSION — no tickets file means the old behaviour, exactly ==="
K="$WORK/k4"; mk_kit "$K" none; run_sup "$K" idle 3
eq    "4a all 3 iterations ran (no guard without a tickets file)" "$(iters "$K")" "3"
lacks "4b no frontier section in the prompt" "Computed frontier" "$K/prompts/prompt-1.txt"
lacks "4c no frontier line in the log" "frontier:" "$K/.df/missions/M-TEST/supervisor.log"

echo "=== 5: DF_NO_PROGRESS_LIMIT=0 disables the guard ==="
K="$WORK/k5"; mk_kit "$K" chain; DF_NO_PROGRESS_LIMIT=0 run_sup "$K" idle 3
eq "5a all 3 iterations ran" "$(iters "$K")" "3"

echo "=== 6: watch mode is never judged as stalled ==="
K="$WORK/k6"; mk_kit "$K" chain; run_sup "$K" idle 3 --interval 1
eq    "6a all 3 iterations ran" "$(iters "$K")" "3"
lacks "6b the guard did not fire" "without progress" "$K/.df/missions/M-TEST/supervisor.log"

echo "=== 7: REGRESSION — the two-strikes crash rule still decides crashes ==="
K="$WORK/k7"; mk_kit "$K" chain; run_sup "$K" crash 10
eq  "7a stopped after 2 crashes" "$(iters "$K")" "2"
has "7b by the two-strikes rule, not the guard" "two consecutive non-zero iterations" "$K/.df/missions/M-TEST/supervisor.log"

echo "=== 8: an unparseable tickets file warns and falls back, never blocks ==="
K="$WORK/k8"; mk_kit "$K" none; printf '# just prose\n' > "$K/.df/missions/M-TEST/TICKETS.md"; run_sup "$K" idle 2
eq    "8a both iterations ran" "$(iters "$K")" "2"
has   "8b the fallback is logged" "derives it itself" "$K/.df/missions/M-TEST/supervisor.log"
lacks "8c no frontier in the prompt" "Computed frontier" "$K/prompts/prompt-1.txt"

echo "=== 9: a non-numeric DF_NO_PROGRESS_LIMIT is refused, not silently ignored ==="
K="$WORK/k9"; mk_kit "$K" chain; DF_NO_PROGRESS_LIMIT=two run_sup "$K" idle 3; RC=$?
eq  "9a exit 64 (usage)" "$RC" "64"
eq  "9b no iteration ran" "$(iters "$K")" "0"
has "9c the message names the variable" "DF_NO_PROGRESS_LIMIT must be a whole number" "$K/out.txt"

echo "=== 10: progress outside the tickets file (MAP.md only) is progress — review finding 4 Dec ==="
K="$WORK/k10"; mk_kit "$K" chain; run_sup "$K" map 4
eq    "10a all 4 iterations ran (a read-only tickets mirror does not stop real work)" "$(iters "$K")" "4"
lacks "10b the guard did not fire" "without progress" "$K/.df/missions/M-TEST/supervisor.log"

echo "=== 11: the prompt sends unfinished work first — review finding 4 Dec ==="
has "11a the frontier block puts the handoff + in-progress tickets before a new ticket" \
    "Unfinished work comes first" "$WORK/k1/prompts/prompt-1.txt"

echo
echo "passed: $PASS   failed: $FAIL"
echo "ASSERTIONS: $((PASS + FAIL))"
[ "$FAIL" -eq 0 ]
