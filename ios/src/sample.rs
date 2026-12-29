use crate::{
    Provider, archive,
    dtx::{CONTROL, Dtx, FRAMES, INFO, SYSMON},
    emit,
    frames::{self, Frames, Trace},
    power::{self, Power},
};
use anyhow::{Context, Result, ensure};
use idevice::{IdeviceService, installation_proxy::InstallationProxyClient};
use serde_json::{Value, json};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::{sync::watch, time::timeout};

struct App {
    bundle: String,
    path: Option<String>,
    executable: Option<String>,
}

impl App {
    async fn lookup(p: &Provider, bundle: &str) -> Result<Self> {
        let mut service = InstallationProxyClient::connect(&**p).await?;
        let apps = service
            .get_apps(None, Some(vec![bundle.to_owned()]))
            .await?;
        let app = apps
            .get(bundle)
            .and_then(plist::Value::as_dictionary)
            .context("设备上找不到指定的应用")?;
        let text = |k: &str| {
            app.get(k)
                .and_then(plist::Value::as_string)
                .map(str::to_owned)
        };
        Ok(Self {
            bundle: bundle.into(),
            path: text("Path"),
            executable: text("CFBundleExecutable"),
        })
    }

    async fn pid(&self, dt: &mut Dtx) -> Result<Option<u64>> {
        let result = dt
            .call(
                CONTROL,
                "processIdentifierForBundleIdentifier:",
                &[json!(self.bundle)],
            )
            .await?;
        if let Some(n) = result.as_u64().filter(|n| *n > 0) {
            return Ok(Some(n));
        }
        let list = dt.call(INFO, "runningProcesses", &[]).await?;
        for process in list.as_array().into_iter().flatten() {
            let Some(n) = process["pid"].as_u64().filter(|n| *n > 0) else {
                continue;
            };
            if process["bundleIdentifier"] == self.bundle {
                return Ok(Some(n));
            }
            if let (Some(root), Some(name)) = (&self.path, &self.executable)
                && process["name"] == *name
            {
                let actual = dt.call(INFO, "execnameForPid:", &[n.into()]).await?;
                let expected = format!(
                    "{}/{}",
                    root.trim_start_matches("/private").trim_end_matches('/'),
                    name
                );
                if actual
                    .as_str()
                    .is_some_and(|s| s.trim_start_matches("/private") == expected)
                {
                    return Ok(Some(n));
                }
            }
        }
        Ok(None)
    }
}

fn mach_tick(info: &Value) -> Option<f64> {
    let (n, d) = if info.is_array() {
        (info.get(1)?, info.get(2)?)
    } else {
        (
            info.get("numer").or_else(|| info.get("numerator"))?,
            info.get("denom").or_else(|| info.get("denominator"))?,
        )
    };
    let number = |v: &Value| v.as_f64().or_else(|| v.as_str()?.parse::<f64>().ok());
    let (n, d) = (number(n)?, number(d)?);
    let tick = n / d / 1e9;
    (n > 0.0 && d > 0.0 && tick.is_finite() && tick > 0.0).then_some(tick)
}

#[derive(Default)]
struct SamplingClock {
    tick: Option<f64>,
    last: Option<(Instant, f64)>,
    anchor: Option<(u64, f64)>,
}

impl SamplingClock {
    // If a row lacks a clock, consume only the expected one-second
    // window. A single Wi-Fi delivery can contain several future rows.
    fn frame_boundary(&self, elapsed: f64, end: Option<f64>) -> Option<f64> {
        end.or_else(|| {
            let (ticks, offset) = self.anchor?;
            Some(ticks as f64 * self.tick? + (elapsed - offset))
        })
    }

    fn sample(&mut self, received: Instant, end: Option<u64>) -> (f64, Option<f64>) {
        // Sysmontap requests one row per second. A delayed or batched delivery
        // must not move a missing row past the next device timestamp.
        let previous = self.last;
        let mut elapsed = previous.map_or(0., |(arrival, last)| {
            let delta = received.saturating_duration_since(arrival).as_secs_f64();
            last + if self.tick.is_some() || delta == 0. { 1. } else { delta }
        });
        let absolute = if let (Some(tick), Some(stop)) = (self.tick, end.filter(|v| *v > 0)) {
            if let Some((base, offset)) = self.anchor {
                let device = offset + stop.saturating_sub(base) as f64 * tick;
                if previous.is_some_and(|(_, last)| device > last) {
                    elapsed = device;
                }
            }
            self.anchor = Some((stop, elapsed));
            Some(stop as f64 * tick)
        } else {
            None
        };
        self.last = Some((received, elapsed));
        (elapsed, absolute)
    }
}

#[derive(Default)]
struct SystemLoad {
    warmed_up: bool,
    cpu: Option<f64>,
}

impl SystemLoad {
    fn update(&mut self, row: &Value) {
        if let (Some(total), Some(count)) = (
            row["SystemCPUUsage"]["CPU_TotalLoad"].as_f64(),
            row["CPUCount"].as_f64(),
        ) && count > 0.0
        {
            // EnabledCPUs is incomplete during the first system interval.
            if self.warmed_up {
                self.cpu = Some((total / count).clamp(0.0, 100.0));
            }
            self.warmed_up = true;
        }
    }
}

// Sysmontap sends differential rows. A missing PID in one row does not
// establish an exit. Only a completed bundle lookup may change frame ownership.
struct ProcessCheck {
    next: Instant,
}

impl ProcessCheck {
    fn due(&mut self, received: Instant, present: bool) -> bool {
        if present {
            self.next = received + Duration::from_secs(2);
        }
        !present && received >= self.next
    }
}

// Keep the recording clock across fresh tunnels, never frame or power state.
#[derive(Default)]
struct Continuity {
    last: Option<(Instant, f64)>,
    segment: u64,
    reset_id: u64,
}

impl Continuity {
    fn resume_at(&self, received: Instant) -> f64 {
        self.last.map_or(0., |(then, elapsed)| {
            elapsed + received.saturating_duration_since(then).as_secs_f64()
        })
    }

    // Map the device's elapsed time onto our monotonic clock. Consume the
    // backlog one device interval at a time, even when messages arrive together.
    fn observed_at(&self, received: Instant, elapsed: f64) -> Instant {
        let Some((then, previous)) = self.last else { return received };
        let gap = elapsed - previous;
        if !gap.is_finite() || gap <= 0. || gap >= received.saturating_duration_since(then).as_secs_f64() {
            return received;
        }
        then + Duration::from_secs_f64(gap)
    }
}

struct Stream {
    app: App,
    clock: SamplingClock,
    load: SystemLoad,
    frames: Frames,
    output_requested: bool,
    trace: Option<Trace>,
    pid: Option<u64>,
    pid_at: usize,
    foreground_at: Option<usize>,
    lookup: ProcessCheck,
    offset: f64,
    origin: Instant,
    battery_since: Instant,
}

// Keep each system-counter prefix attached to its process row. Do not
// reorder an incomplete or untimed group, or carry a CPU value to a new PID.
fn ordered_rows(rows: &[Value]) -> Vec<&Value> {
    let mut groups = Vec::new();
    let mut start = 0;
    for (i, row) in rows.iter().enumerate() {
        if !row["Processes"].is_object() { continue; }
        let Some(t) = row["EndMachAbsTime"].as_u64().filter(|v| *v > 0) else {
            return rows.iter().collect();
        };
        groups.push((t, &rows[start..=i]));
        start = i + 1;
    }
    groups.sort_by_key(|(time, _)| *time);
    groups.dedup_by_key(|(time, _)| *time);
    groups.into_iter().flat_map(|(_, g)| g.iter()).chain(&rows[start..]).collect()
}

fn confirmed_foreground(process: Option<&Value>, field: Option<usize>) -> bool {
    process.zip(field).is_some_and(|(entry, index)| entry[index].as_bool() == Some(true))
}

fn tap_failed(notice: &Value) -> bool {
    notice.get("notice").is_some_and(|v| !v.is_null())
        && notice["status"].as_i64().is_some_and(|code| code != 0)
}

impl Stream {
    async fn setup(
        p: &Provider,
        phone: &mut crate::device::Phone,
        bundle: &str,
        options: FrameOptions,
        initial: bool,
    ) -> Result<(Self, Dtx)> {
        let app = App::lookup(p, bundle).await?;
        let mut dt = crate::developer::instruments(phone, initial).await?;
        dt.open(CONTROL, "processcontrol").await?;
        dt.open(INFO, "deviceinfo").await?;
        // Unsupported device clocks still allow arrival-order sampling.
        let tick = dt
            .call(INFO, "machTimeInfo", &[])
            .await
            .ok()
            .as_ref()
            .and_then(mach_tick);
        let attrs = dt.call(INFO, "sysmonProcessAttributes", &[]).await?;
        let sys = dt.call(INFO, "sysmonSystemAttributes", &[]).await?;
        let attrs = attrs.as_array().context("找不到 iPhone 进程字段")?;
        // Request a changing field as well as pid. With pid alone the device
        // sends one initial list followed by empty differential updates.
        let attrs: Vec<&str> = attrs
            .iter()
            .filter_map(Value::as_str)
            .filter(|s| matches!(*s, "pid" | "isForeground" | "cpuUsage" | "machSyscalls" | "unixSyscalls"))
            .collect();
        let pid_at = attrs
            .iter()
            .position(|s| *s == "pid")
            .context("找不到 iPhone 进程标识字段")?;
        let pid = app.pid(&mut dt).await?;
        dt.open(SYSMON, "sysmontap").await?;
        dt.start(
            SYSMON,
            json!({"ur":1000,"bm":0,"procAttrs":attrs,"sysAttrs":sys,
            "cpuUsage":true,"physFootprint":true,"sampleInterval":1000000000}),
        )
        .await?;
        let foreground_at = attrs.iter().position(|key| *key == "isForeground");
        let mut frames = Frames::for_device(
            &phone.version, options.batches, tick.is_some(), foreground_at.is_some(),
        );
        frames.select(pid);
        let mut trace = None;
        if frames.can_start() {
            // A presentation timestamp probe does not establish the Metal
            // argument layout. Limit output tracking to validated systems.
            let output_tick = tick.filter(|_| options.output && frames::supported(&phone.version));
            if dt.open(FRAMES, "coreprofilesessiontap").await.is_ok()
                && dt.start(FRAMES, frames.config(output_tick)).await.is_ok()
            {
                trace = Some(Trace::default());
            } else {
                frames.fail();
            }
        }
        let origin = Instant::now();
        Ok((
            Self {
                app,
                frames,
                output_requested: options.output,
                trace,
                pid,
                pid_at,
                foreground_at,
                origin,
                battery_since: origin,
                lookup: ProcessCheck { next: origin + Duration::from_secs(2) },
                offset: 0.,
                load: SystemLoad::default(),
                clock: SamplingClock { tick, ..Default::default() },
            },
            dt,
        ))
    }

    async fn next_sample(
        &mut self,
        dt: &mut Dtx,
        power: &watch::Receiver<Power>,
        cpu_enabled: &watch::Receiver<bool>,
        resets: &watch::Receiver<(u64, Instant)>,
        timeline: &mut Continuity,
    ) -> Result<()> {
        loop {
            let msg = dt.next().await?;
            let received = msg.received;
            if msg.channel == FRAMES {
                if let Some(trace) = self.trace.as_mut() {
                    let notice = msg.data.starts_with(b"bplist");
                    let rejected = msg.kind == 4 ||
                        (notice && archive::decode(&msg.data).is_ok_and(|v| tap_failed(&v)));
                    if rejected || (!notice &&
                        trace
                            .feed(
                                &mut self.frames,
                                &msg.data,
                                received.duration_since(self.origin).as_secs_f64(),
                            )
                            .is_err())
                    {
                        dt.stop(FRAMES).await;
                        // A device may accept the FPS filters but reject the
                        // additional Metal class. Retry the basic tap once.
                        if rejected && let Some(config) = self.frames.fallback_config()
                            && dt.start(FRAMES, config).await.is_ok()
                        {
                            self.trace = Some(Trace::default());
                        } else {
                            self.frames.fail();
                            self.trace = None;
                        }
                    }
                }
                continue;
            }
            if msg.channel != SYSMON {
                continue;
            }
            let rows = archive::decode(&msg.data)?;
            ensure!(
                msg.kind != 4 && !tap_failed(&rows),
                "iPhone 系统性能追踪不可用"
            );
            let Some(rows) = rows.as_array() else {
                continue;
            };
            let mut sampled = false;
            for row in ordered_rows(rows) {
                let Some(processes) = row.get("Processes").and_then(Value::as_object) else {
                    if *cpu_enabled.borrow() {
                        self.load.update(row);
                    } else {
                        self.load = SystemLoad::default();
                    }
                    continue;
                };
                if let (Some((last, _)), Some(end)) = (self.clock.anchor, row["EndMachAbsTime"].as_u64())
                    && end > 0 && end <= last {
                    self.load.cpu = None;
                    continue;
                }
                sampled = true;
                let cpu = self.load.cpu.take();
                if self.clock.last.is_none() {
                    self.offset = timeline.resume_at(received);
                }
                let (local, end) = self.clock.sample(received, row["EndMachAbsTime"].as_u64());
                let elapsed = self.offset + local;
                let observed = timeline.observed_at(received, elapsed);
                let (id, requested) = *resets.borrow();
                if id != timeline.reset_id {
                    // Late data preceding the control command is part of the
                    // previous recording. Never acknowledge a reset with it.
                    if observed < requested {
                        continue;
                    }
                    timeline.reset_id = id;
                    self.frames.reset_at(end);
                    self.battery_since = observed;
                    self.offset = 0.;
                    timeline.last = None;
                    self.clock = SamplingClock { tick: self.clock.tick, ..Default::default() };
                    // Discard the interval straddling the reset before acknowledging.
                    emit(&json!({"resetID":id}))?;
                    continue;
                }
                let process = self.pid.and_then(|pid| processes.values()
                    .find(|entry| entry[self.pid_at].as_u64() == Some(pid)));
                let present = process.is_some();
                // A live PID alone cannot distinguish a stall from a suspended app.
                let foreground = confirmed_foreground(process, self.foreground_at);
                self.frames.observe_foreground(end, foreground);
                let end = self.clock.frame_boundary(local, end);
                let mut event = self
                    .frames
                    .sample(received.saturating_duration_since(self.origin).as_secs_f64(), end);
                if self.output_requested && !self.frames.tracks_output() {
                    event["gameOutputUnavailable"] = true.into();
                }
                if self.foreground_at.is_some() && !foreground {
                    event.as_object_mut().unwrap().remove("gameOutputWidth");
                    event.as_object_mut().unwrap().remove("gameOutputHeight");
                }
                if let Value::Object(battery) = power.borrow().sample(observed, self.battery_since) {
                    event.as_object_mut().unwrap().extend(battery);
                }
                if *cpu_enabled.borrow() { event["cpu"] = cpu.into(); }
                let wall = SystemTime::now().duration_since(UNIX_EPOCH)?
                    .saturating_sub(observed.elapsed()).as_secs_f64();
                event["deliveryDelay"] = observed.elapsed().as_secs_f64().into();
                event["elapsed"] = elapsed.into();
                event["sampledAt"] = wall.into();
                event["gameSegment"] = self.frames.segment.into();
                if let Some(pid) = self.pid {
                    event["pid"] = pid.into();
                    if let Some(name) = &self.app.executable {
                        event["applicationExecutable"] = name.as_str().into();
                    }
                } else {
                    event["status"] = "请在 iPhone 上打开所选应用".into();
                }
                emit(&event)?;
                timeline.last = Some((observed, elapsed));
                timeline.segment = self.frames.segment;
                // Commit all measurements already received before waiting on a
                // potentially slow process lookup, including the last real stall.
                if self.lookup.due(received, present) {
                    // Keep polling the SAME future across a slow reply. Cancelling
                    // read_exact and reusing DTX could resume halfway into a packet.
                    let query = self.app.pid(dt);
                    tokio::pin!(query);
                    self.pid = match timeout(Duration::from_secs(5), &mut query).await {
                        Ok(result) => result?,
                        Err(_) => {
                            // This is still the same DTX request, not a reopened session.
                            emit(&json!({"status":"iPhone 进程查询响应较慢，正在等待…","lookupPending":true}))?;
                            query.await?
                        }
                    };
                    self.frames.select(self.pid);
                    self.lookup.next = Instant::now() + Duration::from_secs(2);
                }
            }
            if sampled {
                return Ok(());
            }
        }
    }
}

#[derive(Clone, Copy)]
pub struct FrameOptions {
    pub batches: bool,
    pub output: bool,
}

struct Capture {
    // Retain the verified phone and its heartbeat for this connection only.
    phone: crate::device::Phone,
    stream: Stream,
    dt: Dtx,
}

impl Capture {
    async fn open(target: &str, bundle: &str, options: FrameOptions, initial: bool) -> Result<Self> {
        let mut phone = crate::device::open(target).await?;
        let provider = phone.provider.clone();
        let (stream, dt) = Stream::setup(&provider, &mut phone, bundle, options, initial).await?;
        Ok(Self { phone, stream, dt })
    }

    async fn stop(&mut self) {
        let _ = timeout(Duration::from_secs(1), async {
            if self.stream.trace.is_some() {
                self.dt.stop(FRAMES).await;
            }
            self.dt.stop(SYSMON).await;
        }).await;
    }
}

pub async fn run(target: &str, bundle: &str, options: FrameOptions, cpu: bool) -> Result<()> {
    let (cpu_tx, cpu_enabled) = watch::channel(cpu);
    let (reset_tx, resets) = watch::channel((0, Instant::now()));
    let (stop, closed) = tokio::sync::oneshot::channel();
    std::thread::spawn(move || {
        use std::os::unix::fs::FileTypeExt;
        if std::fs::metadata("/dev/stdin").is_ok_and(|m| m.file_type().is_fifo()) {
            for line in std::io::stdin().lines().map_while(Result::ok) {
                match line.trim() {
                    "cpu on" => { cpu_tx.send_replace(true); continue; }
                    "cpu off" => { cpu_tx.send_replace(false); continue; }
                    _ => {}
                }
                if let Some(n) = line
                    .trim()
                    .strip_prefix("reset ")
                    .and_then(|s| s.parse::<u64>().ok())
                {
                    let _ = reset_tx.send((n, Instant::now()));
                }
            }
            let _ = stop.send(());
        }
    });
    // A CLI invocation may not have a control pipe. A dropped sender must
    // not cause a completed oneshot to be polled again on the next attempt.
    let closed = async {
        if closed.await.is_err() {
            std::future::pending::<()>().await;
        }
    };
    tokio::pin!(closed);
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut capture = tokio::select! {
        _ = term.recv() => return Ok(()),
        _ = &mut closed => return Ok(()),
        result = crate::within(120, "准备 iPhone 采集环境", "请检查开发者模式及网络连接",
            Capture::open(target, bundle, options, true)) => result?,
    };
    let mut timeline = Continuity::default();
    let mut attempts = 0;
    let mut recovering_until = None;
    loop {
        let (tx, rx) = watch::channel(Power::default());
        let provider = capture.phone.provider.clone();
        let mut healthy = 0;
        let failure = tokio::select! {
            _ = term.recv() => None,
            _ = &mut closed => None,
            _ = power::track(provider, tx) => None,
            error = async {
                loop {
                    let sample = capture.stream.next_sample(&mut capture.dt, &rx, &cpu_enabled, &resets, &mut timeline);
                    // A timed-out read_exact cannot be resumed with a new
                    // future. Keep the original read alive over a Wi-Fi stall.
                    tokio::pin!(sample);
                    let result = match timeout(Duration::from_secs(5), &mut sample).await {
                        Ok(result) => Ok(result),
                        Err(_) => {
                            if let Err(error) = emit(&json!({"status":"等待 iPhone 返回延迟的采样数据…","buffering":true})) {
                                break error;
                            }
                            timeout(Duration::from_secs(15), &mut sample).await
                        }
                    };
                    match result {
                        Ok(Ok(())) => {
                            // A channel that repeatedly drops after its first
                            // packet must not cause an endless reconnection loop.
                            healthy += 1;
                            if healthy >= 3 {
                                attempts = 0;
                                recovering_until = None;
                            }
                        }
                        Ok(Err(error)) => break error,
                        Err(_) => break anyhow::anyhow!("等待 iPhone 采样数据超时"),
                    }
                }
            } => Some(error),
        };
        capture.stop().await;
        drop(capture);
        let Some(mut error) = failure else { return Ok(()) };
        // A cancelled read may have consumed part of a message. Always open a
        // fresh, identity-checked connection on the original transport.
        let deadline = *recovering_until.get_or_insert_with(|| {
            timeline.last.map_or_else(Instant::now, |(observed, _)| observed) + Duration::from_secs(120)
        });
        capture = loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            ensure!(remaining > Duration::from_secs(1) && (timeline.last.is_some() || attempts < 2),
                "iPhone 采集通道恢复失败，请检查连接与开发者模式。最后一次错误：{error}");
            attempts += 1;
            emit(&json!({"status":format!("正在恢复 iPhone 采集通道（第 {attempts} 次）…"), "recovering":true}))?;
            let result = tokio::select! {
                _ = term.recv() => return Ok(()),
                _ = &mut closed => return Ok(()),
                result = async {
                    tokio::time::sleep(Duration::from_secs(attempts.min(4).min(remaining.as_secs() - 1))).await;
                    let seconds = deadline.saturating_duration_since(Instant::now()).as_secs().min(15);
                    crate::within(seconds, "恢复 iPhone 采集通道", "请检查连接",
                        Capture::open(target, bundle, options, false)).await
                } => result,
            };
            match result {
                Ok(mut next) => {
                    next.stream.frames.segment = timeline.segment + 1;
                    break next;
                }
                Err(reason) => error = reason,
            }
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stalled_delivery_preserves_each_sample_clock_and_reconnect_gap() {
        let start = Instant::now();
        let arrival = start + Duration::from_secs(11);
        let mut timeline = Continuity { last: Some((start, 0.)), ..Default::default() };
        for n in 1..=11 {
            let at = timeline.observed_at(arrival, n as f64);
            assert_eq!(at, start + Duration::from_secs(n));
            timeline.last = Some((at, n as f64));
        }
        let early = arrival + Duration::from_millis(995);
        assert_eq!(timeline.observed_at(early, 12.), early);
        let reopened = arrival + Duration::from_secs(10);
        assert_eq!(timeline.observed_at(reopened, timeline.resume_at(reopened)), reopened);
    }

    #[test]
    fn foreground_requires_positive_evidence_even_when_pid_is_live() {
        let live = json!([7, true]);
        assert!(confirmed_foreground(Some(&live), Some(1)));
        assert!(!confirmed_foreground(Some(&live), None));
        assert!(!confirmed_foreground(None, Some(1)));
        for row in [json!([7, false]), json!([7]), json!([7, null]), json!([7, "true"])] {
            assert!(!confirmed_foreground(Some(&row), Some(1)));
        }
    }

    #[test]
    fn live_process_skips_rpc_and_sparse_rows_do_not_imply_exit() {
        let t = Instant::now();
        let mut check = ProcessCheck { next: t };
        for second in 0..300 {
            assert!(!check.due(t + Duration::from_secs(second), true));
        }
        assert!(!check.due(t + Duration::from_secs(300), false));
        assert!(check.due(t + Duration::from_secs(301), false));
        assert!(!check.due(t + Duration::from_secs(302), true));
    }

    #[test]
    fn fresh_tunnel_keeps_real_elapsed_gap_without_replaying_samples() {
        let t = Instant::now();
        let mut timeline = Continuity::default();
        assert_eq!(timeline.resume_at(t), 0.);
        timeline.last = Some((t, 91.5));
        assert_eq!(timeline.resume_at(t + Duration::from_millis(6250)), 97.75);
        timeline.last = None;
        assert_eq!(timeline.resume_at(t + Duration::from_secs(12)), 0.);
    }

    #[test]
    fn delayed_batches_preserve_counter_pairs_and_deduplicate() {
        let row = |v| json!({"EndMachAbsTime":v, "Processes":{}});
        let data = [json!({"cpu":2}),row(2),json!({"cpu":1}),row(1),row(2)];
        let result = ordered_rows(&data);
        assert_eq!(result.len(), 4);
        assert_eq!(result[0]["cpu"],1);
        assert_eq!(result[1]["EndMachAbsTime"],1);
        assert_eq!(result[2]["cpu"],2);
        let unknown = [row(2),json!({"Processes":{}}),row(1)];
        assert_eq!(ordered_rows(&unknown)[0]["EndMachAbsTime"],2);
    }

    #[test]
    fn delayed_and_missing_timestamps_keep_each_row() {
        let t = Instant::now();
        let mut clock = SamplingClock { tick: Some(0.001), ..Default::default() };
        for (index, (arrival, end)) in [(0, Some(100000)), (2500, None), (2510, Some(102000)), (3000, Some(103000)), (3000, None)].into_iter().enumerate() {
            assert_eq!(clock.sample(t + Duration::from_millis(arrival), end).0, index as f64);
        }
        let mut clock = SamplingClock { tick: Some(0.001), ..Default::default() };
        assert_eq!(clock.sample(t, Some(0)), (0., None));
        assert_eq!(clock.sample(t + Duration::from_secs(1), Some(100000)).0, 1.);
    }

    #[test]
    fn cpu_needs_a_complete_interval_and_is_per_device() {
        let mut load = SystemLoad::default();
        let row = |n: f64, c: u64| json!({"CPUCount":c,"SystemCPUUsage":{"CPU_TotalLoad":n}});
        load.update(&row(11.0, 0));
        assert!(!load.warmed_up);
        load.update(&row(409., 6));
        assert!(load.cpu.is_none());
        load.update(&row(210., 6));
        assert_eq!(load.cpu.take(), Some(35.0));
        load.update(&json!({"SystemCPUUsage":{}}));
        assert!(load.cpu.is_none());
        load.update(&row(-1., 6));
        assert_eq!(load.cpu.take(), Some(0.0));
        load.update(&row(700., 6));
        assert_eq!(load.cpu.take(), Some(100.0));
    }

    #[test]
    fn device_time_and_elapsed_are_separate_across_reset() {
        for info in [
            json!([0, 1_000_000, 1]),
            json!({"numer":1_000_000,"denom":1}),
            json!({"numerator":"1000000","denominator":"1"}),
        ] {
            let t = Instant::now();
            let mut clock = SamplingClock {
                tick: mach_tick(&info),
                ..Default::default()
            };
            assert_eq!(clock.sample(t, Some(100_000)), (0., Some(100.)));
            assert_eq!(
                clock.sample(t + Duration::from_millis(18), Some(101_000)),
                (1., Some(101.))
            );
            assert_eq!(clock.sample(t + Duration::from_secs(2), None), (2., None));
            assert_eq!(clock.frame_boundary(2., None), Some(102.));
            clock = SamplingClock { tick: clock.tick, ..Default::default() };
            assert_eq!(
                clock.sample(t + Duration::from_secs(5), Some(105_000)),
                (0., Some(105.))
            );
        }
        for invalid in [
            json!([5, 1, 0]),
            json!({"numer":0}),
            json!(null),
            json!([1, -1, 1]),
        ] {
            assert!(mach_tick(&invalid).is_none());
        }
    }

    #[test]
    fn tap_rejection_is_not_a_zero_value() {
        assert!(!tap_failed(&json!({"notice":"ready","status":0})));
        assert!(tap_failed(&json!({"notice":"busy","status":1})));
        assert!(!tap_failed(&json!([])));
    }
}
