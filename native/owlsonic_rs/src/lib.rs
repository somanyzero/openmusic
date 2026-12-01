pub mod audio_dsp;
pub mod audio_tags;
pub mod mp4_remux;
pub mod wave_simd;

use std::ffi::CStr;
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::slice;

const STATUS_PANIC: i32 = -99;
const STATUS_IO_OR_PARSE_ERR: i32 = -10;

unsafe fn opt_cstr<'a>(ptr: *const c_char) -> Result<Option<&'a str>, i32> {
    if ptr.is_null() {
        return Ok(None);
    }
    CStr::from_ptr(ptr).to_str().map(Some).map_err(|_| -1)
}

#[no_mangle]
pub extern "C" fn owlsonic_rust_abi_version() -> u32 {
    1
}

/// Computes cosine similarity of two `f32` vectors of length `len`.
/// Returns 0 on success, -1 invalid args, -2 non-finite, -3 zero-norm.
#[no_mangle]
pub unsafe extern "C" fn owlsonic_cosine_f32(
    a_ptr: *const f32,
    b_ptr: *const f32,
    len: usize,
    out_cosine: *mut f64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if a_ptr.is_null() || b_ptr.is_null() || out_cosine.is_null() || len == 0 {
            return -1;
        }
        let a = slice::from_raw_parts(a_ptr, len);
        let b = slice::from_raw_parts(b_ptr, len);
        match wave_simd::cosine_f32(a, b) {
            Ok(val) => {
                *out_cosine = val;
                0
            }
            Err(code) => code,
        }
    }))
    .unwrap_or(STATUS_PANIC)
}

/// Computes 2-row zero-allocation DTW distance and rankingScore over contiguous
/// `f32` trajectory segments (`a_len * dim` and `b_len * dim`).
#[no_mangle]
pub unsafe extern "C" fn owlsonic_temporal_dtw_f32(
    a_ptr: *const f32,
    a_len: usize,
    b_ptr: *const f32,
    b_len: usize,
    dim: usize,
    out_raw_distance: *mut f64,
    out_ranking_score: *mut f64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if a_ptr.is_null()
            || b_ptr.is_null()
            || out_raw_distance.is_null()
            || out_ranking_score.is_null()
            || a_len == 0
            || b_len == 0
            || dim == 0
        {
            return -1;
        }
        let a_total = match a_len.checked_mul(dim) {
            Some(v) => v,
            None => return -1,
        };
        let b_total = match b_len.checked_mul(dim) {
            Some(v) => v,
            None => return -1,
        };
        let a = slice::from_raw_parts(a_ptr, a_total);
        let b = slice::from_raw_parts(b_ptr, b_total);
        match wave_simd::temporal_dtw_f32(a, a_len, b, b_len, dim) {
            Ok((raw_dist, rank)) => {
                *out_raw_distance = raw_dist;
                *out_ranking_score = rank;
                0
            }
            Err(code) => code,
        }
    }))
    .unwrap_or(STATUS_PANIC)
}

/// Scores `candidate_count` contiguous `f32` vectors (`candidate_count * dim`)
/// against `profile_ptr` (`dim`), writing normalized `[0..1]` cosine similarity
/// into `out_scores_ptr` (`candidate_count`).
#[no_mangle]
pub unsafe extern "C" fn owlsonic_score_candidates_batch_f32(
    profile_ptr: *const f32,
    candidates_ptr: *const f32,
    candidate_count: usize,
    dim: usize,
    out_scores_ptr: *mut f64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if profile_ptr.is_null() || dim == 0 {
            return -1;
        }
        if candidate_count == 0 {
            return 0;
        }
        if candidates_ptr.is_null() || out_scores_ptr.is_null() {
            return -1;
        }
        let total = match candidate_count.checked_mul(dim) {
            Some(v) => v,
            None => return -1,
        };
        let profile = slice::from_raw_parts(profile_ptr, dim);
        let candidates = slice::from_raw_parts(candidates_ptr, total);
        let out_scores = slice::from_raw_parts_mut(out_scores_ptr, candidate_count);
        match wave_simd::score_candidates_batch_f32(
            profile,
            candidates,
            candidate_count,
            dim,
            out_scores,
        ) {
            Ok(()) => 0,
            Err(code) => code,
        }
    }))
    .unwrap_or(STATUS_PANIC)
}

/// Extracts the `soun` audio track from an ISO-BMFF MP4 file into a clean `.m4a`
/// file without decoding or invoking FFmpeg.
#[no_mangle]
pub unsafe extern "C" fn owlsonic_mp4_extract_audio(
    input_path: *const c_char,
    output_path: *const c_char,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(inp) = (match opt_cstr(input_path) {
            Ok(v) => v,
            Err(c) => return c,
        }) else {
            return -1;
        };
        let Some(out) = (match opt_cstr(output_path) {
            Ok(v) => v,
            Err(c) => return c,
        }) else {
            return -1;
        };
        match mp4_remux::extract_mp4_audio_to_m4a(Path::new(inp), Path::new(out)) {
            Ok(()) => 0,
            Err(_) => STATUS_IO_OR_PARSE_ERR,
        }
    }))
    .unwrap_or(STATUS_PANIC)
}

/// Writes metadata tags and optional front cover image atomically via `lofty`.
#[no_mangle]
pub unsafe extern "C" fn owlsonic_write_tags(
    audio_path: *const c_char,
    title: *const c_char,
    artist: *const c_char,
    album: *const c_char,
    year: u32,
    cover_path: *const c_char,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(path_str) = (match opt_cstr(audio_path) {
            Ok(v) => v,
            Err(c) => return c,
        }) else {
            return -1;
        };
        let title_str = match opt_cstr(title) {
            Ok(v) => v,
            Err(c) => return c,
        };
        let artist_str = match opt_cstr(artist) {
            Ok(v) => v,
            Err(c) => return c,
        };
        let album_str = match opt_cstr(album) {
            Ok(v) => v,
            Err(c) => return c,
        };
        let cover_str = match opt_cstr(cover_path) {
            Ok(v) => v,
            Err(c) => return c,
        };

        let payload = audio_tags::MetadataPayload {
            title: title_str,
            artist: artist_str,
            album: album_str,
            year: if year > 0 { Some(year) } else { None },
            cover_path: cover_str.map(Path::new),
        };
        match audio_tags::write_audio_tags(Path::new(path_str), &payload) {
            Ok(()) => 0,
            Err(_) => STATUS_IO_OR_PARSE_ERR,
        }
    }))
    .unwrap_or(STATUS_PANIC)
}

/// Extracts embedded cover art from an audio file directly to `output_path`.
#[no_mangle]
pub unsafe extern "C" fn owlsonic_extract_artwork(
    audio_path: *const c_char,
    output_path: *const c_char,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(inp) = (match opt_cstr(audio_path) {
            Ok(v) => v,
            Err(c) => return c,
        }) else {
            return -1;
        };
        let Some(out) = (match opt_cstr(output_path) {
            Ok(v) => v,
            Err(c) => return c,
        }) else {
            return -1;
        };
        match audio_tags::extract_embedded_artwork(Path::new(inp), Path::new(out)) {
            Ok(()) => 0,
            Err(_) => STATUS_IO_OR_PARSE_ERR,
        }
    }))
    .unwrap_or(STATUS_PANIC)
}

/// Computes normalized waveform peaks and RMS / peak dBFS levels from interleaved i16 PCM.
#[no_mangle]
pub unsafe extern "C" fn owlsonic_compute_pcm_i16_peaks_and_rms(
    samples_ptr: *const i16,
    sample_count: usize,
    channels: usize,
    bucket_count: usize,
    out_peaks_ptr: *mut f32,
    out_rms_db: *mut f64,
    out_peak_db: *mut f64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if (sample_count > 0 && samples_ptr.is_null())
            || out_peaks_ptr.is_null()
            || out_rms_db.is_null()
            || out_peak_db.is_null()
            || channels == 0
            || bucket_count == 0
        {
            return -1;
        }
        let samples = if sample_count == 0 {
            &[][..]
        } else {
            slice::from_raw_parts(samples_ptr, sample_count)
        };
        let out_peaks = slice::from_raw_parts_mut(out_peaks_ptr, bucket_count);
        match audio_dsp::compute_pcm_i16_peaks_and_rms(samples, channels, bucket_count, out_peaks) {
            Ok((rms_db, peak_db)) => {
                *out_rms_db = rms_db;
                *out_peak_db = peak_db;
                0
            }
            Err(code) => code,
        }
    }))
    .unwrap_or(STATUS_PANIC)
}
