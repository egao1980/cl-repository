# setup-client

Composite action: `oras` pull **`cl-repository-client`** from GHCR and export it to later steps.

**Do not pin a git tag of this repo for the Lisp client.** The action default is OCI `:latest` (system-name anchor → annotated semver → `oras pull …:<semver>`). Pin `version` only to freeze a known-bad day.

```yaml
permissions:
  contents: read
  packages: read

steps:
  - uses: actions/checkout@v5
  - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
    with:
      sbcl-version: ${{ env.SBCL_VERSION }}
      roswell-version: ${{ env.ROSWELL_VERSION }}
  # CL_REPOSITORY_DEST / CL_REPOSITORY_CLIENT_DIR already on GITHUB_ENV
  - uses: egao1980/cl-repository/.github/actions/ci@main
    with: { phase: install }
  - uses: egao1980/cl-repository/.github/actions/ci@main
    with: { phase: test }
```

Prefer the reusable workflow `test-system.yml` (no per-repo Lisp scripts). See [../ci](../ci/).

Use `@main` for the **action YAML**. The **artifact** still tracks GHCR `latest` unless you pass `version`.

## Prebuilt client

With `prebuilt: auto` (the default) the action pulls `ghcr.io/egao1980/cl-repository/cl-repo-bin:<version>-<os>-<arch>` when it exists. That is the client tree the source path would assemble (client, bootstrap deps, native overlays for the Lisp's platform) plus its fasls in `_fasl/<implementation identifier>/`, built by [publish-client-bin.yml](../../workflows/publish-client-bin.yml) after each release. It is one `oras pull` by digest into `~/.cache/cl-repo-ci/client-bin/<digest>/` (default `dest` only; another `dest` is used as given). A self-hosted runner keeps the directory; a hosted runner restores it from `actions/cache` by digest. The `ci` action loads it without a compile when the Lisp has the same implementation identifier; other Lisps compile once into their own `_fasl/` subdirectory.

Linux amd64 builds include CCL 1.14 and ECL 26.5.5. Darwin arm64 builds include CCL 1.14 when the runner has a native build. A daily macOS job publishes a supplemental `<version>-darwin-arm64-sbcl-<SBCL version>` tag for Homebrew SBCL. The resolver tries that tag before the regular platform tag. Existing release tags keep their digests.

| Case | Path |
|---|---|
| tag exists for the version and the Lisp's platform | prebuilt |
| `latest` whose tag is not published yet (the minutes after a release, while publish-client-bin builds it) | the newest older prebuilt client for the platform, with a warning (#356) |
| no such tag (client older than the first prebuilt release, a platform with no build) | source, as before |
| `prebuilt: "false"`, `CL_REPO_CLIENT_PREBUILT=false`, or `pull-deps: "false"` | source |
| `prebuilt: "true"` and no tag | the step fails |

`latest` resolves the client's `:latest` anchor first, so both paths give the same version (except in the minutes after a release, see above); a pinned `version` (or `CL_REPOSITORY_CLIENT_VERSION` in `setup-lisp`) picks `<pin>-<os>-<arch>`. With the prebuilt client the action also exports `CL_REPOSITORY_CLIENT_DIGEST`.

## Other jobs

GitHub does not share the runner disk across jobs. Call this action **in every job** that needs the client (same as `actions/setup-node`). Outputs exist so a setup job can forward the resolved version:

```yaml
jobs:
  test:
    strategy:
      matrix:
        os: [ubuntu-latest, macos-latest, windows-latest]
    runs-on: ${{ matrix.os }}
    permissions:
      contents: read
      packages: read
    steps:
      - uses: actions/checkout@v5
      - uses: egao1980/cl-repository/.github/actions/setup-client@main
      - uses: egao1980/cl-repository/.github/actions/ci@main
        with: { phase: install }
```

## Inputs / env

| Input | Default | Meaning |
|-------|---------|---------|
| `version` | `latest` | OCI tag; `latest` is the name-anchor |
| `image` | `ghcr.io/egao1980/cl-repository/cl-repository-client` | |
| `systems` | `ghcr.io/egao1980/cl-systems` | Namespace for qlfile bootstrap deps |
| `pull-deps` | `true` | oras-pull qlfile systems + transitive `depends-on` from cl-systems (no QL); a `(:feature …)` dep only when the Lisp has the feature |
| `dest` | `.cl-repository` | Extract root |
| `oras-version` | `1.2.3` | |

Roswell is not required for this action. Client Lisp deps come from `ghcr.io/egao1980/cl-systems` (`:latest` anchor if present, otherwise highest version tag). ASDF names with `+` map to GHCR `-plus-` (`cl+ssl` → `cl-plus-ssl`). Missing packages fail the step.

## Outputs / env

`client-dir`, `client-version`, `dest` — also `GITHUB_ENV`:

- `CL_REPOSITORY_DEST`
- `CL_REPOSITORY_CLIENT_DIR`
- `CL_REPOSITORY_CLIENT_VERSION` — resolved semver, not `latest`

`CL_SOURCE_REGISTRY` is not set. `cl-repo sync` / `cl-repo test` configure ASDF themselves.
