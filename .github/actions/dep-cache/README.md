# dep-cache

Caches what the `ci` install and test phases build: the cl-repo installed-systems tree (`~/.local/share/cl-repository`) and ASDF's fasl cache (`$XDG_CACHE_HOME/common-lisp`). That directory holds both fasl roots: cl-repo's own images (the test and run children, the `cl-repo` command, and the ci action's client unless Quicklisp is loaded) compile into `common-lisp/cl-repo/<impl>/`, kept apart from Quicklisp images' fasls in ASDF's default `common-lisp/<impl>/` ([#121](https://github.com/egao1980/cl-repository/issues/121)). A cold install of a project with about 80 dependencies took 10–15 minutes: resolution, OCI pulls, then compiling everything. A warm job finds the systems already installed and the fasls current ([#136](https://github.com/egao1980/cl-repository/issues/136)).

`test-system.yml` and `test-system-impl.yml` use it by default. Pass `dep-cache: "false"` to install cold every run.

```yaml
- uses: egao1980/cl-repository/.github/actions/setup-lisp@main
- uses: egao1980/cl-repository/.github/actions/dep-cache@main
  id: dep-cache
- id: install
  uses: egao1980/cl-repository/.github/actions/ci@main
  with: { phase: install }
- uses: egao1980/cl-repository/.github/actions/ci@main
  with: { phase: test }
- uses: egao1980/cl-repository/.github/actions/dep-cache@main
  if: always() && steps.install.outcome == 'success'
  with:
    mode: save
    key: ${{ steps.dep-cache.outputs.key }}
    fasl: ${{ steps.dep-cache.outputs.fasl }}
    cache-hit: ${{ steps.dep-cache.outputs.cache-hit }}
```

**Key:** `<os>-<arch>-cl-deps-v4-<impl>-<lisp type>-<lisp version>-image-<ci-base build>-home-<hash of $HOME>-client-<client version>-<UTC day>-<hash of *.asd, cl-repo.lock, cl-repo.conf>`. The Lisp type and version come from the Lisp itself (`SBCL-2.6.11`).

**Restore order.** The exact key, then the newest cache of the same client from the same day, then the same client from an earlier day, then an earlier client, then a cache made under another home directory. Every fallback shares the *cache line*, `<os>-<arch>-cl-deps-v4-<impl>-<lisp>-image-<build>`: a new Lisp release or a rebuilt ci-base image starts a new line and never restores the old one's fasls ([#217](https://github.com/egao1980/cl-repository/issues/217), [#248](https://github.com/egao1980/cl-repository/issues/248)). So the first job of a day, or the first after a client release, starts warm. The install phase still resolves against the registry: a new dependency release is installed in its own `systems/<name>/<version>/` directory and compiled with what depends on it; everything else keeps its fasls. The `matched-key` output names the key a job restored.

**Save after the tests,** even when they fail. The dependency fasls are compiled in the test phase, and `actions/cache`'s own post step saves only green jobs.

On Linux and macOS the action reserves `.cl-repo-dep-cache` in the checkout while transferring a cache. The relative path allows another runner slot to reuse the installed systems. On save, the client runs `gc --delete` on a temporary copy, protecting subprojects with lockfiles. Only compiled files paired with the remaining installed sources travel with the copy. On restore, the action adjusts the digest index and alias links to the new home. Compiled files are restored only under the home they were made in: a fasl can hold the path it was compiled at, so under another home the systems are compiled again ([#606](https://github.com/egao1980/cl-repository/issues/606)). It leaves an already populated store alone. Windows keeps its native cache paths and directory junctions.

**Systems and fasls go into one cache.** The installer sets fresh mtimes on the sources it extracts, so fasls are only valid next to the exact tree they were compiled from. `actions/cache` keeps the mtimes of both (tar), so a restored pair is current for ASDF, whichever day it was saved.

**The checkout's own fasls are not cached.** The project's own files are only paired with their fasls in the run that compiled them; the next run has another commit's checkout, dated when it was checked out. The action drops the fasls under the checkout's path (`$GITHUB_WORKSPACE`, all but its `.cl-repository/`) right after a restore and before a save, so every run compiles the project's own systems and test systems, and only those ([#461](https://github.com/egao1980/cl-repository/issues/461)).
