#!/usr/bin/env bash
# Unit tests for setup-roswell's macOS install choice (cl-repository#357): an
# installed Roswell, a HEAD build included, is kept; only what is missing is
# installed.
#
#   bash tests/setup-roswell/macos-install-test.sh
#
# A stub `brew` and stub ros / sbcl on PATH stand for the machine.
set -Euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/../../.github/actions/setup-roswell/macos-install.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/setup-roswell-test.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

# shellcheck source=../../.github/actions/setup-roswell/macos-install.sh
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

# machine DIR "BREW_FORMULAE" "COMMANDS": a brew that lists BREW_FORMULAE
# (formula=version), and the COMMANDS on PATH. Prints the missing formulae.
machine() {
  local dir="$1" c
  mkdir -p "${dir}"
  # shellcheck disable=SC2016  # $… belong to the stub
  printf '#!/bin/sh\n[ "$1 $2" = "list --versions" ] || exit 1\nfor kv in %s; do\n  [ "${kv%%%%=*}" = "$3" ] && { echo "$3 ${kv#*=}"; exit 0; }\ndone\nexit 1\n' "$2" > "${dir}/brew"
  chmod +x "${dir}/brew"
  for c in $3; do
    printf '#!/bin/sh\nexit 0\n' > "${dir}/${c}"
    chmod +x "${dir}/${c}"
  done
  ( PATH="${dir}:/usr/bin:/bin"; missing_formulae | tr '\n' ' ' | sed 's/ $//' )
}

check "nothing installed: both" "roswell sbcl" "$(machine "${work}/a" "" "")"
check "Homebrew roswell HEAD counts as installed (#357)" "" \
  "$(machine "${work}/b" "roswell=HEAD-6693cc7 sbcl=2.6.11" "")"
check "a release roswell counts" "sbcl" "$(machine "${work}/c" "roswell=26.10.119" "")"
check "ros on PATH outside Homebrew counts" "" "$(machine "${work}/d" "" "ros sbcl")"
check "only sbcl on PATH" "roswell" "$(machine "${work}/e" "" "sbcl")"

# Homebrew's 26.10.119 neither installs nor starts native CCL on arm64.
# Exercise main with a bottle already in PATH and with no Roswell installed.
mac_job() (
  export RUNNER_ENVIRONMENT="$1" RUNNER_ARCH="$2" EXTRA_LISP="$3"
  export RUNNER_TEMP="${work}" GITHUB_PATH="${work}/paths"
  : > "${GITHUB_PATH}"
  PATH="${5:+$5:}${work}/$4:/usr/bin:/bin"
  brew() {
    case "$1" in
      shellenv) : ;;
      --prefix) echo /brew ;;
      list) command -v ros >/dev/null ;;
      install) echo "brew $*" >> "${GITHUB_PATH}" ;;
    esac
  }
  install_ccl_roswell() {
    mkdir -p "$1/bin"
    printf '#!/bin/sh\necho "$*" >> "$RUNNER_TEMP/ros-started"\n' > "$1/bin/ros"
    chmod +x "$1/bin/ros"
  }
  main >/dev/null
  if [[ -n "${5:-}" ]]; then
    grep -v "^brew install" "${GITHUB_PATH}" | paste -sd: -
  else
    tail -1 "${GITHUB_PATH}"
  fi
)
check "hosted arm64 CCL selects native-capable ros ahead of the bottle" "${work}/roswell-ccl/bin" \
  "$(mac_job github-hosted ARM64 ccl-bin/1.14 d)"
check "hosted arm64 CCL cold install" "${work}/roswell-ccl/bin" \
  "$(mac_job github-hosted ARM64 ccl-bin/1.14 e)"
check "no implicit sbcl-bin install before system SBCL setup" "no" \
  "$(if [[ -f "${work}/ros-started" ]]; then echo yes; else echo no; fi)"
check "shared Mac keeps its Roswell" /brew/bin "$(mac_job self-hosted ARM64 ccl-bin/1.14 d)"
check "Intel CCL keeps the bottle" /brew/bin "$(mac_job github-hosted X64 ccl-bin/1.14 d)"
check "SBCL-only jobs keep the bottle" /brew/bin "$(mac_job github-hosted ARM64 '' d)"
# #604: setup-uv ran first, and the job's PATH already has brew's bin behind it.
check "brew's bin already on PATH is not added in front again (#604)" "${HOME}/.roswell/bin" \
  "$(mac_job self-hosted ARM64 '' d /uv/bin:/brew/bin)"
check "a path that only starts like brew's bin does not count" "${HOME}/.roswell/bin:/brew/bin" \
  "$(mac_job self-hosted ARM64 '' d /brew/bin2)"
check "the private Roswell still goes in front" "${HOME}/.roswell/bin:${work}/roswell-ccl/bin" \
  "$(mac_job github-hosted ARM64 ccl-bin/1.14 d /brew/bin)"

printf '%d checks, %d failed\n' "${checks}" "${failures}"
[[ "${failures}" -eq 0 ]]
