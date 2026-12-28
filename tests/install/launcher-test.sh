#!/usr/bin/env bash
# install.sh's `cl-repo` runs the client it was installed with
# (cl-repository#621). CL_REPOSITORY_DEST at run time still wins.
#
#   bash tests/install/launcher-test.sh
#
# install.sh runs beside a stub setup-client.sh: the "client" it installs is a
# launcher that prints its own version and arguments. No network, no Lisp.
set -Euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/cl-repo-install-test.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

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

mkdir -p "${work}/src/.github/actions/setup-client" "${work}/stubs" "${work}/home"
cp "${here}/../../install.sh" "${work}/src/install.sh"
cat > "${work}/src/.github/actions/setup-client/setup-client.sh" <<'STUB'
#!/usr/bin/env bash
client="${CL_REPOSITORY_DEST}/cl-oci-${STUB_VERSION}"
mkdir -p "${client}/roswell"
if [[ -n "${CL_REPOSITORY_INSTALLED_CLIENT:-}" ]]; then
  echo "installed: $("${CL_REPOSITORY_INSTALLED_CLIENT}" client-deps x)"
else
  echo "installed: none"
fi
: > "${client}/roswell/cl-repo.ros"
# "crash CODE" ends as the real client does after a command that ended with
# CODE: the whole code in the file, its low bits to the shell.
cat > "${client}/roswell/cl-repo" <<CLIENT
#!/bin/sh
if [ "\$1" = crash ]; then
  echo "\$2" > "\$(cygpath -u "\$CL_REPO_EXIT_CODE_FILE")"
  exit 9
fi
[ "\$1" = exit ] && exit "\$2"
echo "cl-repo ${STUB_VERSION} \$*"
CLIENT
STUB
for tool in ros oras; do
  printf '#!/bin/sh\nexit 0\n' > "${work}/stubs/${tool}"
  chmod +x "${work}/stubs/${tool}"
done

export HOME="${work}/home" PATH="${work}/stubs:${PATH}"
unset CL_REPOSITORY_DEST CL_REPOSITORY_CLIENT_DIR CL_REPO_BIN_DIR

install() {  # install VERSION [VAR=VALUE ...]
  local version="$1"
  shift
  env STUB_VERSION="${version}" "$@" bash "${work}/src/install.sh" > "${work}/install.log" 2>&1 \
    || { cat "${work}/install.log"; echo "FAIL install.sh ${version}"; exit 1; }
}

other="${work}/it's a \$dir/client"
mkdir -p "$(dirname "${other}")"
install 1.0.0
check "the first install has no client to use (#645)" "installed: none" "$(grep '^installed:' "${work}/install.log")"
install 2.0.0 CL_REPOSITORY_DEST="${other}" CL_REPO_BIN_DIR="${work}/other-bin"

check "the default install runs its client" \
  "cl-repo 1.0.0 --version" "$("${HOME}/.local/bin/cl-repo" --version 2>&1)"
check "an install in another directory runs its own client" \
  "cl-repo 2.0.0 --version" "$("${work}/other-bin/cl-repo" --version 2>&1)"
check "CL_REPOSITORY_DEST at run time wins" \
  "cl-repo 1.0.0 --version" \
  "$(CL_REPOSITORY_DEST="${HOME}/.cl-repository-client" "${work}/other-bin/cl-repo" --version 2>&1)"

install 2.1.0 CL_REPOSITORY_DEST="${other}" CL_REPO_BIN_DIR="${work}/other-bin"
check "an upgrade can use the client it replaces (#645)" \
  "installed: cl-repo 2.0.0 client-deps x" "$(grep '^installed:' "${work}/install.log")"
check "an upgrade there is found" \
  "cl-repo 2.1.0 --version" "$("${work}/other-bin/cl-repo" --version 2>&1)"

if [[ -f "${work}/other-bin/cl-repo.cmd" ]]; then
  check "cl-repo.cmd runs the same client" "cl-repo 2.1.0 --version" \
    "$(MSYS_NO_PATHCONV=1 cmd.exe /c "$(cygpath -w "${work}/other-bin/cl-repo.cmd")" --version 2>&1 | tr -d '\r')"
  code_of() {  # code_of ARGS...: %ERRORLEVEL% after cl-repo.cmd ARGS
    printf '@call "%s" %s\r\n@echo %%ERRORLEVEL%%\r\n' "$(cygpath -w "${work}/other-bin/cl-repo.cmd")" "$*" > "${work}/code.cmd"
    MSYS_NO_PATHCONV=1 cmd.exe /c "$(cygpath -w "${work}/code.cmd")" 2>&1 | tr -d '\r'
  }
  check "cl-repo.cmd passes on a crash's 32 bits (#614)" "-1073740791" "$(code_of crash -1073740791)"
  check "cl-repo.cmd passes on a small code" "3" "$(code_of exit 3)"
  check "cl-repo.cmd passes on success" "0" "$(code_of exit 0)"
  check "cl-repo.cmd leaves no directory behind" "" \
    "$(ls -d "$(cygpath -u "${TEMP}")"/cl-repo-exit-* 2>/dev/null)"
fi

printf '%d checks, %d failed\n' "${checks}" "${failures}"
[[ "${failures}" -eq 0 ]]
