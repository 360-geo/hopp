//! Keeps DeepFilterNet from taking the edges off words.
//!
//! On a forceful word or a sharp consonant (t, k, s, p) the model sometimes
//! turns a single 10-40 ms slice down by about 10 dB, in the middle of speech
//! it otherwise lets through: it mistakes the consonant for a key press. That
//! sounds like the top of the word is cut off. Tuple doesn't do that.
//!
//! In practice it hits the loudest 40-50 ms of a syllable: the model lets the
//! quieter sound around it through, and turns the peak down.
//!
//! So while someone is talking, a slice may not drop more than `MAX_DIP_DB`
//! below the best the model let through in the last `HOLD_FRAMES`; the rest is
//! made up with the original sound. A key press more than that long after
//! speech is still removed in full.
//!
//! The start of a word after a pause has no "just before" yet. But the model
//! lags 30 ms behind, so the next 30 ms of input are already known: sound that
//! is still going after 40 ms is not a key press (those last ~20 ms), so for the
//! first `ONSET_FRAMES` of it the model may take off at most `ONSET_MAX_DIP_DB`.

use std::collections::VecDeque;

/// DeepFilterNet's output lags its input by exactly this many 10 ms frames
/// (1440 samples at 48 kHz: its STFT overlap plus two frames of lookahead).
pub const MODEL_DELAY_FRAMES: usize = 3;

/// How far a slice may drop below the level the model kept speech at.
const MAX_DIP_DB: f32 = 3.0;
/// How far back the model's handling of speech counts (150 ms).
const HOLD_FRAMES: usize = 15;
/// What a frame without speech adds to the hold window.
const NO_SPEECH_DB: f32 = -60.0;
/// How long the start of a word is protected (60 ms), and how much it may lose.
const ONSET_FRAMES: usize = 6;
const ONSET_MAX_DIP_DB: f32 = 6.0;
/// Slices must be this loud, and this far above the background, to count as speech.
const SPEECH_FLOOR_DBFS: f32 = -50.0;
const SPEECH_ABOVE_NOISE_DB: f32 = 12.0;
/// The noise estimate drops at once and rises at most this much per frame (10 dB/s).
const NOISE_RISE_DB_PER_FRAME: f32 = 0.1;

pub struct SpeechHold {
    /// The last frames that went into the model, to line up with what comes out.
    inputs: VecDeque<Vec<f32>>,
    noise_floor_dbfs: f32,
    /// What the model did to each of the last `HOLD_FRAMES` frames, in dB
    /// (0 = untouched), or `NO_SPEECH_DB` where there was no speech.
    recent_gains_db: VecDeque<f32>,
    /// How many frames in a row have had speech, up to the one being output.
    speech_run: usize,
    /// Slices raised so far, for the logs.
    pub raised_frames: u64,
}

fn dbfs(frame: &[f32]) -> f32 {
    let energy = frame.iter().map(|&s| s * s).sum::<f32>() / frame.len().max(1) as f32;
    10.0 * energy.max(1e-12).log10()
}

impl SpeechHold {
    pub fn new(frame_len: usize) -> Self {
        Self {
            inputs: (0..MODEL_DELAY_FRAMES)
                .map(|_| vec![0.0; frame_len])
                .collect(),
            noise_floor_dbfs: -60.0,
            recent_gains_db: VecDeque::with_capacity(HOLD_FRAMES + 1),
            speech_run: 0,
            raised_frames: 0,
        }
    }

    /// `input` is the frame that just went into the model and `output` what
    /// came out, which belongs to the input `MODEL_DELAY_FRAMES` frames ago.
    /// Raises `output` in place when it dips in the middle of speech.
    pub fn apply(&mut self, input: &[f32], output: &mut [f32]) {
        self.inputs.push_back(input.to_vec());
        let Some(original) = self.inputs.pop_front() else {
            return;
        };
        if original.len() != output.len() {
            return;
        }

        let input_dbfs = dbfs(&original);
        self.noise_floor_dbfs = input_dbfs.min(self.noise_floor_dbfs + NOISE_RISE_DB_PER_FRAME);
        let speech =
            input_dbfs >= SPEECH_FLOOR_DBFS.max(self.noise_floor_dbfs + SPEECH_ABOVE_NOISE_DB);
        let gain_db = (dbfs(output) - input_dbfs).min(0.0);
        // The best the model did with speech just before this frame.
        let held_db = self
            .recent_gains_db
            .iter()
            .copied()
            .fold(NO_SPEECH_DB, f32::max);
        // The model's own gain goes into the window, not a raised one: only
        // speech the model let through keeps the hold up.
        self.recent_gains_db
            .push_back(if speech { gain_db } else { NO_SPEECH_DB });
        if self.recent_gains_db.len() > HOLD_FRAMES {
            self.recent_gains_db.pop_front();
        }
        self.speech_run = if speech { self.speech_run + 1 } else { 0 };
        // Sound that goes on through the next 30 ms of input is a word, not a key press.
        let threshold = SPEECH_FLOOR_DBFS.max(self.noise_floor_dbfs + SPEECH_ABOVE_NOISE_DB);
        let word_starting = self.speech_run <= ONSET_FRAMES
            && self.inputs.iter().all(|frame| dbfs(frame) >= threshold);
        let mut target_db = held_db - MAX_DIP_DB;
        if word_starting {
            target_db = target_db.max(-ONSET_MAX_DIP_DB);
        }
        if !speech || gain_db >= target_db {
            return;
        }
        // Treating the output as a quieter copy of the original, mixing in a
        // share `b` of the original brings it from gain `g` to the target `t`.
        let g = 10f32.powf(gain_db / 20.0);
        let t = 10f32.powf(target_db / 20.0);
        let b = ((t - g) / (1.0 - g)).clamp(0.0, 1.0);
        for (out, &orig) in output.iter_mut().zip(&original) {
            *out += b * (orig - *out);
        }
        self.raised_frames += 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FRAME_LEN: usize = 480;

    /// Noise-like frames at `dbfs` RMS (xorshift32), standing in for speech.
    fn frames(count: usize, dbfs: f32, seed: u32) -> Vec<Vec<f32>> {
        let amplitude = 10f32.powf(dbfs / 20.0) * 3f32.sqrt();
        let mut state = seed;
        (0..count)
            .map(|_| {
                (0..FRAME_LEN)
                    .map(|_| {
                        state ^= state << 13;
                        state ^= state >> 17;
                        state ^= state << 5;
                        (state as f32 / u32::MAX as f32 * 2.0 - 1.0) * amplitude
                    })
                    .collect()
            })
            .collect()
    }

    /// Runs `input` through a fake model that applies `gain_db[i]` to frame
    /// `i` with the model's delay, then the hold. Returns the output gain per
    /// input frame.
    fn run(input: &[Vec<f32>], gain_db: impl Fn(usize) -> f32) -> Vec<f32> {
        let mut hold = SpeechHold::new(FRAME_LEN);
        let silence = vec![0.0; FRAME_LEN];
        let mut gains = Vec::new();
        for i in 0..input.len() + MODEL_DELAY_FRAMES {
            let current = input.get(i).unwrap_or(&silence);
            let mut output = match i.checked_sub(MODEL_DELAY_FRAMES) {
                Some(j) => {
                    let scale = 10f32.powf(gain_db(j) / 20.0);
                    input[j].iter().map(|s| s * scale).collect()
                }
                None => silence.clone(),
            };
            hold.apply(current, &mut output);
            if let Some(j) = i.checked_sub(MODEL_DELAY_FRAMES) {
                gains.push(dbfs(&output) - dbfs(&input[j]));
            }
        }
        gains
    }

    #[test]
    fn fills_a_short_dip_in_speech() {
        let mut input = frames(60, -70.0, 1);
        input.extend(frames(100, -25.0, 2));
        // The model lets speech through at -1 dB, but cuts frames 100-101 by 11 dB.
        let gains = run(&input, |i| if i == 100 || i == 101 { -12.0 } else { -1.0 });
        assert!(
            gains[100] > -4.5 && gains[101] > -4.5,
            "dip kept: {:?}",
            &gains[98..104]
        );
        assert!((gains[110] + 1.0).abs() < 0.1, "speech elsewhere changed");
    }

    #[test]
    fn leaves_typing_in_pauses_suppressed() {
        // Speech, then 500 ms of quiet, then a loud click the model removes.
        let mut input = frames(60, -25.0, 3);
        input.extend(frames(50, -70.0, 4));
        input.extend(frames(3, -20.0, 5));
        input.extend(frames(20, -70.0, 6));
        let gains = run(
            &input,
            |i| if (110..113).contains(&i) { -30.0 } else { -1.0 },
        );
        assert!(
            gains[110..113].iter().all(|&g| g < -29.0),
            "click raised: {:?}",
            &gains[110..113]
        );
    }

    #[test]
    fn leaves_quiet_frames_alone() {
        let input = frames(100, -70.0, 7);
        let gains = run(&input, |_| -20.0);
        assert!(gains.iter().all(|&g| (g + 20.0).abs() < 0.1));
    }

    #[test]
    fn stops_holding_when_the_model_keeps_turning_it_down() {
        // The model passes speech, then turns everything down for 600 ms: the
        // hold covers 150 ms, then lets the model have its way.
        let input = frames(100, -25.0, 8);
        let gains = run(&input, |i| if i >= 40 { -20.0 } else { -1.0 });
        assert!(gains[45] > -4.5, "start of the dip not held: {}", gains[45]);
        assert!(gains[70] < -19.0, "held too long: {}", gains[70]);
    }

    #[test]
    fn protects_the_start_of_a_word_but_not_a_key_press() {
        // Pause, a word the model turns down 12 dB at the start, pause, then a
        // 20 ms key press it removes.
        let mut input = frames(50, -70.0, 9);
        input.extend(frames(40, -25.0, 10));
        input.extend(frames(50, -70.0, 11));
        input.extend(frames(2, -20.0, 12));
        input.extend(frames(30, -70.0, 13));
        let gains = run(&input, |i| match i {
            50..=55 => -12.0,
            140..=141 => -30.0,
            _ => -1.0,
        });
        assert!(
            gains[50..56].iter().all(|&g| g > -7.0),
            "word start cut: {:?}",
            &gains[50..56]
        );
        assert!(
            gains[140..142].iter().all(|&g| g < -29.0),
            "key press raised: {:?}",
            &gains[140..142]
        );
    }
}
