"""BO3 Mac launcher inventory and local map transactions. Steam content is read-only."""
from __future__ import annotations

from collections import Counter
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import zipfile
import zlib

# The launcher runs Python in isolated mode. Load only the bundled path helper.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import bo3_paths

APP_ID = "311210"
NAME = re.compile(r"(?:zm|mp|cp)_[a-zA-Z0-9_-]{1,96}")
MOD_FILES = ("mod.ff", "core_mod.ff", "zm_mod.ff", "mp_mod.ff", "cp_mod.ff")
LIMIT = 32 * 1024**3
MAX_FILES = 50000
DISABLED = ".bo3mac-disabled"


# ZIP entries are validated before constructing zipfile.Path. Its Python 3.9
# implementation lacks is_symlink(), stat(), stem and suffix.
def linked(path):
    return isinstance(path, Path) and path.is_symlink()


def children(path):
    if not path.is_dir():
        return []
    return sorted((p for p in path.iterdir() if not p.name.startswith(".") and not linked(p)),
                  key=lambda p: p.name)


def regular_size(path):
    if isinstance(path, zipfile.Path):
        if not path.exists() or not path.is_file():
            return None
        return path.root.getinfo(path.at).file_size
    try:
        st = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(st.st_mode):
        raise ValueError("Expected regular file: " + path.name)
    return st.st_size


def metadata(zone):
    path = zone / "workshop.json"
    size = regular_size(path)
    if size is None:
        return {}
    if not 0 < size <= 1024**2:
        raise ValueError("Invalid workshop.json size")
    # Converting a number with a million digits takes seconds. IDs have at most 20.
    data = json.loads(path.read_bytes().decode("utf-8-sig"), parse_int=lambda digits: int(digits[:21]))
    if not isinstance(data, dict):
        raise ValueError("Invalid workshop.json")
    return data


def map_name(zone, info):
    name = info.get("FolderName")
    if name is None or name == "":
        candidates = [p.name[:-3] for p in zone.iterdir()
                      if p.name.endswith(".ff") and NAME.fullmatch(p.name[:-3]) and not linked(p)]
        name = candidates[0] if len(candidates) == 1 else None
    if not isinstance(name, str) or not NAME.fullmatch(name):
        raise ValueError("Expected one zm_, mp_ or cp_ map and a valid FolderName")
    ff = zone / (name + ".ff")
    if not regular_size(ff):
        raise ValueError("Missing or empty " + ff.name)
    return name


def files(root):
    """Yield one non-following stat per entry, in stable inventory order."""
    pending = [root]
    while pending:
        with os.scandir(pending.pop()) as entries:
            for entry in sorted(entries, key=lambda e: e.name):
                st = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(st.st_mode):
                    pending.append(entry.path)
                elif stat.S_ISREG(st.st_mode):
                    yield entry, st
                else:
                    raise ValueError("Links and special files are unsupported")


def mod_file(zone):
    return next((name for name in MOD_FILES if regular_size(zone / name)), None)


def describe(path, source):
    row = dict(path=str(path), source=source, name=path.name, size=0, revision=0,
               warnings=[], deps=[], preview="", item=path.name if source == "Steam" else "")
    try:
        zone = path / "zone"
        if linked(zone):
            raise ValueError("Linked zone directory")
        if not zone.is_dir():
            zone = path
        info = metadata(zone)
        title = str(info.get("Title") or info.get("FolderName") or path.name)
        row["name"] = " ".join(title.split())[:160].encode("utf-8", "replace").decode()
        for entry, st in files(path):
            row["size"] += st.st_size
            # A change indicator only. Read metadata, never the multi-GB fastfiles.
            stamp = f"{entry.path}\0{st.st_size}:{st.st_mtime_ns}\0"
            row["revision"] = zlib.crc32(os.fsencode(stamp), row["revision"])
            name = entry.name.lower()
            if name.endswith(".dll") and "Windows DLL" not in row["warnings"]:
                row["warnings"].append("Windows DLL")
            if name in ("preview.png", "preview.jpg", "preview.jpeg") and st.st_size <= 8*1024**2:
                row["preview"] = entry.path
        deps = info.get("RequiredItems", info.get("Dependencies", []))
        if isinstance(deps, list):
            for dep in deps:
                value = str(dep.get("PublishedFileId", "") if isinstance(dep, dict) else dep)
                if re.fullmatch(r"[0-9]{1,20}", value):
                    row["deps"].append(value)
        if mod_file(zone):
            row["kind"] = "Mod"
        else:
            row["folder"] = map_name(zone, info)
            if source != "Steam" and (zone == path or row["folder"] != path.name):
                row["warnings"].append("Check folder layout")
    except (ValueError, OSError, RecursionError) as exc:
        row["warnings"].append(str(exc)[:160])
    return row


def scan(game, libraries):
    libraries = [Path(p) for p in libraries]
    if game:
        game = game.resolve()
    roots = [(game / "usermaps", "Local"), (game / DISABLED, "Disabled")] if game else []
    apps = [p / "steamapps" for p in libraries]
    if game:
        # First, so its copy of an item wins over one in another library.
        apps.insert(0, game.parent.parent)
    roots.extend((p / "workshop/content" / APP_ID, "Steam") for p in apps)
    seen, rows = set(), []
    errors = ["Folder not found: " + str(p) for p in (game, *libraries) if p and not os.path.isdir(p)]
    if not game:
        errors.append("Locate the Steam game folder first")
    for root, source in roots:
        try:
            key = root.resolve()
            if source != "Steam" and root.is_symlink():
                raise OSError("Linked folder not listed: " + str(root))
            if key in seen:
                continue
            seen.add(key)
            for path in children(root):
                if path.is_dir() and (source != "Steam" or re.fullmatch(r"[0-9]{1,20}", path.name)):
                    rows.append(describe(path, source))
        except (OSError, RuntimeError) as exc:
            errors.append(str(exc))
    installed = {r["item"] for r in rows if r["item"] and (r.get("folder") or r.get("kind"))}
    active = Counter(r.get("folder") for r in rows if r["source"] != "Disabled")
    for row in rows:
        missing = sorted(set(row.pop("deps")) - installed)
        if missing:
            row["warnings"].append("Missing items " + ", ".join(missing))
        if row.get("folder") and row["source"] != "Disabled" and active[row["folder"]] > 1:
            row["warnings"].append("Duplicate map")
    return dict(rows=rows, errors=errors)


def installed_records(workshop):
    """Read only Steam's installed records, never the pending downloads section."""
    manifest = workshop / ("appworkshop_" + APP_ID + ".acf")
    length = regular_size(manifest)
    if not length or length > 16 * 1024**2:
        return {}
    text = manifest.read_text(encoding="utf-8-sig")
    table = re.search(r'"WorkshopItemsInstalled"\s*\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}', text)
    if not table:
        return {}
    records = {}
    for item, fields in re.findall(r'"([1-9][0-9]{0,19})"\s*\{([^{}]*)\}', table[1]):
        size = re.search(r'"size"\s*"([0-9]{1,20})"', fields)
        updated = re.search(r'"timeupdated"\s*"([0-9]{1,10})"', fields)
        if size and 0 < int(size[1]) < 2**64 and int(item) < 2**64 - 1:
            records[item] = (int(size[1]), int(updated[1]) if updated else 0)
    return records


def installed_items(game, libraries):
    """Snapshot Steam downloads for the offline ISteamUGC008 reader."""
    result = scan(game, libraries)
    manifests, items = {}, {}
    for row in result["rows"]:
        item = row["item"]
        if not item or item in items or not (row.get("folder") or row.get("kind")):
            continue
        path = Path(row["path"])
        try:
            workshop = path.parents[2]
            if workshop not in manifests:
                manifests[workshop] = installed_records(workshop)
            size, updated = manifests[workshop].get(item, (0, 0))
            if not size or row["size"] < size:
                continue
            zone = path / "zone" if (path / "zone").is_dir() else path
            info = metadata(zone)
            folder = info.get("FolderName")
            if (not isinstance(folder, str) or not re.fullmatch(r"[A-Za-z0-9_^-]{1,96}", folder)
                    or not isinstance(info.get("Title"), str) or not info["Title"].strip()
                    or info.get("Type") != ("mod" if row.get("kind") else "map")
                    or str(info.get("PublisherID", item)) != item):
                continue
            root = "mods" if row.get("kind") else "usermaps"
            if game and (game / root / folder / "zone").is_dir():
                continue
            # BO3 appends a separator and workshop.json in a 260-byte buffer.
            if len(os.fsencode(zone)) + len(b"/workshop.json") >= 260:
                continue
            items[item] = dict(id=int(item), path=str(zone), size=size,
                               updated=updated or int((zone / "workshop.json").stat().st_mtime))
        except (ValueError, OSError, RecursionError) as exc:
            result["errors"].append(str(exc))
    for error in result["errors"]:
        print("[workshop]", error, file=sys.stderr)
    return list(items.values())


def check_space(stage, size):
    if size > shutil.disk_usage(stage).free:
        raise ValueError("Not enough free space in the game library")


def validate_archive(archive):
    entries = archive.infolist()
    if len(entries) > MAX_FILES or sum(e.file_size for e in entries) > LIMIT:
        raise ValueError("Archive exceeds 32 GiB or 50,000 entries")
    seen = set()
    for e in entries:
        parts = e.filename.rstrip("/").split("/")
        kind = stat.S_IFMT(e.external_attr >> 16)
        if (len(parts) > 64 or any(p in ("", ".", "..") or "\\" in p or ":" in p for p in parts)
                or kind not in (0, stat.S_IFREG, stat.S_IFDIR) or e.flag_bits & 1
                or e.orig_filename != e.filename or e.filename in seen):
            raise ValueError("Unsafe, duplicate or encrypted ZIP entry")
        seen.add(e.filename)


def locate(folder):
    for _ in range(5):
        zone = folder / "zone"
        if linked(zone):
            raise ValueError("Linked zone directory")
        if zone.is_dir():
            return zone
        entries = children(folder)
        if any(p.name.endswith(".ff") for p in entries):
            return folder
        dirs = [p for p in entries if p.is_dir() and p.name != "__MACOSX"]
        if len(dirs) != 1:
            break
        folder = dirs[0]
    raise ValueError("Choose one map folder, zone folder or ZIP")


def check_import(zone, game):
    mod = mod_file(zone)
    if mod:
        raise ValueError(f"Found {mod}. Choose a standalone map, not a mod package.")
    name = map_name(zone, metadata(zone))
    if os.path.lexists(game / DISABLED / name):
        raise ValueError("This map is disabled. Enable it instead.")
    if os.path.lexists(game / "usermaps" / name):
        raise ValueError("Map already exists: " + name)
    return name


def import_map(source, stage):
    if source.is_symlink():
        raise ValueError("Select the original folder or ZIP")
    package = stage / "package"
    target = package / "zone"
    with contextlib.ExitStack() as stack:
        if source.is_dir():
            if source.resolve() in stage.parents:
                raise ValueError("Select a map folder outside the game root")
            zone = locate(source)
            archive = None
        elif source.is_file() and source.suffix.lower() == ".zip":
            archive = stack.enter_context(zipfile.ZipFile(source))
            validate_archive(archive)
            zone = locate(zipfile.Path(archive))
        else:
            raise ValueError("Select a map folder or ZIP")

        name = check_import(zone, stage.parent)
        if archive:
            payload = [(e.filename[len(zone.at):], e.file_size) for e in archive.infolist()
                       if not e.is_dir() and e.filename.startswith(zone.at)
                       and not e.filename.startswith("__MACOSX/")]
        else:
            payload = []
            for entry, st in files(zone):
                if len(payload) >= MAX_FILES:
                    raise ValueError("Map exceeds 50,000 files")
                payload.append((os.path.relpath(entry.path, zone), st.st_size))
        total = sum(size for _, size in payload)
        if total > LIMIT:
            raise ValueError("Map exceeds 32 GiB")
        check_space(stage, total)
        for relative, size in payload:
            out = target / relative
            out.parent.mkdir(parents=True, exist_ok=True)
            if archive:
                src = archive.open(zone.at + relative)
            else:
                src = os.fdopen(os.open(zone / relative, os.O_RDONLY | os.O_NOFOLLOW), "rb")
            with src, out.open("xb") as dst:
                shutil.copyfileobj(src, dst, 1024**2)
                if dst.tell() != size:
                    raise ValueError("File changed during import: " + relative)
    if check_import(target, stage.parent) != name:
        raise ValueError("Map changed during import")
    return package, name


def change(game, action, value):
    if not game or not bo3_paths._is_valid_bo3_dir(str(game)):
        raise ValueError("Locate the Steam game folder first")
    game = game.resolve()
    active, disabled = game / "usermaps", game / DISABLED
    with contextlib.ExitStack() as stack:
        lock = os.open(game, os.O_RDONLY | os.O_DIRECTORY)
        stack.callback(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        # No import runs while we hold the lock, so a staging folder here was left by a killed one.
        # Other contents mean it is the user's own. exFAT adds a "._" file for some entries.
        for left in game.glob(".bo3map-" + "[a-z0-9_]" * 8):
            with contextlib.suppress(OSError):
                names = {name.removeprefix("._") for name in os.listdir(left)}
                if not left.is_symlink() and names <= {"package", ".DS_Store"}:
                    shutil.rmtree(left, ignore_errors=True)
        if active.is_symlink() or disabled.is_symlink():
            raise ValueError("Linked map directories cannot be managed")
        if action == "import":
            stage = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix=".bo3map-", dir=game)))
            source, name = import_map(Path(value), stage)
        else:
            name = value
            if action not in ("enable", "disable", "remove", "remove-disabled") or not NAME.fullmatch(name):
                raise ValueError("Invalid map action or name")
            source = (disabled if action in ("enable", "remove-disabled") else active) / name
            if source.is_symlink() or not source.is_dir() or (source / "zone").is_symlink():
                raise ValueError("Map moved or unavailable")
            if map_name(source / "zone", metadata(source / "zone")) != name:
                raise ValueError("Folder name mismatch")
        parent = disabled if action == "disable" else active
        if action.startswith("remove"):
            parent = game / ".bo3mac-removed"
        if parent.is_symlink():
            raise ValueError("Linked destination")
        parent.mkdir(exist_ok=True)
        dest = parent / name
        if action.startswith("remove") and os.path.lexists(dest):
            # Keep every removed version recoverable.
            dest = parent / (name + "-" + os.urandom(6).hex())
        if os.path.lexists(dest):
            raise ValueError("Map already exists at " + str(dest))
        source.rename(dest)
        return str(dest)


if __name__ == "__main__":
    try:
        _, game_path, command, *args = sys.argv
        game = Path(game_path) if game_path else None
        if command == "installed":
            print(json.dumps(installed_items(game, bo3_paths.steam_libraries())))
            sys.exit(0)
        result = {}
        if command != "scan":
            result["destination"] = change(game, command, args[0])
        result.update(scan(game, bo3_paths.steam_libraries()))
        print(json.dumps(result))
    except Exception as exc:
        print(json.dumps({"error": str(exc) or type(exc).__name__}))
        sys.exit(1)
