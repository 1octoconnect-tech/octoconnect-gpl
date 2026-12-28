# OctoConnect — GPL components

This repository contains the **GPL-3.0-licensed portion** of the OctoConnect VPN
client for iOS and Android: the integration layer that embeds and drives the
[hiddify-core](https://github.com/hiddify/hiddify-core) / [sing-box](https://github.com/SagerNet/sing-box)
engine. It is published to satisfy the source-availability requirements of the
GNU General Public License, version 3.

## What is here

| Path | Description |
|------|-------------|
| `ios/HiddifyPacketTunnel/` | iOS Network Extension (`NEPacketTunnelProvider`) that hosts the sing-box core and bridges it to the system tunnel. |
| `ios/Shared/` | Swift sources shared with the app and compiled into the extension. |
| `android/app/src/main/kotlin/com/hiddify/hiddify/` | Android service layer that runs the sing-box core (derived from [hiddify-app](https://github.com/hiddify/hiddify-app)). |
| `android/app/src/main/protos/` | gRPC/proto definitions of the hiddify-core control API. |
| `core/enable-raw-config.patch` | Raw-config patch for hiddify-core v4.1.0 (iOS). |
| `core/patches/` | Patches for sing-box, quic-go, sing-quic and sing (see `core/README.md`). |
| `LICENSE` | GNU General Public License, version 3. |
| `NOTICE` | Third-party attribution. |

## What is NOT here

The application's own user interface, backend, account and subscription logic are
a separate, independently-written work that communicates with the tunnel process
at arm's length (over IPC) and is not distributed under this license.

## Building the core

See [`core/README.md`](core/README.md). In short: clone hiddify-core `v4.1.0`,
apply the patches listed there, and build the mobile bindings with
`gomobile` (`HiddifyCore.xcframework` for iOS, `hiddify-core.aar` for Android).

## Upstream

- hiddify-core — https://github.com/hiddify/hiddify-core (GPL-3.0)
- hiddify-app — https://github.com/hiddify/hiddify-app (GPL-3.0)
- sing-box — https://github.com/SagerNet/sing-box
