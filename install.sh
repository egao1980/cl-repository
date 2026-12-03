#!/usr/bin/env bash
# Install the cl-repo CLI for one user: the OCI-published cl-repository client
# in ~/.cl-repository-client and a `cl-repo` command in ~/.local/bin.
#
#   curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/install.sh | bash
#
# Needs Roswell (`ros`, with SBCL), `oras` and python3. Re-run to upgrade: the
# client directory is replaced, so packages it installed are fetched again.
# The new client is built in a directory beside the old one and checked with
# `cl-repo --version` there; only then is it renamed into place, so `cl-repo`
# keeps working while an upgrade runs, and a failed one leaves the old client.
#
# Env: CL_REPOSITORY_DEST (client dir), CL_REPO_BIN_DIR (where `cl-repo` goes),
#      CL_REPOSITORY_CLIENT_VERSION (OCI tag, default latest),
#      CL_REPOSITORY_REF (git ref of setup-client.sh when piped, default main).
set -euo pipefail

DEST="${CL_REPOSITORY_DEST:-$HOME/.cl-repository-client}"
BIN_DIR="${CL_REPO_BIN_DIR:-$HOME/.local/bin}"
REF="${CL_REPOSITORY_REF:-main}"

die() { echo "install.sh: $*" >&2; exit 1; }

command -v ros >/dev/null 2>&1 || die "Roswell not found: https://roswell.github.io/ (then: ros install sbcl-bin)"
command -v oras >/dev/null 2>&1 || die "oras not found: https://oras.land/docs/installation (brew install oras)"
command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1 || die "python3 not found"
[[ "$DEST" = /* ]] || die "CL_REPOSITORY_DEST must be absolute: $DEST"

work="$(mktemp -d)"
parent="$(dirname "$DEST")"
base="$(basename "$DEST")"
mkdir -p "$parent"
# The new client is built here, beside DEST: same filesystem, so the swap
# below is a rename. Removed on any exit before the swap.
stage="$(mktemp -d "$parent/.$base.new.XXXXXX")"
aside=""
# A check of the client in the stage compiles fasls under the stage path, in
# cl-repo's fasl root: no image will load them again.
cache_root="${XDG_CACHE_HOME:-$HOME/.cache}/common-lisp/cl-repo"
drop_fasls_of() {
  local d
  for d in "$cache_root"/*/"${1#/}"; do
    [[ -d "$d" ]] && rm -rf "$d"
  done
  return 0
}
staged="$stage"
cleanup() {
  rm -rf "$work"
  [[ -n "$stage" ]] && rm -rf "$stage"
  drop_fasls_of "$staged"
}
trap cleanup EXIT

here=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
setup="$here/.github/actions/setup-client/setup-client.sh"
if [[ -z "$here" || ! -f "$setup" ]]; then
  setup="$work/setup-client.sh"
  curl -fsSL "https://raw.githubusercontent.com/egao1980/cl-repository/${REF}/.github/actions/setup-client/setup-client.sh" \
    -o "$setup" || die "could not download setup-client.sh (ref ${REF})"
fi

# The command, written to $work first: the check below runs this one, then
# it replaces $BIN_DIR/cl-repo with a rename.
cat > "$work/cl-repo" <<'WRAPPER'
#!/bin/sh
# cl-repo CLI over the client installed by cl-repository's install.sh.
# Finds the newest installed client (cl-oci-<version>), so an upgrade needs no
# edit here.
dest="${CL_REPOSITORY_DEST:-$HOME/.cl-repository-client}"
client="$(ls -d "$dest"/cl-oci-*/ 2>/dev/null | sort -V | tail -1)"
if [ -z "$client" ] || [ ! -f "${client}roswell/cl-repo.ros" ]; then
  echo "cl-repo: no client under $dest (run cl-repository's install.sh)" >&2
  exit 1
fi
export CL_REPOSITORY_CLIENT_DIR="${CL_REPOSITORY_CLIENT_DIR:-$client}"
export CL_REPOSITORY_DEST="$dest"
# The client's own launcher when it has one (0.27.31+): it prepares the
# process before Roswell starts (macOS: clears inherited Mach exception
# ports), and it updates with the client.
if [ -f "${client}roswell/cl-repo" ]; then
  exec /bin/sh "${client}roswell/cl-repo" "$@"
fi
exec ros +Q -- "${client}roswell/cl-repo.ros" "$@"
WRAPPER
chmod +x "$work/cl-repo"

# `cl-repo --version` over the client in $1. Prints the version line; the
# build output goes to $work/check.log, shown when the check fails.
check_client() {
  (cd "$work" && env -u CL_REPOSITORY_CLIENT_DIR CL_REPOSITORY_DEST="$1" \
     "$work/cl-repo" --version 2>"$work/check.log") || {
    tail -40 "$work/check.log" >&2
    return 1
  }
}

echo "Installing the cl-repository client into $DEST (building in $stage)"
(cd "$work" && CL_REPOSITORY_DEST="$stage" bash "$setup") \
  || die "installing the client failed; $DEST is unchanged"

echo "Checking the new client"
version="$(check_client "$stage")" \
  || die "the new client does not start (cl-repo --version failed); $DEST is unchanged"
echo "  $version"

# Swap: the old client aside, the new one in. Between the two renames DEST is
# missing for an instant; a cl-repo started then fails to find the client.
if [[ -e "$DEST" ]]; then
  aside="$parent/.$base.old.$$"
  rm -rf "$aside"
  mv "$DEST" "$aside" || die "could not move $DEST aside; it is unchanged"
fi
if ! mv "$stage" "$DEST"; then
  [[ -n "$aside" ]] && mv "$aside" "$DEST"
  die "could not move the new client to $DEST; the old one is back"
fi
stage=""

# Built again at its final path. If it fails there, the old client goes back.
if ! check_client "$DEST" >/dev/null; then
  if [[ -n "$aside" ]]; then
    rm -rf "$DEST" && mv "$aside" "$DEST"
    die "the new client does not start at $DEST; the old one is back"
  fi
  die "the new client does not start at $DEST"
fi
[[ -n "$aside" ]] && rm -rf "$aside"

mkdir -p "$BIN_DIR"
cp "$work/cl-repo" "$BIN_DIR/.cl-repo.new.$$"
chmod +x "$BIN_DIR/.cl-repo.new.$$"
mv -f "$BIN_DIR/.cl-repo.new.$$" "$BIN_DIR/cl-repo"

echo "Installed $BIN_DIR/cl-repo"
case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) echo "Add $BIN_DIR to PATH, e.g.: export PATH=\"$BIN_DIR:\$PATH\"" ;;
esac
