pub mod client;
pub mod dto;
pub mod framing;

use std::io;

#[derive(Debug)]
pub enum ReadError {
    Io(io::Error),
    Framing(framing::FramingError),
    UnexpectedEof,
}

impl std::fmt::Display for ReadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ReadError::Io(e) => write!(f, "io error: {e}"),
            ReadError::Framing(e) => write!(f, "framing error: {e}"),
            ReadError::UnexpectedEof => write!(f, "mid-frame EOF"),
        }
    }
}

impl std::error::Error for ReadError {}
