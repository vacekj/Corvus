//! Creating sticker packs: the server hands out one upload form per file (the manifest and every sticker),
//! and the encrypted files go to CDN 0 with those forms.

use reqwest::{multipart::Part, Method};
use serde::Deserialize;

use crate::configuration::Endpoint;

use super::{
    response::SignalServiceResponse, AttachmentV2UploadAttributes, HttpAuthOverride,
    PushService, ServiceError,
};

/// One file's form (Signal-Server `StickerPackFormUploadItem`).
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StickerPackUploadItem {
    pub id: u32,
    #[serde(flatten)]
    pub attributes: AttachmentV2UploadAttributes,
}

/// GET /v1/sticker/pack/form/{count} (Signal-Server `StickerPackFormUploadAttributes`).
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StickerPackUploadForm {
    pub pack_id: String,
    pub manifest: StickerPackUploadItem,
    pub stickers: Vec<StickerPackUploadItem>,
}

impl PushService {
    /// Forms for a pack of `count` stickers (at most 200).
    pub async fn get_sticker_pack_upload_form(
        &mut self,
        count: usize,
    ) -> Result<StickerPackUploadForm, ServiceError> {
        self.request(
            Method::GET,
            Endpoint::service(format!("/v1/sticker/pack/form/{count}")),
            HttpAuthOverride::NoOverride,
        )?
        .send()
        .await?
        .service_error_for_status()
        .await?
        .json()
        .await
        .map_err(Into::into)
    }

    /// Posts one encrypted file of a pack with its form. Without account credentials: the form signs
    /// the upload.
    pub async fn upload_sticker_pack_file(
        &self,
        item: &StickerPackUploadItem,
        data: Vec<u8>,
    ) -> Result<(), ServiceError> {
        let a = &item.attributes;
        // S3 wants the fields in this order, the file last.
        let form = reqwest::multipart::Form::new()
            .text("acl", a.acl.clone())
            .text("key", a.key.clone())
            .text("policy", a.policy.clone())
            .text("Content-Type", "application/octet-stream")
            .text("x-amz-algorithm", a.algorithm.clone())
            .text("x-amz-credential", a.credential.clone())
            .text("x-amz-date", a.date.clone())
            .text("x-amz-signature", a.signature.clone())
            .part(
                "file",
                Part::bytes(data)
                    .mime_str("application/octet-stream")?
                    .file_name("file"),
            );
        self.request(
            Method::POST,
            Endpoint::cdn(0, "/"),
            HttpAuthOverride::Unidentified,
        )?
        .multipart(form)
        .send()
        .await?
        .error_for_status()?;
        Ok(())
    }
}
