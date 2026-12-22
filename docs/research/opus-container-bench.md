# Orbis container-seek benchmark

Date: 2026-12-21. Host: Vanta (Linux) for Step 1; macOS 27.3.1 for Steps 2–3 through `factory lease run` (iOS simulator was not run).

Evidence classes: **measured** on Vanta unless a section says otherwise. Inputs: `66cd3d46-c7b5-41f8-832d-ec061a8761c7.ogg` (3.5 h), `8940b962-d52f-4586-8bf0-d2683fa5a6fd.ogg` (2.6 h, the 51.5 s start) and `ac32593a-9a3e-407f-bfcf-acaac5ee3c39.ogg` (smallest, 19 s), read only from `~/Developer/orbis-service-data/audio/`. Outputs: `~/.cache/agent-scratch/orbis-format/` only. Harness: `scripts/opus-format-bench.py` (on branch `perf/opus-container-startup-bench`), plus the Step 2 files committed with it.

## Step 1 — remux variants, packet identity, sizes and index cost (measured)

All variants are made from the same Ogg Opus packets with `-c copy` (ffmpeg 7.1.5, `nice -n 19`, one at a time). CAF is written directly from the Ogg packets (OpusHead kuki, pakt with sizes and frame counts, data packets). HLS is ffmpeg's `-f hls -hls_segment_type fmp4 -hls_flags single_file` (6 s byte-range segments in one fMP4). F is C with the global `sidx` rewritten to one entry per 10 consecutive 6 s fragments (60 s references); the 6 s moof/mdat fragments themselves are untouched.

Packet proof: `ffmpeg -i <file> -map 0:a:0 -c copy -f streamhash -hash sha256 -` gives the identical packet SHA-256 for source and every variant on all three Sets:

| Set | Opus packets | packet SHA-256 (source = every variant) | OpusHead pre-skip | valid frames | valid duration |
| --- | --: | --- | --: | --: | --: |
| 66cd3d46 (3.5 h) | 638,301 | `e3e99833ce0ff03d4923a9d6f43cd5365b0e0f5deb709067a6663f54cbac6b1f` | 312 samples (6.5 ms) | 612,768,648 | 12766.0135 s |
| 8940b962 (2.6 h) | 474,634 | `a3668dfdcb82761ab3f850dc3b2933acbadf93a36b33762d60d1f26e6e89bc10` | 312 samples (6.5 ms) | 455,648,328 | 9492.6735 s |
| ac32593a (smallest) | 951 | `4aa4ce841d4ddd9d33b680a93db320e4f62c240b53fd90673440277f17083e46` | 312 samples (6.5 ms) | 912,648 | 19.0135 s |

Start trim / duration by container:

- A Ogg: OpusHead pre_skip 312; ffprobe reports start_time 0.0075 and duration total_frames/48000 (e.g. 19.0275 s on the smallest) while the decoded valid audio is 19.0135 s.
- B MP4: `dOps` pre_skip 312 and `elst` media_time 312; ffprobe duration 19.013 s (valid duration, rounded by the 1 ms movie timescale).
- C and F fMP4: `dOps` pre_skip 312, no edit list; sidx duration sum = total_frames (includes the 6.5 ms pre-skip; ffprobe 19.020 s).
- D CAF: `kuki` = exact OpusHead (pre_skip 312); pakt priming = 312, valid frames = total_frames − 312. (ffmpeg 7.1.5's CAF demuxer ignores pakt priming and reports 19.020 s / decodes the 312 priming samples; CoreAudio is tested in Step 2.)
- E HLS: init `dOps` pre_skip 312; playlist durations sum to total_frames/48000 (19.020 s).

Sizes and bytes before start (theoretical structural minimum: index bytes plus the first 6 s of audio, i.e. one fragment/segment; A has no index so no bounded figure):

| Set / variant | File size (bytes) | Index bytes | First 6 s audio bytes | Bytes before start | Make time (ms, busy host, nice 19) |
| --- | --: | --: | --: | --: | --: |
| 66cd3d46 A Ogg | 203,801,446 | none (header pages 249) | 92,454 | unbounded (no index) | 172 (copy) |
| 66cd3d46 B MP4 faststart | 204,759,518 | 2,557,023 | 92,454 | 2,649,477 | 4,252 |
| 66cd3d46 C fMP4 sidx 6 s | 205,011,764 | 26,249 | 93,762 | 120,011 | 6,159 |
| 66cd3d46 D CAF | 204,754,600 | 2,552,113 | 92,454 | 2,644,567 | 4,464 |
| 66cd3d46 E HLS 6 s byte ranges | 205,096,880 (+125,192 playlist = 205,222,072) | 125,901 (playlist 125,192 + init 709) | 93,814 | 219,715 | 3,981 |
| 66cd3d46 F fMP4 sidx grouped 60 s refs | 204,988,784 | 3,269 | 93,762 | 97,031* | 8,269 (C + rewrite) |
| 8940b962 A Ogg | 116,794,174 | none (header pages 231) | 76,971 | unbounded (no index) | 197 (copy) |
| 8940b962 B MP4 faststart | 117,879,997 | 1,901,079 | 76,971 | 1,978,050 | 35,162 |
| 8940b962 C fMP4 sidx 6 s | 118,068,119 | 19,709 | 78,279 | 97,988 | 18,179 |
| 8940b962 D CAF | 117,877,581 | 1,898,671 | 76,971 | 1,975,642 | 6,019 |
| 8940b962 E HLS 6 s byte ranges | 118,131,435 (+92,063 playlist = 118,223,498) | 92,772 (playlist 92,063 + init 709) | 78,331 | 171,103 | 24,292 |
| 8940b962 F fMP4 sidx grouped 60 s refs | 118,051,031 | 2,621 | 78,279 | 80,900* | 19,181 (C + rewrite) |
| ac32593a A Ogg | 247,109 | none (header pages 241) | 76,655 | unbounded (no index) | 0.5 (copy) |
| ac32593a B MP4 faststart | 249,798 | 4,587 | 76,655 | 81,242 | 505 |
| ac32593a C fMP4 sidx 6 s | 250,200 | 761 | 77,963 | 78,724 | 388 |
| ac32593a D CAF | 249,141 | 3,938 | 76,655 | 80,593 | 5.1 |
| ac32593a E HLS 6 s byte ranges | 250,356 (+376 playlist = 250,732) | 1,085 (playlist 376 + init 709) | 78,015 | 79,100 | 434 |
| ac32593a F fMP4 sidx grouped 60 s refs | 250,164 | 725 | 77,963 | 78,688* | 388 (C + rewrite) |

\* F assumes AVPlayer can jump into a 6 s fragment that sits inside a 60 s sidx reference. Whether AVPlayer does that (or fetches the whole 60 s reference) is what Step 2 measures. B/D index size scales with one entry per 20 ms packet (638,301 packets on the 3.5 h Set); C sidx scales with 6 s fragments (2,128); F with 60 s references (213); E playlist scales with 6 s segments (2,128 lines, ~59 bytes each).

No variant is at least 10x better than Ogg yet in Step 1 for bytes: that depends on Step 2's measured bytes before sound (Ogg has no index and AVPlayer reads far more than the structural minimum), not the static table above.

## Step 2 — measured Mac AVPlayer matrix (real AVPlayer, loopback test server)

Run: detached Mac lease `--needs xcode` on macOS 27.3.1 (Build 26C91), tag `macos`. Test Set: `8940b962-d52f-4586-8bf0-d2683fa5a6fd` (2.6 h, the 51.5 s production start); other two Sets were not put through the Swift matrix. Total rows written: **669** — 33 probe (1 run each, 5 s timeout, stopped at 75 s budget), 496 full stream, 140 local-floor. The probe gate passed (33 rows: 21 ok, 12 timeout_ready, all sequential).

Harness caveat (measured): batch execution hit a per-host connection limit on the Mac. **180 full stream rows ran in batches** (78 ok, 101 timeout_ready, 1 failed_ready) and are **excluded from every statistic below**; 101 of those batched timeouts sent only `bytes=0-1` (or 2 bytes total) and never became ready. In addition, the first run of each phase-3 task is issued alone in code, but in the affected cell `A wifi 0` run 6 alone also timed out after 2 bytes (runs 19-20 then waited ~5.9 s and played); treat `A wifi 0` runs 6-20 as harness-limited. The clean `A wifi 0` repeats are runs 1-5 only (all ~200 ms). Every row in `opus-container-bench-results.jsonl` carries `batched: true|false` and `variantFormat`; batching was reconstructed from the task schedule (first run sequential; remaining runs batched only when the first run was not ok or took >3000 ms; batches up to 12). Control HTTP calls were outside the timed interval; player volume was 0 and muted; `automaticallyWaitsToMinimizeStalling` stayed true and `play()` is the same call as `AVPlayerEngine`.

### Sequential full-matrix rows only (batched rows excluded)

Columns: sequential rows `n`; `ok/to`; open→first-moving **total** median / p90 / worst (ms, ok rows only); bytes before sound median; requests before sound median; `batched` rows excluded for that cell. Landing error is max |landed − asked| ms across sequential ok rows. Full raw rows (including batched) are in `opus-container-bench-results.jsonl` beside this report.

| Variant | Profile | Pos | n seq | ok/to | total med / p90 / worst ms | bytes med | reqs med | land err max ms | batched excluded |
| --- | --- | --: | --: | --: | --- | --: | --: | --: | --: |
| A Ogg (baseline) | wifi | 0 | 6 | 5/1 | 199 / 203 / 203 | 1966082 | 2.0 | 6.9 | 14 |
| A Ogg (baseline) | wifi | 0.5 | 20 | 20/0 | 246 / 262 / 280 | 2359298 | 3.0 | 4.7 | 0 |
| A Ogg (baseline) | wifi | 0.95 | 20 | 20/0 | 245 / 267 / 279 | 2162690 | 3.0 | 9.2 | 0 |
| A Ogg (baseline) | lte | 0 | 5 | 5/0 | 513 / 515 / 515 | 475002 | 2.0 | 5.6 | 0 |
| A Ogg (baseline) | lte | 0.5 | 5 | 5/0 | 615 / 621 / 621 | 525002 | 3.0 | 6.8 | 0 |
| A Ogg (baseline) | lte | 0.95 | 5 | 5/0 | 796 / 822 / 822 | 621168 | 3.0 | 2.0 | 0 |
| A Ogg (baseline) | poor | 0 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| A Ogg (baseline) | poor | 0.5 | 5 | 5/0 | 1655 / 2027 / 2027 | 217502 | 3.0 | 3.4 | 0 |
| A Ogg (baseline) | poor | 0.95 | 5 | 5/0 | 1205 / 1229 / 1229 | 131252 | 3.0 | 1.8 | 0 |
| B progressive MP4 | wifi | 0 | 20 | 20/0 | 949 / 972 / 988 | 10747906 | 4.0 | 5.0 | 0 |
| B progressive MP4 | wifi | 0.5 | 20 | 20/0 | 436 / 490 / 522 | 3997698 | 6.0 | 5.6 | 0 |
| B progressive MP4 | wifi | 0.95 | 20 | 20/0 | 951 / 971 / 1000 | 9876671 | 5.0 | 3.0 | 0 |
| B progressive MP4 | lte | 0 | 1 | 1/0 | 3200 / 3200 / 3200 | 3675002 | 4.0 | 2.2 | 4 |
| B progressive MP4 | lte | 0.5 | 5 | 5/0 | 1951 / 1957 / 1957 | 2025002 | 6.0 | 3.4 | 0 |
| B progressive MP4 | lte | 0.95 | 1 | 1/0 | 3032 / 3032 / 3032 | 3400002 | 5.0 | 0.3 | 4 |
| B progressive MP4 | poor | 0 | 1 | 1/0 | 17157 / 17157 / 17157 | 3086252 | 4.0 | 2.1 | 4 |
| B progressive MP4 | poor | 0.5 | 1 | 1/0 | 11124 / 11124 / 11124 | 1942502 | 6.0 | 3.5 | 4 |
| B progressive MP4 | poor | 0.95 | 1 | 1/0 | 18423 / 18423 / 18423 | 3187502 | 5.0 | 1.1 | 4 |
| C fMP4 6s + sidx | wifi | 0 | 2 | 2/0 | 9738 / 9750 / 9750 | 120755097 | 3.0 | 2.9 | 18 |
| C fMP4 6s + sidx | wifi | 0.5 | 2 | 2/0 | 10247 / 10262 / 10262 | 126915481 | 4.0 | 2.4 | 18 |
| C fMP4 6s + sidx | wifi | 0.95 | 2 | 2/0 | 9734 / 9750 / 9750 | 119870361 | 7.5 | 1.9 | 18 |
| C fMP4 6s + sidx | lte | 0 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| C fMP4 6s + sidx | lte | 0.5 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| C fMP4 6s + sidx | lte | 0.95 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| C fMP4 6s + sidx | poor | 0 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| C fMP4 6s + sidx | poor | 0.5 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| C fMP4 6s + sidx | poor | 0.95 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| D CAF | wifi | 0 | 20 | 20/0 | 459 / 477 / 488 | 4090964 | 6.0 | 4.0 | 0 |
| D CAF | wifi | 0.5 | 20 | 20/0 | 536 / 559 / 560 | 4615252 | 7.0 | 4.9 | 0 |
| D CAF | wifi | 0.95 | 16 | 16/0 | 538 / 572 / 5099 | 4746324 | 7.0 | 1.9 | 4 |
| D CAF | lte | 0 | 1 | 1/0 | 7419 / 7419 / 7419 | 2287740 | 6.0 | 1.9 | 4 |
| D CAF | lte | 0.5 | 5 | 5/0 | 2656 / 2729 / 2729 | 2687740 | 7.0 | 4.2 | 0 |
| D CAF | lte | 0.95 | 5 | 5/0 | 2605 / 2631 / 2631 | 2687740 | 7.0 | 1.4 | 0 |
| D CAF | poor | 0 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| D CAF | poor | 0.5 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| D CAF | poor | 0.95 | 1 | 1/0 | 12895 / 12895 / 12895 | 2051363 | 7.0 | 1.4 | 4 |
| E HLS byte ranges | wifi | 0 | 20 | 20/0 | 188 / 198 / 204 | 579460 | 8.0 | 7.0 | 0 |
| E HLS byte ranges | wifi | 0.5 | 20 | 20/0 | 300 / 307 / 314 | 827014 | 13.0 | 7.8 | 0 |
| E HLS byte ranges | wifi | 0.95 | 20 | 20/0 | 301 / 318 / 325 | 900143 | 13.0 | 3.8 | 0 |
| E HLS byte ranges | lte | 0 | 5 | 5/0 | 431 / 501 / 501 | 313166 | 4.0 | 3.3 | 0 |
| E HLS byte ranges | lte | 0.5 | 5 | 5/0 | 920 / 957 / 957 | 597170 | 9.0 | 2.5 | 0 |
| E HLS byte ranges | lte | 0.95 | 5 | 5/0 | 966 / 992 / 992 | 633130 | 9.0 | 2.0 | 0 |
| E HLS byte ranges | poor | 0 | 5 | 5/0 | 1810 / 1897 / 1897 | 263166 | 4.0 | 3.3 | 0 |
| E HLS byte ranges | poor | 0.5 | 1 | 1/0 | 4051 / 4051 / 4051 | 547170 | 9.0 | 1.2 | 4 |
| E HLS byte ranges | poor | 0.95 | 1 | 1/0 | 4087 / 4087 / 4087 | 583130 | 9.0 | 0.7 | 4 |
| F fMP4 6s, grouped sidx | wifi | 0 | 2 | 2/0 | 9786 / 9803 / 9803 | 121196761 | 4.0 | 2.9 | 4 |
| F fMP4 6s, grouped sidx | wifi | 0.5 | 1 | 1/0 | 10283 / 10283 / 10283 | 127160537 | 5.0 | 1.5 | 4 |
| F fMP4 6s, grouped sidx | wifi | 0.95 | 1 | 1/0 | 9774 / 9774 / 9774 | 120017113 | 8.0 | 0.1 | 4 |
| F fMP4 6s, grouped sidx | lte | 0 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| F fMP4 6s, grouped sidx | lte | 0.5 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| F fMP4 6s, grouped sidx | lte | 0.95 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| F fMP4 6s, grouped sidx | poor | 0 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| F fMP4 6s, grouped sidx | poor | 0.5 | 1 | 0/1 | — / — / — | — | — | — | 4 |
| F fMP4 6s, grouped sidx | poor | 0.95 | 1 | 0/1 | — / — / — | — | — | — | 4 |

Selected timeout detail: C/F on LTE and poor LTE sequential runs timed out at 15 s after receiving up to 12.0–18.6 MB (C LTE 0.95: 18.6 MB; F LTE all positions: 18.5 MB) or only 2 bytes in the harness-limited cells. B poor sequential runs succeeded only after 11.1–18.4 s and 1.94–3.19 MB. D poor sequential: timeouts at 0 %/50 %, one ok at 95 % (12.9 s, 2.05 MB).

### Local-file floor (no network, prepared and paused at the asked position, then play)

Only C and F completed floor runs before the 180 s floor budget; E local `file://` playlist never became ready (20 × 8 s timeout_ready) and B/D/A were not reached. Floor rows are sequential (single-player batches).

| Variant | Pos | n ok | play→moving med / p90 / worst ms | ready med / p90 / worst ms | open→moving med / p90 / worst ms | landed err max ms |
| --- | --: | --: | --- | --- | --- | --: |
| C fMP4 6s + sidx | 0 | 20 | 107 / 110 / 117 | 47.7 / 50.3 / 158 | 159 / 161 / 277 | 3.4 |
| C fMP4 6s + sidx | 0.5 | 20 | 107 / 110 / 111 | 48.6 / 52.2 / 65.9 | 159 / 161 / 170 | 3.4 |
| C fMP4 6s + sidx | 0.95 | 20 | 108 / 110 / 111 | 48.6 / 55.2 / 63.3 | 159 / 161 / 171 | 2.0 |
| F fMP4 6s, grouped sidx | 0 | 20 | 108 / 110 / 111 | 48.1 / 50.7 / 66.9 | 159 / 160 / 170 | 3.4 |
| F fMP4 6s, grouped sidx | 0.5 | 20 | 108 / 111 / 184 | 48.8 / 57.6 / 150 | 160 / 169 / 254 | 78.6 |
| F fMP4 6s, grouped sidx | 0.95 | 20 | 108 / 109 / 110 | 48.2 / 54.1 / 55.5 | 159 / 161 / 161 | 2.2 |

E local floor result: 20 runs, all `timeout_ready` at 8 s; a `file://` `.m3u8` does not open in AVPlayer here (remote HLS did). C/F local floor shows what macOS costs with no network at all: about **107 ms median play→moving** (p90 ~110 ms; one F outlier 184 ms), ready ~48 ms, open→moving ~159 ms.

### Landing content check (sequential ok rows)

`scripts/opus-format-verify-landing.py` decoded a 0.25 s piece at the representative landed time from each variant and the Ogg source (1 s preroll to settle the Opus decoder): **18/18 combos exact PCM after alignment** — A/B offset 0 samples; C/D/E/F offset 312 samples (6.50 ms) at 50 %/95 % and 112–140 samples near 0 (container timeline includes the 6.5 ms pre-skip; ffmpeg decode). Player-reported landing error max was 9.2 ms across sequential ok rows. So what played at the landing point matched the source at that musical time; the small pre-skip offset is the same as the container metadata documented in Step 1.

### What the sequential rows say

- **A Ogg (baseline)**: WiFi 0.20–0.28 s and 1.96–2.75 MB before sound; LTE 0.51–0.82 s and 0.48–0.65 MB; poor LTE 1.2–2.0 s and 0.13–0.22 MB where sequential runs exist. `A wifi 0` clean runs 1–5 are 196–203 ms; runs 6–20 are harness-limited (see above).
- **E HLS byte ranges**: WiFi 0.19–0.32 s and 0.58–0.90 MB; LTE 0.43–0.99 s and 0.31–0.63 MB; poor LTE 1.81 s at 0 % (n=5) and one sequential sample 4.05/4.09 s at 50/95 % (0.55–0.58 MB). This is the only container that in sequential rows matches or beats Ogg on time and uses fewer bytes on WiFi/LTE; it is still only a local Mac server, not an iPhone on cellular, and its poor-LTE median rests on n=1 sequential at 50/95 % (the other 4 runs were batched).
- **B progressive MP4**: plays but reads 4.0–11.3 MB on WiFi (0.44–1.00 s), 2.0–4.0 MB on LTE (1.95–3.20 s), and 1.9–3.2 MB on poor LTE (11.1–18.4 s); index + read-ahead outweigh Ogg.
- **C/F fragmented MP4 with sidx**: **fail as remote progressive files**. AVPlayer does not use the 26 KB sidx as a streaming index; on WiFi it becomes ready after reading the whole file (120–127 MB, ~9.7–10.3 s), and on LTE/poor it times out after reading 12–19 MB. Step 1's 98 KB structural minimum did not hold in AVPlayer. F's smaller 3 KB sidx made no difference.
- **D CAF**: plays in AVPlayer; WiFi 0.46–0.54 s reading 4.1–4.7 MB, LTE 2.6–7.4 s reading 2.3–2.7 MB; poor LTE mostly timeouts (one 95 % run 12.9 s, 2.05 MB). Its pakt index is almost as large as MP4's moov.
- **Batching/harness limit**: 180 full stream rows ran in concurrent batches and are flagged in the raw file; 101 were 2-byte timeouts. They are not used for any conclusion. The first single run after a batch in `A wifi 0` also stalled at 2 bytes, so that cell's phase-3 rows are also treated as suspect.

### Decision and limits

**No container change now; Ogg stays.** The Mac loopback run does not reproduce real iPhone cellular 8–51 s starts, and the one promising alternative (E HLS) needs real-device/cellular evidence before any server-side segment pipeline is justified. The read-through audio cache comes first, as `orbis-net/report.md` recommends. The bench branch does not merge.

**Still unproven:** real iPhone hardware (no iOS simulator or physical iPhone was run; macOS AVFoundation is the only engine tested), real cellular radio and Tailscale/Funnel paths, real network latency/loss, HLS/Opus on iPhone hardware (E was measured only on macOS), and long-run behavior beyond the 496/1080 full-matrix rows reached before the 18-minute budget. Batched rows are marked in the raw results and excluded.

**Raw data and harness:** `opus-container-bench-results.jsonl` (annotated rows with `batched` and `variantFormat`), `formats.json`, `preflight-E.m3u8`, `landing_check.json`, `xcodebuild-*.log`, `requests.jsonl` are in `~/.cache/agent-scratch/orbis-format/runs/macos-session/`; the scratch report is `~/.cache/agent-scratch/orbis-format/report.md`. Harness scripts are committed on `perf/opus-container-startup-bench`.
