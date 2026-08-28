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

The in-app updater is notify-only: it can tell you upstream published a new
version, but it never downloads or installs anything. Installing the
official DMG would silently replace this fork with the upstream app, whose
share links upload to a Vorssaint server. The update button opens the
upstream releases page in your browser instead. Turn the check off entirely
in Settings → About if you do not want those requests.

GitHub update checks, Homebrew, the Cloudflare speed test and App Store
catalog lookups are otherwise unchanged.

## Optional: open share links from your other devices via Tailscale

By default share links bind strictly to `127.0.0.1` and only work on this
Mac. If you run [Tailscale](https://tailscale.com) and want to open a link
from another of your own devices on your tailnet, opt in:

```sh
defaults write com.vorssaint.utils localShareTailscaleEnabled -bool true
```

New links then use this Mac’s own Tailscale address (always in the private
CGNAT range `100.64.0.0/10`, e.g. `http://100.x.y.z:<port>/s/<id>`), served
by a socket bound to that address only. That range is not routable on the
public internet: only devices signed into your tailnet can reach it. The
app never binds to `0.0.0.0`, a LAN address or a public interface, and it
refuses to store any share endpoint outside loopback and that range.

Turn it off again (links go back to loopback-only):

```sh
defaults write com.vorssaint.utils localShareTailscaleEnabled -bool false
```

## Updating this fork when upstream releases a new version

Never update through a downloaded DMG: that reinstates the cloud share
path. Instead, review upstream’s changes and rebuild from source.

```sh
cd vorssaint-utils
git remote add upstream https://github.com/vorssaintapp/vorssaint-utils.git  # once
git fetch upstream
git log --oneline HEAD..upstream/main          # what is new
git diff HEAD...upstream/main -- Sources        # read the code changes
```

Before merging, check the new code for anything that could send data out.
A quick audit that has caught every egress point so far:

```sh
git diff HEAD...upstream/main | grep -inE 'https?://|URLSession|dataTask|uploadTask|session\.(data|upload|download)|screenshots\.vorssaint'
```

Any new host or upload call should be understood (and, if needed, removed
or made local like the share path) before you merge. Then:

```sh
git merge upstream/main    # resolve conflicts, keeping the local share code
./build.sh --test          # the tests fail if the remote share host returns
./build.sh --install
```

The unit tests include guards that fail the build if `screenshots.vorssaint.com`
or an upload call reappears in the share or feedback code paths.
