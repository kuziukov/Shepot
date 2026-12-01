# Contributing

Issues and pull requests are welcome. Please keep changes focused, preserve
local-only transcription, and test on an Apple Silicon Mac running macOS 14 or
newer.

Before opening a pull request, run:

```bash
./scripts/check.sh
scripts/self-test.sh all
./scripts/build-app.sh ./dist/Shepot.app
```

Releases are published only with `scripts/release.sh`; see
[docs/releasing.md](docs/releasing.md). Release assets are immutable: publish a
new version instead of replacing an existing archive. Every release is signed
with Developer ID, notarized, and listed in `appcast.xml` with its Sparkle
EdDSA signature.
