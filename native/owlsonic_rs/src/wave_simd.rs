/// Status codes returned across the C ABI boundary:
///  0 = OK
/// -1 = Invalid arguments / dimension mismatch / empty input
/// -2 = Non-finite float value (NaN / Inf)
/// -3 = Zero-norm vector (cosine undefined)

#[inline]
pub fn dot_and_norms_f32(a: &[f32], b: &[f32]) -> Result<(f64, f64, f64), i32> {
    if a.is_empty() || a.len() != b.len() {
        return Err(-1);
    }
    let len = a.len();
    let chunks = len / 4;
    let mut dot0 = 0.0f64;
    let mut dot1 = 0.0f64;
    let mut dot2 = 0.0f64;
    let mut dot3 = 0.0f64;

    let mut na0 = 0.0f64;
    let mut na1 = 0.0f64;
    let mut na2 = 0.0f64;
    let mut na3 = 0.0f64;

    let mut nb0 = 0.0f64;
    let mut nb1 = 0.0f64;
    let mut nb2 = 0.0f64;
    let mut nb3 = 0.0f64;

    for c in 0..chunks {
        let base = c * 4;
        let a0 = a[base] as f64;
        let a1 = a[base + 1] as f64;
        let a2 = a[base + 2] as f64;
        let a3 = a[base + 3] as f64;

        let b0 = b[base] as f64;
        let b1 = b[base + 1] as f64;
        let b2 = b[base + 2] as f64;
        let b3 = b[base + 3] as f64;

        if !(a0.is_finite()
            && a1.is_finite()
            && a2.is_finite()
            && a3.is_finite()
            && b0.is_finite()
            && b1.is_finite()
            && b2.is_finite()
            && b3.is_finite())
        {
            return Err(-2);
        }

        dot0 += a0 * b0;
        dot1 += a1 * b1;
        dot2 += a2 * b2;
        dot3 += a3 * b3;

        na0 += a0 * a0;
        na1 += a1 * a1;
        na2 += a2 * a2;
        na3 += a3 * a3;

        nb0 += b0 * b0;
        nb1 += b1 * b1;
        nb2 += b2 * b2;
        nb3 += b3 * b3;
    }

    let mut dot = (dot0 + dot1) + (dot2 + dot3);
    let mut norm_a = (na0 + na1) + (na2 + na3);
    let mut norm_b = (nb0 + nb1) + (nb2 + nb3);

    for i in (chunks * 4)..len {
        let av = a[i] as f64;
        let bv = b[i] as f64;
        if !av.is_finite() || !bv.is_finite() {
            return Err(-2);
        }
        dot += av * bv;
        norm_a += av * av;
        norm_b += bv * bv;
    }

    if norm_a == 0.0 || norm_b == 0.0 {
        return Err(-3);
    }
    Ok((dot, norm_a, norm_b))
}

pub fn cosine_f32(a: &[f32], b: &[f32]) -> Result<f64, i32> {
    let (dot, norm_a, norm_b) = dot_and_norms_f32(a, b)?;
    let cos = dot / (norm_a.sqrt() * norm_b.sqrt());
    Ok(cos.clamp(-1.0, 1.0))
}

#[inline]
fn precompute_inv_norms(flat: &[f32], count: usize, dim: usize) -> Result<Vec<f64>, i32> {
    if count == 0 || dim == 0 || flat.len() != count.saturating_mul(dim) {
        return Err(-1);
    }
    let mut inv_norms = Vec::with_capacity(count);
    for seg in 0..count {
        let slice = &flat[seg * dim..(seg + 1) * dim];
        let mut sum = 0.0f64;
        for &v in slice {
            let vf = v as f64;
            if !vf.is_finite() {
                return Err(-2);
            }
            sum += vf * vf;
        }
        if sum == 0.0 {
            return Err(-3);
        }
        inv_norms.push(1.0 / sum.sqrt());
    }
    Ok(inv_norms)
}

#[inline]
fn dot_f32_unchecked_finite(a: &[f32], b: &[f32]) -> f64 {
    let len = a.len();
    let chunks = len / 4;
    let mut d0 = 0.0f64;
    let mut d1 = 0.0f64;
    let mut d2 = 0.0f64;
    let mut d3 = 0.0f64;
    for c in 0..chunks {
        let base = c * 4;
        d0 += (a[base] as f64) * (b[base] as f64);
        d1 += (a[base + 1] as f64) * (b[base + 1] as f64);
        d2 += (a[base + 2] as f64) * (b[base + 2] as f64);
        d3 += (a[base + 3] as f64) * (b[base + 3] as f64);
    }
    let mut dot = (d0 + d1) + (d2 + d3);
    for i in (chunks * 4)..len {
        dot += (a[i] as f64) * (b[i] as f64);
    }
    dot
}

/// Computes optimal accumulated DTW path cost with local distance `1 - cosine`,
/// normalized by path step count, using 2-row O(M) scratch buffers and zero
/// inner-loop heap allocations. Tie-breaking matches Dart's `(up, left, diag)`
/// stable sort order.
pub fn temporal_dtw_f32(
    a_flat: &[f32],
    a_len: usize,
    b_flat: &[f32],
    b_len: usize,
    dim: usize,
) -> Result<(f64, f64), i32> {
    let inv_a = precompute_inv_norms(a_flat, a_len, dim)?;
    let inv_b = precompute_inv_norms(b_flat, b_len, dim)?;

    let cols = b_len + 1;
    let mut prev_cost = vec![f64::INFINITY; cols];
    let mut curr_cost = vec![f64::INFINITY; cols];
    let mut prev_steps = vec![0usize; cols];
    let mut curr_steps = vec![0usize; cols];
    prev_cost[0] = 0.0;

    for i in 1..=a_len {
        curr_cost[0] = f64::INFINITY;
        curr_steps[0] = 0;
        let a_seg = &a_flat[(i - 1) * dim..i * dim];
        let ia = inv_a[i - 1];

        for j in 1..=b_len {
            let b_seg = &b_flat[(j - 1) * dim..j * dim];
            let cos = (dot_f32_unchecked_finite(a_seg, b_seg) * ia * inv_b[j - 1]).clamp(-1.0, 1.0);
            let local_dist = 1.0 - cos;

            // Match exact Dart tie-breaking: up (i-1, j), then left (i, j-1), then diag (i-1, j-1).
            let mut best_cost = prev_cost[j];
            let mut best_steps = prev_steps[j];

            let left_cost = curr_cost[j - 1];
            if left_cost < best_cost {
                best_cost = left_cost;
                best_steps = curr_steps[j - 1];
            }

            let diag_cost = prev_cost[j - 1];
            if diag_cost < best_cost {
                best_cost = diag_cost;
                best_steps = prev_steps[j - 1];
            }

            curr_cost[j] = best_cost + local_dist;
            curr_steps[j] = best_steps + 1;
        }

        std::mem::swap(&mut prev_cost, &mut curr_cost);
        std::mem::swap(&mut prev_steps, &mut curr_steps);
    }

    let total_steps = prev_steps[b_len];
    if total_steps == 0 {
        return Err(-1);
    }
    let raw_distance = prev_cost[b_len] / (total_steps as f64);
    let ranking_score = 1.0 / (1.0 + raw_distance);
    Ok((raw_distance, ranking_score))
}

/// Scores a batch of `candidate_count` contiguous vectors (each of length `dim`)
/// against a single `profile` vector, writing normalized `[0..1]` cosine scores
/// (`(cosine + 1) / 2`, or `NaN` for invalid/zero candidates) into `out_scores`.
pub fn score_candidates_batch_f32(
    profile: &[f32],
    candidates_flat: &[f32],
    candidate_count: usize,
    dim: usize,
    out_scores: &mut [f64],
) -> Result<(), i32> {
    if dim == 0
        || profile.len() != dim
        || candidates_flat.len() != candidate_count.saturating_mul(dim)
        || out_scores.len() != candidate_count
    {
        return Err(-1);
    }
    let inv_profile = precompute_inv_norms(profile, 1, dim)?[0];

    for idx in 0..candidate_count {
        let cand = &candidates_flat[idx * dim..(idx + 1) * dim];
        let mut norm_sq = 0.0f64;
        let mut finite = true;
        for &v in cand {
            let vf = v as f64;
            if !vf.is_finite() {
                finite = false;
                break;
            }
            norm_sq += vf * vf;
        }
        if !finite || norm_sq == 0.0 {
            out_scores[idx] = f64::NAN;
            continue;
        }
        let cos =
            (dot_f32_unchecked_finite(profile, cand) * inv_profile / norm_sq.sqrt()).clamp(-1.0, 1.0);
        out_scores[idx] = (cos + 1.0) * 0.5;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cosine_basic_and_validation() {
        let a = [1.0f32, 0.0, 0.0, 0.0];
        let b = [1.0f32, 0.0, 0.0, 0.0];
        let c = [0.0f32, 1.0, 0.0, 0.0];
        assert!((cosine_f32(&a, &b).unwrap() - 1.0).abs() < 1e-9);
        assert!(cosine_f32(&a, &c).unwrap().abs() < 1e-9);
        assert_eq!(cosine_f32(&[0.0, 0.0], &[1.0, 0.0]), Err(-3));
        assert_eq!(cosine_f32(&[f32::NAN, 1.0], &[1.0, 0.0]), Err(-2));
    }

    #[test]
    fn dtw_identical_trajectories_have_zero_distance() {
        let traj = [1.0f32, 0.0, 0.5, 0.5, 0.0, 1.0];
        let (dist, rank) = temporal_dtw_f32(&traj, 3, &traj, 3, 2).unwrap();
        assert!(dist.abs() < 1e-12);
        assert!((rank - 1.0).abs() < 1e-12);
    }

    #[test]
    fn batch_scoring_normalizes_to_unit_interval() {
        let profile = [1.0f32, 0.0];
        let candidates = [
            1.0f32, 0.0, // cos = 1 -> 1.0
            0.0, 1.0, // cos = 0 -> 0.5
            -1.0, 0.0, // cos = -1 -> 0.0
            0.0, 0.0, // zero -> NaN
        ];
        let mut out = [0.0f64; 4];
        score_candidates_batch_f32(&profile, &candidates, 4, 2, &mut out).unwrap();
        assert!((out[0] - 1.0).abs() < 1e-9);
        assert!((out[1] - 0.5).abs() < 1e-9);
        assert!(out[2].abs() < 1e-9);
        assert!(out[3].is_nan());
    }
}
