# CL Repository

<img src="https://img.shields.io/badge/WARN-LLM%20GENERATED-FF6347"/>

Common Lisp packages as OCI images, with a project tool (`cl-repo`) that installs, locks, tests and publishes them.

Language versions:
- English: `README.md`
- Russian: `README.ru.md`
- Japanese: `README.ja.md`

- **Any OCI registry is a Lisp registry.** Packages are ordinary OCI artifacts on GHCR, Docker Hub, Quay, Harbor or your own registry. `oras`, `crane` and `skopeo` pull them with no Lisp at all. The default registry is `ghcr.io/egao1980/cl-systems`.
- **A stock `.asd` is the project file.** `cl-repo sync` installs what `:depends-on` names (and a `qlfile`, if there is one). Extra packaging data goes in the `.asd` under `:properties (:cl-repo …)`.
- **Reproducible installs.** `cl-repo.lock` pins each package's version, digest and registry. A sync from a current lock does no resolution.
- **Tests in a clean image.** `cl-repo test` runs `asdf:test-system` in a fresh SBCL that sees only the project's source registry.
- **Native libraries without a C compiler.** Platform overlays carry prebuilt `.so` / `.dylib` / `.dll` files and grovel output per OS and arch.
- **Works with OCICL.** cl-repo can read OCICL packages, and OCICL can read cl-repo packages.

## Install

You need [Roswell](https://roswell.github.io/) with SBCL, [`oras`](https://oras.land/docs/installation) and python3.

```sh
curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/install.sh | bash
```

This puts the client in `~/.cl-repository-client` and the command in `~/.local/bin/cl-repo`. Run the same line again to upgrade: the new release is built and checked beside the old one, and a failed upgrade keeps the old one. `cl-repo --version` prints the installed release.

**Saved image.** With SBCL as Roswell's default Lisp, `cl-repo` starts a saved executable of the loaded client instead of loading the client in every process: `cl-repo --version` takes about 0.2 s in place of 0.9 s on macOS arm64. The install check builds it. It lives in `~/.cache/common-lisp/cl-repo/images/<client>/<lisp>/cl-repo`; `CL_REPO_IMAGE_DIR` sets the root. It is built again when the client directory, the Lisp, the OS or `CL_REPOSITORY_DEST` changes, and when a source of the client (`src/`, `roswell/`, `*.asd`) is newer than the image, so an edited checkout gets a new image on its next run. A package removed from the client's tree probes the image first. A failed build loads the client as before and records `<image>.failed`; the build is tried again after an hour or once a client source changes, or at once when you delete that file. `CL_REPO_IMAGE=0` loads the client as before.

**With `ros install`.** `ros install <client>/roswell/cl-repo.ros` puts a copy of the script in `~/.roswell/bin`, with `cl-repo.cmd` on Windows, the command for PowerShell and cmd.exe. Roswell runs that copy with no launcher, so the script starts the image itself: the first run builds `cl-repo-ros` (`cl-repo-ros.exe`) in the same directory by the same rules, and later runs start it. The copy takes the files that ship beside the script from the client's `roswell/`.

**Other ways to install.** The client is a public OCI image, so `oras` can fetch it without `install.sh`, and you can load it into a Lisp as an ordinary ASDF system. It also works with Lisps other than SBCL. See [The client with oras](docs/reference.md#the-client-with-oras) and [Other Lisps: CCL](docs/reference.md#other-lisps-ccl).

## Getting started

A new project:

```sh
cl-repo init my-lib                  # ./my-lib/: .asd, Rove tests, CI and publish workflows
cd my-lib && cl-repo test            # passes as created
cl-repo bundle                       # an executable with its native libraries in dist/<name>/ (needs :entry-point)
cl-repo bundle --target emscripten/wasm32 --miser <dir>   # a Miser world and its VM for a web worker
```

`--template protocol` makes a CLOS protocol with an in-memory backend, `--template app` a command-line program. Details: [docs/reference.md](docs/reference.md#new-projects).

In a directory with a `.asd`:

```sh
cl-repo sync                         # install the dependencies and write cl-repo.lock
cl-repo sync --target emscripten/wasm32 --export deps/   # resolve for another platform and copy the sources
cl-repo test                         # sync, then run the test-op in a fresh image
cl-repo ros -e '(asdf:load-system "my-lib")' -q   # sync, then start a Lisp on the project
cl-repo info alexandria              # what the registry holds for a package
cl-repo install cffi:0.24.1          # install a package by name and version, with its dependencies
```

In a directory with several `.asd` files, name the system: `cl-repo test my-lib`. `cl-repo --help` lists every command.

## Core ideas

### Registry and `latest` anchors

A package `foo` at version `1.2.0` is the image `<registry>/<namespace>/foo:1.2.0`. Each system name also has a small anchor at `foo:latest` that names the release it points at. A bare name, `foo:latest` and `"latest"` in a dependency all follow that anchor; `cl-repo info foo:latest` shows the anchor and then the release. Resolution starts from the newest acceptable version and looks at older ones only around a conflict.

### The `.asd` and `:cl-repo` metadata

The `.asd` is read as data: `:version`, `:depends-on` and `:properties`. A `#.` form in it is skipped and never evaluated. Packaging extras (native libraries, overlays, CI settings) go under `:cl-repo`:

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

`cl-repo version` prints or sets `:version`; `cl-repo version --bump patch` bumps it. Full format: [docs/spec.md](docs/spec.md#asdf-embedded-configuration).

### The lock file

`cl-repo sync` records the dependency closure in `cl-repo.lock`. While the lock is current (the project's `.asd`, `qlfile`, `qlfile.lock` and `cl-repo.conf` still have the content they had), sync installs from it. Otherwise it resolves again and rewrites the lock. `--locked` fails when the lock is not current; `--no-lock` ignores it. `cl-repo restore` installs every lock entry again. Packages the project loads from the client's own tree are locked too, marked `:client-tree t`; when the client has another version of one, sync fails unless `--client-tree install` or `--client-tree accept` says which to use. Details: [docs/reference.md](docs/reference.md#the-lock-file).

A system with native libraries or cffi-grovel files gets its own published natives too: `cl-repo sync` and `cl-repo test` copy the `native/` and `grovel-cache/` of the published version that matches the checkout's `.asd` `:version` into the checkout, so a clean clone runs without the C toolchain. Only files the checkout does not have are written, and they are listed in `.cl-repo-own-overlay.sexp`. That published copy is installed in `own-overlay/systems/` beside the systems store, where no ASDF search finds it in place of the checkout. No published copy of that version: a warning, and the run goes on. `cl-repo run` and `cl-repo bundle` sync the same way. `--no-own-overlay` turns it off for any of them.

### The store

Packages are installed once per version under `~/.local/share/cl-repository/systems/NAME/VERSION/` (`$XDG_DATA_HOME/cl-repository/systems/` when `XDG_DATA_HOME` is set) and shared by all projects. A sync checks each installed tree against the image the registry serves for its tag (or the digest the lock pins) and pulls a stale one again: the new tree is unpacked under `staging/` and swapped in, and the old one moves to `replaced/`, so a running Lisp keeps its open files. Compiled files go to `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`.

### Aliases and providers

One package can provide several systems (`cffi` provides `cffi-toolchain`, `cffi-libffi`, …). Each provided name gets its own repository, which holds the same image under the same tag. A bare name picks the package's own release, so an alias mounted at a higher tag by another package does not win. When you publish, the packager never overwrites a tag that holds another package's image; it skips that name with a warning. `CL_REPO_FORCE_ALIASES=1` overrides that, except for the provided name's own release. Slash names (`foo/bar`) live inside package `foo`.

### Native overlays

A package is an OCI image index: one universal manifest with the Lisp source, then one overlay manifest per platform with native libraries and grovel output. `cl-repo sync` installs every overlay that matches the machine, generic first. Named overlays (`cuda`) install only when asked: `cl-repo sync --overlay cuda`. Grovel output depends on OS and arch, so one overlay serves every Lisp. Overlays can be added after the source is published.

## Common tasks

### Publish

```sh
cl-repo publish                      # source and every overlay whose files exist
cl-repo add-overlay --os linux --arch amd64   # record an overlay in the .asd (edits the file only)
cl-repo publish --overlay            # the overlay that matches this machine
cl-repo publish --force              # replace an existing release, including its source and overlays
```

Put built libraries in `lib/<key>/` and grovel output in `grovel/<key>/`. `cl-repo grovel` syncs, loads the system and writes the grovel overlay. Publishing to `--registry` / `--namespace` other than the default works the same way. Details: [docs/reference.md](docs/reference.md#publishing).

### Test in CI

```yaml
jobs:
  test:
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
```

The workflow runs `cl-repo sync` and `cl-repo test`. Do not copy `ci-install.lisp` / `ci-test.lisp` / `publish-checkout.lisp` into your repository; CI extras go in the `.asd`. Source-only publish uses `publish-source.yml`, native packages `publish-native-package.yml`. Other Lisps, composing your own jobs and macOS routing: [docs/ci.md](docs/ci.md).

`cl-repo test --coverage` (SBCL 2.6+) prints expression, branch and line coverage of the project's own code; `--coverage-min N` fails under N percent, `--coverage-html` / `--coverage-lcov` write reports. In CI: `with: { coverage: "true" }`. Details: [docs/reference.md](docs/reference.md#coverage).

Tests that compare with a Python reference (`uv run --with psutil …`) need uv on the runner: `with: { uv: "true" }`. Tests that resolve Maven artifacts with coursier: `with: { coursier: "true" }` (native `cs`, no JVM). Tests that run Maven: `with: { maven: "true" }` (where `mvn` is missing, as in the Linux container, Temurin 21 and a pinned Maven are installed).

Environment for the tests, e.g. one leg per matrix value:

```yaml
jobs:
  versions:
    strategy:
      matrix:
        python: ["3.13", "3.14"]
    uses: egao1980/cl-repository/.github/workflows/test-system.yml@main
    with:
      os-json: '["ubuntu-latest"]'
      env: |
        MY_TEST_PYTHON=${{ matrix.python }}
```

### Private packages

`cl-repo` pulls anonymously unless it finds credentials: `CL_REPO_REGISTRY_TOKEN`, then `GITHUB_TOKEN` in GitHub Actions, then `docker login`'s `config.json`. `cl-repo publish` pushes with the same credentials.

```sh
CL_REPO_REGISTRY_TOKEN=$(gh auth token) cl-repo test
```

Details: [docs/reference.md](docs/reference.md#private-packages).

### Free disk space

```sh
cl-repo prune                         # list versions nothing uses any more
cl-repo prune --lock ../other-project # also keep what that project's lock names
cl-repo prune --delete                # remove them (cl-repo gc is the same command)
```

`prune` keeps each system's newest and last-installed versions, what the locks and qlfiles name, and the client's own systems. It also lists trees that a repair moved to `replaced/`.

### Update

- **Dependencies:** packages the lock holds keep their versions. Delete `cl-repo.lock` and run `cl-repo sync` to resolve every package to the newest published version.
- **The client:** run the install line again.

## Further reading

- [docs/reference.md](docs/reference.md): every command and option, environment variables, sync and lock rules, `cl-repo test` and `cl-repo run`, network behaviour, OCICL, protected systems.
- [docs/ci.md](docs/ci.md): canned workflows and actions, the `ci-base` image, other Lisps, macOS self-hosted routing.
- [docs/ci-native-publish.md](docs/ci-native-publish.md): building and publishing native overlays from a matrix.
- [docs/spec.md](docs/spec.md): the OCI format, anchors, lock file format, `.asd` configuration.
- [docs/requirements/](docs/requirements/overview.md): requirements and native-library rules.
- [docs/tutorial-local-testing-docker-act.md](docs/tutorial-local-testing-docker-act.md): running the workflows locally with Docker and `act`.

### Examples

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

## Systems in this repository

| System | Description |
|--------|-------------|
| `cl-oci` | CLOS library modeling OCI Image and Distribution specifications |
| `cl-oci-client` | OCI Distribution Spec v1.1 HTTP client |
| `cl-repository-packager` | ASDF plugin + build matrix for packaging CL systems as OCI artifacts |
| `cl-repository-client` | Client library + CLI for installing packages from OCI registries |
| `cl-repository-ql-exporter` | Quicklisp/Ultralisp to OCI artifact bulk exporter |

## Development

Requires [Roswell](https://github.com/roswell/roswell) and [qlot](https://github.com/fukamachi/qlot).

```sh
qlot install
qlot exec ros run
```

Or use the devcontainer (VS Code / Cursor with Roswell + Alive features).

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

## License

MIT
