use std::fs;
use std::path::Path;

use lofty::config::WriteOptions;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::picture::{MimeType, Picture, PictureType};
use lofty::probe::Probe;
use lofty::tag::{Accessor, Tag};

pub struct MetadataPayload<'a> {
    pub title: Option<&'a str>,
    pub artist: Option<&'a str>,
    pub album: Option<&'a str>,
    pub year: Option<u32>,
    pub cover_path: Option<&'a Path>,
}

fn detect_image_mime(bytes: &[u8]) -> Option<MimeType> {
    if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
        Some(MimeType::Jpeg)
    } else if bytes.len() >= 8 && &bytes[0..8] == b"\x89PNG\r\n\x1a\n" {
        Some(MimeType::Png)
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some(MimeType::Bmp) // WebP isn't standard in ID3/MP4 ilst; reject below.
    } else {
        None
    }
}

/// Writes audio tags and optional front cover art atomically using `lofty`
/// without spawning FFmpeg.
pub fn write_audio_tags(audio_path: &Path, meta: &MetadataPayload<'_>) -> Result<(), String> {
    if !audio_path.exists() {
        return Err("Audio file does not exist".into());
    }
    let tmp_ext = match audio_path.extension().and_then(|s| s.to_str()) {
        Some(ext) if !ext.is_empty() => format!("tagged_tmp.{ext}"),
        _ => "tagged_tmp".to_string(),
    };
    let tmp_path = audio_path.with_extension(tmp_ext);
    fs::copy(audio_path, &tmp_path).map_err(|e| format!("copy temp audio: {e}"))?;

    let result = (|| -> Result<(), String> {
        let mut tagged_file = Probe::open(&tmp_path)
            .map_err(|e| format!("open probe: {e}"))?
            .read()
            .map_err(|e| format!("read audio container: {e}"))?;

        let tag_type = tagged_file.primary_tag_type();
        if tagged_file.tag(tag_type).is_none() {
            tagged_file.insert_tag(Tag::new(tag_type));
        }
        let tag = tagged_file
            .tag_mut(tag_type)
            .ok_or_else(|| "Failed to create primary tag".to_string())?;

        if let Some(t) = meta.title.map(str::trim).filter(|s| !s.is_empty()) {
            tag.set_title(t.to_string());
        }
        if let Some(a) = meta.artist.map(str::trim).filter(|s| !s.is_empty()) {
            tag.set_artist(a.to_string());
        }
        if let Some(al) = meta.album.map(str::trim).filter(|s| !s.is_empty()) {
            tag.set_album(al.to_string());
        }
        if let Some(y) = meta.year.filter(|&y| y > 0) {
            tag.set_year(y);
        }

        if let Some(cover) = meta.cover_path {
            if cover.exists() {
                if let Ok(bytes) = fs::read(cover) {
                    if let Some(mime) = detect_image_mime(&bytes) {
                        if matches!(mime, MimeType::Jpeg | MimeType::Png) {
                            tag.remove_picture_type(PictureType::CoverFront);
                            tag.push_picture(Picture::new_unchecked(
                                PictureType::CoverFront,
                                Some(mime),
                                None,
                                bytes,
                            ));
                        }
                    }
                }
            }
        }

        tagged_file
            .save_to_path(&tmp_path, WriteOptions::default())
            .map_err(|e| format!("save tags: {e}"))?;

        let len = fs::metadata(&tmp_path)
            .map_err(|e| format!("stat tagged file: {e}"))?
            .len();
        if len == 0 {
            return Err("Tagged output is empty".into());
        }
        Ok(())
    })();

    if let Err(e) = result {
        let _ = fs::remove_file(&tmp_path);
        return Err(e);
    }

    fs::rename(&tmp_path, audio_path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("rename tagged file: {e}")
    })
}

/// Extracts embedded cover art from an audio file directly to `output_path`
/// without spawning FFmpeg.
pub fn extract_embedded_artwork(audio_path: &Path, output_path: &Path) -> Result<(), String> {
    let tagged_file = Probe::open(audio_path)
        .map_err(|e| format!("open probe: {e}"))?
        .read()
        .map_err(|e| format!("read audio container: {e}"))?;

    let picture = tagged_file
        .primary_tag()
        .and_then(|tag| {
            tag.pictures()
                .iter()
                .find(|p| p.pic_type() == PictureType::CoverFront)
                .or_else(|| tag.pictures().first())
        })
        .or_else(|| {
            tagged_file.tags().iter().find_map(|tag| {
                tag.pictures()
                    .iter()
                    .find(|p| p.pic_type() == PictureType::CoverFront)
                    .or_else(|| tag.pictures().first())
            })
        })
        .ok_or_else(|| "No embedded picture found".to_string())?;

    let data = picture.data();
    if data.is_empty() {
        return Err("Embedded picture is empty".into());
    }
    if let Some(parent) = output_path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir artwork: {e}"))?;
    }
    let tmp_path = output_path.with_extension("art_tmp");
    fs::write(&tmp_path, data).map_err(|e| format!("write artwork: {e}"))?;
    fs::rename(&tmp_path, output_path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("rename artwork: {e}")
    })
}
