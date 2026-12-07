//! updateAccount: device name, username, phone number privacy. reconnect: the network is back.
//! submitRateLimitChallenge: a solved captcha after the server asked for proof before sending.

use std::rc::Rc;

use serde_json::{Value, json};

use super::common::*;
use crate::ctx::Ctx;
use crate::method;
use crate::rpc::{Method, RpcError, fail};

pub const METHODS: &[Method] = &[
    method!("updateAccount", update_account),
    method!("reconnect", reconnect),
    method!("submitRateLimitChallenge", submit_rate_limit_challenge),
];

/// `{challenge, captcha}` (as signal-cli): `challenge` is the token of the 428 answer, `captcha` what
/// signalcaptchas.org hands over (with or without its `signalcaptcha://` prefix).
async fn submit_rate_limit_challenge(ctx: Rc<Ctx>, p: Value) -> Result<Value, RpcError> {
    let a = ctx.account()?;
    let token = req_str(&p, "challenge")?;
    let captcha = req_str(&p, "captcha")?;
    let captcha = captcha.strip_prefix("signalcaptcha://").unwrap_or(&captcha);
    a.manager().push_service().submit_captcha_challenge(&token, captcha).await.map_err(fail)?;
    tracing::info!("rate limit challenge accepted");
    Ok(json!({}))
}

/// The Mac woke up or the network came back: a receive loop waiting out its backoff (up to a
/// minute) reconnects at once. A connection that is up is left alone.
async fn reconnect(ctx: Rc<Ctx>, _p: Value) -> Result<Value, RpcError> {
    ctx.wake.notify_one();
    Ok(json!({}))
}

async fn update_account(ctx: Rc<Ctx>, p: Value) -> Result<Value, RpcError> {
    let a = ctx.account()?;
    let mut result = json!({});
    if let Some(name) = str_param(&p, "deviceName").filter(|s| !s.is_empty()) {
        a.manager().update_device_name(&name).await.map_err(fail)?;
    }
    if bool_param(&p, "deleteUsername") {
        super::usernames::delete(a).await?;
    } else if let Some(u) = str_param(&p, "username").filter(|s| !s.is_empty()) {
        result = super::usernames::set(a, &u).await?;
    }
    if p.get("numberSharing").is_some() || p.get("discoverableByNumber").is_some() {
        let sharing = p.get("numberSharing").map(|_| bool_param(&p, "numberSharing"));
        let discoverable = p.get("discoverableByNumber").map(|_| bool_param(&p, "discoverableByNumber"));
        super::storage::set_number_privacy(a, sharing, discoverable).await?;
    }
    Ok(result)
}
