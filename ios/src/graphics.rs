//! On-demand system-wide diagnostic. Never use these counters as app frames.
use crate::{archive, developer, device};
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::time::{Instant, timeout_at};

fn fps(value: &Value) -> Option<f64> {
    value.get("CoreAnimationFramesPerSecond")?.as_f64().filter(|x| x.is_finite() && *x >= 0.)
}

pub async fn check(target: &str) -> Result<Value> {
    // Use a separate, short-lived connection. Do not prepare an image,
    // replace the existing profile session, or change the foreground app.
    let mut phone = device::open(target).await?;
    let mut dt = developer::instruments(&mut phone, false).await?;
    let channel = 1;
    dt.open(channel, "graphics.opengl").await?;
    dt.graphics(channel, true).await?;
    let end = Instant::now() + Duration::from_secs(8);
    let mut samples = Vec::new();
    let mut first = true;
    while let Ok(msg) = timeout_at(end, dt.next()).await {
        let msg = msg?;
        if msg.channel != channel { continue; }
        if msg.kind == 4 { break; }
        let Some(value) = archive::decode(&msg.data).ok().as_ref().and_then(fps) else { continue };
        if first {
            // The initial counter can cover an arbitrarily short interval.
            first = false;
            continue;
        }
        let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs_f64();
        samples.push(json!({"at":now,"fps":value}));
        if samples.len() >= 32 { break; }
    }
    let _ = dt.graphics(channel, false).await;
    ensure!(!samples.is_empty(), "设备未提供 Core Animation 系统帧率，未生成核验结果");
    Ok(json!({"samples":samples}))
}

#[test]
fn only_the_named_system_counter_is_accepted() {
    assert_eq!(fps(&json!({"CoreAnimationFramesPerSecond":0})), Some(0.));
    for reading in [json!({"GPU":70}), json!({"CoreAnimationFramesPerSecond":"60"}),
                    json!({"CoreAnimationFramesPerSecond":-1})] {
        assert_eq!(fps(&reading), None);
    }
    let encoded = archive::encode(&json!(0.0)).unwrap();
    assert_eq!(archive::decode(&encoded).unwrap().as_f64(), Some(0.0));
}
