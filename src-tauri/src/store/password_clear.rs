//! Explicit login/proxy clears live on the private disk row so the paired
//! hosts/vault commit carries the intent. The public configuration has no
//! clear marker and absence alone does not supply one.
use crate::{
    host_context::identity::Publication,
    types::{AppConfig, ProxyProfile},
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use uuid::Uuid;

const FIELD: &str = "_password_cleared_for";

#[derive(Clone, Copy)]
pub(crate) enum Edit<'a> {
    Login { from: &'a str, to: &'a str },
    Proxy(&'a str),
}

impl Edit<'_> {
    pub(super) fn slot(self, config: &AppConfig) -> (String, Option<&str>) {
        match self {
            Self::Login { from, .. } => (
                crate::secrets::host_account(from),
                config
                    .hosts
                    .iter()
                    .find(|host| host.name == from)
                    .and_then(|host| host.password.as_deref()),
            ),
            Self::Proxy(id) => (
                crate::secrets::proxy_account(id),
                config
                    .proxies
                    .iter()
                    .find(|proxy| proxy.id == id)
                    .and_then(|proxy| proxy.password.as_deref()),
            ),
        }
    }
}

#[derive(Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Binding {
    Login(Uuid),
    Proxy {
        id: String,
        protocol: crate::types::ProxyProtocol,
        address: String,
        port: u16,
        username: Option<String>,
    },
}

impl Binding {
    pub(crate) fn proxy(proxy: &ProxyProfile) -> Option<Self> {
        Some(Self::Proxy {
            id: proxy.id.clone(),
            protocol: proxy.protocol,
            address: crate::webdav_v2::identity::normalize_address(&proxy.host)?,
            port: proxy.port,
            username: proxy.username.clone(),
        })
    }
}

pub(crate) fn write(row: &mut Value, binding: Option<Binding>) {
    if let Some(binding) = binding {
        row[FIELD] = serde_json::json!(binding);
    } else if let Some(row) = row.as_object_mut() {
        row.remove(FIELD);
    }
}

#[derive(Default)]
pub(crate) struct Records {
    hosts: BTreeMap<String, Binding>,
    proxies: BTreeMap<String, Binding>,
}

impl Records {
    pub(crate) fn read(raw: &Value) -> Self {
        let collect = |collection: &str, key: &str| {
            raw[collection]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|row| {
                    let binding = serde_json::from_value(row.get(FIELD)?.clone()).ok()?;
                    Some((row[key].as_str()?.to_owned(), binding))
                })
                .collect()
        };
        Self {
            hosts: collect("hosts", "name"),
            proxies: collect("proxies", "id"),
        }
    }

    pub(crate) fn login(&self, alias: &str, binding: Uuid) -> bool {
        !binding.is_nil() && self.hosts.get(alias) == Some(&Binding::Login(binding))
    }

    pub(crate) fn proxy(&self, proxy: &ProxyProfile) -> bool {
        self.proxies
            .get(&proxy.id)
            .is_some_and(|stored| Some(stored) == Binding::proxy(proxy).as_ref())
    }

    pub(super) fn encode(
        &self,
        raw: &mut Value,
        config: &crate::types::AppConfig,
        identity: &Publication,
        edit: Option<Edit<'_>>,
    ) {
        for (row, host) in raw["hosts"]
            .as_array_mut()
            .into_iter()
            .flatten()
            .zip(&config.hosts)
        {
            let clear = host
                .password
                .is_none()
                .then(|| {
                    let name = host.name.as_str();
                    let binding = identity.password_binding(name)?;
                    let explicitly_cleared =
                        matches!(edit, Some(Edit::Login { to, .. }) if to == name);
                    (explicitly_cleared || self.login(identity.previous_alias(name), binding))
                        .then_some(Binding::Login(binding))
                })
                .flatten();
            write(row, clear);
        }
        for (row, proxy) in raw["proxies"]
            .as_array_mut()
            .into_iter()
            .flatten()
            .zip(&config.proxies)
        {
            let explicitly_cleared = matches!(edit, Some(Edit::Proxy(id)) if id == proxy.id);
            let clear = (proxy.password.is_none() && (explicitly_cleared || self.proxy(proxy)))
                .then(|| Binding::proxy(proxy))
                .flatten();
            write(row, clear);
        }
    }
}
