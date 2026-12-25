# The tested system's own overlay (cl-repository#506)

`cl-repo test` and `cl-repo sync` in a clean clone of a system with native
libraries or cffi-grovel files get that system's own published natives, so the
clone runs on a machine without the C toolchain, headers or libraries.
Dependencies already get their overlays; this covers the system under test.

## API

New package `cl-repository-client/own-overlay` (file `src/client/own-overlay.lisp`), exporting:

- `(own-overlay-wanted-p asd-file)` → true when the text of ASD-FILE mentions
  `:native-library`, `grovel-file` or `cffi-grovel` (case-insensitive). A cheap
  pre-check: it reads the file as text, never loads or `READ`s it (real .asd
  files use `#.`). False for a missing file.
- `(copy-own-overlay install-dir checkout)` → list of the relative paths
  written (strings, `/` separators, sorted). Copies every file under
  INSTALL-DIR's `native/` and `grovel-cache/` into the same relative place in
  CHECKOUT when CHECKOUT has no file there. Nothing else is copied (sources,
  `.asd`, README stay the checkout's). An existing file in CHECKOUT is never
  overwritten, whatever its content. When it writes anything, it records it in
  CHECKOUT's `.cl-repo-own-overlay.sexp`: one form
  `(:from "<native namestring of INSTALL-DIR>" :files ("native/…" …))`, files
  sorted; a later call adds to that list. Returns NIL and writes no marker when
  there is nothing to copy.
- `(supply-own-overlay checkout system &key install)` → list of the relative
  paths written, as `copy-own-overlay`. SYSTEM is the primary system name; its
  .asd is `CHECKOUT/<system>.asd`. When `own-overlay-wanted-p` is false: NIL,
  INSTALL is not called. Otherwise it calls INSTALL with two arguments, the
  system name and the `:version` string of the checkout's .asd (read as
  `asd-version`/`asd-form-version` read it, without loading), and expects the
  install directory of that published version for the current platform, or NIL.
  Default INSTALL pulls `<system>:<version>` from the registries source policy
  allows, as dependency installs do (platform overlay included), and returns
  its install directory, NIL when no registry has that tag It installs into
  `own-overlay/systems/` beside the systems store, never the store itself: a
  copy there shadowed the checkout in later ASDF loads (#594).
  NIL from INSTALL: signal the warning `own-overlay-unavailable`, return NIL,
  write nothing.
- Condition `own-overlay-unavailable` (a `warning`), readers
  `own-overlay-unavailable-system`, `own-overlay-unavailable-version`. Report
  names both and says the test goes on without them.

## Commands

- `cmd-test` and `cmd-sync` take `:own-overlay` (default T). With it, each
  primary system of the checkout that the run tests or syncs gets
  `supply-own-overlay` after the dependencies are synced and before the test
  image starts. A `cl-repo:` line names what was written.
- CLI: `--no-own-overlay` for `sync` and `test` turns it off; listed in `--help`.

## Locked decisions

- Default on; opt out with `--no-own-overlay`.
- Only the exact version of the checkout's .asd. No fallback to another
  published version: natives of another version can mismatch the checkout's
  bindings. A missing one is a warning, and the run goes on (it fails later as
  today, with `NATIVE-LIBRARY-NOT-FOUND` or the grovel error).
- Files go into the checkout (`grovel-cache/` must sit beside the .asd: the
  .asd picks it at read time), never over an existing file, and are listed in
  `.cl-repo-own-overlay.sexp` so they can be told apart and removed.
- Only `native/` and `grovel-cache/` are copied.
- No new third-party dependency.

## Tests

`tests/client/own-overlay-test.lisp` (in `cl-repository-client/tests`). They
reach the new package through `uiop:symbol-call` / `uiop:find-symbol*` so the
suite still loads before the package exists.
