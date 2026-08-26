# Building the sing-box core

OctoConnect uses [hiddify-core](https://github.com/hiddify/hiddify-core) `v4.1.0`
with a single patch, built into mobile bindings with `gomobile`.

## Prerequisites

- Go **1.25.6** exactly (the version pinned in hiddify-core's `go.mod`; a newer
  toolchain produces a binary that aborts in the Go runtime at launch). Set
  `GOTOOLCHAIN=local` so Go does not silently upgrade.
- `gomobile` / `gobind` (`go install golang.org/x/mobile/cmd/gomobile@latest`).
- iOS: Xcode command-line tools. Android: Android SDK + NDK.

## Steps

```sh
git clone --depth 1 --branch v4.1.0 --recurse-submodules \
  https://github.com/hiddify/hiddify-core.git hiddify-core

# Apply the raw-config patch (see enable-raw-config.patch and below).
cd hiddify-core
patch -p1 < ../enable-raw-config.patch

# iOS: produces bin/HiddifyCore.xcframework
make ios

# Android: produces the hiddify-core .aar
make android
```

## The patch

`enable-raw-config.patch` sets `EnableRawConfig: true` in
`platform/mobile/mobile.go`. Without it, hiddify-core's config builder injects a
load balancer with an empty strategy ("unknown load balance strategy"), which
breaks the tunnel on iOS. With raw config enabled, the sing-box config is passed
through unchanged.
