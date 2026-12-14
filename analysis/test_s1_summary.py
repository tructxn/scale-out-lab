import json
import os
import tempfile
import unittest

from s1_summary import summarize

T0 = 1_000_000  # k6 start; spike from T0+60 to T0+240


def iso(t):
    from datetime import datetime, timezone
    return datetime.fromtimestamp(t, timezone.utc).isoformat().replace("+00:00", "Z")


def pod(name, created, ready):
    return {"metadata": {"name": name, "creationTimestamp": iso(created)},
            "status": {"conditions": [{"type": "Ready", "status": "True", "lastTransitionTime": iso(ready)}]}}


def matrix(per_pod):
    return {"data": {"result": [{"metric": {"pod": p} if p != "all" else {},
                                 "values": [[T0 + t, str(v)] for t in range(0, 300, 5)]} for p, v in per_pod.items()]}}


class S1SummaryTest(unittest.TestCase):
    def test_new_pod_gets_little_traffic(self):
        with tempfile.TemporaryDirectory() as d:
            write = lambda name, obj: json.dump(obj, open(os.path.join(d, name), "w"))
            write("meta.json", {"k6_start": T0, "k6_end": T0 + 270, "base_s": 60, "spike_s": 180, "tail_s": 30})
            write("pods.json", {"items": [pod("old-a", T0 - 100, T0 - 90), pod("old-b", T0 - 100, T0 - 90),
                                          pod("new-c", T0 + 90, T0 + 100)]})
            write("rps.json", matrix({"old-a": 500, "old-b": 90, "new-c": 10}))
            write("throttled.json", matrix({"old-a": 0.5, "old-b": 0.0, "new-c": 0.0}))
            write("caller-p99.json", matrix({"all": 0.25}))
            with open(os.path.join(d, "timeline.csv"), "w") as f:
                f.write(f"{T0},2,2,2\n{T0 + 75},3,2,2\n{T0 + 100},3,3,3\n")

            out = summarize(d)

        self.assertIn("| spike start → HPA scales up | 15 s |", out)
        self.assertIn("| spike start → first new pod Ready | 40 s |", out)
        self.assertIn("| max desired replicas | 3 |", out)
        self.assertIn("share of traffic, last 60 s of spike | 2% |", out)  # 10 / 600
        self.assertIn("| fair share for new pods (new / serving pods) | 33% |", out)
        self.assertIn("| caller p99 during spike, max | 250 ms |", out)
        self.assertIn("| caller p99, last 60 s of spike, mean | 250 ms |", out)
        self.assertIn("| old-a | no | 500 | 50% |", out)


if __name__ == "__main__":
    unittest.main()
