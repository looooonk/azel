//! The settings a session's turns run with, and sending a turn with its own.

use super::LiveSession;
use super::ThreadSettings;
use super::ULTRACODE_EFFORT;
use super::lock;
use crate::BridgeError;
use crate::host::merge_settings;
use crate::translate::PendingTurn;
use azel_claude_code::ClaudeCodeController;
use azel_claude_code::ClaudeCodeError;
use azel_claude_code::protocol::ClaudeRequest;
use azel_claude_code::protocol::PermissionMode;
use std::sync::Mutex;

/// Sends a reserved user turn to Claude Code with the settings it was sent
/// with. `controller` supplies the process, starting it if needed, and
/// `cancelled` is asked just before the input is written.
///
/// # Errors
///
/// Fails when the process cannot start, rejects a setting, or cannot be
/// written to, and with [`BridgeError::Cancelled`] when `cancelled` says so.
/// The turn's settings are taken back unless its input was sent.
pub(crate) async fn send_turn(
    desired: &Mutex<ThreadSettings>,
    applied: &Mutex<ThreadSettings>,
    pending: &PendingTurn,
    controller: impl Future<Output = Result<ClaudeCodeController, BridgeError>>,
    cancelled: impl Fn() -> bool,
) -> Result<(), BridgeError> {
    let previous = {
        let mut desired = lock(desired);
        let previous = desired.clone();
        *desired = merge_settings(previous.clone(), pending.settings.clone());
        previous
    };
    let sent = async {
        let controller = controller.await?;
        apply_settings(&controller, desired, applied).await?;
        if cancelled() {
            return Err(BridgeError::Cancelled);
        }
        LiveSession::send_input(&controller, &pending.input, Some(&pending.id)).await?;
        Ok(())
    }
    .await;
    if sent.is_err() {
        // Only what the turn changed: the mode may have moved on meanwhile.
        let mut desired = lock(desired);
        let turn = &pending.settings;
        if turn.model.is_some() {
            desired.model = previous.model;
        }
        if turn.effort.is_some() {
            desired.effort = previous.effort;
        }
        if turn.permission_mode.is_some() {
            desired.permission_mode = previous.permission_mode;
        }
        if turn.fast_mode.is_some() {
            desired.fast_mode = previous.fast_mode;
        }
    }
    sent
}

/// Applies settings that changed since they were last applied.
///
/// # Errors
///
/// Fails when Claude Code rejects a setting or cannot be reached.
pub(crate) async fn apply_settings(
    controller: &ClaudeCodeController,
    desired: &Mutex<ThreadSettings>,
    applied: &Mutex<ThreadSettings>,
) -> Result<(), ClaudeCodeError> {
    let desired = lock(desired).clone();
    let was = lock(applied).clone();
    if desired.model.is_some() && desired.model != was.model {
        controller
            .set_model(desired.model.clone().unwrap_or_default())
            .await?;
    }
    let mut flags = serde_json::Map::new();
    if let Some(effort) = &desired.effort
        && desired.effort != was.effort
    {
        // Ultracode is xhigh effort plus a session switch, as `/effort
        // ultracode` sets it; leaving it turns the switch back off.
        let was_ultracode = was.effort.as_deref() == Some(ULTRACODE_EFFORT);
        let level = if effort == ULTRACODE_EFFORT {
            "xhigh"
        } else {
            effort
        };
        flags.insert("effortLevel".to_string(), level.into());
        if effort == ULTRACODE_EFFORT || was_ultracode {
            flags.insert("ultracode".to_string(), (effort == ULTRACODE_EFFORT).into());
        }
    }
    if desired.fast_mode.is_some() && desired.fast_mode != was.fast_mode {
        flags.insert("fastMode".to_string(), desired.fast_mode.into());
    }
    if !flags.is_empty() {
        controller
            .request(ClaudeRequest::ApplyFlagSettings {
                settings: serde_json::Value::Object(flags),
            })
            .await?;
    }
    if let Some(mode) = &desired.permission_mode
        && was.permission_mode.as_ref() != Some(mode)
    {
        controller.set_permission_mode(mode.clone()).await?;
    }
    *lock(applied) = desired;
    Ok(())
}

/// Records the permission mode Claude Code reports as both applied and
/// desired. Claude Code changes modes on its own, such as entering plan mode
/// or leaving it once a plan is approved, so later turns keep its mode
/// instead of returning to the last one Azel sent.
pub(crate) fn keep_permission_mode(
    desired: &Mutex<ThreadSettings>,
    applied: &Mutex<ThreadSettings>,
    mode: PermissionMode,
) {
    lock(applied).permission_mode = Some(mode.clone());
    lock(desired).permission_mode = Some(mode);
}
