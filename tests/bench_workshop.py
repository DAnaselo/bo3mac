"""Measure warm Workshop inventory scans in a temporary Steam library."""
import importlib.util
from pathlib import Path
import statistics
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import workshop


def benchmark(library, module):
    start = time.perf_counter()
    result = module.scan(Path(library), [library])
    elapsed = time.perf_counter() - start
    assert len(result["rows"]) == 100 and not result["errors"]
    assert all(r["size"] == 50 and not r["warnings"] for r in result["rows"])
    return elapsed * 1000


if __name__ == "__main__":
    modules = [workshop]
    if len(sys.argv) == 2:
        spec = importlib.util.spec_from_file_location("baseline", sys.argv[1])
        baseline = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(baseline)
        modules.insert(0, baseline)
    with tempfile.TemporaryDirectory() as tmp:
        for index in range(100):
            zone = Path(tmp) / "steamapps/workshop/content/311210" / str(index + 1) / "zone"
            zone.mkdir(parents=True)
            (zone / f"zm_map{index}.ff").write_bytes(b"x")
            for asset in range(49):
                (zone / f"asset{asset}.pak").write_bytes(b"x")
        samples = {m: [] for m in modules}
        for trial in range(12):
            for module in modules:
                elapsed = benchmark(tmp, module)
                if trial:
                    samples[module].append(elapsed)
            modules.reverse()
        for module, times in samples.items():
            print(f"{module.__name__} median of 11 scans: {statistics.median(times):.2f} ms")
