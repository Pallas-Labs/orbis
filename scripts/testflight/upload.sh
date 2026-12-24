#!/usr/bin/env bash
# Ships Orbis to the internal TestFlight group. Each platform's archive runs in its own Xcode lease, so
# it waits its turn on the Mac; the upload and Apple's processing run after that lease, one per platform.
#
#   scripts/testflight/upload.sh all --build <n> --notes <file>
#       Runs on the agent's host, from a checkout of the commit to ship. ORBIS_TESTFLIGHT_SSH names the
#       Mac for `ssh`. A failed platform does not stop the others; the exit code is 1 when one failed.
#   scripts/testflight/upload.sh archive --platform IOS|TV_OS|MAC_OS --build <n>
#       Runs in the lease: archives and exports to ~/.cache/orbis-testflight/<n>/<platform>.
#   scripts/testflight/upload.sh publish --platform IOS|TV_OS|MAC_OS --build <n>
#       Runs on the Mac without a lease: uploads that export and waits until testers have it.
#
# `factory lease run` puts a command that names this file ahead of waiting agent tests.
set -euo pipefail

app=6819912978
group="Internal Testers"
platforms="IOS TV_OS MAC_OS"

fail() {
  echo "testflight: $*" >&2
  exit 2
}

mode="${1:-}"
[[ $# -eq 0 ]] || shift
platform="" build="" notes=""
while (($#)); do
  case "$1" in
    --platform) platform="${2:?--platform needs $platforms}" ;;
    --build) build="${2:?--build needs a number}" ;;
    --notes) notes="${2:?--notes needs a file}" ;;
    *) fail "unknown argument: $1" ;;
  esac
  shift 2
done
[[ "$build" =~ ^[1-9][0-9]*$ ]] || fail "--build needs a whole number"

artifact=ipa
case "$platform" in
  IOS) scheme=Orbis destination=iOS ;;
  TV_OS) scheme=OrbisTV destination=tvOS ;;
  MAC_OS) scheme=Orbis destination=macOS artifact=pkg ;;
  "") [[ "$mode" == all ]] || fail "--platform needs one of $platforms" ;;
  *) fail "unknown platform: $platform (use one of $platforms)" ;;
esac

folder="$HOME/.cache/orbis-testflight/$build"
out="$folder/$platform"

# The archive needs the desktop session's keychain and Xcode account, which SSH cannot reach, so a
# launchd job in that session runs `job`. This waits for it, and prints its log so the lease sees it work.
archive() {
  cd "$(dirname "${BASH_SOURCE[0]}")/../.."
  local label="app.orbis.testflight-$build-$platform" domain launchd_path priority="" log state
  domain="gui/$(id -u)"
  log="$out/job.log"
  rm -rf "$out"
  mkdir -p "$out"
  : > "$log"
  (cd apps/apple && xcodegen generate)
  # Xcode's export starts a second rsync from PATH, and Homebrew's rejects its --extended-attributes.
  launchd_path="/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.local/bin:/opt/homebrew/bin"
  # A lease that runs in the background by day has a raised nice value, which launchd does not pass on.
  if [[ "$(ps -o nice= -p $$)" =~ ^\ *[1-9] ]]; then
    priority="<string>/usr/bin/nice</string><string>-n</string><string>10</string><string>/usr/sbin/taskpolicy</string><string>-c</string><string>utility</string>"
  fi
  cat > "$out/job.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>RunAtLoad</key><true/>
  <key>WorkingDirectory</key><string>$PWD/apps/apple</string>
  <key>ProgramArguments</key>
  <array>$priority<string>/bin/bash</string><string>$PWD/scripts/testflight/upload.sh</string><string>job</string><string>--platform</string><string>$platform</string><string>--build</string><string>$build</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$launchd_path</string>
    <key>TESTFLIGHT_OWNER</key><string>$$</string>
    <key>TESTFLIGHT_DERIVED_DATA</key><string>${LEASE_DERIVED_DATA:-$out/DerivedData}</string>
  </dict>
  <key>StandardOutPath</key><string>$log</string>
  <key>StandardErrorPath</key><string>$log</string>
</dict>
</plist>
PLIST
  tail -n +1 -f "$log" &
  local tail=$!
  # shellcheck disable=SC2064
  trap "launchctl bootout $domain/$label 2>/dev/null || true; kill $tail 2>/dev/null || true" EXIT
  trap 'exit 143' INT TERM HUP
  # A stopped lease leaves its ended job loaded, and a second job with that label does not load.
  launchctl bootout "$domain/$label" 2>/dev/null || true
  launchctl bootstrap "$domain" "$out/job.plist"
  until [[ -f "$out/exit" ]]; do
    state="$(launchctl print "$domain/$label" 2>/dev/null || true)"
    # launchd keeps a job that ended on its list.
    [[ -n "$state" && "$state" != *"state = not running"* || -f "$out/exit" ]] ||
      fail "the $platform job ended and left no result"
    sleep 1
  done
  sleep 1
  local code
  code="$(cat "$out/exit")"
  [[ "$code" == 0 ]] || echo "testflight: the $platform archive failed with exit $code" >&2
  return "$code"
}

# Runs in the launchd job. When `archive` is gone, even by SIGKILL, this ends, and launchd then ends
# every process the job started, so no build runs on without its lease.
job() {
  build_and_export &
  local work=$! code=0
  while kill -0 "$work" 2>/dev/null; do
    kill -0 "$TESTFLIGHT_OWNER" 2>/dev/null || {
      echo "testflight: the lease ended, so this build stops"
      kill 0
    }
    sleep 1
  done
  wait "$work" || code=$?
  echo "$code" > "$out/exit.part"
  mv "$out/exit.part" "$out/exit"
}

build_and_export() {
  local flags=(--xcodebuild-flag=-allowProvisioningUpdates --output table)
  asc xcode archive --project Orbis.xcodeproj --scheme "$scheme" --configuration Release \
    --archive-path "$out/Orbis.xcarchive" \
    --xcodebuild-flag=-destination --xcodebuild-flag="generic/platform=$destination" \
    --xcodebuild-flag=-derivedDataPath --xcodebuild-flag="$TESTFLIGHT_DERIVED_DATA" \
    --xcodebuild-flag="CURRENT_PROJECT_VERSION=$build" "${flags[@]}" &&
    asc xcode export --archive-path "$out/Orbis.xcarchive" \
      --team-id "$(sed -n 's/^ *DEVELOPMENT_TEAM: //p' project.yml)" \
      "--$artifact-path" "$out/Orbis.$artifact" "${flags[@]}" &&
    sed -n 's/^ *MARKETING_VERSION: //p' project.yml > "$out/version"
}

publish() {
  [[ -f "$out/Orbis.$artifact" && -f "$out/version" ]] || fail "no $platform export of build $build"
  # `asc` cannot read the keychain over SSH, so the key comes from the environment.
  [[ -n "${ASC_KEY_PATH:-}" ]] || eval "$(grep -E '^export ASC_' ~/.zshrc)"
  export ASC_PRIVATE_KEY_PATH="$ASC_KEY_PATH" ASC_BYPASS_KEYCHAIN=1 PATH="$HOME/.local/bin:$PATH"
  local source=(--ipa "$out/Orbis.ipa")
  [[ "$artifact" == ipa ]] ||
    source=(--pkg "$out/Orbis.pkg" --version "$(cat "$out/version")" --build-number "$build")
  asc publish testflight --app "$app" --platform "$platform" "${source[@]}" --group "$group" \
    --test-notes "$(cat "$folder/notes.txt")" --locale en-US --wait --output table </dev/null
}

all() {
  local ssh_host="${ORBIS_TESTFLIGHT_SSH:?ORBIS_TESTFLIGHT_SSH names the Mac for ssh}"
  local factory="${FACTORY_BIN:-$HOME/.local/share/factory/bin/factory}"
  local script="${BASH_SOURCE[0]}" logs one uploads="" failed=""
  [[ -s "$notes" ]] || fail "--notes needs a file with the test notes"
  logs="$(mktemp -d)"
  trap 'kill $(jobs -p) 2>/dev/null; exit 143' INT TERM HUP
  # shellcheck disable=SC2029
  ssh "$ssh_host" "mkdir -p ~/.cache/orbis-testflight/$build && cat > ~/.cache/orbis-testflight/$build/notes.txt" < "$notes"
  for one in $platforms; do
    echo "testflight: $one build $build waits for an Xcode place"
    # The upload step runs on the Mac that ORBIS_TESTFLIGHT_SSH names, so the archive must be made there.
    "$factory" lease run --needs xcode --host mac --expect 30m --wait-up-to 3h -- \
      bash scripts/testflight/upload.sh archive --platform "$one" --build "$build" </dev/null &
    if wait $!; then
      # In the background, so the next platform's archive does not wait for Apple.
      (ssh "$ssh_host" bash -s -- publish --platform "$one" --build "$build" < "$script" > "$logs/$one.log" 2>&1 &&
        touch "$logs/$one.ok") &
      uploads="$uploads $!"
    else
      echo "testflight: $one did not archive" >&2
    fi
  done
  # shellcheck disable=SC2086
  [[ -z "$uploads" ]] || wait $uploads || true
  for one in $platforms; do
    [[ ! -f "$logs/$one.log" ]] || sed "s/^/$one  /" "$logs/$one.log"
    [[ -f "$logs/$one.ok" ]] || failed="$failed $one"
  done
  rm -rf "$logs"
  [[ -z "$failed" ]] || {
    echo "testflight: build $build failed on$failed" >&2
    return 1
  }
  echo "testflight: build $build is with \"$group\" on every platform"
}

case "$mode" in
  all | archive | job | publish) "$mode" ;;
  *) fail "the first argument is all, archive or publish" ;;
esac
