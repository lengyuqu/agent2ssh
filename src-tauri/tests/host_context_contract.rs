use agent2ssh::host_context::{routes, *};
use agent2ssh::privilege_contract::PrivilegeMethodV1;
use agent2ssh::HostProfile;
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::{json, Value};

fn fixture() -> Value {
    serde_json::from_str(include_str!("fixtures/host-context-v1.json")).unwrap()
}

fn decode<T: DeserializeOwned>(value: &Value) -> T {
    serde_json::from_value(value.clone()).unwrap_or_else(|error| panic!("{error}: {value}"))
}

fn round_trip<T: DeserializeOwned + Serialize>(value: &Value) -> T {
    let decoded: T = decode(value);
    assert_eq!(serde_json::to_value(&decoded).unwrap(), *value);
    decoded
}

fn exchange<Request, Response>(sample: &Value)
where
    Request: DeserializeOwned + Serialize,
    Response: DeserializeOwned + Serialize,
{
    round_trip::<Request>(&sample["request"]);
    round_trip::<Response>(&sample["response"]);
}

#[test]
fn route_and_tool_tables_match_the_shared_fixture() {
    let fixture = fixture();
    assert_eq!(fixture["version"], VERSION);
    assert_eq!(
        fixture["capabilities"],
        json!([routes::CONTEXT_CAPABILITY, routes::MEMORY_CAPABILITY])
    );
    assert_eq!(
        fixture["limits"],
        json!({
            "default_page_limit": DEFAULT_PAGE_LIMIT,
            "max_page_limit": MAX_PAGE_LIMIT,
            "max_summary_chars": MAX_SUMMARY_CHARS,
            "max_body_bytes": MAX_BODY_BYTES,
        })
    );

    let actual_routes: Vec<_> = routes::ROUTES
        .iter()
        .map(|route| {
            let capability = match route.capability {
                routes::RouteCapability::Either => "either",
                routes::RouteCapability::Context => "context",
                routes::RouteCapability::Memory => "memory",
                routes::RouteCapability::ByWriteOperation => "by_write_operation",
            };
            assert!(fixture["success"].get(route.operation).is_some());
            json!({
                "operation": route.operation,
                "method": route.method,
                "path": route.path,
                "capability": capability,
            })
        })
        .collect();
    assert_eq!(fixture["routes"], json!(actual_routes));

    let actual_tools: Vec<_> = routes::TOOLS
        .iter()
        .map(|tool| json!({"mcp": tool.mcp, "cli": tool.cli, "route": tool.route.operation}))
        .collect();
    assert_eq!(fixture["tools"], json!(actual_tools));
    assert_eq!(fixture["mcp_group"], routes::MCP_TOOL_GROUP);
    assert_eq!(routes::HOST_LIST.mcp, "ssh_list_hosts");
    assert_eq!(routes::HOST_LIST.route, routes::SUMMARIES);
}

#[test]
fn every_wire_exchange_round_trips_without_extra_fields() {
    let fixture = fixture();
    let success = &fixture["success"];
    exchange::<HostSummariesRequest, HostSummariesResponse>(&success["summaries"]);
    exchange::<HostInfoRequest, HostInfoResponse>(&success["host_info"]);
    exchange::<HostProfilePatchRequest, HostProfilePatchResponse>(&success["profile_patch"]);
    exchange::<MemorySearchRequest, MemorySearchResponse>(&success["memory_search"]);
    exchange::<MemoryReadRequest, MemoryEntry>(&success["memory_read"]);
    exchange::<HostMemoryWriteRequest, MemoryWriteReceipt>(&success["memory_write"]);
    exchange::<MemoryHistoryRequest, MemoryHistoryResponse>(&success["memory_history"]);
    exchange::<ReceiptLookupRequest, WriteReceipt>(&success["receipt_lookup"]);

    let other = &fixture["other_writes"];
    let reset = round_trip::<HostProfilePatchRequest>(&other["profile_reset"]);
    assert_eq!(reset.patch.sudo, Some(PrivilegeState::Unknown));
    assert_eq!(reset.patch.su, None);
    reset.validate().unwrap();
    for action in ["create", "archive", "restore"] {
        round_trip::<HostMemoryWriteRequest>(&other[action])
            .validate()
            .unwrap();
    }
    exchange::<ReceiptLookupRequest, WriteReceipt>(&other["memory_receipt_lookup"]);

    for failure in fixture["failures"].as_array().unwrap() {
        let decoded = round_trip::<HostContextFailure>(&failure["response"]);
        assert_eq!(failure["http_status"], decoded.error.code.http_status());
        assert_eq!(
            failure["response"]["error"]["code"],
            decoded.error.code.as_str()
        );
    }
}

#[test]
fn unknown_empty_unavailable_and_unsupported_remain_distinct() {
    let fixture = fixture();
    let summaries: HostSummariesResponse = decode(&fixture["success"]["summaries"]["response"]);
    let lab_a = &summaries.hosts[0];
    let lab_b = &summaries.hosts[1];
    assert_eq!(lab_a.profile.unwrap().sudo, PrivilegeState::Available);
    assert_eq!(lab_a.memory.unwrap().count, 2);
    assert_eq!(lab_b.profile.unwrap().sudo, PrivilegeState::Unknown);
    assert_eq!(lab_b.memory.unwrap().count, 0);

    let reads = &fixture["component_reads"];
    let context_only = round_trip::<HostInfoResponse>(&reads["context_only"]);
    assert_eq!(context_only.memory, None);
    assert_eq!(context_only.memory_error, None);
    let memory_only = round_trip::<HostInfoResponse>(&reads["memory_only"]);
    assert_eq!(memory_only.profile, None);
    assert_eq!(memory_only.memory.unwrap().count, 0);
    let read_failed = round_trip::<HostInfoResponse>(&reads["memory_read_failed"]);
    assert_eq!(read_failed.memory, None);
    assert_eq!(
        read_failed.memory_error.unwrap().code,
        HostContextErrorCode::DataUnavailable
    );

    assert!(fixture["legacy"]["capabilities"]
        .as_array()
        .unwrap()
        .is_empty());
    let legacy: Vec<HostProfile> = decode(&fixture["legacy"]["hosts"]);
    let enriched: Vec<HostProfile> = decode(&fixture["enriched_host_list"]);
    assert_eq!(
        legacy, enriched,
        "an old host reader ignores the extensions"
    );
    assert_eq!(legacy[0].host, legacy[1].host);
    assert_ne!(legacy[0].user, legacy[1].user);
}

#[test]
fn strict_writes_reject_non_contract_fields_and_values() {
    let fixture = fixture();
    for sample in fixture["invalid_requests"].as_array().unwrap() {
        let value = sample["request"].clone();
        let rejected = match sample["operation"].as_str().unwrap() {
            "profile_patch" => serde_json::from_value::<HostProfilePatchRequest>(value).is_err(),
            "memory_write" => serde_json::from_value::<HostMemoryWriteRequest>(value).is_err(),
            operation => panic!("unexpected operation: {operation}"),
        };
        assert!(rejected, "accepted invalid sample {}", sample["case"]);
    }

    let patch = &fixture["success"]["profile_patch"]["request"];
    for field in [
        "source",
        "timestamp",
        "updated_at",
        "observed_by",
        "verified_by",
        "evidence",
        "author",
        "confidence",
        "history",
        "credential_ref",
        "password",
        "su_password",
        "key_path",
        "user",
        "port",
        "ai_allowed",
        "approval_mode",
    ] {
        for nested in [false, true] {
            let mut illegal = patch.clone();
            let object = if nested {
                &mut illegal["patch"]
            } else {
                &mut illegal
            };
            object[field] = json!("SYNTHETIC-MARKER");
            assert!(
                serde_json::from_value::<HostProfilePatchRequest>(illegal).is_err(),
                "accepted {field} at nested={nested}"
            );
        }
    }

    assert!(
        serde_json::from_str::<PrivilegePatch>(r#"{"su":"unknown","su":"available"}"#).is_err()
    );
    for action in ["create", "archive", "restore"] {
        let mut request = fixture["other_writes"][action].clone();
        request["source"] = json!("synthetic");
        assert!(serde_json::from_value::<HostMemoryWriteRequest>(request).is_err());
    }
}

#[test]
fn receipts_cannot_hold_permission_values_or_memory_bodies() {
    let fixture = fixture();
    let mut profile_receipt = fixture["success"]["receipt_lookup"]["response"].clone();
    let mut memory_receipt = fixture["success"]["memory_write"]["response"].clone();
    assert!(serde_json::from_value::<ProfilePatchReceipt>(memory_receipt.clone()).is_err());
    assert!(serde_json::from_value::<MemoryWriteReceipt>(profile_receipt.clone()).is_err());
    profile_receipt["sudo"] = json!("unknown");
    memory_receipt["body"] = json!("synthetic content");
    assert!(serde_json::from_value::<WriteReceipt>(profile_receipt).is_err());
    assert!(serde_json::from_value::<WriteReceipt>(memory_receipt).is_err());

    let mut current = fixture["success"]["host_info"]["response"]["profile"].clone();
    current["su"] = json!({"value":"unknown","evidence":"synthetic"});
    assert!(serde_json::from_value::<HostProfileSnapshot>(current).is_err());
}

#[test]
fn write_and_page_validation_checks_boundaries() {
    let fixture = fixture();
    let mut patch: HostProfilePatchRequest =
        decode(&fixture["success"]["profile_patch"]["request"]);
    patch.validate().unwrap();
    patch.patch = PrivilegePatch::default();
    assert_eq!(
        patch.validate().unwrap_err().code,
        HostContextErrorCode::InvalidRequest
    );

    let mut memory = fixture["other_writes"]["create"].clone();
    let exact_limit = "字".repeat(MAX_BODY_BYTES / 3) + &"a".repeat(MAX_BODY_BYTES % 3);
    memory["body"] = json!(exact_limit);
    decode::<HostMemoryWriteRequest>(&memory)
        .validate()
        .unwrap();
    memory["body"] = json!(exact_limit + "a");
    assert_eq!(
        decode::<HostMemoryWriteRequest>(&memory)
            .validate()
            .unwrap_err()
            .code,
        HostContextErrorCode::LimitExceeded
    );

    let mut search: MemorySearchRequest = decode(&json!({
        "host": "lab-a", "binding": "b1", "scope": "connection"
    }));
    assert_eq!(search.limit, DEFAULT_PAGE_LIMIT);
    assert!(search.query.is_empty());
    assert!(!search.include_archived);
    search.limit = MAX_PAGE_LIMIT;
    search.validate().unwrap();
    for limit in [0, MAX_PAGE_LIMIT + 1] {
        search.limit = limit;
        assert_eq!(
            search.validate().unwrap_err().code,
            HostContextErrorCode::InvalidRequest
        );
    }
    let history: MemoryHistoryRequest = decode(&json!({
        "host": "lab-a", "binding": "b1", "scope": "connection", "entry_id": "e7"
    }));
    assert_eq!(history.limit, DEFAULT_PAGE_LIMIT);
    history.validate().unwrap();
}

fn assert_unsupported<T: std::fmt::Debug>(result: HostContextResult<T>) {
    assert_eq!(result.unwrap_err().code, HostContextErrorCode::Unsupported);
}

#[test]
fn every_placeholder_port_is_callable_but_returns_unsupported() {
    let fixture = fixture();
    let success = &fixture["success"];
    let placeholder = UnsupportedHostContext;
    let client: &dyn HostContextClient = &placeholder;
    let binding: &dyn BindingResolver = &placeholder;
    let profile: &dyn ProfileStore = &placeholder;
    let events: &dyn HostContextEvents = &placeholder;
    let memory: &dyn MemoryStore = &placeholder;
    let management: &dyn MemoryManagement = &placeholder;
    let receipts: &dyn ReceiptStore = &placeholder;
    let subject = WriteSubject("fixture-subject".into());
    let connection = ConnectionBinding {
        connection_id: "fixture-connection".into(),
        binding: "b1".into(),
    };
    let target = ProfileWriteTarget {
        connection: connection.clone(),
        expected_revision: "r4".into(),
    };

    let patch: HostProfilePatchRequest = decode(&success["profile_patch"]["request"]);
    let search: MemorySearchRequest = decode(&success["memory_search"]["request"]);
    let read: MemoryReadRequest = decode(&success["memory_read"]["request"]);
    let write: HostMemoryWriteRequest = decode(&success["memory_write"]["request"]);
    let history: MemoryHistoryRequest = decode(&success["memory_history"]["request"]);
    let lookup: ReceiptLookupRequest = decode(&success["receipt_lookup"]["request"]);
    assert_unsupported(client.summaries(&decode(&success["summaries"]["request"])));
    assert_unsupported(client.host_info(&decode(&success["host_info"]["request"])));
    assert_unsupported(client.patch_profile(&patch));
    assert_unsupported(client.search_memory(&search));
    assert_unsupported(client.read_memory(&read));
    assert_unsupported(client.write_memory(&write));
    assert_unsupported(client.memory_history(&history));
    assert_unsupported(client.lookup_receipt(&lookup));

    assert_unsupported(binding.resolve_binding("lab-a"));
    assert_unsupported(binding.resolve_bound("lab-a", "b1"));
    assert_unsupported(profile.read_profile(&connection));
    assert_unsupported(profile.merge_profile(&target, ProfileChange::Manual(patch.patch)));
    assert_unsupported(profile.patch_profile(&subject, &connection, &patch));
    assert_unsupported(events.observe_first_connection(FirstConnectionObservation {
        target: target.clone(),
        effective_uid: Some(1000),
        sudo: SudoObservation::AuthenticationRequired,
    }));
    assert_unsupported(events.record_managed_result(ManagedPrivilegeResult {
        target,
        method: PrivilegeMethodV1::Sudo,
        outcome: ManagedPrivilegeOutcome::Inconclusive,
    }));
    assert_unsupported(memory.memory_summary(&connection));
    assert_unsupported(memory.search_memory(&connection, &search));
    assert_unsupported(memory.read_memory(&connection, &read));
    assert_unsupported(memory.write_memory(&subject, &connection, &write));
    assert_unsupported(memory.memory_history(&connection, &history));
    assert_unsupported(management.set_memory_pin(
        &subject,
        &connection,
        &MemoryPinChange {
            entry_id: "e7".into(),
            expected_revision: "v3".into(),
            request_id: "fixture-pin".into(),
            pinned: true,
        },
    ));
    assert_unsupported(receipts.lookup_receipt(&subject, &connection, &lookup));
}
