"""What ha-deploy's release mode reads from this repo, checked without Alpine and without the deployer.

deploy/app.toml is the manifest, deploy/build.sh builds one release, and deploy/player-select.initd is the init
script. The real adopt, deploy, and rollback run in deploy/rehearse.sh (the CI `release` job); these tests keep the
files in step with each other, the installer, and the README.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from _support import ROOT, Server, free_port, request, wait_for  # noqa: E402
from player_select_server import read_commit  # noqa: E402

SHA_A = "0123456789abcdef0123456789abcdef01234567"
SHA_B = "89abcdef0123456789abcdef0123456789abcdef"
MANIFEST = tomllib.loads((ROOT / "deploy/app.toml").read_text(encoding="utf-8"))
INITD = (ROOT / "deploy/player-select.initd").read_text(encoding="utf-8")
SHIPPED = {"player_select_server.py", "backup.sh", "catalog.html", "ps", "data_static", "migrations"}


def read(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")


class TempCase(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.tmp = Path(td.name).resolve()

    def build(self, name: str = "out") -> Path:
        """One release, built the way ha-deploy does: in the source tree, with only these variables."""
        out = self.tmp / name
        out.mkdir(parents=True)
        subprocess.run(["sh", "deploy/build.sh"], cwd=ROOT, check=True,
                       env={"PATH": "/usr/bin:/bin", "HOME": str(self.tmp), "HADEPLOY_OUT": str(out),
                            "HADEPLOY_SHA": SHA_A})
        return out


class ManifestTest(unittest.TestCase):
    def test_manifest(self):
        self.assertEqual({k: v for k, v in MANIFEST.items() if k != "ignore_paths"}, {
            "schema": 1,
            "service_user": "player-select",
            "services": ["player-select"],
            "init_scripts": {"player-select": "deploy/player-select.initd"},
            "apk_packages": ["python3", "sqlite"],
            "data_dirs": ["/var/lib/player-select"],
            "snapshot_exclude": ["/var/lib/player-select/data/backups"],
            "build": ["sh", "deploy/build.sh"],
            "cron": [{"name": "backup", "period": "daily", "script": "deploy/backup-job.sh"}],
        })

    def test_the_files_it_names_exist_and_the_cron_script_is_executable(self):
        for rel in ("deploy/player-select.initd", "deploy/build.sh", "deploy/backup-job.sh"):
            self.assertTrue((ROOT / rel).is_file(), rel)
        self.assertTrue(os.access(ROOT / "deploy/backup-job.sh", os.X_OK))

    def test_packages_are_ones_the_installer_installs(self):
        apk = re.search(r"^apk add --no-cache (.*?) >", read("install/alpine.sh"), re.M).group(1).split()
        self.assertLessEqual(set(MANIFEST["apk_packages"]), set(apk))

    def test_ignored_paths_exist_and_are_not_shipped(self):
        for path in MANIFEST["ignore_paths"]:
            self.assertTrue((ROOT / path).exists(), path)
            self.assertNotIn(path.split("/")[0], SHIPPED | {"deploy"}, path)


class BuildTest(TempCase):
    def test_a_release_holds_what_runs_and_nothing_else(self):
        out = self.build()
        self.assertEqual({p.name for p in out.iterdir()}, SHIPPED)
        for d in ("ps", "data_static", "migrations"):
            tracked = {str(p.relative_to(ROOT)) for p in (ROOT / d).rglob("*")
                       if p.is_file() and "__pycache__" not in p.parts}
            self.assertEqual({str(p.relative_to(out)) for p in (out / d).rglob("*") if p.is_file()}, tracked)
        self.assertEqual([p for p in out.rglob("*") if p.is_symlink()], [])

    def test_modes_do_not_depend_on_the_checkout(self):
        for p in self.build().rglob("*"):
            want = 0o755 if p.is_dir() or p.name in ("player_select_server.py", "backup.sh") else 0o644
            self.assertEqual(p.stat().st_mode & 0o7777, want, p.name)

    def test_it_needs_an_output_directory(self):
        r = subprocess.run(["sh", "deploy/build.sh"], cwd=ROOT, capture_output=True, text=True,
                           env={"PATH": "/usr/bin:/bin"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("HADEPLOY_OUT", r.stderr)

    def test_the_installer_has_no_list_of_its_own(self):
        text = read("install/alpine.sh")
        self.assertIn('HADEPLOY_OUT="$STAGE" sh "$SRC/deploy/build.sh"', text)
        for name in ("catalog.html", "migrations", "data_static", "player_select_server.py"):
            self.assertNotIn(name, text)


class HealthzTest(TempCase):
    def serve(self, script: Path) -> Server:
        srv = Server(seed=False)
        srv.cmd[1] = str(script)
        self.addCleanup(srv.cleanup)
        return srv.start()

    def test_commit_file_is_read_on_every_request(self):
        out = self.build()
        srv = self.serve(out / "player_select_server.py")
        f = out / "COMMIT"
        self.assertEqual(srv.get("/healthz").json(), {"status": "ok"})  # no file
        f.write_text(f"{SHA_A}\nexample/player-select\n")
        self.assertEqual(srv.get("/healthz").json(), {"status": "ok", "commit": SHA_A})
        f.write_text(f"{SHA_B}\nexample/player-select\n")
        self.assertEqual(srv.get("/healthz").json(), {"status": "ok", "commit": SHA_B})
        f.write_text("not a commit\n")
        r = srv.get("/healthz")
        self.assertEqual((r.status, r.json()), (200, {"status": "ok"}))

    def test_a_running_release_does_not_answer_for_the_next_one(self):
        # ha-deploy moves the `current` link first and restarts afterwards. If the restart did nothing, the old
        # process must not pass for the new release.
        for sha in (SHA_A, SHA_B):
            (self.build(f"app/releases/{sha}") / "COMMIT").write_text(sha + "\n")
        current = self.tmp / "app/current"
        current.symlink_to(f"releases/{SHA_A}")
        srv = self.serve(current / "player_select_server.py")
        self.assertEqual(srv.get("/healthz").json()["commit"], SHA_A)
        current.unlink()
        current.symlink_to(f"releases/{SHA_B}")
        self.assertEqual(srv.get("/healthz").json()["commit"], SHA_A)
        srv.stop()
        self.assertEqual(srv.start().get("/healthz").json()["commit"], SHA_B)

    def test_read_commit(self):
        f = self.tmp / "COMMIT"
        self.assertIsNone(read_commit(f))
        self.assertIsNone(read_commit(self.tmp))  # a directory
        for body, want in (
                (f"{SHA_A}\nexample/player-select\n", SHA_A), (SHA_A, SHA_A), (f"{SHA_A}\n\n", SHA_A),
                ("", None), ("\n" + SHA_A, None), (SHA_A[:39] + "\n", None), (SHA_A + "0\n", None),
                (SHA_A.upper() + "\n", None), (f"{SHA_A} \n", None), (f"{SHA_A}\r\n", None), ("\xe9" * 40, None)):
            f.write_bytes(body.encode("latin-1"))
            self.assertEqual(read_commit(f), want, repr(body))


class InitScriptTest(TempCase):
    """deploy/player-select.initd, sourced by sh after a conf.d file, as OpenRC does, with /opt, /var and /etc
    moved under a temporary directory."""

    def setUp(self):
        super().setUp()
        self.conf = self.tmp / "conf"
        self.conf.write_text("")
        self.script = self.tmp / "initd"
        self.script.write_text(INITD.replace("/opt/", f"{self.tmp}/opt/").replace("/var/", f"{self.tmp}/var/"))

    def sh(self, code: str) -> subprocess.CompletedProcess:
        stubs = 'eerror() { echo "eerror $*"; }; checkpath() { echo "checkpath $*"; }\n'
        return subprocess.run(["sh", "-c", f'{stubs}. "$1"; . "$2"\n{code}', "sh", str(self.conf), str(self.script)],
                              capture_output=True, text=True, env={"PATH": os.environ["PATH"]})

    def args(self) -> list[str]:
        # OpenRC evaluates command_args once more
        return self.sh('eval "set -- $command_args"; for a; do printf "%s\\n" "$a"; done').stdout.splitlines()

    def test_defaults(self):
        lib = f"{self.tmp}/var/lib/player-select"
        self.assertEqual(self.args(), [f"{self.tmp}/opt/player-select/player_select_server.py", "--port", "8486",
                                       "--data", f"{lib}/data", "--persons", f"{lib}/persons.json"])
        self.assertEqual(self.sh('echo "$command $command_user $output_log"').stdout.split(),
                         ["/usr/bin/python3", "player-select:player-select",
                          f"{self.tmp}/var/log/player-select/server.log"])

    def test_settings_come_from_conf_d(self):
        self.conf.write_text("PORT='8999'\nNAV='Other=https://other.example.com/?a=1&b=$2'\nRUN_USER='games'\n"
                             "DATA_DIR='/home/games/data'\nPERSONS_FILE='/home/games/persons.json'\n")
        self.assertEqual(self.args()[1:], ["--port", "8999", "--data", "/home/games/data", "--persons",
                                           "/home/games/persons.json", "--nav",
                                           "Other=https://other.example.com/?a=1&b=$2"])
        self.assertEqual(self.sh('echo "$command_user"').stdout.strip(), "games:games")

    def test_it_runs_the_current_release_when_there_is_one(self):
        self.build("opt/player-select/releases/x")
        (self.tmp / "opt/player-select/current").symlink_to("releases/x")
        self.assertEqual(self.args()[0], f"{self.tmp}/opt/player-select/current/player_select_server.py")

    def test_started_with_the_defaults_the_server_finds_its_data(self):
        lib = self.tmp / "var/lib/player-select"
        self.build("opt/player-select")
        seeded = Server()  # used for its seeded database only; never started
        self.addCleanup(seeded.cleanup)
        seeded.seed_db()
        lib.mkdir(parents=True)
        shutil.copytree(seeded.data, lib / "data")
        (lib / "persons.json").write_text('[{"name": "Player C"}]')
        port = free_port()
        self.conf.write_text(f"PORT='{port}'\n")
        proc = subprocess.Popen([sys.executable, *self.args()], cwd=self.tmp, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, env={"PATH": os.environ["PATH"], "HOME": str(self.tmp)})
        self.addCleanup(proc.wait)
        self.addCleanup(proc.terminate)

        def catalog():
            self.assertIsNone(proc.poll(), "the server exited")
            try:
                return request(port, "GET", "/api/catalog").json()
            except OSError:
                return None
        cat = wait_for(catalog, what="the catalog")
        self.assertIn("Player C", [p["name"] for p in cat["persons"]])
        self.assertTrue(cat["works"])

    def test_a_release_refuses_data_the_deployer_does_not_snapshot(self):
        plain = self.sh("start_pre")
        self.assertEqual(plain.returncode, 0)
        self.assertIn(f"checkpath -d -m 0750 -o player-select:player-select {self.tmp}/var/log/player-select",
                      plain.stdout)
        old = ("RUN_USER='games'\n", "DATA_DIR='/home/games/data'\n", "PERSONS_FILE='/home/games/persons.json'\n")
        self.conf.write_text("".join(old))
        self.assertEqual(self.sh("start_pre").returncode, 0, "a plain install may keep the old layout")
        (self.tmp / "opt/player-select").mkdir(parents=True)
        (self.tmp / "opt/player-select/current").symlink_to(self.tmp)
        for line in old:
            self.conf.write_text(line)
            r = self.sh("start_pre")
            self.assertEqual(r.returncode, 1, line)
            self.assertIn("eerror", r.stdout)
        self.conf.write_text("")
        self.assertEqual(self.sh("start_pre").returncode, 0)


class DocsTest(unittest.TestCase):
    def test_registry_line_matches_the_manifest_and_the_ci_job_names(self):
        line = re.search(r"^ *player-select name=.*mode=release.*$", read("README.md"), re.M).group(0)
        for part in (f"service={MANIFEST['services'][0]}", f"user={MANIFEST['service_user']}",
                     "dest=/opt/player-select", 'checks="release,installer"'):
            self.assertIn(part, line)
        ci = read(".github/workflows/ci.yml")
        for job in ("release", "installer"):
            body = re.search(rf"^  {job}:\n((?:    .*\n|\n)+)", ci, re.M).group(1)
            self.assertNotRegex(body, r"(?m)^    name:", f"the check must be called {job}")
        self.assertIn("alpine:3.24 sh /src/deploy/rehearse.sh", ci)


if __name__ == "__main__":
    unittest.main()
