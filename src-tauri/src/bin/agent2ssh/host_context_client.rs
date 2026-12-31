//! Transport for metadata that lives in the selected local daemon.
use agent2ssh::host_context::{routes::*, HostContextErrorCode as Code, *};
use agent2ssh::HostProfile;
use reqwest::{Method, StatusCode, Url};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::time::Duration;

const REQUEST_TIMEOUT: Duration = Duration::from_secs(5);

pub(crate) enum Operation {
    Info(HostInfoRequest),
    Patch(HostProfilePatchRequest),
    Search(MemorySearchRequest),
    Read(MemoryReadRequest),
    Write(HostMemoryWriteRequest),
    History(MemoryHistoryRequest),
    Receipt(ReceiptLookupRequest),
}

impl Operation {
    fn validate(&self) -> HostContextResult<()> {
        let require = |values: &[&str]| {
            if values.iter().any(|value| value.trim().is_empty()) {
                Err(Code::InvalidRequest.into())
            } else {
                Ok(())
            }
        };
        match self {
            Self::Info(request) => require(&[&request.host]),
            Self::Patch(request) => request.validate(),
            Self::Search(request) => request.validate(),
            Self::Read(request) => require(&[&request.host, &request.binding, &request.entry_id]),
            Self::Write(request) => request.validate(),
            Self::History(request) => request.validate(),
            Self::Receipt(request) => require(&[&request.host, &request.request_id]),
        }
    }

    pub async fn execute(&self, alias: Option<&str>) -> HostContextResult<Value> {
        self.validate()?;
        let uncertain_receipt = |error: HostContextError| {
            // With no authoritative answer, the lookup cannot establish a result.
            if matches!(self, Self::Receipt(_)) && error.code == Code::DataUnavailable {
                Code::ResultUnknown.into()
            } else {
                error
            }
        };
        let client = Client::local(alias).map_err(uncertain_receipt)?;
        let capabilities = client.capabilities().await.map_err(uncertain_receipt)?;
        match self {
            Self::Info(request) if capabilities.any() => {
                client.post::<HostInfoResponse>(HOST_INFO, request).await
            }
            Self::Patch(request) if capabilities.context => {
                client
                    .post::<HostProfilePatchResponse>(PROFILE_PATCH, request)
                    .await
            }
            Self::Search(request) if capabilities.memory => {
                client
                    .post::<MemorySearchResponse>(MEMORY_SEARCH, request)
                    .await
            }
            Self::Read(request) if capabilities.memory => {
                client.post::<MemoryEntry>(MEMORY_READ, request).await
            }
            Self::Write(request) if capabilities.memory => {
                client
                    .post::<MemoryWriteReceipt>(MEMORY_WRITE, request)
                    .await
            }
            Self::History(request) if capabilities.memory => {
                client
                    .post::<MemoryHistoryResponse>(MEMORY_HISTORY, request)
                    .await
            }
            Self::Receipt(request) if capabilities.supports(request.operation) => {
                client.post::<WriteReceipt>(RECEIPT_LOOKUP, request).await
            }
            _ => Err(Code::Unsupported.into()),
        }
    }
}

#[derive(Clone, Copy)]
struct Capabilities {
    context: bool,
    memory: bool,
}

impl Capabilities {
    fn any(self) -> bool {
        self.context || self.memory
    }

    fn supports(self, operation: WriteOperation) -> bool {
        match operation {
            WriteOperation::ProfilePatch => self.context,
            WriteOperation::MemoryWrite => self.memory,
        }
    }
}

struct Client {
    http: reqwest::Client,
    base: Url,
    token: String,
}

impl Client {
    fn local(alias: Option<&str>) -> HostContextResult<Self> {
        use agent2ssh::remote::{get_daemon, is_loopback_addr, local_daemon_connect_addr};
        if alias.is_some_and(|alias| alias != "localhost")
            || !is_loopback_addr(&local_daemon_connect_addr())
        {
            return Err(Code::Unsupported.into());
        }
        let (url, token) = get_daemon("localhost").map_err(|_| Code::DataUnavailable)?;
        let base = Url::parse(&url).map_err(|_| Code::DataUnavailable)?;
        Ok(Self {
            base,
            token: token.ok_or(Code::DataUnavailable)?,
            http: reqwest::Client::builder()
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .retry(reqwest::retry::never())
                .timeout(REQUEST_TIMEOUT)
                .build()
                .map_err(|_| Code::DataUnavailable)?,
        })
    }

    fn request(&self, method: Method, path: &str) -> reqwest::RequestBuilder {
        let mut url = self.base.clone();
        url.set_path(path);
        let mut request = self.http.request(method, url).bearer_auth(&self.token);
        if let Some(trace_id) = agent2ssh::current_trace_id() {
            request = request.header("x-agent2ssh-trace-id", trace_id);
        }
        request
    }

    async fn capabilities(&self) -> HostContextResult<Capabilities> {
        let health = self
            .request(Method::GET, "/health")
            .send()
            .await
            .and_then(reqwest::Response::error_for_status)
            .map_err(|_| Code::DataUnavailable)?
            .json::<Value>()
            .await
            .map_err(|_| Code::DataUnavailable)?;
        let has = |name| {
            health["capabilities"]
                .as_array()
                .is_some_and(|caps| caps.iter().any(|cap| cap.as_str() == Some(name)))
        };
        Ok(Capabilities {
            context: has(CONTEXT_CAPABILITY),
            memory: has(MEMORY_CAPABILITY),
        })
    }

    async fn post<T: DeserializeOwned + Serialize>(
        &self,
        route: Route,
        body: &impl Serialize,
    ) -> HostContextResult<Value> {
        let response = self.post_response::<T>(route, body).await?;
        serde_json::to_value(response).map_err(|_| Code::DataUnavailable.into())
    }

    async fn post_response<T: DeserializeOwned>(
        &self,
        route: Route,
        body: &impl Serialize,
    ) -> HostContextResult<T> {
        // POST is used for reads too. Only these routes have a result that may
        // be unknown after a partial exchange. A connect error precedes a send.
        let uncertain = match route {
            PROFILE_PATCH | MEMORY_WRITE | RECEIPT_LOOKUP => Code::ResultUnknown,
            _ => Code::DataUnavailable,
        };
        let response = self
            .request(Method::POST, route.path)
            .json(body)
            .send()
            .await
            .map_err(|error| {
                if error.is_connect() && route != RECEIPT_LOOKUP {
                    Code::DataUnavailable
                } else {
                    uncertain
                }
            })?;
        let status = response.status();
        if status.is_success() {
            return response.json().await.map_err(|_| uncertain.into());
        }
        if matches!(status, StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) {
            return Err(Code::Forbidden.into());
        }
        match response.json::<HostContextFailure>().await {
            Ok(failure) => Err(failure.error),
            Err(_) => Err(uncertain.into()),
        }
    }
}

/// Batch once after the caller's filters. The ordinary inventory remains
/// readable if no service capability can be discovered.
pub(crate) async fn list_summaries(
    alias: Option<&str>,
    hosts: &[HostProfile],
) -> HashMap<String, HostSummary> {
    if hosts.is_empty() {
        return HashMap::new();
    }
    let Ok(client) = Client::local(alias) else {
        return HashMap::new();
    };
    let Ok(caps) = client.capabilities().await else {
        return HashMap::new();
    };
    if !caps.any() {
        return HashMap::new();
    }
    let request = HostSummariesRequest {
        hosts: hosts.iter().map(|host| host.name.clone()).collect(),
    };
    match client
        .post_response::<HostSummariesResponse>(SUMMARIES, &request)
        .await
    {
        Ok(response) => response
            .hosts
            .into_iter()
            .map(|mut row| {
                if !caps.context {
                    row.profile = None;
                    row.profile_error = None;
                }
                if !caps.memory {
                    row.memory = None;
                    row.memory_error = None;
                }
                (row.host.clone(), row)
            })
            .collect(),
        Err(error) => request
            .hosts
            .into_iter()
            .map(|host| {
                let row = HostSummary {
                    host: host.clone(),
                    profile: None,
                    profile_error: caps.context.then(|| error.clone()),
                    memory: None,
                    memory_error: caps.memory.then(|| error.clone()),
                };
                (host, row)
            })
            .collect(),
    }
}

pub(crate) fn list_payload(
    hosts: &[HostProfile],
    summaries: &HashMap<String, HostSummary>,
) -> serde_json::Result<Value> {
    let rows = hosts
        .iter()
        .map(|host| {
            let mut value = serde_json::to_value(host)?;
            if let Some(summary) = summaries.get(&host.name) {
                if let (Value::Object(row), Value::Object(mut extension)) =
                    (&mut value, serde_json::to_value(summary)?)
                {
                    extension.remove("host");
                    row.extend(extension);
                }
            }
            Ok(value)
        })
        .collect::<serde_json::Result<Vec<_>>>()?;
    Ok(Value::Array(rows))
}
