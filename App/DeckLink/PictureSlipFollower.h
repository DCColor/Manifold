//
//  PictureSlipFollower.h
//  Manifold
//
//  When a live picture on SDI repeats or skips, its sound must move by the same whole card frames. The anchor loop
//  (`RenderAudioSamples`) walks there at 2 samples a call, about 17 s for a frame at 24p. This finds the slip, so the loop
//  can take it in one step, which `LiveReadOffsetFader` crossfades.
//
//  The sender's clock and the card's drift apart, so a live picture has to slip now and then. Each slip moves
//  (picture's source time − its slot) by exactly n card frames, and nothing else does: clock drift is a slow ramp, and NDI's
//  stamps wobble by one display tick, under a card frame. So a step needs the mean error of the last `kWindow` calls (0.2 s)
//  to sit n whole frames, n ≠ 0, from the smoothed error of before them, with none of them far from that mean.
//
//  Pure arithmetic, no locks and no allocation: called from the card's audio callback.
//

#ifndef PictureSlipFollower_h
#define PictureSlipFollower_h

#include <algorithm>
#include <cmath>

struct PictureSlipFollower {
    static constexpr int kWindow = 10;              // calls, at about 50 a second
    static constexpr double kFit = 0.35;            // how far from n frames the mean may sit, frames
    static constexpr double kSpread = 0.55;         // how far from the mean any one call may sit, frames
    static constexpr double kSettled = 0.5;         // the smoothed error before it, frames: past this (a stall) there is no place to step from
    static constexpr double kLargest = 0.100;       // past this it is a break, not a slip: the loop's own resync

    void reset() { m_count = 0; }

    // One call's raw error and the smoothed error before it was added. → the slip, whole frames (0 = none).
    // `before` receives the smoothed error to carry on from after the step.
    int note(double error, double smoothed, double frame, double &before) {
        if (!(frame > 0) || !std::isfinite(error) || !std::isfinite(smoothed)) { reset(); return 0; }
        const int at = m_count % kWindow;
        // The oldest entry goes. Its `smoothed` is the value from before the window that is now complete.
        m_error[at] = error; m_smoothed[at] = smoothed; m_count++;
        if (m_count < kWindow) return 0;
        before = m_smoothed[m_count % kWindow];
        if (std::fabs(before) > kSettled * frame) return 0;
        double mean = 0;
        for (double e : m_error) mean += e / kWindow;
        const double moved = (mean - before) / frame;
        const int n = (int)std::lround(moved);
        if (n == 0 || std::fabs(moved - n) > kFit || std::fabs(n * frame) > kLargest) return 0;
        for (double e : m_error) if (std::fabs(e - mean) > kSpread * frame) return 0;
        reset();
        return n;
    }

private:
    double m_error[kWindow] = {}, m_smoothed[kWindow] = {};
    int m_count = 0;
};

#endif /* PictureSlipFollower_h */
