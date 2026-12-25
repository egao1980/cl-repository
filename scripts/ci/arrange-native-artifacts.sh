#!/usr/bin/env bash
# Arrange download-artifact output into lib/<os>-<arch>/ (+ optional grovel/)
# and platforms.txt.
#
# Expects: native-artifacts/native-<os>-<arch>/ from actions/download-artifact.
#
# Artifact layouts supported:
#   1. Flat (cl-stack-ssl): files directly under native-<os>-<arch>/
#      → lib/<os>-<arch>/
#   2. Nested (event backends): native-<os>-<arch>/{lib,grovel}/
#      → lib/<os>-<arch>/ and grovel/<os>-<arch>/
#
# A lone artifact (cl-repository#587): when a run has exactly one artifact,
# actions/download-artifact unpacks it straight into native-artifacts/, with no
# directory of its name. The fourth argument is that artifact's name
# (native-<os>-<arch>): when native-artifacts/ holds no native-* directory, its
# contents are moved into native-artifacts/<name>/ first.
set -euo pipefail

ROOT="${1:-.}"
ART="${2:-native-artifacts}"
PLATFORMS_FILE="${3:-/tmp/platforms.txt}"
LONE="${4:-}"

# actions/upload-artifact and download-artifact drop file modes, and the
# packager keeps the mode it finds: a helper executable beside a library
# (cl-stack-webview-helper) was published without its execute bit
# (cl-repository#536). Every ELF or Mach-O file and every #! script gets
# +x again; libraries are 755 as their build leaves them anyway.
executable_file_p() {
  local magic
  magic=$(od -An -N4 -tx1 "$1" 2>/dev/null | tr -d ' \n')
  case "$magic" in
    7f454c46|feedface|feedfacf|cefaedfe|cffaedfe|cafebabe|2321*) return 0 ;;
  esac
  return 1
}

restore_modes() {
  local f
  while IFS= read -r -d '' f; do
    if executable_file_p "$f"; then
      chmod +x "$f"
    fi
  done < <(find "$1" -type f -print0)
}

cd "$ROOT"

has_native_dirs() {
  local d
  for d in "$ART"/native-*; do
    [ -d "$d" ] && return 0
  done
  return 1
}

if ! has_native_dirs && [ -d "$ART" ] && [ -n "$(ls -A "$ART" 2>/dev/null)" ]; then
  case "$LONE" in
    native-?*-?*)
      echo "lone artifact ${LONE}: unpacked with no directory, moving it into ${ART}/${LONE}/"
      stash="${ART}.lone.$$"
      mv "$ART" "$stash"
      mkdir -p "$ART"
      mv "$stash" "$ART/$LONE"
      ;;
    *)
      echo "error: ${ART} holds files but no native-<os>-<arch> directory, and no lone artifact name was given (got '${LONE}')" >&2
      echo "       download-artifact unpacks a run's only artifact with no directory of its name: pass that name as the fourth argument" >&2
      ls -A "$ART" | awk 'NR <= 20 { print "         " $0 }' >&2
      exit 1
      ;;
  esac
fi

: > "$PLATFORMS_FILE"
mkdir -p lib
rm -rf grovel
# keep lib/ fresh for this arrange pass
find lib -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

for dir in "$ART"/native-*; do
  [ -d "$dir" ] || continue
  slug=$(basename "$dir" | sed 's/^native-//')
  os=$(echo "$slug" | cut -d- -f1)
  arch=$(echo "$slug" | cut -d- -f2)
  target="lib/${os}-${arch}"
  mkdir -p "$target"

  # Nested: lib/ and optional grovel/. Flat: files at artifact root (no lib/).
  # Do not flatten grovel/ into native lib/ when lib/ is absent.
  if [ -d "$dir/lib" ]; then
    cp -a "$dir/lib"/. "$target/"
  elif [ ! -d "$dir/grovel" ]; then
    cp -a "$dir"/. "$target/"
  fi
  if [ -d "$dir/grovel" ]; then
    gdest="grovel/${os}-${arch}"
    mkdir -p "$gdest"
    cp -a "$dir/grovel"/. "$gdest/"
  fi

  restore_modes "$target"
  [ ! -d "grovel/${os}-${arch}" ] || restore_modes "grovel/${os}-${arch}"

  if [ -z "$(find "$target" \( -type f -o -type l \) -print -quit 2>/dev/null)" ]; then
    echo "error: no native files under ${target} (from ${dir})" >&2
    exit 1
  fi
  echo "${os}/${arch}" >> "$PLATFORMS_FILE"
done

if [ ! -s "$PLATFORMS_FILE" ]; then
  echo "error: no native-* artifacts under ${ART}" >&2
  exit 1
fi

echo "Platforms:"
cat "$PLATFORMS_FILE"
echo "Native files:"
find lib \( -type f -o -type l \) | awk 'NR <= 80'
if [ -d grovel ]; then
  echo "Grovel files:"
  find grovel -type f | awk 'NR <= 40'
fi
