#![cfg(feature = "daemon")]

mod common;
use common::daemon::TestDaemon;
use serde_json::{json, Value};

#[test]
fn stop_is_opt_in_and_the_original_batch_receipt_keeps_skipped_items_distinct() {
    let server = TestDaemon::start("stop");
    let call = |body: &Value| {
        server
            .client()
            .post(server.url("/sftp/batch"))
            .bearer_auth(&server.token)
            .json(body)
            .send()
            .unwrap()
    };
    let mut request = json!({"batch_id":uuid::Uuid::new_v4(),"host":"unused","stop_on_error":true,
                           "items":[{"id":"first","operation":"unknown"},{"id":"next","operation":"unknown"}]});
    let stopped: Value = call(&request).error_for_status().unwrap().json().unwrap();
    assert_eq!(stopped["finished"], true);
    assert_eq!(stopped["total"], 2);
    assert_eq!(stopped["completed"], 1);
    assert_eq!(stopped["failed"], 1);
    assert_eq!(stopped["skipped"], 1);
    assert_eq!(stopped["results"][0]["id"], "first");
    assert_eq!(stopped["results"][0]["error"]["code"], "invalid_arguments");
    let status = server
        .client()
        .get(server.url(&format!(
            "/sftp/batch/{}",
            stopped["batch_id"].as_str().unwrap()
        )))
        .bearer_auth(&server.token)
        .send()
        .unwrap()
        .error_for_status()
        .unwrap()
        .json::<Value>()
        .unwrap();
    assert_eq!(status, stopped);
    request.as_object_mut().unwrap().remove("stop_on_error");
    assert_eq!(call(&request).status(), 409);
    request["batch_id"] = json!(uuid::Uuid::new_v4());
    let legacy: Value = call(&request).error_for_status().unwrap().json().unwrap();
    assert_eq!(legacy["completed"], 2);
    assert_eq!(legacy["failed"], 2);
    assert_eq!(legacy["skipped"], 0);
}
