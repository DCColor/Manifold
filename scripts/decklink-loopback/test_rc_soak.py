#!/usr/bin/env python3
"""Tests for rc-soak.py's clock map and thumbnail classification, and rc-soak-report.py's unclassifiable count:
   /usr/bin/python3 scripts/decklink-loopback/test_rc_soak.py   (stdlib unittest, no dependencies; launches nothing)."""
import collections, contextlib, importlib.util, io, os, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
def load(name, file):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, file)); m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m); return m
rc = load("rc_soak", "rc-soak.py")
rep = load("rc_soak_report", "rc-soak-report.py")

O = 1795751568.9   # a wall-minus-host offset like the rig's (soak.out clock pairs)

def clock_with(samples):
    """A ClockMap fed (host, offset) samples."""
    c = rc.ClockMap()
    for h, off in samples: c.sample(wall=h + off, host=h)
    return c

def every(lo, hi, off, dt=0.25):
    n = int(round((hi - lo) / dt)); return [(lo + i * dt, off) for i in range(n + 1)]


class Steps(unittest.TestCase):
    def test_no_step_maps_back_exactly(self):
        c = clock_with(every(1000.0, 1030.0, O))
        self.assertEqual(c.steps, [])
        for h in (999.0, 1000.0, 1012.34, 1030.0, 1040.0):
            [got] = c.candidates(h + O); self.assertAlmostEqual(got, h, places=6)

    def test_threshold_is_2_ms(self):
        c = clock_with([(1000.0, O), (1000.25, O - 0.0019)])
        self.assertEqual(c.steps, [], "a 1.9 ms move is not a step")
        c = clock_with([(1000.0, O), (1000.25, O - 0.0021)])
        self.assertEqual(len(c.steps), 1)
        self.assertAlmostEqual(c.steps[0]["delta_ms"], -2.1, places=3)
        self.assertEqual((c.steps[0]["after_host"], c.steps[0]["seen_host"]), (1000.0, 1000.25))

    def test_slew_stays_one_segment_and_uses_the_nearest_sample(self):
        # 0.1 ms a pass for 100 passes: 10 ms in all, never a step; each wall time maps with the offset of its own moment.
        s = [(1000.0 + i * 0.25, O + i * 0.0001) for i in range(101)]
        c = clock_with(s)
        self.assertEqual(c.steps, [])
        for h, off in s[::10]:
            [got] = c.candidates(h + off); self.assertAlmostEqual(got, h, delta=0.0002)

    def test_steps_since(self):
        c = clock_with(every(1000.0, 1005.0, O) + every(1005.25, 1010.0, O + 0.145))
        self.assertEqual(len(c.steps_since(1004.0)), 1)
        self.assertEqual(c.steps_since(1006.0), [])

    def test_live_samples(self):
        c = rc.ClockMap(); c.sample(); c.sample()
        self.assertEqual(len(c.segs[0]), 2)   # two reads of this Mac's clocks, a moment apart: no step


class Classify(unittest.TestCase):
    # rc97-2398-cmp-2 regenerate 4 (2026-12-06): press at host 808503.43, Pause at 808530.135776, timed's settimeofday step of
    # −58.122 ms at 07:28:11.903 (about host 808522.65), the five JPEGs 33–95 ms after the Pause.
    PRESS, PAUSE, STEP_AT, DELTA = 808503.43, 808530.135776, 808522.65, -0.058122039
    TRUE = [808530.135776 + x for x in (0.033, 0.056, 0.070, 0.082, 0.095)]

    def rig(self):
        pre = [(h, O) for h, _ in every(self.PRESS - 5, self.STEP_AT, O) if h < self.STEP_AT]
        post = [(h, O + self.DELTA) for h, _ in every(pre[-1][0] + 0.25, self.PAUSE + 1, O)]
        return clock_with(pre + post), [h + O + self.DELTA for h in self.TRUE]

    def test_rc97_regen4_is_all_in_the_pause(self):
        c, walls = self.rig()
        self.assertEqual(len(c.steps), 1); self.assertAlmostEqual(c.steps[0]["delta_ms"], -58.122, places=2)
        made, n, unc = rc.classify(walls, c, self.PAUSE, None)
        self.assertEqual((n["playing"], n["pause"], n["after"], unc), (0, 5, 0, []))
        for got, want in zip(made, self.TRUE): self.assertAlmostEqual(got, want, places=4)

    def test_the_old_single_offset_put_two_before_the_pause(self):
        # What rc-soak.py did until 2026-12-06: one offset, taken at the press. Kept as the reason for the clock map.
        c, walls = self.rig()
        old = [w - O for w in walls]
        self.assertEqual(sum(1 for h in old if h < self.PAUSE), 2)

    def test_forward_step_between_press_and_pause(self):
        pre = every(self.PRESS, self.STEP_AT, O); post = [(h + 0.25, O + 0.145) for h, _ in every(self.STEP_AT, self.PAUSE + 1, O)]
        c = clock_with(pre + post)
        made, n, unc = rc.classify([h + O + 0.145 for h in self.TRUE], c, self.PAUSE, None)
        self.assertEqual((n["playing"], n["pause"], unc), (0, 5, []))

    def test_a_real_one_while_playing_is_still_caught(self):
        c, walls = self.rig()
        early = self.PRESS + 2.0   # before the step: old offset
        made, n, unc = rc.classify(walls + [early + O], c, self.PAUSE, None)
        self.assertEqual((n["playing"], n["pause"], unc), (1, 5, []))

    def test_step_beside_the_pause_is_unclassifiable_not_playing(self):
        # Samples 0.25 s apart straddle both the step and the Pause: a JPEG written right after the Pause could be either side.
        c = clock_with([(100.0, O), (100.25, O - 0.1)])
        made, n, unc = rc.classify([100.20 + O - 0.1], c, 100.15, None)
        self.assertEqual(n["playing"], 0); self.assertEqual(n["pause"], 0)
        self.assertEqual(len(unc), 1); self.assertEqual(len(unc[0]), 2)

    def test_ambiguous_but_same_side_is_classified(self):
        c = clock_with([(100.0, O), (100.25, O - 0.1)])
        made, n, unc = rc.classify([100.20 + O - 0.1], c, 100.05, None)
        self.assertEqual((n["pause"], unc), (1, []))

    def test_after_play(self):
        c = clock_with(every(100.0, 110.0, O))
        made, n, unc = rc.classify([105.0 + O, 108.0 + O], c, 104.0, 107.0)
        self.assertEqual((n["pause"], n["after"]), (1, 1))

    def test_no_pause_seen_is_playing(self):
        c = clock_with(every(100.0, 110.0, O))
        made, n, unc = rc.classify([105.0 + O], c, None, None)
        self.assertEqual(n["playing"], 1)


class Remade(unittest.TestCase):
    def test_changed_mtime_counts_even_when_older_than_the_press(self):
        press = 1000.0
        before = {"1.jpg": 900.0, "2.jpg": 901.0, "3.jpg": 902.0}
        cur = {"1.jpg": press - 0.03, "2.jpg": 901.0}   # 1 remade, dated before the press by a backward step; 2 untouched; 3 gone
        kept, new = rc.remade(before, cur)
        self.assertEqual((kept, new), (1, [press - 0.03]))


class Report(unittest.TestCase):
    def meta(self, **r):
        base = dict(n=1, wall="2026-12-06T07:27:53", ax="ok", ax_rc=0, app_n=5, removed=5, host=100.0, pause_host=120.0,
                    next_play_host=None, made=[120.03, 120.05, 120.07, 120.08, 120.09], made_while_playing=0, made_in_pause=5,
                    finished_after_play=0, first_after_pause_s=0.03)
        base.update(r)
        return dict(markers_expected=5, markers_loaded=5, markers_slot=True, regens=[base], latedrop=[], clock_steps=[])

    def run_report(self, meta):
        total = collections.Counter(); out = io.StringIO()
        with contextlib.redirect_stdout(out): ok = rep.markers_report(meta, {"holds": []}, total)
        return ok, total, out.getvalue()

    def test_unclassifiable_counts_as_remade_and_is_flagged(self):
        m = self.meta(made=[120.07, 120.08, 120.09], made_in_pause=3, unclassifiable=2,
                      unclassifiable_candidates=[[119.99, 120.04], [119.99, 120.05]], clock_steps=[dict(delta_ms=-100.0)])
        ok, total, text = self.run_report(m)
        self.assertTrue(ok)
        self.assertEqual(total["markers thumbnails unclassifiable (clock step)"], 2)
        self.assertEqual(total["markers thumbnails made while playing"], 0)
        self.assertEqual(total["markers thumbnails remade"], 5)
        self.assertIn("?? 2 UNCLASSIFIABLE", text); self.assertIn("clock stepped -100.0 ms", text)

    def test_made_while_playing_still_fails(self):
        ok, total, text = self.run_report(self.meta(made_while_playing=1, made_in_pause=4))
        self.assertFalse(ok); self.assertIn("!!", text)

    def test_old_record_without_the_new_fields(self):
        m = self.meta(); del m["clock_steps"]
        ok, total, text = self.run_report(m)
        self.assertTrue(ok); self.assertIn("clock steps (wall against host): not recorded", text)


if __name__ == "__main__":
    unittest.main()
