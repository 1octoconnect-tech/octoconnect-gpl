# Building the sing-box core

OctoConnect uses [hiddify-core](https://github.com/hiddify/hiddify-core) `v4.1.0`
with the patches in this directory, built into mobile bindings with `gomobile`.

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
cd hiddify-core
```

### 1. sing-box patches

Apply the patches from `patches/` to the `hiddify-sing-box` submodule, in the
order of the table below (`git -C hiddify-sing-box apply ../../patches/<file>`).

| Patch | iOS | Android | Purpose |
|-------|:---:|:-------:|---------|
| `0001-wireguard-rebind-on-network-change` | yes | yes | Reopen the WireGuard socket when the network changes |
| `0002-wireguard-netstack-tcp-buffer-cap` | yes | yes | Cap TCP buffers and SYN retries in the WireGuard netstack |
| `0003-grpc-flow-control-windows` | yes | no | Fixed HTTP/2 flow-control windows for gRPC |
| `0004-conntrack-memory-watchdog` | yes | no | Close connections before the extension memory limit is hit |
| `0005-ios-slim-registry` | yes | no | `octo_slim` build tag that leaves out unused protocols |
| `0006-clashapi-closed-history-ios` | yes | yes | Shorter closed-connection history on iOS |
| `0007-grpc-close-cancels-stream` | yes | yes | Closing a gRPC connection cancels its stream |
| `0008-grpc-write-fits-32k-buffer` | yes | yes | Split gRPC writes so they fit the 32 KB buffer tier |
| `0009-ios-dial-dns-concurrency-limit` | yes | no | Limit concurrent dials and DNS exchanges |
| `0010-ios-tls-handshake-limit` | yes | no | Limit concurrent TLS handshakes |
| `0011-dns-slots-per-server-xhttp-close-body` | yes | no | Per-server DNS limit; close the xHTTP request body |
| `0011-android-xhttp-close-body` | no | yes | The xHTTP part of the previous patch only |
| `0012-ios-udp-flow-limit` | yes | no | Limit concurrent UDP flows |

### 2. Dependency patches

These modules are not submodules. Copy the version pinned in `go.mod` out of the
Go module cache, apply the patch with `patch -p1`, and point `go.mod` at the copy
with `go mod edit -replace`.

| Patch | Module | iOS | Android |
|-------|--------|:---:|:-------:|
| `quic-go-0001-enobufs-is-packet-loss` | `github.com/sagernet/quic-go` v0.59.0-sing-box-mod.2 | yes | yes |
| `sing-quic-0001-hysteria2-single-handshake-fail-fast` | `github.com/sagernet/sing-quic` v0.6.0-beta.11 | yes | yes |
| `sing-0001-cached-packet-nil-buffer` | `github.com/sagernet/sing` v0.8.0-beta.11 | yes | no |

### 3. iOS

```sh
patch -p1 < ../enable-raw-config.patch

# Slim build: add the octo_slim tag, drop AmneziaWG and the naive outbound.
perl -pi -e 's/^IOS_ADD_TAGS=(?!octo_slim,)/IOS_ADD_TAGS=octo_slim,/' Makefile
perl -pi -e 's/,with_awg|,with_naive_outbound//g if /^TAGS=/' Makefile

make ios        # bin/HiddifyCore.xcframework
```

### 4. Android

```sh
CGO_LDFLAGS="-O2 -s -w -Wl,-z,max-page-size=16384" gomobile bind \
  -androidapi=21 -javapkg=com.hiddify.core -libname=hiddify-core \
  -tags=with_gvisor,with_quic,with_wireguard,with_utls,with_clash_api,with_grpc,with_awg,tfogo_checklinkname0,with_conntrack \
  -trimpath -ldflags="-w -s -checklinkname=0 -buildid=" -target=android \
  -o bin/hiddify-core.aar \
  github.com/sagernet/sing-box/experimental/libbox ./platform/mobile
```

## The raw-config patch

`enable-raw-config.patch` (iOS) sets `EnableRawConfig: true` in
`platform/mobile/mobile.go`. Without it, hiddify-core's config builder injects a
load balancer with an empty strategy ("unknown load balance strategy"), which
breaks the tunnel on iOS. With raw config enabled, the sing-box config is passed
through unchanged.
