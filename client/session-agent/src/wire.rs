//! Optional lossless output encoding for snapshot-capable clients.
use flate2::{Compress, Compression, Decompress, FlushCompress, FlushDecompress, Status};
use std::io;

pub const MAX_DATA: usize = 16 * 1024;
pub const LARGE_DATA: usize = 64 * 1024;
pub const LARGE_HELLO: &[u8; 4] = b"CCZ3";
pub const PACKED_DATA: u8 = 9;
pub const PACKED_READY: u8 = 10;
pub const PACKED_HELLO: &[u8; 4] = b"CCZ2";

pub struct OutputEncoder {
    codec: Compress,
    buffer: Vec<u8>,
}

impl Default for OutputEncoder {
    fn default() -> Self {
        Self::with_limit(MAX_DATA)
    }
}

impl OutputEncoder {
    pub fn with_limit(limit: usize) -> Self {
        Self {
            codec: Compress::new(Compression::fast(), true),
            buffer: vec![0; limit],
        }
    }
}

impl OutputEncoder {
    /// Each frame is independent. Short, idle or incompressible output stays plain.
    pub fn pack(&mut self, data: &[u8]) -> Option<&[u8]> {
        if !(512..=self.buffer.len()).contains(&data.len()) {
            return None;
        }
        let limit = data.len() - data.len() / 8;
        self.codec.reset();
        let status = self
            .codec
            .compress(data, &mut self.buffer[4..limit], FlushCompress::Finish)
            .ok()?;
        if status != Status::StreamEnd || self.codec.total_in() != data.len() as u64 {
            return None;
        }
        self.buffer[..4].copy_from_slice(&(data.len() as u32).to_le_bytes());
        Some(&self.buffer[..4 + self.codec.total_out() as usize])
    }
}

pub struct OutputDecoder(Decompress, usize);

impl Default for OutputDecoder {
    fn default() -> Self {
        Self::with_limit(MAX_DATA)
    }
}

impl OutputDecoder {
    pub fn with_limit(limit: usize) -> Self {
        Self(Decompress::new(true), limit)
    }

    pub fn unpack(&mut self, packet: &[u8]) -> io::Result<Vec<u8>> {
        let invalid = || {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid compressed output frame",
            )
        };
        let length =
            u32::from_le_bytes(packet.get(..4).ok_or_else(invalid)?.try_into().unwrap()) as usize;
        if !(1..=self.1).contains(&length) || packet.len() > self.1 {
            return Err(invalid());
        }
        self.0.reset(true);
        // One spare byte detects a false original length. Allocation stays bounded.
        let mut data = vec![0; length + 1];
        let status = self
            .0
            .decompress(&packet[4..], &mut data, FlushDecompress::Finish)
            .map_err(|_| invalid())?;
        if status != Status::StreamEnd
            || self.0.total_out() != length as u64
            || self.0.total_in() != (packet.len() - 4) as u64
        {
            return Err(invalid());
        }
        data.truncate(length);
        Ok(data)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn large_frame_requires_the_negotiated_limit() {
        let data = vec![b'x'; LARGE_DATA];
        let mut wide = OutputEncoder::with_limit(LARGE_DATA);
        let packed = wide.pack(&data).unwrap();
        assert_eq!(OutputDecoder::with_limit(LARGE_DATA).unpack(packed).unwrap(), data);
        assert!(OutputDecoder::default().unpack(packed).is_err());
        assert!(OutputEncoder::default().pack(&data).is_none());
    }
    #[test]
    fn bounded_independent_frames() {
        let mut packer = OutputEncoder::default();
        let mut decoder = OutputDecoder::default();
        assert!(packer.pack(b"ACK 1").is_none());
        for len in [512, MAX_DATA, 4095] {
            let data: Vec<u8> = (0..len).map(|i| (i % 23) as u8).collect();
            let packet = packer.pack(&data).unwrap();
            assert_eq!(decoder.unpack(packet).unwrap(), data);
            assert!(decoder.unpack(&packet[..packet.len() - 1]).is_err());
            let mut trailing = packet.to_vec();
            trailing.push(0);
            assert!(decoder.unpack(&trailing).is_err());
            let mut wrong = packet.to_vec();
            wrong[..4].copy_from_slice(&((len - 1) as u32).to_le_bytes());
            assert!(decoder.unpack(&wrong).is_err());
            wrong[..4].copy_from_slice(&u32::MAX.to_le_bytes());
            assert!(decoder.unpack(&wrong).is_err());
        }
    }
}
