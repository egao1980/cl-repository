#!/usr/bin/env bash
# Pull cl-repository-client + its Lisp deps from OCI. No Quicklisp.
# Client image: :latest is a system-name anchor → semver.
# cl-systems packages often have no :latest anchor (SKIP_CATALOG) → highest version tag.
set -Eeuo pipefail

IMAGE="${CL_REPOSITORY_CLIENT_IMAGE:-ghcr.io/egao1980/cl-repository/cl-repository-client}"
VERSION="${CL_REPOSITORY_CLIENT_VERSION:-latest}"
SYSTEMS_NS="${CL_REPOSITORY_SYSTEMS:-ghcr.io/egao1980/cl-systems}"
PULL_DEPS="${CL_REPOSITORY_PULL_DEPS:-true}"
WORKSPACE="${GITHUB_WORKSPACE:-$(pwd)}"
DEST_IN="${CL_REPOSITORY_DEST:-.cl-repository}"
TOKEN="${GITHUB_TOKEN:-}"
ACTOR="${GITHUB_ACTOR:-}"

# An absolute dest: /…, or D:\… / D:/… on Windows (runner.temp).
if [[ "${DEST_IN}" = /* || "${DEST_IN}" =~ ^[A-Za-z]:[\\/] ]]; then
  DEST="${DEST_IN}"
else
  DEST="${WORKSPACE}/${DEST_IN}"
fi

# Git Bash tar/oras on windows-latest cannot -C a D:\… path (GITHUB_WORKSPACE).
if command -v cygpath >/dev/null 2>&1; then
  WORKSPACE="$(cygpath -u "${WORKSPACE}")"
  DEST="$(cygpath -u "${DEST}")"
fi

CLIENT_NS="${IMAGE%/*}"
PY=""
for cand in python3 python; do
  if command -v "${cand}" >/dev/null 2>&1; then
    PY="${cand}"
    break
  fi
done
: "${PY:?python3 is required to parse OCI manifests}"

log() { printf '%s\n' "$*"; }
die() { printf 'setup-client: %s\n' "$*" >&2; exit 1; }
# Git Bash on Windows: Python print() and some pipes use CRLF. Strip CR so
# oras refs stay "image:0.16.0" rather than "image:0.16.0\r".
nocr() { printf '%s' "${1//$'\r'/}"; }

oras_login() {
  [[ -z "${TOKEN}" ]] && return 0
  local user="${ACTOR:-oras}"
  printf '%s\n' "${TOKEN}" | oras login ghcr.io -u "${user}" --password-stdin >/dev/null
}

parse_manifest() {
  "${PY}" -c '
import json, sys
def emit(v):
    sys.stdout.buffer.write(str(v or "").replace("\r", "").encode("utf-8") + b"\n")
d = json.load(sys.stdin)
ann = d.get("annotations") or {}
emit(ann.get("org.opencontainers.image.version") or "")
emit(ann.get("dev.common-lisp.alias-for") or "")
emit(d.get("artifactType") or "")
# The versioned list keeps the ;feature=EXPR of a dep (#481); older images
# have only the plain one.
emit(ann.get("dev.common-lisp.system.depends-on.versioned")
     or ann.get("dev.common-lisp.system.depends-on") or "")
'
}

load_manifest_fields() {
  local json="$1"
  {
    read -r MF_VER
    read -r MF_ALIAS
    read -r MF_ATYPE
    read -r MF_DEPS || true
  } < <(printf '%s\n' "${json}" | parse_manifest)
  MF_VER="$(nocr "${MF_VER}")"
  MF_ALIAS="$(nocr "${MF_ALIAS}")"
  MF_ATYPE="$(nocr "${MF_ATYPE}")"
  MF_DEPS="$(nocr "${MF_DEPS}")"
}

highest_tag() {
  # stdin: oras repo tags; stdout: best pull tag (version-like preferred)
  "${PY}" -c '
import re, sys
def emit(v):
    sys.stdout.buffer.write(str(v).replace("\r", "").encode("utf-8") + b"\n")
tags = [t.strip() for t in sys.stdin if t.strip() and t.strip() != "latest"]
def key(t):
    # Whole tag must be a semver. SHAs like 677cabae… start with digits and
    # must not outrank 0.24.1.
    m = re.fullmatch(r"v?(\d+(?:\.\d+)*)", t)
    if not m:
        return None
    return tuple(int(x) for x in m.group(1).split("."))
vers = [(key(t), t) for t in tags]
vers = [(k, t) for k, t in vers if k is not None]
if vers:
    vers.sort()
    emit(vers[-1][1])
elif tags:
    emit(tags[-1])
'
}

is_anchor() {
  [[ "${1}" == *system-name* ]]
}

skip_dep() {
  local name="$1"
  case "${name}" in
    ""|asdf|uiop|sb-*|sbcl-*|rove|archive) return 0 ;;
  esac
  [[ "${name}" == */* ]]
}

oci_pkg_name() {
  # GHCR paths cannot contain '+'; packager maps cl+ssl → cl-plus-ssl.
  printf '%s' "${1//+/-plus-}"
}

# `oras ARGS`, a registry read. Fails at once when the registry says there is no
# such thing; any other failure (a dropped connection, a 5xx) says nothing about
# the package, so it is retried, and its error is printed (#609).
registry_read() {
  local attempt=1 max=4 delay="${REGISTRY_RETRY_DELAY:-3}" err out
  err="$(mktemp "${TMPDIR:-/tmp}/cl-repo-oras.XXXXXX")"
  while true; do
    if out="$(oras "$@" 2>"${err}")"; then
      rm -f "${err}"
      printf '%s\n' "${out}"
      return 0
    fi
    if grep -Eqi 'not found|(name|manifest)[ _]unknown|denied|unauthorized|forbidden' "${err}"; then
      rm -f "${err}"
      return 1
    fi
    printf '  no answer from the registry (%s/%s): oras %s: %s\n' \
      "${attempt}" "${max}" "$*" "$(tail -1 "${err}")" >&2
    if [[ "${attempt}" -ge "${max}" ]]; then
      rm -f "${err}"
      return 1
    fi
    sleep "${delay}"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
  done
}

fetch_manifest() {
  registry_read manifest fetch "$1"
}

# Sets RESOLVED_REF, RESOLVED_VER, RESOLVED_DEPS (comma-separated)
resolve_system() {
  local image="$1"   # registry/ns/name
  local want="${2:-latest}"
  local json ver alias atype deps tag

  RESOLVED_REF=""
  RESOLVED_VER=""
  RESOLVED_DEPS=""

  if [[ -z "${want}" || "${want}" == latest ]]; then
    if json="$(fetch_manifest "${image}:latest")"; then
      load_manifest_fields "${json}"
      ver="${MF_VER}"; alias="${MF_ALIAS}"; atype="${MF_ATYPE}"; deps="${MF_DEPS}"
      if is_anchor "${atype}"; then
        [[ -n "${ver}" ]] || die "anchor ${image}:latest has no org.opencontainers.image.version"
        if fetch_manifest "${image}:${ver}" >/dev/null; then
          tag="${ver}"
        elif [[ -n "${alias}" ]] && fetch_manifest "${CLIENT_NS}/${alias}:${ver}" >/dev/null; then
          RESOLVED_REF="${CLIENT_NS}/${alias}:${ver}"
          RESOLVED_VER="${ver}"
          json="$(fetch_manifest "${RESOLVED_REF}")"
          load_manifest_fields "${json}"
          RESOLVED_DEPS="${MF_DEPS}"
          return 0
        else
          die "resolved ${image}:latest → ${ver}, but ${image}:${ver} is missing"
        fi
      else
        tag="${ver:-latest}"
        if [[ "${tag}" == latest ]]; then
          :
        fi
      fi
    else
      tag="$(nocr "$(registry_read repo tags "${image}" | highest_tag || true)")"
      [[ -n "${tag}" ]] || return 1
    fi
  else
    tag="$(nocr "${want}")"
  fi

  json="$(fetch_manifest "${image}:${tag}")" || return 1
  load_manifest_fields "${json}"
  RESOLVED_REF="${image}:${tag}"
  RESOLVED_VER="${MF_VER:-${tag}}"
  RESOLVED_DEPS="${MF_DEPS}"
}

# --- platform (#301) ---
# Native overlays (cl-stack-ssl, event-backend-libuv, ...) must match the Lisp
# that will load the client, not this shell: on Apple Silicon, Roswell's
# ccl-bin is an x86_64 build under Rosetta, uname -m says arm64, and CCL
# cannot load arm64 dylibs. The platform comes from, in order:
#   CL_REPOSITORY_PLATFORM  os/arch, e.g. darwin/amd64 (no Lisp is asked)
#   the Lisp's *features*   CL_REPOSITORY_LISP (a Roswell name, e.g. ccl-bin)
#                           or Roswell's default Lisp, which the installed
#                           `cl-repo` command runs
#   uname                   when there is no ros or the Lisp does not answer

# OCI os/arch spellings for uname's and the override's.
normalize_os() {
  case "$1" in
    Linux|linux) printf linux ;;
    Darwin|darwin|macos) printf darwin ;;
    MINGW*|MSYS*|CYGWIN*|windows|win32) printf windows ;;
    *) printf '%s' "$1" | tr '[:upper:]' '[:lower:]' ;;
  esac
}

normalize_arch() {
  case "$1" in
    x86_64|x86-64|amd64|AMD64) printf amd64 ;;
    arm64|aarch64|ARM64) printf arm64 ;;
    i386|i486|i586|i686|x86|386) printf 386 ;;
    *) printf '%s' "$1" | tr '[:upper:]' '[:lower:]' ;;
  esac
}

uname_platform() {
  printf '%s/%s' "$(normalize_os "$(uname -s)")" "$(normalize_arch "$(uname -m)")"
}

# The same mapping as the client's FEATURES-OS / FEATURES-ARCH
# (src/client/platform-resolver.lisp). +Q starts the Lisp without ASDF, so
# a first form requires it, and the reader meets uiop:quit only after. The
# debugger hook makes any error exit: a Lisp waiting in its debugger (CCL
# waits for input) would hang the install.
LISP_REQUIRE_ASDF='(require "asdf")'
LISP_PLATFORM_FORM='(progn (setf *debugger-hook* (lambda (c h) (declare (ignore c h)) (uiop:quit 1))) (flet ((has (&rest names) (some (lambda (name) (member name *features*)) names))) (format t "~&cl-repo-platform ~a/~a~%" (cond ((has :darwin) "darwin") ((has :linux) "linux") ((has :windows :win32 :mswindows) "windows") ((has :freebsd) "freebsd") ((has :openbsd) "openbsd") ((has :netbsd) "netbsd") (t "")) (cond ((has :x86-64 :x86_64 :amd64) "amd64") ((has :arm64 :aarch64) "arm64") ((has :x86 :i386 :i486 :i586 :i686) "386") ((has :arm) "arm") ((has :ppc64) "ppc64") ((has :ppc) "ppc") (t "")))) (format t "~&cl-repo-features~{ ~a~}~%" *features*) (finish-output) (uiop:quit 0))'

# What the Lisp answers to LISP_PLATFORM_FORM (CR stripped); fails when it
# does not answer.
lisp_answer() {
  local lisp="${CL_REPOSITORY_LISP:-}" out
  local -a cmd=(ros)
  command -v ros >/dev/null 2>&1 || return 1
  [[ -n "${lisp}" ]] && cmd+=(-L "${lisp}")
  cmd+=(+Q -e "${LISP_REQUIRE_ASDF}" -e "${LISP_PLATFORM_FORM}" -q)
  if command -v timeout >/dev/null 2>&1; then
    cmd=(timeout 300 "${cmd[@]}")
  fi
  out="$("${cmd[@]}" </dev/null 2>/dev/null)" || return 1
  printf '%s\n' "${out//$'\r'/}"
}

# os/arch in ANSWER (lisp_answer's output); fails when it gives none.
answer_platform() {
  local line
  line="$(printf '%s\n' "$1" | sed -n 's/^cl-repo-platform //p' | tail -1)"
  [[ "${line}" == ?*/?* ]] || return 1
  printf '%s' "${line}"
}

# os/arch of the Lisp, from its *features*; fails when it gives none.
lisp_platform() {
  local answer
  answer="$(lisp_answer)" || return 1
  answer_platform "${answer}"
}

# Sets PLATFORM (os/arch) and PLATFORM_FROM (where it came from), and
# LISP_FEATURES (the Lisp's *features*, upcased, space-separated; empty when
# no Lisp was asked).
LISP_FEATURES=""
choose_platform() {
  local want="${CL_REPOSITORY_PLATFORM:-}" os arch host answer
  LISP_FEATURES=""
  if [[ -n "${want}" ]]; then
    [[ "${want}" =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$ ]] \
      || die "CL_REPOSITORY_PLATFORM must be os/arch, e.g. darwin/amd64 (got '${want}')"
    os="$(normalize_os "${want%%/*}")"
    arch="$(normalize_arch "${want#*/}")"
    PLATFORM="${os}/${arch}"
    PLATFORM_FROM="CL_REPOSITORY_PLATFORM"
    return 0
  fi
  if answer="$(lisp_answer)" && PLATFORM="$(answer_platform "${answer}")"; then
    LISP_FEATURES="$(printf '%s\n' "${answer}" | sed -n 's/^cl-repo-features//p' | tail -1 \
      | tr '[:lower:]' '[:upper:]')"
    PLATFORM_FROM="the Lisp (ros${CL_REPOSITORY_LISP:+ -L ${CL_REPOSITORY_LISP}})"
    host="$(uname_platform)"
    if [[ "${host}" != "${PLATFORM}" ]]; then
      PLATFORM_FROM="${PLATFORM_FROM}; this machine is ${host}"
    fi
    return 0
  fi
  [[ -n "${CL_REPOSITORY_LISP:-}" ]] \
    && die "could not ask ros -L ${CL_REPOSITORY_LISP} for its platform; set CL_REPOSITORY_PLATFORM=os/arch"
  PLATFORM="$(uname_platform)"
  PLATFORM_FROM="uname (no Lisp answered)"
}

# Prints the oras pull arguments for REF. A plain manifest pulls as is. An image
# index (native overlays, e.g. cl-stack-ssl) cannot be pulled whole — its
# platform manifests repeat layer names — so pull PLATFORM's manifest (the
# Lisp's, see choose_platform), or the generic (platform-less) manifest when
# the index has none.
pull_args() {
  local ref="$1" json
  json="$(fetch_manifest "${ref}")" || { printf '%s' "${ref}"; return 0; }
  printf '%s\n' "${json}" | "${PY}" -c '
import json, sys
ref, want = sys.argv[1], sys.argv[2]
d = json.load(sys.stdin)
if d.get("mediaType") != "application/vnd.oci.image.index.v1+json" or not d.get("manifests"):
    print(ref); sys.exit(0)
plats = {"%s/%s" % (m["platform"]["os"], m["platform"]["architecture"])
         for m in d["manifests"] if m.get("platform")}
if want in plats:
    print("--platform", want, ref)
else:
    if plats:
        sys.stderr.write("  %s has no %s overlay (it has %s): its native libraries come from the system\n"
                         % (ref, want, ", ".join(sorted(plats))))
    generic = [m["digest"] for m in d["manifests"] if not m.get("platform")]
    base = ref.rsplit(":", 1)[0] if "@" not in ref else ref.split("@", 1)[0]
    print(base + "@" + generic[0] if generic else ref)
' "${ref}" "${PLATFORM}" | tr -d '\r'
}

pull_extract() {
  local ref="$1"
  local dest="$2"
  local tmp attempt=1 max=4 delay=4
  local -a args
  read -r -a args <<<"$(pull_args "${ref}")"
  mkdir -p "${dest}"
  while true; do
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/cl-repo-pull.XXXXXX")"
    if oras pull "${args[@]}" -o "${tmp}"; then
      break
    fi
    rm -rf "${tmp}"
    if [[ "${attempt}" -ge "${max}" ]]; then
      die "oras pull failed after ${max} attempts: ${ref}"
    fi
    log "  oras pull retry ${attempt}/${max} in ${delay}s: ${ref}"
    sleep "${delay}"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
  done
  shopt -s nullglob
  local f
  for f in "${tmp}"/*.tar.gz; do
    tar -xzf "${f}" -C "${dest}"
  done
  shopt -u nullglob
  rm -rf "${tmp}"
}

qlfile_seeds() {
  local qlfile="$1"
  [[ -f "${qlfile}" ]] || return 0
  "${PY}" -c '
import sys
skip = {"rove"}
path = sys.argv[1]
out = []
with open(path, encoding="utf-8") as f:
    for raw in f:
        line, _, comment = raw.partition("#")
        line = line.strip()
        # "github egao1980/cl-stack-pathlib # dev-only": for the repo tests and tools, not the client
        if not line or comment.strip().startswith("dev-only"):
            continue
        parts = line.split()
        kind = parts[0]
        if kind == "ql" and len(parts) >= 2:
            name = parts[1]
        elif kind == "github" and len(parts) >= 2:
            name = parts[1].rsplit("/", 1)[-1]
        else:
            continue
        if name not in skip:
            out.append(name)
seen = set()
buf = sys.stdout.buffer
for n in out:
    if n not in seen:
        seen.add(n)
        buf.write(n.replace("\r", "").encode("utf-8") + b"\n")
' "${qlfile}"
}

find_client_dir() {
  local dest="$1"
  local d
  for d in "${dest}"/cl-oci-* "${dest}"/cl-repository-client-*; do
    if [[ -d "${d}" && -f "${d}/cl-repository-client.asd" ]]; then
      printf '%s\n' "${d}"
      return 0
    fi
  done
  d="$(find "${dest}" -maxdepth 3 -name 'cl-repository-client.asd' -print -quit 2>/dev/null || true)"
  [[ -n "${d}" ]] || return 1
  dirname "${d}"
}

system_extracted() {
  local dest="$1"
  local name="$2"
  find "${dest}" -name "${name}.asd" -print -quit | grep -q .
}

# The deps to pull from DEPS, a manifest's comma-separated depends-on list,
# one name per line. A dep "name@>=v;feature=EXPR" (#481) is kept when EXPR
# holds for LISP_FEATURES; with no features known, or an EXPR it cannot read,
# it comes out as "?name": pulled when it is in OCI, skipped when not.
filter_deps() {
  "${PY}" -c '
import re, sys
deps, feats = sys.argv[1], set(sys.argv[2].upper().split())
known = bool(feats)
def read(s):
    toks = re.findall(r"\(|\)|[^\s()]+", s)
    def rd(i):
        if toks[i] == "(":
            out, i = [], i + 1
            while toks[i] != ")":
                x, i = rd(i)
                out.append(x)
            return out, i + 1
        if toks[i] == ")":
            raise ValueError(s)
        return toks[i].split(":")[-1].upper(), i + 1
    x, i = rd(0)
    if i != len(toks):
        raise ValueError(s)
    return x
def holds(x):
    if isinstance(x, str):
        return x in feats
    op, args = x[0], x[1:]
    if op == "AND":
        return all(holds(a) for a in args)
    if op == "OR":
        return any(holds(a) for a in args)
    if op == "NOT" and len(args) == 1:
        return not holds(args[0])
    raise ValueError(op)
out = []
for d in deps.split(","):
    d = d.strip()
    if not d:
        continue
    spec, _, feature = d.partition(";feature=")
    name = spec.split("@", 1)[0].strip()
    if not name:
        continue
    if not feature:
        out.append(name)
        continue
    try:
        if not known:
            raise ValueError
        if holds(read(feature)):
            out.append(name)
    except (ValueError, IndexError):
        out.append("?" + name)
sys.stdout.buffer.write("".join(n + "\n" for n in out).encode("utf-8"))
' "$1" "${LISP_FEATURES}"
}

pull_system_tree() {
  local dest="$1"
  shift
  local -a queue=("$@")
  local seen=" "
  local name ns deps dep pulled qi oci_name pkg optional
  qi=0

  while [[ "${qi}" -lt "${#queue[@]}" ]]; do
    name="${queue[$qi]}"
    qi=$((qi + 1))
    optional=0
    if [[ "${name}" == \?* ]]; then
      optional=1
      name="${name#\?}"
    fi
    [[ -n "${name}" ]] || continue
    skip_dep "${name}" && continue
    [[ "${seen}" == *" ${name} "* ]] && continue
    seen="${seen}${name} "

    if system_extracted "${dest}" "${name}"; then
      continue
    fi

    pulled=0
    deps=""
    oci_name="$(oci_pkg_name "${name}")"
    for pkg in "${oci_name}" "${name}"; do
      [[ -n "${pkg}" ]] || continue
      for ns in "${SYSTEMS_NS}" "${CLIENT_NS}"; do
        if resolve_system "${ns}/${pkg}" latest; then
          log "  oras pull ${RESOLVED_REF}"
          pull_extract "${RESOLVED_REF}" "${dest}"
          deps="${RESOLVED_DEPS}"
          pulled=1
          break 2
        fi
      done
      [[ "${pkg}" == "${name}" ]] && break
    done
    if [[ "${pulled}" -ne 1 && "${optional}" -eq 1 ]]; then
      log "  skip ${name}: feature-gated, not in OCI"
      seen="${seen/ ${name} / }"
      continue
    fi
    if [[ "${pulled}" -ne 1 ]]; then
      die "not in OCI, or the registry did not answer (see above): ${name} (tried ${SYSTEMS_NS}/{${oci_name},${name}} and ${CLIENT_NS}/{${oci_name},${name}})"
    fi
    if [[ -n "${deps}" ]]; then
      while IFS= read -r dep; do
        dep="$(nocr "${dep// /}")"
        [[ -n "${dep}" ]] || continue
        queue[${#queue[@]}]="${dep}"
      done <<< "$(filter_deps "${deps}")"
    fi
  done
}

# The deps with the client that is installed already (install.sh sets
# CL_REPOSITORY_INSTALLED_CLIENT to a command that runs it): one resolution and
# parallel downloads, seconds instead of minutes (#645). Fails when there is
# none, it is too old to know client-deps, or anything goes wrong;
# pull_system_tree then pulls what is missing.
deps_with_installed_client() {
  local dest="$1" tree="$1" out
  shift
  [[ -n "${CL_REPOSITORY_INSTALLED_CLIENT:-}" ]] || return 1
  # It installs for its own Lisp's platform.
  [[ -z "${CL_REPOSITORY_PLATFORM:-}" ]] || return 1
  command -v cygpath >/dev/null 2>&1 && tree="$(cygpath -m "${dest}")"
  if ! out="$("${CL_REPOSITORY_INSTALLED_CLIENT}" client-deps "${tree}" "$@" \
                --registry "https://${SYSTEMS_NS%%/*}" --namespace "${SYSTEMS_NS#*/}" \
                </dev/null 2>&1)"; then
    # The client may say other things first (it builds its saved image).
    out="$(printf '%s\n' "${out}" | sed -n '/^Error: /p;/^Unknown command: /p' | sed -n 1p)"
    log "  the installed cl-repo cannot do it (${out:-no reason given}); pulling with oras"
    return 1
  fi
  # For tests only (skip_dep): in the client tree it would shadow a project's.
  rm -rf "${dest}"/rove-[0-9]*
  log "  $(printf '%s\n' "${out}" | tail -1)"
}

main() {
  command -v oras >/dev/null 2>&1 || die "oras not on PATH"
  oras_login

  choose_platform
  log "Native overlays for ${PLATFORM} (from ${PLATFORM_FROM})"

  log "Resolving ${IMAGE}:${VERSION}"
  resolve_system "${IMAGE}" "${VERSION}" || die "failed to resolve ${IMAGE}:${VERSION}"
  CLIENT_VER="${RESOLVED_VER}"
  CLIENT_REF="${RESOLVED_REF}"
  log "Resolved cl-repository-client → ${CLIENT_VER} (${CLIENT_REF})"

  # Built beside DEST and swapped in at the end (#177): a cl-repo that
  # starts meanwhile sees the old tree whole, and two installs at once do
  # not delete each other's half-built trees.
  stage="${DEST%/}.new.$$"
  rm -rf "${stage}"
  mkdir -p "${stage}"
  trap 'rm -rf "${stage}"' EXIT
  pull_extract "${CLIENT_REF}" "${stage}"

  CLIENT_DIR="$(find_client_dir "${stage}")" \
    || die "cl-repository-client.asd not found after oras pull into ${stage}"

  if [[ "${PULL_DEPS}" == "true" || "${PULL_DEPS}" == "1" ]]; then
    QLFILE="${CLIENT_DIR}/qlfile"
    if [[ -f "${QLFILE}" ]]; then
      log "Pulling client bootstrap deps from OCI (${SYSTEMS_NS})"
      # Not a process substitution: its failure would not stop the script
      # (a Windows dest read as relative went on to a broken tree).
      seeds_text="$(qlfile_seeds "${QLFILE}")" || die "cannot read ${QLFILE}"
      # Checkout tests also load a newer client against this release's tree.
      # Collect both sets of roots before pull_system_tree deduplicates them.
      if [[ -n "${CL_REPOSITORY_CHECKOUT_QLFILE:-}" ]]; then
        [[ -f "${CL_REPOSITORY_CHECKOUT_QLFILE}" ]] || die "missing ${CL_REPOSITORY_CHECKOUT_QLFILE}"
        checkout_seeds="$(qlfile_seeds "${CL_REPOSITORY_CHECKOUT_QLFILE}")" \
          || die "cannot read ${CL_REPOSITORY_CHECKOUT_QLFILE}"
        seeds_text+=$'\n'"${checkout_seeds}"
      fi
      seeds=()
      while IFS= read -r s; do
        s="$(nocr "${s}")"
        [[ -n "${s}" ]] && seeds+=("${s}")
      done <<< "${seeds_text}"
      deps_with_installed_client "${stage}" "${seeds[@]}" || true
      # What is still missing: everything, or nothing.
      pull_system_tree "${stage}" "${seeds[@]}"
    else
      log "No qlfile in extracted client; skipping dep pull"
    fi
  fi

  # Two renames: DEST is missing only between them, never half-built.
  local old="${DEST%/}.old.$$"
  if [[ -e "${DEST}" ]]; then
    mv "${DEST}" "${old}" || die "could not move ${DEST} aside"
  fi
  mv "${stage}" "${DEST}" || die "could not move ${stage} to ${DEST}"
  trap - EXIT
  rm -rf "${old}"
  CLIENT_DIR="${DEST%/}${CLIENT_DIR#"${stage}"}"

  if command -v cygpath >/dev/null 2>&1; then
    # SBCL/ASDF on Windows wants D:/…, not the MSYS /d/… mount used by tar.
    CLIENT_DIR="$(cygpath -m "${CLIENT_DIR}")"
    DEST="$(cygpath -m "${DEST}")"
    WORKSPACE="$(cygpath -m "${WORKSPACE}")"
  fi

  if [[ -n "${GITHUB_ENV:-}" ]]; then
    {
      printf 'CL_REPOSITORY_CLIENT_DIR=%s\n' "${CLIENT_DIR}"
      printf 'CL_REPOSITORY_CLIENT_VERSION=%s\n' "${CLIENT_VER}"
      printf 'CL_REPOSITORY_DEST=%s\n' "${DEST}"
    } >> "${GITHUB_ENV}"
  fi

  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
      printf 'client-dir=%s\n' "${CLIENT_DIR}"
      printf 'client-version=%s\n' "${CLIENT_VER}"
      printf 'dest=%s\n' "${DEST}"
    } >> "${GITHUB_OUTPUT}"
  fi

  log "client-dir=${CLIENT_DIR}"
  log "client-version=${CLIENT_VER}"
  log "dest=${DEST}"
}

# Sourced (tests/setup-client/platform-test.sh): the functions only.
if [[ "${BASH_SOURCE[0]:-${0}}" == "${0}" ]]; then
  main "$@"
fi
