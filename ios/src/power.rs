//! Battery-side measurements. Never label charger input as device consumption.
use idevice::{IdeviceService, diagnostics_relay::DiagnosticsRelayClient};
use plist::{Dictionary, Value as P};
use serde_json::{Value, json};
use std::{collections::VecDeque, time::{Duration, Instant}};
use tokio::{
    sync::watch,
    time::{MissedTickBehavior, interval, timeout},
};

fn number(v: &P) -> Option<f64> {
    match v {
        P::Integer(n) => n
            .as_signed()
            .or_else(|| n.as_unsigned().map(|i| i as i64))
            .map(|i| i as f64),
        P::Real(x) if x.is_finite() => Some(*x),
        _ => None,
    }
}
pub fn flag(v: &P) -> Option<bool> {
    v.as_boolean().or_else(|| number(v).map(|n| n != 0.0))
}

fn reading(info: Option<&Dictionary>) -> Value {
    let mut data = measurement(info);
    if let Some(d) = info
        && data.get("deviceWatts").is_some()
    {
        // Keep the original units. A full-charge estimate in mAh cannot be
        // used as the battery's energy capacity in Wh.
        for (field, key) in [("InstantAmperage", "batteryCurrentMA"), ("Voltage", "batteryVoltageMV")] {
            if let Some(n) = d.get(field).and_then(number) {
                data[key] = n.into();
            }
        }
        let full = d.get("FullChargeCapacity").or_else(|| {
            d.get("BatteryData")?.as_dictionary()?.get("FullChargeCapacity")
        });
        if let Some(n) = full.and_then(number).filter(|n| (500.0..=50_000.0).contains(n)) {
            data["batteryCapacityMAH"] = n.into();
        }
    }
    if let Some(stamp) = info.and_then(|d| d.get("UpdateTime")).and_then(number)
        .filter(|v| *v > 0. && *v < 9_007_199_254_740_992. && v.fract() == 0.)
    {
        data["powerUpdatedAt"] = (stamp as u64).into();
    }
    data
}

fn measurement(info: Option<&Dictionary>) -> Value {
    let Some(info) = info else {
        return json!({"powerStatus":"设备未返回电池数据"});
    };
    let current = info.get("InstantAmperage").and_then(number);
    let voltage = info.get("Voltage").and_then(number).filter(|v| *v > 0.0);
    let flow = current
        .zip(voltage)
        .map(|(i, v)| v * i / 1_000_000.0)
        .filter(|v| v.is_finite());
    if info.get("IsCharging").and_then(flag) == Some(true) || flow.is_some_and(|v| v > 0.0) {
        let detail = if flow.is_some_and(|v| v < 0.0) {
            "充电中 · 电池净放电"
        } else {
            "充电中 · 电池净输入"
        };
        return json!({"powerStatus":detail,"batteryFlowWatts":flow});
    }
    match info.get("ExternalConnected").and_then(flag) {
        Some(true) => json!({"powerStatus":"外接供电 · 电池净功率","batteryFlowWatts":flow}),
        None => json!({"powerStatus":"外接供电状态未知"}),
        Some(false) => match flow {
            Some(w) => json!({"powerStatus":"电池放电 · 整机估算","deviceWatts":w.abs()}),
            None => json!({"powerStatus":"设备未返回有效电池电流"}),
        },
    }
}

// Diagnostics Relay and Instruments are independent. A delayed Sysmontap
// row must never receive a battery reading taken after its sample time.
#[derive(Default)]
pub struct Power(VecDeque<(Instant, Value)>);
impl Power {
    fn push(&mut self, at: Instant, value: Value) {
        while self.0.len() >= 120 || self.0.front().is_some_and(|(t, _)| {
            at.saturating_duration_since(*t) >= Duration::from_secs(120)
        }) {
            self.0.pop_front();
        }
        self.0.push_back((at, value));
    }

    pub fn sample(&self, now: Instant, since: Instant) -> Value {
        match self.0.iter().rev().find(|(start, _)| *start <= now) {
            Some((start, value))
                if *start >= since && now.duration_since(*start) <= Duration::from_secs(6) =>
            {
                value.clone()
            }
            _ => json!({}),
        }
    }
}

fn polling_clock() -> tokio::time::Interval {
    let mut ticks = interval(Duration::from_secs(1));
    ticks.set_missed_tick_behavior(MissedTickBehavior::Skip);
    ticks
}

pub async fn track(provider: crate::Provider, output: watch::Sender<Power>) {
    let mut client = None;
    let mut sequence = 0u64;
    // Poll on a one-second schedule. The battery's UpdateTime determines
    // freshness. Skip missed ticks rather than issuing a burst after a stall.
    let mut ticks = polling_clock();
    loop {
        ticks.tick().await;
        let result = timeout(Duration::from_secs(5), async {
            if client.is_none() {
                client = Some(DiagnosticsRelayClient::connect(&*provider).await?);
            }
            client
                .as_mut()
                .unwrap()
                .ioregistry(None, None, Some("IOPMPowerSource"))
                .await
        })
        .await;
        let mut data = if let Ok(Ok(info)) = result {
            reading(info.as_ref())
        } else {
            client = None;
            ticks.reset_after(Duration::from_secs(4));
            json!({"powerStatus":"电池诊断暂不可用"})
        };
        sequence += 1;
        data["powerSequence"] = sequence.into();
        if output.is_closed() {
            break;
        }
        // A query that hung across an outage cannot date a live snapshot
        // back to the instant when the request was issued.
        output.send_modify(|history| history.push(Instant::now(), data));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test(flavor = "current_thread")]
    async fn power_schedule_is_one_second_and_skips_missed_polls() {
        let mut clock = polling_clock();
        assert_eq!(clock.missed_tick_behavior(), MissedTickBehavior::Skip);
        let first = clock.tick().await;
        let next = clock.tick().await;
        assert_eq!(next.duration_since(first), Duration::from_secs(1));
    }

    #[test]
    fn signed_current_external_power_and_stale_reset() {
        let mut info = Dictionary::new();
        info.insert("InstantAmperage".into(), ((-1500i64) as u64).into());
        info.insert("Voltage".into(), 4100i64.into());
        assert!(reading(Some(&info))["deviceWatts"].is_null());
        info.insert("ExternalConnected".into(), false.into());
        let v = reading(Some(&info));
        assert_eq!(v["deviceWatts"], 6.15);
        assert_eq!(v["batteryCurrentMA"], -1500.0);
        assert_eq!(v["batteryVoltageMV"], 4100.0);
        assert!(v["batteryCapacityMAH"].is_null());
        let mut extra = Dictionary::new();
        extra.insert("FullChargeCapacity".into(), 4167i64.into());
        info.insert("BatteryData".into(), extra.into());
        assert_eq!(reading(Some(&info))["batteryCapacityMAH"], 4167.0);
        assert!(v["powerUpdatedAt"].is_null());
        info.insert("UpdateTime".into(), 1798190369i64.into());
        assert_eq!(reading(Some(&info))["powerUpdatedAt"], 1798190369);
        info.insert("UpdateTime".into(), (-1i64).into());
        assert!(reading(Some(&info))["powerUpdatedAt"].is_null());
        info.insert("ExternalConnected".into(), true.into());
        assert_eq!(reading(Some(&info))["batteryFlowWatts"], -6.15);
        assert!(reading(Some(&info))["batteryCurrentMA"].is_null());
        assert!(reading(Some(&info))["deviceWatts"].is_null());
        info.insert("IsCharging".into(), true.into());
        assert_eq!(reading(Some(&info))["powerStatus"], "充电中 · 电池净放电");
        info.insert("InstantAmperage".into(), 1000i64.into());
        assert_eq!(reading(Some(&info))["batteryFlowWatts"], 4.1);
        info.insert("IsCharging".into(), false.into());
        info.insert("ExternalConnected".into(), false.into());
        assert!(reading(Some(&info))["deviceWatts"].is_null());
        info.insert("InstantAmperage".into(), true.into());
        assert!(reading(Some(&info))["deviceWatts"].is_null());
        let t = Instant::now();
        let mut power = Power::default();
        power.push(t, v);
        assert_eq!(
            power.sample(t + Duration::from_secs(6), t)["deviceWatts"],
            6.15
        );
        assert_eq!(power.sample(t + Duration::from_secs(7), t), json!({}));
        assert_eq!(
            power.sample(t + Duration::from_secs(2), t + Duration::from_secs(1)),
            json!({})
        );
    }

    #[test]
    fn delayed_rows_use_historical_battery_only_and_expire_on_time_and_reset() {
        let mut power = Power::default();
        let origin = Instant::now();
        let at = |s| origin + Duration::from_secs(s);
        for s in 0..=130 {
            power.push(at(s), json!({"powerSequence":s}));
        }
        assert_eq!(power.0.len(), 120);
        assert_eq!(power.sample(at(10), origin), json!({}));
        for s in 120..=130 {
            assert_eq!(power.sample(at(s), origin)["powerSequence"], s);
        }
        assert_eq!(power.sample(at(128), at(129)), json!({}));
        let delayed = at(130) + Duration::from_millis(200);
        power.push(delayed, json!({"powerSequence":131}));
        assert_eq!(power.sample(delayed - Duration::from_millis(1), origin)["powerSequence"], 130);
        assert_eq!(power.sample(delayed, origin)["powerSequence"], 131);
        power.push(at(300), json!({"powerSequence":132}));
        assert_eq!(power.0.len(), 1);
        assert_eq!(power.sample(at(140), origin), json!({}));
    }
}
