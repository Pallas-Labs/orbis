#!/usr/bin/env python3
"""Summarise opus-format results.jsonl into medians, p90 and worst values."""
import json
import math
import statistics
import sys
from collections import Counter, defaultdict

def pct(values, q):
    vals = sorted(v for v in values if isinstance(v, (int, float)) and math.isfinite(v))
    if not vals:
        return None
    idx = min(len(vals) - 1, max(0, math.ceil(q * len(vals)) - 1))
    return vals[idx]

def med(values):
    vals = [v for v in values if isinstance(v, (int, float)) and math.isfinite(v)]
    return statistics.median(vals) if vals else None

def fmt(v, nd=1):
    if v is None:
        return "-"
    if isinstance(v, int):
        return str(v)
    return f"{v:.{nd}f}"

def group_rows(rows, keys):
    g = defaultdict(list)
    for r in rows:
        g[tuple(r.get(k) for k in keys)].append(r)
    return g

def summarize_times(rs, field):
    vals = [r.get(field) for r in rs if isinstance(r.get(field), (int, float))]
    return med(vals), pct(vals, 0.9), max(vals) if vals else None

def table(rs, title, key_fields, sort_keys=True):
    print(f"\n### {title}")
    print("fields: " + ", ".join(key_fields))
    headers = key_fields + ["n", "ok", "other_status", "med_total_ms", "p90_total_ms", "worst_total_ms",
                            "med_ready_ms", "p90_ready_ms", "worst_ready_ms",
                            "med_play_ms", "p90_play_ms", "worst_play_ms",
                            "med_bytes", "p90_bytes", "worst_bytes",
                            "med_reqs", "p90_reqs", "worst_reqs",
                            "med_land_delta_ms", "worst_abs_land_delta_ms", "max_poll_gap_ms"]
    print("| " + " | ".join(headers) + " |")
    print("| " + " | ".join(["---"] * len(headers)) + " |")
    groups = group_rows(rs, key_fields)
    items = sorted(groups.items(), key=lambda kv: tuple(str(x) for x in kv[0])) if sort_keys else groups.items()
    for key, rows in items:
        statuses = Counter(r.get("status", "?") for r in rows)
        ok = statuses.get("ok", 0)
        other = sum(v for k, v in statuses.items() if k != "ok")
        parts = [str(k) for k in key]
        def vals(field):
            return [r.get(field) for r in rows]
        row = []
        for f in ["totalMs", "readyMs", "playToMovingMs"]:
            a, b, c = summarize_times(rows, f)
            row += [fmt(a), fmt(b), fmt(c)]
        for f in ["bytesBeforeSound", "requestsBeforeSound"]:
            a, b, c = summarize_times(rows, f)
            row += [fmt(a, 0), fmt(b, 0), fmt(c, 0)]
        deltas = [r.get("landedDeltaMs") for r in rows if isinstance(r.get("landedDeltaMs"), (int, float))]
        absdel = [abs(x) for x in deltas]
        maxgap = max((r.get("pollMaxGapMs") for r in rows if isinstance(r.get("pollMaxGapMs"), (int, float))), default=None)
        parts += [str(len(rows)), str(ok), str(other)]
        # rebuild in header order interleaved; easier append sequential per header groups
        # Above we appended groups not interleaved; construct explicitly:
        vals_total = summarize_times(rows, "totalMs")
        vals_ready = summarize_times(rows, "readyMs")
        vals_play = summarize_times(rows, "playToMovingMs")
        vals_bytes = summarize_times(rows, "bytesBeforeSound")
        vals_reqs = summarize_times(rows, "requestsBeforeSound")
        cells = [str(k) for k in key] + [str(len(rows)), str(ok), str(other)]
        for tup in [vals_total, vals_ready, vals_play]:
            cells += [fmt(tup[0]), fmt(tup[1]), fmt(tup[2])]
        for tup in [vals_bytes, vals_reqs]:
            cells += [fmt(tup[0], 0), fmt(tup[1], 0), fmt(tup[2], 0)]
        cells += [fmt(med(deltas), 2), fmt(max(absdel) if absdel else None, 2), fmt(maxgap, 2)]
        print("| " + " | ".join(cells) + " |")
        if other:
            print(f"<!-- statuses {key}: {dict(statuses)} -->")

def main():
    paths = sys.argv[1:] or ["results.jsonl"]
    rows = []
    for p in paths:
        for line in open(p):
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    print(f"rows={len(rows)}")
    by_tag = defaultdict(list)
    for r in rows:
        by_tag[r.get("tag")].append(r)
    for tag, tag_rows in sorted(by_tag.items()):
        print(f"\n# TAG {tag} rows={len(tag_rows)}")
        stream = [r for r in tag_rows if r.get("kind") == "stream"]
        floor = [r for r in tag_rows if r.get("kind") == "floor"]
        print("status all:", dict(Counter(r.get("status") for r in tag_rows)))
        if stream:
            print("status stream:", dict(Counter(r.get("status") for r in stream)))
            for setid in sorted({r["set"] for r in stream}):
                srows = [r for r in stream if r["set"] == setid]
                table(srows, f"stream {tag} set {setid}", ["variant", "profile", "position"], sort_keys=False)
        if floor:
            print("status floor:", dict(Counter(r.get("status") for r in floor)))
            table(floor, f"floor {tag}", ["variant", "set", "position"], sort_keys=False)

if __name__ == "__main__":
    main()
