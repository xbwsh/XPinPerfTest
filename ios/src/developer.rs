//! Match the developer service transport to the OS. Reuse an active DDI and
//! refresh discovery after preparing a missing one. Never replace or unmount it.
use crate::{device::Phone, dtx::Dtx, emit, image, power};
use anyhow::{Context, Result, ensure};
use idevice::{
    Idevice, IdeviceService, IdeviceSocket, RsdService,
    core_device_proxy::CoreDeviceProxy,
    cryptexd::{self, CryptexInstallRequest, CryptexdClient},
    mobile_image_mounter::ImageMounter,
    rsd::RsdHandshake,
    tcp::handle::AdapterHandle,
    tss::{self, TSSRequest},
};
use plist::{Dictionary, Value};
use serde_json::json;
use sha2::{Digest, Sha384};

const DVT: &str = "com.apple.instruments.dtservicehub";
type Cryptex = CryptexdClient<IdeviceSocket>;

pub async fn instruments(phone: &mut Phone, allow_prepare: bool) -> Result<Dtx> {
    let major = phone
        .version
        .split('.')
        .next()
        .context("缺少 iOS 版本")?
        .parse::<u32>()?;
    if major >= 16 {
        let mode = phone
            .lockdown
            .get_value(
                Some("DeveloperModeStatus"),
                Some("com.apple.security.mac.amfi"),
            )
            .await?;
        ensure!(
            power::flag(&mode) == Some(true),
            "请在 iPhone 的「隐私与安全性」中启用开发者模式"
        );
    }
    if major < 17 {
        return legacy(phone, major, allow_prepare).await;
    }
    let (mut handle, mut rsd) = tunnel(phone).await?;
    if !rsd.services.contains_key(DVT) && allow_prepare {
        preparing()?;
        let cryptex = major >= 27
            && rsd
                .services
                .get(Cryptex::rsd_service_name().as_ref())
                .is_some_and(|s| {
                    s.features
                        .as_ref()
                        .is_none_or(|f| f.iter().any(|v| v == cryptexd::FEATURE_CRYPTEX_INSTALL))
                });
        if cryptex {
            prepare_cryptex(&mut handle, &mut rsd).await?;
        } else {
            prepare_personalized(phone, &mut handle, &mut rsd).await?;
        }
        drop(handle);
        (handle, rsd) = tunnel(phone).await?;
    }
    let port = rsd
        .services
        .get(DVT)
        .context("开发者映像已准备，诊断服务仍不可用，请解锁设备后重试")?
        .port;
    Dtx::connect(Box::new(handle.connect(port).await?)).await
}

fn preparing() -> Result<()> {
    emit(&json!({"status":"正在准备 Apple 开发者磁盘映像…"}))
}

async fn tunnel(phone: &Phone) -> Result<(AdapterHandle, RsdHandshake)> {
    let proxy = CoreDeviceProxy::connect(&*phone.provider)
        .await
        .context("无法连接 iPhone 开发者服务，请检查开发者模式")?;
    let port = proxy.tunnel_info().server_rsd_port;
    let mut h = proxy.create_software_tunnel()?.to_async_handle();
    let rsd = RsdHandshake::new(h.connect(port).await?).await?;
    Ok((h, rsd))
}

async fn prepare_cryptex(h: &mut AdapterHandle, rsd: &mut RsdHandshake) -> Result<()> {
    if cryptexd::installed_ddi(h, rsd).await?.is_some() {
        return Ok(());
    }
    let assets = image::cryptex().await?;
    let ids = Cryptex::connect_rsd(h, rsd)
        .await?
        .read_personalization_identifiers()
        .await?;
    let nonce = Cryptex::connect_rsd(h, rsd)
        .await?
        .cryptex_nonce(assets.nonce_domain()?)
        .await?;
    let mut request = TSSRequest::new();
    request.add_cryptex1_tags(&assets.build_identity, &ids, &nonce)?;
    let ticket =
        image::ticket(image::signing_fields(request, &assets.build_identity, &ids)).await?;
    let properties = assets.cryptex1_properties()?;
    let install = CryptexInstallRequest::new(
        assets.image,
        assets.trustcache,
        ticket,
        assets.info,
        assets.volumehash,
        properties,
    );
    Cryptex::connect_rsd(h, rsd)
        .await?
        .install(install)
        .await
        .context("iPhone 开发者映像安装失败")?;
    Ok(())
}

async fn prepare_personalized(
    phone: &mut Phone,
    h: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
) -> Result<()> {
    let mut mount = ImageMounter::connect_rsd(h, rsd).await?;
    match mount.lookup_image("Personalized").await {
        Ok(_) => return Ok(()),
        Err(idevice::IdeviceError::NotFound) => (),
        Err(e) => return Err(e.into()),
    }
    let (manifest, dmg, cache) = image::personalized().await?;
    let ticket = match mount
        .query_personalization_manifest("DeveloperDiskImage", Sha384::digest(&dmg).to_vec())
        .await
    {
        Ok(ticket) => ticket,
        Err(_) => {
            // Missing cached tickets close the image-mounter connection.
            mount = ImageMounter::connect_rsd(h, rsd).await?;
            let ids = mount.query_personalization_identifiers(None).await?;
            let board = ids
                .get("BoardId")
                .and_then(Value::as_unsigned_integer)
                .context("缺少 BoardId")?;
            let chip = ids
                .get("ChipID")
                .and_then(Value::as_unsigned_integer)
                .context("缺少 ChipID")?;
            let ecid = phone
                .lockdown
                .get_value(Some("UniqueChipID"), None)
                .await?
                .as_unsigned_integer()
                .context("缺少 UniqueChipID")?;
            let identity = tss::select_build_identity(&manifest, board, chip, None)?;
            let nonce = mount.query_nonce(Some("DeveloperDiskImage")).await?;
            let mut request = TSSRequest::new();
            request.add_ap_personalization_identifiers(&ids);
            request.set_ap_img4_ticket(true);
            request.set_bb_ticket(true);
            request.add_common_tags(board, chip, ecid, Some(nonce), Some(vec![0; 20]));
            let params: Dictionary = ["ApProductionMode", "ApSecurityMode", "ApSupportsImg4"]
                .into_iter()
                .map(|k| (k.to_string(), Value::Boolean(true)))
                .collect();
            let rules = identity
                .get("Manifest")
                .and_then(Value::as_dictionary)
                .and_then(|d| d.get("LoadableTrustCache"))
                .and_then(Value::as_dictionary)
                .and_then(|d| d.get("Info"))
                .and_then(Value::as_dictionary)
                .and_then(|d| d.get("RestoreRequestRules"))
                .and_then(Value::as_array);
            request.populate_from_manifest(identity, &params, rules.map(Vec::as_slice))?;
            image::ticket(image::signing_fields(request, identity, &ids)).await?
        }
    };
    mount
        .upload_image("Personalized", &dmg, ticket.clone())
        .await?;
    mount
        .mount_image("Personalized", ticket, Some(cache), None)
        .await?;
    Ok(())
}

async fn legacy(phone: &mut Phone, major: u32, allow_prepare: bool) -> Result<Dtx> {
    let mut mount = ImageMounter::connect(&*phone.provider).await?;
    match mount.lookup_image("Developer").await {
        Ok(_) => (),
        Err(idevice::IdeviceError::NotFound) if allow_prepare => {
            preparing()?;
            let (img, sig) = image::legacy(&phone.version).await?;
            mount.mount_developer(&img, sig).await?;
        }
        Err(e) => return Err(e.into()),
    }
    let service = if major < 14 {
        "com.apple.instruments.remoteserver"
    } else {
        "com.apple.instruments.remoteserver.DVTSecureSocketProxy"
    };
    let (port, ssl) = phone.lockdown.start_service(service).await?;
    let mut conn = phone.provider.connect(port).await?;
    if ssl {
        let pair = phone.provider.get_pairing_file().await?;
        if major < 14 {
            // Older Instruments services authenticate only the initial handshake.
            let raw = Shared(std::sync::Arc::new(std::sync::Mutex::new(
                conn.get_socket().context("诊断连接已断开")?,
            )));
            let mut hello = Idevice::new(Box::new(raw.clone()), phone.provider.label());
            hello.start_session(&pair, false).await?;
            drop(hello);
            return Dtx::connect(Box::new(raw)).await;
        }
        conn.start_session(&pair, false).await?;
    }
    Dtx::connect(conn.get_socket().context("诊断连接已断开")?).await
}

use std::{
    io,
    pin::Pin,
    sync::{Arc, Mutex},
    task::{Context as Ctx, Poll},
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

#[derive(Clone, Debug)]
struct Shared(Arc<Mutex<IdeviceSocket>>);
impl AsyncRead for Shared {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Ctx<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut *self.0.lock().unwrap()).poll_read(cx, buf)
    }
}
impl AsyncWrite for Shared {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Ctx<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        Pin::new(&mut *self.0.lock().unwrap()).poll_write(cx, buf)
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut Ctx<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut *self.0.lock().unwrap()).poll_flush(cx)
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Ctx<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut *self.0.lock().unwrap()).poll_shutdown(cx)
    }
}
