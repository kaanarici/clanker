import unittest
from contextlib import redirect_stdout
from io import StringIO

from targets import BUDGET, check, score


def trials(name):
    return [dict(run="one", row=name, build="after", round=str(i // 5), trial=str(i + 1),
                 fault="0", invalid="0", ok="1", receipt_effect="confirmed",
                 delivery_uncertain="0", reason="", effect_ms=str(BUDGET[name])) for i in range(30)]


class Targets(unittest.TestCase):
    def test_slow_tail(self):
        rows = trials("key/safari")
        rows[0]["effect_ms"] = "90"
        self.assertFalse(score("key/safari", rows)[1])
        rows[1]["effect_ms"] = "90"
        self.assertIn("slow", score("key/safari", rows)[1])

    def test_one_miss_cannot_hide_behind_fast_successes(self):
        for change in (dict(ok="0"), dict(invalid="1"), dict(effect_ms="nan"), dict(effect_ms=""),
                       dict(receipt_effect="suspected_noop"), dict(trial="2"),
                       dict(receipt_effect="unverifiable", delivery_uncertain="1")):
            rows = trials("drag/finder-bg")
            rows[0].update(change)
            self.assertTrue(score("drag/finder-bg", rows)[1], change)
        rows = trials("switch/space")
        rows[0]["reason"] = "driver error but switch landed"
        self.assertTrue(score("switch/space", rows)[1])

    def test_complete_and_paired(self):
        rows = [r for name in BUDGET for r in trials(name)]
        both = rows + [dict(r, build="before") for r in rows]
        with redirect_stdout(StringIO()):
            self.assertTrue(check(both))
            self.assertFalse(check(r for r in both if r["row"] != "key/safari"))
            with self.assertRaises(ValueError):
                check(both[1:])
