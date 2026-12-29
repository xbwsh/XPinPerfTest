//! Presentation timestamps come from the device clock. Use arrival time only
//! for liveness. A Wi-Fi burst can contain frames from multiple sample periods.
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use std::{
    cmp::Reverse,
    collections::{BinaryHeap, HashMap, VecDeque},
};

#[path = "output.rs"]
mod output;

const V2: [u8; 4] = 0x55aa0200u32.to_le_bytes();
const STACKSHOT: [u8; 4] = 0x59a25807u32.to_le_bytes();
const PRESENTED_FRAME: u32 = 0x31ca0145;
const FRAME_TIMEOUT: f64 = 3.0;

pub fn supported(version: &str) -> bool {
    // This callback and argument layout have been checked on iOS 27.3.x.
    // Select the process dynamically, never by an allowlist of applications.
    can_probe(version) && version.split('.').take(2).eq(["27", "3"])
}

// Version alone never authorizes a different CoreProfile layout. Permit a
// bounded, in-session check, including future OS releases.
fn can_probe(version: &str) -> bool {
    let mut parts = version.split('.');
    parts.next().is_some_and(|n| n.parse::<u32>().is_ok_and(|major| major >= 16))
        && parts.next().is_some_and(|n| n.parse::<u32>().is_ok())
        && parts.all(|n| n.parse::<u32>().is_ok())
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
    probe: bool,
    verified: bool,
    proof: Option<(f64, f64, usize)>,
    pid: Option<u64>,
    output: Option<output::Output>,
    pending: VecDeque<(f64, f64, Option<output::Size>)>,
    window: VecDeque<f64>,
    last_received: Option<f64>,
    // Device-clock boundaries for consecutive foreground observations of the target.
    last_active: Option<f64>,
    continuous_from: Option<f64>,
    reset_floor: Option<f64>,
    rebaseline: bool,
    pub segment: u64,
    trace_losses: u64,
    repeated: u64,
    standalone: Option<Low>,
}

impl Frames {
    pub fn config(&mut self, output_tick: Option<f64>) -> Value {
        let mut filters = vec![0x31ca0000u32, 0x07000000, 0x07020000];
        self.output = output_tick.filter(|t| t.is_finite() && *t > 0.).map(output::Output::new);
        if self.output.is_some() {
            filters.push(output::METAL);
        }
        json!({"tc":[{"kdf2":filters,
            "ta":[[0],[2]],"tk":3,"uuid":uuid::Uuid::new_v4().to_string()}],
            "rp":100,"bm":0,"ur":100})
    }

    pub fn for_device(version: &str, batches: bool, has_clock: bool, has_foreground: bool) -> Self {
        let known = supported(version);
        let probe = !known && has_clock && has_foreground && can_probe(version);
        let mut frames = Self::new(known || probe, batches);
        frames.probe = probe;
        frames
    }

    pub fn can_start(&self) -> bool {
        self.available
    }

    pub fn tracks_output(&self) -> bool {
        self.output.is_some() && !self.failed
    }

    pub fn fallback_config(&mut self) -> Option<Value> {
        if !self.tracks_output() { return None; }
        self.clear();
        Some(self.config(None))
    }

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
        self.verified = false;
        self.proof = None;
        self.pending.clear();
        if let Some(output) = self.output.as_mut() { output.clear(); }
        self.trace_losses = 0;
        self.repeated = 0;
        self.window.clear();
        self.last_received = None;
        self.last_active = None;
        self.continuous_from = None;
        self.segment += 1;
        if let Some(low) = &mut self.standalone {
            *low = Low::default();
        }
    }

    pub fn fail(&mut self) {
        self.clear();
        self.failed = true;
    }

    #[cfg(test)]
    fn push(&mut self, pid: u64, time: f64, received: f64) {
        self.enqueue(pid, time, received, None);
    }

    fn enqueue(&mut self, pid: u64, time: f64, received: f64, size: Option<output::Size>) {
        if self.failed || self.pid != Some(pid)
            || !time.is_finite()
            || time <= 0.0
            || self.reset_floor.is_some_and(|floor| time <= floor)
        {
            return;
        }
        if self.pending.back().is_some_and(|(t, ..)| time <= *t)
            || self.window.back().is_some_and(|t| time <= *t)
        {
            self.repeated += 1;
            return;
        }
        if self.probe && self.pending.len() >= 8192 {
            self.fail();
            return;
        }
        self.pending.push_back((time, received, size));
    }

    pub fn observe_foreground(&mut self, end: Option<f64>, foreground: bool) {
        if self.probe && (!foreground || !end.is_some_and(|t| t.is_finite() && t > 0.)
            || matches!((self.last_active, end), (Some(a), Some(b)) if b <= a))
        {
            if self.last_active.is_some() || !self.pending.is_empty() {
                self.clear();
            }
            return;
        }
        let current = end.filter(|_| foreground && self.pid.is_some());
        if !matches!((self.last_active, current), (Some(a), Some(b)) if b > a && b - a <= 2.0) {
            self.continuous_from = current;
        }
        self.last_active = current;
    }

    fn covers(&self, time: f64) -> bool {
        self.continuous_from.is_some_and(|start| start <= time)
            && self.last_active.is_some_and(|end| time <= end)
    }

    fn waiting(&self, normal: &'static str) -> &'static str {
        // Xcode may acquire kperf without signalling an error to our tap.
        // A static scene is also possible, so avoid attributing a cause.
        if self.window.is_empty()
            && self.proof.is_none()
            && self.pending.is_empty()
            && matches!((self.continuous_from, self.last_active), (Some(a), Some(b)) if b - a >= 5.)
        {
            return "前台应用持续无帧，请确认画面在动，并检查 Instruments 等追踪任务是否正在运行";
        }
        normal
    }

    // Feed only the selected PID's V2 presentation events. Require two
    // different Sysmontap windows with advancing, clock-aligned events.
    // Never replay warm-up frames into the first measurable window.
    fn validate_window(&mut self) -> bool {
        let Some(end) = self.last_active else { return false };
        if self.pending.front().is_some_and(|(t, ..)| *t < end - 12.)
            || self.pending.back().is_some_and(|(t, ..)| *t > end + 12.)
        {
            self.clear();
            return false;
        }
        if self.verified {
            let mut previous = self.window.back().copied();
            for &(time, ..) in self.pending.iter().take_while(|(t, ..)| *t <= end) {
                if previous.is_some_and(|p| time - p < 0.001) {
                    self.clear();
                    return false;
                }
                previous = Some(time);
            }
            return true;
        }
        let mut previous = None;
        let mut count = 0usize;
        while self.pending.front().is_some_and(|(t, ..)| *t <= end) {
            let (time, ..) = self.pending.pop_front().unwrap();
            if time < end - 1.5 {
                continue;
            }
            if previous.is_some_and(|p| time - p < 0.001) {
                self.proof = None;
                return false;
            }
            previous = Some(time);
            count += 1;
        }
        if let Some(last) = previous {
            if let Some((window, stamp, seen)) = self.proof
                && end > window && end - window <= 2.0
                && last > stamp && ((last - stamp) - (end - window)).abs() < 0.5
                && count >= 3 && seen >= 3 && count + seen >= 12
            {
                self.verified = true;
            }
            self.proof = Some((end, last, count));
        } else {
            self.proof = None;
        }
        false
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
        if self.probe && !self.validate_window() {
            return json!({"gameFPSStatus": self.waiting("正在核对前台进程和 iOS 帧时间戳")});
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
                        .is_some_and(|(time, ..)| time - *t > 12.0)
            })
            .unwrap_or(f64::INFINITY);
        let mut fresh = false;
        let mut ns = vec![];
        let mut ends = vec![];
        let mut cuts = vec![];
        // Match at the same device-clock boundary as FPS, never to a future
        // frame already received in the same Wi-Fi burst.
        let mut output = None;
        let mut streak = 0;
        while self.pending.front().is_some_and(|(time, ..)| *time <= end) {
            let (time, received, size) = self.pending.pop_front().unwrap();
            streak = if size == output { streak + 1 } else { 1 };
            output = size;
            if let Some(last) = self.window.back() {
                let dt = time - *last;
                if dt > FRAME_TIMEOUT && !(self.covers(*last) && self.covers(time)) {
                    cuts.push(ns.len());
                    self.window.clear();
                } else if let Some(low) = &mut self.standalone {
                    low.add(dt);
                } else {
                    ends.push((time * 1e9).round_ties_even() as i64);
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
            && !self.window.back().is_some_and(|time| self.covers(*time))
        {
            cuts.push(ns.len());
            self.window.clear();
            self.last_received = None;
        }
        let mut out = json!({});
        if let Some(output::Size(width, height)) = output
            && streak >= 3 && self.last_received.is_some_and(|t| now - t <= FRAME_TIMEOUT)
        {
            out["gameOutputWidth"] = width.into();
            out["gameOutputHeight"] = height.into();
        }
        if self.probe {
            out["frameProbeVerified"] = true.into();
        }
        if let Some(low) = &self.standalone {
            if let Some(value) = low.fps() {
                out["gameLowFPS"] = value.into();
            }
        } else {
            if ns.iter().any(|&dt| dt > 3_000_000_000) {
                out["confirmedLongIntervals"] = true.into();
            }
            out["traceLosses"] = std::mem::take(&mut self.trace_losses).into();
            out["frameRepeats"] = std::mem::take(&mut self.repeated).into();
            out["batchVersion"] = 1.into();
            out["frameEndsNS"] = ends.into();
            out["frameCuts"] = cuts.into();
            out["gameIntervalsNS"] = ns.into();
        }
        if fresh && self.window.len() >= 2 {
            let dt = self.window.back().unwrap() - self.window.front().unwrap();
            if dt >= 0.75 {
                out["gameFPS"] = ((self.window.len() - 1) as f64 / dt).into();
                return out;
            }
        }
        out["gameFPSStatus"] = self.waiting("等待应用呈现帧").into();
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
        if matches!(debug, PRESENTED_FRAME | output::PASS | output::SUBMIT | output::DRAWABLE) {
            let Some(&pid) = self.threads.get(&tid) else { return };
            if Some(pid) != frames.pid { return; }
            if debug == PRESENTED_FRAME {
                let size = frames.output.as_mut().and_then(|output| output.present(row));
                frames.enqueue(pid, f64::from_bits(long(row, 24)), received, size);
            } else if let Some(output) = frames.output.as_mut() {
                output.record(debug, row);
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
            0x07020008 => {
                let losses = frames.trace_losses;
                frames.clear();
                frames.trace_losses = losses + 1;
            }
            _ => (),
        }
    }
}
#[cfg(test)]
#[path = "frames_tests.rs"]
mod tests;
