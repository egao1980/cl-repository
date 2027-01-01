# cl-repo reference

Language versions: English (`reference.md`), Russian (`reference.ru.md`), Japanese (`reference.ja.md`).

The [README](../README.md) gives the short version. This page has the details of the `cl-repo` client: commands, options, environment variables, and how sync, the lock, tests and the network behave. CI is in [ci.md](ci.md); the package format is in [spec.md](spec.md).

- [Why cl-repo](#why-cl-repo)
- [The client install](#the-client-install)
- [The client with oras](#the-client-with-oras)
- [Other Lisps: CCL](#other-lisps-ccl)
- [Commands](#commands)
- [Shell completion](#shell-completion)
- [Projects](#projects)
- [Sync and the store](#sync-and-the-store)
- [The lock file](#the-lock-file)
- [cl-repo test](#cl-repo-test)
- [Run a Lisp](#run-a-lisp)
- [Versions](#versions)
- [Publishing](#publishing)
- [Removing old versions](#removing-old-versions)
- [Private packages](#private-packages)
- [Network](#network)
- [Loading OCICL packages](#loading-ocicl-packages)
- [Protected systems](#protected-systems)
- [Environment variables](#environment-variables)

## Why cl-repo

Quicklisp is a great way to get started with Common Lisp libraries, but it has limitations. It provides a single curated snapshot that updates monthly -- there's no way to pin `cffi` at 0.24.1 while a colleague uses 0.25, and no lockfile for reproducible builds. More importantly, there's no built-in story for native dependencies. If a library wraps a C library via CFFI, every user needs the right headers and a compiler toolchain to run the groveler locally. On a fresh CI machine, that setup cost adds up quickly.

cl-repo takes a different approach: every CL system is packaged as an OCI artifact -- the same format used by Docker images. You push it to any container registry (GHCR, Docker Hub, your organization's Harbor instance) and pull it back with exact version tags. The registry you already use for container images works as your Lisp package registry too. No additional servers, no new accounts, no custom protocol.

The biggest practical benefit is **platform overlays**. Each package can include prebuilt `.so`/`.dylib`/`.dll` files and pre-groveled CFFI output for specific OS/arch combinations (linux/amd64, darwin/arm64, etc.). These are built once in CI and distributed alongside the source. When someone runs `cl-repo install cffi` on an M1 Mac, the client automatically selects the matching overlay -- no C compiler required at install time. Since CFFI grovel output depends on OS and architecture but not on the CL implementation, a single linux/amd64 overlay serves SBCL, CCL, and ECL equally well. Pure-Lisp systems skip overlays entirely and work everywhere with just a universal source manifest.

If you're familiar with qlot, cl-repo shares the same per-project dependency philosophy but replaces the transport layer. Where qlot pulls from Quicklisp and Ultralisp distributions, cl-repo pulls directly from OCI registries. It's also fully compatible with [OCICL](https://github.com/ocicl/ocicl) -- cl-repo packages work with the OCICL client and vice versa. And since these are standard OCI artifacts, you can always pull them with `oras`, `crane`, or `skopeo` without any Lisp tooling at all.

## The client install

`install.sh` puts the client in `~/.cl-repository-client` and the command in `~/.local/bin/cl-repo`. Run it again to upgrade. `~/.cl-repository-client` is a symlink to a release directory under `~/.cl-repository-client.releases/`. An upgrade builds the new client in a new release directory, checks it with `cl-repo --version`, and only then points the symlink at it with one rename. Each `cl-repo` runs from the release directory it started with, so a command that is running during an upgrade keeps its client, and a failed upgrade leaves the old one. The previous release stays; older ones are removed once they have been unchanged for an hour. An upgrade gets the new client's packages with the client already installed (`cl-repo client-deps <directory> <names…>`, from 0.55.0): one resolution, parallel downloads and the layer cache, under a minute instead of about six. The first install, an older client, `CL_REPOSITORY_PLATFORM` and any failure use `oras`, one package after another.

`install.sh` reads `CL_REPOSITORY_DEST` (the client directory, absolute), `CL_REPO_BIN_DIR` (where `cl-repo` goes), `CL_REPOSITORY_CLIENT_VERSION` (the OCI tag, default `latest`), `CL_REPOSITORY_REF` (the git ref of `setup-client.sh` when the script is piped, default `main`) and `CL_REPOSITORY_PLATFORM` (`os/arch`, such as `darwin/amd64`: the platform of the native libraries to install). By default the native libraries are those of Roswell's default Lisp, the one `cl-repo` runs. The `cl-repo` it writes runs the client in the directory it was installed with; `CL_REPOSITORY_DEST` set when you run it names another one ([#621](https://github.com/egao1980/cl-repository/issues/621)).

Building the client prints nothing on stdout, which carries only the command's output: `V=$(cl-repo --version)` holds the version line even on the first run after an upgrade, which compiles the client. The compiler output is kept back. `CL_REPO_VERBOSE=1` sends it to stderr, and a failed build sends it to stderr before the error. Warnings from cl-repo itself and from a library as it loads still go to stderr.

The `cl-repo` command starts SBCL with a 4096 MB heap, the `sbcl-dynamic-space-mb` CI uses (macOS SBCL defaults to 1 GB, and a cold compile of a large suite can exhaust it). The test image gets the same size by default. `CL_REPO_DYNAMIC_SPACE_MB=<MB>` sets another size. An empty value or `0` leaves it to Roswell and SBCL.

**Host Lisp (#630).** `CL_REPO_HOST_LISP=<absolute path of a miser executable>`, or that path as the only line of `~/.config/cl-repository/host-lisp` (`$XDG_CONFIG_HOME`), runs the client itself on [Miser](https://github.com/coalton-lang/miser). The variable wins; `roswell` or nothing is Roswell's default Lisp. Projects keep Roswell's default Lisp: `cl-repo.lock`, overlays and the test image do not change. `load`, `grovel`, `bundle`, `test --coverage` and `test` with `CL_REPO_TEST_IN_PROCESS` need the project's Lisp in the client, so they stay on Roswell's Lisp. When the executable is missing, is not a Miser, or on Windows, `cl-repo` says so and uses Roswell's Lisp.

## The client with oras

The client is an ordinary OCI image, so `oras` can fetch it without `install.sh`: to pin a version, to keep the client in a directory of your choice, or to load it into a Lisp of your own.

**The image.** `ghcr.io/egao1980/cl-repository/cl-repository-client` is public: pulls need no login. Each release is a tag named after its version. `latest` is a small anchor that holds no files; its `org.opencontainers.image.version` annotation names the newest release. A release is an image index with one manifest, for every platform, and one layer, `cl-oci-<version>.tar.gz`. The layer unpacks to `cl-oci-<version>/`: the `.asd` files of `cl-oci`, `cl-oci-client`, `cl-repository-client`, `cl-repository-packager` and `cl-repository-ql-exporter`, their source, the `roswell/` launcher and a `qlfile` that lists the client's dependencies. The dependencies (about 50 packages) are not in the image. They are separate packages in `ghcr.io/egao1980/cl-systems`.

`client-dependencies.txt` records the ASDF dependency versions used at publication. If several releases are installed side by side, the launcher and the client prefer the recorded version when present. Otherwise they use the newest available release. This preference applies only within the client tree.

```sh
IMAGE=ghcr.io/egao1980/cl-repository/cl-repository-client
oras repo tags $IMAGE                                                  # every release, and latest
V=$(oras repo tags $IMAGE | grep -v '^latest$' | sort -V | tail -1)   # the newest release (0.27.73 when this was written)
```

**The client's source only.** `oras pull` of a release tag saves the layer as a file; unpack it anywhere. A pull of `latest` saves nothing, because the anchor has no layers.

```sh
oras pull $IMAGE:$V -o /tmp/cl-repo-pull
mkdir -p ~/cl-repo-src && tar -xzf /tmp/cl-repo-pull/cl-oci-$V.tar.gz -C ~/cl-repo-src
```

**The client with its dependencies.** `setup-client.sh`, the script that `install.sh` and the CI actions run, does the `oras` pulls: the client, then each package in its `qlfile` with their dependencies, with the native overlay for the Lisp that will load the client, where a package has one. The script asks that Lisp for its platform (its `*features*`): Roswell's default Lisp, or the one `CL_REPOSITORY_LISP` names (`ccl-bin`). `CL_REPOSITORY_PLATFORM=os/arch` sets the platform without asking. A package with no overlay for that platform comes without native libraries, and the script says so: they come from the system. It needs bash, `oras` and python3. It empties `CL_REPOSITORY_DEST` first, so give it a directory of its own.

```sh
curl -fsSL https://raw.githubusercontent.com/egao1980/cl-repository/main/.github/actions/setup-client/setup-client.sh -o setup-client.sh
CL_REPOSITORY_DEST=$HOME/cl-repo-client CL_REPOSITORY_CLIENT_VERSION=$V bash setup-client.sh
```

`~/cl-repo-client` then holds `cl-oci-$V/` and one `NAME-VERSION/` directory per dependency. The same script is in the client's source, under `.github/actions/setup-client/`. To upgrade, run it again with the new version.

**The prebuilt client (CI).** In CI the actions do not run those pulls. After each release, `publish-client-bin.yml` publishes the client tree for each platform, compiled, as one layer: `ghcr.io/egao1980/cl-repository/cl-repo-bin:<version>-<os>-<arch>` (immutable) and `:latest-<os>-<arch>`, for `linux/amd64`, `linux/arm64`, `darwin/arm64` and `windows/amd64`. The tree is what `setup-client.sh` extracts for that platform, plus `_fasl/<implementation identifier>/` with SBCL's fasls (Roswell's `sbcl-bin` on Linux and Windows, Homebrew's SBCL on macOS). `setup-client` and `setup-lisp` (input `prebuilt`, default `auto`) pull it by digest into `~/.cache/cl-repo-ci/client-bin/<digest>/` and set `CL_REPOSITORY_DEST` there. A self-hosted runner keeps that directory; a hosted runner restores it from `actions/cache`. The `ci` action maps a tree with `_fasl/` there, so SBCL loads the client without a compile; another Lisp or SBCL version compiles it once into its own `_fasl/` subdirectory. They pull the source tree instead when there is no tag for the client version and the Lisp's platform (a client before the first prebuilt release, `darwin/amd64` CCL under Rosetta), when `prebuilt: "false"` is given or `CL_REPO_CLIENT_PREBUILT=false` is set, or when `pull-deps` is `"false"`. `latest` and a pinned `CL_REPOSITORY_CLIENT_VERSION` resolve the same version on both paths. `CL_REPOSITORY_CLIENT_DIGEST` is set when the prebuilt client is used.

**The command.** The launcher in the client, `roswell/cl-repo`, runs the CLI on Roswell's default Lisp, the same way the `cl-repo` that `install.sh` writes does. The tar file does not mark it executable, so run it with `sh`:

```sh
export CL_REPOSITORY_DEST=$HOME/cl-repo-client
sh $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo --version
sh $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo sync
```

**From a Lisp.** Put the directory on the ASDF source registry and load `cl-repository-client`; its package is `cl-repo`. Keep these as separate top-level forms: the `cl-repo` package exists only once the client is loaded.

```lisp
(require "asdf")
(asdf:initialize-source-registry
 `(:source-registry (:tree ,(namestring (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST")))
                    :ignore-inherited-configuration))
(asdf:load-system "cl-repository-client")
(cl-repo:ensure-default-registry)           ; ghcr.io / egao1980/cl-systems
(cl-repo:cmd-install "alexandria")          ; into the store, as `cl-repo install alexandria`
(cl-repo:configure-asdf-source-registry)    ; ASDF now sees the store
(asdf:load-system "alexandria")
```

For a project, `(cl-repo:cmd-sync :directory #p"/path/to/project/")` does what `cl-repo sync` does there: it installs the dependencies, writes `cl-repo.lock` and puts the project and its dependencies on the source registry, so `(asdf:load-system "my-project")` follows. Packages go to the store (`$XDG_DATA_HOME/cl-repository/systems/`), the same as with `install.sh`.

**Install for a fresh image.** In the client, capture both values in one call. Pass the second value to the child as data, for example by printing it with `write` and reading it in the child.

```lisp
(multiple-value-bind (names registry)
    (cl-repo:ensure-systems '("alexandria") :for-image :fresh)
  (format *error-output* "Prepared ~S~%" names)
  (write registry :readably t))
```

In the fresh image, initialize ASDF with the received form before looking up any systems.

```lisp
(require :asdf)
(asdf:initialize-source-registry registry)
(asdf:load-system "alexandria")
```

The registry includes only the selected version directories in the current store and ignores inherited configuration. The child needs access to those paths. The client reuses suitable installs and checks their transitive OCI dependencies without loading them. Systems supplied by the Lisp remain available. Resolution fails if a required package can only come from outside the store. The default `:for-image :current` can use systems already visible to the caller.

## Other Lisps: CCL

Besides SBCL, cl-repo's CI tests CCL, ECL and ABCL ([ci.md](ci.md#other-implementations)). These steps use Clozure CL (CCL) from Roswell (`ros install ccl-bin`); for ECL or ABCL use their Roswell names (`ecl`, `abcl-bin`).

**JNA on ABCL.** CFFI on ABCL needs JNA. The `cl-repo` launcher and the ABCL images it starts add the jars on `CLASSPATH` to ABCL's class loader (Roswell runs `java -jar`, which ignores `CLASSPATH`). With no JNA there, they take `jna-5.14.0.jar` from `~/.cache/common-lisp/cl-repo/jna/` or `~/.m2`, else fetch it from Maven Central into that cache, checked against a pinned SHA-256 ([roswell/abcl-jna.lisp](../roswell/abcl-jna.lisp)).

**A project on CCL, the client on SBCL.** The simplest way. `cl-repo ros` syncs, then starts the Lisp you name with the project's source registry, and `-L ccl-bin` makes that Lisp CCL:

```sh
cl-repo ros -L ccl-bin -e '(asdf:load-system "my-project")' -q
```

**The client in CCL.** Set up the client with [oras](#the-client-with-oras), then load it in CCL with the forms from "From a Lisp". In a script, make an error exit: CCL's debugger waits for input, and a script without a terminal can wait there for hours. For example, `sync.lisp`:

```lisp
(require "asdf")
(setf *debugger-hook*
      (lambda (condition hook)
        (declare (ignore hook))
        (format *error-output* "~&ERROR: ~a~%" condition)
        (uiop:quit 1)))
(asdf:initialize-source-registry
 `(:source-registry (:tree ,(namestring (uiop:getenv-absolute-directory "CL_REPOSITORY_DEST")))
                    :ignore-inherited-configuration))
(asdf:load-system "cl-repository-client")
(cl-repo:cmd-sync :directory (uiop:getcwd))
(asdf:load-system "my-project")
(uiop:quit 0)
```

```sh
cd my-project
CL_REPOSITORY_DEST=$HOME/cl-repo-client ros -L ccl-bin +Q -l sync.lisp -q </dev/null
```

The CLI itself runs in CCL too: `ros -L ccl-bin +Q -- $CL_REPOSITORY_DEST/cl-oci-$V/roswell/cl-repo.ros sync`. The `roswell/cl-repo` launcher, and the `cl-repo` that `install.sh` writes, always use Roswell's default Lisp; `ros use ccl-bin` makes CCL the default for every `ros` command. From 0.27.76 `cl-repo.ros` exits 1 when an error reaches the debugger on CCL; before, CCL's break loop read EOF from a closed stdin and the command exited 0 ([#310](https://github.com/egao1980/cl-repository/issues/310)).

The first load compiles the client and its dependencies in CCL, which takes several minutes. The client warns that the async HTTP backend is unavailable when its native libraries do not load, and uses dexador instead.

**Apple Silicon, CCL 1.14.** CCL 1.14 (2026-10-28) is the first release with native darwin-arm64 and linux-arm64 builds. Roswell's `ccl-bin` installs them only from Roswell HEAD ([roswell#625](https://github.com/roswell/roswell/pull/625), after 26.10.119) until the next Roswell release; Roswell 26.10.119 and older install the x86_64 build, and their `ros` cannot start the arm64 one ("ccl-bin/1.14 does not exist"). `setup-client.sh` asks this CCL for its platform and pulls the darwin/arm64 overlays:

```sh
brew install --HEAD roswell          # or build Roswell from git
ros install ccl-bin/1.14             # also makes it the default Lisp (below)
ros -L ccl-bin/1.14 -e '(princ (lisp-implementation-version))' -q
# Version 1.14 (v1.14) darwinarm64
CL_REPOSITORY_DEST=$HOME/cl-repo-client-ccl CL_REPOSITORY_CLIENT_VERSION=$V CL_REPOSITORY_LISP=ccl-bin/1.14 bash setup-client.sh
# Native overlays for darwin/arm64 (from the Lisp (ros -L ccl-bin/1.14))
```

`ros install` also makes the Lisp it installs Roswell's default, so the `cl-repo` command and every plain `ros` now start CCL 1.14; `ros use sbcl-bin` makes SBCL the default again. Roswell keeps its default in `~/.roswell/config`, which every Roswell on the machine reads, CI runners under the same user included.

**The backend on CCL 1.14 arm64.** CCL 1.14 arm64 uses the async backend with http-backend-async ≥ 0.2.37. The arm64 OpenSSL (cl-stack-ssl) and libuv (event-backend-libuv) overlays load, `ensure-http-backend` returns the async backend, and `cl-repo install cl-stack-zstd` over HTTPS and `cl-repo test` of a project that uses it pass in CCL 1.14. Older http-backend-async does not compile there: CCL 1.14's arm64 compiler fails on a closure over 30 or more values ("vinsn immediate 260 (shift 0) out of range for operand class :SIMM9", [http-backend-async#101](https://github.com/egao1980/http-backend-async/issues/101); CCL fixed this after 1.14, and 0.2.37 no longer has such a closure). With an older http-backend-async the client warns from 0.27.76 that the async backend is unavailable and uses dexador ([#309](https://github.com/egao1980/cl-repository/issues/309)); in 0.27.75 the error ends every command that makes a request, so set `CL_REPO_HTTP_BACKEND=dexador` there.

**Apple Silicon, older CCL (Rosetta).** Roswell's `ccl-bin` before 1.14, and any `ccl-bin` from Roswell 26.10.119 or older, is an x86_64 build that runs under Rosetta, and it needs x86_64 native libraries. Before 0.27.75, `setup-client.sh` chose them by `uname -m` (arm64), so CCL could not load the client (`incompatible architecture`, [#301](https://github.com/egao1980/cl-repository/issues/301)). Fixed in 0.27.75: the script asks the Lisp, so name CCL and run it as is:

```sh
CL_REPOSITORY_DEST=$HOME/cl-repo-client-ccl CL_REPOSITORY_CLIENT_VERSION=$V CL_REPOSITORY_LISP=ccl-bin bash setup-client.sh
```

The OpenSSL and libuv packages have no darwin/amd64 overlay yet, so this CCL, and CCL on an Intel Mac, uses the system's OpenSSL and the dexador backend.

## Commands

```sh
cl-repo init my-lib --template library
cl-repo bundle [system]
cl-repo sync [system]
cl-repo test [system]
cl-repo run -- sbcl --script tool.lisp
cl-repo ros --system foo/tool -l tool.lisp -q
cl-repo grovel [system]
cl-repo publish
cl-repo add-overlay
cl-repo publish --overlay
cl-repo version --bump patch
cl-repo install alexandria
cl-repo info cffi:latest
cl-repo prune
cl-repo completion bash
```

`cl-repo --help` lists every command and option. The ones not shown above: `load <names…>` (install if needed, then load), `update` (all installed systems), `list` (`--remote` asks the registries), `search <query>`, `lock` (in a project: sync, then write `cl-repo.lock` from its dependency closure; elsewhere a lock of every installed system), `restore` (install every `cl-repo.lock` entry, current or not), `verify [name]` (check installed systems against their file manifests), `config init` and `config show` (`cl-repo.conf`). `--registry <url>` and `--namespace <ns>` choose another registry (default `https://ghcr.io` / `egao1980/cl-systems`). `cl-repo --help` also shows `--quiet`, `--dry-run` and the source-policy options of `load` (`--with`, `--deny`, `--source`, …). `load` exits non-zero when a system does not load. The source `ql` needs a Lisp that has Quicklisp loaded; the command line has none and says so.

An option the command does not take, an option without its value, or an extra argument stops the command before it does anything: exit code 2 and the closest valid option (before 0.49.0 it was ignored, [#618](https://github.com/egao1980/cl-repository/issues/618)). An option and its value are two arguments: in zsh an unquoted `$X` that holds `--lisp ccl-bin` is one. `info` also exits 2 when a name is not on the registry; the message tells the two apart.

`sync`, `test` and `grovel` take the system as a positional name or as `--system NAME`. In a directory with several `.asd` files, `cl-repo test cl-oci-client` syncs and tests that system only.

`install` takes a name, `name:version` or a full reference. `name:latest` (and `latest` in any case, or `:latest` from Lisp) follows the system-name anchor to the release it names, the same as a bare name. `info` prints the image index of a release. For a system-name anchor (`cl-repo info cffi-toolchain:latest`) it prints the anchor's system name, `alias-for` and version, then that release. `install` also installs the dependency closure of what it installed (its `:depends-on`, not its tests) and loads nothing; `--no-deps` installs the named packages only (before 0.33.0 that was the default, #413). `load` does the same installs, then loads the systems into the client's own process.

## Shell completion

Generate a script for your shell. For Bash or Zsh, save it and add the `source` line to `~/.bashrc` or `~/.zshrc` respectively. In Zsh, run `autoload -Uz compinit && compinit` before sourcing the file. Fish loads its file automatically. In PowerShell, add the dot-sourcing line to `$PROFILE`.

```bash
cl-repo completion bash > ~/.cl-repo.bash
source ~/.cl-repo.bash
```

```zsh
cl-repo completion zsh > ~/.cl-repo.zsh
source ~/.cl-repo.zsh
```

```fish
mkdir -p "$__fish_config_dir/completions"
cl-repo completion fish > "$__fish_config_dir/completions/cl-repo.fish"
```

```powershell
cl-repo completion powershell > "$HOME/cl-repo.ps1"
. "$HOME/cl-repo.ps1"
```

Each script includes a snapshot of installed systems for `install`, `info` and `load`. Generation reads local names only and skips names outside the safe character set of ASCII letters, digits and `._+-/`, or starting with `-`. After installing systems or upgrading the client, rerun the generation command and start a new shell.

In Lisp, `(cl-repo:completion-script :bash :systems nil)` returns a script without system names. Supply a list of strings to choose the candidates or omit `:systems` to use the local snapshot.

## New projects

```sh
cl-repo init my-lib                       # ./my-lib/
cl-repo init kv-protocol --template protocol
cl-repo init hello --template app --author "Ada" --description "Says hello"
cl-repo init                              # here; the directory names the project
```

`init` writes a project in the first-party shape, and `cl-repo test` passes in it as created:

- `<name>.asd`: `:version "0.1.0"`, `:author`, `:license`, `:description`, `:depends-on`, and `<name>/tests` on Rove with the `test-op` link. No `:sources` (`:oci` is the default) and no `:cl-repo` properties until the project needs an overlay (`cl-repo add-overlay`).
- `src/`, `tests/` (Rove), `README.md`, `LICENSE` (MIT), `.gitignore` (`cl-repo.lock`, `.cl-repository/`, fasls), `.gitattributes` (LF for `.lisp` / `.asd` / `.ros`).
- `.github/workflows/test.yml` (`test-system.yml`: Linux, macOS, Windows) and `publish-checkout.yml` (`publish-source.yml`, run by hand).

Templates:

| `--template` | What it writes |
|--------------|----------------|
| `library` (default) | a package with one function and its test |
| `protocol` | generic functions, a base condition with a `use-value` restart, an in-memory reference backend; `kv-protocol` names its conditions `kv-error`, `kv-not-found` |
| `app` | a command line on `cli-protocol` + `cli-backend-clingon`, `:entry-point "<name>:main"` |

Options: `--dir <path>` (write there instead of `./<name>/`), `--author` (default: `git config user.name`), `--description`, `--license` (default `MIT`; the `LICENSE` file is written for MIT only).

The name is an ASDF system name: lower-case letters, digits and `. _ + -`. In an existing directory (a fresh clone) `README.md` and `LICENSE` stay as they are and `.gitignore` / `.gitattributes` get the missing lines. Any other file the template writes must be absent: otherwise `init` lists the files and writes nothing (condition `project-file-exists`, an `init-error`).

## Projects

A stock `.asd` is enough. `qlfile` / `qlfile.lock` in the same directory are installed too, each entry with its dependencies; a directory with only a `qlfile` is a project as well. A missing `:depends-on` or qlfile name is published, then installed, so projects that are not in your registry yet need no Quicklisp dist first.

cl-repo reads `.asd` files as data. A `#.` form is read past and never evaluated, so a `.asd` that builds a package or a value with `#.` still gives its `:version` and `:depends-on`.

The registry defaults to `https://ghcr.io` / `egao1980/cl-systems`. Source-registry configuration files (`~/.config/common-lisp/source-registry.conf.d`) are not read. The `:tree` / `:directory` entries of a `CL_SOURCE_REGISTRY` you pass are kept, after the project, for sync, test and run alike.

Every image cl-repo starts (the client, the test image, the Lisp of `cl-repo run`) compiles into one fasl root, `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`. On SBCL each compile there holds an exclusive lock on its fasl (`<fasl>.lock` beside it) and each load a shared one, so parallel runs do not delete each other's fasls mid-load. `<impl>` is UIOP's implementation identifier. On ECL a short hash of the build's library directory follows it (`ecl-26.5.5-unknown-macosx-arm64-3fb08e56`): an ECL fasl is linked against one libecl, so two ECL builds of one version (Homebrew, Roswell) must not share fasls (#408).

## Sync and the store

Dependency resolution starts from the newest acceptable version of each package and fetches older versions only around a conflict. A sync resolves a package its lock does not hold to the newest published version, not the newest installed one: an older copy is upgraded, installed or in the client's own tree (`~/.cl-repository-client`). The newest version goes into the install tree, which the project searches first, and into the lock. A package the lock holds keeps its version, and when no registry can be asked the installed versions stay. A `(:version name min)` that only older published versions miss fails with `cl-repo: agent-tools 0.4.1 or later is required; the registry has 0.4.0 (published versions: 0.3.2, 0.4.0)` (condition `unsatisfied-dependencies`), and nothing of the older version is installed.

A bare name means the package's own release. When a newer tag of a repository holds another package's image (an alias mount: `blackboard-protocol:0.3.0` holds `capability-protocol` 0.3.0, which also ships `blackboard-protocol.asd`), tags above the package's own newest release that hold other images are left out. The package's own anchor gives that release, else the newest tag whose image is the package's. When the anchor names another package (`cl-oci-client:latest` names `cl-oci`), the newer tags stay in.

`cl-repo install` and `sync` add a directory per version under `~/.local/share/cl-repository/systems/NAME/VERSION/` (`$XDG_DATA_HOME/cl-repository/systems/` when `XDG_DATA_HOME` is set). Each install directory records the index digest it came from. A sync compares each installed tree of the closure with the image it should hold: the digest the old `cl-repo.lock` pins at that version, else the one the registry serves for the tag. A tree that records another digest, or none, is pulled again. The new tree is unpacked under `staging/` beside `systems/`, outside the ASDF tree, and two renames swap it in; the old tree moves to `replaced/NAME/VERSION-STAMP/`. A Lisp that loaded the old tree keeps its open files and libraries. A sync runs this check before the dependency walk, so a system the old image carried counts as missing, and again after it.

A sync does not walk the store. The systems in it are read from the list of `.asd` files each installed version carries (`.cl-source-registry.cache`, else its file manifest); only a version directory that has neither, or was changed by hand after its install, is scanned. The project's Lisp starts from the same list, kept under `~/.cache/common-lisp/cl-repo/registry/`. An `.asd` file you add by hand in a *subfolder* of an installed version, or of the client's own tree, is not in a list: set `CL_REPO_FULL_RESCAN=1` for one full scan of everything ([#638](https://github.com/egao1980/cl-repository/issues/638)).

## The lock file

`cl-repo sync` (and so `test` and `run`) records the project's dependency closure in `cl-repo.lock`: each package with its version, index digest and registry, the versions the project registry then loads. While the lock is current (the project's top-level `.asd` files, `qlfile`, `qlfile.lock` and `cl-repo.conf` have the content they had when it was written, and it locks everything the dependency walk reaches), sync installs from it: no resolution and no tag listing, and only a version missing locally is pulled, after a digest check. Otherwise sync resolves and rewrites the lock. `--locked` fails instead of resolving when the lock is not current. `--no-lock` resolves and neither reads nor writes the lock. `cl-repo restore` installs every lock entry again.

The tested system's own natives (#506): when a top-level `<system>.asd` mentions `:native-library`, `grovel-file`, `cffi-grovel` or an overlay layer of role `"native-library"`, sync, test, run and bundle (default on, off with `--no-own-overlay`) install exactly the published `<system>:<.asd :version>` for the target platform, from the registries source policy allows, and copy its `native/` and `grovel-cache/` files into the checkout. That install never enters `cl-repo.lock`. An existing checkout file is never overwritten; what was written is listed in `.cl-repo-own-overlay.sexp`, `(:from "<install dir>" :files (...))`. What the checkout builds itself wins (#595): with files in `lib/<os>-<arch>/` no `native/` file is copied, and with a `grovel.lisp` that differs from the published one no `grovel-cache/grovel.cffi.lisp`; a copy written earlier is removed while it is still the published file. No such published version: warning `own-overlay-unavailable`, and the run goes on. An unreachable registry is reported and skipped. `cl-repo grovel` never copies them.

File write dates do not count (a fresh checkout gives every file a new one): the lock records the sha256 of each of those files (CRLF read as LF) in a second form, `(:inputs (("name" "sha256:…") …))`, after the entries; older clients read the first form only, so they still read such a lock. A lock with no such record (an older client wrote it) is current when the other checks pass, and a sync that installs from it adds the record, entries unchanged; `--locked` leaves the file as it is.

An entry with neither registry nor digest (a local-only install) that is not installed makes the lock not current, so `--locked` fails on it. An entry whose version is no tag (a package without a `:version` installs as `latest`) is pulled by its digest.

A lock that mixes package lines is not current either: an old multi-system image (`sql-backend-postgres:0.1.0` carries `sql-protocol.asd` 0.1.0) next to a newer own package of what it carries (`sql-protocol` 0.2.0). A sync first pulls such a carrier again when its tree is stale, then resolves it again, to the newest published version, and fails (condition `mixed-package-lines`) if the set still mixes. Two installs of the same files mix no lines: when every file of a system's own install is in the other install, byte for byte, the other install is a bundle of it (imports sharing one checkout, `clack-handler-woo` carried by `woo`).

`latest` is a tag that moves: when it names another digest than the lock records, the locked digest is pulled while the registry serves it, and when it does not, the lock is not current and a sync resolves (`--locked` fails). A release tag that names another digest still fails (`lockfile-digest-mismatch`).

### Packages from the client's own tree

The client keeps its own dependencies (alexandria, babel, http-protocol, …) in `~/.cl-repository-client` (`CL_REPOSITORY_DEST`), and the project registry searches that tree after the install tree. A package the project loads from there is locked too, at the client's version, with `:client-tree t` and the digest its tag names; it is not copied into the install tree ([#172](https://github.com/egao1980/cl-repository/issues/172)). Each sync checks these entries against the client that runs:

- the client has the locked version: it is used as it is;
- the client has no copy of the package: the entry is installed like any other;
- the client has another version (it was upgraded, or the lock comes from a machine with another client): the sync fails with `cl-repo.lock locks alexandria 1.0.1, but the client's own tree has alexandria 1.0.2, …` (condition `client-tree-version-mismatch`), so the project never runs another version than the lock says. `--client-tree install` installs the locked version into the install tree, which the project searches first; `--client-tree accept` uses the client's copy and writes it into the lock, with `--locked` too. `CL_REPO_CLIENT_TREE=install|accept` does the same. In Lisp these are the restarts `install-locked-version` and `use-client-version`; `*client-tree-accept-writes-lock*` NIL makes `use-client-version` leave the lock as it is. A resolving sync checks the old lock the same way.

The default is `error`. In CI the `ci` action and the canned workflows default to `accept`, and there the lock is not written: the job uses the runner's client and leaves the committed `cl-repo.lock` alone ([#375](https://github.com/egao1980/cl-repository/issues/375), [CI](ci.md#client-tree-lock-entries)). A resolving sync (the lock is not current) still writes a new lock in the checkout, as any resolving sync does.

A client release below a `:version` floor of the project or of one of its dependencies is never used: `accept` then installs the version `cl-repo.lock` has. When that one is too old as well, the sync resolves again. If neither works, the error names the floor ([#620](https://github.com/egao1980/cl-repository/issues/620)).

When the locked version of a package is below such a floor and the client's release meets it, the lock is old. The sync then stops before it installs anything, with `--client-tree install` too, and names every such package with its locked, client and needed version (condition `locked-releases-below-floor`). To refresh the lock, run the same command with `--client-tree accept` (it takes the client's versions and updates `cl-repo.lock`), or delete `cl-repo.lock` and run `cl-repo sync` (it resolves every package again). A sync that resolves anyway goes past the old versions ([#624](https://github.com/egao1980/cl-repository/issues/624)).

A lock an older client wrote has no such entries. It stays current, and a sync without `--locked` adds them.

When the project loads a package from the client's tree whose dependency it loads from the install tree while the client loads its own copy of that dependency (a newer one, or the one the lock pins), the package is installed into the install tree too, at the client's version. The project image and the client share one fasl root, and the project would otherwise recompile the client's copy against another dependency than the client's ([#182](https://github.com/egao1980/cl-repository/issues/182)).

When the project loads the running client itself (cl-stack's `pins-test` depends on `cl-oci-client`), each other package it would load from the install tree at a locked version the client's tree does not hold counts as a mismatch too: an old lock with `encoding-protocol` 0.12.0 beside a client built on 0.19.0 fails the same way, before the image starts. `accept` takes the client's release for this run and writes it into the lock as a client-tree entry ([#564](https://github.com/egao1980/cl-repository/issues/564)).

## cl-repo test

To set the heap for a fresh SBCL test image, add `:properties (:cl-repo (:test (:dynamic-space-size "12GB")))` to the selected system’s `defsystem` in its `.asd` file. Use a positive integer immediately followed by `MB` or `GB` in any case (1 GB = 1024 MB). This setting overrides the inherited size and `CL_REPO_DYNAMIC_SPACE_MB`, including when Roswell selects another SBCL. It leaves the client, in-process tests and other Lisps unchanged.

`cl-repo test` runs the suite in a fresh image of the same SBCL that only gets the source registry, so none of the client's own systems (dexador, cl+ssl, its OpenSSL) are loaded there. `CL_REPO_TEST_IN_PROCESS=1` runs it in the client's image instead. There, the compiles of the project's dependencies print no compiler notes, style-warnings or `; compiling file` lines; their real warnings still print, and the project's own files print everything. `CL_REPO_VERBOSE=1` prints the dependencies' notes too.

`CL_REPOSITORY_LISP` (or `cl-repo test --lisp <name>`) names the Roswell Lisp the suite runs on, as in CI: `CL_REPOSITORY_LISP=ecl/26.5.5 cl-repo test`. When it is not the Lisp the client runs on, the test image starts as `ros -L <name> +Q`; the sync still runs in the client. The command prints the Lisp before the suite (`; cl-repo: testing <system> in a fresh image (ros -L ecl/26.5.5)`) and the image names itself (`; cl-repo: test image: ECL 26.5.5`). A suite that must run in the client's image (`CL_REPO_TEST_IN_PROCESS=1`) cannot switch Lisp and fails with "cannot test on <name>" (condition `test-lisp-unavailable`, restart `continue` runs it here). Coverage on a Lisp other than SBCL fails with `coverage-unsupported`.

(:feature …) dependencies follow the Lisp too (#469). `cl-repo sync --lisp <name>`, `cl-repo test --lisp <name>`, `cl-repo install <ref> --lisp <name>`, `CL_REPOSITORY_LISP`, and `cl-repo run -- ros -L <name> …` resolve a `(:feature EXPR DEP)` entry when EXPR holds on that Lisp or on the Lisp the client runs on. The client asks that Lisp for its `*features*` and the systems it ships once (`ros -L <name> +Q`) and keeps the answer for a versioned name under `$XDG_CACHE_HOME/cl-repository/lisp-features/`. A Lisp that cannot be asked signals `lisp-features-unavailable` (restart `use-running-lisp`). `cl-repo.lock` then holds the union: a record `(:lisps (("sbcl" :features … :systems ()) ("ecl" :features … :systems ("sockets" …))))` after the inputs, and `:lisps ("ecl")` on each entry that only some of those Lisps need. A sync from the lock installs only the entries of its own Lisps; a resolving sync keeps the Lisps the lock already names. A lock with no record was resolved for the Lisp the client ran on: `--lisp` with another Lisp finds it not current ("it was resolved for sbcl, not ecl"), and a sync without `--locked` rewrites it. A system the target Lisp ships (`miser-ffi` on Miser, `sockets` on ECL) counts as present for it, like the `sb-*` contribs on SBCL: it is not looked up in a registry and not locked. A sync for the client's own Lisp alone writes the lock as before.

The dependency walk reads literal `:depends-on` lists with `#+` and `#-` for each target separately. For example, `:depends-on (#+ecl "foo" #-ecl "bar")` records `foo` for ECL and `bar` for SBCL when both are targets. When you select another Lisp family, the client installs the project dependencies under `$XDG_DATA_HOME/cl-repository/targets/<os>-<arch>-<lisp>/systems/` and points the child image there. This keeps native and Lisp-specific overlays separate. The first sync for each target can download packages again. The client's own store remains at `cl-repository/systems/`.

The test image passes only when it exits 0 and has written a completion marker after `asdf:test-system` returned. An image that exits 0 partway through the suite fails with "the test image exited before the test-op finished" (condition `test-image-exited-early`). The `cl-repo` command checks the same when the suite runs in its own process (`CL_REPO_TEST_IN_PROCESS=1`, CCL, ECL, ABCL): for a `test` command line it makes an empty marker file, names it in `CL_REPO_TEST_MARKER` and runs the client as a child. The outermost `cl-repo test` writes `started` there and `done` once the suite has returned, and an exit 0 that left `started` fails. The `ci` action checks the same for its test phase.

A system with no test-op exits 0. A test-op that ran no tests fails (#512): when the test framework signals its no-tests warning while the test-op runs, `cl-repo test` and the `ci` action fail with "the test-op ran no tests" (condition `no-tests-ran`, restart `continue`) although the test-op returned. The warning is `rove:no-tests-found`, exported from Rove 0.15.1; with an older Rove nothing is detected. `*no-tests-conditions*` lists the conditions. A warning that names a system outside the project (a fixture a suite writes to a temporary directory or defines without a file) does not count (#603).

### Coverage

```sh
cl-repo test --coverage
cl-repo test --coverage-min 80 --coverage-html coverage/html --coverage-lcov coverage/lcov.info
```

`--coverage` compiles the project's own code with sb-cover and prints its coverage per file and in total: expressions (sb-cover's measure, as in its HTML report), branches, and lines (from the LCOV file):

```
; cl-repo: coverage
  file                           expressions          branches             lines
  src/codec.lisp                   82.0% (415/506)      78.1% (50/64)        81.1% (167/206)
  src/cjk/big5-table.lisp           0.0% (0/2)             - (0/0)           0.0% (0/1070)
  src/percent.lisp                 94.4% (337/357)      93.5% (43/46)        92.2% (94/102)
  total                            79.0% (2666/3374)    73.0% (273/374)      16.8% (1184/7032)
```

The project's own code is every system in the checkout that the system under test or its test systems load. The test systems are not counted: the targets of the system's `test-op` (`:in-order-to ((test-op (test-op "foo/tests"))))`) and names such as `foo/tests` or `foo-test`. Dependencies outside the checkout are not instrumented. The coverage image compiles into its own fasl root, `$XDG_CACHE_HOME/common-lisp/cl-repo-coverage/<impl>/`, and compiles the checkout again on every run, so the shared fasl root never holds an instrumented fasl.

Expressions are the number to read. A line count is rough in Lisp: one form spans many lines, so a 1070-line table literal sb-cover did not mark weighs 1070 lines and 2 expressions. sb-cover does not mark some top-level forms that only run at load time (a `defpackage`, a table literal).

`--coverage-min N` fails the command when the total expression coverage is under N percent (condition `coverage-below-minimum`, restart `continue`). `--coverage-html DIR` writes sb-cover's HTML report (`DIR/cover-index.html`), `--coverage-lcov FILE` the LCOV tracefile, for Codecov, Coveralls or `genhtml`. Each of them turns coverage on. The reports are written when the suite fails too.

Coverage needs SBCL 2.6.0 or newer (`sb-cover:lcov-report`) and the fresh test image. On another Lisp, an older SBCL or with `CL_REPO_TEST_IN_PROCESS=1` the command fails at once with "test --coverage is not supported here: …" (condition `coverage-unsupported`). In CI, set `coverage: "true"` or `coverage-min` on `test-system.yml` ([ci.md](ci.md#coverage)).

## Build for another platform

```sh
cl-repo sync my-app --target emscripten/wasm32 --export build/systems
```

`--target <os/arch>` resolves the project for another platform ([#657](https://github.com/egao1980/cl-repository/issues/657)): `(:feature …)` dependencies, `#+` and `#-` follow the target's `*features*`, and its overlays are chosen. Only the target counts; `--lisp` then names the Lisp that runs there:

| `--target` | Lisp |
| --- | --- |
| `emscripten/wasm32` | `miser` |
| `android/arm64`, `ios/arm64` | `ecl` |
| `linux/amd64`, `linux/arm64`, `darwin/amd64`, `darwin/arm64`, `windows/amd64` | `sbcl` |

Another platform, or a Lisp cl-repo does not know there, signals `unknown-target`. Nothing of the client or of this machine's Lisp counts as present. The packages go to a store of their own, `cl-repository/targets/<os>-<arch>-<lisp>/systems/`. `cl-repo.lock` gets the target in its `:lisps` record (`"miser-emscripten-wasm32"`) and keeps its entries for other Lisps, so one lock serves both.

A package that the build loads and whose natives are not there for the target is refused (condition `target-natives-missing`, exit code 1, restart `continue`: go on with the Lisp sources):

- it has overlays, and none for the target;
- a loaded system of it has a `:native-library` or grovel component that the target's features do not leave out, and nothing prebuilt for the target.

Leave such a dependency out with `(:feature (:not :emscripten) "…")`, or publish an overlay for the target. Test systems are not checked.

`--export <dir>` copies the sources the build loads to `<dir>/<package>/`: no tests, no systems the Lisp ships, not the project itself. It works without `--target` too. `<dir>/closure.sexp` lists the packages with version, digest and systems, and names no path of this machine. Put `<dir>` in a `(:tree …)` of the source registry. The next export replaces the directory, or leaves it as it is when the packages are the same. A directory with anything else in it is refused (`export-directory-in-use`).

Dependencies inferred from a package-inferred system's files are still read with the features of the Lisp cl-repo runs on.

## Bundle an executable

```sh
cl-repo bundle                    # dist/<name>/<name>
cl-repo bundle my-app --output out/ --compression
cl-repo bundle --gui --log-file my-app.log   # Windows: a program without a console window
```

`bundle` syncs (from `cl-repo.lock` when it is current), loads the system in a fresh SBCL image and saves it as an executable that calls the system's entry point. The `.asd` names it with ASDF's own slots:

```lisp
(defsystem "hello"
  :depends-on ("cli-protocol" "cli-backend-clingon")
  :build-pathname "bin/hello"      ; the file name names the executable (default: the system name)
  :entry-point "hello:main"
  ;; optional, overrides the above
  :properties (:cl-repo (:bundle (:name "hello" :compression t))))
```

The program exits when the entry point returns: 0 for a true result, 1 for NIL. An unhandled error prints a backtrace and exits 1. The command line is `(uiop:command-line-arguments)`; the SBCL runtime does not read options from it. `cl-repo init --template app` writes such a project.

Native libraries the image opened from the install tree or the checkout (asdf-native components, CFFI) are copied into the bundle: `dist/<name>/lib/` on Linux and macOS, next to the executable on Windows. When the program starts it opens them from there, in the order SBCL reopens them in a saved image (the build's order: on macOS, Security.framework brings the system LibreSSL, and the bundled OpenSSL must come first); libraries of the OS (`/usr/lib`, `/System`, `C:\Windows`) and ones opened by bare name stay where the target machine has them. CFFI's records of the copied libraries then name the bundled files, so a library that loads itself again (`cl+ssl:reload`) opens the bundled copy.

What the copied libraries link from outside the OS goes into `lib/` too. On macOS the links are rewritten to `@loader_path/<file>` (`install_name_tool`, then an ad hoc `codesign`). On Linux such a library is opened before the ones that need it, by its path in the bundle. Libraries the SBCL runtime itself links from outside the OS (Homebrew SBCL links Homebrew's `libzstd`) are copied as well, and the executable is saved from a copy of the runtime that finds them in `lib/` (macOS: `@executable_path/lib/`; Linux: `$ORIGIN/lib` through `patchelf`, a warning when it is not installed). Copy the whole `dist/<name>/` directory to run it elsewhere; without native libraries the executable alone is the program.

`bundle` also copies the licence and notice files of the packages those libraries come from to `dist/<name>/licenses/<package>/`: `LICENSE*`, `COPYING*`, `COPYRIGHT*`, `NOTICE*` and `THIRD-PARTY*` in the package's root directory, and everything under its `LICENSES/`. The package is the system whose directory holds the library, or its Homebrew keg. A copied library whose package has no such file is named in a warning. To carry the notices of a prebuilt library, put them in these places in the package that ships it.

`--compression` (or `:compression t`) compresses the core when the SBCL was built with `:sb-core-compression`; otherwise a warning, and the executable is not compressed. Bundling needs SBCL (condition `bundle-unsupported` elsewhere). No `:entry-point` signals `bundle-no-entry-point`, a failed build `bundle-build-failed` (all `bundle-error`).

On Windows the import tables of the copied DLLs are followed: a DLL they need that lies beside them is copied as well, one that is neither there nor part of Windows is named in a warning. DLLs the library loads later (`LoadLibrary`, delay-loaded imports) are not seen.

**Helper programs and data files.** What lies beside a copied library in its package's `native/` or `lib/<os>-<arch>/` directory is copied to the same directory as the library: programs (executables and scripts, which stay executable; on Linux and macOS their links are rewritten like a library's) and data files. Sources, headers, static and import libraries and debug files are left out and named in a line of the output; licence files go to `licenses/`. At run time that directory is `(first cffi:*foreign-library-directories*)`.

**Windows programs without a console.** `--gui` (or `:gui t`) builds the executable for the Windows GUI subsystem: starting it opens no console window. On other systems the option is only recorded in `bundle.sexp`. Such a program has no standard output unless it is started with one; writing to the standard streams is safe and goes nowhere. `--log-file FILE` (or `:log-file "FILE"`) appends what it writes to standard output and error, warnings and the backtrace of an unhandled error included, to that file when Windows gives it no output. A relative name is in `%LOCALAPPDATA%\<name>\`. A redirected stream (`my-app.exe > out.txt`) stays redirected. A file that cannot be opened is ignored.

```lisp
:properties (:cl-repo (:bundle (:gui t :log-file "hello.log")))
```

### What is in the directory

The last line `bundle` prints on standard output is the bundle's directory, for scripts. Tools that make installers or app packages from it can rely on this layout:

| Path | |
|---|---|
| `<name>` or `<name>.exe` | the program |
| `lib/` (Linux, macOS), beside the program (Windows) | libraries, helper programs, data files |
| `licenses/<package>/` | licence and notice files |
| `bundle.sexp` | the manifest |

The manifest is one property list. Files are strings relative to the directory, with `/`:

```lisp
(:BUNDLE-FORMAT 1
 :NAME "hello" :SYSTEM "hello" :VERSION "1.0.0"
 :EXECUTABLE "hello.exe"
 :APPLICATION-TYPE :GUI            ; or :CONSOLE
 :OS "windows" :ARCH "amd64"
 :LISP (:TYPE "SBCL" :VERSION "2.6.11")
 :LIBRARIES ("cl-stack-webview.dll")
 :HELPERS ("cl-stack-webview-helper.exe")
 :DATA NIL
 :LICENSES ("licenses/cl-stack-webview/LICENSE"))
```

New keys may be added. If the meaning of one changes, `:bundle-format` goes up.

Not covered: icons, `.app` bundles, AppImage, archives and installers (other tools make them from this directory), CCL and ECL.

### A Miser world for the browser

```sh
cl-repo bundle --target emscripten/wasm32 --miser ../miser --work /tmp/my-app-build
```

With `--target emscripten/wasm32`, `bundle` saves a [Miser](https://github.com/egao1980/miser) world instead of an executable ([#657](https://github.com/egao1980/cl-repository/issues/657)). It exports the build's sources for the target (see [Build for another platform](#build-for-another-platform), with the same refusals), loads them on the WebAssembly VM under Node.js, because read-time features are the target's, and saves the stripped world. Needs Node.js and, in `--miser`, a checkout after `make release` and `make wasm wasm-worker`, with Miser's `asdf.lisp` in `build/libraries/miser-asdf/` or named by `--asdf <file>`.

```lisp
:properties (:cl-repo (:bundle (:name "app"
                                :keep-functions ("my-app:start" "my-app:entry")
                                :strip-level 3
                                :after-load "web/after-load.lisp")))
```

- `:entry-point` (ASDF's too) is the world's toplevel. `:keep-functions` are what JavaScript calls by name. One of the two is needed (`bundle-no-entry-point`).
- `:strip-level` or `--strip-level`, 0 to 4, default 3: what Miser's `save-the-world` leaves out.
- `:after-load`: a file of the project that the VM loads after the system and before it saves the world. `cl-user::*bundle-directory*` is the directory that becomes the bundle: files written there are part of it, such as the JavaScript of the loaded systems.
- `--work <dir>` keeps the sources and compiled files for the next time. Without it a temporary directory is used and everything is compiled again. A world remembers the names of some of these directories, so choose one that does not name you. `log.txt` there has the VM's output; when the VM fails its last lines are printed (`bundle-build-failed`). On Windows it must be on a drive, not a network share (`bundle-unsupported`); the project, `--miser` and `--output` can be on other drives.

The directory has `<name>.mir`, `miser-worker.js`, `miser-worker.wasm`, the files of `:after-load` and `bundle.sexp`. The manifest has `:EXECUTABLE NIL`, `:OS "emscripten"`, `:ARCH "wasm32"` and, in place of `:LIBRARIES`, `:HELPERS` and `:LICENSES`, the keys `:WORLD`, `:ENTRY-POINT`, `:KEEP-FUNCTIONS`, `:VM` (files), `:DATA` (the other files) and `:PACKAGES` (name and version of each). The page, the worker script and the service worker are the application's. An output directory that has files and no `bundle.sexp` is refused (`export-directory-in-use`).

## Run a Lisp

`cl-repo run -- <command…>` syncs, then runs the command. A Lisp (ros, sbcl, ccl, ecl, abcl) starts with the source registry already set; `CL_SOURCE_REGISTRY` is not exported. `cl-repo ros …` is short for `cl-repo run -- ros …`, and the same goes for the other Lisps. Leading `--system NAME` / `--overlay NAME` are cl-repo's; everything after goes to the Lisp unchanged, `--help` and `ros run` included. `cl-repo ros` starts Roswell with `+Q`, without Quicklisp: a system the project registry lacks fails to load instead of coming from Roswell's Quicklisp dist. A `-Q` among the arguments turns Quicklisp on again.

**Errors exit non-zero.** When stdin is not a terminal (CI, a pipe, `</dev/null`), the Lisp that `cl-repo run` / `cl-repo ros` starts has its debugger off: an unhandled error prints, with a backtrace on SBCL, and exits 1 (#413). Before, the debugger read EOF and the Lisp exited 0, so a failed CI step passed. At a terminal the debugger stays. `CL_REPO_DEBUGGER=1` keeps it anywhere, `CL_REPO_DEBUGGER=0` turns it off anywhere.

**Windows exit codes.** `cl-repo run` exits with its command's code. `cl-repo.cmd` passes on all 32 bits, so a crash (`-1073740791`, 0xC0000409) differs from a failed test (#614). Git Bash reads only 8 bits of any exit code: there `cl-repo run` prints a larger code on the error output and exits non-zero. A `cl-repo.cmd` installed before 0.52.0 needs `install.sh` once more.

**A child Lisp gets the image's setup.** `cl-repo test` (the test image, or the client's own process with `CL_REPO_TEST_IN_PROCESS=1`) and `cl-repo run` set `CL_REPO_IMAGE_SETUP` to a Lisp file of the image's setup forms: ASDF, the fasl root and its lock, quiet-deps, the source registry, the own copies (#527). The `cl-repo run` file holds the run image's whole startup form, its debugger switch included (#413). A Lisp the suite or the command starts loads it and sees the same systems and fasls; it needs no client package, and loading it twice does no harm:

```lisp
(require :asdf)
(load (uiop:getenv "CL_REPO_IMAGE_SETUP"))
```

The file sits in `$XDG_CACHE_HOME/common-lisp/cl-repo/image-setup/<sha256>.lisp`, one form per line (`cl-repository-client/project:image-setup-file`).


## Versions

`cl-repo version` prints the project system's `:version`. `cl-repo version 1.4.0` sets it, and `cl-repo version --bump major|minor|patch|revision` bumps it. `revision` is a fourth part on an upstream release: `3.5.9` becomes `3.5.9.1`. Only the version string in the `.asd` changes; nothing in the file is evaluated. When the `:version` is not a literal string, is there twice or depends on `#+`/`#-`, the command refuses and leaves the file alone. `--system foo/bar` picks another `defsystem` in the file. A publish workflow sets the version with `cl-repo version "$V"`; no `sed` or sync script.

`cl-repo --version` (or `-V`) prints the client itself: the release its directory was installed from and the directory, `cl-repo 0.27.73 (/home/me/.cl-repository-client.releases/20261204T143713Z.PTmAet/cl-oci-0.27.73/)`. A client run from a checkout prints `unknown version`.

## Publishing

Run `cl-repo lint` in the project directory to check launchers offline.
For each extensionless executable in the source package, it looks in the
same directory for a matching `.cmd`, `.bat`, `.ps1`, `.exe` or `.ros`
file, ignoring case. For example, `bin/tool.cmd` covers `bin/tool`.

`cl-repo publish` runs the same check before pushing source. Both commands
warn by default. Use `cl-repo lint --strict` or `cl-repo publish --strict`
to exit with an error if any launcher is missing a Windows counterpart.
The check leaves the package contents unchanged.

The check skips Windows, overlay-only publishes, `imports/` trees and
third-party sources. It recognizes an import's `PKG_QLFILE` path, a Git
remote named `upstream` or a true `repository.fork` in the local GitHub
Actions event. An archive or a clone with only `origin` may lack this
evidence. For those third-party sources, pass `--third-party` to either
command to skip the check.

Platform overlays are additive. You can publish a pure-Lisp package first, then add platform-specific overlays later (e.g., from CI jobs on different OS/arch runners).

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

The push uses the credentials of [Private packages](#private-packages): `CL_REPO_REGISTRY_TOKEN` (a token with `write:packages` for ghcr.io), `GITHUB_TOKEN` + `GITHUB_ACTOR`, or `docker login`. With none, `cl-repo` warns and pushes anonymously, which a local registry accepts and ghcr.io refuses with 401.

2. **Build native libraries** on each target platform (in CI or locally).

3. **Record the overlay in the `.asd`**, then publish it. `add-overlay` only edits the file, and only that one overlay: the other overlays, `#.` forms, comments, `#+` conditionals and layout stay as written. A bare call is this machine's os and arch. Passing any of `--os`, `--arch`, `--lisp` keeps only those parts (a bare flag means this machine). Put the built files in `lib/<key>/` and grovel output in `grovel/<key>/`.

```sh
cl-repo add-overlay --os linux --arch amd64
cl-repo add-overlay --lisp ecl
cl-repo publish
cl-repo publish --overlay
```

`publish` pushes the source manifest and every overlay whose files exist. `publish --overlay` skips source and pushes the most specific match for this machine. `publish --overlay cuda` pushes that named overlay. `sync` installs every matching unnamed overlay, generic first. A name such as `cuda` stays out until `cl-repo sync --overlay cuda`.

A package that provides several systems is pushed to its primary repository, then mounted into the repository of each other non-slash name it provides, under the same tag, and each name gets its `latest` anchor ([spec.md](spec.md#cross-repo-blob-mounting-for-multi-system-packages)). Before it mounts into a provided name, the packager reads what that tag holds now. A tag that holds another package's image is skipped with a warning, and that name keeps its `latest` anchor. `CL_REPO_FORCE_ALIASES=1` (or `cl-repository-packager/publisher:*force-aliases*`) mounts anyway, except over the provided name's own release, which is never overwritten.

A package's dependencies are those of its primary system. When a secondary system in the same `.asd` needs more (`foo/acp`), list it so an install brings its dependencies too:

```lisp
(defsystem "foo"
  :properties (:cl-repo (:install (:with ("foo/acp"))))   ; or (:with :all): every non-test secondary
  ...)
```

`cl-repo publish foo/acp` publishes package `foo`, with the dependencies of `foo` and `foo/acp`.

## Removing old versions

`cl-repo install` and `sync` never remove a version from the store. `cl-repo prune` lists the versions nothing uses any more and how much space they take; `cl-repo prune --delete` removes them. Published copies the own overlay installed under `own-overlay/systems/` are pruned too: each system keeps its newest.

`prune` also lists compiled files whose source directories have disappeared. It reports cl-repo and plain ASDF caches separately, with sizes. `--delete` removes these files and any directories they leave empty. Missing top-level directories and unavailable volumes under `/Volumes`, `/mnt` or `/media` are skipped. `--dry-run` always prevents deletion.

On ABCL each image loads private copies of its fasls and deletes them when it exits; the copies of an image that was killed, and on Windows a copy still open at exit, go when the next ABCL image loads a system. `prune` also lists the copies that clients up to 0.51.0 left in the temporary directory.

```sh
cl-repo prune                         # list only
cl-repo prune --lock ../other-project # also keep what that project's lock names
cl-repo prune --delete
```

It keeps each system's newest version (the one ASDF loads), the version installed last, every version named by `cl-repo.lock`, `qlfile.lock` or `qlfile` in the current directory and in each `--lock <file or project directory>`, and the versions the running client is made of. A project that was synced has its versions in its `cl-repo.lock`; pass `--lock` for projects elsewhere. With the removed versions go the provides links (`systems/X -> systems/NAME/`) only those versions needed and their fasls under `$XDG_CACHE_HOME/common-lisp/cl-repo/<impl>/`. It also lists, and with `--delete` removes, the trees a repair moved to `replaced/` and `staging/` trees older than a day (an install that failed). `--dry-run` with `--delete` still only lists. `cl-repo gc` is the same command. The client's own releases (`~/.cl-repository-client.releases/`) are not touched; `install.sh` removes the old ones.

## Private packages

`cl-repo` pulls anonymously unless it finds credentials for the registry's host. The first source that applies wins:

| Source | Sent to | User name |
|---|---|---|
| `CL_REPO_REGISTRY_TOKEN` | the hosts in `CL_REPO_REGISTRY_HOST` (comma-separated, default `ghcr.io`) | `CL_REPO_REGISTRY_USERNAME`, default `x-access-token` |
| `GITHUB_TOKEN` with `GITHUB_ACTOR` (GitHub Actions sets both) | `ghcr.io` only | `GITHUB_ACTOR` |
| `auths` in Docker's `config.json` (`$DOCKER_CONFIG`, else `~/.docker`), as `docker login` writes it | that entry's host | the entry's |

An empty variable counts as unset. Credential helpers (`credsStore`, `credHelpers`) are not read: use `CL_REPO_REGISTRY_TOKEN` instead. The credentials go to the registry's token endpoint (or, to a registry that asks for Basic auth, to the registry), to no other host, and are never printed. A registry that refuses them stops `cl-repo` with an error that names the variable or file, not its value. There is no fallback to an anonymous pull, which would report a private package as missing. Unset the variable to pull anonymously. `cl-repo publish` pushes with the same credentials. The publish that `sync` / `test` do for a missing dependency stays anonymous.

Locally, with the GitHub CLI (the token needs `read:packages`):

```sh
CL_REPO_REGISTRY_TOKEN=$(gh auth token) cl-repo test
```

In CI, see [ci.md](ci.md#private-packages-in-ci).

## Network

**HTTP.** Registry traffic goes through `http-protocol` on the cl-stack async backend (`http-backend-async` × `event-backend-libuv`, TLS via `cl-stack-ssl`) whenever that stack loads; otherwise `http-backend-dexador`. `CL_REPO_HTTP_BACKEND=async|dexador|auto` forces a choice. CI images still carry dexador until `setup-client` installs native overlays. A blob GET or PUT may take up to 3600 s, body included (`CL_REPO_BLOB_TIMEOUT=<seconds>`).

**Caches.** One sync or install shares one cache of tag lists, configs, manifests and tokens. On the async backend, registry lookups go out up to 50 at a time on one event loop (`CL_REPO_FETCH_JOBS`, 1 for one at a time). One sync or install keeps that loop, and with it the connections, for all its lookups. Package configs are kept between runs under `$XDG_CACHE_HOME/cl-repository/configs/` (`CL_REPO_CONFIG_CACHE=<dir>` moves it, `off` disables it). An entry is used only after a HEAD of its tag returns the digest it was stored under. Beside them, `dependencies.sexp` notes what each package depended on when last read; the next resolution asks for those packages together, and still takes every answer from the registry. Pulled manifests, configs and layers are kept under `$XDG_CACHE_HOME/cl-repository/oci/`, so a repair or a second store downloads nothing it had before. The files are `blobs/sha256/<hex>`, as in the OCI image layout and oras's cache: when `ORAS_CACHE` is set, cl-repo uses that directory and shares it with oras. `CL_REPO_BLOB_CACHE=<dir>` names another, `off` keeps none. The digest is checked at each use; a damaged file is pulled again. `cl-repo prune --delete` removes files older than 30 days from cl-repo's own directory, never from one named by `ORAS_CACHE` or `CL_REPO_BLOB_CACHE`. One bearer token serves every repository of a registry that accepts it, else one per repository; tokens are reused while they live (`CL_REPO_TOKEN_CACHE=0` turns that off). `CL_REPO_TRACE_HTTP=1` logs every registry request to stderr.

**Offline.** Retries are for a registry that answers. A request that gets no response is retried (after 1, 2 and 4 s) only when its registry has answered before in this run. A registry that has not gets one attempt; when that fails, cl-repo treats it as unreachable: its other requests fail at once for 60 s (condition `registry-unreachable`, a `registry-transport-error`), and the log names it once. Connecting takes at most 10 s (`CL_REPO_CONNECT_TIMEOUT=<seconds>`, `0` leaves it to the request's whole timeout), so a black-holed network fails in that time too. With the network down, a sync whose dependencies are installed keeps the installed versions after one failed request. One that needs a package that is not installed fails at once and names the package and the unreachable registry. A sync from a current `cl-repo.lock` whose entries are installed sends no request at all.

**Busy registry.** A registry that answers 408, 429, 500, 502, 503 or 504, and a PUT or POST that gets no response, are sent again up to 4 times (`CL_REPO_REGISTRY_RETRIES=<n>`, `0` for none). The waits double from 1 s up to 30 s with some randomness, or follow the registry's `Retry-After` (at most 120 s). This covers publishes too: a blob goes to its digest and a manifest to its tag or digest, so sending one again is safe. Authentication and other 4xx answers are not retried. When the retries run out, the error names the request, its URL and the status (condition `registry-transient-error`, a `registry-error`, with a `retry` restart).

## Loading OCICL packages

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

## Protected systems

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

## Environment variables

| Variable | Effect |
|---|---|
| `CL_REPO_VERBOSE=1` | Print the client build output and the dependencies' compiler notes |
| `CL_REPO_DEBUGGER` | `1` keeps, `0` turns off the debugger of the Lisp `cl-repo run` / `ros` starts; unset: kept only when stdin is a terminal ([Run a Lisp](#run-a-lisp)) |
| `CL_REPO_TEST_IN_PROCESS=1` | Run `cl-repo test` in the client's image |
| `CL_REPO_IMAGE_SETUP` | Set by `cl-repo test` / `cl-repo run`: the image's setup file, for a child Lisp to `load` ([Run a Lisp](#run-a-lisp)) |
| `CL_REPOSITORY_LISP` | `cl-repo test`: the Roswell Lisp the suite runs on (`ccl-bin/1.14`, `ecl/26.5.5`); `--lisp` overrides it ([cl-repo test](#cl-repo-test)) |
| `CL_REPO_TEST_MARKER` | Set by the `cl-repo` command for `test`: the completion marker file |
| `CL_REPO_DYNAMIC_SPACE_MB` | Default SBCL heap for the client and the test image (4096 MB) |
| `CL_REPO_HOST_LISP` | Miser executable that runs the client; `roswell`: Roswell's default Lisp |
| `CL_REPO_HTTP_BACKEND` | `async`, `dexador` or `auto` |
| `CL_REPO_FETCH_JOBS` | Parallel registry lookups on the async backend (default 50) |
| `CL_REPO_CONFIG_CACHE` | Directory of the package config cache, or `off` |
| `CL_REPO_BLOB_CACHE` | Directory of the layer cache, or `off` (default: `ORAS_CACHE` if set, else `$XDG_CACHE_HOME/cl-repository/oci/`) |
| `CL_REPO_TOKEN_CACHE=0` | Do not reuse bearer tokens |
| `CL_REPO_TRACE_HTTP=1` | Log every registry request to stderr |
| `CL_REPO_CONNECT_TIMEOUT` | Seconds to connect (default 10) |
| `CL_REPO_BLOB_TIMEOUT` | Seconds for one blob GET or PUT (default 3600) |
| `CL_REPO_REGISTRY_RETRIES` | Retries for a busy registry (default 4) |
| `CL_REPO_REGISTRY_TOKEN`, `CL_REPO_REGISTRY_HOST`, `CL_REPO_REGISTRY_USERNAME` | Credentials ([Private packages](#private-packages)) |
| `CL_REPO_FORCE_ALIASES=1` | Publish: mount into provided names whose tag holds another package |
| `CL_REPO_CLIENT_TREE` | `install`, `accept` or `error`: what sync does when the client's own tree has another version of a package than `cl-repo.lock` ([Packages from the client's own tree](#packages-from-the-clients-own-tree)). Default `error`; the `ci` action: `accept`, without writing the lock |
| `CL_REPO_FULL_RESCAN` | Set to anything: scan the whole store after every install, as before 0.27.74 (by default an install registers only its own new directory), and do not use the lists of `.asd` files (#638) |
| `XDG_DATA_HOME`, `XDG_CACHE_HOME` | Where the store and the caches live |
| `CL_REPOSITORY_DEST`, `CL_REPO_BIN_DIR`, `CL_REPOSITORY_CLIENT_VERSION`, `CL_REPOSITORY_REF` | `install.sh` ([The client install](#the-client-install)) |
| `CL_REPOSITORY_PLATFORM`, `CL_REPOSITORY_LISP` | `setup-client.sh`: the platform of the native overlays, or the Roswell Lisp to ask for it ([The client with oras](#the-client-with-oras)) |
| `CL_REPO_CLIENT_PREBUILT=false` | CI actions `setup-client` / `setup-lisp`: pull the client source tree, not the prebuilt client ([The client with oras](#the-client-with-oras)) |

The `ci` action reads its own variables (`CL_REPO_CI_PHASE`, `CL_REPO_SYSTEM`, `CL_REPO_CI_WITH`, …); see [`.github/actions/ci`](../.github/actions/ci/).
