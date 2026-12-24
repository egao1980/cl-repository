#!/usr/bin/env bash
# arrange-native-artifacts.sh restores the execute bit that the artifact
# hop drops (cl-repository#536).
#
#   bash tests/ci/arrange-native-artifacts-test.sh
set -Euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/../../scripts/ci/arrange-native-artifacts.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/arrange-test.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

failures=0
check() {  # check NAME COMMAND...
  local name="$1"; shift
  if "$@"; then printf 'ok   %s\n' "${name}"; else printf 'FAIL %s\n' "${name}"; failures=$((failures + 1)); fi
}

art="${work}/native-artifacts"
mkdir -p "${art}/native-linux-amd64" "${art}/native-darwin-arm64/lib"
# as download-artifact leaves them: mode 644
printf '\177ELF\002\001\001' > "${art}/native-linux-amd64/helper"
printf '\177ELF\002\001\001' > "${art}/native-linux-amd64/libfoo.so"
printf 'data' > "${art}/native-linux-amd64/model.bin"
printf '\317\372\355\376' > "${art}/native-darwin-arm64/lib/helper"
printf '#!/bin/sh\n' > "${art}/native-darwin-arm64/lib/run.sh"
chmod 644 "${art}"/native-linux-amd64/* "${art}"/native-darwin-arm64/lib/*

bash "${script}" "${work}" "${art}" "${work}/platforms.txt" > "${work}/out.log" 2>&1 \
  || { cat "${work}/out.log"; exit 1; }

check "ELF helper is executable" test -x "${work}/lib/linux-amd64/helper"
check "ELF library is executable" test -x "${work}/lib/linux-amd64/libfoo.so"
check "a data file stays as it was" test ! -x "${work}/lib/linux-amd64/model.bin"
check "Mach-O helper is executable" test -x "${work}/lib/darwin-arm64/helper"
check "a #! script is executable" test -x "${work}/lib/darwin-arm64/run.sh"

[[ "${failures}" -eq 0 ]]
