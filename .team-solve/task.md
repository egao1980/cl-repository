---
system: cl-repository-client
test-system: cl-repository-client/tests
brief: own-overlay-brief.md
---

cl-repository#506: `cl-repo test` / `cl-repo sync` in a clean clone supply the
tested system's own published natives (`native/`, `grovel-cache/`) for the
checkout's exact .asd version.

Implement `src/client/own-overlay.lisp` (package
`cl-repository-client/own-overlay`) as `own-overlay-brief.md` says, the default
INSTALL through the client's existing install path, `:own-overlay` on
`cmd-test` / `cmd-sync`, and `--no-own-overlay` in `roswell/cl-repo.ros`
(help text included). Sealed tests: `tests/client/own-overlay-test.lisp`; the
rest of the client suite stays green. Demo: `cl-repo test` in a clean clone of
event-backend-libuv with no libuv on the library path.
