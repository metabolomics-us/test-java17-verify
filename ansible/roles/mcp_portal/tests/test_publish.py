import importlib.util
import io
from pathlib import Path
import tarfile
import tempfile
import unittest

spec = importlib.util.spec_from_file_location(
    "publish", Path(__file__).resolve().parents[1] / "files/mcp-portal-publish.py"
)
publish = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publish)


def bundle(number=3, extra=None, optional=False, files=()):
    data = io.BytesIO()
    data.write(f"{'a' * 40} {number}\n".encode())
    with tarfile.open(fileobj=data, mode="w") as archive:
        for path in sorted(publish.REQUIRED | (publish.OPTIONAL if optional else set())):
            entry = tarfile.TarInfo(path)
            entry.size = 3
            archive.addfile(entry, io.BytesIO(b"new"))
        for path in files:
            entry = tarfile.TarInfo(path)
            entry.size = 3
            archive.addfile(entry, io.BytesIO(b"new"))
        if extra:
            archive.addfile(extra)
    data.seek(0)
    return data


# The exact non-doc file list `npm run build` produces in metabolomics-us/wcmc-mcp
# main since #55 (connect page + connect.json). Publication of that build was
# rejected on 2026-12-16 because two of these were not allowed.
PORTAL_BUILD_FILES = (
    "404.html", "access-admin.js", "access-catalog.json", "actions.js",
    "admin/index.html", "changelog.html",
    "connect.html", "connect.json", "favicon.svg", "federation-catalog.json", "index.html",
    "navigation.js", "setup.html", "status.html", "status.js",
    "style.css",
)


class PortalBuildTest(unittest.TestCase):
    def test_accepts_the_current_portal_build_with_its_directories(self):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w") as archive:
            for directory in ("admin",):
                entry = tarfile.TarInfo(f"./{directory}")
                entry.type = tarfile.DIRTYPE
                archive.addfile(entry)
            for path in PORTAL_BUILD_FILES:
                entry = tarfile.TarInfo(f"./{path}")
                entry.size = 3
                archive.addfile(entry, io.BytesIO(b"new"))
        data.seek(0)
        with tempfile.TemporaryDirectory() as target:
            publish.stage(data, Path(target))
            self.assertTrue((Path(target) / "admin/index.html").is_file())

    def test_rejects_the_removed_job_schedule_admin_page(self):
        for name in ("admin/job-schedule/index.html", "job-schedule.js"):
            entry = tarfile.TarInfo(name)
            entry.size = 3
            extra = io.BytesIO()
            with tarfile.open(fileobj=extra, mode="w") as archive:
                for path in sorted(publish.REQUIRED):
                    item = tarfile.TarInfo(path)
                    item.size = 3
                    archive.addfile(item, io.BytesIO(b"new"))
                archive.addfile(entry, io.BytesIO(b"new"))
            extra.seek(0)
            with self.subTest(path=name), tempfile.TemporaryDirectory() as target:
                with self.assertRaises(ValueError):
                    publish.stage(extra, Path(target))
        self.assertNotIn("admin/job-schedule/index.html", publish.REQUIRED)
        self.assertNotIn("job-schedule.js", publish.REQUIRED)
        self.assertIsNone(publish.DIRECTORY.fullmatch("admin/job-schedule"))


    def test_accepts_the_portal_build_with_the_email_groups_page(self):
        # `npm run build` on wcmc-mcp main after #56/#59 (2026-12-17); its publication was
        # rejected because these two members were not allowed.
        files = PORTAL_BUILD_FILES + (
            "access/index.html", "access.js", "access-requests.js",
            "admin/requests/index.html", "admin/email-groups/index.html", "email-groups.js",
        )
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w") as archive:
            for directory in ("access", "admin", "admin/email-groups", "admin/requests"):
                entry = tarfile.TarInfo(f"./{directory}")
                entry.type = tarfile.DIRTYPE
                archive.addfile(entry)
            for path in files:
                entry = tarfile.TarInfo(f"./{path}")
                entry.size = 3
                archive.addfile(entry, io.BytesIO(b"new"))
        data.seek(0)
        with tempfile.TemporaryDirectory() as target:
            publish.stage(data, Path(target))
            self.assertTrue((Path(target) / "admin/email-groups/index.html").is_file())
            self.assertTrue((Path(target) / "email-groups.js").is_file())
        self.assertNotIn("email-groups.js", publish.REQUIRED)
        self.assertIsNone(publish.DIRECTORY.fullmatch("admin/email-groups/x"))

    def test_accepts_the_permission_sets_page_and_script(self):
        files = PORTAL_BUILD_FILES + ("admin/sets/index.html", "access-sets.js")
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w") as archive:
            for directory in ("admin", "admin/sets"):
                entry = tarfile.TarInfo(f"./{directory}")
                entry.type = tarfile.DIRTYPE
                archive.addfile(entry)
            for path in files:
                entry = tarfile.TarInfo(f"./{path}")
                entry.size = 3
                archive.addfile(entry, io.BytesIO(b"new"))
        data.seek(0)
        with tempfile.TemporaryDirectory() as target:
            publish.stage(data, Path(target))
            self.assertTrue((Path(target) / "admin/sets/index.html").is_file())
            self.assertTrue((Path(target) / "access-sets.js").is_file())
        self.assertIn("admin/sets/index.html", publish.OPTIONAL)
        self.assertIn("access-sets.js", publish.OPTIONAL)
        self.assertNotIn("access-sets.js", publish.REQUIRED)
        self.assertIsNotNone(publish.DIRECTORY.fullmatch("admin/sets"))
        for bad in ("admin/sets/x", "sets", "admin/set", "admin/sets/"):
            self.assertIsNone(publish.DIRECTORY.fullmatch(bad), bad)


class PublisherTest(unittest.TestCase):
    def setUp(self):
        self.workspace = tempfile.TemporaryDirectory()
        self.addCleanup(self.workspace.cleanup)
        root = Path(self.workspace.name)
        self.web = root / "site"
        self.state = root / "state"
        self.web.mkdir()
        self.state.mkdir()
        (self.web / "index.html").write_text("old")
        (self.web / "status.json").write_text("live")

    def test_publishes_verified_bundle_and_rejects_older_revisions(self):
        publish.publish(bundle(), self.web, self.state)
        self.assertEqual((self.web / "index.html").read_text(), "new")
        self.assertEqual((self.web / "status.json").read_text(), "live")
        replay = bundle()
        publish.publish(replay, self.web, self.state)
        self.assertEqual(replay.read(), b"")
        with self.assertRaisesRegex(ValueError, "older"):
            publish.publish(bundle(2), self.web, self.state)

    def test_access_pages_are_allowed_but_not_required(self):
        self.assertTrue(publish.OPTIONAL.isdisjoint(publish.REQUIRED))
        publish.publish(bundle(3), self.web, self.state)
        self.assertFalse((self.web / "access").exists())
        publish.publish(bundle(4, optional=True), self.web, self.state)
        for member in publish.OPTIONAL:
            self.assertEqual((self.web / member).read_text(), "new", member)

    def test_unexpected_member_is_still_rejected_next_to_access_pages(self):
        for name in ("access/other.html", "admin/requests/extra.js", "access.js.map",
                     "admin/sets/other.html", "access-sets.js.map", "sets/index.html"):
            with self.subTest(path=name), self.assertRaisesRegex(ValueError, "unexpected member"):
                publish.publish(bundle(optional=True, files=(name,)), self.web, self.state)
        self.assertEqual((self.web / "index.html").read_text(), "old")

    def test_rejects_unsafe_members_before_replacing_site(self):
        for entry in (tarfile.TarInfo("../outside"), tarfile.TarInfo("status.json")):
            with self.subTest(path=entry.name), self.assertRaises(ValueError):
                publish.publish(bundle(extra=entry), self.web, self.state)
        link = tarfile.TarInfo("link.js")
        link.type = tarfile.SYMTYPE
        link.linkname = "/etc/passwd"
        with self.assertRaises(ValueError):
            publish.publish(bundle(extra=link), self.web, self.state)
        self.assertEqual((self.web / "index.html").read_text(), "old")
        self.assertEqual((self.web / "status.json").read_text(), "live")


if __name__ == "__main__":
    unittest.main()
