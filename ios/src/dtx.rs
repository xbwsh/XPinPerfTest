//! A single Instruments connection multiplexes RPC replies, Sysmontap plists
//! and raw CoreProfile buffers. Keep the latter opaque until the trace parser.
use crate::archive;
use anyhow::{Result, ensure};
use idevice::ReadWrite;
use serde_json::{Value, json};
use std::{collections::VecDeque, time::Instant};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};

const MAGIC: u32 = 0x1f3d5b79;
const MAX_BYTES: usize = 32 * 1024 * 1024;
const CAPABILITIES: &str = "_notifyOfPublishedCapabilities:";
pub const INFO: u32 = 1;
pub const CONTROL: u32 = 2;
pub const SYSMON: u32 = 3;
pub const FRAMES: u32 = 4;

pub struct Message {
    id: u32,
    conversation: u32,
    pub channel: u32,
    pub kind: u8,
    pub data: Vec<u8>,
    pub received: Instant,
}

fn u32_at(b: &[u8], i: usize) -> u32 {
    u32::from_le_bytes(b[i..i + 4].try_into().unwrap())
}

async fn header(r: &mut (impl AsyncRead + Unpin)) -> Result<[u8; 32]> {
    let mut h = [0; 32];
    r.read_exact(&mut h).await?;
    let len = u32_at(&h, 4);
    ensure!(
        u32_at(&h, 0) == MAGIC && (32..=256).contains(&len),
        "Invalid DTX header"
    );
    if len > 32 {
        r.read_exact(&mut [0; 224][..len as usize - 32]).await?;
    }
    Ok(h)
}

async fn read_message(r: &mut (impl AsyncRead + Unpin)) -> Result<Message> {
    let h = header(r).await?;
    let count = u32_at(&h, 8) >> 16;
    let len = u32_at(&h, 12) as usize;
    ensure!(
        count > 0 && u32_at(&h, 8) & 0xffff == 0 && (16..=MAX_BYTES).contains(&len),
        "Invalid DTX fragment"
    );
    let mut data = vec![0; len];
    if count == 1 {
        r.read_exact(&mut data).await?;
    } else {
        // A fragmented message starts with a length declaration and no body.
        let mut offset = 0;
        for index in 1..count {
            let frag = header(r).await?;
            let n = u32_at(&frag, 12) as usize;
            ensure!(
                u32_at(&frag, 8) == (count << 16) | index
                    && frag[16..28] == h[16..28]
                    && n > 0
                    && n <= len - offset,
                "Invalid DTX fragment order"
            );
            r.read_exact(&mut data[offset..offset + n]).await?;
            offset += n;
        }
        ensure!(offset == len, "Incomplete DTX message");
    }
    let aux = u32_at(&data, 4) as usize;
    ensure!(
        aux <= len - 16 && u32_at(&data, 8) as usize == len - 16,
        "Invalid DTX payload"
    );
    let kind = data[0];
    data.drain(..16 + aux);
    Ok(Message {
        id: u32_at(&h, 16),
        conversation: u32_at(&h, 20),
        channel: u32_at(&h, 24),
        kind,
        data,
        received: Instant::now(),
    })
}

fn words(to: &mut Vec<u8>, values: &[u32]) {
    for v in values {
        to.extend_from_slice(&v.to_le_bytes());
    }
}

pub struct Dtx {
    io: Box<dyn ReadWrite>,
    next_id: u32,
    pending: VecDeque<Message>,
    pending_bytes: usize,
}

impl Dtx {
    pub async fn connect(io: Box<dyn ReadWrite>) -> Result<Self> {
        let mut d = Self {
            io,
            next_id: 1,
            pending: VecDeque::new(),
            pending_bytes: 0,
        };
        d.send(
            0,
            CAPABILITIES,
            &[json!({
                "com.apple.private.DTXBlockCompression":0,
                "com.apple.private.DTXConnection":1,
                "com.apple.instruments.client.processcontrol.capability.terminationCallback":1
            })],
            false,
        )
        .await?;
        let hello = d.read().await?;
        ensure!(
            hello.channel == 0 && archive::decode(&hello.data)? == CAPABILITIES,
            "Instruments 握手失败"
        );
        Ok(d)
    }

    async fn send(
        &mut self,
        channel: u32,
        selector: &str,
        args: &[Value],
        reply: bool,
    ) -> Result<u32> {
        let mut aux = vec![];
        for (i, arg) in args.iter().enumerate() {
            if i == 0 && selector == "_requestChannelWithCode:identifier:" {
                words(&mut aux, &[10, 3, arg.as_u64().unwrap_or_default() as u32]);
            } else {
                let object = archive::encode(arg)?;
                words(&mut aux, &[10, 2, object.len() as u32]);
                aux.extend(object);
            }
        }
        let name = archive::encode(&Value::from(selector))?;
        let aux_len = if aux.is_empty() { 0 } else { aux.len() + 16 } as u32;
        let payload = aux_len + name.len() as u32;
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1);
        let mut bytes = Vec::with_capacity(48 + payload as usize);
        words(
            &mut bytes,
            &[
                MAGIC,
                32,
                1 << 16,
                payload + 16,
                id,
                0,
                channel,
                reply as u32,
                2,
                aux_len,
                payload,
                0,
            ],
        );
        if aux_len > 0 {
            words(&mut bytes, &[0x1f0, 0, aux.len() as u32, 0]);
            bytes.extend(aux);
        }
        bytes.extend(name);
        self.io.write_all(&bytes).await?;
        self.io.flush().await?;
        Ok(id)
    }

    async fn read(&mut self) -> Result<Message> {
        let mut msg = read_message(&mut self.io).await?;
        msg.channel = (msg.channel as i32).unsigned_abs();
        Ok(msg)
    }

    pub async fn next(&mut self) -> Result<Message> {
        if let Some(msg) = self.pending.pop_front() {
            self.pending_bytes -= msg.data.len();
            return Ok(msg);
        }
        self.read().await
    }

    pub async fn call(&mut self, channel: u32, selector: &str, args: &[Value]) -> Result<Value> {
        let id = self.send(channel, selector, args, true).await?;
        loop {
            let msg = self.read().await?;
            if msg.conversation == 1 && msg.id == id && msg.channel == channel {
                ensure!(msg.kind != 4, "Instruments 无法执行 {selector}");
                return archive::decode(&msg.data);
            }
            // Preserve tap deliveries in wire order during process lookup.
            if msg.conversation == 0 && matches!(msg.channel, SYSMON | FRAMES) {
                self.pending_bytes += msg.data.len();
                ensure!(
                    self.pending_bytes <= MAX_BYTES && self.pending.len() < 512,
                    "Instruments 消息积压"
                );
                self.pending.push_back(msg);
            }
        }
    }

    pub async fn open(&mut self, n: u32, name: &str) -> Result<()> {
        self.call(
            0,
            "_requestChannelWithCode:identifier:",
            &[
                n.into(),
                format!("com.apple.instruments.server.services.{name}").into(),
            ],
        )
        .await?;
        Ok(())
    }

    pub async fn start(&mut self, channel: u32, config: Value) -> Result<()> {
        self.send(channel, "setConfig:", &[config], false).await?;
        self.send(channel, "start", &[], false).await?;
        Ok(())
    }

    pub async fn stop(&mut self, channel: u32) {
        let _ = self.send(channel, "stop", &[], false).await;
    }

    pub async fn graphics(&mut self, channel: u32, enabled: bool) -> Result<()> {
        if enabled {
            self.send(channel, "startSamplingAtTimeInterval:", &[json!(0.0)], true).await?;
        } else {
            self.send(channel, "stopSampling", &[], false).await?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn packet(channel: u32, reply: u32, body: &[u8], split: Option<usize>) -> Vec<u8> {
        let mut payload = Vec::new();
        words(&mut payload, &[2, 4, body.len() as u32 + 4, 0, 123]);
        payload.extend(body);
        let mut wire = Vec::new();
        let count = if split.is_some() { 3 } else { 1 };
        let hdr = |idx: u32, len: usize| {
            [
                MAGIC,
                32,
                count << 16 | idx,
                len as u32,
                5,
                reply,
                channel,
                0,
            ]
        };
        words(&mut wire, &hdr(0, payload.len()));
        if let Some(n) = split {
            words(&mut wire, &hdr(1, n));
            wire.extend_from_slice(&payload[..n]);
            words(&mut wire, &hdr(2, payload.len() - n));
            wire.extend_from_slice(&payload[n..]);
        } else {
            wire.extend(payload);
        }
        wire
    }

    #[tokio::test]
    async fn reconstruct_payload_excluding_aux_and_reject_inconsistent_lengths() {
        let data = [14, 31, 78, 10, 0, 0, 255];
        for split in [None, Some(1), Some(16), Some(22)] {
            let wire = packet(FRAMES, 0, &data, split);
            let msg = read_message(&mut wire.as_slice()).await.unwrap();
            assert_eq!(msg.kind, 2);
            assert_eq!(msg.data, data);
            assert_eq!(msg.channel, FRAMES);
            assert!(read_message(&mut &wire[..wire.len() - 1]).await.is_err());
        }
        for (pos, value, split) in [
            (0, 0, None),
            (12, u32::MAX, None),
            (36, 100, None),
            (40, 100, None),
            (40, 3 << 16 | 2, Some(16)),
            (48, 7, Some(16)),
            (44, 1024, Some(16)),
        ] {
            let mut wire = packet(FRAMES, 0, &data, split);
            wire[pos..pos + 4].copy_from_slice(&value.to_le_bytes());
            assert!(read_message(&mut wire.as_slice()).await.is_err());
        }
    }

    #[tokio::test]
    async fn process_lookup_preserves_interleaved_tap_messages() {
        let (local, mut server) = tokio::io::duplex(4096);
        let mut dt = Dtx {
            io: Box::new(local),
            next_id: 5,
            pending: VecDeque::new(),
            pending_bytes: 0,
        };
        let operation = async {
            let request = read_message(&mut server).await.unwrap();
            assert_eq!(
                archive::decode(&request.data).unwrap(),
                "processIdentifierForBundleIdentifier:"
            );
            let frame = packet(FRAMES.wrapping_neg(), 0, &[1, 2, 3, 4], Some(10));
            let system = packet(SYSMON.wrapping_neg(), 0, b"sample", None);
            let pid = packet(CONTROL, 1, &archive::encode(&json!(9)).unwrap(), None);
            // Split a reply across the soft deadline, mid-header. Restarting
            // the read instead of resuming it would corrupt the packet.
            server.write_all(&[frame, system].concat()).await.unwrap();
            server.write_all(&pid[..11]).await.unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
            server.write_all(&pid[11..]).await.unwrap();
        };
        let args = [json!("org.example.game")];
        let (result, ()) = tokio::join!(
            async {
                let query = dt.call(CONTROL, "processIdentifierForBundleIdentifier:", &args);
                tokio::pin!(query);
                assert!(tokio::time::timeout(std::time::Duration::from_millis(5), &mut query).await.is_err());
                query.await
            },
            operation
        );
        assert_eq!(result.unwrap(), 9);
        assert_eq!(dt.pending_bytes, 10);
        let msg = dt.next().await.unwrap();
        assert_eq!(msg.channel, FRAMES);
        assert_eq!(msg.data, [1, 2, 3, 4]);
        assert_eq!(dt.next().await.unwrap().channel, SYSMON);
        assert_eq!(dt.pending_bytes, 0);
    }
}
