//! Little-endian section helpers and the SHA-256 trailer used by every file.

use sha2::{Digest, Sha256};

#[derive(Debug, thiserror::Error)]
pub enum FormatError {
    #[error("bad magic: expected {0}")]
    Magic(&'static str),
    #[error("checksum mismatch")]
    Checksum,
    #[error("truncated or inconsistent file: {0}")]
    Invalid(&'static str),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

pub const DIGEST: usize = 32;

/// Append the SHA-256 of everything written so far.
pub fn seal(buffer: &mut Vec<u8>) {
    let digest = Sha256::digest(&buffer[..]);
    buffer.extend_from_slice(&digest);
}

/// Verify the trailer and return the body without it.
pub fn unseal(data: &[u8]) -> Result<&[u8], FormatError> {
    if data.len() < DIGEST {
        return Err(FormatError::Invalid("shorter than digest"));
    }
    let (body, digest) = data.split_at(data.len() - DIGEST);
    if Sha256::digest(body).as_slice() != digest {
        return Err(FormatError::Checksum);
    }
    Ok(body)
}

pub fn put_u32(buffer: &mut Vec<u8>, value: u32) {
    buffer.extend_from_slice(&value.to_le_bytes());
}

pub fn put_f32(buffer: &mut Vec<u8>, value: f32) {
    buffer.extend_from_slice(&value.to_le_bytes());
}

pub fn pad4(buffer: &mut Vec<u8>) {
    while !buffer.len().is_multiple_of(4) {
        buffer.push(0);
    }
}

/// Sequential reader over a byte slice.
pub struct Reader<'a> {
    data: &'a [u8],
    pub cursor: usize,
}

impl<'a> Reader<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        Self { data, cursor: 0 }
    }

    pub fn bytes(&mut self, count: usize) -> Result<&'a [u8], FormatError> {
        let end = self
            .cursor
            .checked_add(count)
            .filter(|&end| end <= self.data.len())
            .ok_or(FormatError::Invalid("section exceeds file"))?;
        let slice = &self.data[self.cursor..end];
        self.cursor = end;
        Ok(slice)
    }

    pub fn u32(&mut self) -> Result<u32, FormatError> {
        Ok(u32::from_le_bytes(self.bytes(4)?.try_into().unwrap()))
    }

    pub fn u32s(&mut self, count: usize) -> Result<Vec<u32>, FormatError> {
        let bytes = self.bytes(count.checked_mul(4).ok_or(FormatError::Invalid("count"))?)?;
        Ok(bytes
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&c| u32::from_le_bytes(c))
            .collect())
    }

    pub fn f32s(&mut self, count: usize) -> Result<Vec<f32>, FormatError> {
        let bytes = self.bytes(count.checked_mul(4).ok_or(FormatError::Invalid("count"))?)?;
        Ok(bytes
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&c| f32::from_le_bytes(c))
            .collect())
    }

    pub fn align4(&mut self) {
        self.cursor = self.cursor.div_ceil(4) * 4;
    }

    pub fn rest(&self) -> &'a [u8] {
        &self.data[self.cursor.min(self.data.len())..]
    }
}
