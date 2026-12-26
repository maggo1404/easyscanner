"""Tests of update-altsource.py: python3 -m unittest discover -s ios/scripts"""

import contextlib
import importlib.util
import io
import json
import pathlib
import plistlib
import shutil
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("update_altsource", HERE / "update-altsource.py")
u = importlib.util.module_from_spec(spec)
spec.loader.exec_module(u)

SHA = "ab" * 32


def fields(version="1.0.0", date="2026-12-25T10:00:00Z"):
    return {
        "version": version,
        "date": date,
        "size": "1234",
        "sha256": SHA.upper(),
        "download_url": f"https://github.com/o/r/releases/download/ios-v{version}/EasyScanner.ipa",
        "description": "notes",
    }


def source():
    """The checked-in source, without the releases it lists by now."""
    with open(HERE.parent / "altsource.json", encoding="utf-8") as f:
        s = json.load(f)
    s["apps"][0]["versions"] = []
    return s


class EntryTests(unittest.TestCase):
    def test_entry(self):
        e = u.make_entry(fields())
        self.assertEqual(e["size"], 1234)
        self.assertEqual(e["sha256"], SHA)
        self.assertEqual(e["minOSVersion"], "27.0")

    def test_no_sha_is_left_out(self):
        f = fields()
        del f["sha256"]
        self.assertNotIn("sha256", u.make_entry(f))

    def test_refusals(self):
        for key, bad in (("version", "v1"), ("version", ""), ("download_url", "http://x"), ("size", "0"),
                         ("size", "x"), ("sha256", "abc"), ("date", "today")):
            f = fields()
            f[key] = bad
            with self.assertRaises(u.UpdateError, msg=f"{key}={bad!r}"):
                u.make_entry(f)


class UpdateTests(unittest.TestCase):
    def test_newest_first_and_top_level_follows(self):
        s = source()
        u.update(s, u.make_entry(fields("1.0.0", "2026-12-25T10:00:00Z")))
        u.update(s, u.make_entry(fields("1.1.0", "2027-01-01T10:00:00Z")))
        app = s["apps"][0]
        self.assertEqual([v["version"] for v in app["versions"]], ["1.1.0", "1.0.0"])
        self.assertEqual(app["version"], "1.1.0")
        self.assertIn("ios-v1.1.0", app["downloadURL"])

    def test_the_highest_version_leads_whatever_the_date(self):
        s = source()
        for version, date in (("1.10.0", "2027-01-01T10:00:00Z"), ("1.9.0", "2027-02-01T10:00:00Z"), ("1.9", "2027-03-01T10:00:00Z")):
            u.update(s, u.make_entry(fields(version, date)))
        app = s["apps"][0]
        self.assertEqual([v["version"] for v in app["versions"]], ["1.10.0", "1.9"])
        self.assertEqual(app["version"], "1.10.0")

    def test_same_version_is_replaced(self):
        s = source()
        u.update(s, u.make_entry(fields()))
        f = fields()
        f["size"] = "99"
        u.update(s, u.make_entry(f))
        app = s["apps"][0]
        self.assertEqual(len(app["versions"]), 1)
        self.assertEqual(app["size"], 99)

    def test_unknown_app(self):
        with self.assertRaises(u.UpdateError):
            u.update({"apps": []}, u.make_entry(fields()))


class ReleaseTests(unittest.TestCase):
    release = {
        "tag_name": "ios-v1.2.0",
        "published_at": "2027-01-02T03:04:05Z",
        "body": "- one\n",
        "assets": [{"name": "EasyScanner.ipa", "size": 42, "digest": "sha256:" + SHA,
                    "browser_download_url": "https://github.com/o/r/releases/download/ios-v1.2.0/EasyScanner.ipa"}],
    }

    def test_fields(self):
        f = u.from_release(self.release)
        self.assertEqual((f["version"], f["size"], f["sha256"], f["description"]), ("1.2.0", 42, SHA, "- one"))

    def test_no_ipa(self):
        with self.assertRaises(u.UpdateError):
            u.from_release({"tag_name": "ios-v1", "assets": []})

    def test_command_line_writes_the_file_and_arguments_win(self):
        with tempfile.TemporaryDirectory() as d:
            src = pathlib.Path(d, "altsource.json")
            src.write_text(json.dumps(source()), encoding="utf-8")
            rel = pathlib.Path(d, "release.json")
            rel.write_text(json.dumps(self.release), encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()):
                code = u.main(["--source", str(src), "--release-json", str(rel), "--description", "mine"])
            self.assertEqual(code, 0)
            app = json.loads(src.read_text(encoding="utf-8"))["apps"][0]
            self.assertEqual(app["versions"][0]["localizedDescription"], "mine")
            self.assertEqual(app["versions"][0]["version"], "1.2.0")

    def test_a_bad_call_leaves_the_file_alone(self):
        with tempfile.TemporaryDirectory() as d:
            src = pathlib.Path(d, "altsource.json")
            shutil.copy(HERE.parent / "altsource.json", src)
            before = src.read_bytes()
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(u.main(["--source", str(src), "--version", "1.0.0"]), 1)
            self.assertEqual(src.read_bytes(), before)


class SourceTests(unittest.TestCase):
    def test_permissions_match_the_app(self):
        with open(HERE.parent / "EasyScanner" / "Resources" / "Info.plist", "rb") as f:
            info = plistlib.load(f)
        privacy = source()["apps"][0]["appPermissions"]["privacy"]
        self.assertEqual(privacy, {k: v for k, v in info.items() if k.endswith("UsageDescription")})


if __name__ == "__main__":
    unittest.main()
