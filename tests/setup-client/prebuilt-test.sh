#!/usr/bin/env bash
# Unit tests for prebuilt.sh's version choice (cl-repository#356): right after
# a release, latest names a version whose cl-repo-bin tag publish-client-bin
# has not pushed yet. resolve takes the newest older prebuilt client then.
#
#   bash tests/setup-client/prebuilt-test.sh
#
# A stub `oras` (a shell function) stands for the registry.
set -Euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/../../.github/actions/setup-client/prebuilt.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/prebuilt-test.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

unset GITHUB_TOKEN GITHUB_ACTIONS CL_REPO_CLIENT_PREBUILT
export CL_REPOSITORY_PLATFORM=linux/amd64
export CL_REPOSITORY_CLIENT_IMAGE=r/ns/cl-repository-client
export HOME="${work}/home"

# shellcheck source=../../.github/actions/setup-client/prebuilt.sh
source "${script}"
set +e

failures=0
checks=0
check() {  # check NAME EXPECTED ACTUAL
  checks=$((checks + 1))
  if [[ "$2" == "$3" ]]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"
    failures=$((failures + 1))
  fi
}

# The registry: LATEST is the anchor's version, BIN_TAGS the cl-repo-bin tags.
LATEST=0.30.1
BIN_TAGS=""
oras() {
  case "$1 $2" in
    "manifest fetch")
      if [[ "$3" == --descriptor ]]; then
        local tag="${4##*:}"
        if [[ "${4%:*}" == r/ns/cl-repo-bin && " ${BIN_TAGS} " == *" ${tag} "* ]]; then
          printf '{"digest":"sha256:%s"}' "${tag}"
          return 0
        fi
        return 1
      fi
      [[ "$3" == r/ns/cl-repository-client:latest ]] || return 1
      printf '{"artifactType":"system-name","annotations":{"org.opencontainers.image.version":"%s"}}' "${LATEST}"
      ;;
    "repo tags")
      [[ "$3" == r/ns/cl-repo-bin ]] || return 1
      # shellcheck disable=SC2086  # one tag per word
      printf '%s\n' ${BIN_TAGS} latest-linux-amd64
      ;;
    *) return 0 ;;
  esac
}

# resolve_with MODE VERSION: "key=value ..." outputs, the warning, the exit.
resolve_with() {
  local out="${work}/out" err="${work}/err" status
  : > "${out}"
  # shellcheck disable=SC2034  # prebuilt.sh reads them
  (
    MODE="$1"
    VERSION="$2"
    GITHUB_OUTPUT="${out}"
    resolve
  ) > /dev/null 2> "${err}"
  status=$?
  printf '%s|%s|%s' \
    "$(grep -E '^(use|version|digest)=' "${out}" | tr '\n' ' ' | sed 's/ $//')" \
    "$(grep -c 'warning' "${err}")" \
    "${status}"
}

# --- newest_bin_version ---
tags=$'0.29.0-linux-amd64\n0.30.0-linux-amd64\n0.30.0-darwin-arm64\n0.30.10-linux-amd64\nlatest-linux-amd64\n0.31.0-linux-amd64\r'
check "highest version not above max" "0.30.10" \
  "$(printf '%s\n' "${tags}" | newest_bin_version 0.30.11 linux-amd64)"
check "versions compare as numbers" "0.30.0" \
  "$(printf '%s\n' "${tags}" | newest_bin_version 0.30.9 linux-amd64)"
check "other platforms do not count" "0.30.0" \
  "$(printf '%s\n' "${tags}" | newest_bin_version 0.31.0 darwin-arm64)"
check "nothing for the platform" "" \
  "$(printf '%s\n' "${tags}" | newest_bin_version 0.31.0 windows-amd64)"

# --- resolve ---
BIN_TAGS="0.30.0-linux-amd64 0.30.1-linux-amd64"
check "latest with its prebuilt client" \
  "use=true digest=sha256:0.30.1-linux-amd64 version=0.30.1|0|0" \
  "$(resolve_with true latest)"

BIN_TAGS="0.29.0-linux-amd64 0.30.0-linux-amd64 0.30.1-darwin-arm64"
check "latest before its prebuilt publish: the newest older one, warned (#356)" \
  "use=true digest=sha256:0.30.0-linux-amd64 version=0.30.0|1|0" \
  "$(resolve_with true latest)"
check "the same in auto mode" \
  "use=true digest=sha256:0.30.0-linux-amd64 version=0.30.0|1|0" \
  "$(resolve_with auto "")"
check "an explicit version is not swapped (true fails)" \
  "|0|1" \
  "$(resolve_with true 0.30.1)"
check "an explicit version is not swapped (auto takes the source)" \
  "use=false|0|0" \
  "$(resolve_with auto 0.30.1)"

check "a version setup-lisp resolved from latest is swapped" \
  "use=true digest=sha256:0.30.0-linux-amd64 version=0.30.0|1|0" \
  "$(CL_REPO_PREBUILT_FROM_LATEST=true resolve_with true 0.30.1)"
check "setup-lisp with a pinned version: not swapped" \
  "|0|1" \
  "$(CL_REPO_PREBUILT_FROM_LATEST=false resolve_with true 0.30.1)"

BIN_TAGS="0.31.0-linux-amd64"
check "a newer prebuilt client than latest is not taken" \
  "use=false|0|0" \
  "$(resolve_with auto latest)"

BIN_TAGS=""
check "no prebuilt client at all: auto takes the source" \
  "use=false|0|0" \
  "$(resolve_with auto latest)"
check "no prebuilt client at all: true fails" \
  "|0|1" \
  "$(resolve_with true latest)"

printf '%d checks, %d failed\n' "${checks}" "${failures}"
[[ "${failures}" -eq 0 ]]
