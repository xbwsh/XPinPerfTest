mod archive;
#[path = "../../../XPinCore/ios/bonjour.rs"]
mod bonjour;
#[path = "../../../XPinCore/ios/listed.rs"]
mod listed;
mod developer;
mod device;
mod dtx;
mod frames;
mod graphics;
mod image;
mod power;
mod sample;

use anyhow::{Result, bail};
use serde_json::{Value, json};
use std::{env, io::Write, process::ExitCode, sync::Arc, time::Duration};
use tokio::time::timeout;
type Provider = Arc<dyn idevice::provider::IdeviceProvider>;

// Keep the original diagnostic alongside the operation the user started.
async fn within<T>(
    seconds: u64,
    operation: &str,
    advice: &str,
    work: impl std::future::Future<Output = Result<T>>,
) -> Result<T> {
    timeout(Duration::from_secs(seconds), work)
        .await
        .map_err(|error| anyhow::anyhow!("{operation}超时（{seconds} 秒），{advice}。原文：{error}"))?
}

fn emit(v: &Value) -> Result<()> {
    let mut out = std::io::stdout().lock();
    serde_json::to_writer(&mut out, v)?;
    out.write_all(b"\n")?;
    out.flush()?;
    Ok(())
}

async fn run() -> Result<()> {
    let args = env::args().skip(1).collect::<Vec<_>>();
    match args
        .iter()
        .map(String::as_str)
        .collect::<Vec<_>>()
        .as_slice()
    {
        ["check"] => emit(&json!({"version":env!("CARGO_PKG_VERSION")})),
        ["devices", tail @ ..] => {
            emit(&within(8, "查找 iPhone 设备", "请检查设备连接后重试", device::devices(tail)).await?)
        }
        ["apps", target] => {
            emit(&within(15, "读取 iPhone 应用列表", "请解锁手机后重试", device::apps(target, None)).await?)
        }
        ["apps", target, bundle] => {
            let deadline = if target.starts_with("wifi:") { 13 } else { 7 };
            emit(&within(deadline, "读取 iPhone 应用信息", "请解锁手机后重试", device::apps(target, Some(bundle))).await?)
        }
        ["graphics-check", target] => {
            emit(&within(19, "读取 Core Animation", "请检查图形诊断服务", graphics::check(target)).await?)
        }
        ["sample", target, bundle, rest @ ..] => {
            let options = sample::FrameOptions {
                batches: rest.contains(&"--frame-batches"),
                output: rest.contains(&"--game-output"),
            };
            sample::run(target, bundle, options, !rest.contains(&"--no-cpu")).await
        }
        _ => bail!("不支持的 iPhone 采集命令"),
    }
}

fn user_message(command: &str, original: &str) -> String {
    if original.chars().any(|c| ('\u{3400}'..='\u{9fff}').contains(&c)) {
        return original.to_owned();
    }
    let operation = match command {
        "devices" => "查找 iPhone 设备",
        "apps" => "读取 iPhone 应用列表",
        "sample" => "iPhone 性能采集",
        _ => "iPhone 设备操作",
    };
    let reason = match original.to_ascii_lowercase().as_str() {
        s if s.contains("deadline has elapsed") || s.contains("timed out") => "超时，请检查连接后重试",
        s if s.contains("connection refused") => "失败，设备拒绝连接",
        s if s.contains("no route to host") => "失败，无法通过当前网络访问设备",
        s if s.contains("connection reset") || s.contains("broken pipe") => "中断，请重新连接设备",
        _ => "失败",
    };
    format!("{operation}{reason}。原文：{original}")
}

#[test]
fn preserves_original_diagnostics() {
    let original = "Connection refused (os error 61)";
    let message = user_message("apps", original);
    assert!(message.contains("读取 iPhone 应用列表失败，设备拒绝连接"));
    assert!(message.ends_with(original));
    assert_eq!(user_message("apps", &message), message);
    assert_eq!(user_message("sample", "设备未授权"), "设备未授权");
    assert!(user_message("sample", "deadline has elapsed").contains("采集超时"));
}

#[tokio::test]
async fn timeout_includes_operation_and_original_error() {
    let err = within::<()>(0, "查找 iPhone 设备", "请重试", std::future::pending())
        .await
        .unwrap_err();
    assert_eq!(err.to_string(), "查找 iPhone 设备超时（0 秒），请重试。原文：deadline has elapsed");
    let err = within::<()>(1, "读取应用列表", "请重试", async { bail!("设备未授权") })
        .await
        .unwrap_err();
    assert_eq!(err.to_string(), "设备未授权");
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            let command = env::args().nth(1).unwrap_or_default();
            let _ = emit(&json!({"error":user_message(&command, &e.to_string())}));
            ExitCode::FAILURE
        }
    }
}
