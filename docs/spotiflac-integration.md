# SpotiFLAC downloader integration

Vitrine vendors the SpotiFLAC native extension engine as a pinned Git submodule at
`vendor/spotiflac-engine`, pinned to commit
`db1e3ff6e34247515829453eada2d22d41c7b3b0`.

## Build prerequisites

Clone with submodules or initialize them after cloning:

```sh
git clone --recurse-submodules https://github.com/FastXSkyline/Spotify-LiquidGlass.git
git submodule update --init --recursive
```

Builds require macOS, Xcode with an iPhoneOS SDK, Rust 1.99.0, Theos and the
normal Vitrine toolchain. The tweak Makefile builds the upstream Rust mobile
library and generated Swift UniFFI bindings before linking Vitrine.

## Runtime

- The upstream Rust extension manager, JavaScript runtime, manifest validation,
  repository/package verification, URL handlers, provider selection and download
  strategy are used rather than a hard-coded download service.
- Extension state is stored in Application Support. Its random 256-bit master
  key is stored in the iOS Keychain.
- Extensions receive download access only to Documents/Vitrine Downloads.
- The Downloads page accepts Spotify URLs and allows a registry URL to be
  configured, extensions to be installed/enabled/removed, and recent activity
  to be viewed.
- The player's own more menu adds a Download track action. It reads the live
  player state, so no link copy/paste is needed.
- Output audio is stored as ordinary files, separate from Spotify's protected
  offline cache.

Install only extension repositories you trust. The engine enforces declared
network permissions and verifies repository packages, but third-party extension
code is still third-party code.

## First integration scope

This adds the native engine and first UI bridge. Rich extension setting/auth
forms, download pause/cancel controls, a full queue screen with live progress,
album/playlist concurrency policy and device validation remain follow-up work.
The upstream URL handler extension must be installed from a compatible registry
before Spotify links can be resolved.

## Licensing

The SpotiFLAC source keeps its own LGPL-3.0-only license and GNU GPL v3 terms.
Keep the pinned submodule, LICENSE, COPYING, NOTICE and attribution intact.
Vitrine remains GPL-3.0.