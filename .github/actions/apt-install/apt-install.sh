#!/usr/bin/env bash
# apt-get install PACKAGES with checked package lists.
#
# - `apt-get update` exits 0 when a source fails, so an install could run
#   against empty lists: "build-essential has no installation candidate".
#   Here a fetch error fails the update (Error-Mode=any) and the install is
#   simulated first; both are retried with backoff, update output shown.
# - ubuntu-26.04 image 20261207.23.1 had no Ubuntu source at all (only
#   packages.microsoft.com). Then the Ubuntu archive is added (deb822).
set -euo pipefail
(( $# )) || exit 0

# An Ubuntu archive URI, or the Azure mirror list (mirror+file:…apt-mirrors.txt).
has_ubuntu_source() {
  grep -rqsE '^[^#]*(ubuntu\.com|apt-mirrors\.txt)' /etc/apt/sources.list /etc/apt/sources.list.d/
}

add_ubuntu_source() {
  # shellcheck source=/dev/null
  . /etc/os-release
  local uri sec
  case "$(dpkg --print-architecture)" in
    amd64|i386) uri=http://archive.ubuntu.com/ubuntu sec=http://security.ubuntu.com/ubuntu ;;
    *) uri=http://ports.ubuntu.com/ubuntu-ports sec=$uri ;;
  esac
  echo "::warning::no Ubuntu apt source on this runner; adding ${uri}"
  sudo tee /etc/apt/sources.list.d/cl-ci-ubuntu.sources >/dev/null <<EOF
Types: deb
URIs: ${uri}
Suites: ${VERSION_CODENAME} ${VERSION_CODENAME}-updates ${VERSION_CODENAME}-backports
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: ${sec}
Suites: ${VERSION_CODENAME}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
}

tries=5
for try in $(seq 1 "$tries"); do
  has_ubuntu_source || add_ubuntu_source
  updated=1
  sudo apt-get update -o APT::Update::Error-Mode=any -o Acquire::Retries=3 || updated=0
  if sudo apt-get install -s --no-install-recommends "$@" >/dev/null; then
    (( updated || try == tries )) && break
  elif (( try == tries )); then
    echo "::error::apt: $* not installable after ${tries} tries"
    exit 1
  fi
  echo "::warning::apt update or lists incomplete (try ${try}/${tries})"
  sleep $(( try * 10 ))
done
sudo apt-get install -y --no-install-recommends -o Acquire::Retries=3 "$@"
