# setup-lisp

One entry point for consumer jobs:

1. **Job is in `ci-base`** (`/opt/cl-ci/ok`) — symlink `$HOME/.roswell` (GHA remaps `HOME` to `/github/home`) and export `CL_*`. No download.
2. **Otherwise** (macOS / Windows / Ubuntu without `container:`) — `setup-roswell`, then the client:
   - `~/.roswell` is cached on Roswell/SBCL versions (do **not** mix the client tag in — a `:latest` bump must not reinstall SBCL).
   - **The prebuilt client** (input `prebuilt`, default `auto`): `cl-repo-bin:<version>-<os>-<arch>`, one pull by digest, cached by digest ([setup-client](../setup-client/README.md#prebuilt-client)). `:latest` is resolved with a cheap `oras manifest fetch` first; the platform is the Lisp's, asked after Roswell is set up.
   - **Otherwise the source tree**: `inputs.dest` (default `.cl-repository`) cached on the **resolved client semver**. A hit skips `setup-client` (no dest wipe / oras walk) and only exports `CL_*`.

Do **not** use a Docker container action (`runs.using: docker`) for this. That runs in an isolated sibling; only the workspace is shared, so SBCL would vanish before `ci`.

```yaml
# Ubuntu — reuse the baked image (test-system.yml does this).
jobs:
  test:
    runs-on: ubuntu-latest
    container: ghcr.io/egao1980/cl-repository/ci-base:latest
    defaults:
      run: { shell: bash }
    steps:
      - uses: actions/checkout@v5
      - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
      - uses: egao1980/cl-repository/.github/actions/ci@main
        with: { phase: install }

# macOS / Windows — no job container (docs: Linux runner required).
      - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
```

Prefer `test-system.yml` so the container wiring stays in one place.

**Fasl cache.** In the ci-base container, activation exports `XDG_CACHE_HOME=/opt/cl-ci/.cache`, the directory where the image build compiled the client. Jobs load those fasls instead of recompiling the client and its bootstrap deps. GHA remaps `HOME` to `/github/home` in job containers, which used to hide them. Dependencies installed per project are cached by [dep-cache](../dep-cache/README.md).
