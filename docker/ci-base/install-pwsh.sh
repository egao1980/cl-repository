#!/usr/bin/env bash
# The upstream release publishes a standalone runtime for each CI architecture.
set -euo pipefail
version=7.7.1
case "$(uname -m)" in
  x86_64)
    arch=x64
    digest=a65a8c81e51dbc4d4f492c737b0a0c635444107748bfb470b04819932dde79eb ;;
  aarch64|arm64)
    arch=arm64
    digest=e406d329edfec0a7c14b97acfce69c58365a4c709c8b682f1b4f71c0988d8ea1 ;;
  *) echo "unsupported PowerShell architecture: $(uname -m)" >&2; exit 1 ;;
esac
CL_REPO_CI_DOWNLOADS=/tmp/cl-repo-ci-downloads
# shellcheck source=/dev/null
source /tmp/fetch.sh
asset="powershell-${version}-linux-${arch}.tar.gz"
archive="$(fetch "https://github.com/PowerShell/PowerShell/releases/download/v${version}/${asset}" "${asset}")"
printf '%s  %s\n' "$digest" "$archive" | sha256sum --check -
mkdir -p /opt/powershell
tar -xzf "$archive" -C /opt/powershell
chmod +x /opt/powershell/pwsh
ln -s /opt/powershell/pwsh /usr/local/bin/pwsh
rm -f "$archive"
