/// Computes normalized `[0.0..1.0]` waveform peaks across `bucket_count` bars
/// plus overall RMS and true-peak levels in dBFS for interleaved `i16` PCM audio.
pub fn compute_pcm_i16_peaks_and_rms(
    samples: &[i16],
    channels: usize,
    bucket_count: usize,
    out_peaks: &mut [f32],
) -> Result<(f64, f64), i32> {
    if channels == 0 || bucket_count == 0 || out_peaks.len() != bucket_count {
        return Err(-1);
    }
    let frames = samples.len() / channels;
    if frames == 0 {
        out_peaks.fill(0.0);
        return Ok((-120.0, -120.0));
    }

    const INV_MAX: f64 = 1.0 / 32768.0;
    let mut global_sum_sq = 0.0f64;
    let mut global_peak = 0.0f64;
    let mut max_bucket_peak = 0.0f32;

    for (b, slot) in out_peaks.iter_mut().enumerate() {
        let start_frame = (b * frames) / bucket_count;
        let end_frame = (((b + 1) * frames) / bucket_count).max(start_frame + 1).min(frames);
        let slice = &samples[start_frame * channels..end_frame * channels];

        let mut bucket_peak = 0i32;
        for &s in slice {
            let abs_val = (s as i32).abs();
            if abs_val > bucket_peak {
                bucket_peak = abs_val;
            }
            let norm = (s as f64) * INV_MAX;
            global_sum_sq += norm * norm;
        }
        let peak_f = ((bucket_peak as f64) * INV_MAX).clamp(0.0, 1.0);
        if peak_f > global_peak {
            global_peak = peak_f;
        }
        let pf32 = peak_f as f32;
        if pf32 > max_bucket_peak {
            max_bucket_peak = pf32;
        }
        *slot = pf32;
    }

    if max_bucket_peak > 0.0 {
        let inv = 1.0 / max_bucket_peak;
        for slot in out_peaks.iter_mut() {
            *slot = (*slot * inv).clamp(0.0, 1.0);
        }
    }

    let total_counted = (frames * channels) as f64;
    let rms = (global_sum_sq / total_counted).sqrt();
    let rms_db = if rms <= 1e-6 {
        -120.0
    } else {
        20.0 * rms.log10()
    };
    let peak_db = if global_peak <= 1e-6 {
        -120.0
    } else {
        20.0 * global_peak.log10()
    };
    Ok((rms_db, peak_db))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn computes_peaks_and_full_scale_dbfs() {
        let samples = [16384i16, -16384, 32767, -32768];
        let mut peaks = [0.0f32; 2];
        let (rms_db, peak_db) =
            compute_pcm_i16_peaks_and_rms(&samples, 1, 2, &mut peaks).unwrap();
        assert!((peaks[0] - 0.5).abs() < 0.01);
        assert!((peaks[1] - 1.0).abs() < 0.001);
        assert!(peak_db > -0.01 && peak_db <= 0.0);
        assert!(rms_db < 0.0 && rms_db > -4.5);
    }
}
