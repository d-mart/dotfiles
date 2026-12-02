"""Tests for the update hub: bin/update, bin/appimage-install, bin/updaters.d.

All offline — no network. Run from the repo root:
    python3 -m unittest discover -s tests
"""

import os
import subprocess
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(REPO, "bin")
UPDATE = os.path.join(BIN, "update")
APPIMAGE_INSTALL = os.path.join(BIN, "appimage-install")


def run(args, env=None):
    full_env = dict(os.environ)
    if env:
        full_env.update(env)
    return subprocess.run(args, capture_output=True, text=True, env=full_env)


def mk_appimage(path):
    """Minimal file with ELF magic so up_looks_like_appimage accepts it."""
    with open(path, "wb") as fh:
        fh.write(b"\x7fELF" + b"\0" * 64)


class DeriveTest(unittest.TestCase):
    CASES = {
        "Handy_0.9.8_amd64.AppImage": "handy.AppImage",
        "Handy_0.10.2_amd64.AppImage": "handy.AppImage",
        "Cursor-3.30.14-x86_64.AppImage": "cursor.AppImage",
        "Ghostty-1.4.0-x86_64.AppImage": "ghostty.AppImage",
        "LM-Studio-0.4.2-2-x64.AppImage": "lm-studio.AppImage",
        "BambuStudio_ubuntu24.04-v02.08.02.61-20260820225108.AppImage": "bambustudio.AppImage",
        "BambuStudio_ubu24-v02.09.02.62-20261124164959.AppImage": "bambustudio.AppImage",
    }

    def test_derive(self):
        files = list(self.CASES)
        r = run([APPIMAGE_INSTALL, "--derive"] + files)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.split(), [self.CASES[f] for f in files])


class VersionTest(unittest.TestCase):
    def _version(self, name):
        r = run(["bash", "-c",
                 'source "$1/lib/updater.sh"; up_appimage_version "$2"',
                 "_", BIN, name])
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip()

    def test_versions(self):
        self.assertEqual(self._version("Handy_0.10.2_amd64.AppImage"), "0.10.2")
        # v-prefixed token wins over the distro version
        self.assertEqual(
            self._version("BambuStudio_ubuntu24.04-v02.08.02.61-20260820225108.AppImage"),
            "02.08.02.61")
        self.assertEqual(self._version("LM-Studio-0.4.2-2-x64.AppImage"), "0.4.2")

    def test_older(self):
        def older(a, b):
            r = run(["bash", "-c",
                     'source "$1/lib/updater.sh"; up_appimage_older "$2" "$3"',
                     "_", BIN, a, b])
            return r.returncode == 0
        self.assertTrue(older("Handy_0.9.8_amd64.AppImage", "Handy_0.10.2_amd64.AppImage"))
        self.assertFalse(older("Handy_0.10.2_amd64.AppImage", "Handy_0.9.8_amd64.AppImage"))
        self.assertFalse(older("Handy_0.10.2_amd64.AppImage", "Handy_0.10.2_amd64.AppImage"))
        self.assertTrue(older(
            "BambuStudio_ubuntu24.04-v02.08.02.61-x.AppImage",
            "BambuStudio_ubu24-v02.09.02.62-y.AppImage"))


class InstallPruneTest(unittest.TestCase):
    def test_install_symlink_and_prune(self):
        with tempfile.TemporaryDirectory() as d:
            for v in ["0.5.0", "0.6.4", "0.9.8"]:
                mk_appimage(os.path.join(d, f"Handy_{v}_amd64.AppImage"))
            newest = os.path.join(d, "Handy_0.10.2_amd64.AppImage")
            mk_appimage(newest)
            os.symlink("Handy_0.9.8_amd64.AppImage", os.path.join(d, "handy.AppImage"))

            r = run([APPIMAGE_INSTALL, "--dir", d, "--link", "handy.AppImage",
                     "--prune=2", newest])
            self.assertEqual(r.returncode, 0, r.stderr)

            link = os.path.join(d, "handy.AppImage")
            self.assertTrue(os.path.islink(link))
            self.assertEqual(os.readlink(link), "Handy_0.10.2_amd64.AppImage")
            remaining = set(os.listdir(d))
            # keep the 2 newest versioned files plus the symlink
            self.assertEqual(remaining, {
                "handy.AppImage",
                "Handy_0.10.2_amd64.AppImage",
                "Handy_0.9.8_amd64.AppImage",
            })
            self.assertTrue(os.access(os.path.join(d, "Handy_0.10.2_amd64.AppImage"), os.X_OK))

    def test_prune_never_touches_the_symlink(self):
        with tempfile.TemporaryDirectory() as d:
            mk_appimage(os.path.join(d, "Handy_0.9.8_amd64.AppImage"))
            newest = os.path.join(d, "Handy_0.10.2_amd64.AppImage")
            mk_appimage(newest)
            link = os.path.join(d, "handy.AppImage")
            os.symlink("Handy_0.9.8_amd64.AppImage", link)
            r = run([APPIMAGE_INSTALL, "--dir", d, "--link", "handy.AppImage",
                     "--prune=1", newest])
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue(os.path.islink(link))
            self.assertEqual(os.readlink(link), "Handy_0.10.2_amd64.AppImage")
            self.assertEqual(set(os.listdir(d)), {"handy.AppImage", "Handy_0.10.2_amd64.AppImage"})

    def test_dry_run_changes_nothing(self):
        with tempfile.TemporaryDirectory() as d:
            f = os.path.join(d, "Handy_0.10.2_amd64.AppImage")
            mk_appimage(f)
            before = sorted(os.listdir(d))
            r = run([APPIMAGE_INSTALL, "--dry-run", "--dir", d, f])
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("would install", r.stdout)
            self.assertEqual(sorted(os.listdir(d)), before)

    def test_rejects_non_appimage(self):
        with tempfile.TemporaryDirectory() as d:
            f = os.path.join(d, "fake.AppImage")
            with open(f, "wb") as fh:
                fh.write(b"this is not an elf")
            r = run([APPIMAGE_INSTALL, "--dir", d, f])
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("not an AppImage", r.stderr)


class Sha256Test(unittest.TestCase):
    def _verify(self, content, want):
        import hashlib
        with tempfile.TemporaryDirectory() as t:
            f = os.path.join(t, "f.bin")
            with open(f, "wb") as fh:
                fh.write(content)
            digest = hashlib.sha256(content).hexdigest()
            r = run(["bash", "-c",
                     'source "$1/lib/updater.sh"; up_verify_sha256 "$2" "$3"',
                     "_", BIN, f, digest if want else "0" * 64])
            return r.returncode

    def test_verify(self):
        self.assertEqual(self._verify(b"hello herdr", True), 0)
        self.assertNotEqual(self._verify(b"hello herdr", False), 0)


class UpdateCliTest(unittest.TestCase):
    ALL = ["antigravity", "bambustudio", "cursor", "espanso", "ghostty",
           "handy", "herdr-app", "lm-studio", "rustdesk"]

    def test_list(self):
        r = run([UPDATE, "--list"])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("INSTALLED", r.stdout.splitlines()[0])
        for name in self.ALL:
            self.assertIn(name, r.stdout)

    def test_status_manual_offline(self):
        """--status against a temp UPDATER_DIR with a manual conf (no network)."""
        with tempfile.TemporaryDirectory() as t:
            confs = os.path.join(t, "confs")
            images = os.path.join(t, "images")
            os.makedirs(confs)
            os.makedirs(images)
            with open(os.path.join(confs, "testapp.conf"), "w") as fh:
                fh.write(
                    "type=manual-appimage\n"
                    f"dir={images}\n"
                    "link=testapp.AppImage\n"
                    'file_regex="^TestApp-[0-9].*\\\\.AppImage$"\n'
                    "description=test\n"
                )
            env = {"UPDATER_DIR": confs}

            # nothing local yet -> not installed
            r = run([UPDATE, "--status"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("testapp", r.stdout)
            self.assertIn("not installed", r.stdout)

            # drop two local files -> newest shown, state computed
            mk_appimage(os.path.join(images, "TestApp-1.0.0-x86_64.AppImage"))
            mk_appimage(os.path.join(images, "TestApp-2.0.0-x86_64.AppImage"))
            os.symlink("TestApp-1.0.0-x86_64.AppImage", os.path.join(images, "testapp.AppImage"))
            r = run([UPDATE, "--status", "testapp"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("TestApp-1.0.0-x86_64.AppImage", r.stdout)
            self.assertIn("TestApp-2.0.0-x86_64.AppImage", r.stdout)
            self.assertIn("UPDATE AVAILABLE", r.stdout)

            # single-name unknown -> fails
            r = run([UPDATE, "--status", "nope"], env=env)
            self.assertNotEqual(r.returncode, 0)

    def test_validate(self):
        r = run([UPDATE, "--validate"])
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("all confs valid", r.stdout)

    def test_show(self):
        r = run([UPDATE, "--show", "handy"])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("type=github-appimage", r.stdout)
        self.assertIn("repo=cjpais/Handy", r.stdout)
        self.assertIn("link=handy.AppImage", r.stdout)

    def test_vendor_url_confs(self):
        # cursor: official JSON API + url_json_key; lm-studio: official redirect;
        # ghostty: pkgforge github-appimage (linked from ghostty.org docs)
        r = run([UPDATE, "--show", "cursor"])
        self.assertIn("type=url-appimage", r.stdout)
        self.assertIn("url_json_key=downloadUrl", r.stdout)
        self.assertIn("releaseTrack=stable", r.stdout)
        r = run([UPDATE, "--show", "lm-studio"])
        self.assertIn("type=url-appimage", r.stdout)
        self.assertIn("lmstudio.ai/download/latest/linux/x64", r.stdout)
        r = run([UPDATE, "--show", "ghostty"])
        self.assertIn("type=github-appimage", r.stdout)
        self.assertIn("repo=pkgforge-dev/ghostty-appimage", r.stdout)

    def test_unknown_name_fails(self):
        r = run([UPDATE, "no-such-app"])
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("unknown updater", r.stderr)

    def test_manual_appimage_end_to_end(self):
        """manual-appimage conf against a temp UPDATER_DIR: install + check + prune."""
        with tempfile.TemporaryDirectory() as t:
            confs = os.path.join(t, "confs")
            images = os.path.join(t, "images")
            os.makedirs(confs)
            os.makedirs(images)
            with open(os.path.join(confs, "testapp.conf"), "w") as fh:
                fh.write(
                    "type=manual-appimage\n"
                    f"dir={images}\n"
                    "link=testapp.AppImage\n"
                    'file_regex="^TestApp-[0-9].*\\\\.AppImage$"\n'
                    "prune=1\n"
                    "description=test\n"
                )
            mk_appimage(os.path.join(images, "TestApp-1.0.0-x86_64.AppImage"))
            newest = os.path.join(images, "TestApp-2.0.0-x86_64.AppImage")
            mk_appimage(newest)
            env = {"UPDATER_DIR": confs}

            # check: nothing installed yet
            r = run([UPDATE, "testapp", "-c"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("Not installed", r.stdout)

            # install newest local file
            r = run([UPDATE, "testapp"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            link = os.path.join(images, "testapp.AppImage")
            self.assertEqual(os.readlink(link), "TestApp-2.0.0-x86_64.AppImage")
            # prune=1 keeps only the newest
            self.assertEqual(set(os.listdir(images)),
                             {"testapp.AppImage", "TestApp-2.0.0-x86_64.AppImage"})

            # check again: up to date
            r = run([UPDATE, "testapp", "-c"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("up to date", r.stdout)

            # drop in a newer file -> check reports it, install swaps it in
            newer = os.path.join(images, "TestApp-3.0.0-x86_64.AppImage")
            mk_appimage(newer)
            r = run([UPDATE, "testapp", "-c"], env=env)
            self.assertIn("Update available", r.stdout)
            r = run([UPDATE, "testapp"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(os.readlink(link), "TestApp-3.0.0-x86_64.AppImage")
            self.assertEqual(set(os.listdir(images)),
                             {"testapp.AppImage", "TestApp-3.0.0-x86_64.AppImage"})

    def test_herdr_app_end_to_end(self):
        """herdr-app custom conf against a temp UPDATER_DIR + file:// manifest:
        sha256-verified tarball swap, symlink + desktop entry, check, update,
        and checksum-failure rollback. Fully offline."""
        import hashlib
        import json
        import platform
        import tarfile

        arch = {"x86_64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64"}[
            platform.machine()]
        target = f"linux-{arch}"

        def make_payload(t, version):
            """Build a fake herdr-app tarball; returns (tarball_path, sha256)."""
            pdir = os.path.join(t, f"payload-{version}")
            appdir = os.path.join(pdir, "herdr-app")
            os.makedirs(appdir)
            exe = os.path.join(appdir, "herdr-app")
            with open(exe, "w") as fh:
                fh.write(f'#!/bin/sh\necho "herdr-app {version}"\n')
            os.chmod(exe, 0o755)
            with open(os.path.join(appdir, "herdr-app.svg"), "w") as fh:
                fh.write("<svg/>")
            tar_path = os.path.join(t, f"herdr-app-{version}.tar.gz")
            with tarfile.open(tar_path, "w:gz") as tar:
                tar.add(appdir, arcname="herdr-app")
            with open(tar_path, "rb") as fh:
                return tar_path, hashlib.sha256(fh.read()).hexdigest()

        def write_manifest(t, version, sha, url):
            m = {"version": version, "core_min": "0.0.1",
                 "targets": {target: {"url": url, "sha256": sha}}}
            mpath = os.path.join(t, "latest.json")
            with open(mpath, "w") as fh:
                json.dump(m, fh)
            return mpath

        with tempfile.TemporaryDirectory() as t:
            home = os.path.join(t, "home")
            confs = os.path.join(t, "confs")
            os.makedirs(os.path.join(home, ".local", "bin"))
            os.makedirs(confs)
            install_dir = os.path.join(home, ".local", "share", "herdr-app")

            tar1, sha1 = make_payload(t, "9.9.9")
            mpath = write_manifest(t, "9.9.9", sha1, "file://" + tar1)
            with open(os.path.join(confs, "herdr-app.conf"), "w") as fh:
                fh.write(
                    "type=custom\n"
                    "hook=herdr_app_update\n"
                    "current_hook=herdr_app_current\n"
                    "latest_hook=herdr_app_latest\n"
                    f"latest_url=file://{mpath}\n"
                    f"install_dir={install_dir}\n"
                    f"dir={home}/.local/bin\n"
                    "link=herdr-app\n"
                    'description=test\n'
                )
            env = {"UPDATER_DIR": confs, "HOME": home,
                   "XDG_DATA_HOME": os.path.join(home, ".local", "share")}

            # check: nothing installed yet
            r = run([UPDATE, "herdr-app", "-c"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("Not installed", r.stdout)

            # install
            r = run([UPDATE, "herdr-app"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
            self.assertIn("now at 9.9.9", r.stdout)
            self.assertTrue(os.access(os.path.join(install_dir, "herdr-app"), os.X_OK))
            link = os.path.join(home, ".local", "bin", "herdr-app")
            self.assertEqual(os.readlink(link), os.path.join(install_dir, "herdr-app"))
            desktop = os.path.join(home, ".local", "share", "applications",
                                   "herdr-app.desktop")
            self.assertTrue(os.path.isfile(desktop))
            self.assertIn(f"Exec={link}", open(desktop).read())
            self.assertTrue(os.path.isfile(os.path.join(
                home, ".local", "share", "icons", "hicolor", "scalable", "apps",
                "herdr-app.svg")))

            # check again: up to date
            r = run([UPDATE, "herdr-app", "-c"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("up to date", r.stdout)

            # newer fixture -> check reports it, update swaps it in
            tar2, sha2 = make_payload(t, "9.9.10")
            write_manifest(t, "9.9.10", sha2, "file://" + tar2)
            r = run([UPDATE, "herdr-app", "-c"], env=env)
            self.assertIn("Update available: 9.9.9 -> 9.9.10", r.stdout)
            r = run([UPDATE, "herdr-app"], env=env)
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
            self.assertIn("now at 9.9.10", r.stdout)
            self.assertFalse(os.path.exists(install_dir + ".bak"))

            # bad checksum -> fails, previous install untouched
            write_manifest(t, "9.9.10", "0" * 64, "file://" + tar2)
            r = run([UPDATE, "herdr-app", "-f"], env=env)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("checksum mismatch", r.stderr)
            r = run([UPDATE, "herdr-app", "-c"], env=env)
            self.assertIn("up to date (9.9.10)", r.stdout)

    def test_wrappers_delegate(self):
        # each legacy wrapper must exec the dispatcher (which prints its usage on -h)
        for wrapper in ["update-rustdesk.sh", "update-espanso.sh", "update-antigravity.sh"]:
            r = run([os.path.join(BIN, wrapper), "-h"])
            self.assertEqual(r.returncode, 0, f"{wrapper}: {r.stderr}")
            self.assertIn("--list", r.stdout)


if __name__ == "__main__":
    unittest.main()
