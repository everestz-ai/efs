# ADR-0006 — One-line installers over GitHub Release assets

## Decision

End users install the desktop CLI with one line per platform family:

```powershell
irm https://raw.githubusercontent.com/everestz-ai/efs/master/install.ps1 | iex
```

```bash
curl -fsSL https://raw.githubusercontent.com/everestz-ai/efs/master/install.sh | sh
```

The scripts (repo root) download a prebuilt standalone executable from a
GitHub Release — stable asset names (`efs-windows-x64.exe`,
`efs-linux-x64`, `efs-linux-arm64`, `efs-macos-arm64`; macOS targets
Apple Silicon only, Intel macOS is not built), each with a per-asset
`<asset>.sha256` published by its own lane — lanes publish independently
so a queued macOS runner (capacity constraints) can never block the
other assets. Installers verify the digest before installing, and fail
closed on mismatch. Stable names let the installers
address both `releases/latest/download/<asset>` and a pinned
`releases/download/v<version>/<asset>` without the GitHub API.

Releases are built by `.github/workflows/release.yml` on `v*` tags: each
OS/arch lane runs analyze/test, the `verify_executable.dart` dependency
graph check and standalone smoke test, then `dart compile exe` (ADR-0005).
The tag must match the pubspec version exactly (e.g. `v0.1.0` for
version `0.1.0`); releases are published as stable GitHub Releases —
no alpha/beta/rc prerelease tags.
CI (`.github/workflows/ci.yml`) runs format, analyze, tests and the same
executable smoke on desktop lanes.

## Install contract

- **Per-user, no admin, no Dart/git required.** Windows installs to
  `%LOCALAPPDATA%\Programs\Efs\efs.exe` and adds that folder to the
  **User** PATH via `[Environment]::SetEnvironmentVariable(…, 'User')`
  (never `setx`, never Machine PATH), plus the current session's `$env:Path`.
  Unix installs to `~/.local/bin` and appends one marked `export PATH=…`
  block to `~/.zshrc`/`~/.bashrc` when the folder is not already on PATH.
- Overrides are environment variables (`EFS_VERSION`,
  `EFS_INSTALL_DIR`, `EFS_SKIP_PATH=1`, and `EFS_DOWNLOAD_BASE_URL` for
  mirrors/tests), so the plain `irm … | iex` / `curl … | sh` forms need
  no parameter plumbing.
- After installing, each script smoke-tests the binary: `--version`, then
  a temp-database `init`, which also proves the host SQLite library
  (≥ 3.53.0, ADR-0005) loads. SQLite is **not** bundled.
- Re-running an installer upgrades in place; uninstalling is deleting the
  install folder and its PATH entry (documented in the README).
- The `master`-branch script URLs are mutable; the README recommends the
  tag-pinned raw URLs for reproducibility.

## Alternatives

- **`dart pub global activate` / `dart install`:** require end users to
  have the Dart SDK and a pub.dev publication; both packages are
  `publish_to: none`. Revisit if/when a pub.dev release exists.
- **Build from source in the installer:** requires Dart + git on user
  machines and is slow/fragile; kept as the documented fallback instead.
- **Scoop/Homebrew/winget/apt manifests:** deferred; the one-liner covers
  v1. Code signing/notarization remains the roadmap's later
  production-readiness item, so first-run SmartScreen/Gatekeeper warnings
  are possible until then.
- **`cli_util`:** not a dependency. The shipped CLI spawns no Dart
  subprocesses (ADR-0001 trigger), and the installers are PowerShell/shell.

## Status

Scripts and workflows are implemented in the repository and verified
locally against a locally built executable. First GitHub Release
(and with it, anonymous one-liner installs) is pending the repository
going public and the release workflow's first run; macOS and
Linux-arm64 runtime qualification follows ADR-0005.
