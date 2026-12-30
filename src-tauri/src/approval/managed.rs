//! In-process authority for v1 desktop reviews. A view is identification,
//! while the issuer belongs exclusively to the authenticated desktop adapter.

use std::sync::Arc;

use crate::privilege_contract::{ApprovalRewriteV1, DesktopApprovalViewV1};

pub enum DesktopReviewDecision {
    Approve,
    Reject,
    ApproveRewrite(ApprovalRewriteV1),
}

struct DesktopReviewChannel {
    daemon_instance_id: String,
}

pub struct DesktopReviewIssuer(Arc<DesktopReviewChannel>);

pub struct DesktopReviewVerifier(Arc<DesktopReviewChannel>);

pub struct VerifiedDesktopReview {
    channel: Arc<DesktopReviewChannel>,
    review: DesktopApprovalViewV1,
    decision: DesktopReviewDecision,
}

/// Initialize once per daemon. Keep the issuer out of generic approval,
/// notification, file persistence, and MCP routes.
pub fn desktop_review_channel(
    daemon_instance_id: String,
) -> (DesktopReviewIssuer, DesktopReviewVerifier) {
    let channel = Arc::new(DesktopReviewChannel { daemon_instance_id });
    (
        DesktopReviewIssuer(Arc::clone(&channel)),
        DesktopReviewVerifier(channel),
    )
}

impl DesktopReviewIssuer {
    /// Call only after an authenticated desktop has presented this review and
    /// returned an explicit user's decision for the bound IDs. This proof is
    /// an in-process value with no wire representation.
    pub fn record_user_decision(
        &self,
        review: DesktopApprovalViewV1,
        decision: DesktopReviewDecision,
    ) -> VerifiedDesktopReview {
        VerifiedDesktopReview {
            channel: Arc::clone(&self.0),
            review,
            decision,
        }
    }
}

impl DesktopReviewVerifier {
    pub(crate) fn daemon_instance_id(&self) -> &str {
        &self.0.daemon_instance_id
    }

    pub(crate) fn verify(
        &self,
        review: &DesktopApprovalViewV1,
        response: VerifiedDesktopReview,
    ) -> Option<DesktopReviewDecision> {
        (Arc::ptr_eq(&self.0, &response.channel)
            && review.daemon_instance_id == self.0.daemon_instance_id
            && *review == response.review)
            .then_some(response.decision)
    }
}
