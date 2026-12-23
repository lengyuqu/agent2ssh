//! Bounded alias suggestions over caller-visible local or remote hosts.
//! Remote lookup uses the bearer token and the caller-supplied visibility filter.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostSuggestions {
    pub requested: String,
    pub candidates: Vec<String>,
    pub visible_total: usize,
}

impl HostSuggestions {
    pub fn hint(&self) -> String {
        if self.visible_total == 0 {
            return "No SSH hosts are configured or visible. Call ssh_list_hosts; to run on this machine use local_exec with host 'local'.".into();
        }
        self.hint_with_lookup("ssh_list_hosts")
    }

    pub fn hint_with_lookup(&self, lookup: &str) -> String {
        if self.visible_total == 0 {
            return format!("No SSH hosts are configured or visible. Use {lookup}.");
        }
        if self.candidates.is_empty() {
            return format!(
                "No close alias found among {} visible hosts. Use {lookup}.",
                self.visible_total
            );
        }
        format!(
            "Similar aliases among {} visible hosts: {}. Select the intended host or use {lookup}.",
            self.visible_total,
            self.candidates.join(", ")
        )
    }
}

/// A tag-scope preflight can discover that a remote bearer has no such host
/// before sending any command. Carry only the scope-filtered suggestions.
#[derive(Debug, thiserror::Error)]
#[error("unknown host profile: {name}")]
pub struct RemoteUnknownHost {
    pub name: String,
    pub suggestions: HostSuggestions,
}

/// Host resolution errors retain their existing human-readable wording while
/// carrying the alias across in-process CLI/MCP boundaries.
#[derive(Debug, thiserror::Error)]
#[error("unknown host profile: {name}")]
pub struct UnknownHost {
    pub name: String,
}

/// An explicit transport/outcome code takes precedence over the prose of
/// an error. Older daemons sometimes supplied only an error sentence.
pub fn is_host_not_found(code: Option<&str>, message: &str) -> bool {
    code == Some("host_not_found")
        || (matches!(code, None | Some("ssh_dispatch_failed"))
            && crate::error_codes::code_for_message(message) == "host_not_found")
}
pub fn alias_from_error(message: &str) -> Option<&str> {
    let name = message.rsplit_once("unknown host profile: ")?.1;
    let name = name.split(" (risk_level=").next()?.lines().next()?.trim();
    (!name.is_empty()).then_some(name)
}

/// Optimal string alignment distance, including adjacent transpositions.
fn distance(a: &[char], b: &[char]) -> usize {
    let mut before_previous = vec![0; b.len() + 1];
    let mut previous: Vec<_> = (0..=b.len()).collect();
    let mut current = vec![0; b.len() + 1];
    for (i, left) in a.iter().enumerate() {
        current[0] = i + 1;
        for (j, right) in b.iter().enumerate() {
            current[j + 1] = (previous[j + 1] + 1)
                .min(current[j] + 1)
                .min(previous[j] + usize::from(left != right));
            if i > 0 && j > 0 && a[i] == b[j - 1] && a[i - 1] == b[j] {
                current[j + 1] = current[j + 1].min(before_previous[j - 1] + 1);
            }
        }
        std::mem::swap(&mut before_previous, &mut previous);
        std::mem::swap(&mut previous, &mut current);
    }
    previous[b.len()]
}

pub fn suggest_host_names(
    requested: &str,
    names: impl IntoIterator<Item = String>,
) -> HostSuggestions {
    let mut names: Vec<_> = names.into_iter().collect();
    names.sort();
    names.dedup();
    let visible_total = names.len();
    let query = requested.trim().to_lowercase();
    let query_chars: Vec<_> = query.chars().take(129).collect();
    if query_chars.is_empty() || query_chars.len() > 128 {
        return HostSuggestions {
            requested: requested.into(),
            candidates: vec![],
            visible_total,
        };
    }
    let mut matches = Vec::new();
    for name in names {
        let folded = name.to_lowercase();
        let alias: Vec<_> = folded.chars().take(129).collect();
        if alias.len() > 128 {
            continue;
        }
        let difference = distance(&query_chars, &alias);
        let common_prefix = query_chars
            .iter()
            .zip(&alias)
            .take_while(|(a, b)| a == b)
            .count();
        let length = query_chars.len().max(alias.len());
        // Reject unrelated short words, and avoid suggesting a long alias
        // merely because it happens to share its first character.
        let close = difference == 0
            || (difference <= 4 && difference * 3 <= length.max(3) && length >= 2)
            || (common_prefix >= 2
                && common_prefix * 2 >= query_chars.len().min(alias.len())
                && difference <= length / 2);
        if close {
            matches.push((difference, std::cmp::Reverse(common_prefix), folded, name));
        }
    }
    matches.sort();
    HostSuggestions {
        requested: requested.into(),
        visible_total,
        candidates: matches
            .into_iter()
            .take(5)
            .map(|(_, _, _, name)| name)
            .collect(),
    }
}

pub fn local_suggestions(requested: &str) -> HostSuggestions {
    suggest_host_names(
        requested,
        crate::core::list_hosts_core()
            .unwrap_or_default()
            .into_iter()
            .map(|host| host.name),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn typo_unicode_empty_and_large_registry_are_bounded_and_deterministic() {
        assert!(suggest_host_names("none", Vec::new()).candidates.is_empty());
        assert_eq!(
            suggest_host_names("腾讯云-韩囯", ["腾讯云-韩国".into(), "无关主机".into()]).candidates,
            ["腾讯云-韩国"]
        );
        assert!(
            suggest_host_names("zzzz", ["production-web".into(), "北京".into()])
                .candidates
                .is_empty()
        );
        let mut names: Vec<_> = (0..1000).map(|i| format!("prod-web-{i:03}")).collect();
        names.push("prod-web".into());
        let forward = suggest_host_names("prod-wbe", names.clone());
        names.reverse();
        assert_eq!(forward, suggest_host_names("prod-wbe", names));
        assert_eq!(forward.visible_total, 1001);
        assert!(forward.candidates.len() <= 5);
        assert_eq!(
            forward.candidates.first().map(String::as_str),
            Some("prod-web")
        );
    }
}

/// Resolve suggestions against the remote bearer-visible host list and any
/// additional client/proxy scope. Never substitute the local registry on
/// lookup failure; callers display only the lookup entry in that case.
pub async fn remote_suggestions(
    client: &reqwest::Client,
    url: &str,
    token: &str,
    requested: &str,
    visible: impl Fn(&crate::types::HostProfile) -> bool,
) -> Option<HostSuggestions> {
    let hosts = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        let response = client
            .get(format!("{}/hosts", url.trim_end_matches('/')))
            .bearer_auth(token)
            .send()
            .await
            .ok()?;
        if !response.status().is_success() {
            return None;
        }
        response.json::<Vec<crate::types::HostProfile>>().await.ok()
    })
    .await
    .ok()
    .flatten()?;
    Some(suggest_host_names(
        requested,
        hosts.into_iter().filter(visible).map(|host| host.name),
    ))
}
