# CI with cl-repo

Language versions: English (`ci.md`), Russian (`ci.ru.md`), Japanese (`ci.ja.md`).

GitHub Actions workflows and actions in this repository, for projects that install, test and publish with `cl-repo`. The client itself is described in [reference.md](reference.md).

## Canned workflows

Do **not** copy `ci-install.lisp` / `ci-test.lisp` / `publish-checkout.lisp`. Packaging and CI extras live in the `.asd` (`:depends-on` + `:properties (:cl-repo …)`). Hooks in `scripts/ci/` only when the canned path is not enough.

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
```

| Workflow | Use |
|---|---|
| `test-system.yml` | `cl-repo sync`, then `cl-repo test`, on SBCL |
| `test-system-impl.yml` | The same on ECL, CCL or ABCL |
| `publish-source.yml` | Publish a source-only package |
| `publish-native-package.yml` | Publish a package with native overlays ([ci-native-publish.md](ci-native-publish.md)) |

Ubuntu jobs in `test-system.yml` / `publish-source.yml` run in
`ghcr.io/egao1980/cl-repository/ci-base` (Roswell + SBCL + client already
installed). That is `jobs.<id>.container` — not a Docker container action. The image is
rebuilt after every client release, with that version baked in and tagged `client-<version>`.
See [docker/ci-base](../docker/ci-base/README.md) for its tags and local builds.
macOS / Windows cannot use a job container; they install on the VM (cached).

**The client is prebuilt.** On the VM (macOS, Windows, Ubuntu without `ci-image`) `setup-lisp` pulls the prebuilt client, `cl-repo-bin:<version>-<os>-<arch>`: the client, its bootstrap dependencies and their fasls, in one pull, cached by digest. Only cl-repository's own jobs that build the client pull the source tree (`prebuilt: "false"`). Other Lisps get the same tree and compile the client once. Details: [The client with oras](reference.md#the-client-with-oras).

**Dependency cache.** `test-system.yml` and `test-system-impl.yml` cache the installed systems with their fasls ([dep-cache](../.github/actions/dep-cache/README.md)). A job that misses its exact key restores the newest cache of the same OS, architecture, Lisp version and ci-base image: from the same day, an earlier day, or an earlier client version. A cache made under another home directory supplies the systems only, and they are compiled again (#606). The project's own fasls are never cached: every run compiles the project's systems and test systems from its checkout (#461).

## Coverage

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    with:
      coverage: "true"      # summary in the log, coverage-<os> artifact
      coverage-min: "80"    # optional: fail under 80% total expression coverage
```

The test step runs `cl-repo test --coverage` (SBCL 2.6+, client 0.28.0+). Each leg prints the coverage summary and uploads `coverage/lcov.info` and `coverage/html/` as the artifact `coverage-<os>` (Linux, macOS, Windows). `coverage-min` alone turns coverage on. A job of your own passes `coverage` / `coverage-min` to the `ci` action's test phase. Details: [reference.md](reference.md#coverage).

## Client-tree lock entries

`cl-repo.lock` locks the packages a project loads from the client's own tree with `:client-tree t`, at the version of the client that wrote it. The CI client follows `latest`, so a lock from a dev machine often names another version than the runner's client holds. In CI the canned workflows and the `ci` action then use the runner's copy (`CL_REPO_CLIENT_TREE=accept`): the job neither fails nor installs the locked version, and `cl-repo.lock` in the checkout is not written. A local `cl-repo sync` still stops with `client-tree-version-mismatch` by default. When the runner's copy is below a `:version` floor of the closure, the locked version is installed ([#620](https://github.com/egao1980/cl-repository/issues/620)).

To change it, pass `client-tree: install` (install the locked version) or `client-tree: error` to `test-system.yml`, `test-system-impl.yml`, `publish-source.yml` or the `ci` action. A job of your own can also set `CL_REPO_CLIENT_TREE` in `env:`; the action input wins over it. Details: [reference.md](reference.md#packages-from-the-clients-own-tree).

## Versions already on the registry

`publish-source.yml` and the `ci` action's publish phase leave a version the registry already has alone: the log says `already on the registry: not publishing it again`, and the job passes. A rebuild is not byte-identical, so pushing it again would change the digest clients recorded. A multi-system repo can therefore publish every system on each release; only the bumped ones are pushed. Pass `force: true` to republish on purpose (a packager fix).

## Other implementations

Other implementations (ECL / CCL / ABCL) use `test-system-impl.yml` — same
install/test phases on the VM, impl installed and cached by Roswell. ECL
defaults to `26.5.5` (the cl-stack-mobile pin):

```yaml
jobs:
  test-ecl:
    uses: egao1980/cl-repository/.github/workflows/test-system-impl.yml@main
    with:
      lisp: ecl            # or ccl-bin / abcl-bin (JNA wired for CFFI)
      uv: "true"           # optional: uv on PATH
      env: |               # optional: NAME=VALUE lines for install and test
        UV_PYTHON_PREFERENCE=only-managed
```

It takes the same `uv`, `coursier`, `maven` and `env` inputs as `test-system.yml`, with the same defaults, plus `working-directory` for a project in a subdirectory. There is no OS matrix: one job per call, on `runs-on` (default `ubuntu-latest`). macOS is not routed to the self-hosted Mac: pass its label (`cl-fallback`) in `runs-on`.

Where it runs:

| `lisp:` | `ubuntu-latest` | self-hosted macOS | `macos-latest` | `windows-latest` |
|---|---|---|---|---|
| `ecl` | Yes, used in CI. Build deps from apt; ECL built from source once (~6 min), cached | Only when ECL is already installed there | Untested: no build-deps step | Untested: Roswell builds ECL with configure/make |
| `ccl-bin` | Yes, used in CI | Only when CCL is already installed there | Untested | Untested |
| `abcl-bin` | Yes, used in CI. JDK 21, JNA jars cached | Only when ABCL is already installed there | Untested | Untested: the JNA `CLASSPATH` is joined with `:`; Windows needs `;` |

On a self-hosted runner the workflow never installs a Lisp: its `~/.roswell` is shared with other jobs (#314). It runs the installed one with `ros -L`.

## Composing your own job

```yaml
permissions:
  contents: read
  packages: read
# Ubuntu only — omit container: on macos/windows.
container: ghcr.io/egao1980/cl-repository/ci-base:latest
defaults:
  run: { shell: bash }
steps:
  - uses: actions/checkout@v5
  - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
  - uses: egao1980/cl-repository/.github/actions/ci@main
    with: { phase: install }
  - uses: egao1980/cl-repository/.github/actions/ci@main
    with: { phase: test }
```

Details: [`.github/actions/ci`](../.github/actions/ci/). The test phase passes only when the suite wrote its completion marker (`CL_REPO_CI_TEST_MARKER`); on CCL, ECL and ABCL the suite runs in the client's process, and an exit 0 partway through still fails.

`setup-lisp` puts the client on the runner and does not export `CL_SOURCE_REGISTRY`. On a bare VM it runs `setup-client` + `setup-roswell`, caching `~/.roswell` and `.cl-repository` (client key = resolved semver, never the `:latest` alias). `setup-client` resolves `ghcr.io/egao1980/cl-repository/cl-repository-client:latest` (system-name **anchor**) → annotated semver → `oras pull`. **Do not pin a git tag of this repo for the Lisp client** — pass `version` only to freeze the OCI artifact. Call `setup-lisp` in **every job** that needs the client (runner disks are not shared). The job then runs `cl-repo sync` and `cl-repo test`.

### Publishing from a matrix

```yaml
permissions:
  packages: write

jobs:
  publish-source:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5
      - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
      - run: cl-repo publish
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}  # push credentials (GITHUB_ACTOR is set)

  add-overlay:
    needs: publish-source
    strategy:
      matrix:
        include:
          - os: linux
            arch: amd64
            runner: ubuntu-latest
            lib: lib/linux-amd64/libfoo.so
          - os: darwin
            arch: arm64
            runner: macos-14
            lib: lib/darwin-arm64/libfoo.dylib
    runs-on: ${{ matrix.runner }}
    steps:
      - uses: actions/checkout@v5
      - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
      - run: make native
      - run: cl-repo add-overlay --os ${{ matrix.os }} --arch ${{ matrix.arch }}
      - run: cl-repo publish --overlay
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}  # push credentials (GITHUB_ACTOR is set)
```

The client automatically selects the matching overlay at install time — pure-Lisp systems skip overlays entirely. For the parallel matrix → artifact → one publish pattern (grpc / cl-stack-ssl style), call `egao1980/cl-repository/.github/workflows/publish-native-package.yml@main`: the caller builds `native-<os>-<arch>` artifacts, and the reusable job stages Lisp sources, packages overlays, and pushes to `ghcr.io/<owner>/cl-systems/<package>:<version>`. See [ci-native-publish.md](ci-native-publish.md).

## Private packages in CI

In CI (`test-system.yml`, `test-system-impl.yml`, the `ci` action) the job's `GITHUB_TOKEN` (`permissions: packages: read`) pulls from `ghcr.io`. It reads public packages, and a private package once that package grants the calling repository access. On the package's page, open **Package settings → Manage Actions access → Add repository**, and choose role *Read*. When a package cannot grant access (another account owns it), store a personal access token with `read:packages` as a secret, and pass it as `registry-token`. The workflow maps it to `CL_REPO_REGISTRY_TOKEN`, which comes before `GITHUB_TOKEN`:

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    secrets:
      registry-token: ${{ secrets.PACKAGES_READ_TOKEN }}
```

In your own steps, set `CL_REPO_REGISTRY_TOKEN` in `env:`. The order of credential sources is in [reference.md](reference.md#private-packages).

The suite itself does not get the tokens: `cl-repo test` reads them for its sync and starts the test image without `GITHUB_TOKEN` and `CL_REPO_REGISTRY_TOKEN` (#602). Tests that pull private packages need `test-token: "true"` (`test-system.yml`, `test-system-impl.yml`, the `ci` action).

## macOS: self-hosted first

macOS legs of egao1980 repositories run on a self-hosted Mac first and on
hosted macOS only when it is away (#253). A small Linux `route` job reads the
Mac's heartbeat and maps `macos-latest` to the self-hosted labels
(`[self-hosted, macOS, ARM64, cl-fallback]`) or leaves it alone. The
dispatcher on the Mac, which starts one runner per job, rewrites the heartbeat
every 60 s while it can reach GitHub; a heartbeat older than 10 minutes (input `max-age-minutes`),
missing or unreadable sends the legs to hosted macOS. A fork's
pull request always gets hosted macOS. The repo variable
`SELF_HOSTED_MACOS=false` means hosted only; `SELF_HOSTED_MACOS=true` opts a
repository of another owner in. `test-system.yml` does this for you. Workflows
with their own macOS jobs use the same rule through
[`.github/actions/macos-runner`](../.github/actions/macos-runner/action.yml):

```yaml
jobs:
  route:
    runs-on: ubuntu-latest
    outputs:
      map: ${{ steps.mac.outputs.map }}
    steps:
      - id: mac
        uses: egao1980/cl-repository/.github/actions/macos-runner@main
        with:
          mode: ${{ vars.SELF_HOSTED_MACOS }}
  build:
    needs: route
    runs-on: ${{ fromJSON(needs.route.outputs.map)[matrix.os] || matrix.os }}
```

The action's `labels` input lists the labels to route (default `["macos-latest"]`). Only Apple-silicon labels can move: `macos-latest`, `macos-14` and later, and their `-xlarge` sizes.
