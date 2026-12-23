import fcntl
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
import warnings
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import workshop as w


class WorkshopTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.game = self.root / "steamapps/common/BO3"
        exe = self.game / "CoDBlkOps3.app/Contents/MacOS/CoDBlkOps3_Exe"
        exe.parent.mkdir(parents=True)
        exe.touch()
        self.map = self.root / "Map Folder/zone"
        self.map.mkdir(parents=True)
        (self.map / "zm_test.ff").write_bytes(b"fixture")
        self.meta = self.map / "workshop.json"
        self.meta.write_text(json.dumps({"FolderName": "zm_test", "Title": "Sample"}))
        self.local = self.game / "usermaps/zm_test"
        self.zip = self.root / "test.zip"

    def test_lifecycle(self):
        w.change(self.game, "import", self.map.parent)
        self.assertEqual((self.local / "zone/zm_test.ff").read_bytes(), b"fixture")
        with self.assertRaises(ValueError):
            w.change(self.game, "import", self.map)
        w.change(self.game, "disable", "zm_test")
        self.assertFalse(self.local.exists())
        self.assertEqual(w.scan(self.game, [])["rows"][0]["source"], "Disabled")
        with self.assertRaises(ValueError):
            w.change(self.game, "import", self.map)
        w.change(self.game, "enable", "zm_test")
        removed = Path(w.change(self.game, "remove", "zm_test"))
        self.assertTrue((removed / "zone/zm_test.ff").is_file())
        self.assertTrue(self.meta.exists())
        self.assertFalse(w.scan(self.game, [])["rows"])

    def test_duplicate_skips_payload(self):
        w.change(self.game, "import", self.map)
        with zipfile.ZipFile(self.zip, "w") as z:
            z.writestr("nested/zone/workshop.json", self.meta.read_bytes())
            z.writestr("nested/zone/zm_test.ff", b"fixture")
        for action in ("active", "disabled"):
            if action == "disabled":
                w.change(self.game, "disable", "zm_test")
            for source in (self.map, self.zip):
                with self.subTest(state=action, source=source), patch.object(w.shutil, "copyfileobj", wraps=w.shutil.copyfileobj) as copy:
                    with self.assertRaisesRegex(ValueError, "already exists|disabled"):
                        w.change(self.game, "import", source)
                    copy.assert_not_called()

    def test_refresh_tracks_non_newest_file(self):
        w.change(self.game, "import", self.map)
        ff = self.local / "zone/zm_test.ff"
        os.utime(ff, (100, 100))
        before = w.scan(self.game, [])
        self.assertEqual(before, w.scan(self.game, []))
        ff.write_bytes(b"changed")
        os.utime(ff, (200, 200))
        self.assertNotEqual(before, w.scan(self.game, []))

    def test_reject_unmanageable_package(self):
        (self.map / "mod.ff").write_bytes(b"standalone mod")
        with self.assertRaisesRegex(ValueError, "mod.ff"):
            w.change(self.game, "import", self.map)
        self.assertFalse(self.local.exists())

    def test_archives(self):
        for prefix in ("", "zone/", "download/zm_test/zone/"):
            with zipfile.ZipFile(self.zip, "w") as z:
                z.writestr(prefix + "zm_test.ff", b"good")
            w.change(self.game, "import", self.zip)
            self.assertEqual((self.local / "zone/zm_test.ff").read_bytes(), b"good")
            w.change(self.game, "disable", "zm_test")
            w.change(self.game, "remove-disabled", "zm_test")
        self.assertEqual(len(list((self.game / ".bo3mac-removed").iterdir())), 3)

    def test_archive_reads_only_chosen_zone(self):
        with zipfile.ZipFile(self.zip, "w") as z:
            z.writestr("__MACOSX/info", b"metadata")
            z.writestr("wrapper/unrelated.txt", b"outside")
            z.writestr("wrapper/zone/zm_test.ff", b"fixture")
            z.writestr("wrapper/zone/workshop.json", self.meta.read_bytes())
            z.writestr("wrapper/zone/sound/effect.sabs", b"sound")
        with patch.object(w.shutil, "copyfileobj", wraps=w.shutil.copyfileobj) as copy:
            w.change(self.game, "import", self.zip)
            self.assertEqual(copy.call_count, 3)
        self.assertEqual((self.local / "zone/sound/effect.sabs").read_bytes(), b"sound")

    def test_duplicate_zip_entries_rejected_before_copy(self):
        with warnings.catch_warnings(), zipfile.ZipFile(self.zip, "w") as z:
            warnings.filterwarnings("ignore", "Duplicate name", UserWarning)
            z.writestr("zm_test.ff", b"test")
            z.writestr("zm_test.ff", b"duplicate")
        with patch.object(w.shutil, "copyfileobj") as copy:
            with self.assertRaisesRegex(ValueError, "duplicate"):
                w.change(self.game, "import", self.zip)
            copy.assert_not_called()
        self.assertFalse(self.local.exists())

    def test_unsafe_archives(self):
        link = zipfile.ZipInfo("link")
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        for bad in ("../escape", "/absolute", "C:/drive", "bad\\path", link):
            with zipfile.ZipFile(self.zip, "w") as z:
                z.writestr("zm_test.ff", b"good")
                z.writestr(bad, b"bad")
            with self.assertRaises(ValueError):
                w.change(self.game, "import", self.zip)
            self.assertFalse(self.local.exists())
            self.assertFalse(list(self.game.glob(".bo3map-*")))

    def test_truncated_archive_names_the_error(self):
        with zipfile.ZipFile(self.zip, "w") as z:
            z.writestr("zm_test.ff", b"good")
            z.infolist()[0].file_size = z.infolist()[0].compress_size = 9999
        helper = subprocess.run([sys.executable, "-IB", w.__file__, str(self.game), "import", str(self.zip)],
                                stdout=subprocess.PIPE)
        self.assertEqual(helper.returncode, 1)
        self.assertTrue(json.loads(helper.stdout)["error"])

    def test_killed_import_leftovers(self):
        left = Path(tempfile.mkdtemp(prefix=".bo3map-", dir=self.game))
        kept = [self.game / ".bo3map-backup/package", self.game / ".bo3map-mybackup/zm_old",
                self.game / "usermaps/.bo3map-abcdefgh/package", self.root / "outside/package"]
        for folder in [left / "package/zone", *kept]:
            folder.mkdir(parents=True)
        (left / "._.DS_Store").touch()  # exFAT keeps extended attributes in such files.
        (self.game / ".bo3map-linked00").symlink_to(self.root / "outside")
        (self.game / ".bo3map-file0000").touch()
        lock = os.open(self.game, os.O_RDONLY)
        fcntl.flock(lock, fcntl.LOCK_EX)
        with self.assertRaises(BlockingIOError):
            w.change(self.game, "import", self.map)
        self.assertTrue(left.exists())
        os.close(lock)
        w.change(self.game, "import", self.map)
        self.assertFalse(left.exists())
        self.assertTrue(all(folder.is_dir() for folder in kept))
        self.assertTrue((self.game / ".bo3map-linked00").is_symlink())
        self.assertTrue((self.game / ".bo3map-file0000").is_file())

    def test_linked_paths(self):
        link = self.map / "link"
        link.symlink_to(self.meta)
        with self.assertRaises(ValueError):
            w.change(self.game, "import", self.map)
        link.unlink()
        self.local.parent.symlink_to(self.root)
        with self.assertRaises(ValueError):
            w.change(self.game, "import", self.map)
        self.assertRegex(w.scan(self.game, [])["errors"][0], "Linked folder not listed: .*usermaps")

    def test_invalid_metadata_and_partial_copy(self):
        for invalid in ("[]", "{", '{"FolderName":"../other"}', '{"FolderName":"zm_missing"}'):
            self.meta.write_text(invalid)
            with self.assertRaises(ValueError):
                w.change(self.game, "import", self.map)
        self.meta.write_text('{"Size":' + "9" * 1000000 + '}')
        self.assertEqual(w.metadata(self.map)["Size"], int("9" * 21))
        self.meta.unlink()
        with patch.object(w.shutil, "copyfileobj", side_effect=OSError("full disk")):
            with self.assertRaises(OSError):
                w.change(self.game, "import", self.map)
        self.assertFalse(self.local.exists())
        self.assertFalse(list(self.game.glob(".bo3map-*")))

    def test_space_limits_and_invalid_game(self):
        with patch.object(w.shutil, "disk_usage") as usage:
            usage.return_value.free = 0
            with self.assertRaisesRegex(ValueError, "free space"):
                w.change(self.game, "import", self.map)
        with patch.object(w, "LIMIT", 1):
            with self.assertRaisesRegex(ValueError, "exceeds"):
                w.change(self.game, "import", self.map)
        with self.assertRaisesRegex(ValueError, "Locate"):
            w.change(None, "import", self.map)
        self.assertFalse(self.local.exists())

    def test_offline_installed_inventory(self):
        library = self.root / "External Drive"
        workshop = library / "steamapps/workshop"
        content = workshop / "content/311210"
        manifest = workshop / "appworkshop_311210.acf"

        def package(item, folder, filename, kind="mod", nested=False):
            zone = content / item
            if nested:
                zone /= "zone"
            zone.mkdir(parents=True)
            (zone / "workshop.json").write_text(json.dumps(dict(
                Title="Test", Type=kind, PublisherID=item, FolderName=folder)))
            (zone / filename).write_bytes(b"contents")
            return zone

        valid = [package("100", "zm_test", "zm_test.ff", "map"),
                 package("101", "zm_roguerun", "zm_mod.ff", nested=True),
                 package("102", "^5example", "core_mod.ff"),
                 package("103", "test", "mp_mod.ff"),
                 package("104", "sample", "cp_mod.ff")]
        package("105", "../escape", "mod.ff")
        package("106", "wrong", "mod.ff", "map")
        package("107", "empty", "mod.ff").joinpath("mod.ff").write_bytes(b"")
        package("108", "partial", "mod.ff")
        package("109", "untracked", "mod.ff")
        package("110", "broken", "mod.ff").joinpath("workshop.json").write_text("{")
        package("111", "linked", "mod.ff").joinpath("link").symlink_to(self.map)
        self.assertEqual(w.installed_items(self.game, [library]), [])
        records = "".join(f'"{i}" {{ "size" "1" }}' for i in range(100, 112) if i not in (108, 109))
        manifest.write_text('"AppWorkshop" { "WorkshopItemsInstalled" {' + records +
                            '"108" {"size" "5000"} } "WorkshopItemDetails" {"109" {"size" "1"}} }')
        rows = w.installed_items(self.game, [library, library])
        self.assertEqual([row["path"] for row in rows], list(map(str, valid)))
        self.assertEqual([row["id"] for row in rows], list(range(100, 105)))
        self.assertEqual(w.describe(valid[1].parent, "Steam")["kind"], "Mod")
        with self.assertRaisesRegex(ValueError, "zm_mod.ff"):
            w.change(self.game, "import", valid[1])
        self.local.mkdir(parents=True)
        self.assertEqual(w.installed_items(self.game, [library]), rows)
        (self.local / "zone").mkdir()
        self.assertEqual(w.installed_items(self.game, [library]), rows[1:])
        # The game's own library wins over another copy of the item.
        own = self.game.parents[1] / "workshop"
        w.shutil.copytree(workshop, own, symlinks=True)
        self.assertEqual([row["path"] for row in w.installed_items(self.game, [library])],
                         [str(own.resolve() / path.relative_to(workshop)) for path in valid[1:]])
        w.shutil.rmtree(own)
        content.rename(self.root / "moved")
        content.symlink_to(self.root / "moved")
        self.assertEqual(w.installed_items(self.game, [library]), rows[1:])
        deep = self.root / ("a" * 190)
        library.rename(deep)
        self.assertEqual(w.installed_items(self.game, [deep]), [])
        deep.rename(library)
        manifest.write_text('"WorkshopItemsInstalled" {')
        self.assertEqual(w.installed_items(self.game, [library]), [])

    def test_external_steam_and_warnings(self):
        library = self.root / "External Drive"
        folder = library / "steamapps/workshop/content/311210"
        folder.mkdir(parents=True)
        self.map.rename(folder / "123")
        steam = folder / "123"
        (steam / "workshop.json").write_text('{"Title":"Example","RequiredItems":[456,789]}')
        (steam / "preview.png").touch()
        (steam / "windows.dll").touch()
        (folder / "456").mkdir()
        (folder / "456/mod.ff").write_bytes(b"mod")
        vdf = self.root / "Library/Application Support/Steam/steamapps/libraryfolders.vdf"
        vdf.parent.mkdir(parents=True)
        unplugged = self.root / "Unplugged"
        vdf.write_text(f'"path" "{library}" "path" "{unplugged}"')
        with patch.dict(os.environ, HOME=str(self.root)), patch.object(w.bo3_paths.glob, "glob", return_value=[]):
            libraries = list(w.bo3_paths.steam_libraries())
        self.assertIn(str(library), libraries)
        self.assertEqual(w.scan(self.game, libraries)["errors"], ["Folder not found: " + str(unplugged)])
        self.assertRegex(w.scan(self.root / "gone", [])["errors"][0], "Folder not found: .*gone")
        self.assertEqual(w.scan(None, [library])["errors"], ["Locate the Steam game folder first"])
        rows = w.scan(self.game, [library, library])["rows"]
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["warnings"], ["Windows DLL", "Missing items 789"])
        self.assertTrue(rows[0]["preview"].endswith("preview.png"))
        self.assertEqual(rows[1]["kind"], "Mod")
        (steam / "zm_test.ff").write_bytes(b"updated item")
        self.assertGreater(w.scan(None, [library])["rows"][0]["size"], rows[0]["size"])
        with self.assertRaises(ValueError):
            w.change(self.game, "remove", "123")
        self.assertTrue(steam.exists())


if __name__ == "__main__":
    unittest.main()
