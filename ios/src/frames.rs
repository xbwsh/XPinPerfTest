//! Presentation timestamps come from the device clock. Use arrival time only
//! for liveness. A Wi-Fi burst can contain frames from multiple sample periods.
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use std::{
    cmp::Reverse,
    collections::{BinaryHeap, HashMap, VecDeque},
};

const V2: [u8; 4] = 0x55aa0200u32.to_le_bytes();
const STACKSHOT: [u8; 4] = 0x59a25807u32.to_le_bytes();
const PRESENTED_FRAME: u32 = 0x31ca0145;
const FRAME_TIMEOUT: f64 = 3.0;

pub fn supported(version: &str) -> bool {
    // This callback and argument layout have been checked on iOS 27.3.x.
    // Select the process dynamically, never by an allowlist of applications.
    version.split('.').take(2).eq(["27", "3"])
}

pub fn config() -> Value {
    json!({"tc":[{"kdf2":[0x31ca0000,0x07000000,0x07020000],
        "ta":[[0],[2]],"tk":3,"uuid":uuid::Uuid::new_v4().to_string()}],
        "rp":100,"bm":0,"ur":100})
}

// Only standalone CLI samples need a cumulative statistic. In the app,
// Swift owns all editable interval batches, including resets and undo.
#[derive(Default)]
struct Low {
    slow: BinaryHeap<Reverse<u64>>,
    others: BinaryHeap<u64>,
    sum: f64,
}
impl Low {
    fn add(&mut self, seconds: f64) {
        // Positive finite doubles preserve their ordering as unsigned bits.
        let target = (self.slow.len() + self.others.len()) / 100 + 1;
        let mut value = seconds.to_bits();
        if let Some(mut min) = self.slow.peek_mut()
            && value > min.0
        {
            std::mem::swap(&mut value, &mut min.0);
            self.sum += seconds - f64::from_bits(value);
        }
        self.others.push(value);
        if self.slow.len() < target {
            let next = self.others.pop().unwrap();
            self.slow.push(Reverse(next));
            self.sum += f64::from_bits(next);
        }
    }

    fn fps(&self) -> Option<f64> {
        (self.slow.len() + self.others.len() >= 100).then(|| self.slow.len() as f64 / self.sum)
    }
}

#[derive(Default)]
pub struct Frames {
    available: bool,
    failed: bool,
    pid: Option<u64>,
    pending: VecDeque<(f64, f64)>,
    window: VecDeque<f64>,
    last_received: Option<f64>,
    reset_floor: Option<f64>,
    rebaseline: bool,
    pub segment: u64,
    standalone: Option<Low>,
}

impl Frames {
    pub fn new(available: bool, batches: bool) -> Self {
        Self {
            available,
            standalone: (!batches).then(Low::default),
            ..Self::default()
        }
    }

    pub fn select(&mut self, pid: Option<u64>) {
        if self.pid != pid {
            self.pid = pid;
            self.clear();
        }
    }

    pub fn reset_at(&mut self, end: Option<f64>) {
        self.clear();
        self.reset_floor = end;
        self.rebaseline = end.is_none();
    }

    pub fn clear(&mut self) {
        self.pending.clear();
        self.window.clear();
        self.last_received = None;
        self.segment += 1;
        if let Some(low) = &mut self.standalone {
            *low = Low::default();
        }
    }

    pub fn fail(&mut self) {
        self.clear();
        self.failed = true;
    }

    fn push(&mut self, pid: u64, time: f64, received: f64) {
        if self.pid != Some(pid)
            || !time.is_finite()
            || time <= 0.0
            || self.reset_floor.is_some_and(|floor| time <= floor)
            || self.pending.back().is_some_and(|(t, _)| time <= *t)
            || self.window.back().is_some_and(|t| time <= *t)
        {
            return;
        }
        self.pending.push_back((time, received));
    }

    pub fn sample(&mut self, now: f64, device_time: Option<f64>) -> Value {
        if !self.available {
            return json!({"gameFPSStatus":"当前 iOS 版本的帧追踪尚未验证"});
        }
        if self.failed {
            return json!({"gameFPSStatus":"应用帧追踪不可用"});
        }
        if self.pid.is_none() {
            return json!({"gameFPSStatus":"请在 iPhone 上打开所选应用"});
        }
        if self.rebaseline {
            self.reset_floor = device_time.or_else(|| self.pending.back().map(|p| p.0));
            self.rebaseline = self.reset_floor.is_none();
            self.pending.clear();
            return json!({"gameFPSStatus":"正在重建帧时间基线","gameIntervalsNS":[]});
        }
        let end = device_time
            .filter(|t| {
                t.is_finite()
                    && !self
                        .pending
                        .front()
                        .is_some_and(|(time, _)| time - *t > 12.0)
            })
            .unwrap_or(f64::INFINITY);
        let mut fresh = false;
        let mut ns = vec![];
        while self.pending.front().is_some_and(|(time, _)| *time <= end) {
            let (time, received) = self.pending.pop_front().unwrap();
            if let Some(last) = self.window.back() {
                let dt = time - *last;
                if dt > FRAME_TIMEOUT {
                    self.window.clear();
                } else if let Some(low) = &mut self.standalone {
                    low.add(dt);
                } else {
                    ns.push(((dt * 1e9).round_ties_even() as u64).max(1));
                }
            }
            self.window.push_back(time);
            while self.window.front().is_some_and(|t| *t < time - 1.0) {
                self.window.pop_front();
            }
            self.last_received = Some(received);
            fresh = true;
        }
        if self
            .last_received
            .is_some_and(|last| now - last > FRAME_TIMEOUT)
        {
            self.window.clear();
            self.last_received = None;
        }
        let mut out = json!({});
        if let Some(low) = &self.standalone {
            if let Some(value) = low.fps() {
                out["gameLowFPS"] = value.into();
            }
        } else {
            out["gameIntervalsNS"] = ns.into();
        }
        if fresh && self.window.len() >= 2 {
            let dt = self.window.back().unwrap() - self.window.front().unwrap();
            if dt >= 0.75 {
                out["gameFPS"] = ((self.window.len() - 1) as f64 / dt).into();
                return out;
            }
        }
        out["gameFPSStatus"] = "等待应用呈现帧".into();
        out
    }
}

fn word(buf: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes(buf[offset..offset + 4].try_into().unwrap())
}
fn long(buf: &[u8], offset: usize) -> u64 {
    u64::from_le_bytes(buf[offset..offset + 8].try_into().unwrap())
}

#[derive(Default)]
pub struct Trace {
    threads: HashMap<u64, u64>,
    remainder: Vec<u8>,
    started: bool,
}

impl Trace {
    // kcdata task containers own thread containers. Only extract the PID and
    // thread ID. No symbols, paths, stacks or names are stored.
    fn stackshot(&mut self, mut data: &[u8]) -> Result<()> {
        let mut tasks = vec![];
        let mut pid = None;
        while data.len() >= 16 {
            let tag = word(data, 0);
            let size = word(data, 4) as usize;
            let id = long(data, 8);
            ensure!(size <= data.len() - 16, "Incomplete stackshot");
            let body = &data[16..16 + size];
            match tag {
                0x13 if size >= 4 => {
                    let kind = word(body, 0);
                    tasks.push(kind);
                    if kind == 0x903 {
                        pid = None;
                    }
                    if kind == 0x904
                        && let Some(p) = pid
                    {
                        self.threads.insert(id, p);
                    }
                }
                0x14 => {
                    if tasks.pop() == Some(0x903) {
                        pid = None;
                    }
                }
                0x905 if size >= 88 => {
                    pid = Some(word(body, 84) as u64);
                }
                _ => (),
            }
            data = &data[16 + size..];
        }
        Ok(())
    }

    pub fn feed(&mut self, frames: &mut Frames, mut data: &[u8], received: f64) -> Result<()> {
        if data.is_empty() {
            return Ok(());
        }
        if data.starts_with(STACKSHOT.as_slice()) {
            return self.stackshot(data);
        }
        if data.starts_with(&V2) {
            ensure!(
                data.len() >= 288 && word(data, 20) & 1 != 0,
                "Unsupported trace header"
            );
            let end = 288 + word(data, 4) as usize * 32;
            let aligned = end.next_multiple_of(4096);
            ensure!(aligned <= data.len(), "Incomplete trace header");
            if self.started {
                frames.clear();
                self.threads.clear();
            }
            for row in data[288..end].as_chunks::<32>().0 {
                self.threads.insert(long(row, 0), word(row, 8) as u64);
            }
            self.started = true;
            self.remainder.clear();
            data = &data[aligned..];
        }
        ensure!(self.started, "Unsupported trace version");
        if !self.remainder.is_empty() {
            let n = (64 - self.remainder.len()).min(data.len());
            self.remainder.extend_from_slice(&data[..n]);
            if self.remainder.len() < 64 {
                return Ok(());
            }
            let event = std::mem::take(&mut self.remainder);
            self.event(frames, &event, received);
            data = &data[n..];
        }
        let (events, remainder) = data.as_chunks::<64>();
        for row in events {
            self.event(frames, row, received);
        }
        self.remainder.extend_from_slice(remainder);
        Ok(())
    }

    fn event(&mut self, frames: &mut Frames, row: &[u8], received: f64) {
        let debug = word(row, 48);
        let tid = long(row, 40);
        if debug == PRESENTED_FRAME {
            if let Some(&pid) = self.threads.get(&tid) {
                frames.push(pid, f64::from_bits(long(row, 24)), received);
            }
            return;
        }
        match debug & !3 {
            0x07000004 => {
                self.threads.insert(long(row, 8), long(row, 16));
            }
            0x07000008 | 0x07000010 => {
                self.threads.insert(tid, long(row, 8));
            }
            0x07020008 => frames.clear(),
            _ => (),
        }
    }
}
#[cfg(test)]
#[path = "frames_tests.rs"]
mod tests;
