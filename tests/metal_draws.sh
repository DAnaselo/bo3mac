#!/bin/bash
# Optional argument is a baseline revision or a local Metal source directory.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
shopt -s nullglob  # pipeline_recipes.mm is missing from older baselines
compile_draws() {
    local metal=$1 out=$2
    clang++ -O3 -DNDEBUG -std=c++20 -mcpu=native -fobjc-arc -Iruntime -I"$metal" \
        tests/metal_draws.mm "$metal"/{formats,d3d11_device,dxgi_metal,com_thunks,shader_cache}.mm "$metal"/pipeline_recipes*.mm \
        "$metal"/dxbc/{dxbc_program,dxbc_to_msl}.cpp -Wl,-dead_strip \
        -framework Metal -framework Foundation -framework QuartzCore -o "$out"
    "$out"
}
if [[ $# -gt 0 ]]; then
    baseline=$1
    if [[ ! -d "$baseline" ]]; then
        temp=$(mktemp -d)
        trap 'rm -rf "$temp"' EXIT
        git archive "$1" metal | tar -x -C "$temp"
        baseline=$temp/metal
    fi
    compile_draws "$baseline" build/metal_draws_base
fi
compile_draws metal build/metal_draws

if [[ $# -gt 0 ]]; then
    python3 - <<'PY'
import statistics
import subprocess

samples = {"base": {}, "current": {}}
for pair in range(11):
    order = list(samples)
    if pair % 2:
        order.reverse()
    for name in order:
        binary = "build/metal_draws" + ("_base" if name == "base" else "")
        output = subprocess.check_output([binary], stderr=subprocess.STDOUT, text=True)
        for line in output.splitlines():
            if " cpu=" not in line:
                continue
            workload, *fields = line.split()
            for field in fields:
                metric, value = field.split("=")
                samples[name].setdefault((workload, metric), []).append(float(value))

print("Median ms across 11 alternating pairs")
for name, timings in samples.items():
    if len(timings) != 15 or any(len(values) != 11 for values in timings.values()):
        raise ValueError(timings)
    for (workload, metric), values in timings.items():
        print(name, workload, metric, statistics.median(values))
PY
fi
