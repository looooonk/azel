use super::*;
use pretty_assertions::assert_eq;

fn error(code: i64, message: &str) -> RpcError {
    RpcError {
        code,
        message: message.to_string(),
        data: None,
    }
}

#[test]
fn classifies_the_errors_agy_returns() {
    // Messages as agy 1.5.26 sends them, except the quota one, which follows
    // Google's RESOURCE_EXHAUSTED wording.
    let cases = [
        (
            error(-32000, "Authentication required"),
            RpcErrorKind::AuthRequired,
        ),
        (
            error(
                -32002,
                "Session not found: 00000000-0000-4000-8000-000000000000",
            ),
            RpcErrorKind::UnknownSession,
        ),
        (
            error(-32602, "Unknown model ID: gemini-nonexistent"),
            RpcErrorKind::InvalidParams,
        ),
        (
            error(
                -32603,
                "RESOURCE_EXHAUSTED: You have exhausted your capacity",
            ),
            RpcErrorKind::Quota,
        ),
        (error(-32603, "internal error"), RpcErrorKind::Other),
    ];
    for (error, kind) in cases {
        assert_eq!(error.kind(), kind, "{}", error.message);
    }
}

#[test]
fn tells_the_user_how_to_sign_in() {
    let message = AntigravityError::Rpc(error(-32000, "Authentication required")).to_string();
    assert_eq!(
        message,
        "Antigravity needs you to sign in (Authentication required). Run `agy` in a terminal, \
         sign in with Google, and try again."
    );
}

#[test]
fn closed_errors_include_what_agy_printed() {
    let closed = AntigravityError::Closed {
        stderr: Some("fatal: config unreadable\n".to_string()),
    };
    assert_eq!(
        closed.to_string(),
        "Antigravity stopped unexpectedly: fatal: config unreadable"
    );
    assert_eq!(
        AntigravityError::Closed { stderr: None }.to_string(),
        "Antigravity stopped unexpectedly"
    );
}
