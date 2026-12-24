#!/usr/bin/env bash
# Prebuilt cl-repository-client (cl-repo-bin): one pull instead of the client
# source plus ~50 bootstrap-dependency pulls, with the client already compiled.
#
#   prebuilt.sh resolve   decide prebuilt or source; outputs use, ref, digest,
#                         version, dir, cache-key, present
#   prebuilt.sh install   pull + extract ref@digest into dir (unless present),
#                         export CL_REPOSITORY_* for later steps
#   prebuilt.sh bake      install the exact release for ci-base, from source
#                         when that platform's binary is not yet published
#
# Artefact: ${CL_REPO_PREBUILT_IMAGE}:<client-version>-<os>-<arch> (immutable) and
# :latest-<os>-<arch>. One gzip layer: the client tree (cl-oci-<ver>/ and its
# bootstrap deps, as setup-client.sh extracts them) plus _fasl/<impl-id>/,
# the fasls the publish job compiled (publish-client-bin.yml). The canned ci
# action maps the tree to its _fasl/ (ci-lib CLIENT-FASL-TRANSLATIONS), so a
# Lisp with that implementation identifier loads the client without a
# compile; any other Lisp compiles once into its own _fasl/ subdirectory.
#
# "latest" (the default version) whose cl-repo-bin tag is not there yet:
# publish-client-bin.yml builds it after the release, so for some minutes
# the anchor names a version with no prebuilt client (cl-repository#356).
# The newest older version with a tag for this platform is used instead,
# with a warning. An explicit version is never swapped (one setup-lisp
# resolved from latest is: CL_REPO_PREBUILT_FROM_LATEST=true).
#
# Falls back to the source path (use=false) for: prebuilt "false" (input) or
# CL_REPO_CLIENT_PREBUILT=false, pull-deps "false", a client version or
# platform with no cl-repo-bin tag (versions before the first prebuilt
# release, a Rosetta CCL's darwin/amd64, ...).
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# setup-client.sh's functions only (platform choice, manifest helpers).
# shellcheck source=setup-client.sh disable=SC2153  # DEST, VERSION, ... come from it
source "${HERE}/setup-client.sh"

BIN_IMAGE="${CL_REPO_PREBUILT_IMAGE:-${CLIENT_NS}/cl-repo-bin}"
MODE="${CL_REPO_PREBUILT_INPUT:-auto}"
DEFAULT_DEST=".cl-repository"

out() {
  printf '%s=%s\n' "$1" "$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$1" "$2" >> "${GITHUB_OUTPUT}"
  fi
}

falsy() {
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
    false|0|no|off|source) return 0 ;;
  esac
  return 1
}

warn() {
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    printf '::warning::%s\n' "$*"
  else
    printf 'setup-client: warning: %s\n' "$*" >&2
  fi
}

# stdin: oras repo tags of the cl-repo-bin repository. Prints the highest
# VERSION with a VERSION-SUFFIX tag (SUFFIX: os-arch) that is not above MAX,
# or nothing.
newest_bin_version() {
  "${PY}" -c '
import re, sys
mx, suffix = sys.argv[1], sys.argv[2]
def key(v):
    m = re.fullmatch(r"v?(\d+(?:\.\d+)*)", v)
    return tuple(int(x) for x in m.group(1).split(".")) if m else None
top = key(mx)
best = None
for line in sys.stdin:
    t = line.strip().replace("\r", "")
    if not t.endswith("-" + suffix):
        continue
    v = t[: -len(suffix) - 1]
    k = key(v)
    if k is None or (top is not None and k > top):
        continue
    if best is None or k > best[0]:
        best = (k, v)
if best:
    sys.stdout.write(best[1] + "\n")
' "$1" "$2"
}

use_source() {
  log "prebuilt client: not used ($*); pulling the client from source"
  if [[ "${BAKE:-}" == true ]]; then
    main
    exit 0
  fi
  out use false
  exit 0
}

# The digest of REF's manifest, from the descriptor oras prints.
manifest_digest() {
  local desc
  desc="$(oras manifest fetch --descriptor "$1" 2>/dev/null)" || return 1
  printf '%s' "${desc}" | "${PY}" -c '
import json, sys
sys.stdout.write(json.load(sys.stdin).get("digest", ""))
'
}

# Where the tree goes. The default dest (.cl-repository in the checkout,
# wiped by every checkout on a self-hosted runner) becomes a directory under
# $HOME named by the digest, which persists in a self-hosted slot's home and
# is what actions/cache restores on a hosted runner. Any other dest is used
# as given.
bin_dir() {
  local digest="$1" id="${1#sha256:}"
  id="${id:0:16}"
  if [[ "${DEST_IN}" == "${DEFAULT_DEST}" ]]; then
    printf '%s/.cache/cl-repo-ci/client-bin/%s' "${HOME}" "${id}"
  else
    printf '%s' "${DEST}"
  fi
}

# The version of the SBCL the job's Lisp runs, as LISP-IMPLEMENTATION-VERSION
# gives it (2.6.11, 2.6.10.roswell), or nothing. Roswell's when there is one
# (what ros runs, cl-repository#534), else the sbcl on PATH.
job_sbcl_version() {
  local v=""
  if command -v ros >/dev/null 2>&1; then
    v="$(ros +Q -e '(format t "~a ~a~%" (lisp-implementation-type) (lisp-implementation-version))' -q </dev/null 2>/dev/null | tail -1 || true)"
    v="$(nocr "${v}")"
    if [[ "${v}" =~ ^SBCL[[:space:]]([0-9][0-9A-Za-z.]*)$ ]]; then
      printf '%s' "${BASH_REMATCH[1]}"
      return 0
    fi
  fi
  v="$(sbcl --version 2>/dev/null || true)"
  v="$(nocr "${v}")"
  if [[ "${v}" =~ ^SBCL[[:space:]]([0-9][0-9A-Za-z.]*)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

resolve() {
  local BAKE="${1:-false}"
  if falsy "${MODE}"; then use_source "prebuilt input is ${MODE}"; fi
  if falsy "${CL_REPO_CLIENT_PREBUILT:-}"; then use_source "CL_REPO_CLIENT_PREBUILT=${CL_REPO_CLIENT_PREBUILT}"; fi
  if falsy "${PULL_DEPS}"; then use_source "pull-deps is ${PULL_DEPS}"; fi
  command -v oras >/dev/null 2>&1 || die "oras not on PATH"
  oras_login

  choose_platform
  local os="${PLATFORM%%/*}" arch="${PLATFORM#*/}" ver="${VERSION}" json tag ref digest dir older
  local from_latest=""
  ver="$(nocr "${ver}")"
  # setup-lisp resolves latest to a semver before it calls this: it says so.
  [[ "${CL_REPO_PREBUILT_FROM_LATEST:-}" == true ]] && from_latest=1
  if [[ -z "${ver}" || "${ver}" == latest ]]; then
    from_latest=1
    # The same anchor the source path resolves, so latest is one version
    # whichever path a job takes.
    json="$(fetch_manifest "${IMAGE}:latest")" || use_source "cannot read ${IMAGE}:latest"
    load_manifest_fields "${json}"
    ver="${MF_VER}"
    [[ -n "${ver}" ]] || use_source "${IMAGE}:latest has no version"
  fi
  tag="${ver}-${os}-${arch}"
  ref="${BIN_IMAGE}:${tag}"
  # A scheduled macOS build tracks Homebrew without replacing a released
  # tag. Other platforms and older clients keep the same lookup.
  digest=""
  if [[ "${PLATFORM}" == darwin/arm64 ]]; then
    local sbcl_ver
    sbcl_ver="$(job_sbcl_version)"
    if [[ -n "${sbcl_ver}" ]]; then
      digest="$(manifest_digest "${ref}-sbcl-${sbcl_ver}" || true)"
      [[ -n "${digest}" ]] || log "prebuilt client: no ${ref}-sbcl-${sbcl_ver}; the default build's fasls may be for another SBCL, then this one compiles once"
    fi
  fi
  if [[ -z "${digest}" ]]; then
    digest="$(manifest_digest "${ref}" || true)"
  fi
  digest="$(nocr "${digest}")"
  if [[ "${digest}" != sha256:* && -n "${from_latest}" && "${BAKE:-}" != true ]]; then
    older="$(oras repo tags "${BIN_IMAGE}" 2>/dev/null | newest_bin_version "${ver}" "${os}-${arch}" || true)"
    older="$(nocr "${older}")"
    if [[ -n "${older}" && "${older}" != "${ver}" ]]; then
      warn "latest is ${ver}, but ${ref} is not published yet (publish-client-bin follows a release); using ${older}, the newest prebuilt client for ${PLATFORM}"
      ver="${older}"
      tag="${ver}-${os}-${arch}"
      ref="${BIN_IMAGE}:${tag}"
      digest="$(manifest_digest "${ref}" || true)"
      digest="$(nocr "${digest}")"
    fi
  fi
  if [[ "${digest}" != sha256:* ]]; then
    if [[ "${MODE}" == true ]]; then
      die "prebuilt true, but ${ref} does not exist"
    fi
    use_source "no ${ref} for ${PLATFORM} (from ${PLATFORM_FROM})"
  fi
  dir="$(bin_dir "${digest}")"
  log "prebuilt client ${ver} for ${PLATFORM} (from ${PLATFORM_FROM}): ${BIN_IMAGE}@${digest}"
  if [[ "${BAKE:-}" == true ]]; then
    CL_REPO_PREBUILT_REF="${BIN_IMAGE}@${digest}" CL_REPO_PREBUILT_DIGEST="${digest}" \
      CL_REPO_PREBUILT_VERSION="${ver}" CL_REPO_PREBUILT_DIR="${DEST}" install
    return
  fi
  out use true
  out ref "${BIN_IMAGE}@${digest}"
  out digest "${digest}"
  out version "${ver}"
  out platform "${PLATFORM}"
  out dir "${dir}"
  # actions/cache wants a native path (C:\… on Windows).
  if command -v cygpath >/dev/null 2>&1; then
    out cache-path "$(cygpath -w "${dir}")"
  else
    out cache-path "${dir}"
  fi
  out cache-key "cl-repo-bin-${os}-${arch}-${digest#sha256:}"
  if [[ -f "${dir}/.cl-repo-bin" ]] && [[ "$(tr -d '\r\n' < "${dir}/.cl-repo-bin")" == "${digest}" ]]; then
    out present true
  else
    out present false
  fi
}

install() {
  local ref="${CL_REPO_PREBUILT_REF:?}" digest="${CL_REPO_PREBUILT_DIGEST:?}" dir="${CL_REPO_PREBUILT_DIR:?}" ver="${CL_REPO_PREBUILT_VERSION:?}"
  local tmp stage f client_dir attempt=1 delay=4
  if [[ -f "${dir}/.cl-repo-bin" ]] && [[ "$(tr -d '\r\n' < "${dir}/.cl-repo-bin")" == "${digest}" ]]; then
    log "prebuilt client already in ${dir}"
  else
    command -v oras >/dev/null 2>&1 || die "oras not on PATH"
    oras_login
    while true; do
      tmp="$(mktemp -d "${TMPDIR:-/tmp}/cl-repo-bin.XXXXXX")"
      if oras pull "${ref}" -o "${tmp}" >/dev/null; then
        break
      fi
      rm -rf "${tmp}"
      [[ "${attempt}" -lt 4 ]] || die "oras pull failed after 4 attempts: ${ref}"
      log "  oras pull retry ${attempt}/4 in ${delay}s: ${ref}"
      sleep "${delay}"
      attempt=$((attempt + 1))
      delay=$((delay * 2))
    done
    # Extract beside the target, then swap it in: a half-written tree is
    # never taken for a complete one.
    stage="${dir}.part.$$"
    rm -rf "${stage}"
    mkdir -p "${stage}"
    shopt -s nullglob
    for f in "${tmp}"/*.tar.gz; do
      tar -xzf "${f}" -C "${stage}"
    done
    shopt -u nullglob
    rm -rf "${tmp}"
    printf '%s\n' "${digest}" > "${stage}/.cl-repo-bin"
    rm -rf "${dir}"
    mkdir -p "$(dirname "${dir}")"
    mv "${stage}" "${dir}"
    log "prebuilt client extracted to ${dir}"
  fi

  client_dir="$(find_client_dir "${dir}")" \
    || die "cl-repository-client.asd not found in the prebuilt tree ${dir}"
  local dest="${dir}"
  if command -v cygpath >/dev/null 2>&1; then
    client_dir="$(cygpath -m "${client_dir}")"
    dest="$(cygpath -m "${dest}")"
  fi
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    {
      printf 'CL_REPOSITORY_CLIENT_DIR=%s\n' "${client_dir}"
      printf 'CL_REPOSITORY_CLIENT_VERSION=%s\n' "${ver}"
      printf 'CL_REPOSITORY_DEST=%s\n' "${dest}"
      printf 'CL_REPOSITORY_CLIENT_DIGEST=%s\n' "${digest}"
    } >> "${GITHUB_ENV}"
  fi
  out client-dir "${client_dir}"
  out client-version "${ver}"
  out dest "${dest}"
}

bake() {
  [[ "${DEST_IN}" != "${DEFAULT_DEST}" ]] || die "bake requires an explicit client destination"
  resolve true
}

# Sourced (tests/setup-client/prebuilt-test.sh): the functions only.
if [[ "${BASH_SOURCE[0]:-${0}}" == "${0}" ]]; then
  case "${1:-}" in
    resolve) resolve ;;
    install) install ;;
    bake) bake ;;
    *) die "usage: prebuilt.sh resolve|install|bake" ;;
  esac
fi
