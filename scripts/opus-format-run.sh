#!/bin/sh
# Runs one Opus container benchmark platform (macOS or iOS simulator) on a Mac host.
#
# Expects the checkout to contain the test harness, and either:
#   ORBIS_FORMAT_VARIANTS_URL=http://<host>:<port>  (manifest.txt plus the variant files), or
#   ORBIS_FORMAT_VARIANTS_DIR=/already/populated/variants
# Expects LEASE_OUT (set by factory lease run --out) or writes under ./bench-out.
# ORBIS_FORMAT_PLATFORM=macos|simulator selects xcodebuild's destination; a simulator needs
# LEASE_SIMULATOR_UDID from the lease.
set -eu

platform=${ORBIS_FORMAT_PLATFORM:-macos}
out=${LEASE_OUT:-$PWD/bench-out}
mkdir -p "$out"
work=$(mktemp -d "${TMPDIR:-/tmp}/orbis-format.XXXXXX")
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
  # Download only the Sets and variants this run may use, four connections at a time.
  # Manifest lines are: <variant> <set-id> <path relative to the set folder>.
  sets=${ORBIS_FORMAT_SETS:-66cd3d46,8940b962,ac32593a}
  want_variants="${ORBIS_FORMAT_VARIANTS:-A,B,C,D,E,F},${ORBIS_FORMAT_FLOOR_VARIANTS:-}"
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
    case ",$want_variants," in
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
if [ -z "${ORBIS_FORMAT_TAG:-}" ]; then
  export ORBIS_FORMAT_TAG="$platform"
fi
# xcodebuild passes TEST_RUNNER_ variables to the test runner with the prefix stripped.
for name in $(env | sed -n 's/^\(ORBIS_FORMAT_[A-Z0-9_]*\)=.*/\1/p'); do
  eval "value=\${$name}"
  export "TEST_RUNNER_$name=$value"
done

cd apps/apple
xcodegen generate
set +e
if [ "$platform" = "simulator" ]; then
  udid=${LEASE_SIMULATOR_UDID:?simulator lease needs LEASE_SIMULATOR_UDID}
  xcodebuild -project Orbis.xcodeproj -scheme Orbis \
    -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath DerivedData CODE_SIGN_IDENTITY=- \
    -only-testing:OrbisTests/OpusContainerBenchTests test \
    > "$out/xcodebuild.log" 2>&1
else
  xcodebuild -project Orbis.xcodeproj -scheme Orbis \
    -destination "platform=macOS" \
    -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO \
    -only-testing:OrbisTests/OpusContainerBenchTests test \
    > "$out/xcodebuild.log" 2>&1
fi
code=$?
set -e
tail -n 60 "$out/xcodebuild.log" || true
if [ -f "$out/results.jsonl" ]; then
  printf 'bench rows: '; wc -l < "$out/results.jsonl"
else
  printf 'bench rows: 0\n'
fi
cp "$work/server.log" "$out/server.log" 2>/dev/null || true
exit "$code"
