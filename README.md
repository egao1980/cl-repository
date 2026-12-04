# CL Repository

<img src="https://img.shields.io/badge/WARN-LLM%20GENERATED-FF6347"/>

OCI-based distribution system for Common Lisp packages.

Language versions:
- English: `README.md`
- Russian: `README.ru.md`
- Japanese: `README.ja.md`

Packages are standard OCI artifacts pushable to any OCI-compliant registry (GHCR, Docker Hub, Quay, etc.) and pullable by any OCI client (oras, crane, skopeo) or the included CL-native client.

## Why CL Repository?

Quicklisp is a great way to get started with Common Lisp libraries, but it has limitations. It provides a single curated snapshot that updates monthly -- there's no way to pin `cffi` at 0.24.1 while a colleague uses 0.25, and no lockfile for reproducible builds. More importantly, there's no built-in story for native dependencies. If a library wraps a C library via CFFI, every user needs the right headers and a compiler toolchain to run the groveler locally. On a fresh CI machine, that setup cost adds up quickly.

cl-repo takes a different approach: every CL system is packaged as an OCI artifact -- the same format used by Docker images. You push it to any container registry (GHCR, Docker Hub, your organization's Harbor instance) and pull it back with exact version tags. The registry you already use for container images works as your Lisp package registry too. No additional servers, no new accounts, no custom protocol.

The biggest practical benefit is **platform overlays**. Each package can include prebuilt `.so`/`.dylib`/`.dll` files and pre-groveled CFFI output for specific OS/arch combinations (linux/amd64, darwin/arm64, etc.). These are built once in CI and distributed alongside the source. When someone runs `cl-repo install cffi` on an M1 Mac, the client automatically selects the matching overlay -- no C compiler required at install time. Since CFFI grovel output depends on OS and architecture but not on the CL implementation, a single linux/amd64 overlay serves SBCL, CCL, and ECL equally well. Pure-Lisp systems skip overlays entirely and work everywhere with just a universal source manifest.

If you're familiar with qlot, cl-repo shares the same per-project dependency philosophy but replaces the transport layer. Where qlot pulls from Quicklisp and Ultralisp distributions, cl-repo pulls directly from OCI registries. It's also fully compatible with [OCICL](https://github.com/ocicl/ocicl) -- cl-repo packages work with the OCICL client and vice versa. And since these are standard OCI artifacts, you can always pull them with `oras`, `crane`, or `skopeo` without any Lisp tooling at all.

**At a glance:**

- Store packages in any OCI registry you already have (GHCR, Docker Hub, ECR, Harbor, self-hosted)
- Pin exact versions per project, with lockfile and digest pinning for reproducible CI builds
- Platform overlays: ship prebuilt native libs + pre-groveled CFFI per OS/arch -- no C compiler at install time
- Grovel once, use everywhere: one overlay per platform serves all CL implementations
- Standard OCI tooling: pull with `oras`, `crane`, `skopeo` -- no Lisp required
- Cross-compatible with OCICL


**HTTP.** Registry traffic goes through `http-protocol` on the cl-stack async backend (`http-backend-async` × `event-backend-libuv`, TLS via `cl-stack-ssl`) whenever that stack loads; otherwise `http-backend-dexador`. `CL_REPO_HTTP_BACKEND=async|dexador|auto` forces a choice. CI images still carry dexador until `setup-client` installs native overlays.

**Resolution.** Dependency resolution starts from the newest acceptable version of each package and fetches older versions only around a conflict. One sync or install shares one cache of tag lists, configs, manifests and tokens. On the async backend, registry lookups go out up to 8 at a time on one event loop (`CL_REPO_FETCH_JOBS`, 1 for one at a time). Package configs are kept between runs under `$XDG_CACHE_HOME/cl-repository/configs/` (`CL_REPO_CONFIG_CACHE=<dir>` moves it, `off` disables it). An entry is used only after a HEAD of its tag returns the digest it was stored under. `CL_REPO_TRACE_HTTP=1` logs every registry request to stderr. A sync resolves a package its lock does not hold to the newest published version, not the newest installed one: an older copy is upgraded, installed or in the client's own tree (`~/.cl-repository-client`). The newest version goes into the install tree, which the project searches first, and into the lock. A package the lock holds keeps its version, and when no registry can be asked the installed versions stay. A `(:version name min)` that only older published versions miss fails with `cl-repo: agent-tools 0.4.1 or later is required; the registry has 0.4.0 (published versions: 0.3.2, 0.4.0)` (condition `unsatisfied-dependencies`), and nothing of the older version is installed.

**Offline.** Retries are for a registry that answers. A request that gets no response is retried (after 1, 2 and 4 s) only when its registry has answered before in this run. A registry that has not gets one attempt; when that fails, cl-repo treats it as unreachable: its other requests fail at once for 60 s (condition `registry-unreachable`, a `registry-transport-error`), and the log names it once. Connecting takes at most 10 s (`CL_REPO_CONNECT_TIMEOUT=<seconds>`, `0` leaves it to the request's whole timeout), so a black-holed network fails in that time too. With the network down, a sync whose dependencies are installed keeps the installed versions after one failed request. One that needs a package that is not installed fails at once and names the package and the unreachable registry. A sync from a current `cl-repo.lock` whose entries are installed sends no request at all.

**Busy registry.** A registry that answers 408, 429, 500, 502, 503 or 504, and a PUT or POST that gets no response, are sent again up to 4 times (`CL_REPO_REGISTRY_RETRIES=<n>`, `0` for none). The waits double from 1 s up to 30 s with some randomness, or follow the registry's `Retry-After` (at most 120 s). This covers publishes too: a blob goes to its digest and a manifest to its tag or digest, so sending one again is safe. Authentication and other 4xx answers are not retried. When the retries run out, the error names the request, its URL and the status (condition `registry-transient-error`, a `registry-error`, with a `retry` restart).

## Systems

| System | Description |
|--------|-------------|
| `cl-oci` | CLOS library modeling OCI Image and Distribution specifications |
| `cl-oci-client` | OCI Distribution Spec v1.1 HTTP client |
| `cl-repository-packager` | ASDF plugin + build matrix for packaging CL systems as OCI artifacts |
| `cl-repository-client` | Client library + CLI for installing packages from OCI registries |
| `cl-repository-ql-exporter` | Quicklisp/Ultralisp to OCI artifact bulk exporter |

## Quick Start

Install the `cl-repo` command. You need [Roswell](https://roswell.github.io/) with SBCL, [`oras`](https://oras.land/docs/installation) and python3:

```sh
curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/install.sh | bash
```

The client goes to `~/.cl-repository-client` and the command to `~/.local/bin/cl-repo`. Run it again to upgrade. `~/.cl-repository-client` is a symlink to a release directory under `~/.cl-repository-client.releases/`. An upgrade builds the new client in a new release directory, checks it with `cl-repo --version`, and only then points the symlink at it with one rename. Each `cl-repo` runs from the release directory it started with, so a command that is running during an upgrade keeps its client, and a failed upgrade leaves the old one. The previous release stays; older ones are removed once they have been unchanged for an hour.

In a project directory:

```sh
cl-repo sync
cl-repo test
cl-repo publish
```

A stock `.asd` is enough. `qlfile` / `qlfile.lock` in the same directory are installed too, each entry with its dependencies; a directory with only a `qlfile` is a project as well.
The registry defaults to `https://ghcr.io` / `egao1980/cl-systems`. Source-registry configuration files (`~/.config/common-lisp/source-registry.conf.d`) are not read. The `:tree` / `:directory` entries of a `CL_SOURCE_REGISTRY` you pass are kept, after the project, for sync, test and run alike.
`cl-repo test` runs the suite in a fresh image of the same SBCL that only gets the source registry, so none of the client's own systems (dexador, cl+ssl, its OpenSSL) are loaded there. `CL_REPO_TEST_IN_PROCESS=1` runs it in the client's image instead. There, the compiles of the project's dependencies print no compiler notes, style-warnings or `; compiling file` lines; their real warnings still print, and the project's own files print everything. `CL_REPO_VERBOSE=1` prints the dependencies' notes too.

The test image passes only when it exits 0 and has written a completion marker after `asdf:test-system` returned. An image that exits 0 partway through the suite fails with "the test image exited before the test-op finished". The `ci` action checks the same for its test phase, which runs in process on CCL, ECL and ABCL. The `cl-repo` command checks it too when the suite runs in its own process (`CL_REPO_TEST_IN_PROCESS=1`): it gives `cl-repo test` a fresh marker file and fails an exit 0 that left it unfinished.
Every image cl-repo starts (the client, the test image, the Lisp of `cl-repo run`) compiles into one fasl root, `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`. On SBCL each compile there holds an exclusive lock on its fasl (`<fasl>.lock` beside it) and each load a shared one, so parallel runs do not delete each other's fasls mid-load.
The `cl-repo` command starts SBCL with a 4096 MB heap, the `sbcl-dynamic-space-mb` CI uses (macOS SBCL defaults to 1 GB, and a cold compile of a large suite can exhaust it). The test image gets the same size. `CL_REPO_DYNAMIC_SPACE_MB=<MB>` sets another size; empty or `0` leaves it to Roswell and SBCL.
Building the client prints nothing on stdout, which carries only the command's output: `V=$(cl-repo --version)` holds the version line even on the first run after an upgrade, which compiles the client. The compiler output is kept back. `CL_REPO_VERBOSE=1` sends it to stderr, and a failed build sends it to stderr before the error. Warnings from cl-repo itself and from a library as it loads still go to stderr.

`cl-repo sync` (and so `test` and `run`) records the project's dependency closure in `cl-repo.lock`: each package with its version, index digest and registry, the versions the project registry then loads. While the lock is current (the project's top-level `.asd` files, `qlfile`, `qlfile.lock` and `cl-repo.conf` have the content they had when it was written, and it locks everything the dependency walk reaches), sync installs from it: no resolution and no tag listing, and only a version missing locally is pulled, after a digest check. Otherwise sync resolves and rewrites the lock. `--locked` fails instead of resolving when the lock is not current. `--no-lock` resolves and neither reads nor writes the lock. `cl-repo restore` installs every lock entry again. File write dates do not count (a fresh checkout gives every file a new one): the lock records the sha256 of each of those files (CRLF read as LF) in a second form, `(:inputs (("name" "sha256:…") …))`, after the entries; older clients read the first form only, so they still read such a lock. A lock with no such record (an older client wrote it) is current when the other checks pass, and a sync that installs from it adds the record, entries unchanged; `--locked` leaves the file as it is. An entry with neither registry nor digest (a local-only install) that is not installed makes the lock not current, so `--locked` fails on it. An entry whose version is no tag (a package without a `:version` installs as `latest`) is pulled by its digest. A lock that mixes package lines is not current either: an old multi-system image (`sql-backend-postgres:0.1.0` carries `sql-protocol.asd` 0.1.0) next to a newer own package of what it carries (`sql-protocol` 0.2.0). A sync resolves that carrier again, to the newest published version, and fails (condition `mixed-package-lines`) if the set still mixes. `latest` is a tag that moves: when it names another digest than the lock records, the locked digest is pulled while the registry serves it, and when it does not, the lock is not current and a sync resolves (`--locked` fails). A release tag that names another digest still fails (`lockfile-digest-mismatch`).

### CLI

```sh
cl-repo sync
cl-repo test
cl-repo run -- sbcl --script tool.lisp
cl-repo ros --system foo/tool -l tool.lisp -q
cl-repo publish
cl-repo add-overlay
cl-repo version --bump patch
cl-repo publish --overlay
cl-repo install alexandria
cl-repo prune
```

### Run a Lisp

`cl-repo run -- <command…>` syncs, then runs the command. A Lisp (ros, sbcl, ccl, ecl, abcl) starts with the source registry already set; `CL_SOURCE_REGISTRY` is not exported. `cl-repo ros …` is short for `cl-repo run -- ros …`, and the same goes for the other Lisps. Leading `--system NAME` / `--overlay NAME` are cl-repo's; everything after goes to the Lisp unchanged, `--help` and `ros run` included. `cl-repo ros` starts Roswell with `+Q`, without Quicklisp: a system the project registry lacks fails to load instead of coming from Roswell's Quicklisp dist. A `-Q` among the arguments turns Quicklisp on again.

### Versions

`cl-repo version` prints the project system's `:version`. `cl-repo version 1.4.0` sets it, and
`cl-repo version --bump major|minor|patch|revision` bumps it. `revision` is a fourth part on an
upstream release: `3.5.9` becomes `3.5.9.1`. Only the version string in the `.asd` changes, and
`--system foo/bar` picks another `defsystem` in the file. A publish workflow sets the version
with `cl-repo version "$V"`; no `sed` or sync script.

`cl-repo --version` (or `-V`) prints the client itself: the release its directory was installed
from and the directory, `cl-repo 0.27.38 (/home/me/.cl-repository-client/cl-oci-0.27.38/)`. A
client run from a checkout prints `unknown version`.

### Onboarding Existing Projects

You can onboard projects that are not yet in your OCI registry without first adding them to a Quicklisp dist.

```sh
# qlfile and qlfile.lock are part of sync. A missing system is published, then installed.
cl-repo sync
```

### Embedded OCI Config in .asd

```lisp
(defsystem "my-lib"
  :version "1.0.0"
  :depends-on ("cffi")
  :properties (:cl-repo (:cffi-libraries ("libfoo")
                          :overlays ((:platform (:os "linux" :arch "amd64")
                                      :layers ((:role "native-library"
                                                :files (("lib/libfoo.so" . "libfoo.so"))))))))
  :components (...))
```

See [docs/spec.md](docs/spec.md) for the full specification.

### Incremental Platform Overlays

Platform overlays are additive. You can publish a pure-Lisp package first, then add platform-specific overlays later (e.g., from CI jobs on different OS/arch runners).

#### Workflow

1. **Publish the source-only package** (universal manifest, no overlays):

```lisp
(defsystem "my-cffi-lib"
  :version "1.0.0"
  :depends-on ("cffi")
  :components (...))
```

```sh
cl-repo publish my-cffi-lib --registry ghcr.io --namespace my-org/my-project
```

2. **Build native libraries** on each target platform (in CI or locally).

3. **Record the overlay in the `.asd`**, then publish it. `add-overlay` only edits the file, and only that system's `:overlays` value: comments, `#+` conditionals and layout stay as written. A bare call is this machine's os and arch. Passing any of `--os`, `--arch`, `--lisp` keeps only those parts (a bare flag means this machine). Put the built files in `lib/<key>/` and grovel output in `grovel/<key>/`.

```sh
cl-repo add-overlay --os linux --arch amd64
cl-repo add-overlay --lisp ecl
cl-repo publish
cl-repo publish --overlay
```

`publish` pushes the source manifest and every overlay whose files exist. `publish --overlay` skips source and pushes the most specific match for this machine. `publish --overlay cuda` pushes that named overlay. `sync` installs every matching unnamed overlay, generic first. A name such as `cuda` stays out until `cl-repo sync --overlay cuda`.

#### Reusable workflow (native overlays)

For the parallel matrix → artifact → atomic publish pattern (grpc / cl-stack-ssl style), call:

`egao1980/cl-repository/.github/workflows/publish-native-package.yml@main`

See [docs/ci-native-publish.md](docs/ci-native-publish.md). Caller builds `native-<os>-<arch>` artifacts; the reusable job stages Lisp sources, packages overlays, and pushes to `ghcr.io/<owner>/cl-systems/<package>:<version>`.

#### Consumer CI (canned actions)

Do **not** copy `ci-install.lisp` / `ci-test.lisp` / `publish-checkout.lisp`. Packaging and CI extras live in the `.asd` (`:depends-on` + `:properties (:cl-repo …)`). Hooks in `scripts/ci/` only when the canned path is not enough.

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
```

Private dependencies on `ghcr.io`: see [Private Packages](#private-packages).

Ubuntu jobs in `test-system.yml` / `publish-source.yml` run in
`ghcr.io/egao1980/cl-repository/ci-base` (Roswell + SBCL + client already
installed). That is `jobs.<id>.container` — not a Docker container action. The image is
rebuilt after every client release, with that version baked in and tagged `client-<version>`.
See [docker/ci-base](docker/ci-base/README.md) for its tags and local builds.
macOS / Windows cannot use a job container; they install on the VM (cached).

macOS legs of egao1980 repositories run on a self-hosted Mac first and on
hosted macOS only when it is away (#253). A small Linux `route` job reads the
Mac's heartbeat and maps `macos-latest` to the self-hosted labels
(`[self-hosted, macOS, ARM64, cl-fallback]`) or leaves it alone. A fork's
pull request always gets hosted macOS. The repo variable
`SELF_HOSTED_MACOS=false` means hosted only; `SELF_HOSTED_MACOS=true` opts a
repository of another owner in. Workflows with their own macOS jobs use the
same rule through [`.github/actions/macos-runner`](.github/actions/macos-runner/action.yml):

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

Other implementations (ECL / CCL / ABCL) use `test-system-impl.yml` — same
install/test phases on the VM, impl installed and cached by Roswell. ECL
defaults to `26.5.5` (the cl-stack-mobile pin):

```yaml
jobs:
  test-ecl:
    uses: egao1980/cl-repository/.github/workflows/test-system-impl.yml@main
    with:
      lisp: ecl            # or ccl-bin / abcl-bin (JNA wired for CFFI)
```

Or compose:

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

Source-only publish: `egao1980/cl-repository/.github/workflows/publish-source.yml@main`. Natives: `publish-native-package.yml`. Details: [`.github/actions/ci`](.github/actions/ci/).

`setup-lisp` puts the client on the runner and does not export `CL_SOURCE_REGISTRY`. On a bare VM it runs `setup-client` + `setup-roswell`, caching `~/.roswell` and `.cl-repository` (client key = resolved semver, never the `:latest` alias). `setup-client` resolves `ghcr.io/egao1980/cl-repository/cl-repository-client:latest` (system-name **anchor**) → annotated semver → `oras pull`. **Do not pin a git tag of this repo for the Lisp client** — pass `version` only to freeze the OCI artifact. Call `setup-lisp` in **every job** that needs the client (runner disks are not shared). The job then runs `cl-repo sync` and `cl-repo test`.

#### CI Example (GitHub Actions)

```yaml
jobs:
  publish-source:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5
      - uses: egao1980/cl-repository/.github/actions/setup-lisp@main
      - run: cl-repo publish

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
```

The client automatically selects the matching overlay at install time — pure-Lisp systems skip overlays entirely.

### Install

```sh
cl-repo install alexandria
cl-repo install cffi:0.24.1
```

The artifacts are ordinary OCI images. `oras`, `crane`, and `skopeo` can pull them. Installing into ASDF is `cl-repo install`.

### Removing old versions

`cl-repo install` and `sync` add a directory per version under `~/.local/share/cl-repository/systems/NAME/VERSION/` (`$XDG_DATA_HOME/cl-repository/systems/` when `XDG_DATA_HOME` is set) and never remove one. A sync compares each installed tree of the closure with the image the registry serves for its tag (or the digest `cl-repo.lock` pins) and pulls a stale one again. `cl-repo prune` lists the versions nothing uses any more and how much space they take; `cl-repo prune --delete` removes them.

```sh
cl-repo prune                         # list only
cl-repo prune --lock ../other-project # also keep what that project's lock names
cl-repo prune --delete
```

It keeps each system's newest version (the one ASDF loads), the version installed last, every version named by `cl-repo.lock`, `qlfile.lock` or `qlfile` in the current directory and in each `--lock <file or project directory>`, and the versions the running client is made of. A project that was synced has its versions in its `cl-repo.lock`; pass `--lock` for projects elsewhere. With the removed versions go the provides links (`systems/X -> systems/NAME/`) only those versions needed, their digest cache entries, and their fasls under `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`. `--dry-run` with `--delete` still only lists. `cl-repo gc` is the same command. The client's own releases (`~/.cl-repository-client.releases/`) are not touched; `install.sh` removes the old ones.

### Private Packages

`cl-repo` pulls anonymously unless it finds credentials for the registry's host. The first source that applies wins:

| Source | Sent to | User name |
|---|---|---|
| `CL_REPO_REGISTRY_TOKEN` | the hosts in `CL_REPO_REGISTRY_HOST` (comma-separated, default `ghcr.io`) | `CL_REPO_REGISTRY_USERNAME`, default `x-access-token` |
| `GITHUB_TOKEN` with `GITHUB_ACTOR` (GitHub Actions sets both) | `ghcr.io` only | `GITHUB_ACTOR` |
| `auths` in Docker's `config.json` (`$DOCKER_CONFIG`, else `~/.docker`), as `docker login` writes it | that entry's host | the entry's |

An empty variable counts as unset. Credential helpers (`credsStore`, `credHelpers`) are not read: use `CL_REPO_REGISTRY_TOKEN` instead. The credentials go to the registry's token endpoint (or, to a registry that asks for Basic auth, to the registry), to no other host, and are never printed. A registry that refuses them stops `cl-repo` with an error that names the variable or file, not its value. There is no fallback to an anonymous pull, which would report a private package as missing. Unset the variable to pull anonymously. Publishing does not use these credentials.

Locally, with the GitHub CLI (the token needs `read:packages`):

```sh
CL_REPO_REGISTRY_TOKEN=$(gh auth token) cl-repo test
```

In CI (`test-system.yml`, `test-system-impl.yml`, the `ci` action) the job's `GITHUB_TOKEN` (`permissions: packages: read`) pulls from `ghcr.io`. It reads public packages, and a private package once that package grants the calling repository access. On the package's page, open **Package settings → Manage Actions access → Add repository**, and choose role *Read*. When a package cannot grant access (another account owns it), store a personal access token with `read:packages` as a secret, and pass it as `registry-token`. The workflow maps it to `CL_REPO_REGISTRY_TOKEN`, which comes before `GITHUB_TOKEN`:

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    secrets:
      registry-token: ${{ secrets.PACKAGES_READ_TOKEN }}
```

In your own steps, set `CL_REPO_REGISTRY_TOKEN` in `env:`.

### Loading OCICL Packages

`cl-repo` can pull packages from [OCICL](https://github.com/ocicl/ocicl) registries (`ghcr.io/ocicl/*`). Register the OCICL namespace with `:type :ocicl`:

```lisp
(asdf:load-system "cl-repository-client")
(cl-repo:add-registry "https://ghcr.io" :namespace "ocicl" :type :ocicl)
(cl-repo:load-system "alexandria")
```

Mix cl-repo and OCICL registries — the client searches in order:

```lisp
(cl-repo:add-registry "https://ghcr.io" :namespace "my-org/my-project")          ; cl-repo format (GitHub default)
(cl-repo:add-registry "https://ghcr.io" :namespace "ocicl" :type :ocicl)          ; OCICL format
(cl-repo:load-system "alexandria")  ; tries cl-repo first, falls back to OCICL
```

OCICL differences handled automatically: empty config blobs, tarball prefix stripping, date-commit version tags.

cl-repo packages are also OCICL-compatible — the source layer uses an `<name>-<version>/` root directory prefix and a matching layer title (`<name>-<version>.tar.gz`), so OCICL's client can consume cl-repo packages directly.

### Protected Systems

When running inside a live Lisp image (e.g. connected via Swank/SLIME or Slynk/SLY), updating certain systems can break active connections. `cl-repository-client` provides two protection mechanisms that are enabled by default:

**1. Prefix-based protection** -- systems matching `*protected-system-prefixes*` (default: `("swank" "slynk")`) are skipped when the corresponding package is present in the image. This covers the main system and all subsystems (e.g. `swank/sbcl`, `slynk/mrepl`).

**2. Loaded-systems snapshot** -- on first use of `load-system` or `update`, a snapshot of all currently registered ASDF systems is taken. These systems are never updated or reinstalled. Controlled by `*protect-loaded-systems*` (default: `T`).

```lisp
;; Programmatic API
(setf cl-repo:*protected-system-prefixes* '("swank" "slynk" "my-server"))
(setf cl-repo:*protect-loaded-systems* t)     ; default
(cl-repo:snapshot-loaded-systems)              ; explicit snapshot (normally automatic)
```

CLI: use `--protect` (repeatable) to add extra prefixes:

```sh
cl-repo update --protect hunchentoot --protect my-app
cl-repo load alexandria --protect swank
```

Use `--force` to override all protection and force-update.

## Examples

| Example | Description |
|---------|-------------|
| [01-basic-usage](examples/01-basic-usage/) | Load systems from REPL and CLI |
| [02-publish-system](examples/02-publish-system/) | Build and publish a CL system |
| [03-quicklisp-mirror](examples/03-quicklisp-mirror/) | Mirror Quicklisp to OCI |
| [04-native-deps](examples/04-native-deps/) | CFFI + platform overlays |
| [05-ci-workflow](examples/05-ci-workflow/) | GitHub Actions CI/CD |
| [06-asd-embedded-config](examples/06-asd-embedded-config/) | OCI config embedded in .asd |
| [07-multiplatform-native-ci](examples/07-multiplatform-native-ci/) | Real C lib + CFFI grovel + multiplatform CI |
| [08-github-qlot-onboarding](examples/08-github-qlot-onboarding/) | Onboard GitHub and qlot projects into OCI |

## Development

Requires [Roswell](https://github.com/roswell/roswell) and [qlot](https://github.com/fukamachi/qlot).

```sh
qlot install
qlot exec ros run
```

Or use the devcontainer (VS Code / Cursor with Roswell + Alive features).

### Running Tests

Unit tests:

```sh
qlot exec ros -e '(asdf:test-system "cl-oci")'
qlot exec ros -e '(asdf:test-system "cl-oci-client")'
qlot exec ros -e '(asdf:test-system "cl-repository-packager")'
qlot exec ros -e '(asdf:test-system "cl-repository-client")'
qlot exec ros -e '(asdf:test-system "cl-repository-ql-exporter")'
```

Integration tests (requires Docker OCI registry at `localhost:5050`):

```sh
docker run -d -p 5050:5000 --name oci-registry registry:2
qlot exec ros -e '(asdf:test-system "cl-repository-integration-tests")'
```

Local GitHub Actions testing with Docker + `act`:

```sh
act -W .github/workflows/test.yml -P ubuntu-latest=ghcr.io/catthehacker/ubuntu:act-latest
```

See full tutorial: [docs/tutorial-local-testing-docker-act.md](docs/tutorial-local-testing-docker-act.md).

## License

MIT
