#!/bin/sh
# Copyright 2026 the Efs authors
# SPDX-License-Identifier: Apache-2.0
#
# efs one-line installer for macOS/Linux, per-user, no sudo required.
#
#   curl -fsSL https://raw.githubusercontent.com/everestz-ai/efs/master/install.sh | sh
#
# Downloads the prebuilt efs binary for this OS/arch from the GitHub
# Release, verifies its SHA-256 against the release checksums.txt,
# installs it to ~/.local/bin, adds that folder to PATH via your shell
# rc file, and smoke-tests the result. Re-running upgrades efs.
#
# Environment overrides:
#   EFS_VERSION            Release tag to install, e.g. "v0.1.0"
#                          (default: latest release; leading "v" optional)
#   EFS_INSTALL_DIR        Install folder (default: $HOME/.local/bin)
#   EFS_DOWNLOAD_BASE_URL  Flat base URL serving <asset> + checksums.txt
#                          (default: GitHub Releases for everestz-ai/efs;
#                          intended for mirrors and local testing)
#   EFS_SKIP_PATH=1        Do not modify PATH or shell rc files
set -eu

repo='everestz-ai/efs'

os=$(uname -s)
arch=$(uname -m)
case "$os-$arch" in
  Darwin-arm64)   asset='efs-macos-arm64' ;;
  Darwin-x86_64)  asset='efs-macos-x64' ;;
  Linux-x86_64)   asset='efs-linux-x64' ;;
  Linux-aarch64|Linux-arm64) asset='efs-linux-arm64' ;;
  *)
    echo "error: efs provides binaries for macOS/Linux x64/arm64 only (detected: $os/$arch)." >&2
    echo 'On Windows use install.ps1; to build from source see the README.' >&2
    exit 1
    ;;
esac

version=${EFS_VERSION:-}
case "$version" in
  v*|'') ;;
  *) version="v$version" ;;
esac

if [ -n "${EFS_DOWNLOAD_BASE_URL:-}" ]; then
  base=${EFS_DOWNLOAD_BASE_URL%/}
  asset_url="$base/$asset"
  checksums_url="$base/checksums.txt"
elif [ -n "$version" ]; then
  asset_url="https://github.com/$repo/releases/download/$version/$asset"
  checksums_url="https://github.com/$repo/releases/download/$version/checksums.txt"
else
  asset_url="https://github.com/$repo/releases/latest/download/$asset"
  checksums_url="https://github.com/$repo/releases/latest/download/checksums.txt"
fi

install_dir=${EFS_INSTALL_DIR:-"$HOME/.local/bin"}
mkdir -p "$install_dir"

tmp="$install_dir/.efs-download.tmp"
checksums_tmp="$install_dir/.checksums.tmp"
cleanup() {
  rm -f "$tmp" "$checksums_tmp"
}
trap cleanup EXIT INT TERM

download() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL -o "$1" "$2"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$1" "$2"
  else
    echo 'error: install.sh needs curl or wget to download efs.' >&2
    exit 1
  fi
}

echo "Downloading $asset ..."
download "$tmp" "$asset_url"
download "$checksums_tmp" "$checksums_url"

expected=$(awk -v a="$asset" '$2 == a || $2 == "*" a { print $1; exit }' "$checksums_tmp")
if [ -z "$expected" ]; then
  echo "error: checksums.txt contains no entry for $asset; refusing to install." >&2
  exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
  # Strip a leading backslash: coreutils escapes the output line when
  # the filename contains backslashes or newlines.
  actual=$(sha256sum "$tmp" | awk '{ h = $1; sub(/^\\/, "", h); print h }')
elif command -v shasum >/dev/null 2>&1; then
  actual=$(shasum -a 256 "$tmp" | awk '{ h = $1; sub(/^\\/, "", h); print h }')
else
  echo 'error: install.sh needs sha256sum or shasum to verify the download.' >&2
  exit 1
fi
if [ "$actual" != "$expected" ]; then
  echo "error: SHA-256 mismatch for $asset (expected $expected, got $actual); refusing to install." >&2
  exit 1
fi

dest="$install_dir/efs"
mv "$tmp" "$dest"
chmod +x "$dest"

if [ "${EFS_SKIP_PATH:-}" != '1' ]; then
  case ":$PATH:" in
    *":$install_dir:"*) ;;
    *)
      case "${SHELL##*/}" in
        zsh) rc_file="$HOME/.zshrc" ;;
        bash) rc_file="$HOME/.bashrc" ;;
        *) rc_file='' ;;
      esac
      if [ -n "$rc_file" ]; then
        touch "$rc_file"
        if ! grep -q '# efs installer' "$rc_file"; then
          printf '\n# efs installer\nexport PATH="%s:$PATH"\n' "$install_dir" >> "$rc_file"
          echo "Added $install_dir to PATH in $rc_file."
        fi
      fi
      PATH="$install_dir:$PATH"
      export PATH
      ;;
  esac
fi

# Smoke test: --version proves the binary runs; a temp-database init
# additionally proves the host SQLite library (3.53.0+) loads.
"$dest" --version >/dev/null
smoke_dir=$(mktemp -d)
smoke_db="$smoke_dir/smoke.db"
if ! "$dest" --db "$smoke_db" init >/dev/null 2>&1; then
  rm -rf "$smoke_dir"
  echo 'error: installed efs could not initialize a workspace.' >&2
  echo 'Efs needs SQLite 3.53.0 or newer from the host (libsqlite3.so.0 on Linux;' >&2
  echo 'the OS library or Homebrew opt/sqlite on macOS). See the README / ADR-0005.' >&2
  exit 1
fi
rm -rf "$smoke_dir"

version_out=$("$dest" --version)
echo ''
echo "efs installed to $dest"
echo "Version: $version_out"
echo 'Open a new terminal, then run: efs --version'
echo 'Upgrade: re-run this installer. Uninstall: rm '"$dest"' and remove the "# efs installer" PATH block from your shell rc file.'
