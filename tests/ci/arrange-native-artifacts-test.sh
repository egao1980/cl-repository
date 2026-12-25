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

# A run's only artifact is unpacked with no directory of its name
# (cl-repository#587): the name comes as the fourth argument.
lone="${work}/lone"
mkdir -p "${lone}/native-artifacts"
printf 'MZ' > "${lone}/native-artifacts/SDL3.dll"
bash "${script}" "${lone}" "${lone}/native-artifacts" "${lone}/platforms.txt" native-windows-amd64 > "${lone}/out.log" 2>&1
check "a lone artifact arranges" test "$?" -eq 0
check "a lone artifact's file is under its platform" test -f "${lone}/lib/windows-amd64/SDL3.dll"
check "a lone artifact's platform is listed" grep -qx 'windows/amd64' "${lone}/platforms.txt"

nested="${work}/lone-nested"
mkdir -p "${nested}/native-artifacts/lib" "${nested}/native-artifacts/grovel"
printf '\177ELF\002\001\001' > "${nested}/native-artifacts/lib/libfoo.so"
printf 'x' > "${nested}/native-artifacts/grovel/foo.grovel"
bash "${script}" "${nested}" "${nested}/native-artifacts" "${nested}/platforms.txt" native-linux-arm64 > "${nested}/out.log" 2>&1
check "a lone nested artifact arranges" test "$?" -eq 0
check "a lone nested artifact's library" test -f "${nested}/lib/linux-arm64/libfoo.so"
check "a lone nested artifact's grovel file" test -f "${nested}/grovel/linux-arm64/foo.grovel"

noname="${work}/lone-noname"
mkdir -p "${noname}/native-artifacts"
printf 'MZ' > "${noname}/native-artifacts/SDL3.dll"
bash "${script}" "${noname}" "${noname}/native-artifacts" "${noname}/platforms.txt" > "${noname}/out.log" 2>&1
check "files with no directory and no name are refused" test "$?" -ne 0
check "the refusal says what is missing" grep -q 'no lone artifact name' "${noname}/out.log"

badname="${work}/lone-badname"
mkdir -p "${badname}/native-artifacts"
printf 'MZ' > "${badname}/native-artifacts/SDL3.dll"
bash "${script}" "${badname}" "${badname}/native-artifacts" "${badname}/platforms.txt" synced-source > "${badname}/out.log" 2>&1
check "a name that is not native-<os>-<arch> is refused" test "$?" -ne 0

[[ "${failures}" -eq 0 ]]
