# ZMotu Fork Changelog

This changelog tracks changes specific to the `Motu-Z/FlClash` Windows desktop fork. For upstream release history from `chen08209/FlClash`, see [CHANGELOG.md](CHANGELOG.md).

## v0.9.5-ZMotu.3

### Features
- **app-proxy**: Add Windows App Proxy page (`Tools -> App Proxy`) with running process enumeration, EXE path grouping, manual EXE browsing, and `PROCESS-PATH` rule generation.
- **tun**: Add custom Windows TUN adapter name (`tun.device`) with Windows adapter name validation.
- **release**: Set fork version suffix (`-ZMotu.N`, shortened to `-M.N` for subsequent releases) and route updates to `Motu-Z/FlClash`.

### Bug Fixes
- **core**: Reset Core IPC before stopping so the Go Core runs graceful cleanup, and preserve Helper stop failure codes.
- **app-proxy**: Keep saved manual app proxy rules intact during profile migration.
- **ci**: Scope release builds to Windows x64 and ARM64 (`setup.exe` and `portable.zip`), split manual Windows test builds, and fix checksum asset publishing.
