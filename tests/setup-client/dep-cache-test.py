"""Run the cache transfer with two different, disposable runner homes."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ACTION = Path(__file__).resolve().parents[2] / ".github/actions/dep-cache"


class JobCache(unittest.TestCase):
    def test_move_between_slots(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            old, new = root / "slot one", root / "slot two"
            store = old / ".local/share/cl-repository"
            source = store / "systems/example/1.0"
            source.mkdir(parents=True)
            (source / "data").write_text("warm")
            obsolete = store / "systems/example/0.1"
            obsolete.mkdir()
            client = root / "client"
            (client / "roswell").mkdir(parents=True)
            (client / "roswell/cl-repo").write_text(
                'test "$1" = gc && test "$2" = --delete || exit 1\n'
                'rmdir "$XDG_DATA_HOME/cl-repository/systems/example/0.1"\n')
            (store / "systems/alias").symlink_to(source.parent)
            (store / "systems/.digest-cache.sexp").write_text(f'(("digest" . "{source}/"))')
            mirrored = Path("cl-repo/sbcl") / source.relative_to("/")
            compiled = old / ".cache/common-lisp" / mirrored / "example.fasl"
            compiled.parent.mkdir(parents=True)
            compiled.write_text("compiled")
            for home, mode in [(old, "save"), (new, "restore")]:
                job = home / "checkout"
                job.mkdir(parents=True)
                if mode == "restore":
                    (old / "checkout/.cl-repo-dep-cache").rename(job / ".cl-repo-dep-cache")
                subprocess.run([sys.executable, ACTION / "portable.py", mode], cwd=job,
                               env={"HOME": str(home), "PATH": os.environ["PATH"],
                                    "CL_REPOSITORY_CLIENT_DIR": str(client),
                                    "FASL": str(home / ".cache/common-lisp")}, check=True)
            target = new / ".local/share/cl-repository/systems"
            self.assertEqual((target / "alias").resolve(), target / "example")
            self.assertEqual((target / "alias/1.0/data").read_text(), "warm")
            self.assertIn(str(target), (target / ".digest-cache.sexp").read_text())
            moved = Path(str(compiled).replace(str(old), str(new)))
            self.assertEqual(moved.stat().st_mtime_ns, compiled.stat().st_mtime_ns)
            self.assertEqual(moved.read_text(), "compiled")
            self.assertTrue(compiled.exists())
            self.assertTrue(obsolete.exists())
            self.assertFalse((target / "example/0.1").exists())
            self.assertFalse((new / "checkout/.cl-repo-dep-cache").exists())


if __name__ == "__main__":
    unittest.main()
