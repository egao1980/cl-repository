"""Transfer the installed systems and their compiled files between POSIX jobs."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


stage = Path(".cl-repo-dep-cache")
store = Path.home() / ".local/share/cl-repository"
fasl = Path(os.environ["FASL"])
snapshot = stage / "data/cl-repository"


def relocate(tree, old, new):
    # Provides links point to siblings. Absolute targets from another
    # runner would either dangle or refer to a concurrent job.
    for systems in [tree / "systems", *tree.glob("targets/*/systems")]:
        if not systems.is_dir() or systems.is_symlink():
            continue
        for link in systems.iterdir():
            if link.is_symlink():
                target = Path(os.readlink(link))
                if target.is_absolute() and target.parent == old / systems.relative_to(tree):
                    link.unlink()
                    link.symlink_to(target.name)
        index = systems / ".digest-cache.sexp"
        if index.is_file() and not index.is_symlink():
            # Only change the pathname prefix in the printed string pairs.
            def prefix(path):
                return ('"' + str(path).replace('\\', '\\\\').replace('"', '\\"') + '/').encode()
            index.write_bytes(index.read_bytes().replace(prefix(old), prefix(new)))


def implementations(root):
    for base in (root, root / "cl-repo"):
        if base.is_dir() and not base.is_symlink():
            for directory in base.iterdir():
                if directory.name != "cl-repo" and directory.is_dir() and not directory.is_symlink():
                    yield directory.relative_to(root)


def compact():
    client = os.environ.get("CL_REPOSITORY_CLIENT_DIR")
    if not client:
        return
    launcher = Path(client) / "roswell/cl-repo"
    if not launcher.is_file():
        return
    # Run gc against the copy only. A lock in a subproject protects
    # versions there too. Never run gc on a runner's actual store.
    args = ["sh", str(launcher.absolute()), "gc", "--delete"]
    for directory, children, files in os.walk("."):
        children[:] = [name for name in children if not name.startswith(".")]
        if directory != "." and {"cl-repo.lock", "qlfile", "qlfile.lock"}.intersection(files):
            args.extend(["--lock", directory])
    with tempfile.TemporaryDirectory() as scratch:
        env = dict(os.environ, HOME=scratch, XDG_DATA_HOME=str(snapshot.absolute().parent),
                   XDG_CACHE_HOME=scratch)
        subprocess.run(args, env=env, check=True)


def save():
    stage.mkdir()
    (stage / "origin").write_text(str(snapshot.absolute()))
    if not store.is_dir():
        return
    shutil.copytree(store, snapshot, symlinks=True)
    relocate(snapshot, store, snapshot.absolute())
    compact()
    # Only fasls paired with the saved store travel between runners.
    for impl in implementations(fasl):
        source = fasl / impl / store.relative_to("/")
        if source.is_dir():
            def removed(directory, names):
                rel = Path(directory).relative_to(source)
                if rel.parent == Path("systems"):
                    return [name for name in names if not (snapshot / rel / name).exists()]
                return []
            shutil.copytree(source, stage / "fasl" / impl, symlinks=True, ignore=removed)


def restore():
    if not snapshot.is_dir():
        return
    if store.exists() and any(store.iterdir()):
        print("dep-cache: keeping the populated runner store")
        return
    relocate(snapshot, Path((stage / "origin").read_text()), store)
    shutil.copytree(snapshot, store, symlinks=True, dirs_exist_ok=True)
    for impl in implementations(stage / "fasl"):
        target = fasl / impl / store.relative_to("/")
        if not target.exists():
            shutil.copytree(stage / "fasl" / impl, target, symlinks=True)


if __name__ == "__main__":
    if sys.argv[1] == "save":
        save()
    elif sys.argv[1] in ("restore", "clean"):
        if stage.is_symlink() or not (stage / "origin").is_file():
            sys.exit("dep-cache: missing cache marker")
        if sys.argv[1] == "restore":
            restore()
        shutil.rmtree(stage)
