# Saved client image (cl-repository#535)

`cl-repo` starts a saved executable of the loaded client instead of loading
the client from fasls in every process. The owner's requirements (#535
comments): installing cl-repo gives a saved image; the image is built at
install and upgrade time, per client version and Lisp; the launchers start
it; reuse the lisp-mcp launcher pattern (`lisp-workspace/scripts/lisp-mcp.sh`:
executable named by version and Lisp, kept in the cache, a stamp, a probe,
one rebuild, a lock).

Measured before (`cl-repo --version`): 11 to 13 s on Windows 11 (0.34.29),
1.06 s on macOS arm64 (0.35.0, SBCL 2.6.11). Target: about a second on
Windows.

## Where it lives

- Images root: `$CL_REPO_IMAGE_DIR`, else
  `${XDG_CACHE_HOME:-$HOME/.cache}/common-lisp/cl-repo/images`.
- The image: `<root>/<client>/<lisp-key>/cl-repo` (`cl-repo.exe` on Windows).
  - `<client>`: the client directory, physical path (symlinks resolved, as
    `pwd -P`), without its leading `/` and trailing `/`. The client directory
    is `$CL_REPOSITORY_CLIENT_DIR` when set, else the parent of the directory
    that holds `roswell/cl-repo`.
  - `<lisp-key>`: Roswell's default Lisp and its version, as lisp-mcp.sh's
    `lisp_key` reads them from `${ROSWELL_HOME:-$HOME/.roswell}/config`
    (`default.lisp`, default `sbcl-bin`; `<impl>.version`; `system` = what
    `sbcl --version` prints), e.g. `sbcl-bin-2.6.11`.
  - So install.sh's `drop_fasls_of <release>` (it removes
    `<cache>/common-lisp/cl-repo/*/<release path>`) drops a release's images
    with its fasls. No change to install.sh's pruning.
- Stamp: `<image>.stamp`, one line: client directory, lisp key, `uname -s`,
  `uname -r`, `uname -m`, the client's tree (`CL_REPOSITORY_DEST`, physical),
  a checksum of its package directory names, image size in bytes (lisp-mcp.sh's
  `stamp_key`). A package removed with its native library changes it: the
  image is probed and rebuilt when it does not start (#567).
- Build record: `<image>.build`, one line: client directory, lisp key, the
  client's tree. Another value, or a client source (`src/`, `roswell/`,
  top-level `*.asd`) newer than the image, rebuilds it (#567).
- Build lock: directory `<image>.lock`; stale after 30 min. Built into a
  temporary file beside the image and renamed onto it.
- Failed build: `<image>.failed` holds the key of the attempt (client, lisp
  key, OS, client's tree). It holds for an hour or until a client source is
  newer than it; deleting it retries at once (#567).

## roswell/cl-repo (the launcher)

Image mode applies when all hold: `CL_REPO_IMAGE` is not `0`; the default
Lisp (`default.lisp`) starts with `sbcl`. Otherwise: today's script run,
unchanged (`ros … -- cl-repo.ros "$@"`).

In image mode:

1. No image: build it (below). stderr gets one line
   `cl-repo: building the saved image <path> (once per client and Lisp)`.
2. Image there, stamp missing, different or older than the image: probe it
   (`<image> --end-runtime-options --version`, stdin closed, 20 s timeout).
   Exit 0: write the stamp. A timeout: run it anyway. Any other exit: rebuild
   once under the lock (skipped when another process rebuilt it meanwhile and
   it now probes fine), probe again.
3. Run: `<image> [--dynamic-space-size <heap>] --end-runtime-options "$@"`.
   `<heap>` as today (`CL_REPO_DYNAMIC_SPACE_MB`, default 4096, empty or 0:
   no option). In image mode no option means the heap the image was built
   with (`:save-runtime-options` keeps the build's size; the build passes
   `dynamic-space-size=<heap>` to ros from the same setting), not Roswell's
   or SBCL's default (#566). `cl-repo test` keeps its completion marker exactly as now
   (`CL_REPO_TEST_MARKER`, the "started" check, the exit code passed
   through); other commands `exec` the image.
4. Build failed (non-zero exit, or no executable written): stderr gets
   `cl-repo: the saved image could not be built; loading the client (see <log>)`,
   `<image>.failed` records the stamp key, and this run (and later runs while
   that key matches) use the script. A changed key (new Lisp, new client)
   tries again. Build output goes to a log file beside the image, never to
   stdout (`V=$(cl-repo --version)` stays one line).

Build: `ros [dynamic-space-size=<heap>] +Q -e '<the exception-port form>' --
<client>/roswell/cl-repo.ros` with `CL_REPO_SAVE_IMAGE=<temporary path>` in
the environment, stdin `/dev/null`, stdout and stderr to the log. Concurrent
first runs: one builds, the others wait on the lock, then use its image.

## roswell/cl-repo.ros

- With `CL_REPO_SAVE_IMAGE` set: it loads the client exactly as now, defines
  its package and `main`, then saves an SBCL executable at that path
  (`sb-ext:save-lisp-and-die`, `:executable t`,
  `:save-runtime-options :accept-runtime-options`) and never runs `main` in
  the building process.
- The saved toplevel:
  1. on darwin, clears the inherited Mach exception ports (the same call as
     the launcher's `-e` form) before anything else;
  2. drops the first `--end-runtime-options` from `sb-ext:*posix-argv*`
     (checked: SBCL 2.6.11 consumes `--dynamic-space-size N` and leaves
     `--end-runtime-options` and everything after it in `*posix-argv*`).
     With `:accept-runtime-options` the runtime scans all of argv up to a
     literal `--`, and `--end-runtime-options` does not stop it: a later
     `--dynamic-space-size`, `--control-stack-size`, `--tls-limit` or
     `--[no-]merge-core-pages` would be taken by the runtime. So the
     launcher runs the script for a command line with one of them before any
     `--` (#566); `--noinform` and other words stay the command's;
  3. reruns the per-process setup the script does before loading: source
     registry over the client and dest trees from the current environment
     (`CL_REPOSITORY_DEST`, `CL_REPOSITORY_CLIENT_DIR`), the newest-release
     search (`install-client-tree-search`), the client's output translations
     (`fasl-key`), the fasl lock, `CL_REPOSITORY_DEST` when unset. ASDF clears
     its configuration when an image is saved; the image must not use the
     build process's settings;
  4. calls `main` with the remaining arguments as Roswell does
     (`ros:*argv*` set, `(ros:quit (apply 'main args))`), and exits 1 on an
     unhandled error (no debugger: `--disable-debugger` behaviour).
- One copy of that setup: the script path and the image restore call the
  same function. No second hand-written setup.
- What a command loads later (`publish` / `lint` load the packager, `load`
  loads user systems) resolves through the restored registry, exactly as in a
  script run.

## roswell/cl-repo.ros with no launcher (cl-repository#589)

`ros install <client>/roswell/cl-repo.ros` copies the script alone to
`~/.roswell/bin` and Roswell runs it (`bin/cl-repo`, on Windows
`bin/cl-repo.cmd`): `roswell/cl-repo` is not in that path. So the script looks
for an image before it loads the client (`cl-repo-launch:start-image`, its
first call), by the rules above, in plain CL + UIOP:

- The same images root and `<client>/<lisp-key>/` directory. `<client>` is
  the client directory as the Lisp names it (drive and directory names,
  symlinks not resolved on Windows); `<lisp-key>` is Roswell's name of the
  running Lisp (`ros:opt "impl"`, `/` as `-`).
- Its own files, `cl-repo-ros` (`cl-repo-ros.exe`) with `.build`, `.stamp`,
  `.failed`, `.lock` (a file) and `.log`: the two launchers never share an
  image or a record, also when the directory is the same.
- Image mode: SBCL, `CL_REPO_IMAGE` not `0`, no `CL_REPO_SAVE_IMAGE`, no
  `CL_REPO_SCRIPT`, no runtime option before any `--`, and a client directory
  found. The build runs `ros -L <impl> [dynamic-space-size=<heap>] +Q --
  <client>/roswell/cl-repo.ros` with `CL_REPO_SAVE_IMAGE` set.
- `CL_REPO_SCRIPT=1`: the launcher's word that this run loads the client.
  `roswell/cl-repo` sets it when it runs the script, the image when its SBCL
  is gone. The script clears it once the client is loaded.
- Not carried over: the test completion marker (`CL_REPO_TEST_MARKER`).
- A copy outside a client tree takes `fasl-lock.lisp`, `fasl-key.lisp` and
  `abcl-jna.lisp` from the client's `roswell/` (cl-repository#590), and with
  `CL_REPOSITORY_DEST` its client is the newest `cl-oci-<version>/` there.

Tests: `tests/client/script-image-test.lisp`.

## install.sh

Its `check_client` runs `cl-repo --version` over the new release: that run
builds the image (image mode is the default), so an install or upgrade ends
with the image built and checked. Its output says so
(`Building the saved image`). On Windows `cl-repo.cmd` runs the same sh
launcher, so it gets the image too.

## Locked decisions

- Image mode is SBCL only. CCL, ECL, ABCL keep the script (a later issue).
- No new command and no new public Lisp API. Env: `CL_REPO_IMAGE=0` (opt
  out), `CL_REPO_IMAGE_DIR` (images root).
- The image holds the client only. Nothing about the project is saved.
- The image is never used for the test image `cl-repo test` starts, nor for
  `cl-repo run` children: they start as now.
- No backward compatibility shims: the launcher and cl-repo.ros change
  together (the installed wrapper already prefers the client's own
  `roswell/cl-repo`).

## Tests

`tests/client/saved-image-test.lisp` (sealed). The launcher cases use a fake
`ros` on `PATH`: its build writes a fake executable at
`$CL_REPO_SAVE_IMAGE`; the fake image logs its arguments. One case builds the
real image over the checkout's client and the dest of the running client
(`CL_REPOSITORY_DEST`); it is skipped when that is unset, on Windows and on
Lisps other than SBCL.
