//! HTTP requests on the saved WebDAV collection. Only opaque envelope bytes
//! (or disposable capability-probe markers) cross this boundary.

use std::time::Duration;

use reqwest::header::{CACHE_CONTROL, CONTENT_TYPE, ETAG, IF_MATCH, IF_NONE_MATCH};
use reqwest::{Client, Method, RequestBuilder, StatusCode, Url};
use zeroize::Zeroizing;

use super::contract::{ContractError, ExpectedTarget, StrongEtag, MAX_PACKAGE_BYTES};

pub(super) struct HttpTransport {
    client: Client,
    username: String,
    password: Option<Zeroizing<String>>,
}

pub(super) struct RemoteObject {
    pub bytes: Vec<u8>,
    pub strong_etag: Option<StrongEtag>,
}

pub(super) enum ConditionalGet {
    NotModified,
    NotFound,
    Found(RemoteObject),
}

pub(super) enum WriteCondition {
    Absent,
    Matches(StrongEtag),
    FreshBackup,
    UnlockedProbe,
    Locked(String),
}

impl HttpTransport {
    pub fn new(
        target: &ExpectedTarget,
        password: Option<&str>,
        timeout: Duration,
    ) -> Result<Self, ContractError> {
        let client = Client::builder()
            .timeout(timeout)
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .build()
            .map_err(|_| ContractError::Unreachable)?;
        Ok(Self {
            client,
            username: target.username.clone(),
            password: password.map(|value| Zeroizing::new(value.to_owned())),
        })
    }

    fn request(&self, method: Method, url: &Url) -> RequestBuilder {
        let request = self.client.request(method, url.clone());
        if self.username.is_empty() {
            request
        } else {
            request.basic_auth(&self.username, self.password.as_ref().map(|p| p.as_str()))
        }
    }

    pub async fn list_backups(
        &self,
        url: &Url,
    ) -> Result<Vec<super::contract::BackupId>, ContractError> {
        let response = self
            .request(
                Method::from_bytes(b"PROPFIND").expect("valid DAV method"),
                url,
            )
            .header("Depth", "1")
            .header(CONTENT_TYPE, "application/xml; charset=utf-8")
            .body(r#"<D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/></D:prop></D:propfind>"#)
            .send()
            .await
            .map_err(|_| ContractError::Unreachable)?;
        match response.status() {
            StatusCode::NOT_FOUND => Ok(vec![]),
            StatusCode::METHOD_NOT_ALLOWED | StatusCode::NOT_IMPLEMENTED => {
                Err(ContractError::Unsupported)
            }
            StatusCode::MULTI_STATUS => {
                super::history::listed_ids(url, &read_limited(response).await?)
            }
            status => Err(status_error(status)),
        }
    }

    pub async fn get(&self, url: &Url) -> Result<Option<RemoteObject>, ContractError> {
        match self.get_conditional(url, None).await? {
            ConditionalGet::Found(object) => Ok(Some(object)),
            ConditionalGet::NotFound => Ok(None),
            ConditionalGet::NotModified => Err(ContractError::Unreachable),
        }
    }

    pub(super) async fn get_conditional(
        &self,
        url: &Url,
        if_none_match: Option<&StrongEtag>,
    ) -> Result<ConditionalGet, ContractError> {
        let mut request = self
            .request(Method::GET, url)
            .header(CACHE_CONTROL, "no-cache, no-store");
        if let Some(tag) = if_none_match {
            request = request.header(IF_NONE_MATCH, tag.as_str());
        }
        let response = request
            .send()
            .await
            .map_err(|_| ContractError::Unreachable)?;
        match response.status() {
            StatusCode::NOT_MODIFIED => return Ok(ConditionalGet::NotModified),
            StatusCode::NOT_FOUND => return Ok(ConditionalGet::NotFound),
            StatusCode::OK => {}
            status => return Err(status_error(status)),
        }

        let mut tags = response.headers().get_all(ETAG).iter();
        let strong_etag = tags
            .next()
            .filter(|_| tags.next().is_none())
            .and_then(|tag| tag.to_str().ok())
            .and_then(|tag| StrongEtag::parse(tag).ok());
        let bytes = read_limited(response).await?;
        Ok(ConditionalGet::Found(RemoteObject { bytes, strong_etag }))
    }

    pub async fn put(
        &self,
        url: &Url,
        bytes: Vec<u8>,
        condition: WriteCondition,
    ) -> Result<StatusCode, ContractError> {
        if bytes.len() > MAX_PACKAGE_BYTES {
            return Err(ContractError::PackageTooLarge);
        }
        let request = self
            .request(Method::PUT, url)
            .header(CONTENT_TYPE, "application/octet-stream")
            .body(bytes);
        let request = match condition {
            WriteCondition::Absent => request.header(IF_NONE_MATCH, "*"),
            WriteCondition::Matches(tag) => request.header(IF_MATCH, tag.as_str()),
            WriteCondition::FreshBackup | WriteCondition::UnlockedProbe => request,
            WriteCondition::Locked(token) => request.header("If", format!("({token})")),
        };
        request
            .send()
            .await
            .map(|response| response.status())
            .map_err(|_| ContractError::OutcomeUnknown)
    }

    pub async fn lock(&self, url: &Url) -> Result<(String, bool), ContractError> {
        let response = self.request(Method::from_bytes(b"LOCK").unwrap(), url)
            .header("Depth", "0")
            .header("Timeout", "Second-120")
            .header(CONTENT_TYPE, "application/xml; charset=utf-8")
            .body(r#"<D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype><D:owner>Agent2SSH</D:owner></D:lockinfo>"#)
            .send().await.map_err(|_| ContractError::Unreachable)?;
        let created = match response.status() {
            StatusCode::CREATED => true,
            StatusCode::OK => false,
            StatusCode::LOCKED | StatusCode::PRECONDITION_FAILED => {
                return Err(ContractError::RemoteChanged)
            }
            _ => return Err(ContractError::ConditionalWriteUnsupported),
        };
        let token = response
            .headers()
            .get("lock-token")
            .and_then(|t| t.to_str().ok())
            .filter(|s| {
                s.starts_with('<')
                    && s.ends_with('>')
                    && s.len() > 2
                    && !s[1..s.len() - 1].contains(['<', '>', '(', ')', ' '])
            })
            .ok_or(ContractError::ConditionalWriteUnsupported)?;
        Ok((token.to_owned(), created))
    }

    pub async fn unlock(&self, url: &Url, token: &str) -> bool {
        self.request(Method::from_bytes(b"UNLOCK").unwrap(), url)
            .header("Lock-Token", token)
            .send()
            .await
            .is_ok_and(|r| r.status().is_success())
    }

    pub async fn remove_placeholder(&self, url: &Url, token: &str) {
        if matches!(self.get(url).await, Ok(Some(obj)) if obj.bytes.is_empty()) {
            let _ = self
                .request(Method::DELETE, url)
                .header("If", format!("({token})"))
                .send()
                .await;
        }
    }

    pub async fn mkcol(&self, url: &Url) -> Result<(), ContractError> {
        let method = Method::from_bytes(b"MKCOL").expect("valid WebDAV method");
        let status = self
            .request(method, url)
            .send()
            .await
            .map_err(|_| ContractError::Unreachable)?
            .status();
        match status {
            StatusCode::CREATED | StatusCode::METHOD_NOT_ALLOWED => Ok(()),
            status => Err(status_error(status)),
        }
    }

    pub async fn remove_probe(&self, url: &Url) {
        // A fresh probe path is private to this run. Its cleanup is best-effort
        // and cannot make an otherwise invalid capability check pass.
        let _ = self.request(Method::DELETE, url).send().await;
    }
}

pub(super) fn status_error(status: StatusCode) -> ContractError {
    match status {
        StatusCode::UNAUTHORIZED
        | StatusCode::FORBIDDEN
        | StatusCode::PROXY_AUTHENTICATION_REQUIRED => ContractError::AccessDenied,
        StatusCode::PAYLOAD_TOO_LARGE => ContractError::PackageTooLarge,
        _ => ContractError::Unreachable,
    }
}

async fn read_limited(mut response: reqwest::Response) -> Result<Vec<u8>, ContractError> {
    if response
        .content_length()
        .is_some_and(|size| size > MAX_PACKAGE_BYTES as u64)
    {
        return Err(ContractError::PackageTooLarge);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| ContractError::Unreachable)?
    {
        if chunk.len() > MAX_PACKAGE_BYTES - bytes.len() {
            return Err(ContractError::PackageTooLarge);
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}
