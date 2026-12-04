#!/usr/bin/env bash
# test-df-frontier.sh — the frontier is computed, a deadlock is named, and the order is the
# critical path.
#
# Every fixture is CONSTRUCTED here, never copied from a real mission, except case A, which
# reads the kit's own shipped example mission — that file is public and is exactly the format
# a first-run instance will hand this script, so it is the one real input worth pinning.
#
# ⚠️ ABSENCE ASSERTIONS ARE PAIRED WITH CONTROLS. "No cycle reported" passes on a script that
# reports nothing at all, so each such case also asserts something the same run MUST contain.
#
# Usage: bash boot-kit/scripts/tests/test-df-frontier.sh
# Exit:  0 = every case behaves   1 = at least one does not   2 = harness could not run
set -uo pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$(cd "$SELF/.." && pwd)"
REPO="$(cd "$SCRIPTS/../.." && pwd)"
PY="$SCRIPTS/df-frontier.py"
[ -f "$PY" ] || { echo "missing $PY"; exit 2; }
command -v python3 >/dev/null || { echo "python3 required"; exit 2; }
command -v jq >/dev/null || { echo "jq required"; exit 2; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s -- %s\n' "$1" "$2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/frontier.XXXXXX")"
trap 'rm -rf "$T"' EXIT

# ticket <id> <status> <effort> <blocked-by> [claimed-by]  — one TICKETS.md-format block
ticket() {
  printf '## %s — invented ticket %s\n\n**Status:** %s · **Role:** dev · **Effort:** %s · **Blocked By:** %s\n**Claimed By:** %s\n\nBody text.\n\n---\n\n' \
    "$1" "$1" "$2" "$3" "$4" "${5:-}"
}
# Bounded: a regression that loops (e.g. broken cycle handling) must fail the case, not exhaust the host.
run() {
  ( ulimit -v 1048576 2>/dev/null
    if command -v timeout >/dev/null 2>&1; then exec timeout 30 python3 "$PY" "$@"
    else exec python3 "$PY" "$@"; fi )
}

echo "=== A: the shipped example mission ==="
EX="$REPO/starter-kit/instance/example-mission/TICKETS.md"
OUT="$(run --tickets "$EX")"; RC=$?
eq "A1 exit 0 (sound graph)" "$RC" "0"
eq "A2 three tickets parsed (the prose sections are not tickets)" "$(jq -r .tickets <<<"$OUT")" "3"
eq "A3 frontier is E1,E2 in id order (equal critical paths)" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "E1,E2"
eq "A4 E3 (blocked by E1,E2) is not on the frontier" "$(jq -r '[.frontier[].id]|index("E3")' <<<"$OUT")" "null"
eq "A5 no cycles" "$(jq -r '.cycles|length' <<<"$OUT")" "0"
eq "A6 control: span is E1->E3 = S+S = 4" "$(jq -r .span <<<"$OUT")" "4"

echo "=== B: a two-ticket cycle beside a workable ticket ==="
{ ticket A1 Ready S B1; ticket B1 Ready S A1; ticket C1 Ready M —; ticket D1 Ready S A1; } > "$T/b.md"
OUT="$(run --tickets "$T/b.md")"; RC=$?
eq "B1 exit 3 (deadlock)" "$RC" "3"
eq "B2 the cycle names both members" "$(jq -c '.cycles' <<<"$OUT")" '[["A1","B1"]]'
eq "B3 the workable ticket is still the frontier" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "C1"
eq "B4 D1, which waits on the cycle, is reported deadlocked too" "$(jq -r '.deadlocked|join(",")' <<<"$OUT")" "A1,B1,D1"
TXT="$(run --tickets "$T/b.md" --format text)"
case "$TXT" in *"DEADLOCK cycle: A1 -> B1 -> A1"*) ok "B5 text output names the cycle as a path" ;;
  *) bad "B5 text output names the cycle as a path" "$TXT" ;; esac

echo "=== C: a self-block ==="
{ ticket S1 Ready S S1; ticket S2 Ready S —; } > "$T/c.md"
OUT="$(run --tickets "$T/c.md")"; RC=$?
eq "C1 exit 3" "$RC" "3"
eq "C2 the self-block is a cycle of one" "$(jq -c '.cycles' <<<"$OUT")" '[["S1"]]'
eq "C3 control: S2 is the frontier" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "S2"

echo "=== D: a dangling blocker ==="
{ ticket G1 Ready S NOPE9; ticket G2 Ready S —; } > "$T/d.md"
OUT="$(run --tickets "$T/d.md")"; RC=$?
eq "D1 exit 3" "$RC" "3"
eq "D2 the dangling edge is named" "$(jq -c '.dangling_blockers' <<<"$OUT")" '[{"ticket":"G1","blocked_by":"NOPE9"}]'
eq "D3 control: G2 is the frontier" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "G2"

echo "=== E: order is the critical path, not file order or own size ==="
# W is listed first and is bigger on its own; X is small but has an L and an XL waiting on it.
{ ticket W1 Ready L —; ticket X1 Ready S —; ticket Y1 Ready L X1; ticket Z1 Ready XL Y1; } > "$T/e.md"
OUT="$(run --tickets "$T/e.md")"
eq "E1 X1 first, then W1" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "X1,W1"
eq "E2 X1 critical path = 2+8+16" "$(jq -r '.frontier[0].critical_path' <<<"$OUT")" "26"
eq "E3 work = 8+2+8+16" "$(jq -r .work <<<"$OUT")" "34"
eq "E4 span = 26" "$(jq -r .span <<<"$OUT")" "26"
eq "E5 parallelism = 34/26" "$(jq -r .parallelism <<<"$OUT")" "1.31"

echo "=== F: Done blockers are satisfied; claimed and Doing tickets are not frontier ==="
{ ticket P1 Done S —; ticket P2 Ready S P1; ticket P3 Ready S — "dev/abc"; ticket P4 Doing S —; } > "$T/f.md"
OUT="$(run --tickets "$T/f.md")"; RC=$?
eq "F1 exit 0" "$RC" "0"
eq "F2 only P2 is frontier" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "P2"
eq "F3 done count" "$(jq -r .done <<<"$OUT")" "1"
# An empty frontier with nothing deadlocked is a FACT, not a deadlock: exit 0.
{ ticket Q1 Doing S —; } > "$T/f2.md"
run --tickets "$T/f2.md" >/dev/null; eq "F4 empty frontier, no deadlock -> exit 0" "$?" "0"

echo "=== G: input errors are errors, never an empty pass ==="
printf '# nothing here\n\nJust prose.\n' > "$T/g.md"
run --tickets "$T/g.md" >/dev/null 2>&1; eq "G1 zero tickets -> exit 2" "$?" "2"
{ ticket K1 Ready S —; ticket K1 Ready S —; } > "$T/g2.md"
run --tickets "$T/g2.md" >/dev/null 2>&1; eq "G2 duplicate id -> exit 2" "$?" "2"
run --tickets "$T/does-not-exist.md" >/dev/null 2>&1; eq "G3 missing file -> exit 2" "$?" "2"
run --tickets "$T/f.md" --weights '{"S":0}' >/dev/null 2>&1; eq "G4 non-positive weight -> exit 2" "$?" "2"

echo "=== H: the fingerprint moves with ANY ticket text, and only then ==="
{ ticket H1 Ready S —; } > "$T/h.md"
F1="$(run --tickets "$T/h.md" --format fingerprint)"
F2="$(run --tickets "$T/h.md" --format fingerprint)"
eq "H1 stable across runs" "$F1" "$F2"
printf 'Evidence: ran it.\n' >> "$T/h.md"
F3="$(run --tickets "$T/h.md" --format fingerprint)"
if [ "$F3" != "$F1" ]; then ok "H2 an evidence-only edit changes it"; else bad "H2 an evidence-only edit changes it" "unchanged"; fi
eq "H3 control: it is a sha256" "${#F1}" "64"

echo "=== I: missing effort is reported and counted as M ==="
{ ticket I1 Ready "" —; ticket I2 Ready S I1; } > "$T/i.md"
OUT="$(run --tickets "$T/i.md")"
eq "I1 I1 is listed as defaulted" "$(jq -r '.effort_defaulted|join(",")' <<<"$OUT")" "I1"
eq "I2 counted as 4 (M) on the critical path" "$(jq -r '.frontier[0].critical_path' <<<"$OUT")" "6"

echo "=== J: a 3000-ticket chain does not hit the recursion limit ==="
python3 - "$T/j.json" <<'PYEOF'
import json, sys
n = 3000
json.dump([{"id": f"N{i}", "status": "Ready", "effort": "XS",
            "blocked_by": [f"N{i-1}"] if i else []} for i in range(n)], open(sys.argv[1], "w"))
PYEOF
OUT="$(run --json "$T/j.json")"; RC=$?
eq "J1 exit 0" "$RC" "0"
eq "J2 span = 3000" "$(jq -r .span <<<"$OUT")" "3000"
eq "J3 parallelism = 1 (a pure chain cannot be parallelised)" "$(jq -r .parallelism <<<"$OUT")" "1.0"
python3 - "$T/j2.json" <<'PYEOF'
import json, sys
n = 3000
json.dump([{"id": f"N{i}", "status": "Ready", "effort": "XS",
            "blocked_by": [f"N{(i+1) % n}"]} for i in range(n)], open(sys.argv[1], "w"))
PYEOF
OUT="$(run --json "$T/j2.json")"; RC=$?
eq "J4 a 3000-ticket ring is one deadlock, exit 3" "$RC" "3"
eq "J5 all 3000 in the one cycle" "$(jq -r '.cycles[0]|length' <<<"$OUT")" "3000"

echo "=== K: a directory of one-ticket files (the local-markdown map shape) ==="
mkdir -p "$T/k"
printf '# Build parser\n\nStatus: Ready\nEffort: S\nBlocked by: 02\nClaimed By:\n' > "$T/k/01-build-parser.md"
printf '# Write schema\n\nStatus: Ready\nEffort: M\nBlocked by: —\nClaimed By:\n' > "$T/k/02-write-schema.md"
OUT="$(run --tickets "$T/k")"; RC=$?
eq "K1 exit 0" "$RC" "0"
eq "K2 ids come from the file-name prefix; 02 is frontier" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "02"
eq "K3 control: both tickets parsed" "$(jq -r .tickets <<<"$OUT")" "2"
# A blocker may name the file stem or the file name, not only the prefix.
printf '# Use schema\n\nStatus: Ready\nEffort: S\nBlocked by: 02-write-schema, 01-build-parser.md\nClaimed By:\n' > "$T/k/03-use-schema.md"
OUT="$(run --tickets "$T/k")"; RC=$?
eq "K4 slug and file-name blockers resolve to ids (no false deadlock)" "$RC" "0"
eq "K5 03 waits on 01 and 02" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "02"

echo "=== L: human-written ticket text is not misread ==="
{ ticket P1 Ready S "P2 (needs the API)"; ticket P2 Ready S —; ticket P3 Ready S "P1 and P2"; ticket P4 Ready S "[P2](P2.md)"; } > "$T/l.md"
OUT="$(run --tickets "$T/l.md")"; RC=$?
eq "L1 prose and links in Blocked By are not fake blockers -> exit 0" "$RC" "0"
eq "L2 control: only P2 is frontier (P1,P3,P4 wait on it)" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "P2"
eq "L2b joining words and dropped notes leave nothing unparsed" "$(jq -r '.unparsed_blockers|length' <<<"$OUT")" "0"
{ ticket P5 Ready S "P6 (after 2 days)"; ticket P6 Ready S —; } > "$T/l1b.md"
run --tickets "$T/l1b.md" >/dev/null; eq "L2c a number inside a note is not a dangling blocker -> exit 0" "$?" "0"
{ ticket Q1 "Done (merged #12)" S —; ticket Q2 "Ready (after Q1)" S Q1; ticket Q3 "Done." S —; ticket Q4 Ready S Q3; } > "$T/l2.md"
OUT="$(run --tickets "$T/l2.md")"; RC=$?
eq "L3 'Done (merged #12)' and 'Done.' count as done" "$(jq -r .done <<<"$OUT")" "2"
eq "L4 'Ready (after Q1)' is Ready; Q2,Q4 are the frontier" "$(jq -r '[.frontier[].id]|sort|join(",")' <<<"$OUT")" "Q2,Q4"
{ ticket R1 Ready S "R9 (not written yet)"; } > "$T/l3.md"
OUT="$(run --tickets "$T/l3.md")"; RC=$?
eq "L5 control: a real missing id beside prose is still dangling" "$(jq -c '.dangling_blockers' <<<"$OUT")" '[{"ticket":"R1","blocked_by":"R9"}]'

echo "=== M: review findings (4 Dec) — each case failed before its fix ==="
# M1-2: prose in Blocked By is not a dangling blocker.
{ ticket M1 Ready S "none yet"; ticket M2 Ready S "waiting on M1"; } > "$T/m1.md"
OUT="$(run --tickets "$T/m1.md")"; RC=$?
eq "M1 'none yet' / 'waiting on M1' -> exit 0, no dangling" "$RC/$(jq -r '.dangling_blockers|length' <<<"$OUT")" "0/0"
eq "M2 the prose word is reported as unparsed, M1 still blocks M2" "$(jq -r '([.unparsed_blockers[].text]|join(",")) + "/" + ([.frontier[].id]|join(","))' <<<"$OUT")" "on,waiting/M1"
# M3: a placeholder in Claimed By is unclaimed.
{ ticket N1 Ready S — "—"; ticket N2 Ready S — "none"; } > "$T/m3.md"
OUT="$(run --tickets "$T/m3.md")"
eq "M3 Claimed By '—' or 'none' is unclaimed -> both on the frontier" "$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "N1,N2"
# M4-6: closed-without-done blockers.
{ ticket O1 Cancelled S —; ticket O2 Ready S O1; ticket O3 Ready S —; } > "$T/m4.md"
OUT="$(run --tickets "$T/m4.md")"; RC=$?
eq "M4 a ticket blocked by a Cancelled one is a named deadlock, exit 3" "$RC/$(jq -c '[.abandoned_blockers[]|[.ticket,.blocked_by]]' <<<"$OUT")" '3/[["O2","O1"]]'
eq "M5 control: O3 is still the frontier; O1 is not open" "$(jq -r '([.frontier[].id]|join(",")) + "/" + (.open|tostring)' <<<"$OUT")" "O3/2"
{ ticket O4 Closed S —; ticket O5 Ready S O4; } > "$T/m5.md"
OUT="$(run --tickets "$T/m5.md")"; RC=$?
eq "M6 'Closed' satisfies a blocker like Done" "$RC/$(jq -r '[.frontier[].id]|join(",")' <<<"$OUT")" "0/O5"
# M7: text under a sub-heading inside a ticket still moves the fingerprint.
{ ticket V1 Ready S —; } > "$T/m7.md"
G1="$(run --tickets "$T/m7.md" --format fingerprint)"
printf '## Evidence\n\nran the suite: 12/12\n' >> "$T/m7.md"
G2="$(run --tickets "$T/m7.md" --format fingerprint)"
if [ "$G1" != "$G2" ]; then ok "M7 evidence under '## Evidence' changes the fingerprint"; else bad "M7 evidence under '## Evidence' changes the fingerprint" "unchanged"; fi
# M8: Doing and claimed tickets are listed for resumption.
{ ticket W1 Doing S —; ticket W2 Ready S — "dev/abc"; ticket W3 Ready S —; } > "$T/m8.md"
OUT="$(run --tickets "$T/m8.md")"
eq "M8 in_progress lists Doing + claimed, frontier stays W3" "$(jq -r '(.in_progress|join(",")) + "/" + ([.frontier[].id]|join(","))' <<<"$OUT")" "W1,W2/W3"
TXT="$(run --tickets "$T/m8.md" --format text)"
case "$TXT" in *"in progress (resume before starting new work): W1, W2"*) ok "M9 text names the in-progress tickets" ;;
  *) bad "M9 text names the in-progress tickets" "$TXT" ;; esac
# M10: effort with a note keeps its size.
{ ticket X5 Ready "S (half a day)" —; } > "$T/m10.md"
OUT="$(run --tickets "$T/m10.md")"
eq "M10 'S (half a day)' is S (2), not defaulted" "$(jq -r '(.effort_defaulted|length|tostring) + "/" + (.frontier[0].effort|tostring)' <<<"$OUT")" "0/2"
# M11: --weights that is JSON but not an object is an input error, not a traceback.
run --tickets "$T/m10.md" --weights '[1,2]' >/dev/null 2>&1
eq "M11 --weights '[1,2]' -> exit 2" "$?" "2"

echo
echo "passed: $PASS   failed: $FAIL"
echo "ASSERTIONS: $((PASS + FAIL))"
[ "$FAIL" -eq 0 ]
