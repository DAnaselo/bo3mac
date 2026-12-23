#!/bin/bash
# Background shader and pipeline preparation. Checks: identical shaders with and without it, readiness of
# predicted pipelines, custom shaders waiting for their family, saved recipes, GPU readback, shader
# lifetime, queue order, the reference counts the game sees, retries after a failure and quitting while
# workers are busy, under Address/UndefinedBehavior/ThreadSanitizer. Benchmarks: first draws after loading
# and without loading time, and the wait for an urgent shader while a level-sized backlog is queued.
# Usage: tests/shader_prewarm.sh [pairs]   (default 3 alternating pairs, about a minute)
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
pairs=${1:-3}
export BO3ARM_NO_DISK_CACHE=1 BO3ARM_GENERIC_NO_BIND_CHECK=1 BO3MAC_METALLIB=/nonexistent/Generic.metallib
tmp=$(mktemp -d)
# A bundle identifier of its own gives the test a Metal compiler cache of its own, which is removed again.
id=local.bo3mac.shader-prewarm.$$
trap 'rm -rf "$tmp" "$(getconf DARWIN_USER_CACHE_DIR)$id"' EXIT
echo "<plist version='1.0'><dict><key>CFBundleIdentifier</key><string>$id</string></dict></plist>" >"$tmp/Info.plist"

build() {
    local out=$1
    shift
    clang++ -std=c++20 -fobjc-arc -Iruntime -Imetal -Imetal/dxbc -Wno-deprecated-declarations "$@" \
        tests/{shader_prewarm,shader_prewarm_fixtures,pipeline_recipes}.mm \
        metal/{formats,d3d11_device,dxgi_metal,com_thunks,shader_cache}.mm metal/dxbc/{dxbc_program,dxbc_to_msl}.cpp \
        -Wl,-dead_strip,-sectcreate,__TEXT,__info_plist,"$tmp/Info.plist" -framework Metal -framework Foundation -framework QuartzCore -o "$out"
}
# Every run gets its own salt and library: Metal's compiler cache must never serve an earlier run.
salt() { python3 -c 'import random; print(round(random.uniform(0.1, 0.35), 6))'; }
library() {
    python3 tests/shader_prewarm_library.py "$2" "$(salt)" >"$tmp/$1.metal"
    xcrun metal -o "$tmp/$1.metallib" "$tmp/$1.metal"
}
# check NAME COMMAND...: run in the background, keep its output, fail the script if it fails.
pids=() names=()
check() { local name=$1; shift; "$@" >"$tmp/$name.out" 2>"$tmp/$name.err" & pids+=($!); names+=("$name"); }
finish() {
    local i failed=0
    for i in "${!pids[@]}"; do
        wait "${pids[$i]}" || { echo "FAILED: ${names[$i]}"; tail -80 "$tmp/${names[$i]}".{out,err}; failed=1; }
    done
    pids=() names=()
    [[ $failed == 0 ]] || exit 1
}

have_metal=1
xcrun -f metal >/dev/null 2>&1 || have_metal=0
check build build build/shader_prewarm -O2 -DNDEBUG
check build-asan build build/shader_prewarm_san -O1 -g -fsanitize=address,undefined \
    -fno-sanitize-recover=undefined -fno-omit-frame-pointer
check build-tsan build build/shader_prewarm_tsan -O1 -g -fsanitize=thread
if [[ $have_metal == 1 ]]; then
    check make-tiers library tiers 16
    for name in saved library-{a,b,c}; do check "make-$name" library "$name" 32; done
    check make-quit library quit 200
    for ((i = 0; i < pairs * 2; i++)); do check "make-$i" library "burst$i" 201; done
fi
finish

export TSAN_OPTIONS=halt_on_error=1
a=build/shader_prewarm_san t=build/shader_prewarm_tsan
s=$(salt)
check recipes $a recipes
check lazy env BO3MAC_SHADER_PREWARM=0 $a custom 16 "$s"
check prewarm $a custom 16 "$s"
check threads $t custom 16 "$(salt)"
check parked $a parked 0 "$(salt)"
check parked-threads $t parked 0 "$(salt)"
check refcount $t refcount 0 "$(salt)"
check retry $a retry 0 "$(salt)"
check retry-threads $t retry 0 "$(salt)"
sessions() { # one after the other, with a common cache folder
    local step
    for step in learn crash use damaged; do
        [[ $step != damaged ]] || sed -i '' '1s/ 1 / 7 /' "$tmp/cache/pipeline_recipes_v1.txt"
        env BO3ARM_NO_DISK_CACHE=0 BO3MAC_CACHE_DIR="$tmp/cache" BO3MAC_METALLIB="$tmp/saved.metallib" \
            $a saved $((have_metal * 32)) "$(salt)" $step || return 1
    done
    grep 'recipes_v1.txt rejected' "$tmp/saved.err"
}
check saved sessions
finish
if [[ $have_metal == 1 ]]; then
    check library-separate env BO3MAC_METALLIB="$tmp/library-a.metallib" NO_RECIPES=1 BO3MAC_SHADER_PREWARM=0 $a library 32 0.2
    check library-predicted env BO3MAC_METALLIB="$tmp/library-b.metallib" $a library 32 0.2
    check library-threads env BO3MAC_METALLIB="$tmp/library-c.metallib" $t library 32 0.2
    finish
    check tiers env BO3MAC_METALLIB="$tmp/tiers.metallib" BO3MAC_SHADER_PREWARM_THREADS=1 $t tiers 0 "$(salt)"
    for i in 0 1 2 3; do
        check "quit-asan-$i" env BO3MAC_METALLIB="$tmp/quit.metallib" $a quit $((i % 2 * 200)) "$(salt)"
        check "quit-tsan-$i" env BO3MAC_METALLIB="$tmp/quit.metallib" $t quit $((i % 2 * 200)) "$(salt)"
    done
    finish
else
    echo "SKIPPED: library, queue order, quit and burst tests (need Apple's Metal compiler: xcodebuild -downloadComponent MetalToolchain)"
fi
same_digest() { [[ "$(cat "$@" | grep -c digest)" == $# && "$(cat "$@" | grep digest | sort -u | wc -l | tr -d ' ')" == 1 ]]; }
same_digest "$tmp"/{lazy,prewarm,threads}.out || { echo "FAILED: background preparation changes custom shaders"; exit 1; }
cat "$tmp"/{recipes,lazy,prewarm,parked,refcount,retry}.out
if [[ $have_metal == 1 ]]; then
    same_digest "$tmp"/library-{separate,predicted,threads}.out || { echo "FAILED: combined reflection changes library shaders"; exit 1; }
    cat "$tmp"/library-{separate,predicted}.out "$tmp/tiers.out"
    echo "quit: 8 of 8 exits with busy workers were clean"
fi
echo "Checks passed under all sanitizers"

python3 - "$pairs" "$tmp" "$have_metal" <<'PY'
import os, random, statistics, subprocess, sys
pairs, tmp, have_metal = int(sys.argv[1]), sys.argv[2], sys.argv[3] == "1"
MODES = {"original": {"BO3MAC_SHADER_PREWARM": "0", "NO_RECIPES": "1"}, "background": {"BO3MAC_SHADER_PREWARM": "1"}}

def compare(title, keys, test, count, library=False):
    results = {mode: [] for mode in MODES}
    for i in range(pairs * 2):
        mode = list(MODES)[(i + i // 2) % 2]  # alternate which one goes first
        env = dict(os.environ, **MODES[mode])
        if library:
            env["BO3MAC_METALLIB"] = f"{tmp}/burst{i}.metallib"
        out = subprocess.check_output(["build/shader_prewarm", test, str(count), f"{random.uniform(0.1, 0.35):.6f}"],
                                      env=env, text=True, stderr=subprocess.DEVNULL)
        results[mode].append(dict(kv.split("=") for kv in out.split() if "=" in kv))
    print(f"{title} (median of {pairs})")
    for mode, rows in results.items():
        print(f"  {mode:10}", " ".join(f"{k}={statistics.median(float(r[k]) for r in rows):.3f}" for k in keys))

compare("24 custom materials drawn after loading", ("first_draw_ms", "max_block_ms"), "custom", 24)
if have_metal:
    compare("100 of 200 new library materials drawn at once, no loading time", ("total_ms", "worst_ms"), "burst", 0, True)
compare("Urgent material with 600 custom ones queued", ("urgent_median_ms", "urgent_max_ms"), "flood", 600)
PY
