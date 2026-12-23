#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
/usr/bin/python3 -B tests/test_workshop.py -v
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
# The accent is one precomposed character. BO3 must get the path back byte for byte.
tmp="$(cd "$root" && pwd -P)/Café"
mkdir "$tmp"
app="$tmp/WorkshopTests.app/Contents"
game="$tmp/steamapps/common/Game"
mkdir -p "$app"/{MacOS,Resources} "$game/CoDBlkOps3.app/Contents/MacOS" "$tmp/Test Map"
touch "$game/CoDBlkOps3.app/Contents/MacOS/CoDBlkOps3_Exe"
echo fixture > "$tmp/Test Map/zm_fixture.ff"
cp tools/workshop.py "$app/Resources/"
# HOME isolates preferences, but discovery also scans /Volumes. Keep the real
# game-folder validator and give the test bundle only its disposable library.
cp tools/bo3_paths.py "$app/Resources/real_paths.py"
cat > "$app/Resources/bo3_paths.py" <<'PY'
from pathlib import Path
from real_paths import _is_valid_bo3_dir

def steam_libraries():
    return [Path.home() / "SteamLibrary"]
PY
clang++ -Wall -Wextra -Werror -std=c++20 -fobjc-arc -framework Cocoa tests/workshop_view.mm -o "$app/MacOS/WorkshopTests"
clang++ -Wall -Wextra -Werror -Wno-unused-parameter -Iruntime -std=c++20 -fobjc-arc -framework Cocoa -framework Metal -framework MetalFX \
    tests/workshop_overlay.mm -o "$tmp/overlay"
HOME="$tmp" "$app/MacOS/WorkshopTests" "$game" "$tmp/Test Map" "$tmp/overlay"

# A helper that hangs must not hold up the game.
echo 'import time; time.sleep(60)' > "$tmp/hang.py"
clang++ -Wall -Wextra -Werror -std=c++20 -DWORKSHOP_TIMEOUT=1 -Iruntime -fobjc-arc -framework Foundation \
    tests/offline_workshop.mm runtime/offline_workshop.mm -o "$tmp/hang"
BO3MAC_WORKSHOP_HELPER="$tmp/hang.py" "$tmp/hang" 2>&1 | grep 'timed out after 1 s'

# Exercise the same helper lookup as bo3_loader inside the app bundle.
workshop="$tmp/SteamLibrary/steamapps/workshop"
content="$workshop/content/311210"
assets="$game/CoDBlkOps3.app/Contents/Assets"
mkdir -p "$assets" "$content/100" "$content/5000000000"
echo '{"Type":"map","Title":"Test Map","FolderName":"zm_example"}' > "$content/100/workshop.json"
echo fixture > "$content/100/zm_example.ff"
echo '{"Type":"mod","Title":"Test Mod","FolderName":"example"}' > "$content/5000000000/workshop.json"
echo fixture > "$content/5000000000/core_mod.ff"
echo '"WorkshopItemsInstalled" { "100" { "size" "1" } "5000000000" { "size" "1" } }' > "$workshop/appworkshop_311210.acf"
clang++ -Wall -Wextra -Werror -std=c++20 -Iruntime -fobjc-arc -framework Foundation \
    tests/offline_workshop.mm runtime/offline_workshop.mm -o "$app/MacOS/bo3_loader"
(cd "$assets" && HOME="$tmp" "$app/MacOS/bo3_loader" "$content/5000000000")

clang -Wall -Wextra -Werror -Iruntime tests/workshop_nav.c runtime/workshop_mac.c -o "$tmp/nav"
"$tmp/nav"
