#!/usr/bin/env bash
# Unit tests for setup-client.sh's platform choice (cl-repository#301): the
# native overlays it pulls match the Lisp that loads the client, not uname.
#
#   bash tests/setup-client/platform-test.sh
#
# Stub `ros` and `uname` on PATH stand for the Lisp and the machine. With a
# real ros on PATH, the last check also asks that Lisp.
# shellcheck source-path=SCRIPTDIR
set -Euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/../../.github/actions/setup-client/setup-client.sh"
real_path="${PATH}"
work="$(mktemp -d "${TMPDIR:-/tmp}/setup-client-test.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

# shellcheck source=../../.github/actions/setup-client/setup-client.sh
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

# stubs DIR UNAME_S UNAME_M [ROS_OUTPUT]: a uname, and a ros that prints
# ROS_OUTPUT and records its arguments (no ros when ROS_OUTPUT is "-").
stubs() {
  local dir="$1"
  mkdir -p "${dir}"
  # shellcheck disable=SC2016  # $1 belongs to the stub
  printf '#!/bin/sh\ncase "$1" in -s) echo %s ;; -m) echo %s ;; esac\n' "$2" "$3" > "${dir}/uname"
  chmod +x "${dir}/uname"
  if [[ "${4:--}" != "-" ]]; then
    printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/ros.args"\nprintf "%%b" "%s"\n' "${dir}" "$4" > "${dir}/ros"
    chmod +x "${dir}/ros"
  fi
}

# choose DIR [VAR=VALUE...]: PLATFORM|PLATFORM_FROM with only DIR and the
# system directories on PATH, or "died: <message>".
choose() {
  local dir="$1"
  shift
  (
    for kv in "$@"; do export "${kv?}"; done
    PATH="${dir}:/usr/bin:/bin"
    out="$(choose_platform 2>&1 && printf '%s|%s' "${PLATFORM}" "${PLATFORM_FROM}")" \
      || { printf 'died: %s' "${out}"; exit 0; }
    printf '%s' "${out}"
  )
}

unset CL_REPOSITORY_PLATFORM CL_REPOSITORY_LISP

# --- override ---
stubs "${work}/o" Darwin arm64 'cl-repo-platform darwin/arm64\n'
check "override wins over the Lisp" \
  "darwin/amd64|CL_REPOSITORY_PLATFORM" \
  "$(choose "${work}/o" CL_REPOSITORY_PLATFORM=darwin/amd64)"
check "override takes uname spellings" \
  "linux/arm64|CL_REPOSITORY_PLATFORM" \
  "$(choose "${work}/o" CL_REPOSITORY_PLATFORM=Linux/aarch64)"
check "override x86_64 is amd64" \
  "darwin/amd64|CL_REPOSITORY_PLATFORM" \
  "$(choose "${work}/o" CL_REPOSITORY_PLATFORM=darwin/x86_64)"
check "a bad override fails" \
  "died: setup-client: CL_REPOSITORY_PLATFORM must be os/arch, e.g. darwin/amd64 (got 'amd64')" \
  "$(choose "${work}/o" CL_REPOSITORY_PLATFORM=amd64)"

# --- the Lisp's features win over uname (Rosetta) ---
stubs "${work}/r" Darwin arm64 'Welcome\ncl-repo-platform darwin/amd64\n'
check "x86_64 Lisp on an arm64 Mac gets darwin/amd64" \
  "darwin/amd64|the Lisp (ros); this machine is darwin/arm64" \
  "$(choose "${work}/r")"
check "CL_REPOSITORY_LISP names the Lisp" \
  "darwin/amd64|the Lisp (ros -L ccl-bin); this machine is darwin/arm64" \
  "$(choose "${work}/r" CL_REPOSITORY_LISP=ccl-bin)"
check "ros gets -L and +Q" \
  "-L ccl-bin +Q" \
  "$(head -3 "${work}/r/ros.args" | tr '\n' ' ' | sed 's/ $//')"

stubs "${work}/n" Linux x86_64 'cl-repo-platform linux/amd64\r\n'
check "native Lisp, CRLF output" "linux/amd64|the Lisp (ros)" "$(choose "${work}/n")"

# --- fallbacks ---
stubs "${work}/d" Darwin arm64 'debugger invoked on a READER-ERROR\n0] '
check "a Lisp that does not answer falls back to uname" \
  "darwin/arm64|uname (no Lisp answered)" \
  "$(choose "${work}/d")"
check "a named Lisp that does not answer fails" \
  "died: setup-client: could not ask ros -L ccl-bin for its platform; set CL_REPOSITORY_PLATFORM=os/arch" \
  "$(choose "${work}/d" CL_REPOSITORY_LISP=ccl-bin)"
if [[ ! -x /usr/bin/ros && ! -x /bin/ros ]]; then
  stubs "${work}/x" Linux aarch64 -
  check "no ros: uname" "linux/arm64|uname (no Lisp answered)" "$(choose "${work}/x")"
fi

# --- pull_args: the chosen platform's overlay, or the generic manifest ---
fetch_manifest() {
  printf '%s' '{"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[
    {"digest":"sha256:generic"},
    {"digest":"sha256:arm","platform":{"os":"darwin","architecture":"arm64"}},
    {"digest":"sha256:lin","platform":{"os":"linux","architecture":"amd64"}}]}'
}
PLATFORM=darwin/arm64
check "overlay for the platform" "--platform darwin/arm64 r/ssl:1" "$(pull_args r/ssl:1 2>/dev/null)"
PLATFORM=darwin/amd64
check "no overlay: the generic manifest" "r/ssl@sha256:generic" "$(pull_args r/ssl:1 2>/dev/null)"
check "no overlay: says so" \
  "  r/ssl:1 has no darwin/amd64 overlay (it has darwin/arm64, linux/amd64): its native libraries come from the system" \
  "$(pull_args r/ssl:1 2>&1 >/dev/null)"
fetch_manifest() {
  printf '%s' '{"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"digest":"sha256:src"}]}'
}
check "source-only index: no note" "r/yason@sha256:src|" \
  "$(pull_args r/yason:1 2>"${work}/err")|$(cat "${work}/err")"

# --- qlfile_seeds: the client's bootstrap deps; rove and dev-only lines out ---
printf '%s\n' 'ql yason' '# a comment' 'github egao1980/cl-stack-pathlib # dev-only: tests' \
  'github egao1980/rove' 'github egao1980/crypto-protocol # SHA' 'ql yason' > "${work}/qlfile"
check "qlfile seeds skip rove and dev-only" "yason crypto-protocol" \
  "$(qlfile_seeds "${work}/qlfile" | tr '\n' ' ' | sed 's/ $//')"

# --- the Lisp's *features* for feature-gated deps (#481) ---
stubs "${work}/f" Linux x86_64 'cl-repo-platform linux/amd64\ncl-repo-features sbcl 64-bit linux\n'
check "features come with the platform" "linux/amd64|SBCL 64-BIT LINUX" \
  "$(PATH="${work}/f:/usr/bin:/bin"; choose_platform >/dev/null 2>&1; printf '%s|%s' "${PLATFORM}" "${LISP_FEATURES# }")"
check "no Lisp answered: no features" "|" \
  "$(PATH="${work}/d:/usr/bin:/bin"; choose_platform >/dev/null 2>&1; printf '%s|' "${LISP_FEATURES}")"

# --- filter_deps: feature-gated deps only when their feature holds ---
deps='alexandria,atomic-protocol@>=0.3.0,miser-thread;feature=:miser,sb-x@>=1;feature=(:or :sbcl :ccl),winx;feature=(:and :sbcl (:not :linux)),bad;feature=(:frob :x'
LISP_FEATURES="SBCL LINUX"
check "gated deps follow the features" "alexandria atomic-protocol sb-x ?bad" \
  "$(filter_deps "${deps}" | tr '\n' ' ' | sed 's/ $//')"
LISP_FEATURES="MISER LINUX"
check "a Lisp with the feature gets the dep" "alexandria atomic-protocol miser-thread" \
  "$(filter_deps "alexandria,atomic-protocol@>=0.3.0,miser-thread;feature=:miser" | tr '\n' ' ' | sed 's/ $//')"
check "an EXPR it cannot read: try it" "?bad" "$(filter_deps "bad;feature=(:frob :x")"
LISP_FEATURES=""
check "no features known: gated deps are tried" "alexandria ?miser-thread" \
  "$(filter_deps "alexandria, miser-thread;feature=:miser" | tr '\n' ' ' | sed 's/ $//')"
check "plain depends-on list" "a b" "$(filter_deps "a,b" | tr '\n' ' ' | sed 's/ $//')"

# --- pull_system_tree: a tried gated dep that is not in OCI is skipped ---
resolve_system() { [[ "$1" == */have ]] || return 1; RESOLVED_REF="$1:1"; RESOLVED_DEPS="${GATED_DEPS}"; }
pull_extract() { :; }
system_extracted() { return 1; }
GATED_DEPS="gone;feature=:miser"
LISP_FEATURES=""
check "tried gated dep missing from OCI: skipped" "  oras pull ghcr.io/egao1980/cl-systems/have:1|  skip gone: feature-gated, not in OCI" \
  "$( (pull_system_tree "${work}/tree" have 2>&1) | tr '\n' '|' | sed 's/|$//')"
GATED_DEPS="gone"
check "a plain dep missing from OCI still fails" "died" \
  "$( (pull_system_tree "${work}/tree" have >/dev/null 2>&1) && echo pulled || echo died)"

# --- registry reads (#609): a miss fails at once, a dropped connection is retried ---
unset -f oras 2>/dev/null
mkdir -p "${work}/oras"
cat > "${work}/oras/oras" <<'STUB'
#!/bin/sh
# fails with $ORAS_ERROR on the first $ORAS_FAILURES calls
n=$(( $(cat "$ORAS_COUNT" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ORAS_COUNT"
[ "$n" -gt "$ORAS_FAILURES" ] || { echo "$ORAS_ERROR" >&2; exit 1; }
echo '{"ok":1}'
STUB
chmod +x "${work}/oras/oras"
read_with() {  # read_with FAILURES ERROR: output|status|calls
  rm -f "${work}/oras/count"
  (
    export PATH="${work}/oras:/usr/bin:/bin" ORAS_COUNT="${work}/oras/count" ORAS_FAILURES="$1" ORAS_ERROR="$2"
    export REGISTRY_RETRY_DELAY=0
    out="$(registry_read manifest fetch example/x:1 2>/dev/null)"
    printf '%s|%s|%s' "${out}" "$?" "$(cat "${ORAS_COUNT}")"
  )
}
check "a dropped connection is retried" '{"ok":1}|0|3' "$(read_with 2 'Error: unexpected EOF')"
check "a missing package fails at once" '|1|1' "$(read_with 9 'Error: example/x:1: not found')"
check "a registry that stays away fails" '|1|4' "$(read_with 9 'Error: i/o timeout')"

# --- a real Lisp, when there is one: it agrees with this machine ---
if PATH="${real_path}" command -v ros >/dev/null 2>&1; then
  real="$(PATH="${real_path}" lisp_platform)"
  check "real ros answers os/arch" "${real}" "$(printf '%s' "${real}" | grep -E '^[a-z]+/[a-z0-9]+$')"
  printf '     ros default Lisp: %s, uname: %s\n' "${real}" "$(PATH="${real_path}" uname_platform)"
fi

printf '%d checks, %d failed\n' "${checks}" "${failures}"
[[ "${failures}" -eq 0 ]]
