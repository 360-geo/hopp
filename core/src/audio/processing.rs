use livekit::webrtc::native::apm::AudioProcessingModule;
use socket_lib::NoiseSuppressionLevel;

use super::denoiser::Denoiser;
use super::mixer::{MIXER_NUM_CHANNELS, MIXER_SAMPLE_RATE};

/// Starting point for echo cancellation's estimate of the delay between the
/// speakers playing audio and the mic picking it up.
const STREAM_DELAY_MS: i32 = 50;

/// How much noise each level removes at most, in dB. A cap keeps a little of
/// the original sound, so speech the model mistakes for noise gets quieter
/// instead of dropping out.
const STANDARD_ATTEN_LIM_DB: f32 = 20.0;
const HIGH_ATTEN_LIM_DB: f32 = 40.0;

/// Echo cancellation for the microphone, shared with the speaker output, which
/// feeds it what's played. Kept apart from the rest of the processing so the
/// output callback never waits on noise suppression.
pub struct CaptureProcessing {
    echo: AudioProcessingModule,
}

impl Default for CaptureProcessing {
    fn default() -> Self {
        Self::new()
    }
}

impl CaptureProcessing {
    pub fn new() -> Self {
        let mut echo = AudioProcessingModule::new(true, false, false, false);
        if let Err(e) = echo.set_stream_delay_ms(STREAM_DELAY_MS) {
            log::warn!("CaptureProcessing: failed to set stream delay: {e:?}");
        }
        Self { echo }
    }

    /// Feeds one 10 ms mono frame of what the speakers play, for echo cancellation.
    pub fn process_reverse(&mut self, played: &[i16]) {
        let mut played = played.to_vec();
        let _ = self.echo.process_reverse_stream(
            &mut played,
            MIXER_SAMPLE_RATE as i32,
            MIXER_NUM_CHANNELS as i32,
        );
    }

    /// Removes the speakers' sound from one 10 ms mono mic frame, in place.
    pub fn cancel_echo(&mut self, frame: &mut [i16]) {
        let _ =
            self.echo
                .process_stream(frame, MIXER_SAMPLE_RATE as i32, MIXER_NUM_CHANNELS as i32);
    }
}

/// The rest of the microphone processing, after echo cancellation, in
/// WebRTC's order: noise suppression, then automatic gain. Gain control caps
/// its gain so the noise floor stays low, so it has to measure the cleaned-up
/// signal or it holds speech down.
///
/// Noise suppression is DeepFilterNet (`Standard` and `High` differ in how
/// much noise they may remove), or WebRTC's own suppressor if the model
/// couldn't load. The level can change mid-call.
pub struct CaptureCleanup {
    denoiser: Option<Denoiser>,
    fallback_noise_suppression: AudioProcessingModule,
    gain: AudioProcessingModule,
}

impl Default for CaptureCleanup {
    fn default() -> Self {
        Self::new()
    }
}

impl CaptureCleanup {
    pub fn new() -> Self {
        let denoiser = match Denoiser::new() {
            Ok(denoiser) => Some(denoiser),
            Err(e) => {
                log::error!("DeepFilterNet unavailable, using WebRTC noise suppression: {e}");
                None
            }
        };
        Self::with_denoiser(denoiser)
    }

    fn with_denoiser(denoiser: Option<Denoiser>) -> Self {
        Self {
            denoiser,
            fallback_noise_suppression: AudioProcessingModule::new(false, false, false, true),
            gain: AudioProcessingModule::new(false, true, false, false),
        }
    }

    /// Processes one 10 ms mono frame at `MIXER_SAMPLE_RATE`, after echo
    /// cancellation, in place.
    pub fn process(&mut self, frame: &mut [i16], level: NoiseSuppressionLevel) {
        let atten_lim_db = match level {
            NoiseSuppressionLevel::Off => None,
            NoiseSuppressionLevel::Standard => Some(STANDARD_ATTEN_LIM_DB),
            NoiseSuppressionLevel::High => Some(HIGH_ATTEN_LIM_DB),
        };
        if let Some(atten_lim_db) = atten_lim_db {
            match self.denoiser.as_mut() {
                Some(denoiser) => denoiser.process(frame, atten_lim_db),
                None => {
                    let _ = self.fallback_noise_suppression.process_stream(
                        frame,
                        MIXER_SAMPLE_RATE as i32,
                        MIXER_NUM_CHANNELS as i32,
                    );
                }
            }
        }
        let _ =
            self.gain
                .process_stream(frame, MIXER_SAMPLE_RATE as i32, MIXER_NUM_CHANNELS as i32);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FRAME_LEN: usize = (MIXER_SAMPLE_RATE / 100) as usize;

    /// Quiet voice-like audio (about -35 dBFS while voiced) in steady background
    /// noise (about -48 dBFS), as from a headset mic in a normal room. Returns
    /// the frames and which ones are voiced. The voice is a harmonic series
    /// gliding 120-220 Hz, voiced 300 ms out of every 500 ms.
    fn quiet_voice_in_noise(frame_count: usize) -> (Vec<Vec<i16>>, Vec<bool>) {
        use std::f64::consts::PI;
        let rate = MIXER_SAMPLE_RATE as f64;
        let voice_amp = 10f64.powf(-35.0 / 20.0) * i16::MAX as f64 * 2f64.sqrt() / 1.3;
        let noise_amp = 10f64.powf(-48.0 / 20.0) * i16::MAX as f64 * 3f64.sqrt();
        let mut phase = 0f64;
        let mut state: u32 = 0x1234_5678;
        let mut frames = Vec::with_capacity(frame_count);
        let mut voiced = Vec::with_capacity(frame_count);
        for frame_index in 0..frame_count {
            let is_voiced = frame_index % 50 < 30;
            voiced.push(is_voiced);
            frames.push(
                (0..FRAME_LEN)
                    .map(|i| {
                        let t = (frame_index * FRAME_LEN + i) as f64 / rate;
                        let pitch = 170.0 + 50.0 * (2.0 * PI * 3.0 * t).sin();
                        phase += 2.0 * PI * pitch / rate;
                        let voice = if is_voiced {
                            (1..=10)
                                .map(|h| (phase * h as f64).sin() / h as f64)
                                .sum::<f64>()
                        } else {
                            0.0
                        };
                        state ^= state << 13;
                        state ^= state >> 17;
                        state ^= state << 5;
                        let noise = state as f64 / u32::MAX as f64 * 2.0 - 1.0;
                        (voice * voice_amp + noise * noise_amp) as i16
                    })
                    .collect(),
            );
        }
        (frames, voiced)
    }

    fn level_dbfs<'a>(frames: impl Iterator<Item = &'a Vec<i16>>) -> f64 {
        let (sum, count) = frames.flatten().fold((0f64, 0usize), |(sum, count), &s| {
            (sum + (s as f64).powi(2), count + 1)
        });
        10.0 * (sum / count.max(1) as f64 / (i16::MAX as f64).powi(2))
            .max(1e-12)
            .log10()
    }

    /// Speech and pause levels over the second half, once gain control has settled.
    fn speech_and_pause_dbfs(frames: &[Vec<i16>], voiced: &[bool]) -> (f64, f64) {
        let half = frames.len() / 2;
        let pick = |want_voiced: bool| {
            frames[half..]
                .iter()
                .zip(&voiced[half..])
                .filter(move |(_, &is_voiced)| is_voiced == want_voiced)
                .map(|(frame, _)| frame)
        };
        (level_dbfs(pick(true)), level_dbfs(pick(false)))
    }

    /// Runs a real microphone recording through the processing after echo
    /// cancellation at each level, as the other side would hear it, and writes
    /// the results as WAV files. Needs a 48 kHz mono 16-bit WAV:
    /// HOPP_TEST_RECORDING_WAV=... HOPP_TEST_OUT_DIR=... cargo test -- --ignored
    #[test]
    #[ignore]
    fn process_a_recording() {
        let wav = std::fs::read(
            std::env::var("HOPP_TEST_RECORDING_WAV").expect("HOPP_TEST_RECORDING_WAV"),
        )
        .unwrap();
        let out_dir = std::path::PathBuf::from(
            std::env::var("HOPP_TEST_OUT_DIR").expect("HOPP_TEST_OUT_DIR"),
        );
        let data = wav.windows(4).position(|w| w == b"data").unwrap() + 8;
        let input: Vec<Vec<i16>> = wav[data..]
            .chunks_exact(2)
            .map(|b| i16::from_le_bytes([b[0], b[1]]))
            .collect::<Vec<_>>()
            .chunks_exact(FRAME_LEN)
            .map(<[i16]>::to_vec)
            .collect();
        std::fs::create_dir_all(&out_dir).unwrap();
        for (name, level) in [
            ("off", NoiseSuppressionLevel::Off),
            ("standard", NoiseSuppressionLevel::Standard),
            ("high", NoiseSuppressionLevel::High),
        ] {
            let mut cleanup = CaptureCleanup::new();
            let mut output = input.clone();
            for frame in &mut output {
                cleanup.process(frame, level);
            }
            let samples: Vec<u8> = output
                .iter()
                .flatten()
                .flat_map(|s| s.to_le_bytes())
                .collect();
            let mut file = Vec::with_capacity(44 + samples.len());
            file.extend_from_slice(b"RIFF");
            file.extend_from_slice(&(36 + samples.len() as u32).to_le_bytes());
            file.extend_from_slice(b"WAVEfmt ");
            file.extend_from_slice(&16u32.to_le_bytes());
            file.extend_from_slice(&1u16.to_le_bytes());
            file.extend_from_slice(&1u16.to_le_bytes());
            file.extend_from_slice(&MIXER_SAMPLE_RATE.to_le_bytes());
            file.extend_from_slice(&(MIXER_SAMPLE_RATE * 2).to_le_bytes());
            file.extend_from_slice(&2u16.to_le_bytes());
            file.extend_from_slice(&16u16.to_le_bytes());
            file.extend_from_slice(b"data");
            file.extend_from_slice(&(samples.len() as u32).to_le_bytes());
            file.extend_from_slice(&samples);
            std::fs::write(out_dir.join(format!("{name}.wav")), file).unwrap();
            println!("{name}: {:.1} dBFS overall", level_dbfs(output.iter()));
        }
    }

    #[test]
    fn noise_suppression_lets_gain_control_lift_quiet_speech() {
        let (input, voiced) = quiet_voice_in_noise(1000);
        // WebRTC's suppressor, deterministic; DeepFilterNet has its own tests.
        let mut with_suppression = CaptureCleanup::with_denoiser(None);
        let mut without = CaptureCleanup::with_denoiser(None);
        let mut suppressed = input.clone();
        let mut plain = input;
        for (suppressed, plain) in suppressed.iter_mut().zip(plain.iter_mut()) {
            with_suppression.process(suppressed, NoiseSuppressionLevel::Standard);
            without.process(plain, NoiseSuppressionLevel::Off);
        }

        let (speech_on, pause_on) = speech_and_pause_dbfs(&suppressed, &voiced);
        let (speech_off, pause_off) = speech_and_pause_dbfs(&plain, &voiced);
        // Measured: speech -22.8 vs -33.7 dBFS; speech-to-pause 11.6 vs 12.1 dB.
        assert!(
            speech_on >= speech_off + 6.0,
            "expected noise suppression to let speech be lifted by at least 6 dB: \
             {speech_on:.1} vs {speech_off:.1} dBFS"
        );
        assert!(
            speech_on - pause_on >= speech_off - pause_off - 2.0,
            "expected speech to stand out from the pauses about as much: \
             {:.1} vs {:.1} dB",
            speech_on - pause_on,
            speech_off - pause_off
        );
    }
}
