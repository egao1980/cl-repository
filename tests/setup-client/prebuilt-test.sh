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

# ci-base pins a release even when building latest. A missing binary
# must use the source of that release, never an earlier binary (#317).
bake_with() (
  VERSION="$1"
  DEST="${work}/client"
  DEST_IN="${DEST}"
  main() { echo "source ${VERSION}"; }
  install() {
    echo "binary ${CL_REPO_PREBUILT_VERSION} ${CL_REPO_PREBUILT_REF} ${CL_REPO_PREBUILT_DIR}"
  }
  bake | tail -1
)
BIN_TAGS="0.30.0-linux-amd64"
check "ci-base does not roll latest back" "source latest" "$(bake_with latest)"
check "ci-base pins the requested version and digest" \
  "binary 0.30.0 r/ns/cl-repo-bin@sha256:0.30.0-linux-amd64 ${work}/client" \
  "$(bake_with 0.30.0)"
BIN_TAGS="0.30.1-linux-amd64"
check "ci-base takes a matching latest" \
  "binary 0.30.1 r/ns/cl-repo-bin@sha256:0.30.1-linux-amd64 ${work}/client" \
  "$(bake_with latest)"
check "ci-base respects source mode" "source latest" \
  "$(CL_REPO_CLIENT_PREBUILT=false bake_with latest)"

# A new Homebrew SBCL can have a matching build without changing the
# digest of the original version/platform tag.
export CL_REPOSITORY_PLATFORM=darwin/arm64
ros() { :; }  # no Roswell Lisp: the sbcl on PATH decides
sbcl() { echo "SBCL 2.6.12"; }
BIN_TAGS="0.30.1-darwin-arm64 0.30.1-darwin-arm64-sbcl-2.6.12"
check "macOS prefers the matching SBCL build" \
  "use=true digest=sha256:0.30.1-darwin-arm64-sbcl-2.6.12 version=0.30.1|0|0" \
  "$(resolve_with auto 0.30.1)"
sbcl() { echo "SBCL 2.6.13"; }
check "no SBCL build yet keeps the original platform tag" \
  "use=true digest=sha256:0.30.1-darwin-arm64 version=0.30.1|0|0" \
  "$(resolve_with auto 0.30.1)"
# The job's Lisp is Roswell's (cl-repository#534): its SBCL picks the tag,
# not another sbcl on PATH. A Roswell build (X.roswell) has no tag of its own.
ros() { echo "SBCL 2.6.12"; }
check "Roswell's SBCL picks the matching build" \
  "use=true digest=sha256:0.30.1-darwin-arm64-sbcl-2.6.12 version=0.30.1|0|0" \
  "$(resolve_with auto 0.30.1)"
ros() { echo "SBCL 2.6.10.roswell"; }
check "a Roswell-built SBCL keeps the original platform tag" \
  "use=true digest=sha256:0.30.1-darwin-arm64 version=0.30.1|0|0" \
  "$(resolve_with auto 0.30.1)"
check "the version as the Lisp reports it" "2.6.10.roswell" "$(job_sbcl_version)"
unset -f ros

printf '%d checks, %d failed\n' "${checks}" "${failures}"
[[ "${failures}" -eq 0 ]]
