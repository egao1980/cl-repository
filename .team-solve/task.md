---
system: cl-repository-client
test-system: cl-repository-client/tests
brief: saved-image-brief.md
---

cl-repository#535: `cl-repo` starts a saved SBCL executable of the loaded
client (built at install and on first need, per client directory and Roswell
Lisp) instead of loading the client from fasls in every process.

Implement as `saved-image-brief.md` says: image mode in `roswell/cl-repo`
(path, stamp, probe, one rebuild, lock, failed-build fallback, heap and
`--end-runtime-options`, the #280 test marker kept), the
`CL_REPO_SAVE_IMAGE` save step and the saved toplevel in `roswell/cl-repo.ros`
(one setup function shared by the script and the image restore), install.sh's
note that its check builds the image, the help text and README for
`CL_REPO_IMAGE` / `CL_REPO_IMAGE_DIR`. Follow lisp-workspace's
`scripts/lisp-mcp.sh` for the stamp / probe / lock code. Sealed tests:
`tests/client/saved-image-test.lisp`; the rest of the client suite stays
green. Report `cl-repo --version` times (script vs image) on macOS, and on
Windows through the windows CI leg when the coordinator runs it.
