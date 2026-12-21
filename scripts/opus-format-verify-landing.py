#!/usr/bin/env python3
"""Decode a short piece at the player-reported landing point for each variant and compare with
the Ogg source at the same musical time. Reports the sample offset and whether the PCM matches
after alignment (Opus decoder state is refreshed with a 1 s preroll)."""
import json
import os
import subprocess
import sys
from collections import defaultdict

FFMPEG = ["nice", "-n", "19", "ffmpeg"]

FILES = {
    "A": "A_ogg.ogg",
    "B": "B_mp4.mp4",
    "C": "C_fmp4_6s.mp4",
    "D": "D_caf.caf",
    "E": "hls/hls.mp4",
    "F": "F_fmp4_sidx_group10.mp4",
}


def pcm_at(path, t, seconds=0.25, preroll=1.0):
    start = max(0.0, t - preroll)
    trim = t - start
    cmd = FFMPEG + ["-v", "error", "-ss", f"{start:.6f}", "-i", path, "-ss", f"{trim:.6f}",
                    "-t", f"{seconds:.6f}", "-map", "0:a:0", "-f", "s16le", "-ac", "2", "-"]
    return subprocess.run(cmd, capture_output=True, check=True).stdout


def compare(ref, test):
    # Find where a 500-sample chunk of ref occurs in test (sample = 4 bytes).
    if not ref or not test:
        return {"match": False, "reason": "empty"}
    seg = ref[4000:6000]
    idx = test.find(seg)
    if idx < 0:
        # Try a shorter segment to tolerate a small boundary difference.
        seg = ref[4000:4400]
        idx = test.find(seg)
    if idx < 0:
        return {"match": False, "reason": "no aligned segment"}
    shift_bytes = idx - 4000
    if shift_bytes % 4:
        return {"match": False, "reason": f"unaligned shift {shift_bytes}"}
    shift = shift_bytes // 4
    # Compare the overlapping region exactly.
    if shift >= 0:
        a = ref
        b = test[shift_bytes:]
    else:
        a = ref[-shift_bytes:]
        b = test
    n = min(len(a), len(b))
    a = a[:n]
    b = b[:n]
    equal = a == b
    mismatches = 0
    maxdiff = 0
    if not equal:
        # Count differing Int16 samples.
        import struct
        asamp = struct.unpack("<" + str(len(a) // 2) + "h", a)
        bsamp = struct.unpack("<" + str(len(b) // 2) + "h", b)
        diffs = [abs(x - y) for x, y in zip(asamp, bsamp)]
        mismatches = sum(1 for d in diffs if d)
        maxdiff = max(diffs) if diffs else 0
    return {
        "match": equal,
        "offset_samples": shift,
        "offset_ms": shift / 48.0,
        "compared_samples": n // 4,
        "mismatch_samples": mismatches,
        "max_diff_int16": maxdiff,
    }


def main():
    results_path = sys.argv[1]
    variants_root = sys.argv[2]
    tag_filter = sys.argv[3] if len(sys.argv) > 3 else None
    rows = [json.loads(line) for line in open(results_path) if line.strip()]
    # Choose representative landed time per tag/variant/set/position: median of ok rows.
    groups = defaultdict(list)
    for r in rows:
        if r.get("kind") != "stream" or r.get("status") != "ok":
            continue
        if tag_filter and r.get("tag") != tag_filter:
            continue
        key = (r["tag"], r["variant"], r["set"], r["position"])
        groups[key].append(r)
    out = []
    for key in sorted(groups):
        tag, variant, setid, pos = key
        rs = groups[key]
        lands = sorted(r["landedSeconds"] for r in rs if isinstance(r.get("landedSeconds"), (int, float)))
        landed = lands[len(lands) // 2]
        src = os.path.join(variants_root, setid, FILES["A"])
        var = os.path.join(variants_root, setid, FILES[variant])
        if not os.path.exists(var):
            out.append({"tag": tag, "variant": variant, "set": setid, "position": pos,
                        "landed": landed, "error": "missing file"})
            continue
        try:
            ref = pcm_at(src, landed)
            test = pcm_at(var, landed)
            cmp = compare(ref, test)
        except subprocess.CalledProcessError as e:
            cmp = {"match": False, "reason": e.stderr.decode()[-200:]}
        cmp.update({"tag": tag, "variant": variant, "set": setid, "position": pos, "landed": landed,
                    "asked": rs[0].get("askedSeconds")})
        out.append(cmp)
    for r in out:
        if r.get("match"):
            print(f"{r['tag']} {r['variant']} {r['set'][:8]} pos={r['position']} landed={r['landed']:.4f} "
                  f"offset={r['offset_samples']} samples ({r['offset_ms']:.2f} ms) exact")
        else:
            print(f"{r['tag']} {r['variant']} {r['set'][:8]} pos={r['position']} landed={r.get('landed', 0):.4f} "
                  f"MISMATCH {r}")
    json.dump(out, open(os.path.join(os.path.dirname(results_path), "landing_check.json"), "w"), indent=2)


if __name__ == "__main__":
    main()
