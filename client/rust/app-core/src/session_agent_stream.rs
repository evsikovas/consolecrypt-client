//! A terminal channel over the private session socket on an authenticated SSH transport.
use crate::{AppError, AppResult};
use bytes::Bytes;
use cc_ssh_core::{ShellChannel, ShellEvent, ShellInput, SshSession, SshStream};
use std::io::{self, ErrorKind};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::mpsc;

#[allow(dead_code)]
#[path = "../../../session-agent/src/wire.rs"]
mod wire;

pub(super) async fn attach(
    ssh: &SshSession,
    path: &str,
    large: bool,
) -> AppResult<(ShellChannel, &'static str)> {
    let offers = [
        ("CCZ3", wire::LARGE_DATA),
        ("CCZ2", wire::MAX_DATA),
        ("CCP2", wire::MAX_DATA),
    ];
    for (protocol, limit) in &offers[usize::from(!large)..] {
        let mut stream = ssh.open_direct_streamlocal(path).await?;
        let mut hello = [0xff; 12];
        hello[..4].copy_from_slice(protocol.as_bytes());
        stream.write_all(&hello).await?;
        let packed = *protocol != "CCP2";
        if packed {
            let mut first = [0];
            match stream.read(&mut first).await {
                Ok(0) => continue,
                Err(e) if e.kind() == ErrorKind::ConnectionReset => continue,
                Err(e) => return Err(e.into()),
                Ok(_) => {}
            }
            let mut rest = [0; 12];
            stream.read_exact(&mut rest).await?;
            if first[0] != wire::PACKED_READY || rest[..8] != [0xff; 8] || rest[8..] != [0; 4] {
                return Err(AppError::invalid(
                    "session_agent",
                    "invalid transport acknowledgement",
                ));
            }
        }
        // Both legacy ownership refusals and current capacity refusals follow negotiation.
        // Wait for the snapshot geometry before accepting input or creating a local tab.
        let mut header = [0; 13];
        stream.read_exact(&mut header).await?;
        if header[0] == 7 {
            // Match only the two known reasons. A remote peer must not control
            // the text in the UI or the size of an allocation here.
            let length = u32::from_le_bytes(header[9..].try_into().unwrap()) as usize;
            let mut reason = [0; 64];
            if length > reason.len() {
                return Err(AppError::invalid("session_agent", "invalid attach refusal"));
            }
            stream.read_exact(&mut reason[..length]).await?;
            let rule = match &reason[..length] {
                b"session viewer limit reached" => "session viewer limit reached",
                b"another client owns terminal input" => "another viewer is attached",
                _ => "invalid attach refusal",
            };
            return Err(AppError::invalid("session_agent", rule));
        }
        if header[0] != 8 || header[9..] != 4u32.to_le_bytes() {
            return Err(AppError::invalid(
                "session_agent",
                "missing initial snapshot geometry",
            ));
        }
        let mut geometry = [0; 4];
        stream.read_exact(&mut geometry).await?;
        let sequence = u64::from_le_bytes(header[1..9].try_into().unwrap());
        return Ok((terminal(stream, sequence, *limit, packed), protocol));
    }
    Err(AppError::invalid(
        "session_agent",
        "unsupported terminal protocol",
    ))
}

fn terminal(stream: SshStream, sequence: u64, limit: usize, packed: bool) -> ShellChannel {
    let (channel, mut remote) = ShellChannel::pair(64);
    tokio::spawn(async move {
        let (reader, writer) = tokio::io::split(stream);
        // Keep framing reads in an independent future. Receiving an input event
        // must never cancel a partially completed read_exact and lose its prefix.
        let ended = tokio::select! {
            result = output(reader, &remote.events, sequence, limit, packed) => result,
            result = input(writer, &mut remote.inputs) => result,
        };
        if ended.is_err() {
            let _ = remote.events.send(ShellEvent::Eof).await;
        }
        let _ = remote.events.send(ShellEvent::Closed).await;
    });
    channel
}

async fn input(
    mut writer: impl AsyncWrite + Unpin,
    inputs: &mut mpsc::Receiver<ShellInput>,
) -> io::Result<()> {
    while let Some(input) = inputs.recv().await {
        match input {
            ShellInput::Data(bytes) => {
                for chunk in bytes.chunks(64 * 1024) {
                    writer.write_u8(16).await?;
                    writer.write_u32_le(chunk.len() as u32).await?;
                    writer.write_all(chunk).await?;
                }
            }
            ShellInput::Resize { cols, rows, .. } => {
                writer.write_all(&[17, 4, 0, 0, 0]).await?;
                writer.write_u16_le(rows.clamp(1, 256) as u16).await?;
                writer.write_u16_le(cols.clamp(2, 512) as u16).await?;
            }
            ShellInput::Eof | ShellInput::Close => break,
        }
    }
    writer.shutdown().await
}

async fn output(
    mut reader: impl AsyncRead + Unpin,
    events: &mpsc::Sender<ShellEvent>,
    mut sequence: u64,
    limit: usize,
    packed: bool,
) -> io::Result<()> {
    let mut decoder = wire::OutputDecoder::with_limit(limit);
    loop {
        let kind = reader.read_u8().await?;
        let offset = reader.read_u64_le().await?;
        let length = reader.read_u32_le().await? as usize;
        if length > limit {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                "terminal frame exceeds negotiated limit",
            ));
        }
        let mut data = vec![0; length];
        reader.read_exact(&mut data).await?;
        match kind {
            8 if length == 4 => {
                sequence = offset;
                continue;
            }
            4 | 5 => sequence = offset,
            2 if length == 0 && offset == sequence => return Ok(()),
            1 | wire::PACKED_DATA if offset == sequence => {
                if kind == wire::PACKED_DATA {
                    if !packed {
                        return Err(io::Error::new(
                            ErrorKind::InvalidData,
                            "unexpected compressed frame",
                        ));
                    }
                    data = decoder.unpack(&data)?;
                }
                sequence = sequence.checked_add(data.len() as u64).ok_or_else(|| {
                    io::Error::new(ErrorKind::InvalidData, "terminal offset overflow")
                })?;
            }
            _ => {
                return Err(io::Error::new(
                    ErrorKind::InvalidData,
                    "invalid terminal frame or replay offset",
                ))
            }
        }
        if !data.is_empty()
            && events
                .send(ShellEvent::Data(Bytes::from(data)))
                .await
                .is_err()
        {
            return Ok(());
        }
    }
}
