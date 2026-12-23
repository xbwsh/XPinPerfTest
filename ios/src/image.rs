//! On-demand Apple developer images. No preinstalled SDK, daemon, root or
//! system-wide mount changes are needed. Validate before caching or uploading.
use anyhow::{Context, Result, ensure};
use idevice::{cryptexd::Cryptex1Assets, tss};
use plist::{Dictionary, Value};
use sha2::{Digest, Sha256};
use std::{
    path::{Path, PathBuf},
    process::Stdio,
};
use tokio::{fs, io::AsyncWriteExt, process::Command};

const BUILD: &str = "27C47";
const RESTORE: &str = "/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore";
const SHA256: &str = include_str!("../ddi-27C47.sha256");
const SOURCE: &str = "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage";
const LIMIT: u64 = 64 * 1024 * 1024;

fn cache() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|home| {
            home.join("Library/Caches/local.xpinperftest.monitor/DDI")
                .join(BUILD)
        })
}

fn https() -> Command {
    let mut c = Command::new("/usr/bin/curl");
    c.kill_on_drop(true)
        .args([
            "-q",
            "--silent",
            "--show-error",
            "--fail",
            "--proto",
            "=https",
            "--connect-timeout",
            "8",
            "--max-time",
            "45",
            "--max-filesize",
            "67108864",
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    c
}

fn valid(data: &[u8], expected: &str) -> bool {
    !data.is_empty()
        && data.len() as u64 <= LIMIT
        && format!("{:x}", Sha256::digest(data)) == expected
}

async fn asset(kind: &str, name: &str) -> Result<Vec<u8>> {
    let path = format!("{kind}/{name}");
    let digest = SHA256
        .lines()
        .filter_map(|line| line.split_once("  "))
        .find(|(_, n)| *n == path)
        .context("开发者映像缺少校验信息")?
        .0;
    let dest = cache().map(|p| p.join(&path));
    if let Some(file) = dest.as_ref()
        && fs::metadata(file).await.is_ok_and(|m| m.len() <= LIMIT)
        && let Ok(data) = fs::read(file).await
        && valid(&data, digest)
    {
        return Ok(data);
    }
    let url = format!("{SOURCE}/ddi-{BUILD}/PersonalizedImages/Xcode_iOS_DDI_{kind}/{name}");
    let output = https().arg(url).output().await?;
    ensure!(
        output.status.success(),
        "下载 iPhone 开发者映像失败，请检查网络后重试"
    );
    let data = output.stdout;
    ensure!(valid(&data, digest), "iPhone 开发者映像校验失败");
    if let Some(file) = dest
        && let Some(parent) = file.parent()
        && fs::create_dir_all(parent).await.is_ok()
    {
        // Parallel phone sessions must never observe a partial download.
        let tmp = parent.join(uuid::Uuid::new_v4().to_string());
        if fs::write(&tmp, &data).await.is_err() || fs::rename(&tmp, &file).await.is_err() {
            let _ = fs::remove_file(tmp).await;
        }
    }
    Ok(data)
}

pub async fn cryptex() -> Result<Cryptex1Assets> {
    // A Mac may have a system DDI from a different Xcode release. Only
    // reuse the build that matches the trace collector's pinned assets.
    if let Ok(bytes) = fs::read(Path::new(RESTORE).join("BuildManifest.plist")).await
        && let Ok(manifest) = plist::from_bytes::<Dictionary>(&bytes)
        && manifest
            .get("ProductBuildVersion")
            .and_then(Value::as_string)
            == Some(BUILD)
        && let Ok(local) = Cryptex1Assets::load(RESTORE).await
    {
        return Ok(local);
    }
    let kind = "Cryptex";
    let (manifest, image, trust, info, volume) = tokio::try_join!(
        asset(kind, "BuildManifest.plist"),
        asset(kind, "Image.dmg"),
        asset(kind, "Image.dmg.trustcache"),
        asset(kind, "Image.dmg.cryptex_info"),
        asset(kind, "Image.dmg.root_hash")
    )?;
    let manifest: Dictionary = plist::from_bytes(&manifest)?;
    Ok(Cryptex1Assets::from_parts(
        image,
        trust,
        info,
        volume,
        tss::select_cryptex_build_identity(&manifest)?.clone(),
    ))
}

pub async fn personalized() -> Result<(Dictionary, Vec<u8>, Vec<u8>)> {
    let kind = "Personalized";
    let (manifest, image, trust) = tokio::try_join!(
        asset(kind, "BuildManifest.plist"),
        asset(kind, "Image.dmg"),
        asset(kind, "Image.dmg.trustcache")
    )?;
    Ok((plist::from_bytes(&manifest)?, image, trust))
}

pub async fn legacy(version: &str) -> Result<(Vec<u8>, Vec<u8>)> {
    let mut fields = version.split('.');
    let major = fields.next().context("无法读取系统版本")?.parse::<u32>()?;
    let minor = fields.next().unwrap_or("0").parse::<u32>()?;
    let v = format!("{major}.{minor}");
    let root = Path::new(
        "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/DeviceSupport",
    )
    .join(&v);
    if let (Ok(img), Ok(sig)) = (
        fs::read(root.join("DeveloperDiskImage.dmg")).await,
        fs::read(root.join("DeveloperDiskImage.dmg.signature")).await,
    ) {
        return Ok((img, sig));
    }
    let url = format!("{SOURCE}/ddi-{BUILD}/DeveloperDiskImages/{v}/DeveloperDiskImage.dmg");
    let img = https().arg(&url).output().await?;
    let sig = https().arg(format!("{url}.signature")).output().await?;
    ensure!(
        img.status.success()
            && sig.status.success()
            && !img.stdout.is_empty()
            && !sig.stdout.is_empty(),
        "未找到适用于 iOS {v} 的已签名开发者映像"
    );
    // The device's image mounter authenticates the companion Apple signature.
    Ok((img.stdout, sig.stdout))
}

// idevice 0.1.68's default TSS transport uses plain HTTP. Reuse its public
// request builder but export only signing fields and contact Apple over TLS.
// Never put device identifiers in arguments, on disk, or in diagnostics.
pub fn signing_fields(
    mut req: tss::TSSRequest,
    identity: &Dictionary,
    extra: &Dictionary,
) -> Dictionary {
    let mut out = Dictionary::new();
    let keys = [
        "@HostPlatformInfo",
        "@VersionInfo",
        "@UUID",
        "@ApImg4Ticket",
        "@BBTicket",
        "@Cryptex1,Ticket",
        "ApBoardID",
        "ApChipID",
        "ApECID",
        "ApProductionMode",
        "ApSecurityDomain",
        "ApSecurityMode",
        "UID_MODE",
        "ApNonce",
        "SepNonce",
        "Cryptex1,ProductionMode",
        "Cryptex1,Nonce",
        "Cryptex1,UDID",
        "Cryptex1,UniqueTagList",
    ];
    let manifest = identity.get("Manifest").and_then(Value::as_dictionary);
    for key in keys
        .into_iter()
        .chain(identity.keys().map(String::as_str))
        .chain(extra.keys().map(String::as_str))
        .chain(
            manifest
                .into_iter()
                .flat_map(|m| m.keys().map(String::as_str)),
        )
    {
        if let Some(value) = req.remove(key) {
            out.insert(key.to_owned(), value);
        }
    }
    out
}

pub async fn ticket(fields: Dictionary) -> Result<Vec<u8>> {
    let mut body = vec![];
    plist::to_writer_xml(&mut body, &fields)?;
    let mut proc = https()
        .args([
            "-H",
            "Content-Type: text/xml; charset=utf-8",
            "-H",
            "Cache-Control: no-cache",
            "-A",
            "InetURL/1.0",
            "--data-binary",
            "@-",
            "https://gs.apple.com/TSS/controller?action=2",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    proc.stdin
        .take()
        .context("无法发送映像签发请求")?
        .write_all(&body)
        .await?;
    let output = proc.wait_with_output().await?;
    ensure!(
        output.status.success(),
        "无法连接 Apple 签发服务，请检查网络"
    );
    decode_ticket(&output.stdout)
}

fn decode_ticket(bytes: &[u8]) -> Result<Vec<u8>> {
    let text = std::str::from_utf8(bytes)?;
    let (header, body) = text
        .split_once("REQUEST_STRING=")
        .context("Apple 未返回开发者映像签名")?;
    ensure!(
        header.starts_with("STATUS=0&MESSAGE=SUCCESS"),
        "Apple 拒绝开发者映像签发请求"
    );
    let mut response: Dictionary = plist::from_bytes(body.as_bytes())?;
    response
        .remove("Cryptex1,Ticket")
        .or_else(|| response.remove("ApImg4Ticket"))
        .and_then(Value::into_data)
        .filter(|v| !v.is_empty())
        .context("开发者映像签名缺失")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn apple_ticket_must_be_a_success_with_data() {
        let mut response = Dictionary::new();
        response.insert("Cryptex1,Ticket".into(), Value::Data(vec![9, 3, 4]));
        let mut data = b"STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING=".to_vec();
        plist::to_writer_xml(&mut data, &response).unwrap();
        assert_eq!(decode_ticket(&data).unwrap(), vec![9, 3, 4]);
        data[7] = b'1';
        assert!(decode_ticket(&data).is_err());
        assert!(decode_ticket(b"STATUS=0&MESSAGE=SUCCESS").is_err());
    }

    #[test]
    fn manifest_is_pinned() {
        assert_eq!(SHA256.lines().count(), 8);
        for row in SHA256.lines() {
            let (hash, file) = row.split_once("  ").unwrap();
            assert_eq!(hash.len(), 64);
            assert!(hash.bytes().all(|c| c.is_ascii_hexdigit()));
            assert!(file.starts_with("Personalized/") || file.starts_with("Cryptex/"));
            assert!(!valid(b"truncated", hash));
        }
    }

    // Explicit offline validation of the downloaded payloads. Never install or
    // contact the signing service from a test.
    #[tokio::test]
    #[ignore = "set XPIN_DDI_TEST_ROOT to a downloaded image directory"]
    async fn offline_images() {
        let dir = PathBuf::from(std::env::var_os("XPIN_DDI_TEST_ROOT").unwrap());
        for row in SHA256.lines() {
            let (hash, file) = row.split_once("  ").unwrap();
            let bytes = std::fs::read(dir.join(file)).unwrap();
            assert!(valid(&bytes, hash), "{file}");
            if file.ends_with(".plist") {
                let d: Dictionary = plist::from_bytes(&bytes).unwrap();
                assert_eq!(d["ProductBuildVersion"].as_string(), Some(BUILD));
            }
        }
        let assets = Cryptex1Assets::load(dir.join("Cryptex")).await.unwrap();
        assets.cryptex1_properties().unwrap();
        assets.nonce_domain().unwrap();
        let mut ids = Dictionary::new();
        ids.insert("img4_chip_chip".into(), 1u64.into());
        ids.insert("img4_chip_ecid".into(), 5u64.into());
        ids.insert("img4_chip_cpro".into(), true.into());
        let mut request = tss::TSSRequest::new();
        request
            .add_cryptex1_tags(&assets.build_identity, &ids, &[0; 32])
            .unwrap();
        let body = signing_fields(request, &assets.build_identity, &ids);
        for field in [
            "@UUID",
            "@Cryptex1,Ticket",
            "Cryptex1,ChipID",
            "Cryptex1,ProductClass",
            "Cryptex1,Nonce",
            "Cryptex1,UDID",
            "Cryptex1,GenericTrustCache",
            "Cryptex1,GenericVolume",
            "Cryptex1,CryptexInfoPlist",
        ] {
            assert!(body.contains_key(field), "{field}");
        }
        assert!(!body.contains_key("img4_chip_ecid"));
        assert!(!body.contains_key("Cryptex1,GenericDmg")); // not flagged for personalization
    }
}
