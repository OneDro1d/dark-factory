#!/usr/bin/env python3
"""df-frontier — compute a mission's frontier MECHANICALLY, and refuse a map that can never finish.

WHY THIS EXISTS
---------------
Until now every headless iteration re-derived the frontier by reading the tickets and reasoning
about them (df-render-prompt.py §2-3). Three things went wrong with that, and none of them is a
model failure — each is a property of the graph that no amount of careful reading fixes cheaply:

  1. A BLOCKING CYCLE (A blocked by B, B blocked by A) leaves the frontier empty FOREVER. Nothing
     detected it. An iteration that exits 0 and writes CONTINUE resets the supervisor's failure
     count, so the loop could spend up to --max-iter whole sessions discovering, each time from
     nothing, that no ticket is startable.
  2. A DANGLING BLOCKER (blocked by an id that does not exist — a typo, a renamed ticket) blocks
     its ticket forever in exactly the same silent way.
  3. "Take the FIRST frontier ticket" ignores what is behind each ticket. The unattended loop runs
     ONE ticket per iteration, so order is the mission's wall-clock.

So this script does the graph part once, deterministically, in milliseconds:

  * cycles     — Tarjan's strongly-connected components over the OPEN tickets (CLRS 4e ch. 20).
                 Every SCC with more than one member, or a self-block, is a deadlock. SCCs, not a
                 single DFS back edge, because a back edge names ONE cycle and the operator needs
                 every ticket that is stuck.
  * frontier   — Ready AND unclaimed AND every blocker Done (Kahn's zero-in-degree set).
  * priority   — remaining critical path: a ticket's own effort plus the longest effort chain of
                 open tickets waiting on it (longest path in a DAG, CLRS 4e ch. 22). The frontier
                 is sorted by it, longest first; ties keep id order so the output is stable.
  * work/span  — total open effort / the longest chain. Their ratio is the most any amount of
                 parallel workers could speed the rest of the mission up (CLRS 4e ch. 26). Below
                 ~1.5 a second worker buys almost nothing; that is a measurement, not a policy.
  * fingerprint— sha256 of the whole tickets source. The supervisor compares it (with MAP.md)
                 across iterations: an iteration that exits 0 and changes neither made no progress.
  * in progress— open tickets that are Doing or claimed, listed so they are resumed first.

Effort weights are RELATIVE (XS=1 S=2 M=4 L=8 XL=16, override with --weights). A missing or
unknown effort counts as M and is reported, never silently guessed at.

INPUT
  --tickets PATH   a TICKETS.md-style file, or a directory of one-ticket .md files
  --json PATH      [{"id","status","claimed_by","blocked_by":[...],"effort"}] — for hosted
                   trackers, exported by the instance's binding

EXIT
  0  graph is sound (the frontier may still be empty — e.g. everything is Doing; that is a
     fact to report, not a deadlock)
  3  STRUCTURAL DEADLOCK — a cycle, a dangling blocker, or a blocker that was cancelled
     (closed without being done): some open ticket can never start
  2  input error (unreadable, no tickets found, duplicate id). Finding ZERO tickets is an error,
     never an empty-but-fine graph: a parser that matches nothing must not read as a pass.
"""
import argparse
import hashlib
import json
import os
import re
import sys

DEFAULT_WEIGHTS = {"XS": 1, "S": 2, "M": 4, "L": 8, "XL": 16}
DEFAULT_EFFORT = "M"
NONE_TOKENS = {"", "—", "–", "-", "none", "n/a", "na", "nobody", "unclaimed", "unassigned"}
# First word of Status. DONE satisfies a blocker. ABANDONED closes the ticket WITHOUT satisfying
# anything: a ticket waiting on a cancelled one can never start, which is a deadlock to name.
DONE_WORDS = {"done", "closed", "resolved", "complete", "completed", "merged", "shipped"}
ABANDONED_WORDS = {"cancelled", "canceled", "obsolete", "wontfix", "won", "abandoned",
                   "dropped", "rejected", "superseded", "duplicate"}
IN_PROGRESS_WORDS = {"doing", "in", "wip", "started", "active", "review"}

HEADER_RE = re.compile(r"^##\s+([A-Za-z0-9][A-Za-z0-9_.-]*)\s+[—–-]\s+.*$")
FIELD_RE = {
    "status": re.compile(r"(?:\*\*)?Status:(?:\*\*)?\s*([^·|\n*]*)", re.I),
    "effort": re.compile(r"(?:\*\*)?Effort:(?:\*\*)?\s*([^·|\n*]*)", re.I),
    "blocked_by": re.compile(r"(?:\*\*)?Blocked By:(?:\*\*)?\s*([^·|\n*]*)", re.I),
    "claimed_by": re.compile(r"(?:\*\*)?Claimed By:(?:\*\*)?[ \t]*([^·|\n*]*)", re.I),
}


class InputError(Exception):
    pass


def _field(block, name):
    m = FIELD_RE[name].search(block)
    return m.group(1).strip() if m else ""


ID_TOKEN_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
JOINER_TOKENS = {"and", "or", "&", "+"}


def _split_ids(raw):
    """Blocker ids from human-written text. Links keep their label, parenthesised notes and
    joining words are dropped, so 'E1 (needs API) and [E2](E2.md)' reads as E1, E2 — prose
    must never become a fake dangling blocker that reports a sound map as deadlocked."""
    s = raw.strip()
    if s.lower() in NONE_TOKENS or s.split()[0].lower().strip(".,:;") in NONE_TOKENS:
        return []   # 'none', 'none yet', '— see notes'
    s = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", s)
    s = re.sub(r"\([^)]*\)", " ", s)
    out = []
    for p in re.split(r"[,;\s]+", s):
        p = p.strip(".:")
        if p.lower().endswith(".md"):
            p = p[:-3]
        if p and p.lower() not in NONE_TOKENS | JOINER_TOKENS and ID_TOKEN_RE.match(p):
            out.append(p)
    return out


def _status_word(status):
    """'Done (merged #12)', 'Done.' and 'Done' all mean done: judge the first word only."""
    m = re.match(r"[A-Za-z]+", status.strip())
    return m.group(0).lower() if m else ""


def _parse_blocks(text, fallback_id=None):
    """Split markdown into ticket blocks. A block is a ticket only if it carries a Status field —
    prose sections such as '## How to use it' are skipped by construction, not by a name list."""
    tickets, cur_id, cur = [], None, []

    def flush():
        if cur_id is not None:
            block = "\n".join(cur)
            if FIELD_RE["status"].search(block):
                tickets.append((cur_id, block))

    for line in text.splitlines():
        m = HEADER_RE.match(line)
        if m:
            flush()
            cur_id, cur = m.group(1), [line]
        elif line.startswith("## "):
            flush()
            cur_id, cur = None, []
        elif cur_id is not None:
            cur.append(line)
    flush()
    if not tickets and fallback_id and FIELD_RE["status"].search(text):
        tickets.append((fallback_id, text))
    return tickets


def load_markdown(path):
    raw, alias = [], {}
    if os.path.isdir(path):
        files = sorted(f for f in os.listdir(path) if f.endswith(".md"))
        for f in files:
            stem = f[:-3]
            fallback = stem.split("-", 1)[0] if "-" in stem else stem
            with open(os.path.join(path, f), encoding="utf-8") as fh:
                blocks = _parse_blocks(fh.read(), fallback_id=fallback)
            raw.extend(blocks)
            # A blocker may name '01-build-parser' or '01-build-parser.md' as well as '01'.
            if len(blocks) == 1 and blocks[0][0] == fallback and stem != fallback:
                alias[stem] = fallback
    else:
        with open(path, encoding="utf-8") as fh:
            raw.extend(_parse_blocks(fh.read()))
    out = []
    for tid, block in raw:
        out.append({
            "id": tid,
            "status": _field(block, "status"),
            "claimed_by": _field(block, "claimed_by"),
            "blocked_by": [alias.get(b, b) for b in _split_ids(_field(block, "blocked_by"))],
            "effort": _field(block, "effort"),
            "_text": block,
        })
    return out


def load_json(path):
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, list):
        raise InputError("--json must be a list of ticket objects")
    out = []
    for t in data:
        if not isinstance(t, dict) or "id" not in t:
            raise InputError("every ticket object needs an 'id'")
        bb = t.get("blocked_by") or []
        if isinstance(bb, str):
            bb = _split_ids(bb)
        out.append({
            "id": str(t["id"]),
            "status": str(t.get("status") or ""),
            "claimed_by": str(t.get("claimed_by") or ""),
            "blocked_by": [str(b) for b in bb],
            "effort": str(t.get("effort") or ""),
            "_text": json.dumps(t, sort_keys=True),
        })
    return out


def tarjan_scc(nodes, edges):
    """Iterative Tarjan. Recursion would overflow on a long chain (Python's limit is ~1000)."""
    index, low, on_stack, stack, sccs = {}, {}, set(), [], []
    counter = 0
    for root in nodes:
        if root in index:
            continue
        work = [(root, iter(edges[root]))]
        index[root] = low[root] = counter
        counter += 1
        stack.append(root)
        on_stack.add(root)
        while work:
            v, it = work[-1]
            advanced = False
            for w in it:
                if w not in index:
                    index[w] = low[w] = counter
                    counter += 1
                    stack.append(w)
                    on_stack.add(w)
                    work.append((w, iter(edges[w])))
                    advanced = True
                    break
                if w in on_stack:
                    low[v] = min(low[v], index[w])
            if advanced:
                continue
            work.pop()
            if work:
                low[work[-1][0]] = min(low[work[-1][0]], low[v])
            if low[v] == index[v]:
                comp = []
                while True:
                    w = stack.pop()
                    on_stack.discard(w)
                    comp.append(w)
                    if w == v:
                        break
                sccs.append(sorted(comp))
    return sccs


def analyse(tickets, weights):
    ids = [t["id"] for t in tickets]
    seen = set()
    for i in ids:
        if i in seen:
            raise InputError(f"duplicate ticket id: {i}")
        seen.add(i)
    by_id = {t["id"]: t for t in tickets}
    word = {i: _status_word(by_id[i]["status"]) for i in ids}
    done = {i for i in ids if word[i] in DONE_WORDS}
    abandoned = {i for i in ids if word[i] in ABANDONED_WORDS}
    open_ids = [i for i in ids if i not in done and i not in abandoned]

    def claimed(i):
        return by_id[i]["claimed_by"].strip().lower() not in NONE_TOKENS

    defaulted = []
    effort = {}
    for i in open_ids:
        m = re.match(r"[A-Za-z]+", by_id[i]["effort"].strip())   # 'S (half a day)' is S
        e = m.group(0).upper() if m else ""
        if e not in weights:
            defaulted.append(i)
            e = DEFAULT_EFFORT
        effort[i] = weights[e]

    # An unknown blocker that looks like an id (has a digit: E1, 07-api) is a dangling edge — a
    # typo or a renamed ticket. An unknown plain word ('waiting', 'TBD') is prose: reported as
    # unparsed, never as a deadlock, so free text cannot make a sound map look deadlocked.
    unknown = {(i, b) for i in open_ids for b in by_id[i]["blocked_by"] if b not in by_id}
    dangling = sorted((i, b) for i, b in unknown if re.search(r"\d", b))
    unparsed = sorted((i, b) for i, b in unknown if not re.search(r"\d", b))
    on_abandoned = sorted({(i, b) for i in open_ids for b in by_id[i]["blocked_by"] if b in abandoned})

    # Edge i -> b means "i waits on b". Only open blockers matter: a Done blocker is satisfied.
    waits_on = {i: [b for b in by_id[i]["blocked_by"] if b in by_id and b not in done | abandoned]
                for i in open_ids}
    cycles = [c for c in tarjan_scc(open_ids, waits_on)
              if len(c) > 1 or c[0] in waits_on[c[0]]]
    in_cycle = {i for c in cycles for i in c}

    # A ticket is deadlocked if it is in a cycle, has a dangling blocker, or waits (transitively)
    # on one that is. Those are excluded from the critical-path arithmetic, which needs a DAG.
    stuck = set(in_cycle) | {i for i, _ in dangling} | {i for i, _ in on_abandoned}
    changed = True
    while changed:
        changed = False
        for i in open_ids:
            if i not in stuck and any(b in stuck for b in waits_on[i]):
                stuck.add(i)
                changed = True

    dag = [i for i in open_ids if i not in stuck]
    dependents = {i: [] for i in dag}
    for i in dag:
        for b in waits_on[i]:
            if b in dependents:
                dependents[b].append(i)

    # remaining(t) = effort(t) + max remaining over the tickets waiting on t. Memoised, iterative.
    remaining = {}
    for root in dag:
        if root in remaining:
            continue
        work = [(root, False)]
        while work:
            v, expanded = work.pop()
            if v in remaining:
                continue
            if not expanded:
                work.append((v, True))
                work.extend((d, False) for d in dependents[v] if d not in remaining)
            else:
                remaining[v] = effort[v] + max((remaining[d] for d in dependents[v]), default=0)

    frontier = [i for i in dag
                if word[i] == "ready"
                and not claimed(i)
                and not waits_on[i]]
    order = {i: n for n, i in enumerate(ids)}
    frontier.sort(key=lambda i: (-remaining[i], order[i]))
    # Work already under way — a multi-iteration ticket, or one a crashed iteration left claimed.
    # Listed so the iteration resumes it before starting something new.
    in_progress = [i for i in open_ids if word[i] in IN_PROGRESS_WORDS or claimed(i)]

    work_total = sum(effort[i] for i in dag)
    span = max(remaining.values(), default=0)

    return {
        "tickets": len(ids),
        "done": len(done),
        "open": len(open_ids),
        "frontier": [{"id": i, "critical_path": remaining[i], "effort": effort[i]} for i in frontier],
        "cycles": cycles,
        "dangling_blockers": [{"ticket": i, "blocked_by": b} for i, b in dangling],
        "abandoned_blockers": [{"ticket": i, "blocked_by": b, "status": by_id[b]["status"]}
                               for i, b in on_abandoned],
        "unparsed_blockers": [{"ticket": i, "text": b} for i, b in unparsed],
        "in_progress": in_progress,
        "deadlocked": sorted(stuck, key=lambda i: order[i]),
        "effort_defaulted": defaulted,
        "work": work_total,
        "span": span,
        "parallelism": round(work_total / span, 2) if span else 0.0,
        "fingerprint": "",   # filled by source_fingerprint(): it covers the whole source
    }


def source_fingerprint(path):
    """sha256 of the WHOLE tickets source, not of the parsed blocks: evidence written under a
    sub-heading such as '## Evidence' is outside every parsed block, and it is still progress.
    A directory hashes each .md file's name and bytes, in name order."""
    fp = hashlib.sha256()
    if os.path.isdir(path):
        for f in sorted(f for f in os.listdir(path) if f.endswith(".md")):
            with open(os.path.join(path, f), "rb") as fh:
                fp.update(f.encode() + b"\0" + fh.read() + b"\0")
    else:
        with open(path, "rb") as fh:
            fp.update(fh.read())
    return fp.hexdigest()


def render_text(r):
    lines = [f"tickets={r['tickets']} done={r['done']} open={r['open']} "
             f"work={r['work']} span={r['span']} parallelism={r['parallelism']}"]
    if r["frontier"]:
        lines.append("frontier (longest remaining critical path first):")
        lines += [f"  {f['id']}  critical_path={f['critical_path']}" for f in r["frontier"]]
    else:
        lines.append("frontier: EMPTY")
    for c in r["cycles"]:
        lines.append("DEADLOCK cycle: " + " -> ".join(c + [c[0]]))
    for d in r["dangling_blockers"]:
        lines.append(f"DEADLOCK dangling blocker: {d['ticket']} is blocked by unknown id {d['blocked_by']}")
    for d in r["abandoned_blockers"]:
        lines.append(f"DEADLOCK abandoned blocker: {d['ticket']} is blocked by {d['blocked_by']}, "
                     f"which is '{d['status']}' and will never be done")
    for d in r["unparsed_blockers"]:
        lines.append(f"note: {d['ticket']} Blocked By has text that is not a ticket id: '{d['text']}'")
    if r["in_progress"]:
        lines.append("in progress (resume before starting new work): " + ", ".join(r["in_progress"]))
    if r["effort_defaulted"]:
        lines.append("effort missing/unknown, counted as M: " + ", ".join(r["effort_defaulted"]))
    lines.append(f"fingerprint={r['fingerprint']}")
    return "\n".join(lines)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--tickets")
    src.add_argument("--json")
    ap.add_argument("--format", choices=["json", "text", "fingerprint"], default="json")
    ap.add_argument("--weights", help='JSON object overriding effort weights, e.g. {"S":1,"M":3}')
    a = ap.parse_args(argv)

    weights = dict(DEFAULT_WEIGHTS)
    try:
        if a.weights:
            extra = json.loads(a.weights)
            if not isinstance(extra, dict):
                raise InputError('--weights must be a JSON object, e.g. {"S":1,"M":3}')
            weights.update({str(k).upper(): int(v) for k, v in extra.items()})
            if any(v <= 0 for v in weights.values()):
                raise InputError("effort weights must be positive")
        tickets = load_markdown(a.tickets) if a.tickets else load_json(a.json)
        if not tickets:
            raise InputError("no tickets found — a parser that matches nothing is not an empty mission")
        r = analyse(tickets, weights)
        r["fingerprint"] = source_fingerprint(a.tickets or a.json)
    except (InputError, OSError, ValueError) as e:
        print(f"df-frontier: {e}", file=sys.stderr)
        return 2

    if a.format == "json":
        print(json.dumps(r, indent=2))
    elif a.format == "text":
        print(render_text(r))
    else:
        print(r["fingerprint"])
    return 3 if (r["cycles"] or r["dangling_blockers"] or r["abandoned_blockers"]) else 0


if __name__ == "__main__":
    sys.exit(main())
