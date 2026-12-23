#!/bin/bash
# Optional argument is an unmodified baseline revision, e.g. HEAD before committing.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
shopt -s nullglob  # pipeline_recipes.mm is missing from older baselines
compile_bench() {
    local metal=$1 out=$2
    shift 2
    clang++ -O3 -DNDEBUG -std=c++20 -mcpu=native -fobjc-arc -Iruntime -I"$metal" "$@" \
        tests/metal_bindings.mm "$metal"/{formats,d3d11_device,dxgi_metal,com_thunks,shader_cache}.mm "$metal"/pipeline_recipes*.mm \
        -Wl,-dead_strip -framework Metal -framework Foundation -framework QuartzCore -o "$out"
}
if [[ $# -gt 0 ]]; then
    base=$(mktemp -d)
    trap 'rm -rf "$base"' EXIT
    git archive "$1" metal | tar -x -C "$base"
    compile_bench "$base/metal" build/metal_baseline -DBENCH_BASELINE
    build/metal_baseline
fi
compile_bench metal build/metal_bindings
build/metal_bindings

# The first runs above populate driver caches and show correctness checks.
if [[ $# -gt 0 ]]; then
    python3 - <<'PY'
import statistics
import subprocess

samples = {"baseline": [], "bindings": []}
for pair in range(11):
    order = list(samples)
    if pair % 2:
        order.reverse()
    for build in order:
        output = subprocess.check_output(["build/metal_" + build], text=True)
        values = [float(line.split(": ")[1].split()[0]) for line in output.splitlines()
                  if line.startswith(("Fixed pipeline", "change interval"))]
        if len(values) != 4:
            raise ValueError(output)
        samples[build].append(values)

print("Median of 11 pairs, pipeline ms followed by bind ns (unchanged, every eighth, every call)")
for name, rows in samples.items():
    print(name, *(statistics.median(column) for column in zip(*rows)))
PY
fi
