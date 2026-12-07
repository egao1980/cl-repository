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

printf '%d checks, %d failed\n' "${checks}" "${failures}"
[[ "${failures}" -eq 0 ]]
