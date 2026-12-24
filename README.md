# cef-builds

Our own build of [CEF](https://github.com/chromiumembedded/cef) (Chromium Embedded Framework) for macOS on Apple Silicon. It is meant for apps that embed CEF through the Rust [`cef`](https://crates.io/crates/cef) crate.

It builds CEF `158.0.7+g8900448+chromium-158.0.8127.108` from upstream source, with two changes to what the official binaries do.

## What is patched and why

### Pointer lock in Alloy style browsers

`requestPointerLock()` fails on every page in an Alloy style browser, so games that capture the mouse do not work. CEF does not implement the pointer lock request there, and Chromium's default refuses it.

[`patches/cef/alloy-pointer-lock.patch`](patches/cef/alloy-pointer-lock.patch) implements it, following Chrome's pointer lock controller:

- A page needs a user gesture to lock the pointer. A page that released the lock itself can take it back without one.
- Escape releases the pointer. The page does not see that key press, and cannot lock again for 1.25 seconds.
- A navigation, a renderer crash, hiding the browser and closing it release the pointer. Chromium releases it when the window loses focus.
- If the app has a `CefPermissionHandler`, `OnShowPermissionPrompt` is called with `CEF_PERMISSION_TYPE_POINTER_LOCK` and the app decides. If it returns false, or there is no handler, the lock is granted, as Chrome does.

CEF draws no "press Esc" notice. The app has to show one if it wants one.

The patch changes no public header, so the CEF API stays the same.

### H.264, AAC and HEVC

The official binaries are built without proprietary codecs. This build sets:

```gn
is_official_build = true
proprietary_codecs = true
ffmpeg_branding = "Chromium"
symbol_level = 0
treat_warnings_as_errors = false
```

`ffmpeg_branding = "Chromium"` leaves FFmpeg's H.264 and AAC software decoders out. The build fails if they are compiled. Video and audio go to the decoders that macOS provides: VideoToolbox for H.264 and HEVC, AudioToolbox for AAC.

Chromium does not support that combination as it is. [`patches/chromium/mac-platform-decoders.patch`](patches/chromium/mac-platform-decoders.patch) allows it on macOS and sends AAC to AudioToolbox.

Known limits:

- Web Audio `decodeAudioData()` cannot decode AAC, because it only uses FFmpeg and Symphonia. A page that asks `canPlayType()` first will be told AAC works.
- H.264 has no software fallback. If VideoToolbox rejects a stream, it does not play.

## Patents

H.264, AAC and HEVC are covered by patents in many countries, and using or distributing their decoders can require a licence. This build is for our own use of the decoders that are part of macOS (VideoToolbox and AudioToolbox). It does not give anyone a patent licence. If you use or redistribute it, the licensing is your responsibility.

## Verify a download

```bash
gh release download <tag> --repo FacileStudio/cef-builds
shasum -a 256 -c SHA256SUMS
gh attestation verify cef_binary_*_macosarm64_minimal.tar.bz2 --repo FacileStudio/cef-builds
```

The first check shows that the files match the release. The second shows that GitHub Actions built the archive in this repository.

## Use it with the `cef` crate

The crate wants the layout its own downloader produces, not the archive as it is. From the folder that holds the downloaded files:

```bash
tar -xjf cef_binary_*_macosarm64_minimal.tar.bz2
from=$(echo cef_binary_*_macosarm64_minimal/)
mkdir cef
mv "$from"Release/* "$from"CMakeLists.txt "$from"cmake "$from"include "$from"libcef_dll "$from"CREDITS.html cef/
cp archive.json cef/
export CEF_PATH="$PWD/cef"
cargo clean -p cef-dll-sys
cargo build
```

## Build

Run the `Build CEF` workflow by hand (`gh workflow run build.yml`). It runs on free GitHub-hosted `xcode-27` runners and takes several hours. A job stops after six hours, so the workflow compiles in slices and hands the workspace from one to the next. The last job publishes a release with checksums and a build provenance attestation.

The first slice compiles the patched files before everything else, so a broken patch fails early.

To move to another CEF version, edit `versions.env` and check that both patches still apply.

The patches are under the licences of the files they change: CEF's and Chromium's BSD licences.
