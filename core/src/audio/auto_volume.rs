//! Decides how the macOS input volume should move so speech reaches the other
//! side at a steady level, like Tuple's and Zoom's "automatically adjust
//! microphone volume". It's the only gain control: nothing digital changes the
//! level after it, so two controllers can't work against each other.
//!
//! It judges the microphone after echo cancellation and noise suppression, so
//! the other side's voice from the speakers, typing and breathing don't count
//! as speech, and it skips frames while the speakers play the other side. It
//! decides per amount of speech, not per amount of time, so pauses change
//! nothing. During the first seconds of speech in a call it steps quickly to
//! find the volume; after that it corrects slowly, and only when speech is
//! clearly off. Clipping steps down at once.

use std::fmt;

/// Speech level to aim for: the median RMS of 10 ms speech frames.
const TARGET_DBFS: f32 = -24.0;
/// A frame is speech when it's at least this loud after processing, and this
/// far above the background (which matters when noise suppression is off).
const SPEECH_FLOOR_DBFS: f32 = -45.0;
const SPEECH_ABOVE_NOISE_DB: f32 = 12.0;
/// How fast the background estimate may rise per frame (1 dB/s). It falls at once.
const NOISE_RISE_DB_PER_FRAME: f32 = 0.01;
/// The fast phase lasts this much speech: 10 s.
const SETTLING_SPEECH_FRAMES: usize = 1000;
/// Speech this far off the target means something changed (another mic,
/// another seat), so the fast phase starts again.
const RESETTLE_ERROR_DB: f32 = 12.0;
/// Step down at once when this many speech frames clip.
const CLIPPED_FRAMES_LIMIT: usize = 3;
const CLIP_STEP_DB: f32 = -3.0;
/// A raw sample this close to full scale counts as clipping.
pub const CLIP_LEVEL: u16 = 32_000;
/// Frames skipped after a step, while the new volume takes effect.
const FRAMES_SKIPPED_AFTER_STEP: usize = 20;

struct Pace {
    /// Speech frames per decision.
    window: usize,
    /// No step while speech is within this distance of the target.
    deadband_db: f32,
    max_up_db: f32,
    max_down_db: f32,
}

/// The first seconds of speech in a call: find the volume.
const SETTLING: Pace = Pace {
    window: 100,
    deadband_db: 3.0,
    max_up_db: 3.0,
    max_down_db: 4.0,
};
/// After that: hold it, correcting slowly.
const STEADY: Pace = Pace {
    window: 400,
    deadband_db: 6.0,
    max_up_db: 1.0,
    max_down_db: 2.0,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StepReason {
    /// Finding the volume at the start of a call, or after a big change.
    Settling,
    /// Speech drifted clearly off the target.
    Correcting,
    Clipping,
}

impl fmt::Display for StepReason {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            StepReason::Settling => "settling",
            StepReason::Correcting => "correcting",
            StepReason::Clipping => "clipping",
        })
    }
}

/// A requested move of the input volume, with why, for the log.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct VolumeStep {
    pub change_db: f32,
    /// Median speech level that led to it (for clipping, of the frames so far).
    pub speech_dbfs: f32,
    pub reason: StepReason,
}

#[derive(Default)]
pub struct AutoVolume {
    window_dbfs: Vec<f32>,
    clipped_frames: usize,
    noise_dbfs: Option<f32>,
    /// Speech judged since the fast phase (re)started.
    settled_speech_frames: usize,
    frames_to_skip: usize,
}

fn frame_dbfs(frame: &[i16]) -> f32 {
    if frame.is_empty() {
        return f32::NEG_INFINITY;
    }
    let sum_sq: f64 = frame.iter().map(|&s| (s as f64) * (s as f64)).sum();
    let rms = (sum_sq / frame.len() as f64).sqrt() / i16::MAX as f64;
    (20.0 * rms.max(1e-9).log10()) as f32
}

/// Whether a raw (unprocessed) microphone frame hits full scale.
pub fn is_clipped(raw: &[i16]) -> bool {
    raw.iter().any(|&s| s.unsigned_abs() >= CLIP_LEVEL)
}

fn median(values: &mut [f32]) -> f32 {
    values.sort_by(f32::total_cmp);
    values[values.len() / 2]
}

impl AutoVolume {
    /// Takes one 10 ms microphone frame after echo cancellation and noise
    /// suppression, whether the raw frame clipped, and whether the speakers
    /// were just playing the other side. Returns a volume step when one is due.
    pub fn push_frame(
        &mut self,
        processed: &[i16],
        raw_clipped: bool,
        far_end_active: bool,
    ) -> Option<VolumeStep> {
        if self.frames_to_skip > 0 {
            self.frames_to_skip -= 1;
            return None;
        }

        let dbfs = frame_dbfs(processed);
        let noise = match self.noise_dbfs {
            Some(noise) => (noise + NOISE_RISE_DB_PER_FRAME).min(dbfs),
            None => dbfs,
        };
        self.noise_dbfs = Some(noise);
        if dbfs < SPEECH_FLOOR_DBFS.max(noise + SPEECH_ABOVE_NOISE_DB) {
            return None;
        }

        if raw_clipped {
            self.clipped_frames += 1;
            if self.clipped_frames >= CLIPPED_FRAMES_LIMIT {
                let speech_dbfs = if self.window_dbfs.is_empty() {
                    dbfs
                } else {
                    median(&mut self.window_dbfs)
                };
                return Some(self.step(CLIP_STEP_DB, speech_dbfs, StepReason::Clipping));
            }
        }
        if far_end_active {
            return None;
        }

        self.window_dbfs.push(dbfs);
        let settling = self.settled_speech_frames < SETTLING_SPEECH_FRAMES;
        let pace = if settling { &SETTLING } else { &STEADY };
        if self.window_dbfs.len() < pace.window {
            return None;
        }

        let speech_dbfs = median(&mut self.window_dbfs);
        self.window_dbfs.clear();
        self.clipped_frames = 0;
        let error = TARGET_DBFS - speech_dbfs;
        let (pace, reason) = if settling {
            self.settled_speech_frames += pace.window;
            (&SETTLING, StepReason::Settling)
        } else if error.abs() >= RESETTLE_ERROR_DB {
            self.settled_speech_frames = 0;
            (&SETTLING, StepReason::Settling)
        } else {
            (&STEADY, StepReason::Correcting)
        };
        if error.abs() <= pace.deadband_db {
            return None;
        }
        let change_db = error.clamp(-pace.max_down_db, pace.max_up_db);
        Some(self.step(change_db, speech_dbfs, reason))
    }

    fn step(&mut self, change_db: f32, speech_dbfs: f32, reason: StepReason) -> VolumeStep {
        self.window_dbfs.clear();
        self.clipped_frames = 0;
        self.frames_to_skip = FRAMES_SKIPPED_AFTER_STEP;
        VolumeStep {
            change_db,
            speech_dbfs,
            reason,
        }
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

    /// Feeds `speech_frames` frames of speech at `dbfs`, with a quiet gap
    /// before every fourth one like between syllables, and returns the steps
    /// asked for.
    fn speak(
        auto_volume: &mut AutoVolume,
        dbfs: f32,
        speech_frames: usize,
        far_end_active: bool,
    ) -> Vec<VolumeStep> {
        let speech = tone(dbfs);
        let gap = tone(-70.0);
        let mut steps = Vec::new();
        for i in 0..speech_frames {
            if i % 4 == 0 {
                steps.extend(auto_volume.push_frame(&gap, false, far_end_active));
            }
            steps.extend(auto_volume.push_frame(&speech, false, far_end_active));
        }
        steps
    }

    /// Feeds `frames` frames of a steady sound at `dbfs`.
    fn hum(auto_volume: &mut AutoVolume, dbfs: f32, frames: usize) -> Vec<VolumeStep> {
        let frame = tone(dbfs);
        (0..frames)
            .filter_map(|_| auto_volume.push_frame(&frame, false, false))
            .collect()
    }

    /// An `AutoVolume` past the fast phase, with speech on target.
    fn settled() -> AutoVolume {
        let mut auto_volume = AutoVolume::default();
        assert!(speak(&mut auto_volume, TARGET_DBFS, SETTLING_SPEECH_FRAMES, false).is_empty());
        auto_volume
    }

    #[test]
    fn raises_quiet_speech_quickly_at_first() {
        let mut auto_volume = AutoVolume::default();
        let steps = speak(&mut auto_volume, -40.0, SETTLING.window, false);
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].change_db, SETTLING.max_up_db);
        assert_eq!(steps[0].reason, StepReason::Settling);
    }

    #[test]
    fn lowers_loud_speech_quickly_at_first() {
        let mut auto_volume = AutoVolume::default();
        let steps = speak(&mut auto_volume, -12.0, SETTLING.window, false);
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].change_db, -SETTLING.max_down_db);
    }

    #[test]
    fn leaves_speech_near_the_target_alone() {
        let mut auto_volume = AutoVolume::default();
        assert!(speak(&mut auto_volume, TARGET_DBFS - 2.0, 3000, false).is_empty());
    }

    #[test]
    fn pauses_change_nothing() {
        let mut auto_volume = settled();
        // A minute of silence, then speech that's on target.
        assert!(hum(&mut auto_volume, -70.0, 6000).is_empty());
        assert!(speak(&mut auto_volume, TARGET_DBFS, 2000, false).is_empty());
    }

    #[test]
    fn ignores_speech_while_the_other_side_plays() {
        let mut auto_volume = AutoVolume::default();
        assert!(speak(&mut auto_volume, -44.0, 3000, true).is_empty());
        assert!(speak(&mut auto_volume, -10.0, 3000, true).is_empty());
    }

    #[test]
    fn ignores_steady_background_noise() {
        // Noise suppression off, a fan well above the speech floor.
        let mut auto_volume = AutoVolume::default();
        assert!(hum(&mut auto_volume, -38.0, 6000).is_empty());
    }

    #[test]
    fn corrects_slowly_once_settled() {
        let mut auto_volume = settled();
        // 8 dB too quiet: outside the steady deadband, not a big change.
        let steps = speak(&mut auto_volume, TARGET_DBFS - 8.0, STEADY.window, false);
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].change_db, STEADY.max_up_db);
        assert_eq!(steps[0].reason, StepReason::Correcting);
        // The next step needs another full window of speech.
        assert!(speak(&mut auto_volume, TARGET_DBFS - 8.0, STEADY.window, false).is_empty());
    }

    #[test]
    fn tolerates_moderate_drift_once_settled() {
        let mut auto_volume = settled();
        assert!(speak(&mut auto_volume, TARGET_DBFS - 5.0, 4000, false).is_empty());
        assert!(speak(&mut auto_volume, TARGET_DBFS + 5.0, 4000, false).is_empty());
    }

    #[test]
    fn settles_again_after_a_big_change() {
        let mut auto_volume = settled();
        let steps = speak(&mut auto_volume, TARGET_DBFS - 16.0, STEADY.window, false);
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].change_db, SETTLING.max_up_db);
        assert_eq!(steps[0].reason, StepReason::Settling);
        // Back in the fast phase: the next step comes after a short window.
        let steps = speak(
            &mut auto_volume,
            TARGET_DBFS - 16.0,
            SETTLING.window + FRAMES_SKIPPED_AFTER_STEP,
            false,
        );
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].reason, StepReason::Settling);
    }

    #[test]
    fn steps_down_at_once_when_speech_clips() {
        let mut auto_volume = settled();
        let loud = vec![i16::MAX; FRAME_LEN];
        let steps: Vec<_> = (0..CLIPPED_FRAMES_LIMIT)
            .filter_map(|_| auto_volume.push_frame(&loud, true, false))
            .collect();
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].change_db, CLIP_STEP_DB);
        assert_eq!(steps[0].reason, StepReason::Clipping);
    }

    #[test]
    fn clipping_noise_that_was_removed_is_ignored() {
        // A knock on the desk clips the raw mic, but noise suppression removed it.
        let mut auto_volume = settled();
        let quiet = tone(-70.0);
        assert!((0..10)
            .filter_map(|_| auto_volume.push_frame(&quiet, true, false))
            .next()
            .is_none());
    }

    #[test]
    fn detects_clipping_in_raw_frames() {
        assert!(is_clipped(&[0, 100, i16::MIN, 5]));
        assert!(is_clipped(&[32_500]));
        assert!(!is_clipped(&tone(-6.0)));
    }
}
