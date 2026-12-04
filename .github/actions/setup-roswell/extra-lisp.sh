#!/usr/bin/env bash
# Make `ros -L $EXTRA_LISP` work (setup-roswell input `lisp`, cl-repository#316).
# GitHub-hosted: install it when missing, keeping the default Lisp.
# Self-hosted: probe only. Roswell keeps impls and config in the runner
# account's ~/.roswell (ROSWELL_HOME, not the job's HOME), shared by every
# job and by the person at the machine: `ros install` there would change
# their default Lisp.
set -euo pipefail
: "${EXTRA_LISP:?}"
form='(format t "~&lisp ~A ~A~%features ~S~%" (lisp-implementation-type) (lisp-implementation-version) (remove-if-not (lambda (f) (member f (quote (:arm64 :x86-64 :darwin :linux :windows))))  *features*))'
probe() { ros -L "${EXTRA_LISP}" -e "${form}" -q </dev/null; }

if probe; then
  exit 0
fi
if [[ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]]; then
  echo "::error::${EXTRA_LISP} is not installed in this self-hosted runner's Roswell. Install it once outside CI (ros install ${EXTRA_LISP}, then set default.lisp back); CI does not install on a self-hosted runner because Roswell's config there is shared."
  exit 1
fi
default_lisp="$(ros config show default.lisp 2>/dev/null || true)"
ros install "${EXTRA_LISP}"
# `ros install <impl>` makes it the default Lisp; later steps expect SBCL.
if [[ -n "${default_lisp}" ]]; then
  ros config set default.lisp "${default_lisp}"
fi
probe
