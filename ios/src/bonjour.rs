//! Use macOS's system Bonjour cache when usbmuxd has a stale network entry.
//! Only resolve Apple mobile-device adverts. No port ranges or broad LAN scans.
use anyhow::{Context, Result};
use std::{collections::BTreeSet, net::Ipv4Addr, process::Stdio, time::Duration};
use tokio::{io::AsyncReadExt, process::Command, task::JoinSet, time::timeout};

const SERVICE: &str = "_apple-mobdev2._tcp";

async fn browse(args: &[&str]) -> Result<String> {
    let mut child = Command::new("/usr/bin/dns-sd")
        .args(args)
        .kill_on_drop(true)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .stdin(Stdio::null())
        .spawn()?;
    let mut buf = vec![];
    let mut reader = child
        .stdout
        .take()
        .context("Bonjour 不可用")?
        .take(128 * 1024);
    if let Ok(n) = timeout(Duration::from_millis(500), reader.read_to_end(&mut buf)).await {
        n?;
    }
    let _ = child.kill().await;
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

fn instances(text: &str) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    for line in text.lines() {
        if let Some((prefix, name)) = line.split_once("_apple-mobdev2._tcp.") {
            let name = name.trim();
            if name.is_empty() || name.len() > 255 || name.starts_with('-') {
                continue;
            }
            if prefix.split_whitespace().any(|s| s == "Add") {
                names.insert(name.into());
            } else if prefix.split_whitespace().any(|s| s == "Rmv") {
                names.remove(name);
            }
        }
    }
    names
}

async fn resolve(instance: &str) -> Result<Vec<Ipv4Addr>> {
    let lookup = browse(&["-L", instance, SERVICE, "local."]).await?;
    let Some(host) = lookup
        .lines()
        .filter_map(|line| line.split_once("can be reached at ").map(|(_, r)| r))
        .filter_map(|r| r.split_once(":").map(|(h, _)| h.trim_end_matches('.')))
        .find(|h| !h.starts_with('-') && h.to_ascii_lowercase().ends_with(".local"))
    else {
        return Ok(vec![]);
    };
    let addresses = browse(&["-G", "v4", host]).await?;
    let mut ips = vec![];
    for line in addresses
        .lines()
        .filter(|l| l.split_whitespace().any(|s| s == "Add"))
    {
        if let Some(ip) = line
            .split_whitespace()
            .find_map(|s| s.parse::<Ipv4Addr>().ok())
            && !ip.is_loopback()
            && !ip.is_unspecified()
            && !ip.is_multicast()
            && !ip.is_broadcast()
            && !ips.contains(&ip)
        {
            ips.push(ip);
        }
    }
    ips.sort_by_key(Ipv4Addr::is_link_local);
    Ok(ips)
}

pub async fn targets() -> Result<Vec<Vec<Ipv4Addr>>> {
    let text = browse(&["-B", SERVICE, "local."]).await?;
    let mut jobs = JoinSet::new();
    for instance in instances(&text).into_iter().take(16) {
        jobs.spawn(async move { resolve(&instance).await });
    }
    let mut result = vec![];
    while let Some(group) = jobs.join_next().await {
        if let Ok(Ok(ips)) = group
            && !ips.is_empty()
            && !result.contains(&ips)
        {
            result.push(ips);
        }
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_live_local_mobile_devices() {
        let records = "1 Add 2 4 local. _apple-mobdev2._tcp. A\n2 Add 2 4 local. _apple-mobdev2._tcp. B\n3 Rmv 1 4 local. _apple-mobdev2._tcp. A\n4 Add 2 5 local. _apple-mobdev2._tcp. B\n5 Add 2 5 local. _other._tcp. Z\n";
        assert_eq!(instances(records), BTreeSet::from(["B".into()]));
    }
}
