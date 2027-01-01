# ZMotu Fork Changelog

This changelog tracks changes specific to the `Motu-Z/FlClash` Windows desktop fork. For upstream release history from `chen08209/FlClash`, see [CHANGELOG.md](CHANGELOG.md).

## v0.9.7-M.6

### Features
- **merge**: Rebased on upstream FlClash v0.9.7 (Concord core and the Rust host service replacing the Go Core and the Dart data/recipe layer). All fork features were ported onto the new architecture: Windows app proxy (Tools -> App Proxy, process scanning, manual EXE list, `PROCESS-PATH` rules), rule targeting proxy groups, local rule editing from connections, custom Windows TUN adapter name, fork versioning (`-M.N`) and update checks pointed at `Motu-Z/FlClash`.
- **updates**: The host update check accepts the fork's `-M.N` and legacy `-ZMotu.N` tags as published releases.
- **release**: Fork releases stay Windows-only (amd64 and arm64 setup/portable) with fork notes generated from `CHANGELOG_ZMOTU.md`.

### Notes
- The legacy Dart `makeRealProfileTask` rule merge, Drift database and helper stop-budget code were removed with the upstream architecture; profile recipes and helper lifecycle now live in the Rust host/helper.

## v0.9.5-M.5

### Features
- **rules**: A rule can target a proxy group. The target picker used to offer only the core's own targets, so an override rule could allow or reject but not route: it now lists the profile's proxy groups in their own section, ahead of the custom exits, from the connection flow and both rule pages.

## v0.9.5-M.4

### Features
- **connections**: A local rule is a condition, so a connection now finds the rule it falls under by its own host, address or process when the Core reports a subscription rule. The connection menu carries edit and delete, and the detail view reads the rule back in a "Local rule" block with the scope, the target and a switch for global rules.
- **connections**: A rule's creation sheet says what the chosen condition covers, and saving reopens the active connection instead of asking whether to, so the rule can be seen working.
- **connections**: A rule can be written for this run only. It lives in memory, outranks the profile's stored rules, and disappears when the app restarts, so a one-off correction leaves nothing behind.
- **profiles**: An exit's target sheet carries a row of the profile's own proxy groups above the node list, so a subscription with thousands of nodes is narrowed by group instead of scrolled. The row stays put while the list scrolls, follows a group of groups down to real nodes, and appears only when at least two groups narrow anything.
- **windows**: The app calls itself plain `FlClash` in the task manager description, the file properties and the data directory; an existing `FlClash ZMotu` data directory is adopted on the next start, keeping profiles and settings.
- **ui**: The environment ribbon appears only on a debug build run from source. A package declares its channel in `env.json` and in its name, and a fork release is packaged as stable.

### Bug Fixes
- **bootstrap**: A launch that found the data directory held by a copy that was still shutting down exited before drawing a window. It now waits for that copy to go, and a failed lock attempt closes the handle it opened.
- **l10n**: Rule save and overwrite messages declare their placeholder order, so the scope and the rule no longer print swapped.
- **l10n**: The App Proxy page, its Tools entry and the virtual adapter name field read the message catalog, so every shipped language gets its own text instead of Chinese or English only.

## v0.9.5-ZMotu.3

### Features
- **app-proxy**: Add Windows App Proxy page (`Tools -> App Proxy`) with running process enumeration, EXE path grouping, manual EXE browsing, and `PROCESS-PATH` rule generation.
- **tun**: Add custom Windows TUN adapter name (`tun.device`) with Windows adapter name validation.
- **release**: Set fork version suffix (`-ZMotu.N`, shortened to `-M.N` for subsequent releases) and route updates to `Motu-Z/FlClash`.

### Bug Fixes
- **core**: Reset Core IPC before stopping so the Go Core runs graceful cleanup, and preserve Helper stop failure codes.
- **app-proxy**: Keep saved manual app proxy rules intact during profile migration.
- **ci**: Scope release builds to Windows x64 and ARM64 (`setup.exe` and `portable.zip`), split manual Windows test builds, and fix checksum asset publishing.
