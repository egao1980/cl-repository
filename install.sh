#!/usr/bin/env bash
# Install the cl-repo CLI for one user: the OCI-published cl-repository client
# in ~/.cl-repository-client and a `cl-repo` command in ~/.local/bin.
#
#   curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/install.sh | bash
#
# Needs Roswell (`ros`, with SBCL), `oras` and python3. Re-run to upgrade: the
# client tree is replaced, so packages it installed are fetched again.
#
# Layout: ~/.cl-repository-client is a symlink to one release directory,
# ~/.cl-repository-client.releases/<time>.<id>/. An upgrade builds the new
# client in a new release directory, checks it there with `cl-repo --version`,
# and only then points the symlink at it with one rename(2). The `cl-repo`
# command resolves the symlink when it starts and runs the client from the
# release's own path, which no upgrade moves: a cl-repo that is still loading
# the old client keeps finding its files (#266). `cl-repo` works while an
# upgrade runs, and a failed one leaves the old client. The previous release
# stays; older ones go once they have been unchanged for an hour.
#
# Env: CL_REPOSITORY_DEST (client dir), CL_REPO_BIN_DIR (where `cl-repo` goes),
#      CL_REPOSITORY_CLIENT_VERSION (OCI tag, default latest),
#      CL_REPOSITORY_REF (git ref of setup-client.sh when piped, default main),
#      CL_REPOSITORY_PLATFORM (os/arch of the native overlays, e.g. darwin/amd64).
#
# Native libraries (OpenSSL, libuv) are for the Lisp that runs `cl-repo`,
# Roswell's default one: setup-client.sh asks it for its platform. An x86_64
# Lisp on Apple Silicon (ccl-bin, under Rosetta) gets darwin/amd64 ones, not
# arm64 ones (#301). `ros use ccl-bin` before this script for a CCL cl-repo.
set -euo pipefail

DEST="${CL_REPOSITORY_DEST:-$HOME/.cl-repository-client}"
BIN_DIR="${CL_REPO_BIN_DIR:-$HOME/.local/bin}"
REF="${CL_REPOSITORY_REF:-main}"

die() { echo "install.sh: $*" >&2; exit 1; }

command -v ros >/dev/null 2>&1 || die "Roswell not found: https://roswell.github.io/ (then: ros install sbcl-bin)"
command -v oras >/dev/null 2>&1 || die "oras not found: https://oras.land/docs/installation (brew install oras)"
command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1 || die "python3 not found"
[[ "$DEST" = /* ]] || die "CL_REPOSITORY_DEST must be absolute: $DEST"

PY="$(command -v python3 || command -v python)"
work="$(mktemp -d)"
parent="$(dirname "$DEST")"
base="$(basename "$DEST")"
# Release directories. Beside DEST, so a release path stays on the same
# filesystem as the symlink. "${base#.}": no double dot for the default DEST.
store="$parent/.${base#.}.releases"
mkdir -p "$store"
# A directory's path with every symlink resolved, as the `cl-repo` command
# below resolves it (and so as cl-repo's fasl root records it).
physical() { (CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P); }
# The new client is built here and stays here: the check below compiles it at
# the path it runs from. Removed on any exit before DEST points at it.
release="$(mktemp -d "$store/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")"
release="$(physical "$release")"
chmod 755 "$release"
# cl-repo's fasl root holds a tree of fasls per client path. Best effort: a
# cl-repo still compiling into a tree makes rm fail ("Directory not empty"),
# and a cache left behind must not fail the install.
cache_root="${XDG_CACHE_HOME:-$HOME/.cache}/common-lisp/cl-repo"
drop_fasls_of() {
  local d
  for d in "$cache_root"/*/"${1#/}"; do
    if [[ -d "$d" ]]; then rm -rf "$d" 2>/dev/null || true; fi
  done
  return 0
}
link=""
cleanup() {
  rm -rf "$work"
  [[ -n "$link" ]] && rm -f "$link"
  if [[ -n "$release" ]]; then
    rm -rf "$release"
    drop_fasls_of "$release"
  fi
  return 0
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
# it replaces $BIN_DIR/cl-repo with a rename. DEST goes in as a single-quoted
# sh word: the command runs the client it was installed with (#621).
{
  printf '#!/bin/sh\n# The client directory this command was installed with.\ninstalled=%s\n' \
    "'$(printf '%s' "$DEST" | sed "s/'/'\\\\''/g")'"
  cat <<'WRAPPER'
# cl-repo CLI over the client installed by cl-repository's install.sh.
# Finds the newest installed client (cl-oci-<version>), so an upgrade needs no
# edit here. CL_REPOSITORY_DEST names another client directory.
dest="${CL_REPOSITORY_DEST:-$installed}"
# install.sh makes $dest a symlink to a release directory and upgrades by
# pointing it at a new one. Resolved once, here: the client runs from the
# release's own path, which an upgrade does not move (cl-repository#266).
if real="$(CDPATH='' cd -P -- "$dest" 2>/dev/null && pwd -P)"; then
  dest="$real"
fi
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
} > "$work/cl-repo"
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

# An installed client gets the new one's packages much faster than oras does,
# one by one (#645). A command that runs it, whatever CL_REPOSITORY_DEST says.
installed_client=""
if [[ -d "$DEST" ]]; then
  installed_client="$work/installed-cl-repo"
  printf '#!/bin/sh\nunset CL_REPOSITORY_CLIENT_DIR\nexport CL_REPOSITORY_DEST=%s\nexec %s "$@"\n' \
    "'$(printf '%s' "$DEST" | sed "s/'/'\\\\''/g")'" \
    "'$(printf '%s' "$work/cl-repo" | sed "s/'/'\\\\''/g")'" > "$installed_client"
  chmod +x "$installed_client"
fi

echo "Installing the cl-repository client into $DEST (building in $release)"
# The `cl-repo` command runs Roswell's default Lisp, so setup-client.sh asks
# that one: CL_REPOSITORY_LISP (another Lisp) does not apply here.
(cd "$work" && env -u CL_REPOSITORY_LISP CL_REPOSITORY_DEST="$release" \
   CL_REPOSITORY_INSTALLED_CLIENT="$installed_client" bash "$setup") \
  || die "installing the client failed; $DEST is unchanged"

# The check is the new client's first start: with SBCL as Roswell's default
# Lisp it builds its saved image (#535), so later starts skip loading the
# client.
echo "Checking the new client. Building the saved image (SBCL; once per release)"
version="$(check_client "$release")" \
  || die "the new client does not start (cl-repo --version failed); $DEST is unchanged"
echo "  $version"

# The command first: it runs both layouts (a symlink or, before this
# version, a plain directory), so a cl-repo started from here on runs from a
# release path.
mkdir -p "$BIN_DIR"
cp "$work/cl-repo" "$BIN_DIR/.cl-repo.new.$$"
chmod +x "$BIN_DIR/.cl-repo.new.$$"
mv -f "$BIN_DIR/.cl-repo.new.$$" "$BIN_DIR/cl-repo"

# Windows (#511): PowerShell and cmd.exe cannot run the extensionless sh
# command. cl-repo.cmd beside it runs that command with the Git Bash this
# script runs under, so the newest client is still found at run time and an
# upgrade needs no new launcher.
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*)
    # /usr/bin first on PATH: the sh command uses ls, sort and tail, and a
    # bash started from cmd.exe is not a login shell.
    bash_unix="$(command -v bash)"
    bash_exe="$(cygpath -w "$bash_unix")"
    usr_bin="$(cygpath -w "$(dirname "$bash_unix")")"
    # A shell cuts an exit code to 8 bits; a Windows crash has 32 (0xC0000409,
    # #614). The client writes such a code to %CL_REPO_EXIT_CODE_FILE%. The
    # directory is new to this run: two runs in one second draw the same %RANDOM%.
    sed 's/$/\r/' > "$BIN_DIR/.cl-repo.cmd.new.$$" <<CMD
@echo off
rem cl-repo for PowerShell and cmd.exe, written by cl-repository's install.sh:
rem runs the sh command cl-repo beside this file with Git Bash.
setlocal
set "PATH=${usr_bin};%PATH%"
set cl_repo_tries=0
:newdir
set /a cl_repo_tries+=1
set "cl_repo_dir=%TEMP%\\cl-repo-exit-%RANDOM%-%RANDOM%"
mkdir "%cl_repo_dir%" 2>nul && goto run
if %cl_repo_tries% lss 20 goto newdir
set "cl_repo_dir="
:run
set "CL_REPO_EXIT_CODE_FILE="
if defined cl_repo_dir set "CL_REPO_EXIT_CODE_FILE=%cl_repo_dir%\\code"
"${bash_exe}" "%~dp0cl-repo" %*
set "cl_repo_code=%ERRORLEVEL%"
if not defined cl_repo_dir exit /b %cl_repo_code%
if exist "%cl_repo_dir%\\code" set /p cl_repo_code=<"%cl_repo_dir%\\code"
rmdir /s /q "%cl_repo_dir%" 2>nul
exit /b %cl_repo_code%
CMD
    mv -f "$BIN_DIR/.cl-repo.cmd.new.$$" "$BIN_DIR/cl-repo.cmd"
    ;;
esac

# rename(2) of $1 onto $2. mv would move $1 into $2 when $2 is a symlink to a
# directory (GNU wants -T, BSD -h); os.replace renames onto the link itself.
# Windows (#503): MoveFileEx does not replace a directory, a link to one
# included, so os.replace is refused there. Then the old link is removed and
# the new one renamed in its place: not atomic, DEST is missing between the
# two calls, as in the one-time move of a plain-directory client below. A
# failed rename puts the old link back.
replace_path() {
  local src="$1" dst="$2"
  # Git Bash does not translate every path it hands to python (one with a
  # quote in it stays /tmp/...).
  if command -v cygpath >/dev/null 2>&1; then
    src="$(cygpath -w "$src")"
    dst="$(cygpath -w "$dst")"
  fi
  "$PY" - "$src" "$dst" <<'PY'
import os, sys
src, dst = sys.argv[1], sys.argv[2]
try:
    os.replace(src, dst)
except PermissionError:
    junction = getattr(os.path, "isjunction", lambda p: False)
    if not (os.path.islink(dst) or junction(dst)):
        raise
    old = os.readlink(dst)
    try:
        os.unlink(dst)
    except OSError:
        os.rmdir(dst)
    try:
        os.rename(src, dst)
    except OSError:
        os.symlink(old, dst, target_is_directory=True)
        raise
PY
}

# The previous release, kept by the pruning below.
previous=""
legacy=""
if [[ -L "$DEST" ]]; then
  previous="$(physical "$DEST")" || previous=""
elif [[ -e "$DEST" ]]; then
  # A client installed before releases (a plain directory) becomes one. A
  # directory cannot be replaced by a symlink in one rename, so DEST is
  # missing between these two renames, once.
  previous="$store/legacy.$$"
  mv "$DEST" "$previous" || die "could not move $DEST to $previous; it is unchanged"
  previous="$(physical "$previous")"
  legacy="$previous"
fi

# Relative, so the tree can move with its parent directory.
link="$parent/.${base#.}.link.$$"
rm -f "$link"
ln -s "${store##*/}/${release##*/}" "$link"
if ! replace_path "$link" "$DEST"; then
  [[ -n "$legacy" ]] && mv "$legacy" "$DEST"
  die "could not point $DEST at $release; the old client is in place"
fi
link=""
current="$release"
release=""
# Fasls compiled at DEST's own path, by the plain-directory layout. Dropped
# from the install after the one that made DEST a symlink: until then a
# cl-repo the old command started may still be loading them.
[[ -z "$legacy" ]] && drop_fasls_of "$DEST"

# Releases other than the current and the previous one, once unchanged for an
# hour: a cl-repo still running from one has had that long to finish, and an
# install running beside this one is still writing its own.
for d in "$store"/*/; do
  d="$(physical "$d")" || continue
  [[ "$d" == "$current" || "$d" == "$previous" ]] && continue
  [[ -n "$(find "$d" -maxdepth 0 -mmin -60)" ]] && continue
  rm -rf "$d" 2>/dev/null || echo "install.sh: could not remove all of $d" >&2
  drop_fasls_of "$d"
done

echo "Installed $BIN_DIR/cl-repo"
case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) echo "Add $BIN_DIR to PATH, e.g.: export PATH=\"$BIN_DIR:\$PATH\"" ;;
esac
