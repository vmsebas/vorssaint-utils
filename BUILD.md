# Build this fork (Apple Silicon, macOS 14+)

This is a personal privacy-safe fork. Temporary screenshot and recording
links stay on this Mac. You cannot install the app from a cloud VM onto
your Mac mini: build it locally with the steps below.

## What you need

- A Mac with Apple Silicon
- macOS 14 Sonoma or newer
- Xcode Command Line Tools only (`xcode-select --install`)

No Xcode app, no Homebrew, and no extra Swift packages are required.

## Build and install

```sh
git clone https://github.com/vmsebas/vorssaint-utils.git
cd vorssaint-utils
git checkout cursor/local-share-links-297e   # or the branch / tag you want
./build.sh --install
```

`./build.sh` compiles for `arm64-apple-macosx14.0`, signs the bundle and
writes it under `build/`. `--install` copies it to `/Applications` and
launches it.

Useful variants:

```sh
./build.sh                 # assemble the signed .app only
./build.sh --dev --install # side-by-side Developer build
./build.sh --test          # unit tests (run on the Mac, not on Linux)
```

If Gatekeeper blocks the first launch of an ad-hoc signed build, right-click
the app in Finder, choose Open, then confirm.

Optional: `./Tools/setup-signing.sh` creates a local signing identity so
Accessibility and Screen Recording grants survive rebuilds. Official
notarized Developer ID signing is not required for a personal install.

## What this fork changed

Share and recording “temporary links” no longer upload PNG or video. A
share creates a loopback URL such as `http://127.0.0.1:<port>/s/<id>` and
serves the file from the app’s private container. When the 1 / 6 / 24 hour
expiry passes (1 / 6 for recordings), or you delete the link, the local
file is removed. The former remote share host is disabled in code.

Feedback is written to a local folder and is not posted.

GitHub update checks, Homebrew, the Cloudflare speed test and App Store
catalog lookups are unchanged. Turn automatic updates off in Settings →
About if you do not want those requests.
