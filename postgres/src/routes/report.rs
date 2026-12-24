use crate::routes::events::{currency, supported_platform};
use rustrak_plugin::prelude::*;
use serde::Deserialize;
use serde_json::Value;

const REPORT: &str = include_str!("../../../queries/report.sql");

#[derive(Deserialize)]
pub(crate) struct Filters {
    days: Option<u32>,
    platform: Option<String>,
    currency: Option<String>,
    source: Option<String>,
    campaign: Option<String>,
}

pub(crate) fn report(ctx: &Ctx, Query(filters): Query<Filters>) -> Result<Json<Value>> {
    let platform = filters.platform.as_deref().filter(|value| *value != "all");
    let report_currency = filters.currency.as_deref().unwrap_or("USD");
    if platform.is_some_and(|value| !supported_platform(value)) || !currency(report_currency) {
        return Err(Error::BadRequest("invalid platform or currency".into()));
    }
    let days = filters.days.unwrap_or(30);
    if !(1..=90).contains(&days) {
        return Err(Error::BadRequest("days must be between 1 and 90".into()));
    }
    if filters.source.is_some() != filters.campaign.is_some()
        || [&filters.source, &filters.campaign]
            .into_iter()
            .flatten()
            .any(|value| value.len() > 120)
    {
        return Err(Error::BadRequest(
            "provide source and campaign together".into(),
        ));
    }
    let today: i64 = ctx.db().scalar("SELECT utc_today()", params![])?;
    let end = today + 86400;
    let start = end - i64::from(days) * 86400;
    let result: String = ctx.db().scalar(
        REPORT,
        params![
            ctx.project()?,
            start,
            end,
            platform,
            report_currency,
            filters.source,
            filters.campaign
        ],
    )?;
    let parsed =
        serde_json::from_str(&result).map_err(|error| Error::Internal(error.to_string()))?;
    Ok(Json(parsed))
}

pub(crate) fn background(ctx: &Ctx, Json(filters): Json<Filters>) -> Result<Json<Value>> {
    ctx.report_snapshot(|| report(ctx, Query(filters)))
}
