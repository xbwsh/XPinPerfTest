mod archive;
mod bonjour;
mod developer;
mod device;
mod dtx;
mod frames;
mod image;
mod power;
mod sample;

use anyhow::{Result, bail};
use serde_json::{Value, json};
use std::{env, io::Write, process::ExitCode, sync::Arc, time::Duration};
use tokio::time::timeout;
type Provider = Arc<dyn idevice::provider::IdeviceProvider>;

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
            emit(&timeout(Duration::from_secs(8), device::devices(tail)).await??)
        }
        ["apps", target] => emit(&timeout(Duration::from_secs(15), device::apps(target)).await??),
        ["sample", target, bundle, rest @ ..] => {
            sample::run(target, bundle, rest.contains(&"--frame-batches")).await
        }
        _ => bail!("不支持的 iPhone 采集命令"),
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            let _ = emit(&json!({"error":e.to_string()}));
            ExitCode::FAILURE
        }
    }
}
