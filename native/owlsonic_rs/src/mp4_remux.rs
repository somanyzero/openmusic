use std::fs::{self, File};
use std::io::{BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

/// Remuxes a progressive ISO-BMFF MP4 file (such as YouTube `itag=18` H.264 + AAC)
/// into a clean, faststart Apple `.m4a` (`M4A `) audio-only container by keeping
/// only the `soun` track, compacting audio chunks into a new `mdat`, and rewriting
/// `stco` / `co64` chunk offsets without decoding or invoking FFmpeg.
///
/// Returns `Err` if the input is fragmented (`mvex`/`moof`), encrypted (`sinf`/`encv`/`enca`),
/// or lacks a standard `soun` track so the caller can fall back cleanly.
pub fn extract_mp4_audio_to_m4a(input_path: &Path, output_path: &Path) -> Result<(), String> {
    let mut input = File::open(input_path).map_err(|e| format!("open input: {e}"))?;
    let file_len = input
        .metadata()
        .map_err(|e| format!("stat input: {e}"))?
        .len();
    if file_len < 32 {
        return Err("MP4 file too small".into());
    }

    let mut moov_bytes: Option<Vec<u8>> = None;
    let mut pos = 0u64;
    while pos + 8 <= file_len {
        let (box_type, header_len, box_size) = read_box_header(&mut input, pos, file_len)?;
        if &box_type == b"moof" {
            return Err("Fragmented MP4 (moof) requires fallback".into());
        }
        if &box_type == b"moov" {
            let payload_len = box_size
                .checked_sub(header_len as u64)
                .ok_or_else(|| "Invalid moov size".to_string())?;
            if payload_len > 64 * 1024 * 1024 {
                return Err("moov atom exceeds 64 MB safety cap".into());
            }
            let mut buf = vec![0u8; payload_len as usize];
            input
                .seek(SeekFrom::Start(pos + header_len as u64))
                .map_err(|e| format!("seek moov: {e}"))?;
            input
                .read_exact(&mut buf)
                .map_err(|e| format!("read moov: {e}"))?;
            moov_bytes = Some(buf);
        }
        pos = pos
            .checked_add(box_size)
            .ok_or_else(|| "MP4 box offset overflow".to_string())?;
    }

    let moov_payload = moov_bytes.ok_or_else(|| "Missing moov atom".to_string())?;
    let remux_plan = build_audio_only_moov(&moov_payload, file_len)?;

    let ftyp = build_m4a_ftyp();
    let total_audio_bytes: u64 = remux_plan.chunks.iter().map(|c| c.len).sum();
    let mdat_header_len: u64 = if total_audio_bytes + 8 <= u32::MAX as u64 {
        8
    } else {
        16
    };
    let audio_data_start = (ftyp.len() as u64) + (remux_plan.moov_box.len() as u64) + mdat_header_len;

    // Patch stco/co64 inside `remux_plan.moov_box` with new contiguous offsets.
    let mut final_moov = remux_plan.moov_box;
    let mut running_offset = audio_data_start;
    for (idx, chunk) in remux_plan.chunks.iter().enumerate() {
        if remux_plan.is_co64 {
            let entry_pos = remux_plan.offset_table_pos_in_moov + idx * 8;
            final_moov[entry_pos..entry_pos + 8].copy_from_slice(&running_offset.to_be_bytes());
        } else {
            let off32 = u32::try_from(running_offset)
                .map_err(|_| "Output exceeds 4 GB for 32-bit stco".to_string())?;
            let entry_pos = remux_plan.offset_table_pos_in_moov + idx * 4;
            final_moov[entry_pos..entry_pos + 4].copy_from_slice(&off32.to_be_bytes());
        }
        running_offset += chunk.len;
    }

    let tmp_path = output_path.with_extension("m4a.rs_tmp");
    let write_res = (|| -> Result<(), String> {
        let out_file = File::create(&tmp_path).map_err(|e| format!("create output: {e}"))?;
        let mut writer = BufWriter::with_capacity(256 * 1024, out_file);

        writer
            .write_all(&ftyp)
            .map_err(|e| format!("write ftyp: {e}"))?;
        writer
            .write_all(&final_moov)
            .map_err(|e| format!("write moov: {e}"))?;

        if mdat_header_len == 8 {
            let size32 = (total_audio_bytes + 8) as u32;
            writer
                .write_all(&size32.to_be_bytes())
                .map_err(|e| format!("write mdat size: {e}"))?;
            writer
                .write_all(b"mdat")
                .map_err(|e| format!("write mdat tag: {e}"))?;
        } else {
            writer
                .write_all(&1u32.to_be_bytes())
                .map_err(|e| format!("write mdat64 marker: {e}"))?;
            writer
                .write_all(b"mdat")
                .map_err(|e| format!("write mdat64 tag: {e}"))?;
            writer
                .write_all(&(total_audio_bytes + 16).to_be_bytes())
                .map_err(|e| format!("write mdat64 size: {e}"))?;
        }

        let mut scratch = vec![0u8; 64 * 1024];
        for chunk in &remux_plan.chunks {
            input
                .seek(SeekFrom::Start(chunk.offset))
                .map_err(|e| format!("seek audio chunk: {e}"))?;
            let mut remaining = chunk.len as usize;
            while remaining > 0 {
                let to_read = remaining.min(scratch.len());
                input
                    .read_exact(&mut scratch[..to_read])
                    .map_err(|e| format!("read audio chunk: {e}"))?;
                writer
                    .write_all(&scratch[..to_read])
                    .map_err(|e| format!("write audio chunk: {e}"))?;
                remaining -= to_read;
            }
        }
        writer.flush().map_err(|e| format!("flush output: {e}"))?;
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }

    fs::rename(&tmp_path, output_path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("rename output: {e}")
    })
}

#[derive(Clone, Copy, Debug)]
struct AudioChunkSpan {
    offset: u64,
    len: u64,
}

struct RemuxPlan {
    moov_box: Vec<u8>,
    chunks: Vec<AudioChunkSpan>,
    is_co64: bool,
    offset_table_pos_in_moov: usize,
}

fn build_m4a_ftyp() -> Vec<u8> {
    let mut out = Vec::with_capacity(28);
    out.extend_from_slice(&28u32.to_be_bytes());
    out.extend_from_slice(b"ftyp");
    out.extend_from_slice(b"M4A ");
    out.extend_from_slice(&0u32.to_be_bytes());
    out.extend_from_slice(b"M4A ");
    out.extend_from_slice(b"mp42");
    out.extend_from_slice(b"isom");
    out
}

fn read_box_header(file: &mut File, pos: u64, file_len: u64) -> Result<([u8; 4], usize, u64), String> {
    file.seek(SeekFrom::Start(pos))
        .map_err(|e| format!("seek header: {e}"))?;
    let mut hdr = [0u8; 8];
    file.read_exact(&mut hdr)
        .map_err(|e| format!("read header: {e}"))?;
    let size32 = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
    let box_type = [hdr[4], hdr[5], hdr[6], hdr[7]];
    if size32 == 1 {
        if pos + 16 > file_len {
            return Err("Truncated 64-bit box header".into());
        }
        let mut ext = [0u8; 8];
        file.read_exact(&mut ext)
            .map_err(|e| format!("read 64-bit size: {e}"))?;
        let size64 = u64::from_be_bytes(ext);
        if size64 < 16 || pos + size64 > file_len {
            return Err("Invalid 64-bit box size".into());
        }
        Ok((box_type, 16, size64))
    } else if size32 == 0 {
        Ok((box_type, 8, file_len - pos))
    } else {
        let size64 = size32 as u64;
        if size64 < 8 || pos + size64 > file_len {
            return Err("Invalid 32-bit box size".into());
        }
        Ok((box_type, 8, size64))
    }
}

#[derive(Clone, Copy)]
struct SliceBox {
    box_type: [u8; 4],
    box_start: usize,
    payload_start: usize,
    box_end: usize,
}

fn iter_boxes(buf: &[u8]) -> Result<Vec<SliceBox>, String> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < buf.len() {
        if pos + 8 > buf.len() {
            return Err("Truncated nested MP4 box".into());
        }
        let size32 = u32::from_be_bytes([buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]]);
        let box_type = [buf[pos + 4], buf[pos + 5], buf[pos + 6], buf[pos + 7]];
        let (hdr_len, box_len) = if size32 == 1 {
            if pos + 16 > buf.len() {
                return Err("Truncated 64-bit nested MP4 box".into());
            }
            let size64 = u64::from_be_bytes([
                buf[pos + 8],
                buf[pos + 9],
                buf[pos + 10],
                buf[pos + 11],
                buf[pos + 12],
                buf[pos + 13],
                buf[pos + 14],
                buf[pos + 15],
            ]);
            let len = usize::try_from(size64).map_err(|_| "Nested box overflow".to_string())?;
            (16usize, len)
        } else if size32 == 0 {
            (8usize, buf.len() - pos)
        } else {
            (8usize, size32 as usize)
        };
        if box_len < hdr_len || pos + box_len > buf.len() {
            return Err("Malformed nested MP4 box length".into());
        }
        out.push(SliceBox {
            box_type,
            box_start: pos,
            payload_start: pos + hdr_len,
            box_end: pos + box_len,
        });
        pos += box_len;
    }
    Ok(out)
}

fn build_audio_only_moov(moov_payload: &[u8], file_len: u64) -> Result<RemuxPlan, String> {
    let children = iter_boxes(moov_payload)?;
    let mut mvhd_slice: Option<&[u8]> = None;
    let mut soun_trak_box: Option<&[u8]> = None;
    let mut soun_trak_payload_offset_in_trak = 0usize;

    for b in &children {
        if &b.box_type == b"mvex" {
            return Err("Fragmented MP4 (mvex) requires fallback".into());
        }
        if &b.box_type == b"mvhd" {
            mvhd_slice = Some(&moov_payload[b.box_start..b.box_end]);
        } else if &b.box_type == b"trak" && soun_trak_box.is_none() {
            let trak_payload = &moov_payload[b.payload_start..b.box_end];
            if is_sound_trak(trak_payload)? {
                soun_trak_box = Some(&moov_payload[b.box_start..b.box_end]);
                soun_trak_payload_offset_in_trak = b.payload_start - b.box_start;
            }
        }
    }

    let mvhd = mvhd_slice.ok_or_else(|| "Missing mvhd in moov".to_string())?;
    let soun_trak = soun_trak_box.ok_or_else(|| "No audio (soun) trak in moov".to_string())?;

    let trak_payload = &soun_trak[soun_trak_payload_offset_in_trak..];
    let stbl_info = parse_sound_trak_stbl(trak_payload, file_len)?;

    let moov_total_len = 8 + mvhd.len() + soun_trak.len();
    let moov_len_u32 = u32::try_from(moov_total_len).map_err(|_| "moov too large".to_string())?;
    let mut new_moov = Vec::with_capacity(moov_total_len);
    new_moov.extend_from_slice(&moov_len_u32.to_be_bytes());
    new_moov.extend_from_slice(b"moov");
    new_moov.extend_from_slice(mvhd);
    let soun_start_in_moov = new_moov.len();
    new_moov.extend_from_slice(soun_trak);

    let offset_table_pos_in_moov = soun_start_in_moov
        + soun_trak_payload_offset_in_trak
        + stbl_info.offset_table_pos_in_trak_payload;

    Ok(RemuxPlan {
        moov_box: new_moov,
        chunks: stbl_info.chunks,
        is_co64: stbl_info.is_co64,
        offset_table_pos_in_moov,
    })
}

fn is_sound_trak(trak_payload: &[u8]) -> Result<bool, String> {
    for b in iter_boxes(trak_payload)? {
        if &b.box_type == b"mdia" {
            let mdia = &trak_payload[b.payload_start..b.box_end];
            for mb in iter_boxes(mdia)? {
                if &mb.box_type == b"hdlr" {
                    let hdlr = &mdia[mb.payload_start..mb.box_end];
                    if hdlr.len() < 12 {
                        return Err("Truncated hdlr box".into());
                    }
                    return Ok(&hdlr[8..12] == b"soun");
                }
            }
        }
    }
    Ok(false)
}

struct StblParseResult {
    chunks: Vec<AudioChunkSpan>,
    is_co64: bool,
    offset_table_pos_in_trak_payload: usize,
}

fn parse_sound_trak_stbl(trak_payload: &[u8], file_len: u64) -> Result<StblParseResult, String> {
    let mut mdia_range = None;
    for b in iter_boxes(trak_payload)? {
        if &b.box_type == b"mdia" {
            mdia_range = Some((b.payload_start, b.box_end));
            break;
        }
    }
    let (mdia_start, mdia_end) = mdia_range.ok_or_else(|| "Missing mdia".to_string())?;

    let mut minf_range = None;
    for b in iter_boxes(&trak_payload[mdia_start..mdia_end])? {
        if &b.box_type == b"minf" {
            minf_range = Some((mdia_start + b.payload_start, mdia_start + b.box_end));
            break;
        }
    }
    let (minf_start, minf_end) = minf_range.ok_or_else(|| "Missing minf".to_string())?;

    let mut stbl_range = None;
    for b in iter_boxes(&trak_payload[minf_start..minf_end])? {
        if &b.box_type == b"stbl" {
            stbl_range = Some((minf_start + b.payload_start, minf_start + b.box_end));
            break;
        }
    }
    let (stbl_start, stbl_end) = stbl_range.ok_or_else(|| "Missing stbl".to_string())?;
    let stbl = &trak_payload[stbl_start..stbl_end];

    let mut chunk_offsets: Option<Vec<u64>> = None;
    let mut is_co64 = false;
    let mut offset_table_pos_in_stbl = 0usize;
    let mut stsc_entries: Option<Vec<(u32, u32)>> = None;
    let mut sample_sizes: Option<SampleSizes> = None;

    for b in iter_boxes(stbl)? {
        let payload = &stbl[b.payload_start..b.box_end];
        match &b.box_type {
            b"stsd" => {
                // Reject DRM-protected audio (`enca` / `sinf`).
                if payload.windows(4).any(|w| w == b"enca" || w == b"sinf") {
                    return Err("DRM-encrypted MP4 audio (enca/sinf) is unsupported".into());
                }
            }
            b"stco" => {
                if payload.len() < 8 {
                    return Err("Truncated stco".into());
                }
                let count = u32::from_be_bytes([payload[4], payload[5], payload[6], payload[7]]) as usize;
                if payload.len() < 8 + count * 4 {
                    return Err("stco count exceeds payload".into());
                }
                let mut offs = Vec::with_capacity(count);
                for i in 0..count {
                    let p = 8 + i * 4;
                    offs.push(u32::from_be_bytes([
                        payload[p],
                        payload[p + 1],
                        payload[p + 2],
                        payload[p + 3],
                    ]) as u64);
                }
                chunk_offsets = Some(offs);
                is_co64 = false;
                offset_table_pos_in_stbl = b.payload_start + 8;
            }
            b"co64" => {
                if payload.len() < 8 {
                    return Err("Truncated co64".into());
                }
                let count = u32::from_be_bytes([payload[4], payload[5], payload[6], payload[7]]) as usize;
                if payload.len() < 8 + count * 8 {
                    return Err("co64 count exceeds payload".into());
                }
                let mut offs = Vec::with_capacity(count);
                for i in 0..count {
                    let p = 8 + i * 8;
                    offs.push(u64::from_be_bytes([
                        payload[p],
                        payload[p + 1],
                        payload[p + 2],
                        payload[p + 3],
                        payload[p + 4],
                        payload[p + 5],
                        payload[p + 6],
                        payload[p + 7],
                    ]));
                }
                chunk_offsets = Some(offs);
                is_co64 = true;
                offset_table_pos_in_stbl = b.payload_start + 8;
            }
            b"stsc" => {
                if payload.len() < 8 {
                    return Err("Truncated stsc".into());
                }
                let count = u32::from_be_bytes([payload[4], payload[5], payload[6], payload[7]]) as usize;
                if count == 0 || payload.len() < 8 + count * 12 {
                    return Err("Invalid stsc table".into());
                }
                let mut rows = Vec::with_capacity(count);
                for i in 0..count {
                    let p = 8 + i * 12;
                    let first_chunk =
                        u32::from_be_bytes([payload[p], payload[p + 1], payload[p + 2], payload[p + 3]]);
                    let samples_per_chunk = u32::from_be_bytes([
                        payload[p + 4],
                        payload[p + 5],
                        payload[p + 6],
                        payload[p + 7],
                    ]);
                    rows.push((first_chunk, samples_per_chunk));
                }
                stsc_entries = Some(rows);
            }
            b"stsz" => {
                if payload.len() < 12 {
                    return Err("Truncated stsz".into());
                }
                let fixed_size =
                    u32::from_be_bytes([payload[4], payload[5], payload[6], payload[7]]);
                let sample_count =
                    u32::from_be_bytes([payload[8], payload[9], payload[10], payload[11]]) as usize;
                if fixed_size != 0 {
                    sample_sizes = Some(SampleSizes::Fixed {
                        size: fixed_size,
                        count: sample_count,
                    });
                } else {
                    if payload.len() < 12 + sample_count * 4 {
                        return Err("stsz variable table truncated".into());
                    }
                    let mut sizes = Vec::with_capacity(sample_count);
                    for i in 0..sample_count {
                        let p = 12 + i * 4;
                        sizes.push(u32::from_be_bytes([
                            payload[p],
                            payload[p + 1],
                            payload[p + 2],
                            payload[p + 3],
                        ]));
                    }
                    sample_sizes = Some(SampleSizes::Variable(sizes));
                }
            }
            _ => {}
        }
    }

    let offsets = chunk_offsets.ok_or_else(|| "Missing stco/co64".to_string())?;
    let stsc = stsc_entries.ok_or_else(|| "Missing stsc".to_string())?;
    let sizes = sample_sizes.ok_or_else(|| "Missing stsz".to_string())?;
    if offsets.is_empty() {
        return Err("Empty chunk table".into());
    }

    let mut chunks = Vec::with_capacity(offsets.len());
    let mut sample_cursor = 0usize;
    let mut stsc_idx = 0usize;

    for (chunk_zero_idx, &chunk_offset) in offsets.iter().enumerate() {
        let chunk_one_based = (chunk_zero_idx + 1) as u32;
        while stsc_idx + 1 < stsc.len() && chunk_one_based >= stsc[stsc_idx + 1].0 {
            stsc_idx += 1;
        }
        let samples_in_chunk = stsc[stsc_idx].1 as usize;
        let mut chunk_bytes = 0u64;
        for _ in 0..samples_in_chunk {
            let sz = sizes.get(sample_cursor)? as u64;
            chunk_bytes += sz;
            sample_cursor += 1;
        }
        let end = chunk_offset
            .checked_add(chunk_bytes)
            .ok_or_else(|| "Chunk byte range overflow".to_string())?;
        if end > file_len {
            return Err("Chunk byte range exceeds input file length".into());
        }
        chunks.push(AudioChunkSpan {
            offset: chunk_offset,
            len: chunk_bytes,
        });
    }

    Ok(StblParseResult {
        chunks,
        is_co64,
        offset_table_pos_in_trak_payload: stbl_start + offset_table_pos_in_stbl,
    })
}

enum SampleSizes {
    Fixed { size: u32, count: usize },
    Variable(Vec<u32>),
}

impl SampleSizes {
    fn get(&self, idx: usize) -> Result<u32, String> {
        match self {
            SampleSizes::Fixed { size, count } => {
                if idx >= *count {
                    Err("Sample index exceeds fixed stsz count".into())
                } else {
                    Ok(*size)
                }
            }
            SampleSizes::Variable(vec) => vec
                .get(idx)
                .copied()
                .ok_or_else(|| "Sample index exceeds variable stsz length".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn be_box(tag: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut v = Vec::with_capacity(8 + payload.len());
        v.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
        v.extend_from_slice(tag);
        v.extend_from_slice(payload);
        v
    }

    fn make_hdlr(handler: &[u8; 4]) -> Vec<u8> {
        let mut p = vec![0u8; 20];
        p[8..12].copy_from_slice(handler);
        be_box(b"hdlr", &p)
    }

    #[test]
    fn strips_video_trak_and_compacts_audio_mdat_with_patched_stco() {
        let dir = std::env::temp_dir().join("owlsonic_mp4_remux_test");
        let _ = fs::create_dir_all(&dir);
        let in_path = dir.join("muxed.mp4");
        let out_path = dir.join("audio.m4a");

        // Fake interleaved mdat: [VIDEO 6 bytes][AUDIO1 4 bytes][VIDEO 5 bytes][AUDIO2 3 bytes]
        let video1 = b"VID001";
        let audio1 = b"AUD1";
        let video2 = b"VID02";
        let audio2 = b"AU2";
        let mut mdat_payload = Vec::new();
        mdat_payload.extend_from_slice(video1);
        mdat_payload.extend_from_slice(audio1);
        mdat_payload.extend_from_slice(video2);
        mdat_payload.extend_from_slice(audio2);
        let mdat_box = be_box(b"mdat", &mdat_payload);

        let ftyp = build_m4a_ftyp();
        let mdat_start = ftyp.len() as u32;
        let audio1_offset = mdat_start + 8 + (video1.len() as u32);
        let audio2_offset = audio1_offset + (audio1.len() as u32) + (video2.len() as u32);

        // Video trak (should be dropped!)
        let vide_trak = be_box(b"trak", &be_box(b"mdia", &make_hdlr(b"vide")));

        // Audio trak with 2 chunks: chunk 1 has 2 samples (2B + 2B = 4B), chunk 2 has 1 sample (3B)
        let stsd = be_box(b"stsd", &[0u8; 16]);
        let mut stsc_p = vec![0u8; 8];
        stsc_p[4..8].copy_from_slice(&2u32.to_be_bytes());
        // entry 1: first_chunk=1, samples_per_chunk=2, sdi=1
        stsc_p.extend_from_slice(&1u32.to_be_bytes());
        stsc_p.extend_from_slice(&2u32.to_be_bytes());
        stsc_p.extend_from_slice(&1u32.to_be_bytes());
        // entry 2: first_chunk=2, samples_per_chunk=1, sdi=1
        stsc_p.extend_from_slice(&2u32.to_be_bytes());
        stsc_p.extend_from_slice(&1u32.to_be_bytes());
        stsc_p.extend_from_slice(&1u32.to_be_bytes());
        let stsc = be_box(b"stsc", &stsc_p);

        let mut stsz_p = vec![0u8; 12];
        stsz_p[8..12].copy_from_slice(&3u32.to_be_bytes());
        stsz_p.extend_from_slice(&2u32.to_be_bytes());
        stsz_p.extend_from_slice(&2u32.to_be_bytes());
        stsz_p.extend_from_slice(&3u32.to_be_bytes());
        let stsz = be_box(b"stsz", &stsz_p);

        let mut stco_p = vec![0u8; 8];
        stco_p[4..8].copy_from_slice(&2u32.to_be_bytes());
        stco_p.extend_from_slice(&audio1_offset.to_be_bytes());
        stco_p.extend_from_slice(&audio2_offset.to_be_bytes());
        let stco = be_box(b"stco", &stco_p);

        let mut stbl_p = Vec::new();
        stbl_p.extend_from_slice(&stsd);
        stbl_p.extend_from_slice(&stsc);
        stbl_p.extend_from_slice(&stsz);
        stbl_p.extend_from_slice(&stco);
        let stbl = be_box(b"stbl", &stbl_p);
        let minf = be_box(b"minf", &stbl);
        let mut mdia_p = make_hdlr(b"soun");
        mdia_p.extend_from_slice(&minf);
        let soun_trak = be_box(b"trak", &be_box(b"mdia", &mdia_p));

        let mvhd = be_box(b"mvhd", &[0u8; 32]);
        let mut moov_p = Vec::new();
        moov_p.extend_from_slice(&mvhd);
        moov_p.extend_from_slice(&vide_trak);
        moov_p.extend_from_slice(&soun_trak);
        let moov = be_box(b"moov", &moov_p);

        let mut full_input = Vec::new();
        full_input.extend_from_slice(&ftyp);
        full_input.extend_from_slice(&mdat_box);
        full_input.extend_from_slice(&moov);
        fs::write(&in_path, &full_input).unwrap();

        extract_mp4_audio_to_m4a(&in_path, &out_path).unwrap();

        let output = fs::read(&out_path).unwrap();
        // Verify video payload was completely stripped and audio payload is contiguous!
        assert!(!output.windows(6).any(|w| w == video1));
        assert!(!output.windows(5).any(|w| w == video2));
        assert!(output.ends_with(b"AUD1AU2"));

        // Re-parse output moov to verify vide trak is gone and stco points directly to AUD1 & AU2!
        let top = iter_boxes(&output).unwrap();
        assert_eq!(&top[0].box_type, b"ftyp");
        assert_eq!(&top[1].box_type, b"moov");
        assert_eq!(&top[2].box_type, b"mdat");

        let plan = build_audio_only_moov(&output[top[1].payload_start..top[1].box_end], output.len() as u64).unwrap();
        assert_eq!(plan.chunks.len(), 2);
        let c0 = plan.chunks[0];
        let c1 = plan.chunks[1];
        assert_eq!(&output[c0.offset as usize..(c0.offset + c0.len) as usize], b"AUD1");
        assert_eq!(&output[c1.offset as usize..(c1.offset + c1.len) as usize], b"AU2");

        let _ = fs::remove_dir_all(&dir);
    }
}
