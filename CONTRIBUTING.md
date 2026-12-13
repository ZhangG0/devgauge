# Contributing to Mac Monitor

Use an Apple silicon Mac with the full Xcode toolchain. See the [installation guide](README.md#build-and-install) for app and hardware prerequisites.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test --configuration debug
./scripts/build-app.sh
codesign --verify --strict .build/MacMonitor.app
```

For a bug report, give the commit, macOS and macmon or Codex versions, reproduction steps, and the expected and observed result. For a pull request, describe the behavior change and how you checked it. Use [private reporting](SECURITY.md) for vulnerabilities.

- Use synthetic logs and snapshots in tests. For import changes, cover retry or replay and preservation of existing totals.
- Keep macOS tests deterministic. The GitHub Actions runner builds and tests with fixtures. Real hardware, sign-in, network measurements, local installations and cross-Mac sync need local verification.
- For UI changes, check the actual app in light and dark appearances. Crop to the relevant window and verify that screenshots omit account names, paths, device codes and identifiable device aliases.
- Keep real logs, account data and benchmark artifacts on your machine. When documenting an external integration, use the provider's documented authorization and read-only data interface, and record what was verified.
- Update the relevant English and Chinese documentation for changes to installation, settings or data handling.
