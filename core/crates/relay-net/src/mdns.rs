//! Advertises the PC as `_relaydeck._tcp.local.` so phones can find it.

use anyhow::Result;
use mdns_sd::{ServiceDaemon, ServiceInfo};
use std::collections::HashMap;
use uuid::Uuid;

pub const SERVICE_TYPE: &str = "_relaydeck._tcp.local.";

pub struct Advertiser {
    daemon: ServiceDaemon,
    instance: String,
    host: String,
    server_id: Uuid,
    port: u16,
    thumbprint: String,
    registered: Option<String>,
}

impl Advertiser {
    pub fn new(server_id: Uuid, port: u16, thumbprint: &str) -> Result<Self> {
        let short = &server_id.simple().to_string()[..8];
        Ok(Self {
            daemon: ServiceDaemon::new()?,
            instance: format!("RelayDeck-{short}"),
            host: format!("relaydeck-{short}.local."),
            server_id,
            port,
            thumbprint: thumbprint.to_string(),
            registered: None,
        })
    }

    /// (Re)publishes the service with the current name and pairing id.
    pub fn publish(&mut self, name: &str, pairing_id: Option<&str>) -> Result<()> {
        if let Some(fullname) = self.registered.take() {
            let _ = self.daemon.unregister(&fullname);
        }
        let mut txt = HashMap::new();
        txt.insert("sid".to_string(), self.server_id.to_string());
        txt.insert("name".to_string(), name.chars().take(60).collect());
        txt.insert("fp".to_string(), self.thumbprint[..16].to_string());
        txt.insert("pv".to_string(), relay_model::PROTOCOL_VERSION.to_string());
        if let Some(pid) = pairing_id {
            txt.insert("pid".to_string(), pid.to_string());
        }
        let info = ServiceInfo::new(SERVICE_TYPE, &self.instance, &self.host, "", self.port, txt)?
            .enable_addr_auto();
        let fullname = info.get_fullname().to_string();
        self.daemon.register(info)?;
        self.registered = Some(fullname);
        Ok(())
    }
}

impl Drop for Advertiser {
    fn drop(&mut self) {
        if let Some(fullname) = self.registered.take() {
            let _ = self.daemon.unregister(&fullname);
        }
        let _ = self.daemon.shutdown();
    }
}
