//! Corvus: answering a rate-limit challenge. When the server answers a send with 428 (proof required),
//! the user solves a captcha and its token goes to PUT /v1/challenge with the challenge's token.

use reqwest::Method;
use serde::Serialize;

use crate::configuration::Endpoint;

use super::{response::SignalServiceResponse, HttpAuthOverride, PushService, ServiceError};

#[derive(Serialize)]
struct CaptchaChallenge<'a> {
    #[serde(rename = "type")]
    challenge_type: &'static str,
    token: &'a str,
    captcha: &'a str,
}

impl PushService {
    /// Sends a solved captcha for the challenge `token` of a 428 answer. Sending works again once this
    /// succeeds.
    pub async fn submit_captcha_challenge(
        &mut self,
        token: &str,
        captcha: &str,
    ) -> Result<(), ServiceError> {
        self.request(
            Method::PUT,
            Endpoint::service("/v1/challenge"),
            HttpAuthOverride::NoOverride,
        )?
        .json(&CaptchaChallenge {
            challenge_type: "captcha",
            token,
            captcha,
        })
        .send()
        .await?
        .service_error_for_status()
        .await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn body() {
        let b = serde_json::to_value(super::CaptchaChallenge { challenge_type: "captcha", token: "t", captcha: "c" }).unwrap();
        assert_eq!(b, serde_json::json!({"type": "captcha", "token": "t", "captcha": "c"}));
    }
}
