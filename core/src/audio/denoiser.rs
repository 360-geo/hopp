//! DeepFilterNet3 noise suppression, the model Tuple uses too: it removes
//! background noise like typing, fans and voices in the room, at Hopp's full
//! 48 kHz, in the same 10 ms frames Hopp processes.
//!
//! Out of the box the model replaces any 10 ms slice it judges to be almost
//! all noise with silence. When it misjudges a soft word ending that is an
//! audible gap. Hopp always lets a little of the original sound through (the
//! level's attenuation limit) and judges fewer slices as noise, so a misjudged
//! slice dips in volume instead of dropping out.

use df::tract::{DfParams, DfTract, RuntimeParams};
use ndarray::{ArrayView2, ArrayViewMut2};
use std::sync::{mpsc, OnceLock};
use std::time::{Duration, Instant};
use thread_priority::{set_current_thread_priority, ThreadPriority};

use super::mixer::MIXER_SAMPLE_RATE;

/// Slices with a local signal-to-noise ratio below this count as pure noise
/// (the model's default is -10 dB, which also catches quiet speech).
const MIN_DB_THRESH: f32 = -15.0;
/// Slices clearer than the first would pass untouched; clearer than the
/// second, only the first of the model's two stages would run. The model's
/// estimate tops out at 35 dB, so at 35 neither shortcut is ever taken, as in
/// DeepFilterNet's own C API and in Tuple.
///
/// The crate's defaults (30 and 20 dB) must not be used: without its second
/// stage the model turns speech down by about 11 dB, and it skips that stage
/// exactly on the clearest, loudest 10-60 ms of a syllable, which sounds like
/// the top of the word is cut off.
const MAX_DB_ERB_THRESH: f32 = 35.0;
const MAX_DB_DF_THRESH: f32 = 35.0;
const TIMING_LOG_INTERVAL: Duration = Duration::from_secs(10);

/// The model, loaded once per process and shared by every call. Loading
/// takes a few hundred milliseconds, so `preload` starts it at app launch.
static ENGINE: OnceLock<Result<Engine, String>> = OnceLock::new();

/// Starts loading the model in the background so the first call doesn't wait.
pub fn preload() {
    let spawned = std::thread::Builder::new()
        .name("deepfilternet-preload".into())
        .spawn(|| {
            if let Err(e) = engine() {
                log::error!("Denoiser preload failed: {e}");
            }
        });
    if let Err(e) = spawned {
        log::error!("Failed to spawn the denoiser preload thread: {e}");
    }
}

fn engine() -> Result<Engine, String> {
    ENGINE.get_or_init(Engine::load).clone()
}

/// Handle to the thread that owns the model: `DfTract` holds `Rc`-backed
/// tract values and can't move between threads.
#[derive(Clone)]
struct Engine {
    requests: mpsc::SyncSender<Request>,
}

enum Request {
    /// Denoise one frame, removing at most `atten_lim_db`, and send it back.
    Process {
        frame: Vec<f32>,
        atten_lim_db: f32,
        reply: mpsc::SyncSender<Vec<f32>>,
    },
    /// Start a new call: forget the previous call's audio.
    Reset,
}

impl Engine {
    fn load() -> Result<Self, String> {
        let (requests, worker_rx) = mpsc::sync_channel::<Request>(1);
        let (init_tx, init_rx) = mpsc::sync_channel::<Result<(), String>>(1);

        std::thread::Builder::new()
            .name("deepfilternet".into())
            .spawn(move || {
                if let Err(e) = set_current_thread_priority(ThreadPriority::Max) {
                    log::warn!("Failed to raise the denoiser thread priority: {e}");
                }
                match init_model() {
                    Ok(model) => {
                        let _ = init_tx.send(Ok(()));
                        run_worker(model, worker_rx);
                    }
                    Err(e) => {
                        let _ = init_tx.send(Err(e));
                    }
                }
            })
            .map_err(|e| format!("Failed to spawn the denoiser thread: {e}"))?;

        init_rx
            .recv()
            .map_err(|_| "The denoiser thread exited while loading".to_string())??;
        Ok(Self { requests })
    }
}

/// DeepFilterNet3 for one call, on 10 ms mono frames at `MIXER_SAMPLE_RATE`.
/// Calls share one model, so only one `Denoiser` should process audio at a time.
pub struct Denoiser {
    engine: Engine,
    reply_tx: mpsc::SyncSender<Vec<f32>>,
    reply_rx: mpsc::Receiver<Vec<f32>>,
    frame: Vec<f32>,
}

impl Denoiser {
    /// Cheap once `preload` has finished; otherwise waits for the model to load.
    pub fn new() -> Result<Self, String> {
        let engine = engine()?;
        engine
            .requests
            .send(Request::Reset)
            .map_err(|_| "The denoiser thread is gone".to_string())?;
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        Ok(Self {
            engine,
            reply_tx,
            reply_rx,
            frame: Vec::with_capacity(FRAME_LEN),
        })
    }

    /// Denoises one 10 ms mono frame in place, removing at most
    /// `atten_lim_db` of noise. On a failure the audio passes through.
    pub fn process(&mut self, samples: &mut [i16], atten_lim_db: f32) {
        if samples.len() != FRAME_LEN {
            log::error!(
                "Denoiser: expected {FRAME_LEN} samples, got {}; passing audio through",
                samples.len()
            );
            return;
        }
        let mut frame = std::mem::take(&mut self.frame);
        frame.clear();
        frame.extend(samples.iter().map(|&s| s as f32 / i16::MAX as f32));
        let request = Request::Process {
            frame,
            atten_lim_db,
            reply: self.reply_tx.clone(),
        };
        if self.engine.requests.send(request).is_err() {
            log::error!("Denoiser thread gone; passing audio through");
            return;
        }
        match self.reply_rx.recv() {
            Ok(denoised) => {
                for (slot, &s) in samples.iter_mut().zip(&denoised) {
                    *slot = (s.clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
                }
                self.frame = denoised;
            }
            Err(_) => log::error!("Denoiser thread gone; passing audio through"),
        }
    }
}

const FRAME_LEN: usize = (MIXER_SAMPLE_RATE / 100) as usize;

fn init_model() -> Result<DfTract, String> {
    #[allow(unused_mut)]
    let (mut min_db, mut max_erb_db, mut max_df_db) =
        (MIN_DB_THRESH, MAX_DB_ERB_THRESH, MAX_DB_DF_THRESH);
    // Lets the recording tests try other thresholds: "min,erb,df" in dB.
    #[cfg(test)]
    if let Ok(thresholds) = std::env::var("HOPP_TEST_DFN_THRESHOLDS") {
        let values: Vec<f32> = thresholds
            .split(',')
            .filter_map(|v| v.parse().ok())
            .collect();
        if let [min, erb, df] = values[..] {
            (min_db, max_erb_db, max_df_db) = (min, erb, df);
        }
    }
    let params = RuntimeParams::default().with_thresholds(min_db, max_erb_db, max_df_db);
    let model = DfTract::new(DfParams::default(), &params)
        .map_err(|e| format!("Failed to load DeepFilterNet: {e:#}"))?;
    if model.sr != MIXER_SAMPLE_RATE as usize || model.hop_size != FRAME_LEN {
        return Err(format!(
            "Unexpected DeepFilterNet format: {} Hz, hop {} (want {MIXER_SAMPLE_RATE} Hz, hop {FRAME_LEN})",
            model.sr, model.hop_size
        ));
    }
    let delay_frames = (model.fft_size - model.hop_size).div_ceil(model.hop_size) + model.lookahead;
    log::info!(
        "DeepFilterNet3 loaded ({} Hz, ~{} ms delay)",
        model.sr,
        delay_frames * 10
    );
    Ok(model)
}

/// Serves requests for the lifetime of the process.
fn run_worker(model: DfTract, requests: mpsc::Receiver<Request>) {
    // An untouched copy to start each call from: the model keeps a few
    // frames of past audio, which must not leak into the next call.
    let pristine = model.clone();
    let mut model = model;
    let mut atten_lim_db = f32::NAN;
    let mut enhanced = vec![0f32; FRAME_LEN];
    let mut timer = FrameTimer::new();

    while let Ok(request) = requests.recv() {
        match request {
            Request::Reset => {
                model = pristine.clone();
                atten_lim_db = f32::NAN;
            }
            Request::Process {
                mut frame,
                atten_lim_db: wanted,
                reply,
            } => {
                if wanted != atten_lim_db {
                    model.set_atten_lim(wanted);
                    atten_lim_db = wanted;
                }
                let started = Instant::now();
                match denoise(&mut model, &frame, &mut enhanced) {
                    Ok(()) => frame.copy_from_slice(&enhanced),
                    Err(e) => log::error!("DeepFilterNet failed: {e}"),
                }
                timer.record(started.elapsed());
                // Fails only if that call's denoiser was dropped meanwhile.
                let _ = reply.send(frame);
            }
        }
    }
}

fn denoise(model: &mut DfTract, noisy: &[f32], enhanced: &mut [f32]) -> Result<(), String> {
    let noisy = ArrayView2::from_shape((1, noisy.len()), noisy).map_err(|e| e.to_string())?;
    let enhanced =
        ArrayViewMut2::from_shape((1, enhanced.len()), enhanced).map_err(|e| e.to_string())?;
    model
        .process(noisy, enhanced)
        .map(|_| ())
        .map_err(|e| format!("{e:#}"))
}

/// Logs the average and worst processing time per 10 ms frame.
struct FrameTimer {
    total: Duration,
    max: Duration,
    frames: u32,
    last_log: Instant,
}

impl FrameTimer {
    fn new() -> Self {
        Self {
            total: Duration::ZERO,
            max: Duration::ZERO,
            frames: 0,
            last_log: Instant::now(),
        }
    }

    fn record(&mut self, elapsed: Duration) {
        self.total += elapsed;
        self.max = self.max.max(elapsed);
        self.frames += 1;
        if self.last_log.elapsed() >= TIMING_LOG_INTERVAL {
            log::info!(
                "DeepFilterNet: avg {:.2} ms, max {:.2} ms per 10 ms frame",
                self.total.as_secs_f64() * 1000.0 / self.frames as f64,
                self.max.as_secs_f64() * 1000.0,
            );
            *self = Self::new();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Mutex, MutexGuard};

    /// Tests share the process-wide model, so the ones using it run one at a time.
    fn lock_engine() -> MutexGuard<'static, ()> {
        static LOCK: Mutex<()> = Mutex::new(());
        LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Deterministic white noise at about -25 dBFS, in frames (xorshift32).
    fn white_noise(frames: usize) -> Vec<Vec<i16>> {
        let mut state: u32 = 0x1234_5678;
        (0..frames)
            .map(|_| {
                (0..FRAME_LEN)
                    .map(|_| {
                        state ^= state << 13;
                        state ^= state >> 17;
                        state ^= state << 5;
                        let unit = state as f32 / u32::MAX as f32 * 2.0 - 1.0;
                        (unit * 0.1 * i16::MAX as f32) as i16
                    })
                    .collect()
            })
            .collect()
    }

    /// A voice-like harmonic series (200 Hz fundamental).
    fn voice(frames: usize) -> Vec<Vec<i16>> {
        let rate = MIXER_SAMPLE_RATE as f32;
        (0..frames * FRAME_LEN)
            .map(|i| {
                let t = i as f32 / rate;
                let voice: f32 = (1..=10)
                    .map(|h| (2.0 * std::f32::consts::PI * 200.0 * h as f32 * t).sin() / h as f32)
                    .sum();
                (voice * 0.2 * i16::MAX as f32) as i16
            })
            .collect::<Vec<_>>()
            .chunks(FRAME_LEN)
            .map(<[i16]>::to_vec)
            .collect()
    }

    fn energy(frames: &[Vec<i16>]) -> f64 {
        frames.iter().flatten().map(|&s| (s as f64).powi(2)).sum()
    }

    /// Noise reduction in dB after the first second, when the model has settled.
    fn reduction_db(atten_lim_db: f32) -> (f64, Vec<Vec<i16>>) {
        let mut denoiser = Denoiser::new().expect("model loads");
        let input = white_noise(300);
        let mut output = input.clone();
        for frame in &mut output {
            denoiser.process(frame, atten_lim_db);
        }
        let reduction = 10.0 * (energy(&input[100..]) / energy(&output[100..]).max(1.0)).log10();
        (reduction, output)
    }

    #[test]
    fn removes_noise_up_to_the_level_cap_and_never_mutes() {
        let _engine = lock_engine();
        let (high, _) = reduction_db(40.0);
        let (standard, output) = reduction_db(20.0);
        assert!(high >= 15.0, "High removed only {high:.1} dB of noise");
        assert!(
            standard >= 10.0 && standard <= 21.0,
            "Standard should remove about 20 dB at most, removed {standard:.1} dB"
        );
        // Even pure noise keeps a trace: no 10 ms slice drops to silence.
        assert!(
            output[100..]
                .iter()
                .all(|frame| frame.iter().any(|&s| s != 0)),
            "a slice went silent"
        );
    }

    /// Skipping a stage on clear speech turns it down by about 11 dB.
    #[test]
    fn runs_both_stages_however_clear_the_speech() {
        let model = init_model().expect("model loads");
        // The model's local SNR estimate ranges from -15 to 35 dB.
        for lsnr_db in [-14.9, 0.0, 20.1, 30.1, 34.9] {
            assert_eq!(
                model.apply_stages(lsnr_db),
                (true, false, true),
                "a stage is skipped at a local SNR of {lsnr_db} dB"
            );
        }
    }

    /// Speech with typing and room noise, through each level: counts speech
    /// slices that drop out and how much noise is removed, and writes the
    /// results as WAV files to listen to. Needs a 48 kHz mono 16-bit WAV of
    /// speech: HOPP_TEST_SPEECH_WAV=... HOPP_TEST_OUT_DIR=... cargo test -- --ignored
    #[test]
    #[ignore]
    fn speech_with_typing_report() {
        let _engine = lock_engine();
        let wav =
            std::fs::read(std::env::var("HOPP_TEST_SPEECH_WAV").expect("HOPP_TEST_SPEECH_WAV"))
                .unwrap();
        let out_dir = std::path::PathBuf::from(
            std::env::var("HOPP_TEST_OUT_DIR").expect("HOPP_TEST_OUT_DIR"),
        );
        let data = wav.windows(4).position(|w| w == b"data").unwrap() + 8;
        let speech: Vec<f32> = wav[data..]
            .chunks_exact(2)
            .map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / i16::MAX as f32)
            .collect();

        // Room noise around -50 dBFS and a key press every 120-280 ms: a 4 ms
        // click peaking near -18 dBFS with a short ring.
        let mut state: u32 = 0x2468_ace1;
        let mut rand = move || {
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            state as f32 / u32::MAX as f32
        };
        let mut noisy = speech.clone();
        for sample in noisy.iter_mut() {
            *sample += (rand() * 2.0 - 1.0) * 0.0055;
        }
        let mut key_at = 0usize;
        while key_at < noisy.len() {
            for k in 0..960.min(noisy.len() - key_at) {
                let decay = (-(k as f32) / 120.0).exp();
                noisy[key_at + k] += (rand() * 2.0 - 1.0) * 0.12 * decay;
            }
            key_at += 5_760 + (rand() * 7_680.0) as usize;
        }

        let to_frames = |audio: &[f32]| -> Vec<Vec<i16>> {
            audio
                .chunks_exact(FRAME_LEN)
                .map(|f| {
                    f.iter()
                        .map(|&s| (s.clamp(-1.0, 1.0) * i16::MAX as f32) as i16)
                        .collect()
                })
                .collect()
        };
        let clean = to_frames(&speech);
        let input = to_frames(&noisy);
        let frame_db = |frame: &[i16]| {
            let e: f64 =
                frame.iter().map(|&s| (s as f64).powi(2)).sum::<f64>() / frame.len() as f64;
            10.0 * (e / (i16::MAX as f64).powi(2)).max(1e-12).log10()
        };
        // DeepFilterNet's output lags its input by a few frames.
        const DELAY_FRAMES: usize = 3;

        std::fs::create_dir_all(&out_dir).unwrap();
        write_wav(&out_dir.join("input.wav"), &input);
        for (name, atten_lim_db) in [("unlimited", 100.0), ("standard", 20.0), ("high", 40.0)] {
            let mut denoiser = Denoiser::new().expect("model loads");
            let mut output = input.clone();
            for frame in &mut output {
                denoiser.process(frame, atten_lim_db);
            }
            write_wav(&out_dir.join(format!("{name}.wav")), &output);

            let mut speech_frames = 0;
            let mut dropouts = 0;
            let mut noise_in = 0.0;
            let mut noise_out = 0.0;
            for i in 0..clean.len() - DELAY_FRAMES {
                let clean_db = frame_db(&clean[i]);
                let out_db = frame_db(&output[i + DELAY_FRAMES]);
                if clean_db > -40.0 {
                    speech_frames += 1;
                    if out_db < clean_db - 20.0 {
                        dropouts += 1;
                    }
                } else if clean_db < -70.0 {
                    noise_in += 10f64.powf(frame_db(&input[i]) / 10.0);
                    noise_out += 10f64.powf(out_db / 10.0);
                }
            }
            println!(
                "{name}: {dropouts} of {speech_frames} speech slices dropped out, noise and typing {:.1} dB quieter",
                10.0 * (noise_in / noise_out.max(1e-12)).log10()
            );
        }
    }

    /// Runs a real recording through the model alone at a few settings and
    /// writes each result as WAV plus the per-frame input and output levels
    /// as CSV. HOPP_TEST_RECORDING_WAV=... HOPP_TEST_OUT_DIR=... cargo test -- --ignored
    #[test]
    #[ignore]
    fn denoise_a_recording() {
        let _engine = lock_engine();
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
        let frame_db = |frame: &[i16]| {
            let e: f64 =
                frame.iter().map(|&s| (s as f64).powi(2)).sum::<f64>() / frame.len() as f64;
            10.0 * (e / (i16::MAX as f64).powi(2)).max(1e-12).log10()
        };
        let mut csv = String::from("frame,input");
        let mut columns = Vec::new();
        for (name, atten_lim_db) in [("dfn_standard", 20.0), ("dfn_high", 40.0)] {
            let mut denoiser = Denoiser::new().expect("model loads");
            let mut output = input.clone();
            for frame in &mut output {
                denoiser.process(frame, atten_lim_db);
            }
            write_wav(&out_dir.join(format!("{name}.wav")), &output);
            csv.push_str(&format!(",{name}"));
            columns.push(output);
        }
        csv.push('\n');
        for (i, frame) in input.iter().enumerate() {
            csv.push_str(&format!("{i},{:.1}", frame_db(frame)));
            for column in &columns {
                csv.push_str(&format!(",{:.1}", frame_db(&column[i])));
            }
            csv.push('\n');
        }
        std::fs::write(out_dir.join("levels.csv"), csv).unwrap();
    }

    /// Diagnostics for clicks: runs a recording through the bare model (its own
    /// instance, thresholds from HOPP_TEST_DFN_THRESHOLDS) at each level and
    /// writes the output and the model's local SNR estimate per frame.
    /// HOPP_TEST_RECORDING_WAV=... HOPP_TEST_OUT_DIR=... cargo test -- --ignored
    #[test]
    #[ignore]
    fn click_diagnostics() {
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
        let to_i16 = |frame: &[f32]| -> Vec<i16> {
            frame
                .iter()
                .map(|s| (s.clamp(-1.0, 1.0) * i16::MAX as f32) as i16)
                .collect()
        };
        let pristine = init_model().expect("model loads");
        for (name, atten_lim_db) in [("standard", 20.0), ("high", 40.0), ("unlimited", 100.0)] {
            let mut model = pristine.clone();
            model.set_atten_lim(atten_lim_db);
            let mut raw = Vec::new();
            let mut csv = String::from("frame,lsnr\n");
            let mut enhanced = vec![0f32; FRAME_LEN];
            let mut total = Duration::ZERO;
            for (i, frame) in input.iter().enumerate() {
                let noisy: Vec<f32> = frame.iter().map(|&s| s as f32 / i16::MAX as f32).collect();
                let started = Instant::now();
                let lsnr = model
                    .process(
                        ArrayView2::from_shape((1, FRAME_LEN), &noisy).unwrap(),
                        ArrayViewMut2::from_shape((1, FRAME_LEN), &mut enhanced).unwrap(),
                    )
                    .unwrap();
                total += started.elapsed();
                raw.push(to_i16(&enhanced));
                csv.push_str(&format!("{i},{lsnr:.2}\n"));
            }
            write_wav(&out_dir.join(format!("{name}_raw.wav")), &raw);
            std::fs::write(out_dir.join(format!("{name}.csv")), csv).unwrap();
            println!(
                "{name}: {:.3} ms per frame",
                total.as_secs_f64() * 1000.0 / input.len() as f64
            );
        }
    }

    fn write_wav(path: &std::path::Path, frames: &[Vec<i16>]) {
        let samples: Vec<u8> = frames
            .iter()
            .flatten()
            .flat_map(|s| s.to_le_bytes())
            .collect();
        let mut wav = Vec::with_capacity(44 + samples.len());
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(36 + samples.len() as u32).to_le_bytes());
        wav.extend_from_slice(b"WAVEfmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&MIXER_SAMPLE_RATE.to_le_bytes());
        wav.extend_from_slice(&(MIXER_SAMPLE_RATE * 2).to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&(samples.len() as u32).to_le_bytes());
        wav.extend_from_slice(&samples);
        std::fs::write(path, wav).unwrap();
    }

    #[test]
    fn a_new_call_does_not_replay_the_previous_call() {
        let _engine = lock_engine();
        let mut previous_call = Denoiser::new().expect("model loads");
        let mut speech = voice(100);
        for frame in &mut speech {
            previous_call.process(frame, 40.0);
        }
        assert!(
            energy(&speech[90..]) > 0.0,
            "the test voice was fully removed"
        );
        drop(previous_call);

        let mut next_call = Denoiser::new().expect("model loads");
        let mut silence = vec![vec![0i16; FRAME_LEN]; 10];
        for frame in &mut silence {
            next_call.process(frame, 40.0);
        }
        assert!(
            silence.iter().flatten().all(|&s| s == 0),
            "audio from the previous call came out of the next one"
        );
    }
}
