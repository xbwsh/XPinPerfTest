use crate::{Provider, bonjour};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use idevice::{
    IdeviceService,
    heartbeat::HeartbeatClient,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    provider::TcpProvider,
    springboardservices::SpringBoardServicesClient,
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdDevice},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    net::Ipv4Addr,
    sync::Arc,
    time::Duration,
};
use tokio::{
    task::{JoinHandle, JoinSet},
    time::timeout,
};

const LABEL: &str = "XPinPerfTest";
const TRUST: &str = "请解锁 iPhone 并选择「信任此电脑」";

pub struct Phone {
    pub provider: Provider,
    pub version: String,
    pub lockdown: LockdownClient,
    legacy: bool,
    heartbeat: Option<JoinHandle<()>>,
}

impl Drop for Phone {
    fn drop(&mut self) {
        if let Some(task) = self.heartbeat.take() {
            task.abort();
        }
    }
}

impl Phone {
    async fn trust(provider: Provider, serial: &str) -> Result<Self> {
        let mut lockdown = LockdownClient::connect(&*provider).await?;
        let pair = provider.get_pairing_file().await.context(TRUST)?;
        let legacy = lockdown.start_session(&pair).await.context(TRUST)?;
        let id = lockdown.get_value(Some("UniqueDeviceID"), None).await?;
        ensure!(
            id.as_string() == Some(serial),
            "iPhone 设备标识不符，请重新查找"
        );
        let version = lockdown
            .get_value(Some("ProductVersion"), None)
            .await?
            .into_string()
            .context("无法读取 iOS 系统版本")?;
        Ok(Self {
            provider,
            version,
            lockdown,
            legacy,
            heartbeat: None,
        })
    }

    async fn describe(&mut self, id: &str) -> Result<Option<Value>> {
        let model = self.lockdown.get_value(Some("ProductType"), None).await?;
        let model = model.as_string().unwrap_or("iPhone");
        if !model.starts_with("iPhone") && !model.starts_with("iPad") {
            return Ok(None);
        }
        // The device's own name is optional. A slow name lookup must not
        // turn a verified phone into a failed discovery.
        let name = timeout(Duration::from_millis(250),
            self.lockdown.get_value(Some("DeviceName"), None))
            .await.ok().and_then(Result::ok).and_then(|value| value.into_string())
            .map(|s| s.replace(['\r', '\n', '\0'], " ").trim().to_owned())
            .filter(|s| !s.is_empty());
        Ok(Some(
            json!({"id":id,"state":"device","model":format!("{model} · iOS {}",self.version),
            "appleName":name,"modelCode":model,
            "transport":if id.starts_with("wifi:"){"Wi-Fi"}else{"USB"},"platform":"iPhone"}),
        ))
    }

    // Start short-lived services on the already authenticated session. Using
    // S::connect here opens a separate lockdown session for every small request.
    async fn service<S: IdeviceService>(&mut self) -> Result<S> {
        let (port, ssl) = self.lockdown.start_service(S::service_name()).await?;
        let mut connection = self.provider.connect(port).await?;
        if ssl {
            let pair = self.provider.get_pairing_file().await?;
            connection.start_session(&pair, self.legacy).await?;
        }
        Ok(S::from_stream(connection).await?)
    }

    // usbmuxd handles its own heartbeats. Start just one for a direct LAN
    // session, never for background discovery or for each auxiliary service.
    async fn keep_alive(&mut self) -> Result<()> {
        let mut client = self.service::<HeartbeatClient>().await?;
        self.heartbeat = Some(tokio::spawn(async move {
            let mut interval = 15;
            while let Ok(next) = client.get_marco(interval).await {
                if client.send_polo().await.is_err() {
                    break;
                }
                interval = next.saturating_add(5).max(15);
            }
        }));
        Ok(())
    }
}

fn key(d: &UsbmuxdDevice) -> Option<String> {
    match d.connection_type {
        Connection::Usb => Some(d.udid.clone()),
        Connection::Network(_) => Some(format!("wifi:{}", d.udid)),
        _ => None,
    }
}

async fn mux() -> Result<Vec<UsbmuxdDevice>> {
    Ok(UsbmuxdAddr::default()
        .connect(1)
        .await?
        .get_devices()
        .await?)
}

async fn by_mux(d: &UsbmuxdDevice) -> Result<Phone> {
    Phone::trust(
        Arc::new(d.to_provider(UsbmuxdAddr::default(), LABEL)),
        &d.udid,
    )
    .await
}

async fn direct(ip: Ipv4Addr, allowed: &BTreeSet<String>) -> Result<Option<(String, Phone)>> {
    // iOS can hide the serial and use a private Wi-Fi MAC until StartSession.
    // Offer only existing system records for the requested phones. Never pair,
    // prompt, or accept a different device returned by a stale advertisement.
    for id in allowed {
        let Ok(pairing_file) = UsbmuxdAddr::default()
            .connect(1)
            .await?
            .get_pair_record(id)
            .await
        else {
            continue;
        };
        let provider = Arc::new(TcpProvider {
            addr: ip.into(),
            scope_id: None,
            pairing_file,
            label: LABEL.into(),
        });
        if let Ok(phone) = Phone::trust(provider, id).await {
            return Ok(Some((id.clone(), phone)));
        }
    }
    Ok(None)
}

type LanJobs = JoinSet<Result<Option<(String, Phone)>>>;

async fn lan_jobs(allowed: BTreeSet<String>) -> Result<LanJobs> {
    let mut jobs = JoinSet::new();
    if allowed.is_empty() {
        return Ok(jobs);
    }
    let slots = Arc::new(tokio::sync::Semaphore::new(4));
    for ips in bonjour::targets().await? {
        let slots = slots.clone();
        let ids = allowed.clone();
        jobs.spawn(async move {
            let _slot = slots.acquire().await?;
            let mut timed_out = false;
            for ip in ips {
                match timeout(Duration::from_secs(2), direct(ip, &ids)).await {
                    Ok(Ok(Some(found))) => return Ok(Some(found)),
                    Ok(Ok(None)) => (),
                    _ => timed_out = true,
                }
            }
            ensure!(!timed_out, "iPhone 无线连接超时");
            Ok(None)
        });
    }
    Ok(jobs)
}

async fn on_lan(serial: &str) -> Result<Phone> {
    let mut jobs = lan_jobs(BTreeSet::from([serial.to_owned()])).await?;
    while let Some(job) = jobs.join_next().await {
        if let Ok(Ok(Some((_, phone)))) = job {
            return Ok(phone);
        }
    }
    bail!("未找到 iPhone，请检查无线连接和信任状态")
}

pub async fn open(target: &str) -> Result<Phone> {
    let wifi = target.strip_prefix("wifi:");
    let found = crate::within(4, "iPhone USB 连接", "请检查数据线并重试", async {
        let d = mux()
            .await?
            .into_iter()
            .find(|d| key(d).as_deref() == Some(target))
            .context("未找到 iPhone，请检查 USB 或 Wi-Fi 连接")?;
        by_mux(&d).await
    })
    .await;
    match found {
        Ok(phone) => Ok(phone),
        _ if wifi.is_some() => {
            let mut phone = crate::within(
                7, "iPhone 无线连接", "请确认手机和 Mac 在同一 Wi-Fi 下", on_lan(wifi.unwrap()),
            ).await?;
            phone.keep_alive().await?;
            Ok(phone)
        }
        Err(e) => Err(e),
    }
}

#[derive(Default)]
struct Options {
    listing: bool,
    models: bool,
    inspect: BTreeSet<String>,
    only: Option<String>,
    known: BTreeSet<String>,
    excluded: BTreeSet<String>,
}
impl Options {
    fn parse(args: &[&str]) -> Result<Self> {
        let mut opts = Self::default();
        if args.first() == Some(&"--only") {
            ensure!(args.len() == 2, "只能指定一台无线设备");
            let serial = args[1].strip_prefix("wifi:").filter(|s| !s.is_empty())
                .context("缺少 iPhone 无线设备标识")?;
            opts.only = Some(args[1].into());
            opts.known.insert(serial.into());
            return Ok(opts);
        }
        let mut it = args.iter().copied();
        while let Some(arg) = it.next() {
            if arg == "--list-only" {
                opts.listing = true;
            } else if arg == "--models" {
                opts.models = true;
            } else if arg == "--inspect" {
                let id = it.next().context("缺少设备标识")?;
                opts.inspect.insert(id.to_owned());
                if let Some(serial) = id.strip_prefix("wifi:") {
                    opts.known.insert(serial.to_owned());
                }
            } else if arg == "--exclude" {
                opts.excluded
                    .insert(it.next().context("缺少排除的设备标识")?.to_string());
            } else {
                let id = if arg == "--known" {
                    it.next().context("缺少设备标识")?
                } else {
                    arg
                };
                opts.known
                    .insert(id.strip_prefix("wifi:").unwrap_or(id).to_string());
            }
        }
        Ok(opts)
    }

    fn fallback(&self, found: &BTreeMap<String, Value>) -> BTreeSet<String> {
        self.known
            .iter()
            .filter(|id| {
                let key = format!("wifi:{id}");
                !self.excluded.contains(&key) && !found.contains_key(&key)
            })
            .cloned()
            .collect()
    }
}

async fn inspect(d: UsbmuxdDevice, id: &str) -> Result<Option<Value>> {
    match by_mux(&d).await {
        Ok(mut phone) => phone.describe(id).await,
        Err(error) if error.to_string() == TRUST && d.connection_type == Connection::Usb => {
            Ok(Some(
                json!({"id":id,"state":"unauthorized","model":"iPhone","transport":"USB","platform":"iPhone"}),
            ))
        }
        Err(e) => Err(e),
    }
}

// Keep independent transport results as soon as they arrive. Dropping a slow
// LAN query must not discard a phone another query has already described.
#[derive(Default)]
struct Scan {
    found: BTreeMap<String, Value>,
    failed: BTreeSet<String>,
    usb_incomplete: bool,
    wifi_incomplete: bool,
}

impl Scan {
    fn record(&mut self, id: String, device: Result<Option<Value>>) {
        match device {
            Ok(Some(value)) => {
                self.failed.remove(&id);
                self.found.insert(id, value);
            }
            Ok(None) => (),
            Err(_) if id.starts_with("wifi:") => {
                if !self.found.contains_key(&id) {
                    self.failed.insert(id);
                }
            }
            Err(_) => self.usb_incomplete = true,
        }
    }

    async fn discover_wifi(&mut self, mut pending: BTreeSet<String>) -> Result<()> {
        let mut jobs = lan_jobs(pending.clone()).await?;
        let mut incomplete = false;
        while let Some(result) = jobs.join_next().await {
            match result {
                Ok(Ok(Some((serial, mut phone)))) if pending.contains(&serial) => {
                    let id = format!("wifi:{serial}");
                    let result = timeout(Duration::from_millis(650), phone.describe(&id))
                        .await
                        .context("无法读取 iPhone 设备信息")
                        .and_then(|r| r);
                    if result.is_ok() {
                        pending.remove(&serial);
                    }
                    self.record(id, result);
                    if pending.is_empty() {
                        break;
                    }
                }
                Ok(Ok(_)) => (),
                _ => incomplete = true,
            }
        }
        self.wifi_incomplete |= incomplete && !pending.is_empty();
        Ok(())
    }

    fn finish(self) -> Value {
        json!({"devices":self.found.into_values().collect::<Vec<_>>(),
            "usbComplete":!self.usb_incomplete,
            "wifiComplete":!self.wifi_incomplete && self.failed.is_empty()})
    }
}

pub async fn devices(args: &[&str]) -> Result<Value> {
    let mut opts = Options::parse(args)?;
    let mut scan = Scan::default();
    let mut jobs = JoinSet::new();
    let mut trust_failed = false;
    if let Ok(Ok(list)) = timeout(Duration::from_millis(1100), mux()).await {
        for d in list {
            let Some(id) = key(&d) else {
                continue;
            };
            if opts.only.as_ref().is_some_and(|target| target != &id) {
                continue;
            }
            if opts.excluded.contains(&id) {
                continue;
            }
            if opts.listing && !opts.inspect.contains(&id) {
                if opts.models {
                    jobs.spawn(async move {
                        let model = crate::listed::model(&d, LABEL).await;
                        let row = crate::listed::row(&id, model);
                        (id, Ok(Some(row)))
                    });
                } else {
                    scan.found.insert(id.clone(), crate::listed::row(&id, None));
                }
                continue;
            }
            if !opts.listing {
                opts.known.insert(d.udid.clone());
            }
            jobs.spawn(async move {
                let result = timeout(Duration::from_millis(2300), inspect(d, &id))
                    .await
                    .context("iPhone 设备信息超时")
                    .and_then(|r| r);
                (id, result)
            });
        }
    } else {
        scan.usb_incomplete = true;
        scan.wifi_incomplete = opts.known.is_empty();
    }
    while let Some(job) = jobs.join_next().await {
        match job {
            Ok((id, result)) => {
                trust_failed |= result.as_ref().is_err_and(|e| e.to_string() == TRUST);
                scan.record(id, result);
            }
            Err(_) => {
                scan.usb_incomplete = true;
                scan.wifi_incomplete = true;
            }
        }
    }
    let ids = opts.fallback(&scan.found);
    if !matches!(
        timeout(Duration::from_millis(4100), scan.discover_wifi(ids)).await,
        Ok(Ok(()))
    ) {
        scan.wifi_incomplete = true;
    }
    if opts.only.is_some() && scan.found.is_empty() {
        if trust_failed {
            bail!("iPhone 信任验证未通过。请解锁手机，必要时接入 USB 并确认信任此电脑。");
        }
        if scan.wifi_incomplete || !scan.failed.is_empty() {
            bail!("未能确认 iPhone 无线连接。请解锁手机，检查同一 Wi-Fi 和本地网络权限后重试。");
        }
        bail!("未发现这台 iPhone。请唤醒手机并确认同一 Wi-Fi，必要时通过 USB 检查信任和 Finder 无线连接设置。");
    }
    Ok(scan.finish())
}

// The library's get_apps requests every Info.plist in full. Ask for only the
// fields consumed by app_list, including the visibility checks for system apps.
fn picker_request(bundle: Option<&str>) -> Value {
    let mut options = json!({
        "ApplicationType": "Any",
        "ReturnAttributes": [
            "CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName",
            "CFBundleShortVersionString", "CFBundleVersion", "CFBundlePackageType",
            "IsPlaceholder", "IsLaunchProhibited", "SBAppIsHidden", "SBAppTags"
        ]
    });
    if let Some(id) = bundle {
        options["BundleIDs"] = json!([id]);
    }
    json!({"Command":"Lookup","ClientOptions":options})
}

async fn picker_entries(
    service: &mut InstallationProxyClient,
    bundle: Option<&str>,
) -> Result<std::collections::HashMap<String, plist::Value>> {
    let mut data = vec![0; 4];
    plist::to_writer_xml(&mut data, &picker_request(bundle))?;
    let length = u32::try_from(data.len() - 4)?;
    data[..4].copy_from_slice(&length.to_be_bytes());
    let channel = &mut service.idevice;
    channel.send_raw(&data).await?;
    let header = channel.read_raw(4).await?;
    let length = u32::from_be_bytes(header.try_into().ok().context("Lookup length")?);
    ensure!((1..=16 * 1024 * 1024).contains(&length), "invalid Lookup size");
    let mut result: plist::Dictionary = plist::from_bytes(&channel.read_raw(length as usize).await?)?;
    ensure!(!result.contains_key("Error"), "Lookup not supported");
    let entries = result.remove("LookupResult").and_then(plist::Value::into_dictionary)
        .context("missing LookupResult")?;
    ensure!(bundle.is_some() || !entries.is_empty(), "empty LookupResult");
    Ok(entries.into_iter().collect())
}

pub async fn apps(target: &str, bundle: Option<&str>) -> Result<Value> {
    if let Some(id) = bundle {
        ensure!(!id.is_empty() && id.len() <= 255 && !id.chars().any(char::is_control), "无效的应用标识");
    }
    // A stalled socket can strand a complete list behind a single read.
    // Retry once with a new, independently verified session on the same
    // transport. The command's outer deadline covers both attempts.
    if target.starts_with("wifi:") {
        match timeout(Duration::from_secs(6), read_apps(target, bundle)).await {
            Ok(Err(error)) if socket_failed(&error) => (),
            Ok(result) => return result,
            Err(_) => (),
        }
    }
    read_apps(target, bundle).await
}

fn socket_failed(error: &anyhow::Error) -> bool {
    matches!(error.downcast_ref::<idevice::IdeviceError>(), Some(idevice::IdeviceError::Socket(_)))
}

async fn read_apps(target: &str, bundle: Option<&str>) -> Result<Value> {
    let mut phone = open(target).await?;
    let mut service = phone.service::<InstallationProxyClient>().await?;
    let mut entries = match picker_entries(&mut service, bundle).await {
        Ok(entries) => entries,
        Err(error) if socket_failed(&error) => return Err(error),
        Err(_) => {
            // Preserve support for services without attribute projection.
            let mut legacy = InstallationProxyClient::connect(&*phone.provider).await?;
            let ids = bundle.map(|id| vec![id.to_owned()]);
            match legacy.get_apps(Some("Any"), ids.clone()).await {
                Ok(entries) => entries,
                Err(_) => {
                    let mut user = InstallationProxyClient::connect(&*phone.provider).await?;
                    user.get_apps(Some("User"), ids).await?
                }
            }
        }
    };
    let Some(id) = bundle else { return Ok(app_list(entries)) };
    entries.retain(|key, _| key == id);
    let mut result = app_list(entries);
    // Never fetch a whole phone's icons. A missing icon is optional and
    // should not delay selection or discard the localized name and version.
    if let Some(app) = result.get_mut(0) {
        let read_icon = async {
            let mut board = phone.service::<SpringBoardServicesClient>().await?;
            Ok::<_, anyhow::Error>(board.get_icon_pngdata(id.to_owned()).await?)
        };
        if let Ok(Ok(png)) = timeout(Duration::from_millis(1500), read_icon).await
            && png.len() <= 512 * 1024 && png.starts_with(b"\x89PNG\r\n\x1a\n")
        {
            app["icon"] = STANDARD.encode(png).into();
        }
    }
    Ok(result)
}

fn app_list(entries: std::collections::HashMap<String, plist::Value>) -> Value {
    let mut list = vec![];
    for (id, app) in entries {
        let Some(info) = app.as_dictionary() else {
            continue;
        };
        let text = |k: &str| {
            info.get(k)
                .and_then(plist::Value::as_string)
                .filter(|s| !s.is_empty())
        };
        // Do not expose hidden helper apps, extensions or offloaded stubs.
        // A com.apple prefix alone says nothing about launchability.
        if id.trim().is_empty()
            || ["IsPlaceholder", "IsLaunchProhibited", "SBAppIsHidden"]
                .iter()
                .any(|key| info.get(*key).and_then(plist::Value::as_boolean) == Some(true))
            || info.get("SBAppTags").and_then(plist::Value::as_array)
                .is_some_and(|tags| tags.iter().any(|tag| tag.as_string() == Some("hidden")))
            || text("CFBundlePackageType").is_some_and(|kind| kind != "APPL")
        {
            continue;
        }
        let name = text("CFBundleDisplayName")
            .or_else(|| text("CFBundleName"))
            .unwrap_or(&id);
        let version = match (text("CFBundleShortVersionString"), text("CFBundleVersion")) {
            (Some(s), Some(b)) if s != b => Some(format!("{s}({b})")),
            (a, b) => a.or(b).map(str::to_owned),
        };
        list.push(json!({"id":id,"name":name,"version":version}));
    }
    Value::Array(list)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn picker_retries_socket_errors_only() {
        let lost: idevice::IdeviceError = std::io::Error::from(std::io::ErrorKind::BrokenPipe).into();
        assert!(socket_failed(&anyhow::Error::new(lost)));
        assert!(!socket_failed(&anyhow::anyhow!(TRUST)));
        assert!(!socket_failed(&anyhow::anyhow!("device identity mismatch")));
    }

    #[test]
    fn picker_limits_metadata_and_only_targets_the_selected_app() {
        let all = picker_request(None);
        assert!(all["ClientOptions"].get("BundleIDs").is_none());
        let fields = all["ClientOptions"]["ReturnAttributes"].as_array().unwrap();
        for field in ["CFBundleName", "CFBundleShortVersionString", "IsPlaceholder", "SBAppTags", "SBAppIsHidden"] {
            assert!(fields.iter().any(|s| s == field));
        }
        let one = picker_request(Some("com.example.a-b"));
        assert_eq!(one["ClientOptions"]["BundleIDs"], json!(["com.example.a-b"]));
        assert_eq!(one["ClientOptions"]["ReturnAttributes"], all["ClientOptions"]["ReturnAttributes"]);
    }
    #[test]
    fn app_picker_keeps_real_system_and_user_apps() {
        let entries = [
            ("com.apple.Preferences", json!({"ApplicationType":"System","CFBundleName":"Settings","CFBundlePackageType":"APPL"})),
            ("com.apple.mobileslideshow", json!({"ApplicationType":"System","CFBundleDisplayName":"照片","CFBundleName":"MobileSlideShow"})),
            ("game.test", json!({"ApplicationType":"User","CFBundleShortVersionString":"2","CFBundleVersion":"3"})),
            ("hidden", json!({"SBAppTags":["hidden"]})),
            ("stub", json!({"IsPlaceholder":true})),
            ("blocked", json!({"IsLaunchProhibited":true})),
            ("extension", json!({"CFBundlePackageType":"XPC!"})),
        ];
        let result = app_list(entries.into_iter().map(|(id, v)| {
            (id.to_string(), serde_json::from_value(v).unwrap())
        }).collect());
        let apps = result.as_array().unwrap();
        assert_eq!(apps.len(), 3);
        assert!(apps.iter().any(|v| v["name"] == "Settings"));
        assert!(apps.iter().any(|v| v["name"] == "照片"));
        assert!(apps.iter().any(|v| v["name"] == "game.test" && v["version"] == "2(3)"));
        assert_eq!(app_list(Default::default()), json!([]));
    }

    #[test]
    fn only_wifi_limits_fallback_to_selected_phone() {
        let opt = Options::parse(&["--only", "wifi:A"]).unwrap();
        assert_eq!(opt.only.as_deref(), Some("wifi:A"));
        assert_eq!(opt.fallback(&BTreeMap::new()), BTreeSet::from(["A".into()]));
        assert!(Options::parse(&["--only", "wifi:"]).is_err());
        assert!(Options::parse(&["--only", "wifi:A", "--known", "B"]).is_err());
    }
    #[test]
    fn listing_only_probes_explicit_wireless_targets() {
        let list = Options::parse(&["--list-only"]).unwrap();
        assert!(list.listing && !list.models && list.inspect.is_empty() && list.known.is_empty());
        let search = Options::parse(&["--list-only", "--models"]).unwrap();
        assert!(search.listing && search.models && search.inspect.is_empty() && search.known.is_empty());
        let selected = Options::parse(&["--list-only", "--inspect", "A", "--inspect", "wifi:B"]).unwrap();
        assert_eq!(selected.known, BTreeSet::from(["B".to_string()]));
        assert!(!selected.inspect.contains("wifi:A"));
        assert!(Options::parse(&["--inspect"]).is_err());
    }

    #[test]
    fn exclusions_are_transport_specific() {
        let opt = Options::parse(&[
            "wifi:A",
            "--known",
            "B",
            "--known",
            "C",
            "--exclude",
            "wifi:A",
            "--exclude",
            "B",
        ])
        .unwrap();
        let found = BTreeMap::from([("wifi:C".to_string(), json!({}))]);
        assert_eq!(opt.fallback(&found), BTreeSet::from(["B".to_string()]));
        assert!(Options::parse(&["--exclude"]).is_err());
    }
    #[test]
    fn failures_preserve_other_phones_and_transports() {
        let mut scan = Scan::default();
        scan.record("one".into(), Ok(Some(json!({"id":"one"}))));
        for id in ["wifi:one", "wifi:two"] {
            scan.record(id.into(), Ok(Some(json!({"id":id}))));
        }
        scan.record("wifi:slow".into(), Err(anyhow::anyhow!("timeout")));
        let result = scan.finish();
        assert_eq!(result["devices"].as_array().unwrap().len(), 3);
        assert_eq!(result["usbComplete"], true);
        assert_eq!(result["wifiComplete"], false);
        let mut scan = Scan::default();
        scan.record("slow".into(), Err(anyhow::anyhow!("timeout")));
        scan.record("two".into(), Ok(Some(json!({"id":"two"}))));
        scan.record("wifi:one".into(), Err(anyhow::anyhow!("stale mux")));
        scan.record("wifi:one".into(), Ok(Some(json!({"id":"wifi:one"}))));
        let result = scan.finish();
        assert_eq!(result["usbComplete"], false);
        assert_eq!(result["wifiComplete"], true);
        assert_eq!(result["devices"].as_array().unwrap().len(), 2);
    }

    #[tokio::test]
    #[ignore = "needs a trusted iPhone advertised on Wi-Fi"]
    async fn paired_bonjour() {
        // A trusted Wi-Fi phone may advertise on Bonjour while absent from
        // usbmuxd. Exercise the same known-device path as the application.
        let known = if let Ok(id) = std::env::var("XPIN_TEST_IOS_UDID") {
            assert!(!id.is_empty());
            BTreeSet::from([id])
        } else {
            mux()
                .await
                .unwrap()
                .into_iter()
                .map(|d| d.udid)
                .collect::<BTreeSet<_>>()
        };
        assert!(!known.is_empty());
        // Exercise the production deadlines, including a stalled description
        // after successful identity verification on a weak wireless link.
        let mut scan = Scan::default();
        timeout(Duration::from_millis(4100), scan.discover_wifi(known.clone()))
            .await.expect("Bonjour discovery timed out").unwrap();
        assert!(known.iter().any(|serial| {
            let key = format!("wifi:{serial}");
            scan.found.get(&key).is_some_and(|device| {
                device["id"] == key && device["transport"] == "Wi-Fi" && device["state"] == "device"
            })
        }), "No trusted iPhone found through Bonjour");
    }
}
