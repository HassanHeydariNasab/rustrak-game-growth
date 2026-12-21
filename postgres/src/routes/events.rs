use rustrak_plugin::prelude::*;
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ReceiptRequest {
    player_id: String,
    platform: String,
    event_ids: Vec<String>,
}

pub(crate) fn receipts(ctx: &Ctx, Json(input): Json<ReceiptRequest>) -> Result<Json<Vec<String>>> {
    if !identifier(&input.player_id)
        || !supported_platform(&input.platform)
        || !(1..=32).contains(&input.event_ids.len())
        || !input.event_ids.iter().all(|id| identifier(id))
    {
        return Err(invalid(
            "expected a player, platform and 1 to 32 session event IDs",
        ));
    }
    // Only acknowledge IDs the caller supplied. No log contents leave this route.
    let received = ctx.db().scalar(
        "SELECT coalesce(json_agg(DISTINCT event_id), '[]'::json) AS received
         FROM event_receipts WHERE project_id = ?1 AND platform = ?2 AND player_id = ?3
           AND event_id = ANY(string_to_array(?4, ','))",
        params![
            ctx.project()?,
            input.platform,
            input.player_id,
            input.event_ids.join(",")
        ],
    )?;
    Ok(Json(received))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Finance {
    record_id: String,
    platform: String,
    kind: String,
    occurred_at: i64,
    currency: String,
    micros: i64,
    #[serde(default)]
    player_id: String,
    #[serde(default)]
    source: String,
    #[serde(default)]
    campaign: String,
}

fn invalid(message: &str) -> Error {
    Error::BadRequest(message.into())
}

pub(crate) fn supported_platform(value: &str) -> bool {
    matches!(
        value,
        "android" | "web" | "editor" | "ios" | "windows" | "macos" | "linux" | "bsd" | "visionos"
    )
}

pub(crate) fn identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 96
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_:.".contains(&byte))
}

pub(crate) fn safe_label(value: &str) -> bool {
    value.len() <= 120 && !value.chars().any(char::is_control)
}

fn event_time(ctx: &Ctx, timestamp: i64, days: i64) -> Result<()> {
    let now: i64 = ctx.db().scalar("SELECT unixepoch()", params![])?;
    if !(now - days * 86400..=now + 300).contains(&timestamp) {
        return Err(invalid(
            "occurred_at must be Unix seconds within the allowed history and clock skew",
        ));
    }
    Ok(())
}

pub(crate) fn record_finance(ctx: &Ctx, Json(record): Json<Finance>) -> Result<NoContent> {
    if !identifier(&record.record_id)
        || (!record.player_id.is_empty() && !identifier(&record.player_id))
        || !supported_platform(&record.platform)
        || !matches!(
            record.kind.as_str(),
            "purchase" | "ad_revenue" | "refund" | "spend"
        )
        || !currency(&record.currency)
        || !(1..=1_000_000_000_000).contains(&record.micros)
        || !safe_label(&record.source)
        || !safe_label(&record.campaign)
    {
        return Err(invalid(
            "invalid finance record; see the Game Growth integration guide",
        ));
    }
    if record.kind == "spend"
        && (record.source.trim().is_empty()
            || record.campaign.trim().is_empty()
            || !record.player_id.is_empty())
    {
        return Err(invalid(
            "spend requires source and campaign and must omit player_id",
        ));
    }
    event_time(ctx, record.occurred_at, 365)?;
    ctx.db().execute(
        "INSERT INTO finance (project_id, record_id, player_id, platform, kind, occurred_at, currency, micros, source, campaign)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
         ON CONFLICT(project_id, record_id) DO NOTHING",
        params![ctx.project()?, record.record_id, record.player_id, record.platform, record.kind,
            record.occurred_at, record.currency, record.micros, record.source.trim(), record.campaign.trim()],
    )?;
    Ok(NoContent)
}

pub(crate) fn currency(value: &str) -> bool {
    value.len() == 3 && value.bytes().all(|byte| byte.is_ascii_uppercase())
}
