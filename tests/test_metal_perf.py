import unittest

from metal_perf import summarize


def window(end, cpu, builds=0):
    return (f"[m5-perf] frame={end} avg/frame over 120: gpu_ms=5.2 cpu_encode_ms={cpu} "
            f"passes=50.0 draws=700.0 dispatches=12.0 | window: pso_builds={builds}")


def present(end, fps, sync=1):
    return f"[metal-present] frame={end} fps={fps} (1402x788 sync={sync})"


class PerfSummaryTests(unittest.TestCase):
    def test_complete_intervals(self):
        log = [window(120, 90, 100), present(125, 12), window(240, 1, 2),
               present(250, 60), window(360, 3, 4), present(375, 30)]
        mode, result = summarize(log, 120, 360)
        self.assertEqual(mode, "1402x788 sync=1")
        self.assertEqual(result, dict(cpu_encode_ms=2, gpu_ms=5.2, draws=700,
                                      passes=50, pso_builds=6, fps=60))

    def test_bad_windows(self):
        for rows in ([window(240, 1)], [window(120, 1)] * 2, [window(120, 1)],
                     [window(120, 1), window(240, 1).replace("draws=", "absent=")]):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                summarize([present(1, 30), present(200, 60), *rows], 0, 240)

    def test_no_complete_interval_or_mixed_sync(self):
        for reports in ([present(1, 60)], [present(1, 60), present(95, 80, 0)]):
            with self.subTest(reports=reports), self.assertRaises(ValueError):
                summarize([*reports, window(120, 1)], 0, 120)


if __name__ == "__main__":
    unittest.main()
