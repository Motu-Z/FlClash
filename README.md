# FlClash (Windows Fork)

A Windows-focused desktop fork of [chen08209/FlClash](https://github.com/chen08209/FlClash) (`Motu-Z/FlClash`). Official support and prebuilt releases in this repository target **Windows x64** and **Windows ARM64** only. The Mihomo core, subscription handling, TUN mode, and database schema stay aligned with upstream; the changes below are additive and limited to Windows desktop use.

[English](README.md) · [简体中文](README_zh_CN.md)

## What this fork adds

- **App Proxy page (Windows)**: under Tools → App Proxy. Lists running processes with PID, name, icon and full EXE path, merges processes that share a path, keeps same-named processes on different paths apart, lets you browse for an EXE that is not running and remember it, and warns when a remembered path no longer exists. Each app gets a `PROCESS-PATH` rule with a target of Default, a proxy group, DIRECT or BLOCK.
- **Live app list**: the page scans once on open, then every 5 seconds while it is visible. The timer stops when the page is hidden or the app is suspended and resumes with an immediate scan. Scans never overlap; a failed scan keeps the last good list and leaves the search text and filter untouched.
- **Custom TUN device name (Windows)**: a new field under Network → TUN that feeds Mihomo's `tun.device`. Names are validated for Windows adapter limits before they are saved.
- **Simplified About page**: displays the version as `0.9.5 · M.5` without extra edition badges or contributor cards, and links directly to `Motu-Z/FlClash` and the upstream Core source.

## Core lifecycle and stop path (Windows desktop)

Stopping the Core used to send a kill and treat the request itself as success. It now lets the Core clean up after itself:

- The IPC connection is reset **before** the Core is stopped, so the Go side sees EOF and runs its own exit cleanup: listener shutdown, TUN listener close, Wintun session and adapter release, WFP/AutoRedirect teardown and interface monitor stop.
- The direct launcher waits up to 4 seconds for a graceful exit, kills only if that expires, and reports `stopped` only once the process is actually gone.
- The Helper waits 4 seconds, kills on timeout, confirms the exit within 1.5 seconds, and only then releases the managed Core.
- A single shutdown budget covers the whole sequence: 10 seconds by default, with at most 3 seconds spent on the peer reset before the stop request gets the remainder.

### Limits and behaviour changes

- **A killed Core is not a cleaned Core.** If the graceful window expires and the process is killed, the TUN adapter, routes and WFP state have no cleanup guarantee. Only the EOF path does.
- Upstream `closeTunListener` / `StopListener` ignore the error returned by `Close()`, and sing-tun's `NativeTun.Close()` does not delete AutoRoute routes explicitly. This fork does not patch those submodules; the risk is recorded, not fixed.
- Dio cancels the client-side read only. It does not close the socket, so a Helper may finish a stop request that the app already gave up on.
- Closing the window while a stop is unconfirmed may leave a Core process behind; that path is deliberate, because the application is exiting anyway.
- The stop path is covered by Dart and Rust unit tests on Windows. On-device A/B checks of adapter release, residual routes, WFP sessions and interface monitors have **not** been run yet.

## Versioning

The numeric version always mirrors the upstream release it is based on. This fork appends its own revision suffix:

```
v0.9.5-M.5
│      │ └── zmotuRevision in lib/common/constant.dart
│      └──── fork marker (legacy vX.Y.Z-ZMotu.N tags remain supported)
└─────────── upstream version
```

- `zmotuRevision` is bumped for each fork release. A build tagged `vX.Y.Z-M.N` (or legacy `vX.Y.Z-ZMotu.N`) shows that exact tag; an untagged local build shows `vX.Y.Z-M.<zmotuRevision>`.
- Releases are cut by pushing the tag `vX.Y.Z-M.N`, or by running the `build` workflow manually with `release` checked and the same tag in `tag`.
- Version comparison treats `-M.N` and `-ZMotu.N` as the same precedence tier so existing `v0.9.5-ZMotu.3` installs can update cleanly to `v0.9.5-M.4` and newer releases.
- The fork's own releases are marked Latest on `Motu-Z/FlClash`. In-app update checks query `Motu-Z/FlClash`, not upstream.

## Install

Windows 10 or later (x64 or ARM64): download the installer (`.exe`) or the portable `.zip` from [Releases](https://github.com/Motu-Z/FlClash/releases).

## Build from source

```bash
flutter pub get
dart run tool/package.dart windows
```

Building the Core and the Rust helper needs Go, Rust and the platform toolchains listed in the upstream repository.

## Changelog

- [CHANGELOG_ZMOTU.md](CHANGELOG_ZMOTU.md) tracks changes specific to this fork and feeds the GitHub Release notes via `dart run tool/changelog.dart fork-notes --tag <TAG>`.
- [CHANGELOG.md](CHANGELOG.md) and `changelog.json` preserve the upstream `chen08209/FlClash` release history.

## License

GPL-3.0, inherited from upstream [chen08209/FlClash](https://github.com/chen08209/FlClash). All upstream copyright notices and third-party attributions are kept intact.
