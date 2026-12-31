//! Only normalized facts from an accepted final connection belong here.
//! Login names, group names, credential presence, and business output do
//! not identify the effective UID or grant permission.
use super::{HostProfileSnapshot, LoginIdentity, PrivilegeState, SudoObservation};

pub(crate) fn fill_unknown(
    profile: &mut HostProfileSnapshot,
    uid: Option<u32>,
    sudo: SudoObservation,
) {
    if profile.identity == LoginIdentity::Unknown {
        profile.identity = match uid {
            Some(0) => LoginIdentity::Root,
            Some(_) => LoginIdentity::User,
            None => LoginIdentity::Unknown,
        };
    }
    if profile.sudo == PrivilegeState::Unknown {
        profile.sudo = match sudo {
            SudoObservation::Allowed => PrivilegeState::Available,
            SudoObservation::HostWideDenied => PrivilegeState::Unavailable,
            SudoObservation::AuthenticationRequired | SudoObservation::Inconclusive => {
                PrivilegeState::Unknown
            }
        };
    }
}
