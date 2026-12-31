//! HM-02 binding feasibility prototype, loaded only by the integration tests.

use std::collections::BTreeMap;

use agent2ssh::{
    embedded_ssh::resolved_username,
    route_binding::route_from_config,
    types::{AppConfig, HostProfile, ProxyProtocol},
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

pub(crate) const MARK_FIELD: &str = "_host_context";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct DiskMark {
    connection_id: Uuid,
    epoch: Uuid,
}

impl DiskMark {
    fn new(connection_id: Uuid) -> Self {
        Self {
            connection_id,
            epoch: Uuid::new_v4(),
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum BindingError {
    Unbound,
    Suspended,
    Conflict,
}

fn decode_mark(value: &Value) -> Option<DiskMark> {
    let mark: DiskMark = serde_json::from_value(value.clone()).ok()?;
    (!mark.connection_id.is_nil() && !mark.epoch.is_nil()).then_some(mark)
}

fn disk_mark(disk: &Value, alias: &str) -> Result<DiskMark, BindingError> {
    let hosts = disk
        .get("hosts")
        .and_then(Value::as_array)
        .ok_or(BindingError::Unbound)?;
    let mut matches = hosts.iter().filter(|host| host["name"] == alias);
    let host = matches.next().ok_or(BindingError::Unbound)?;
    if matches.next().is_some() {
        return Err(BindingError::Suspended);
    }
    let field = host.get(MARK_FIELD).ok_or(BindingError::Unbound)?;
    let mark = decode_mark(field).ok_or(BindingError::Suspended)?;
    let duplicate = hosts
        .iter()
        .filter_map(|host| host[MARK_FIELD]["connection_id"].as_str())
        .filter(|id| Uuid::parse_str(id).ok() == Some(mark.connection_id))
        .count()
        != 1;
    if duplicate {
        return Err(BindingError::Suspended);
    }
    Ok(mark)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Destination {
    address: String,
    user: String,
    port: u16,
}

impl From<&HostProfile> for Destination {
    fn from(host: &HostProfile) -> Self {
        Self {
            address: host.host.clone(),
            user: resolved_username(host),
            port: host.port.unwrap_or(22),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Proxy {
    id: String,
    protocol: ProxyProtocol,
    address: String,
    port: u16,
    user: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Hop {
    jump_id: Option<Uuid>,
    destination: Destination,
    proxy: Option<Proxy>,
    trust_epoch: Option<Uuid>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Route {
    destination: Destination,
    hops: Option<Vec<Hop>>,
}

fn unique_host<'a>(config: &'a AppConfig, alias: &str) -> Result<&'a HostProfile, BindingError> {
    let mut matches = config.hosts.iter().filter(|host| host.name == alias);
    let host = matches.next().ok_or(BindingError::Unbound)?;
    if matches.next().is_some() {
        return Err(BindingError::Suspended);
    }
    Ok(host)
}

impl Route {
    /// Start from the real route walker, then compare only target, ordered route
    /// and trust facts. Callers supply verified jump IDs and observed trust epochs.
    /// A missing trust record is `Ok(None)`, while a failed lookup leaves the route unresolved.
    pub(crate) fn capture(
        config: &AppConfig,
        alias: &str,
        jump_id: impl Fn(&str) -> Option<Uuid>,
        trust_epoch: impl Fn(&HostProfile) -> Result<Option<Uuid>, BindingError>,
    ) -> Result<Self, BindingError> {
        let destination = Destination::from(unique_host(config, alias)?);
        let hops = route_from_config(config, alias).ok().and_then(|route| {
            route
                .profiles
                .iter()
                .enumerate()
                .map(|(index, step)| {
                    let host = unique_host(config, &step.name).ok()?;
                    let jump_id = if index == 0 {
                        None
                    } else {
                        Some(jump_id(&step.name)?)
                    };
                    let proxy = match step.proxy_id.as_deref().map(str::trim) {
                        None | Some("") => None,
                        Some(id) => {
                            let proxy = route.proxies.iter().find(|proxy| proxy.id == id)?;
                            if config.proxies.iter().filter(|entry| entry.id == id).count() != 1 {
                                return None;
                            }
                            Some(Proxy {
                                id: proxy.id.clone(),
                                protocol: proxy.protocol,
                                address: proxy.host.clone(),
                                port: proxy.port,
                                user: proxy.username.clone(),
                            })
                        }
                    };
                    Some(Hop {
                        jump_id,
                        destination: Destination::from(host),
                        proxy,
                        trust_epoch: trust_epoch(host).ok()?,
                    })
                })
                .collect()
        });
        Ok(Self { destination, hops })
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct Record {
    alias: String,
    mark: DiskMark,
    route: Route,
    suspended: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ResolvedBinding {
    pub namespace: Uuid,
    pub connection_id: Uuid,
    pub binding: Uuid,
}

/// The local identity directory is independent of portable config snapshots.
/// A published host mark has to match a current record in this directory.
#[derive(Debug, Serialize, Deserialize)]
pub(crate) struct Directory {
    namespace: Uuid,
    records: BTreeMap<Uuid, Record>,
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum SaveIntent {
    Create,
    Edit,
    Replace,
    ConfirmRoute,
}

impl Directory {
    pub(crate) fn new() -> Self {
        Self {
            namespace: Uuid::new_v4(),
            records: BTreeMap::new(),
        }
    }

    fn record(&self, disk: &Value, alias: &str) -> Result<&Record, BindingError> {
        let mark = disk_mark(disk, alias)?;
        self.records
            .get(&mark.connection_id)
            .filter(|record| record.alias == alias && record.mark == mark)
            .ok_or(BindingError::Suspended)
    }

    /// `previous` is the real pre-save disk snapshot and alias from an explicit
    /// edit entry point. A plain save must never infer continuity by alias alone.
    pub(crate) fn save(
        &mut self,
        previous: Option<(&Value, &str)>,
        alias: &str,
        route: Route,
        intent: SaveIntent,
    ) -> Result<DiskMark, BindingError> {
        let old_alias = previous.map(|(_, name)| name);
        let alias_in_disk = previous.is_some_and(|(disk, _)| {
            disk["hosts"]
                .as_array()
                .is_some_and(|hosts| hosts.iter().any(|host| host["name"] == alias))
        });
        let alias_in_directory = self.records.values().any(|record| record.alias == alias);
        if !matches!(intent, SaveIntent::Replace)
            && (matches!(intent, SaveIntent::Create) || old_alias != Some(alias))
            && (alias_in_disk || alias_in_directory)
        {
            return Err(BindingError::Conflict);
        }
        let existing = match intent {
            SaveIntent::Create | SaveIntent::Replace => None,
            SaveIntent::Edit | SaveIntent::ConfirmRoute => {
                previous.and_then(|(disk, name)| self.record(disk, name).ok())
            }
        };
        let same_destination = existing.filter(|old| old.route.destination == route.destination);
        let confirm = matches!(intent, SaveIntent::ConfirmRoute);
        if confirm && (same_destination.is_none() || route.hops.is_none()) {
            return Err(BindingError::Suspended);
        }
        let suspended = route.hops.is_none()
            || (!confirm
                && same_destination.is_some_and(|old| old.suspended || old.route != route));
        let mark = match same_destination {
            Some(old) if old.route == route && old.suspended == suspended => old.mark,
            Some(old) => DiskMark::new(old.mark.connection_id),
            None => DiskMark::new(Uuid::new_v4()),
        };
        if let Some(old_alias) = old_alias.filter(|_| matches!(intent, SaveIntent::Edit)) {
            self.remove(old_alias);
        }
        self.remove(alias);
        self.records.insert(
            mark.connection_id,
            Record {
                alias: alias.into(),
                mark,
                route,
                suspended,
            },
        );
        Ok(mark)
    }

    /// Apply a dependent jump/proxy/trust change even if the target host row was untouched.
    pub(crate) fn reconcile_route(
        &mut self,
        disk: &Value,
        alias: &str,
        route: Route,
    ) -> Result<DiskMark, BindingError> {
        let previous = self.record(disk, alias)?;
        if previous.route.destination != route.destination {
            return Err(BindingError::Suspended);
        }
        self.save(Some((disk, alias)), alias, route, SaveIntent::Edit)
    }

    pub(crate) fn remove(&mut self, alias: &str) {
        self.records.retain(|_, record| record.alias != alias);
    }

    /// Before adopting an external replacement, revoke current records. The
    /// separate content store still retains entries by their old connection IDs.
    pub(crate) fn invalidate_for_restore(&mut self) {
        self.records.clear();
    }

    pub(crate) fn resolve(
        &self,
        disk: &Value,
        alias: &str,
        route: &Route,
        expected_binding: Option<Uuid>,
    ) -> Result<ResolvedBinding, BindingError> {
        let live = self.record(disk, alias).and_then(|record| {
            if record.suspended || record.route != *route {
                return Err(BindingError::Suspended);
            }
            Ok(record.mark)
        });
        let mark = match expected_binding {
            Some(expected) => live
                .ok()
                .filter(|mark| mark.epoch == expected)
                .ok_or(BindingError::Conflict)?,
            None => live?,
        };
        Ok(ResolvedBinding {
            namespace: self.namespace,
            connection_id: mark.connection_id,
            binding: mark.epoch,
        })
    }
}
