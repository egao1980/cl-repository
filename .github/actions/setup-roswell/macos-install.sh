#!/usr/bin/env bash
# macOS: Homebrew Roswell + SBCL, installed only when missing.
#
#   macos-install.sh            install what is missing, put brew on PATH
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

main() {
  local -a missing=()
  local f
  eval "$(brew shellenv)"
  while IFS= read -r f; do
    [[ -n "${f}" ]] && missing+=("${f}")
  done < <(missing_formulae)
  if [[ "${#missing[@]}" -gt 0 ]]; then
    brew install "${missing[@]}"
  fi
  printf 'ros: %s (%s)\n' "$(command -v ros)" "$(ros version 2>/dev/null | head -1)"
  printf 'sbcl: %s\n' "$(command -v sbcl)"
  if [[ -n "${GITHUB_PATH:-}" ]]; then
    # GITHUB_PATH prepends; brew last so it beats a cached ~/.roswell/bin.
    printf '%s\n' "${HOME}/.roswell/bin" >> "${GITHUB_PATH}"
    printf '%s\n' "$(brew --prefix)/bin" >> "${GITHUB_PATH}"
  fi
}

# Sourced (tests/setup-roswell/macos-install-test.sh): the functions only.
if [[ "${BASH_SOURCE[0]:-${0}}" == "${0}" ]]; then
  main "$@"
fi
