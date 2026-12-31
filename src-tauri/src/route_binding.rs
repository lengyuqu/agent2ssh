//! Public routing expectations for an exec request. Credentials never cross this boundary.
use crate::types::{AppConfig, HostProfile, ProxyProfile, ProxyProtocol};
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouteHost {
    pub name: String,
    pub host: String,
    pub user: Option<String>,
    pub port: Option<u16>,
    pub key_path: Option<String>,
    pub jump_host: Option<String>,
    pub proxy_id: Option<String>,
}
impl From<&HostProfile> for RouteHost {
    fn from(host: &HostProfile) -> Self {
        Self {
            name: host.name.clone(),
            host: host.host.clone(),
            user: host.user.clone(),
            port: host.port,
            key_path: host.key_path.clone(),
            jump_host: host.jump_host.clone(),
            proxy_id: host.proxy_id.clone(),
        }
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouteProxy {
    pub id: String,
    pub name: String,
    pub protocol: ProxyProtocol,
    pub host: String,
    pub port: u16,
    pub username: Option<String>,
}
impl From<&ProxyProfile> for RouteProxy {
    fn from(proxy: &ProxyProfile) -> Self {
        Self {
            id: proxy.id.clone(),
            name: proxy.name.clone(),
            protocol: proxy.protocol,
            host: proxy.host.clone(),
            port: proxy.port,
            username: proxy.username.clone(),
        }
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExpectedRoute {
    pub profiles: Vec<RouteHost>,
    pub proxies: Vec<RouteProxy>,
}

/// Construct the complete ordered route from one immutable configuration snapshot.
pub fn route_from_config(config: &AppConfig, name: &str) -> Result<ExpectedRoute> {
    route_from_lookup(
        name,
        |alias| config.hosts.iter().find(|host| host.name == alias),
        |id| config.proxies.iter().find(|proxy| proxy.id == id),
    )
}

/// One walker also serves callers that index all host and proxy IDs once.
pub(crate) fn route_from_lookup<'a>(
    name: &str,
    host_for: impl Fn(&str) -> Option<&'a HostProfile>,
    proxy_for: impl Fn(&str) -> Option<&'a ProxyProfile>,
) -> Result<ExpectedRoute> {
    let mut profiles = Vec::new();
    let mut proxies = Vec::new();
    let mut seen = HashSet::new();
    let mut next = Some(name);
    while let Some(alias) = next {
        if !seen.insert(alias.to_owned()) || seen.len() > 5 {
            bail!("cyclic or excessively deep jump host chain");
        }
        let host = host_for(alias).with_context(|| format!("unknown host profile: {alias}"))?;
        profiles.push(RouteHost::from(host));
        if let Some(id) = host
            .proxy_id
            .as_deref()
            .map(str::trim)
            .filter(|id| !id.is_empty())
        {
            let proxy = proxy_for(id).with_context(|| format!("unknown proxy profile: {id}"))?;
            proxies.push(RouteProxy::from(proxy));
        }
        next = host
            .jump_host
            .as_deref()
            .map(str::trim)
            .filter(|name| !name.is_empty());
    }
    Ok(ExpectedRoute { profiles, proxies })
}

/// Every target must have exactly one expectation, and every link must match.
pub fn validate_routes(
    config: &AppConfig,
    targets: &[String],
    expected: &[ExpectedRoute],
) -> Result<()> {
    if expected.len() != targets.len() {
        bail!("route expectations do not match the requested targets");
    }
    let mut seen = HashSet::new();
    for route in expected {
        let name = &route
            .profiles
            .first()
            .context("empty route expectation")?
            .name;
        if !seen.insert(name) || !targets.iter().any(|target| target == name) {
            bail!("route expectations do not match the requested targets");
        }
        if route_from_config(config, name)? != *route {
            bail!("target route changed: {name}");
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checks_whole_chain_and_requires_exact_target_set() {
        let host = HostProfile {
            name: "web".into(),
            host: "one".into(),
            jump_host: Some("jump".into()),
            proxy_id: Some("p".into()),
            ..Default::default()
        };
        let jump = HostProfile {
            name: "jump".into(),
            host: "bastion".into(),
            ..Default::default()
        };
        let proxy = ProxyProfile {
            id: "p".into(),
            name: "proxy".into(),
            protocol: ProxyProtocol::Socks5,
            host: "proxy-host".into(),
            port: 1080,
            username: None,
            password: None,
        };
        let mut config = AppConfig {
            hosts: vec![host, jump],
            proxies: vec![proxy],
            ..Default::default()
        };
        let route = route_from_config(&config, "web").unwrap();
        assert!(validate_routes(&config, &["web".into()], std::slice::from_ref(&route)).is_ok());
        assert!(validate_routes(
            &config,
            &["web".into(), "jump".into()],
            std::slice::from_ref(&route)
        )
        .is_err());
        config.hosts[1].host = "changed".into();
        assert!(validate_routes(&config, &["web".into()], std::slice::from_ref(&route)).is_err());
        config.hosts[1].host = "bastion".into();
        config.proxies[0].port = 1081;
        assert!(validate_routes(&config, &["web".into()], std::slice::from_ref(&route)).is_err());
    }
}
