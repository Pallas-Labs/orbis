#!/usr/bin/env python3
"""Build container variants of one Ogg Opus file, never re-encoding.

Outputs A..F under <outdir>/<setid>/ and appends measurements to a JSON file.
"""
import json
import os
import shutil
import struct
import subprocess
import sys
import time

FFMPEG = ["nice", "-n", "19", "ffmpeg"]
FFPROBE = ["nice", "-n", "19", "ffprobe"]


def run(cmd, **kw):
    return subprocess.run(cmd, check=True, **kw)


def timed(cmd, **kw):
    t0 = time.perf_counter()
    p = run(cmd, **kw)
    return (time.perf_counter() - t0), p


def parse_ogg(path):
    d = open(path, "rb").read()
    pos = 0
    packets = []
    packet_offsets = []
    cur = bytearray()
    pages = []
    while pos < len(d):
        if d[pos:pos + 4] != b"OggS":
            raise ValueError(f"bad ogg at {pos}")
        htype = d[pos + 5]
        gran = struct.unpack("<q", d[pos + 6:pos + 14])[0]
        nseg = d[pos + 26]
        segs = d[pos + 27:pos + 27 + nseg]
        p = pos + 27 + nseg
        pages.append({"offset": pos, "header_type": htype, "granule": gran,
                      "nseg": nseg, "payload": p, "size": 27 + nseg + sum(segs)})
        off = 0
        for s in segs:
            if len(cur) == 0:
                packet_offsets.append(p + off)
            cur += d[p + off:p + off + s]
            off += s
            if s < 255:
                packets.append(bytes(cur))
                cur = bytearray()
        pos = p + off
    head = packets[0]
    assert head[:8] == b"OpusHead"
    return packets, packet_offsets, pages, head


def varint(n):
    parts = []
    while True:
        parts.append(n & 0x7f)
        n >>= 7
        if not n:
            break
    parts.reverse()
    return bytes([p | (0x80 if i < len(parts) - 1 else 0) for i, p in enumerate(parts)])


def caf_chunk(tag, payload):
    return tag + struct.pack(">q", len(payload)) + payload


def build_caf(packets, head, pre_skip, frames_per_packet=0):
    audio = packets[2:]
    desc = struct.pack(">d4sIIIII", 48000.0, b"opus", 0, 0, frames_per_packet, 2, 0)
    pakt_entries = bytearray()
    total_frames = 0
    for p in audio:
        # all packets in the source are 20 ms = 960 frames at 48 kHz
        total_frames += 960
        pakt_entries += varint(len(p))
        if frames_per_packet == 0:
            pakt_entries += varint(960)
    valid = total_frames - pre_skip
    pakt = struct.pack(">qqii", len(audio), valid, pre_skip, 0) + bytes(pakt_entries)
    data = struct.pack(">I", 0) + b"".join(audio)
    out = (b"caff" + struct.pack(">HH", 1, 0)
           + caf_chunk(b"desc", desc)
           + caf_chunk(b"kuki", head)
           + caf_chunk(b"pakt", pakt)
           + caf_chunk(b"data", data))
    data_offset = 8 + 44 + (12 + len(head)) + (12 + len(pakt)) + 12 + 4
    return out, len(pakt) + 12, data_offset


def read_uint(d, off, n):
    return int.from_bytes(d[off:off + n], "big")


def parse_sidx(d, off, size):
    b = d[off + 8:off + size]
    ver = b[0]
    ts = struct.unpack(">I", b[8:12])[0]
    if ver == 1:
        ept, fo = struct.unpack(">QQ", b[12:28])
        o = 32
    else:
        ept, fo = struct.unpack(">II", b[12:20])
        o = 24
    count = struct.unpack(">H", b[o - 2:o])[0]
    entries = []
    for k in range(count):
        ref_size, dur, flags = struct.unpack(">III", b[o + 12 * k:o + 12 * k + 12])
        entries.append((ref_size, dur, flags))
    return {"size": size, "version": ver, "timescale": ts, "ept": ept,
            "first_offset": fo, "entries": entries}


def mp4_boxes(d, start=0, end=None):
    if end is None:
        end = len(d)
    i = start
    while i + 8 <= end:
        size, typ = struct.unpack(">I4s", d[i:i + 8])
        hdr = 8
        if size == 1:
            size = struct.unpack(">Q", d[i + 8:i + 16])[0]
            hdr = 16
        elif size == 0:
            size = end - i
        if size < 8:
            break
        yield i, size, typ.decode("latin1"), hdr, end
        i += size


def find_box(d, path, start=0, end=None):
    """Yield (offset, size, hdr) for boxes matching path tuple e.g. ('moov','trak',...)."""
    if end is None:
        end = len(d)
    for off, size, typ, hdr, _ in mp4_boxes(d, start, end):
        if not path:
            yield off, size, hdr
        elif typ == path[0]:
            if len(path) == 1:
                yield off, size, hdr
            else:
                # container payload: special boxes
                sub = off + hdr
                if typ == "stsd":
                    sub += 8
                elif typ == "Opus":
                    sub += 28
                yield from find_box(d, path[1:], sub, off + size)


def parse_mp4_metrics(d, path):
    m = {}
    boxes = [(off, size, typ) for off, size, typ, hdr, _ in mp4_boxes(d)]
    m["top_boxes"] = [(t, sz) for _, sz, t in boxes[:10]]
    moov = next((x for x in boxes if x[2] == "moov"), None)
    sidx = next((x for x in boxes if x[2] == "sidx"), None)
    mdat = next((x for x in boxes if x[2] == "mdat"), None)
    if moov:
        stsz = next(find_box(d, ("moov", "trak", "mdia", "minf", "stbl", "stsz")), None)
        if stsz:
            off, size, hdr = stsz
            b = d[off + hdr:off + size]
            ss, n = struct.unpack(">II", b[4:12])
            if ss == 0:
                sizes = list(struct.unpack(">" + str(n) + "I", b[12:12 + 4 * n]))
            else:
                sizes = [ss] * n
            m["stsz_entries"] = n
            m["first_300_packet_bytes"] = sum(sizes[:300])
            m["packet_count_from_stsz"] = n
        stco = next(find_box(d, ("moov", "trak", "mdia", "minf", "stbl", "stco")), None)
        if stco:
            off, size, hdr = stco
            b = d[off + hdr:off + size]
            m["stco_chunks"] = struct.unpack(">I", b[4:8])[0]
        elst = next(find_box(d, ("moov", "trak", "edts", "elst")), None)
        if elst:
            off, size, hdr = elst
            b = d[off + hdr:off + size]
            ver = b[0]
            n = struct.unpack(">I", b[4:8])[0]
            if n:
                if ver == 1:
                    dur, mt = struct.unpack(">Qq", b[8:24])
                else:
                    dur, mt = struct.unpack(">Ii", b[8:16])
                m["elst_media_time"] = mt
                m["elst_segment_duration"] = dur
        dops = next(find_box(d, ("moov", "trak", "mdia", "minf", "stbl", "stsd", "Opus", "dOps")), None)
        if dops:
            off, size, hdr = dops
            b = d[off + hdr:off + size]
            m["dops_pre_skip"] = struct.unpack(">H", b[2:4])[0]
            m["dops_input_sr"] = struct.unpack(">I", b[4:8])[0]
    m["moov_bytes"] = moov[1] if moov else None
    m["moov_offset"] = moov[0] if moov else None
    m["sidx_bytes"] = sidx[1] if sidx else None
    m["ftyp_moov_sidx_end"] = (sidx[0] + sidx[1]) if sidx else ((moov[0] + moov[1]) if moov else None)
    m["mdat_offset"] = mdat[0] if mdat else None
    if sidx:
        si = parse_sidx(d, sidx[0], sidx[1])
        m["sidx_version"] = si["version"]
        m["sidx_timescale"] = si["timescale"]
        m["sidx_entries"] = len(si["entries"])
        m["sidx_first_entry_bytes"] = si["entries"][0][0] if si["entries"] else 0
        m["sidx_last_duration"] = si["entries"][-1][1] if si["entries"] else 0
        m["sidx_sum_duration"] = sum(e[1] for e in si["entries"])
        m["sidx_first_duration"] = si["entries"][0][1] if si["entries"] else 0
    return m


def parse_hls(directory):
    pl = os.path.join(directory, "hls.m3u8")
    media = os.path.join(directory, "hls.mp4")
    text = open(pl).read()
    lines = text.splitlines()
    map_len = map_off = None
    segments = []
    seg_len = seg_off = None
    seg_dur = None
    for line in lines:
        if line.startswith("#EXT-X-MAP:"):
            import re
            mm = re.search(r'BYTERANGE="(\d+)@(\d+)"', line)
            if mm:
                map_len, map_off = int(mm.group(1)), int(mm.group(2))
        elif line.startswith("#EXTINF:"):
            seg_dur = float(line.split(":", 1)[1].split(",")[0])
        elif line.startswith("#EXT-X-BYTERANGE:"):
            rng = line.split(":", 1)[1]
            ln, of = rng.split("@")
            seg_len, seg_off = int(ln), int(of)
        elif line and not line.startswith("#"):
            if seg_len is not None:
                segments.append({"len": seg_len, "off": seg_off, "dur": seg_dur})
                seg_len = seg_off = seg_dur = None
    m = {
        "playlist_bytes": os.path.getsize(pl),
        "media_bytes": os.path.getsize(media),
        "map_bytes": map_len,
        "map_offset": map_off,
        "segment_count": len(segments),
        "first_segment_bytes": segments[0]["len"] if segments else None,
        "first_segment_offset": segments[0]["off"] if segments else None,
        "first_segment_duration": segments[0]["dur"] if segments else None,
        "last_segment_duration": segments[-1]["dur"] if segments else None,
        "sum_duration": sum(s["dur"] or 0 for s in segments),
    }
    return m


def streamhash(path):
    p = subprocess.run(FFMPEG + ["-v", "error", "-i", path, "-map", "0:a:0", "-c", "copy",
                                 "-f", "streamhash", "-hash", "sha256", "-"],
                       check=True, capture_output=True, text=True)
    return p.stdout.strip()


def pcm_decode(path):
    p = subprocess.run(FFMPEG + ["-v", "error", "-i", path, "-map", "0:a:0",
                                 "-f", "s16le", "-ac", "2", "-"],
                       check=True, capture_output=True)
    return p.stdout


def probe(path):
    p = run(FFPROBE + ["-v", "error", "-show_entries",
                       "format=duration,start_time,size,format_name:stream=codec_name,codec_tag_string,sample_rate,channels,start_time,duration,nb_frames",
                       "-of", "json", path], capture_output=True, text=True)
    return json.loads(p.stdout)


def main():
    src, outroot, setid = sys.argv[1], sys.argv[2], sys.argv[3]
    want = set(sys.argv[4:]) if len(sys.argv) > 4 else set("ABCDEF")
    outdir = os.path.join(outroot, setid)
    os.makedirs(outdir, exist_ok=True)
    metrics_path = os.path.join(outroot, "step1_metrics.json")
    allm = json.load(open(metrics_path)) if os.path.exists(metrics_path) else {}
    m = allm.get(setid, {"set": setid, "source": src, "variants": {}})

    t0 = time.perf_counter()
    packets, packet_offsets, pages, head = parse_ogg(src)
    parse_ms = (time.perf_counter() - t0) * 1000
    pre_skip = struct.unpack("<H", head[10:12])[0]
    audio = packets[2:]
    total_frames = len(audio) * 960
    m["ogg"] = {
        "packets": len(audio),
        "pre_skip": pre_skip,
        "total_frames": total_frames,
        "valid_frames": total_frames - pre_skip,
        "valid_seconds": (total_frames - pre_skip) / 48000,
        "parse_ms": round(parse_ms, 1),
        "header_pages_bytes": pages[2]["payload"] - pages[0]["offset"],
        "first_audio_packet_offset": packet_offsets[2],
        "first_6s_packet_bytes": sum(len(p) for p in audio[:300]),
        "max_packet_bytes": max(len(p) for p in audio),
        "min_packet_bytes": min(len(p) for p in audio),
    }

    # A: copy baseline
    if "A" in want:
        dst = os.path.join(outdir, "A_ogg.ogg")
        t = time.perf_counter()
        shutil.copyfile(src, dst)
        dt = (time.perf_counter() - t) * 1000
        m["variants"]["A"] = {"file": "A_ogg.ogg", "format": "Ogg Opus (baseline)", "make_ms": round(dt, 1),
                              "size": os.path.getsize(dst),
                              "index_bytes": None,
                              "first_audio_bytes": m["ogg"]["first_6s_packet_bytes"],
                              "bytes_before_start": None,
                              "note": "no index; theoretical header+first 6s only, AVPlayer range behavior measured in Step 2"}

    # B: progressive MP4 moov at front
    if "B" in want:
        dst = os.path.join(outdir, "B_mp4.mp4")
        dt, _ = timed(FFMPEG + ["-v", "error", "-y", "-i", src, "-map", "0:a:0", "-c", "copy",
                                "-movflags", "+faststart", dst])
        d = open(dst, "rb").read()
        mm = parse_mp4_metrics(d, dst)
        m["variants"]["B"] = {"file": "B_mp4.mp4", "format": "MP4 progressive faststart",
                              "make_ms": round(dt * 1000, 1), "size": os.path.getsize(dst),
                              "mp4": mm,
                              "index_bytes": mm["mdat_offset"],
                              "first_audio_bytes": mm.get("first_300_packet_bytes"),
                              "bytes_before_start": (mm["mdat_offset"] or 0) + mm.get("first_300_packet_bytes", 0)}

    # C: fragmented MP4, sidx, 6 s fragments
    if "C" in want or "F" in want:
        dstc = os.path.join(outdir, "C_fmp4_6s.mp4")
        dt, _ = timed(FFMPEG + ["-v", "error", "-y", "-i", src, "-map", "0:a:0", "-c", "copy",
                                "-frag_duration", "6000000",
                                "-movflags", "empty_moov+default_base_moof+global_sidx+skip_trailer",
                                dstc])
        dc = open(dstc, "rb").read()
        mm = parse_mp4_metrics(dc, dstc)
        if "C" in want:
            m["variants"]["C"] = {"file": "C_fmp4_6s.mp4", "format": "fMP4 sidx 6s",
                                  "make_ms": round(dt * 1000, 1), "size": os.path.getsize(dstc),
                                  "mp4": mm,
                                  "index_bytes": mm["ftyp_moov_sidx_end"],
                                  "first_audio_bytes": mm.get("sidx_first_entry_bytes"),
                                  "bytes_before_start": mm["ftyp_moov_sidx_end"] + mm.get("sidx_first_entry_bytes", 0)}
        if "F" in want:
            # Rebuild sidx grouping 10 consecutive 6s fragments per entry (smaller index)
            dm = bytearray(dc)
            sidx = next(x for x in mp4_boxes(dm) if x[2] == "sidx")
            so, ss, _, shdr, _ = sidx
            si = parse_sidx(dm, so, ss)
            entries = si["entries"]
            group = 10
            new_entries = []
            for i in range(0, len(entries), group):
                chunk = entries[i:i + group]
                ref_size = sum(e[0] for e in chunk)
                dur = sum(e[1] for e in chunk)
                flags = chunk[0][2]
                new_entries.append((ref_size, dur, flags))
            payload = bytearray()
            payload += struct.pack(">I", (1 << 24) | 0)  # version 1 flags 0
            payload += struct.pack(">II", 1, si["timescale"])
            payload += struct.pack(">QQ", si["ept"], si["first_offset"])
            payload += struct.pack(">HH", 0, len(new_entries))
            for ref_size, dur, flags in new_entries:
                payload += struct.pack(">III", ref_size, dur, flags)
            new_sidx = struct.pack(">I4s", 8 + len(payload), b"sidx") + bytes(payload)
            new_d = bytes(dm[:so]) + new_sidx + bytes(dm[so + ss:])
            dstf = os.path.join(outdir, "F_fmp4_sidx_group10.mp4")
            open(dstf, "wb").write(new_d)
            mmf = parse_mp4_metrics(new_d, dstf)
            m["variants"]["F"] = {"file": "F_fmp4_sidx_group10.mp4",
                                  "format": "fMP4 sidx grouped 10x6s (=60s refs), 6s fragments",
                                  "make_ms": None, "size": os.path.getsize(dstf),
                                  "mp4": mmf,
                                  "index_bytes": mmf["ftyp_moov_sidx_end"],
                                  "first_audio_bytes": mm["sidx_first_entry_bytes"],
                                  "bytes_before_start": mmf["ftyp_moov_sidx_end"] + mm.get("sidx_first_entry_bytes", 0),
                                  "note": "bytes_before_start assumes AVPlayer can jump to a 6s fragment inside a 60s sidx reference"}

    # D: CAF built from packets
    if "D" in want:
        t = time.perf_counter()
        caf, pakt_total, data_off = build_caf(packets, head, pre_skip, frames_per_packet=0)
        dst = os.path.join(outdir, "D_caf.caf")
        open(dst, "wb").write(caf)
        dt = time.perf_counter() - t
        m["variants"]["D"] = {"file": "D_caf.caf", "format": "CAF Opus (kuki OpusHead + pakt, variable frames)",
                              "make_ms": round((dt + parse_ms / 1000) * 1000, 1), "size": os.path.getsize(dst),
                              "index_bytes": data_off,
                              "pakt_bytes": pakt_total,
                              "first_audio_bytes": m["ogg"]["first_6s_packet_bytes"],
                              "bytes_before_start": data_off + m["ogg"]["first_6s_packet_bytes"]}

    # E: HLS byte ranges single_file fmp4, 6 s segments
    if "E" in want:
        hdir = os.path.join(outdir, "hls")
        os.makedirs(hdir, exist_ok=True)
        dt, _ = timed(FFMPEG + ["-v", "error", "-y", "-i", src, "-map", "0:a:0", "-c", "copy",
                                "-f", "hls", "-hls_time", "6", "-hls_playlist_type", "vod",
                                "-hls_segment_type", "fmp4", "-hls_flags", "single_file",
                                "-hls_segment_filename", os.path.join(hdir, "hls.mp4"),
                                os.path.join(hdir, "hls.m3u8")])
        hm = parse_hls(hdir)
        m["variants"]["E"] = {"file": "hls/hls.m3u8+hls/hls.mp4", "format": "HLS byte ranges of one fMP4, 6s segments",
                              "make_ms": round(dt * 1000, 1),
                              "size": hm["media_bytes"],
                              "size_total": hm["media_bytes"] + hm["playlist_bytes"],
                              "hls": hm,
                              "index_bytes": hm["playlist_bytes"] + hm["map_bytes"],
                              "first_audio_bytes": hm["first_segment_bytes"],
                              "bytes_before_start": hm["playlist_bytes"] + hm["map_bytes"] + hm["first_segment_bytes"]}

    # Verification hashes and probe for all variants present
    src_hash = m.get("packet_hash")
    if src_hash is None:
        src_hash = streamhash(src)
        m["packet_hash"] = src_hash
    for k, v in m["variants"].items():
        if "packet_hash" in v:
            continue
        path_hash = os.path.join(outdir, "hls", "hls.mp4") if k == "E" else os.path.join(outdir, v["file"])
        try:
            v["packet_hash"] = streamhash(path_hash)
            v["packet_hash_matches"] = (v["packet_hash"] == src_hash)
        except subprocess.CalledProcessError as e:
            v["packet_hash_error"] = (e.stderr.decode()[-500:] if e.stderr else str(e))
        try:
            v["ffprobe"] = probe(path_hash)
        except Exception as e:
            v["probe_error"] = str(e)

    m["checked_at"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    allm[setid] = m
    json.dump(allm, open(metrics_path, "w"), indent=2)
    print(json.dumps({k: {kk: vv for kk, vv in v.items() if kk not in ("ffprobe", "mp4", "hls")}
                      for k, v in m["variants"].items()}, indent=2))


if __name__ == "__main__":
    main()
