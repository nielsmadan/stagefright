import base64
import hashlib
import importlib.util
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


prepare = load("prepare_release", "prepare_release.py")
appcast = load("update_appcast", "update_appcast.py")
cask = load("render_homebrew_cask", "render-homebrew-cask.py")
config = load("check_release_config", "check_release_config.py")

PUBLIC_KEY = base64.b64encode(bytes(range(32))).decode()


class PreparationTests(unittest.TestCase):
    def test_sets_the_version_and_bumps_the_build_in_the_packaged_info_plist(self):
        with tempfile.TemporaryDirectory() as directory:
            info = Path(directory) / "Packaging/Info.plist"
            info.parent.mkdir()
            original = (ROOT / "Packaging/Info.plist").read_bytes()
            info.write_bytes(original)
            subprocess.run([sys.executable, str(SCRIPTS / "prepare_release.py"), "9.8.7"], cwd=directory, check=True)
            before = plistlib.loads(original)
            after = plistlib.loads(info.read_bytes())
        self.assertEqual(after["CFBundleShortVersionString"], "9.8.7")
        self.assertEqual(int(after["CFBundleVersion"]), int(before["CFBundleVersion"]) + 1)
        bumped = {"CFBundleShortVersionString", "CFBundleVersion"}
        self.assertEqual({k: v for k, v in after.items() if k not in bumped},
                         {k: v for k, v in before.items() if k not in bumped})

    def test_rejects_a_noncanonical_version_or_build(self):
        content = (ROOT / "Packaging/Info.plist").read_text()
        with self.assertRaises(ValueError):
            prepare.prepare(content, "v1.2.3")
        fractional, count = prepare.plist_string("CFBundleVersion").subn(
            lambda match: match.group(1) + "1.0" + match.group(3), content)
        self.assertEqual(count, 1)
        with self.assertRaisesRegex(ValueError, "numeric CFBundleVersion"):
            prepare.prepare(fractional, "1.2.3")


class AppcastTests(unittest.TestCase):
    release = {"version": "0.2.0", "build": "3", "length": "4096", "signature": "c2lnbmF0dXJl",
               "pub_date": "Sun, 13 Dec 2026 12:00:00 +0000"}

    def setUp(self):
        self.empty = (ROOT / "appcast.xml").read_text()

    def test_adds_an_item_with_the_build_number_and_marketing_version(self):
        updated = appcast.add_release(self.empty, **self.release)
        self.assertIn(
            "        <item>\n"
            "            <title>Version 0.2.0</title>\n"
            "            <sparkle:version>3</sparkle:version>\n"
            "            <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>\n"
            "            <pubDate>Sun, 13 Dec 2026 12:00:00 +0000</pubDate>\n"
            '            <enclosure url="https://github.com/nielsmadan/stagefright/releases/download/v0.2.0/'
            'Stagefright.zip" length="4096" type="application/octet-stream" sparkle:edSignature="c2lnbmF0dXJl" />\n'
            "        </item>\n"
            "    </channel>\n",
            updated,
        )

    def test_rejects_incomplete_release_details(self):
        for key, value in (("version", "v1.2.3"), ("build", "1.2"), ("length", ""), ("signature", "")):
            with self.subTest(key=key), self.assertRaises(ValueError):
                appcast.add_release(self.empty, **{**self.release, key: value})

    def test_cli_reruns_without_a_duplicate_item(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "appcast.xml"
            path.write_text(self.empty)
            command = [sys.executable, str(SCRIPTS / "update_appcast.py"), str(path), *self.release.values()]
            first = subprocess.run(command, capture_output=True, text=True)
            second = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual((first.returncode, first.stdout), (0, "added\n"), first.stderr)
            self.assertEqual((second.returncode, second.stdout), (0, "present\n"), second.stderr)
            self.assertEqual(path.read_text(), appcast.add_release(self.empty, **self.release))


class CaskTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="stagefright release ")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.app = self.directory / "Stagefright.app"
        (self.app / "Contents/Frameworks/Sparkle.framework").mkdir(parents=True)
        self.helper = self.app / "Contents/Helpers/stagefright"
        self.helper.parent.mkdir()
        self.helper.write_bytes(b"helper fixture")
        self.helper.chmod(0o755)
        self.info = {"CFBundleShortVersionString": "0.1.0", "CFBundleIdentifier": "com.nielsmadan.stagefright",
                     "LSMinimumSystemVersion": "15.0"}
        self.write_info()
        self.dmg = self.directory / "Stagefright.dmg"
        self.dmg.write_bytes(b"release artifact")

    def write_info(self):
        with (self.app / "Contents/Info.plist").open("wb") as file:
            plistlib.dump(self.info, file)

    def cask_for(self, version):
        self.info["CFBundleShortVersionString"] = version
        self.write_info()
        return cask.render_cask(version, self.app, self.dmg)

    def test_renders_the_version_checksum_os_requirement_and_helper_binary(self):
        output = self.directory / "stagefright.rb"
        result = subprocess.run([sys.executable, str(SCRIPTS / "render-homebrew-cask.py"), "render", "0.1.0",
                                 str(self.app), str(self.dmg), str(output)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        rendered = output.read_text()
        self.assertIn('version "0.1.0"', rendered)
        self.assertIn(f'sha256 "{hashlib.sha256(self.dmg.read_bytes()).hexdigest()}"', rendered)
        self.assertIn("depends_on macos: :sequoia", rendered)
        self.assertIn('binary "#{appdir}/Stagefright.app/Contents/Helpers/stagefright"', rendered)
        syntax = subprocess.run(["ruby", "-c", str(output)], capture_output=True, text=True)
        self.assertEqual(syntax.returncode, 0, syntax.stdout + syntax.stderr)

    def test_rejects_mismatched_bundle_details(self):
        for key, value in (("LSMinimumSystemVersion", "26.0"), ("CFBundleShortVersionString", "0.0.9"),
                           ("CFBundleIdentifier", "another.app")):
            with self.subTest(key=key):
                original = self.info[key]
                self.info[key] = value
                self.write_info()
                with self.assertRaises(ValueError):
                    cask.render_cask("0.1.0", self.app, self.dmg)
                self.info[key] = original

    def test_rejects_a_bundle_without_the_helper_or_sparkle(self):
        self.helper.chmod(0o644)
        with self.assertRaisesRegex(ValueError, "Contents/Helpers/stagefright"):
            cask.render_cask("0.1.0", self.app, self.dmg)
        self.helper.chmod(0o755)
        (self.app / "Contents/Frameworks/Sparkle.framework").rmdir()
        with self.assertRaisesRegex(ValueError, "Sparkle.framework"):
            cask.render_cask("0.1.0", self.app, self.dmg)

    def test_publish_never_downgrades_the_tap(self):
        rendered = self.directory / "stagefright.rb"
        rendered.write_text(self.cask_for("0.2.0"))
        for existing, action, published in ((None, "updated", "0.2.0"), ("0.1.9", "updated", "0.2.0"),
                                            ("0.2.0", "updated", "0.2.0"), ("0.10.0", "skipped-newer", "0.10.0")):
            with self.subTest(existing=existing):
                tap_cask = self.directory / f"tap-{existing}/Casks/stagefright.rb"
                if existing is not None:
                    tap_cask.parent.mkdir(parents=True)
                    tap_cask.write_text(self.cask_for(existing))
                result = subprocess.run([sys.executable, str(SCRIPTS / "render-homebrew-cask.py"), "publish",
                                         str(rendered), str(tap_cask)], capture_output=True, text=True)
                self.assertEqual((result.returncode, result.stdout), (0, f"{action}\n"), result.stderr)
                self.assertEqual(tap_cask.read_text(), self.cask_for(published))


class ReleaseConfigTests(unittest.TestCase):
    def setUp(self):
        with (ROOT / "Packaging/Info.plist").open("rb") as file:
            self.info = {**plistlib.load(file), "CFBundleShortVersionString": "1.2.3", "SUPublicEDKey": PUBLIC_KEY}

    def test_accepts_a_configured_plist_matching_the_tag(self):
        self.assertEqual(config.release_problems(self.info, "v1.2.3"), [])

    def test_reports_each_release_blocker(self):
        for key, value, problem in (("SUPublicEDKey", "", "SUPublicEDKey"),
                                    ("SUPublicEDKey", "not base64!", "SUPublicEDKey"),
                                    ("SUFeedURL", "https://example.com/appcast.xml", "SUFeedURL"),
                                    ("CFBundleVersion", "1.0", "CFBundleVersion")):
            with self.subTest(key=key, value=value):
                problems = config.release_problems({**self.info, key: value})
                self.assertEqual(len(problems), 1, problems)
                self.assertIn(problem, problems[0])
        self.assertIn("does not match the tag v1.2.4", config.release_problems(self.info, "v1.2.4")[0])

    def test_cli_prints_the_version_and_build_for_the_workflow(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "Info.plist"
            path.write_bytes(plistlib.dumps(self.info))
            result = subprocess.run([sys.executable, str(SCRIPTS / "check_release_config.py"), "--info", str(path),
                                     "--tag", "v1.2.3"], capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout),
                         (0, f"version=1.2.3\nbuild={self.info['CFBundleVersion']}\n"), result.stderr)


if __name__ == "__main__":
    unittest.main()
