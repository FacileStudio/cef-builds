#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/versions.env"

work="$HOME/cef"
src="$work/chromium/src"
out="$src/out/Release_GN_arm64"
ninja="$src/third_party/ninja/ninja"
tmp="${RUNNER_TEMP:?}"
state="$tmp/state"
dist="$tmp/dist"
name="cef_binary_${CEF_VERSION}_macosarm64_minimal"
slice_minutes=290

export PATH="$work/depot_tools:$PATH"
export GN_DEFINES="is_official_build=true proprietary_codecs=true ffmpeg_branding=Chromium symbol_level=0 treat_warnings_as_errors=false"
export GN_OUT_CONFIGS=Release_GN_arm64
export CEF_ENABLE_ARM64=1

fail() {
  echo "::error::$*" >&2
  exit 1
}

disk() {
  df -h "$HOME" | awk 'NR == 2 { print "disk: " $4 " free of " $2 }'
}

prepare() {
  disk
  sudo mdutil -a -i off > /dev/null 2>&1 || true
  [[ -d /Applications/Xcode_27.0.app ]] || fail "Xcode 27.0 is not on this runner image"
  local xcode app
  xcode="$(cd /Applications/Xcode_27.0.app && pwd -P)"
  for app in /Applications/Xcode*.app; do
    if [[ -L "$app" ]]; then
      sudo rm -f "$app"
    elif [[ "$app" != "$xcode" ]]; then
      sudo rm -rf "$app"
    fi
  done
  sudo mv "$xcode" /Applications/Xcode-cef.app
  sudo xcode-select --switch /Applications/Xcode-cef.app
  xcodebuild -version
  xcrun simctl delete all > /dev/null 2>&1 || true
  sudo xcrun simctl runtime delete all > /dev/null 2>&1 || true
  sudo rm -rf "${ANDROID_HOME:-$HOME/Library/Android/sdk}" "$HOME/.dotnet"
  local tool
  for tool in "${RUNNER_TOOL_CACHE:?}"/*; do
    [[ "${tool##*/}" == Python ]] || sudo rm -rf "$tool"
  done
  HOMEBREW_NO_AUTO_UPDATE=1 brew install gnu-tar zstd
  disk
}

fetch() {
  mkdir -p "$work"
  curl -fsSL --retry 3 -o "$work/automate-git.py" \
    "https://raw.githubusercontent.com/chromiumembedded/cef/$CEF_COMMIT/tools/automate/automate-git.py"
  python3 "$work/automate-git.py" \
    --download-dir="$work" \
    --depot-tools-dir="$work/depot_tools" \
    --branch="$CEF_BRANCH" \
    --checkout="$CEF_COMMIT" \
    --no-chromium-history \
    --with-pgo-profiles \
    --arm64-build \
    --no-debug-build \
    --no-build \
    --no-distrib
  rm -rf "$work/cef"

  local actual
  actual="$(python3 "$src/cef/tools/cef_version.py" current)"
  [[ "$actual" == "$CEF_VERSION" ]] || fail "checked out CEF $actual, expected $CEF_VERSION"

  git -C "$src/cef" apply --verbose "$root"/patches/cef/*.patch
  git -C "$src" apply --verbose "$root"/patches/chromium/*.patch
  grep -q RequestPointerLock "$src/cef/libcef/browser/alloy/alloy_browser_host_impl.cc" ||
    fail "the CEF patch did not change the source"
  grep -q '!is_mac' "$src/media/BUILD.gn" || fail "the Chromium patch did not change the source"

  (cd "$src/cef" && python3 tools/gclient_hook.py)
  cat "$out/args.gn"
  grep -q 'proprietary_codecs *= *true' "$out/args.gn" || fail "proprietary_codecs is not set"
  grep -q 'ffmpeg_branding *= *"Chromium"' "$out/args.gn" || fail "ffmpeg_branding is not Chromium"
  disk
}

precheck() {
  export DEPOT_TOOLS_UPDATE=0
  "$ninja" -C "$out" -k 0 \
    '../../cef/libcef/browser/alloy/alloy_browser_host_impl.cc^' \
    '../../cef/libcef/browser/permission_prompt.cc^' \
    '../../media/ffmpeg/ffmpeg_common.cc^' \
    '../../media/filters/mac/audio_toolbox_audio_decoder.cc^' \
    '../../media/mojo/services/gpu_mojo_media_client_mac.cc^'
}

build() {
  export DEPOT_TOOLS_UPDATE=0
  local budget status=running rc=0 pid watchdog
  budget=$((${JOB_START:?} + slice_minutes * 60 - $(date +%s)))
  if ((budget > 600)); then
    echo "running ninja for up to $((budget / 60)) minutes"
    "$ninja" -C "$out" cefclient &
    pid=$!
    (
      sleep "$budget"
      touch "$tmp/stopped"
      kill -TERM "$pid"
      sleep 600
      kill -KILL "$pid"
    ) > /dev/null 2>&1 &
    watchdog=$!
    wait "$pid" || rc=$?
    kill "$watchdog" 2> /dev/null || true
    if [[ ! -f "$tmp/stopped" ]]; then
      ((rc == 0)) || fail "ninja exited with code $rc"
      status=finished
    fi
  fi
  disk
  echo "status=$status" | tee -a "${GITHUB_OUTPUT:?}"
}

distrib() {
  export DEPOT_TOOLS_UPDATE=0
  local object found sha1
  [[ -d "$out/obj/third_party/ffmpeg" ]] || fail "FFmpeg was not compiled"
  for object in h264dec.o aacdec_float.o aacdec_fixed.o; do
    found="$(find "$out/obj/third_party/ffmpeg" -name "$object")"
    [[ -z "$found" ]] || fail "FFmpeg software decoder was compiled: $found"
  done

  mkdir -p "$dist" "$work/distrib"
  (
    cd "$src/cef/tools"
    CEF_ARCHIVE_FORMAT=tar.bz2 python3 make_distrib.py \
      --output-dir="$work/distrib" \
      --ninja-build \
      --arm64-build \
      --minimal \
      --no-symbols \
      --no-docs
  )
  mv "$work/distrib/$name.tar.bz2" "$dist/"
  cp "$out/args.gn" "$dist/$name.args.gn"
  sha1="$(shasum -a 1 "$dist/$name.tar.bz2" | cut -d' ' -f1)"
  printf '{\n  "type": "minimal",\n  "name": "%s",\n  "sha1": "%s"\n}\n' \
    "$name.tar.bz2" "$sha1" > "$dist/archive.json"
  (cd "$dist" && shasum -a 256 "$name.tar.bz2" "$name.args.gn" archive.json > SHA256SUMS)
  cat "$dist/SHA256SUMS"
}

pack() {
  mkdir -p "$state"
  gtar --format=posix --remove-files -C "$HOME" -cf - cef |
    zstd -q -T0 -10 --long=27 |
    split -b 1024m - "$state/cef.tar.zst.part-"
  du -sh "$state"
  disk
}

restore() {
  local part
  for part in "$state"/cef.tar.zst.part-*; do
    cat "$part"
    rm "$part"
  done |
    zstd -d -q --long=27 |
    gtar -C "$HOME" -xf -
  [[ -f "$out/build.ninja" ]] || fail "the restored workspace has no build.ninja"
  disk
}

case "${1:-}" in
  prepare | fetch | precheck | build | distrib | pack | restore) "$1" ;;
  *) fail "usage: build.sh prepare|fetch|precheck|build|distrib|pack|restore" ;;
esac
