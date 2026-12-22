#!/bin/sh
# One Mac lease session for the Opus container benchmark:
#   1. probe (1 run for every variant/profile/position on the primary Set),
#   2. local-file floor (best variant candidates; all variants are tried),
#   3. full matrix (20 runs for every variant/profile/position on the primary Set).
# Results are appended row by row to "$LEASE_OUT/results.jsonl" while the tests run.
#
# Configuration comes in the environment (inline in the detached lease command):
#   ORBIS_FORMAT_VARIANTS_URL   static host with manifest.txt and <set>/<file>
#   ORBIS_FORMAT_PLATFORM       macos (default) or simulator
#   ORBIS_FORMAT_TAG            label in every result row (default: platform)
#   ORBIS_FORMAT_SETS           Sets to download and run (default 8940b962)
#   ORBIS_FORMAT_VARIANTS       variants for download/probe/full (default A,B,C,D,E,F)
#   ORBIS_FORMAT_PROBE_BUDGET   seconds (default 75)
#   ORBIS_FORMAT_FLOOR_BUDGET   seconds (default 180)
#   ORBIS_FORMAT_FULL_BUDGET    seconds (default 1080)
#   ORBIS_FORMAT_FULL_TIMEOUT   per-run timeout seconds (default 15)
# The probe is a real gate: if none of its rows is ok, the session stops there.
set -eu

platform=${ORBIS_FORMAT_PLATFORM:-macos}
tag=${ORBIS_FORMAT_TAG:-$platform}
sets=${ORBIS_FORMAT_SETS:-8940b962}
variants_list=${ORBIS_FORMAT_VARIANTS:-A,B,C,D,E,F}
floor_order=${ORBIS_FORMAT_FLOOR_ORDER:-C,F,E,B,D,A}
probe_budget=${ORBIS_FORMAT_PROBE_BUDGET:-75}
floor_budget=${ORBIS_FORMAT_FLOOR_BUDGET:-180}
full_budget=${ORBIS_FORMAT_FULL_BUDGET:-1080}
full_timeout=${ORBIS_FORMAT_FULL_TIMEOUT:-15}
export ORBIS_FORMAT_PARALLEL=${ORBIS_FORMAT_PARALLEL:-12}
export ORBIS_FORMAT_PARALLEL_THRESHOLD=${ORBIS_FORMAT_PARALLEL_THRESHOLD:-3000}

out=${LEASE_OUT:-$PWD/bench-out}
mkdir -p "$out"
work=$(mktemp -d "${TMPDIR:-/tmp}/orbis-format-session.XXXXXX")
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT INT TERM

variants=${ORBIS_FORMAT_VARIANTS_DIR:-$work/variants}
if [ -z "${ORBIS_FORMAT_VARIANTS_DIR:-}" ]; then
  base=${ORBIS_FORMAT_VARIANTS_URL:?set ORBIS_FORMAT_VARIANTS_URL or ORBIS_FORMAT_VARIANTS_DIR}
  mkdir -p "$variants"
  curl -fsSL --retry 3 "$base/manifest.txt" -o "$work/manifest.txt"
  : > "$work/download-list"
  while read -r variant set rel; do
    [ -n "$rel" ] || continue
    keep_set=0
    old_ifs=$IFS
    IFS=,
    for token in $sets; do
      case "$set" in
        "$token"*) keep_set=1 ;;
      esac
    done
    IFS=$old_ifs
    keep_variant=0
    case ",$variants_list," in
      *",$variant,"*) keep_variant=1 ;;
    esac
    if [ "$keep_set" = 1 ] && [ "$keep_variant" = 1 ]; then
      printf '%s %s\n' "$set" "$rel" >> "$work/download-list"
    fi
  done < "$work/manifest.txt"
  cat "$work/download-list"
  xargs -P 4 -n 2 sh -c '
    variants=$1
    base=$2
    shift 2
    set=$1
    rel=$2
    mkdir -p "$variants/$set/$(dirname "$rel")"
    curl -fsSL --retry 3 "$base/$set/$rel" -o "$variants/$set/$rel"
  ' _ "$variants" "$base" < "$work/download-list"
fi

first_set=""
if [ -f "$work/download-list" ]; then
  first_set=$(awk 'NR == 1 { print $1 }' "$work/download-list")
else
  first_set=$(ls "$variants" 2>/dev/null | head -n 1 || true)
fi

# Format legend for the variant letters, written beside the rows.
cat > "$out/formats.json" <<'EOF'
{
  "A": "Ogg Opus (today's baseline)",
  "B": "progressive MP4, moov index at front",
  "C": "fragmented MP4 6s + global sidx",
  "D": "CAF Opus (kuki OpusHead + pakt)",
  "E": "HLS byte ranges over one fMP4, 6s segments",
  "F": "fragmented MP4 6s, sidx grouped 60s refs"
}
EOF

port_file=$work/port
node scripts/opus-format-server.mjs --root "$variants" --out-dir "$out" --port-file "$port_file" > "$work/server.log" 2>&1 &
server_pid=$!
tries=0
while [ ! -s "$port_file" ] && [ "$tries" -lt 100 ]; do
  sleep 0.1
  tries=$((tries + 1))
done
port=$(cat "$port_file" 2>/dev/null || true)
if [ -z "$port" ]; then
  cat "$work/server.log" >&2 || true
  echo "the variant server never started" >&2
  exit 1
fi
export ORBIS_FORMAT_SERVER="http://127.0.0.1:$port"

if [ -n "$first_set" ]; then
  playlist_url="http://127.0.0.1:$port/r/preflight/E/$first_set/hls.m3u8"
  if curl -fsS --max-time 10 "$playlist_url" -o "$work/preflight-E.m3u8" &&
    head -n 1 "$work/preflight-E.m3u8" | grep -q '#EXTM3U'; then
    echo "preflight E playlist ok: $playlist_url ($(wc -c < "$work/preflight-E.m3u8") bytes)"
    cp "$work/preflight-E.m3u8" "$out/preflight-E.m3u8"
  else
    echo "preflight E playlist FAILED: $playlist_url"
  fi
fi

cd apps/apple
xcodegen generate

run_stage() {
  stage=$1
  stage_tag=$2
  stage_runs=$3
  stage_sets=$4
  stage_variants=$5
  stage_profiles=$6
  stage_positions=$7
  stage_timeout=$8
  stage_budget=$9
  stage_work=${10}
  stage_floor=${11}
  export ORBIS_FORMAT_TAG="$stage_tag"
  export ORBIS_FORMAT_RUNS="$stage_runs"
  export ORBIS_FORMAT_SETS="$stage_sets"
  export ORBIS_FORMAT_VARIANTS="$stage_variants"
  export ORBIS_FORMAT_PROFILES="$stage_profiles"
  export ORBIS_FORMAT_POSITIONS="$stage_positions"
  export ORBIS_FORMAT_TIMEOUT="$stage_timeout"
  export ORBIS_FORMAT_BUDGET="$stage_budget"
  export ORBIS_FORMAT_WORK="$stage_work"
  export ORBIS_FORMAT_FLOOR_VARIANTS="$stage_floor"

  for name in $(env | sed -n 's/^\(TEST_RUNNER_ORBIS_FORMAT_[A-Z0-9_]*\)=.*/\1/p'); do
    unset "$name"
  done
  for name in $(env | sed -n 's/^\(ORBIS_FORMAT_[A-Z0-9_]*\)=.*/\1/p'); do
    eval "value=\${$name}"
    export "TEST_RUNNER_$name=$value"
  done

  log="$out/xcodebuild-$stage.log"
  set +e
  if [ "$platform" = "simulator" ]; then
    udid=${LEASE_SIMULATOR_UDID:?simulator lease needs LEASE_SIMULATOR_UDID}
    xcodebuild -project Orbis.xcodeproj -scheme Orbis \
      -destination "platform=iOS Simulator,id=$udid" \
      -derivedDataPath DerivedData CODE_SIGN_IDENTITY=- \
      -only-testing:OrbisTests/OpusContainerBenchTests test \
      > "$log" 2>&1
  else
    xcodebuild -project Orbis.xcodeproj -scheme Orbis \
      -destination "platform=macOS" \
      -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO \
      -only-testing:OrbisTests/OpusContainerBenchTests test \
      > "$log" 2>&1
  fi
  code=$?
  set -e
  tail -n 25 "$log" || true
  rows=0
  if [ -f "$out/results.jsonl" ]; then
    rows=$(wc -l < "$out/results.jsonl")
  fi
  echo "stage $stage exit=$code rows=$rows"
  return "$code"
}

echo "session: platform=$platform tag=$tag sets=$sets variants=$variants_list out=$out"
overall=0
if run_stage probe "${tag}-probe" 1 "$sets" "$variants_list" wifi,lte,poor 0,0.5,0.95 \
  5 "$probe_budget" stream ""; then
  :
else
  echo "probe xcodebuild failed; continuing to gate check"
  overall=1
fi
if grep "\"tag\":\"${tag}-probe\"" "$out/results.jsonl" 2>/dev/null | grep -q '"status":"ok"'; then
  echo "probe gate: at least one ok row"
else
  echo "probe gate: no ok row; stopping session before the full matrix"
  exit 2
fi

if run_stage full "$tag" 20 "$sets" "$variants_list" wifi,lte,poor 0,0.5,0.95 \
  "$full_timeout" "$full_budget" stream ""; then
  :
else
  echo "full matrix stage failed; continuing to floor"
  overall=1
fi
if run_stage floor "$tag" 20 "$sets" "$variants_list" wifi 0,0.5,0.95 \
  8 "$floor_budget" floor "$floor_order"; then
  :
else
  echo "floor stage failed"
  overall=1
fi
exit "$overall"
