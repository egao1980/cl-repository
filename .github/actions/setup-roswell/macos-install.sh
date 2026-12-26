#!/usr/bin/env bash
# macOS: Homebrew Roswell + SBCL, installed only when missing.
#
#   macos-install.sh            install what is missing, put brew on PATH
#                               unless it is there already
#
# Any installed Roswell counts, a HEAD build included: the self-hosted Mac
# shares the user's Homebrew, which has `brew install --HEAD roswell`, and
# `brew install roswell` there fails with "roswell HEAD-… is already
# installed ... brew unlink roswell" (cl-repository#357). Nothing here
# unlinks, upgrades or uninstalls.
set -Eeuo pipefail

# Prints the formulae among roswell and sbcl that are neither in Homebrew
# (any version) nor on PATH (ros, sbcl).
missing_formulae() {
  local formula cmd
  for formula in roswell sbcl; do
    case "${formula}" in
      roswell) cmd=ros ;;
      *) cmd="${formula}" ;;
    esac
    if brew list --versions "${formula}" >/dev/null 2>&1; then
      continue
    fi
    if command -v "${cmd}" >/dev/null 2>&1; then
      continue
    fi
    printf '%s\n' "${formula}"
  done
}

# Roswell #625 added both the native archive and the darm64cl launcher
# after 26.10.119. Build that revision in the hosted job's private prefix
# until a Homebrew release includes it. Never replace a Homebrew keg.
install_ccl_roswell() (
  local prefix="$1" rev=6693cc70f469d0b76056963037f5a6582dccbafd
  local src
  src="$(mktemp -d "${RUNNER_TEMP}/roswell-src.XXXXXX")"
  cd "${src}"
  git init -q
  git fetch --depth=1 https://github.com/roswell/roswell.git "${rev}"
  git checkout -q --detach "${rev}"
  sh bootstrap
  ./configure --prefix="${prefix}"
  make -j2
  make install
)

# on_path DIR: DIR is an entry of PATH.
on_path() {
  case ":${PATH}:" in *":$1:"*) return 0 ;; *) return 1 ;; esac
}

main() {
  local -a missing=()
  local f brew_bin native="" brew_on_path=false
  # Asked before `brew shellenv`, which puts brew's bin in front.
  brew_bin="$(brew --prefix)/bin"
  if on_path "${brew_bin}"; then brew_on_path=true; fi
  eval "$(brew shellenv)"
  if [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted && "${RUNNER_ARCH:-}" == ARM64 &&
        "${EXTRA_LISP:-}" == ccl-bin/1.14 ]]; then
    native="${RUNNER_TEMP:?}/roswell-ccl"
    command -v autoconf >/dev/null || missing+=(autoconf)
    command -v automake >/dev/null || missing+=(automake)
  fi
  while IFS= read -r f; do
    if [[ -n "${native}" && "${f}" == roswell ]]; then continue; fi
    [[ -n "${f}" ]] && missing+=("${f}")
  done < <(missing_formulae)
  if [[ "${#missing[@]}" -gt 0 ]]; then
    brew install "${missing[@]}"
  fi
  if [[ -n "${native}" ]]; then
    install_ccl_roswell "${native}"
    export PATH="${native}/bin:${PATH}"
  fi
  # Even "ros version" bootstraps a default SBCL in a new Roswell home.
  # The next step removes the downloaded impls to select system SBCL.
  printf 'ros: %s\n' "$(command -v ros)"
  printf 'sbcl: %s\n' "$(command -v sbcl)"
  if [[ -n "${GITHUB_PATH:-}" ]]; then
    # GITHUB_PATH prepends. The private prefix wins over both caches and brew.
    printf '%s\n' "${HOME}/.roswell/bin" >> "${GITHUB_PATH}"
    # A brew bin the job already has stays where it is: a second entry would
    # hide tools earlier steps installed, e.g. setup-uv's uv (#604).
    if [[ "${brew_on_path}" == false ]]; then
      printf '%s\n' "${brew_bin}" >> "${GITHUB_PATH}"
    fi
    if [[ -n "${native}" ]]; then printf '%s\n' "${native}/bin" >> "${GITHUB_PATH}"; fi
  fi
}

# Sourced (tests/setup-roswell/macos-install-test.sh): the functions only.
if [[ "${BASH_SOURCE[0]:-${0}}" == "${0}" ]]; then
  main "$@"
fi
