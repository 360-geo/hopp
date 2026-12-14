//! Automatic microphone level: a digital gain on the audio Hopp sends, so
//! speech reaches the other side at a steady level whatever the macOS input
//! volume is. It never moves that volume: the input volume stays put after a
//! call, other apps (Teams, Zoom) adjust it too, and on AirPods it barely
//! changes the level, so a controller driving it could leave a call quiet.
//!
//! It judges the microphone after echo cancellation and noise suppression and
//! before its own gain, so it never measures itself. The other side's voice
//! from the speakers, typing and breathing don't count as speech, and frames
//! while the speakers play the other side are skipped. It decides per amount
//! of speech, not per amount of time, so pauses change nothing.
//!
//! Each call, and each microphone switch, starts by settling: every second of
//! speech it sets the gain from all speech so far, for five seconds. After
//! that it follows slowly. A limiter keeps boosted speech from clipping.

use std::fmt;

/// Speech level to aim for: the median RMS of 10 ms speech frames.
const TARGET_DBFS: f32 = -24.0;
const MIN_GAIN_DB: f32 = -12.0;
const MAX_GAIN_DB: f32 = 20.0;
/// With noise suppression off, the background isn't boosted above this.
const MAX_NOISE_AFTER_GAIN_DBFS: f32 = -50.0;
/// A frame is speech when it would be at least this loud after the gain, and
/// this far above the background (which matters when noise suppression is off).
const SPEECH_FLOOR_DBFS: f32 = -45.0;
const SPEECH_ABOVE_NOISE_DB: f32 = 12.0;
/// How fast the background estimate may rise per frame (1 dB/s). It falls at once.
const NOISE_RISE_DB_PER_FRAME: f32 = 0.01;
/// Settling lasts this much speech (5 s) and decides after every window (1 s).
const SETTLING_SPEECH_FRAMES: usize = 500;
const SETTLING_WINDOW: usize = 100;
/// The most one settling decision raises the gain: a few loud-ish first
/// words, then quiet ones, shouldn't boost by 20 dB at once.
const MAX_SETTLING_RISE_DB: f32 = 10.0;
/// Settling leaves the gain alone for smaller changes than this.
const MIN_SETTLING_CHANGE_DB: f32 = 0.5;
/// After settling: decide per 5 s of speech, moving half of the error, at
/// most this far, when speech is more than the deadband off.
const STEADY_WINDOW: usize = 500;
const STEADY_DEADBAND_DB: f32 = 2.0;
const STEADY_MAX_STEP_DB: f32 = 2.0;
/// Speech this far off the target means something changed (another seat,
/// another app moved the input volume), so it settles again.
const RESETTLE_ERROR_DB: f32 = 12.0;
/// How fast the applied gain follows a decision, per 10 ms frame.
const SETTLING_RAMP_DB_PER_FRAME: f32 = 1.0;
const STEADY_RAMP_DB_PER_FRAME: f32 = 0.05;
/// Frames ignored after the microphone switches, while the new one starts.
const FRAMES_SKIPPED_AFTER_SWITCH: usize = 50;
/// The limiter keeps samples under -3 dBFS and lets go over 80 ms.
const LIMIT_LEVEL: f32 = 23_197.0;
const LIMITER_RELEASE_SAMPLES: f32 = 0.08 * 48_000.0;
/// A raw sample this close to full scale counts as clipping.
const CLIP_LEVEL: u16 = 32_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GainReason {
    /// Finding the level at the start of a call, after a switch or a big change.
    Settling,
    /// Speech drifted off the target.
    Correcting,
}

impl fmt::Display for GainReason {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            GainReason::Settling => "settling",
            GainReason::Correcting => "correcting",
        })
    }
}

/// A new gain, with why, for the log.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GainChange {
    pub gain_db: f32,
    /// Median speech level before the gain that led to it.
    pub speech_dbfs: f32,
    pub reason: GainReason,
}

pub struct AutoGain {
    /// The gain decided on.
    gain_db: f32,
    /// The gain applied now, ramping towards `gain_db`.
    applied_db: f32,
    limiter_gain: f32,
    noise_dbfs: Option<f32>,
    settling: bool,
    /// Speech since settling (re)started.
    settling_dbfs: Vec<f32>,
    /// Speech since the last steady decision.
    window_dbfs: Vec<f32>,
    frames_to_skip: usize,
    scratch: Vec<f32>,
}

impl Default for AutoGain {
    fn default() -> Self {
        Self {
            gain_db: 0.0,
            applied_db: 0.0,
            limiter_gain: 1.0,
            noise_dbfs: None,
            settling: true,
            settling_dbfs: Vec::new(),
            window_dbfs: Vec::new(),
            frames_to_skip: 0,
            scratch: Vec::new(),
        }
    }
}

fn frame_dbfs(frame: &[i16]) -> f32 {
    if frame.is_empty() {
        return f32::NEG_INFINITY;
    }
    let sum_sq: f64 = frame.iter().map(|&s| (s as f64) * (s as f64)).sum();
    let rms = (sum_sq / frame.len() as f64).sqrt() / i16::MAX as f64;
    (20.0 * rms.max(1e-9).log10()) as f32
}

fn db_to_gain(db: f32) -> f32 {
    10f32.powf(db / 20.0)
}

/// Whether a raw (unprocessed) microphone frame hits full scale.
pub fn is_clipped(raw: &[i16]) -> bool {
    raw.iter().any(|&s| s.unsigned_abs() >= CLIP_LEVEL)
}

fn median(values: &mut [f32]) -> f32 {
    values.sort_by(f32::total_cmp);
    values[values.len() / 2]
}

impl AutoGain {
    /// The gain applied now, in dB.
    pub fn applied_db(&self) -> f32 {
        self.applied_db
    }

    /// Takes one 10 ms microphone frame after echo cancellation and noise
    /// suppression, before the gain, and whether the speakers were just
    /// playing the other side. Returns the new gain when it changes.
    pub fn measure(
        &mut self,
        frame: &[i16],
        far_end_active: bool,
        suppressing_noise: bool,
    ) -> Option<GainChange> {
        if self.frames_to_skip > 0 {
            self.frames_to_skip -= 1;
            return None;
        }

        let dbfs = frame_dbfs(frame);
        let noise = match self.noise_dbfs {
            Some(noise) => (noise + NOISE_RISE_DB_PER_FRAME).min(dbfs),
            None => dbfs,
        };
        self.noise_dbfs = Some(noise);
        let floor = SPEECH_FLOOR_DBFS - self.gain_db.max(0.0);
        if far_end_active || dbfs < floor.max(noise + SPEECH_ABOVE_NOISE_DB) {
            return None;
        }
        let max_gain = if suppressing_noise {
            MAX_GAIN_DB
        } else {
            MAX_GAIN_DB.min((MAX_NOISE_AFTER_GAIN_DBFS - noise).max(0.0))
        };

        if self.settling {
            self.settling_dbfs.push(dbfs);
            if self.settling_dbfs.len() % SETTLING_WINDOW != 0 {
                return None;
            }
            let speech_dbfs = median(&mut self.settling_dbfs);
            if self.settling_dbfs.len() >= SETTLING_SPEECH_FRAMES {
                self.settling = false;
                self.settling_dbfs.clear();
            }
            return self.settle_to(speech_dbfs, max_gain);
        }

        self.window_dbfs.push(dbfs);
        if self.window_dbfs.len() < STEADY_WINDOW {
            return None;
        }
        let speech_dbfs = median(&mut self.window_dbfs);
        self.window_dbfs.clear();
        let error = TARGET_DBFS - (speech_dbfs + self.gain_db);
        if error.abs() >= RESETTLE_ERROR_DB {
            self.resettle();
            return self.settle_to(speech_dbfs, max_gain);
        }
        if error.abs() <= STEADY_DEADBAND_DB {
            return None;
        }
        let gain_db = (self.gain_db + (error / 2.0).clamp(-STEADY_MAX_STEP_DB, STEADY_MAX_STEP_DB))
            .clamp(MIN_GAIN_DB, max_gain);
        if gain_db == self.gain_db {
            return None;
        }
        self.gain_db = gain_db;
        Some(GainChange {
            gain_db,
            speech_dbfs,
            reason: GainReason::Correcting,
        })
    }

    fn settle_to(&mut self, speech_dbfs: f32, max_gain: f32) -> Option<GainChange> {
        let gain_db = (TARGET_DBFS - speech_dbfs)
            .clamp(MIN_GAIN_DB, max_gain)
            .min(self.gain_db + MAX_SETTLING_RISE_DB);
        if (gain_db - self.gain_db).abs() < MIN_SETTLING_CHANGE_DB {
            return None;
        }
        self.gain_db = gain_db;
        Some(GainChange {
            gain_db,
            speech_dbfs,
            reason: GainReason::Settling,
        })
    }

    fn resettle(&mut self) {
        self.settling = true;
        self.settling_dbfs.clear();
        self.window_dbfs.clear();
    }

    /// Another microphone: its level is unknown, so settle again once it runs.
    pub fn microphone_switched(&mut self) {
        self.frames_to_skip = FRAMES_SKIPPED_AFTER_SWITCH;
        self.noise_dbfs = None;
        self.resettle();
    }

    /// Automatic level is off: back to the microphone's own level, and settle
    /// again when it comes back on.
    pub fn turn_off(&mut self) {
        self.gain_db = 0.0;
        self.resettle();
    }

    /// Applies the gain and the limiter to a frame in place, ramping smoothly
    /// from the previous frame. Returns whether the limiter held it down.
    pub fn apply(&mut self, frame: &mut [i16]) -> bool {
        if frame.is_empty() {
            return false;
        }
        let ramp = if self.settling {
            SETTLING_RAMP_DB_PER_FRAME
        } else {
            STEADY_RAMP_DB_PER_FRAME
        };
        let start = db_to_gain(self.applied_db);
        self.applied_db += (self.gain_db - self.applied_db).clamp(-ramp, ramp);
        let end = db_to_gain(self.applied_db);
        let len = frame.len() as f32;

        self.scratch.clear();
        self.scratch.extend(
            frame
                .iter()
                .enumerate()
                .map(|(i, &sample)| sample as f32 * (start + (end - start) * (i + 1) as f32 / len)),
        );

        // Without lookahead: the whole frame is at hand, so the limiter
        // reaches the gain it needs by the first sample that would go over.
        let peak = self.scratch.iter().fold(0f32, |peak, s| peak.max(s.abs()));
        let needed = if peak > LIMIT_LEVEL {
            LIMIT_LEVEL / peak
        } else {
            1.0
        };
        let from = self.limiter_gain;
        if needed < from {
            let first_over = self
                .scratch
                .iter()
                .position(|s| s.abs() * from > LIMIT_LEVEL)
                .unwrap_or(0);
            for (i, sample) in self.scratch.iter_mut().enumerate() {
                let gain = if i < first_over {
                    from + (needed - from) * (i + 1) as f32 / (first_over + 1) as f32
                } else {
                    needed
                };
                *sample *= gain;
            }
            self.limiter_gain = needed;
        } else {
            let released = from + (1.0 - from) * (1.0 - (-len / LIMITER_RELEASE_SAMPLES).exp());
            let to = released.min(needed);
            for (i, sample) in self.scratch.iter_mut().enumerate() {
                *sample *= from + (to - from) * (i + 1) as f32 / len;
            }
            self.limiter_gain = to;
        }

        for (out, sample) in frame.iter_mut().zip(&self.scratch) {
            *out = sample.round().clamp(i16::MIN as f32, i16::MAX as f32) as i16;
        }
        self.limiter_gain < 0.99
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FRAME_LEN: usize = 480;

    /// A 10 ms frame of a sine at `dbfs` RMS.
    fn tone(dbfs: f32) -> Vec<i16> {
        let amplitude = 10f32.powf(dbfs / 20.0) * std::f32::consts::SQRT_2 * i16::MAX as f32;
        (0..FRAME_LEN)
            .map(|i| (amplitude * (i as f32 * 0.13).sin()) as i16)
            .collect()
    }

    /// Feeds `speech_frames` frames of speech at `dbfs` with a background at
    /// `background_dbfs` before every fourth one, like between syllables, and
    /// returns the gain changes.
    fn speak_over(
        auto_gain: &mut AutoGain,
        dbfs: f32,
        background_dbfs: f32,
        speech_frames: usize,
        far_end_active: bool,
        suppressing_noise: bool,
    ) -> Vec<GainChange> {
        let speech = tone(dbfs);
        let gap = tone(background_dbfs);
        let mut changes = Vec::new();
        for i in 0..speech_frames {
            if i % 4 == 0 {
                changes.extend(auto_gain.measure(&gap, far_end_active, suppressing_noise));
            }
            changes.extend(auto_gain.measure(&speech, far_end_active, suppressing_noise));
        }
        changes
    }

    fn speak(auto_gain: &mut AutoGain, dbfs: f32, speech_frames: usize) -> Vec<GainChange> {
        speak_over(auto_gain, dbfs, -70.0, speech_frames, false, true)
    }

    /// An `AutoGain` past settling, with speech on target at unity gain.
    fn settled() -> AutoGain {
        let mut auto_gain = AutoGain::default();
        assert!(speak(&mut auto_gain, TARGET_DBFS, SETTLING_SPEECH_FRAMES).is_empty());
        assert!(!auto_gain.settling);
        auto_gain
    }

    fn assert_near(actual: f32, expected: f32) {
        assert!(
            (actual - expected).abs() < 0.3,
            "{actual} is not near {expected}"
        );
    }

    #[test]
    fn raises_quiet_speech_within_seconds() {
        let mut auto_gain = AutoGain::default();
        let changes = speak(&mut auto_gain, -36.0, 2 * SETTLING_WINDOW);
        assert_eq!(changes.len(), 2);
        assert_near(changes[0].gain_db, MAX_SETTLING_RISE_DB);
        assert_eq!(changes[0].reason, GainReason::Settling);
        assert_near(changes[1].gain_db, 12.0);
    }

    #[test]
    fn lowers_loud_speech_at_once() {
        let mut auto_gain = AutoGain::default();
        let changes = speak(&mut auto_gain, -14.0, SETTLING_WINDOW);
        assert_eq!(changes.len(), 1);
        assert_near(changes[0].gain_db, -10.0);
    }

    #[test]
    fn leaves_speech_near_the_target_alone() {
        let mut auto_gain = settled();
        assert!(speak(&mut auto_gain, TARGET_DBFS - 1.5, 3000).is_empty());
        assert!(speak(&mut auto_gain, TARGET_DBFS + 1.5, 3000).is_empty());
    }

    #[test]
    fn corrects_drift_without_stopping_short() {
        // The old slider control left speech 6 dB low; this gets within 2 dB.
        let mut auto_gain = settled();
        let changes = speak(&mut auto_gain, TARGET_DBFS - 6.0, 3 * STEADY_WINDOW);
        assert_eq!(changes.len(), 2);
        assert!(changes
            .iter()
            .all(|change| change.reason == GainReason::Correcting));
        let speech = frame_dbfs(&tone(TARGET_DBFS - 6.0));
        let sent = speech + auto_gain.gain_db;
        assert!(
            sent >= TARGET_DBFS - STEADY_DEADBAND_DB - 0.1,
            "sent {sent} dBFS"
        );
    }

    #[test]
    fn settles_again_after_a_big_change() {
        let mut auto_gain = settled();
        let changes = speak(&mut auto_gain, TARGET_DBFS - 16.0, STEADY_WINDOW);
        assert_eq!(changes.len(), 1);
        assert_eq!(changes[0].reason, GainReason::Settling);
        assert_near(changes[0].gain_db, MAX_SETTLING_RISE_DB);
        // Settling again: the next second of speech finishes the job.
        let changes = speak(&mut auto_gain, TARGET_DBFS - 16.0, SETTLING_WINDOW);
        assert_eq!(changes.len(), 1);
        assert_near(changes[0].gain_db, 16.0);
    }

    #[test]
    fn pauses_change_nothing() {
        let mut auto_gain = settled();
        let silence = tone(-70.0);
        assert!((0..6000).all(|_| auto_gain.measure(&silence, false, true).is_none()));
        assert!(speak(&mut auto_gain, TARGET_DBFS, 2000).is_empty());
    }

    #[test]
    fn ignores_speech_while_the_other_side_plays() {
        let mut auto_gain = AutoGain::default();
        assert!(speak_over(&mut auto_gain, -44.0, -70.0, 3000, true, true).is_empty());
        assert!(speak_over(&mut auto_gain, -10.0, -70.0, 3000, true, true).is_empty());
        assert_eq!(auto_gain.gain_db, 0.0);
    }

    #[test]
    fn ignores_steady_background_noise() {
        // Noise suppression off, a fan well above the speech floor.
        let mut auto_gain = AutoGain::default();
        let fan = tone(-38.0);
        assert!((0..6000).all(|_| auto_gain.measure(&fan, false, false).is_none()));
    }

    #[test]
    fn boosts_less_when_noise_suppression_is_off() {
        // A background at -58 dBFS may be raised to -50 dBFS: 8 dB, not 16.
        let mut auto_gain = AutoGain::default();
        speak_over(
            &mut auto_gain,
            -40.0,
            -58.0,
            2 * SETTLING_WINDOW,
            false,
            false,
        );
        assert_near(auto_gain.gain_db, 8.0);
    }

    #[test]
    fn settles_again_after_a_microphone_switch() {
        let mut auto_gain = settled();
        auto_gain.microphone_switched();
        let glitch = tone(-6.0);
        assert!((0..FRAMES_SKIPPED_AFTER_SWITCH)
            .all(|_| auto_gain.measure(&glitch, false, true).is_none()));
        let changes = speak(&mut auto_gain, -32.0, SETTLING_WINDOW);
        assert_eq!(changes.len(), 1);
        assert_eq!(changes[0].reason, GainReason::Settling);
        assert_near(changes[0].gain_db, 8.0);
    }

    #[test]
    fn turning_off_returns_to_the_microphones_own_level() {
        let mut auto_gain = AutoGain::default();
        speak(&mut auto_gain, -36.0, 2 * SETTLING_WINDOW);
        let mut frame = tone(-36.0);
        for _ in 0..20 {
            auto_gain.apply(&mut frame.clone());
        }
        assert!(auto_gain.applied_db() > 10.0);
        auto_gain.turn_off();
        for _ in 0..20 {
            auto_gain.apply(&mut frame);
            frame = tone(-36.0);
        }
        assert_eq!(auto_gain.applied_db(), 0.0);
    }

    #[test]
    fn ramps_to_the_gain_and_never_clips() {
        let mut auto_gain = AutoGain::default();
        speak(&mut auto_gain, -44.0, 2 * SETTLING_WINDOW);
        assert_near(auto_gain.gain_db, MAX_GAIN_DB);

        // Quiet speech reaches the target once the ramp is done.
        let mut frame = Vec::new();
        for _ in 0..25 {
            frame = tone(-44.0);
            assert!(!auto_gain.apply(&mut frame));
        }
        assert_near(frame_dbfs(&frame), TARGET_DBFS);

        // A shout boosted by 20 dB is held under the limit, from its first sample.
        for _ in 0..10 {
            let mut shout = tone(-6.0);
            assert!(auto_gain.apply(&mut shout));
            assert!(shout
                .iter()
                .all(|&s| (s.unsigned_abs() as f32) <= LIMIT_LEVEL + 1.0));
        }
    }

    #[test]
    fn detects_clipping_in_raw_frames() {
        assert!(is_clipped(&[0, 100, i16::MIN, 5]));
        assert!(is_clipped(&[32_500]));
        assert!(!is_clipped(&tone(-6.0)));
    }
}
