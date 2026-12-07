# setup-roswell

Roswell (Linux `install-for-ci.sh` / macOS Homebrew / Windows zip) + optional pinned `sbcl-bin`. Prefer `setup-lisp` (uses the `ci-base` job container on Ubuntu; falls back to this action on a VM). Pair with `setup-client` if you compose the install path yourself.

macOS: Homebrew `roswell` + `sbcl`, each installed only when missing (any installed Roswell counts, a HEAD build included; nothing is unlinked or upgraded), then pin `sbcl-bin/system` (PATH SBCL). Do **not** `ros install sbcl-bin` and do **not** `ros use sbcl/system` (source-build pin; cache-hit dies `unable to use`). A self-hosted Mac only checks that the default Lisp is SBCL: its `~/.roswell` is the user's.

```yaml
- uses: actions/checkout@v5
- uses: egao1980/cl-repository/.github/actions/setup-client@main
- uses: egao1980/cl-repository/.github/actions/setup-roswell@main
  with:
    sbcl-version: ${{ env.SBCL_VERSION }}
    roswell-version: ${{ env.ROSWELL_VERSION }}
- uses: egao1980/cl-repository/.github/actions/ci@main
  with: { phase: install }
- uses: egao1980/cl-repository/.github/actions/ci@main
  with: { phase: test }
```

Prefer `test-system.yml` for the 90% case. ECL/CCL jobs: `install-sbcl: "false"` and `lisp: ccl-bin/1.14` (a Roswell name
with its version). The action probes `ros -L <lisp>`; a GitHub-hosted runner
installs it when missing (`~/.roswell/archives` cached, default Lisp kept). A
self-hosted runner only probes: Roswell keeps impls and config in the runner
account's `~/.roswell` (it honours `ROSWELL_HOME`, not a per-job `HOME`), so an
install there would change the default Lisp of every `ros` on the machine.
Install the Lisp there once, outside CI. Name the version in `ros -L` too:
plain `ros -L ccl-bin` reads `ccl-bin.version` from that shared config.

Native `publish-oci.yml` uses setup-client + setup-roswell + `ci` (`phase: install`), not a second QL bootstrap.

## Caching

Release assets (the Roswell tarball / zip) are fetched by `fetch.sh` with
retries into `~/.cache/cl-repo-ci/downloads`, which is cached per Roswell
version. `~/.roswell` (SBCL impls, Quicklisp, qlot) is cached too unless
`cache: false` (setup-lisp caches it itself). A warm job downloads nothing from
GitHub releases; an installed `sbcl-bin/<version>` is reused without asking for
`sbcl-bin_uri.tsv`. Other steps can reuse the helper:

```bash
source .github/actions/setup-roswell/fetch.sh
deb="$(fetch "$url" "name.deb")"
```

