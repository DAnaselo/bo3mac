# Workshop maps in BO3 Mac

Build the game once. Changing maps never invokes the compiler, patches the Steam executable or clears the navigation cache. If you have an older native installation, run `./install.sh` once to include the new launcher, F10 control and offline discovery. A launcher-only build with `bash tools/build_app.sh` uses an existing native game cache. It cannot add the F10 control or offline discovery, because both are part of the game library `libbo3_recomp.dylib`.

## Subscribe through Steam

1. Open **Workshop** in BO3 Mac. Paste a numeric Workshop item ID or a link such as `https://steamcommunity.com/sharedfiles/filedetails/?id=123456789`. Choose **Open in Steam**, or choose **Browse BO3 Workshop**.
2. Confirm it is a Black Ops III item, check the author’s required items and subscribe in Steam. Wait for Steam to finish downloading.
3. Choose **Refresh** in the launcher. Select the item to see warnings, reveal it in Finder or reopen the Workshop page. Switch to **Game** to play.

Steam controls subscriptions, updates and removal. The launcher opens the item page and falls back to a browser if the Steam URL handler is unavailable. It never signs in, subscribes automatically or copies Steam downloads into the local map list. An item on disk may still be downloading or may have been unsubscribed. [Valve’s UGC documentation](https://partner.steamgames.com/doc/api/isteamugc) distinguishes installed content from subscribed content.

## Find downloads in the game

- Connect the Steam library drive before starting BO3. For Zombies maps, choose **Zombies → Change Map** and scroll past the stock maps. For mods, open **Mods** on the main menu. Choose a mod to load it. Finding a mod does not activate it.
- **Offline Mode** and the automatic fallback when Steam is unavailable use a read-only list of installed items. Restart the game after a download or an external drive change. If the list is not ready after 60 seconds, the game continues without it and the log says so. Online play still uses the live Steam client.
- The launcher can list folders that BO3 cannot load. Offline discovery checks the library’s `steamapps/workshop/appworkshop_311210.acf` installed records, downloaded byte count, nonempty fastfiles, and `workshop.json` type, folder and title. `PublisherID` can be left out. If it is present, it must equal the item ID. An empty, null or `0` value hides the item. BO3 must be able to fit the full path to `workshop.json` in 260 bytes including the terminator. Mods may use `mod.ff`, `core_mod.ff`, `zm_mod.ff`, `mp_mod.ff` or `cp_mod.ff`. An active local folder with the same name takes precedence if it contains a `zone` folder. Repeated Steam IDs count once. The copy in the game’s own library is used first.
- For diagnostics, look for `[workshop] Offline Steam inventory` in `~/Library/Logs/bo3mac.log`. From a checkout, run `python3 tools/workshop.py "$(python3 tools/bo3_paths.py --game-dir)" installed` to inspect the same list. If Steam’s installed record is missing, let Steam finish the download. The size check can catch short downloads but cannot verify file integrity, script compatibility or Workshop dependencies.

The previous offline Steam interface returned zero items even when the launcher saw downloads. The runtime now answers the four [Steam UGC queries](https://partner.steamgames.com/doc/api/ISteamUGC) BO3 uses for enumeration, state and install information. A single snapshot keeps the count, IDs and paths consistent across the separate map and mod scans. No game directories, links or duplicate asset files are created. The installed list is local to the machine and can differ from the current account’s live subscriptions.

## Import a local map

Choose **Locate Game** on the Game tab if needed. With BO3 closed, drop one trusted folder or ZIP on the Workshop list or choose **Import**. The helper uses the Python 3 supplied with the macOS command-line tools. The original stays in place.

The importer looks for one map, optionally inside wrapper folders. It accepts a flat package or the contents of a `zone` folder. If a package contains a `zone` folder, only that folder is imported. A valid package has a nonempty map fastfile, for example:

```text
zm_example/
  zone/
    zm_example.ff
    workshop.json
    preview.jpg
```

The helper uses `FolderName` from `workshop.json`, or infers a name from one unambiguous fastfile. Accepted names start with `zm_`, `mp_` or `cp_` followed by ASCII letters, digits, underscores or hyphens. Choose one map at a time. Packages containing a nonempty `mod.ff`, `core_mod.ff`, `zm_mod.ff`, `mp_mod.ff` or `cp_mod.ff` are treated as mods and cannot be imported as local maps. Previously they could be installed but then appeared as mods without map controls. A valid layout cannot guarantee that scripts or assets work. Import only content you trust.

| Action | Result relative to the selected Steam game folder |
| --- | --- |
| Import or enable | `usermaps/<name>/zone/` |
| Disable | Moves the map folder to `.bo3mac-disabled/<name>/` |
| Remove | After confirmation, moves the folder to `.bo3mac-removed/<name>/`. Repeated removals receive unique suffixes. |

The controls apply to valid local maps, including manually installed ones. Steam items remain read-only. To recover a removed map, use **Finder** to open the game folder, press **⌘⇧.** to show hidden files, and import the saved map folder again. Removal keeps the data on disk.

## Refresh and troubleshooting

- The launcher scans at startup, when opening the Workshop tab, after local changes, after a game session and on **Refresh**. It reads the selected game library, Steam’s default library, entries in `steamapps/libraryfolders.vdf` and common external Steam locations. Steam downloads live under `steamapps/workshop/content/311210/`. Linked Steam folders are followed. A linked `usermaps` or `.bo3mac-disabled` folder is reported but not listed. The new or updated count compares each scan to the previous inventory in memory, including metadata and a change indicator computed from each file’s path, size and modification time. This detects a same-size edit to an older file even when the newest file is unchanged. It cannot detect content changes that preserve all three fields. The indicator is not an integrity check.
- **F10 → Refresh Maps** requests a launcher scan through a session-specific macOS notification. It brings the launcher forward. It does not reload the running engine’s asset database. Restart BO3 to pick up new maps. The launcher disables local changes while its game process is running. Close any separately launched game yourself before editing maps.
- Thumbnails use local `preview.png`, `preview.jpg` or `preview.jpeg` files up to 8 MiB. Warnings cover duplicate map names, malformed metadata, missing fastfiles, Windows DLLs and missing numeric item IDs explicitly listed in optional `RequiredItems` or `Dependencies` arrays. Steam’s full dependency graph is unavailable offline. Check the item page for additional requirements.
- Before copying, the helper checks for active and disabled duplicates. For ZIPs it validates entry paths and reads the map metadata before extracting only the selected map payload. Duplicate ZIP entries are rejected. The helper stages imports on the game volume and publishes completed folders by rename. It refuses existing destinations, linked map roots, special files, unsafe ZIP paths, encrypted entries and imports over 32 GiB or 50,000 files. A failed import removes its staging folder. If the helper is killed or the drive is unplugged, a hidden `.bo3map-` folder can remain in the game folder. The next import or other local change removes it. If replacing an older map, remove it first and keep the recoverable copy until the new one works.
- The message for a failed change stays until your next action in the Workshop tab. A failed import also shows an alert. **Play** is disabled while a change is running.
- The status line names a missing game folder or Steam library. If an item is missing, check the selected game directory, Steam download status, external drive mount and read permissions. The existing game runtime converts navigation data on demand and checks its own cache receipts.

## Verification

Run `bash tests/workshop.sh` on macOS with Command Line Tools. It runs temporary filesystem fixtures and an AppKit test with a bundled Python helper. It exercises URL validation, map selection, local operations, external libraries, malformed packages, interrupted copies and the running-game lock. The UI test uses a disposable library so real subscriptions on mounted volumes cannot change the results. A separate process clicks the overlay’s Refresh Maps button after a simulated download. The test verifies the new Steam row is read-only and the previous selection is preserved. It never subscribes to an item. For manual verification, launch a known map, use F10 to refresh the launcher and restart the game after adding a second map. Confirm that the native game library’s modification time stays unchanged.

The same test script exercises the offline runtime against a temporary bundled helper. It checks a 64-bit item ID, bounded ID enumeration, missing items, exact-fit and short path buffers, a path with an accent, optional size and timestamp outputs, malformed or incomplete packages, and a helper that hangs. To verify a release manually, start offline with a mounted Steam library, compare the log count to the helper output and check both menus. A test library with 21 Zombies maps and 10 mods produced 35 map entries (14 stock) and 10 mods. This checks discovery only.

### Inventory benchmark

Run `/usr/bin/python3 -B tests/bench_workshop.py` to create a temporary library of 100 maps with 50 small files each. An optional argument supplies an earlier trusted copy of `workshop.py` to compare. The benchmark checks the results, warms each implementation once, then alternates execution order for 11 scans. On the M5, median scan time was 77.00 ms with the previous uncommitted helper and 27.54 ms with the updated helper. This measures local file enumeration and metadata processing only. It excludes Python startup, UI work, downloads and map loading.

The scanner reuses [directory entry metadata](https://docs.python.org/3/library/os.html#os.scandir) for file type, size and time. It avoids opening fastfile contents during scans. The ZIP importer validates entries before using [zipfile.Path](https://docs.python.org/3/library/zipfile.html#zipfile.Path) and checks the staged map again before publishing. Tests check that active and disabled duplicates trigger no payload copies for folders or ZIPs.
