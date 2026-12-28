#!/usr/bin/env bash
# setup-client.sh gets the client's packages with the client that is installed
# already, and falls back to oras (cl-repository#645).
#
#   bash tests/setup-client/installed-client-test.sh
#
# A stub stands for the installed client. No network, no Lisp.
# shellcheck source-path=SCRIPTDIR
set -Euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/setup-client-test.XXXXXX")"
trap 'rm -rf "${work}"' EXIT
unset CL_REPOSITORY_PLATFORM CL_REPOSITORY_SYSTEMS CL_REPOSITORY_INSTALLED_CLIENT

# shellcheck source=../../.github/actions/setup-client/setup-client.sh
source "${here}/../../.github/actions/setup-client/setup-client.sh"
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

stage="${work}/a tree"
mkdir -p "${stage}"
cat > "${work}/new-client" <<'STUB'
#!/bin/sh
echo "$@" | sed "s,$2,DIR," > "$(dirname "$0")/args"
mkdir -p "$2/babel-0.5.0" "$2/rove-0.16.3" "$2/rove-fixtures-0.1.2"
echo "3 packages added"
STUB
cat > "${work}/old-client" <<'STUB'
#!/bin/sh
echo "cl-repo: building the saved image"
echo "Unknown command: client-deps"
echo "usage ..."
exit 1
STUB
chmod +x "${work}/new-client" "${work}/old-client"

deps_with_installed_client "${stage}" babel
check "no installed client: oras does it" "1" "$?"

export CL_REPOSITORY_INSTALLED_CLIENT="${work}/old-client"
out="$(deps_with_installed_client "${stage}" babel)"
check "an older client: oras does it" "1" "$?"
check "and the log says why" \
  "  the installed cl-repo cannot do it (Unknown command: client-deps); pulling with oras" "${out}"

export CL_REPOSITORY_INSTALLED_CLIENT="${work}/new-client"
CL_REPOSITORY_PLATFORM=darwin/amd64 deps_with_installed_client "${stage}" babel
check "another platform than the client's own: oras does it" "1" "$?"

out="$(deps_with_installed_client "${stage}" babel rove-fixtures)"
check "a client that can" "0" "$?"
check "says what it did" "  3 packages added" "${out}"
check "gets the seeds and the registry" \
  "client-deps DIR babel rove-fixtures --registry https://ghcr.io --namespace egao1980/cl-systems" \
  "$(cat "${work}/args")"
check "rove stays out of the client tree, rove-fixtures does not" \
  "babel-0.5.0 rove-fixtures-0.1.2" "$(cd "${stage}" && echo *)"

printf '%d checks, %d failed\n' "${checks}" "${failures}"
[[ "${failures}" -eq 0 ]]
