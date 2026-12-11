//! LF-framed line transport: one JSON object per line, 4 MiB cap, CRLF tolerated.

use serde::Serialize;
use std::io;
use tokio::io::AsyncReadExt;

pub const MAX_FRAME_BYTES: usize = 4 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FramingError {
    FrameTooLarge,
    InvalidUtf8,
}

impl std::fmt::Display for FramingError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FramingError::FrameTooLarge => write!(f, "frame exceeds {MAX_FRAME_BYTES} byte limit"),
            FramingError::InvalidUtf8 => write!(f, "frame is not valid UTF-8"),
        }
    }
}

impl std::error::Error for FramingError {}

#[derive(Debug, Default)]
pub struct FrameReader {
    buf: Vec<u8>,
}

impl FrameReader {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<String>, FramingError> {
        let mut out = Vec::new();
        self.buf.extend_from_slice(chunk);
        loop {
            let Some(idx) = self.buf.iter().position(|&b| b == b'\n') else {
                break;
            };
            let mut line: Vec<u8> = self.buf.drain(..=idx).collect();
            line.pop();
            if line.last() == Some(&b'\r') {
                line.pop();
            }
            if line.len() > MAX_FRAME_BYTES {
                self.buf.clear();
                return Err(FramingError::FrameTooLarge);
            }
            out.push(
                String::from_utf8(line).map_err(|_| FramingError::InvalidUtf8)?,
            );
        }
        if self.buf.len() > MAX_FRAME_BYTES {
            self.buf.clear();
            return Err(FramingError::FrameTooLarge);
        }
        Ok(out)
    }

    /// True when a partial frame is buffered (mid-frame EOF detection).
    pub fn has_partial(&self) -> bool {
        !self.buf.is_empty()
    }
}

pub fn encode_frame<T: Serialize>(frame: &T) -> io::Result<Vec<u8>> {
    let mut out = serde_json::to_vec(frame)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    out.push(b'\n');
    Ok(out)
}

pub async fn read_all_frames<R: tokio::io::AsyncRead + Unpin>(
    mut reader: R,
    mut on_frame: impl FnMut(String),
) -> Result<(), super::ReadError> {
    let mut fr = FrameReader::new();
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        match reader.read(&mut buf).await {
            Ok(0) => {
                if fr.has_partial() {
                    return Err(super::ReadError::UnexpectedEof);
                }
                return Ok(());
            }
            Ok(n) => match fr.feed(&buf[..n]) {
                Ok(frames) => {
                    for f in frames {
                        on_frame(f);
                    }
                }
                Err(e) => return Err(super::ReadError::Framing(e)),
            },
            Err(e) => return Err(super::ReadError::Io(e)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn feed_all(frames: &mut FrameReader, data: &[u8]) -> Result<Vec<String>, FramingError> {
        frames.feed(data)
    }

    #[test]
    fn splits_lines_and_strips_crlf() {
        let mut fr = FrameReader::new();
        let out = feed_all(&mut fr, b"{\"a\":1}\n{\"b\":2}\r\n{\"c\":").unwrap();
        assert_eq!(out, vec!["{\"a\":1}".to_string(), "{\"b\":2}".to_string()]);
        let out = feed_all(&mut fr, b"3}\n").unwrap();
        assert_eq!(out, vec!["{\"c\":3}".to_string()]);
        assert!(!fr.has_partial());
    }

    #[test]
    fn rejects_oversized_line() {
        let mut fr = FrameReader::new();
        let big = vec![b'x'; MAX_FRAME_BYTES + 1];
        assert!(matches!(fr.feed(&big), Err(FramingError::FrameTooLarge)));
        assert!(!fr.has_partial());
    }

    #[test]
    fn rejects_invalid_utf8() {
        let mut fr = FrameReader::new();
        assert!(matches!(fr.feed(&[0xff, 0x0a]), Err(FramingError::InvalidUtf8)));
    }

    #[test]
    fn encode_appends_lf() {
        let v = serde_json::json!({"jsonrpc":"2.0"});
        assert_eq!(encode_frame(&v).unwrap(), b"{\"jsonrpc\":\"2.0\"}\n".to_vec());
    }
}
