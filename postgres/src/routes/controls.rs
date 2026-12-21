use std::collections::{BTreeMap, BTreeSet};

use crate::routes::events::{identifier, safe_label, supported_platform};
use rustrak_plugin::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

#[derive(Debug, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Document {
    #[serde(default)]
    values: BTreeMap<String, Value>,
    #[serde(default)]
    rollouts: Vec<Rollout>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Rollout {
    key: String,
    value: Value,
    percent: u8,
    #[serde(default)]
    platform: String,
    #[serde(default)]
    build: String,
}

#[derive(Deserialize, Serialize)]
struct Revision {
    revision: i64,
    document: String,
    note: String,
    published_at: i64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Publish {
    expected_revision: i64,
    document: Document,
    #[serde(default)]
    note: String,
}

#[derive(Deserialize, Serialize)]
struct Summary {
    experiment_key: String,
    parameter: String,
    platform: String,
    build: String,
    traffic: u8,
    control: String,
    treatment: String,
    state: String,
    started_at: i64,
    ended_at: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CreateExperiment {
    experiment_key: String,
    parameter: String,
    #[serde(default)]
    platform: String,
    #[serde(default)]
    build: String,
    traffic: u8,
    control: Value,
    treatment: Value,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ExperimentState {
    experiment_key: String,
    state: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Player {
    player_id: String,
    platform: String,
    #[serde(default)]
    build: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ExposureRequest {
    player: Player,
    experiment_key: String,
    variant: String,
}

#[derive(Serialize)]
pub(crate) struct Evaluation {
    revision: i64,
    values: BTreeMap<String, Value>,
    assignments: BTreeMap<String, Assignment>,
}

#[derive(Serialize)]
struct Assignment {
    experiment_key: String,
    variant: &'static str,
}

#[derive(Deserialize, Serialize)]
struct Outcome {
    experiment_key: String,
    variant: String,
    exposed: i64,
    observed: i64,
    match_eligible: i64,
    completed: i64,
    d1_eligible: i64,
    returned: i64,
}

#[derive(Serialize)]
pub(crate) struct Controls {
    history: Vec<Revision>,
    experiments: Vec<Summary>,
    outcomes: Vec<Outcome>,
}

fn bad(message: &str) -> Error {
    Error::BadRequest(message.into())
}

fn encode(value: &impl Serialize) -> Result<String> {
    serde_json::to_string(value).map_err(|error| Error::Internal(error.to_string()))
}

fn decode<T: serde::de::DeserializeOwned>(value: &str) -> Result<T> {
    serde_json::from_str(value).map_err(|error| Error::Internal(error.to_string()))
}

fn key(value: &str) -> bool {
    value.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
        && value.len() <= 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_')
}

fn scalar(value: &Value) -> bool {
    match value {
        Value::Bool(_) | Value::Number(_) => true,
        Value::String(text) => text.len() <= 240 && !text.chars().any(char::is_control),
        _ => false,
    }
}

fn same_type(a: &Value, b: &Value) -> bool {
    std::mem::discriminant(a) == std::mem::discriminant(b)
}

fn target(platform: &str, build: &str) -> bool {
    (platform.is_empty() || supported_platform(platform)) && safe_label(build)
}

fn matches_player(platform: &str, build: &str, player: &Player) -> bool {
    (platform.is_empty() || platform == player.platform)
        && (build.is_empty() || build == player.build)
}

fn valid_player(player: &Player) -> bool {
    identifier(&player.player_id)
        && supported_platform(&player.platform)
        && safe_label(&player.build)
}

fn bucket(project: u64, namespace: &str, key: &str, player: &Player) -> u32 {
    let input = format!(
        "{project}\0{namespace}\0{key}\0{}\0{}",
        player.platform, player.player_id
    );
    let bytes = Sha256::digest(input.as_bytes());
    u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) % 10_000
}

fn assigned(project: u64, experiment: &Summary, player: &Player) -> Option<&'static str> {
    if experiment.state != "running"
        || !matches_player(&experiment.platform, &experiment.build, player)
        || bucket(
            project,
            "experiment-traffic",
            &experiment.experiment_key,
            player,
        ) >= u32::from(experiment.traffic) * 100
    {
        return None;
    }
    Some(
        if bucket(
            project,
            "experiment-variant",
            &experiment.experiment_key,
            player,
        ) < 5000
        {
            "control"
        } else {
            "treatment"
        },
    )
}

pub(crate) fn controls(ctx: &Ctx) -> Result<Json<Controls>> {
    let project = ctx.project()?;
    Ok(Json(Controls {
        history: ctx.db().query(
            "SELECT revision, document, note, published_at FROM config_revisions WHERE project_id = ?1
             ORDER BY revision DESC LIMIT 20", params![project],
        )?,
        experiments: ctx.db().query(
            "SELECT * FROM experiments WHERE project_id = ?1 ORDER BY started_at DESC, experiment_key LIMIT 50",
            params![project],
        )?,
        outcomes: ctx.db().query(
            include_str!("../../../queries/experiment-results.sql"), params![project],
        )?,
    }))
}

pub(crate) fn publish(ctx: &Ctx, Json(input): Json<Publish>) -> Result<NoContent> {
    let doc = input.document;
    if input.expected_revision < 0
        || !safe_label(&input.note)
        || doc.values.len() > 32
        || doc.rollouts.len() > 32
        || !doc
            .values
            .iter()
            .all(|(name, value)| key(name) && scalar(value))
    {
        return Err(bad("invalid revision, note or config values"));
    }
    let mut keys = BTreeSet::new();
    for rule in &doc.rollouts {
        if rule.percent > 100
            || !target(&rule.platform, &rule.build)
            || !scalar(&rule.value)
            || !doc
                .values
                .get(&rule.key)
                .is_some_and(|base| same_type(base, &rule.value))
            || !keys.insert(&rule.key)
        {
            return Err(bad(
                "rollouts need one rule per declared key, matching value types, valid targeting and 0–100% traffic",
            ));
        }
    }
    let body = encode(&doc)?;
    if body.len() > 12_000 {
        return Err(bad("config document exceeds 12 kB"));
    }
    let changed = ctx.db().execute(
        "INSERT INTO config_revisions (project_id, revision, document, note)
         SELECT ?1, ?2 + 1, ?3, ?4 WHERE
         coalesce((SELECT max(revision) FROM config_revisions WHERE project_id = ?1),0) = ?2
         ON CONFLICT DO NOTHING",
        params![ctx.project()?, input.expected_revision, body, input.note],
    )?;
    if changed == 0 {
        return Err(bad(
            "config changed since this revision; reload before publishing",
        ));
    }
    Ok(NoContent)
}

pub(crate) fn evaluate(ctx: &Ctx, Json(player): Json<Player>) -> Result<Json<Evaluation>> {
    evaluation(ctx, player)
}

pub(crate) fn preview(ctx: &Ctx, Json(player): Json<Player>) -> Result<Json<Evaluation>> {
    evaluation(ctx, player)
}

fn evaluation(ctx: &Ctx, player: Player) -> Result<Json<Evaluation>> {
    if !valid_player(&player) {
        return Err(bad("invalid player, platform or build"));
    }
    let project = ctx.project()?;
    let revision: Vec<Revision> = ctx.db().query(
        "SELECT revision, document, note, published_at FROM config_revisions WHERE project_id = ?1
         ORDER BY revision DESC LIMIT 1",
        params![project],
    )?;
    let (version, document) = if let Some(row) = revision.first() {
        (row.revision, decode(&row.document)?)
    } else {
        (0, Document::default())
    };
    let mut values = document.values;
    for rule in document.rollouts {
        if matches_player(&rule.platform, &rule.build, &player)
            && bucket(project, "rollout", &rule.key, &player) < u32::from(rule.percent) * 100
        {
            values.insert(rule.key, rule.value);
        }
    }

    let rows: Vec<Summary> = ctx.db().query(
        "SELECT * FROM experiments WHERE project_id = ?1 AND state = 'running'",
        params![project],
    )?;
    let mut assignments = BTreeMap::new();
    for experiment in rows {
        if let Some(variant) = assigned(project, &experiment, &player) {
            let value = if variant == "control" {
                &experiment.control
            } else {
                &experiment.treatment
            };
            values.insert(experiment.parameter.clone(), decode(value)?);
            assignments.insert(
                experiment.parameter,
                Assignment {
                    experiment_key: experiment.experiment_key,
                    variant,
                },
            );
        }
    }
    Ok(Json(Evaluation {
        revision: version,
        values,
        assignments,
    }))
}

pub(crate) fn create(ctx: &Ctx, Json(input): Json<CreateExperiment>) -> Result<NoContent> {
    if !key(&input.experiment_key)
        || !key(&input.parameter)
        || !target(&input.platform, &input.build)
        || !(1..=100).contains(&input.traffic)
        || !scalar(&input.control)
        || !scalar(&input.treatment)
        || !same_type(&input.control, &input.treatment)
        || input.control == input.treatment
    {
        return Err(bad(
            "use distinct values of the same type, valid keys and targeting, and traffic between 1 and 100%",
        ));
    }
    let changed = ctx.db().execute(
        "INSERT INTO experiments (project_id, experiment_key, parameter, platform, build, traffic, control, treatment)
         SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8 WHERE
           (SELECT count(*) FROM experiments WHERE project_id = ?1 AND state <> 'ended') < 12
         ON CONFLICT DO NOTHING",
        params![ctx.project()?, input.experiment_key, input.parameter, input.platform, input.build,
                input.traffic, encode(&input.control)?, encode(&input.treatment)?],
    )?;
    if changed == 0 {
        return Err(bad(
            "experiment key already used, parameter under test, or project has 12 open experiments",
        ));
    }
    Ok(NoContent)
}

pub(crate) fn set_state(ctx: &Ctx, Json(input): Json<ExperimentState>) -> Result<NoContent> {
    if !key(&input.experiment_key)
        || !matches!(input.state.as_str(), "running" | "paused" | "ended")
    {
        return Err(bad("invalid experiment key or state"));
    }
    let changed = ctx.db().execute(
        "UPDATE experiments SET state = ?3, ended_at = CASE WHEN ?3 = 'ended' THEN unixepoch() END
         WHERE project_id = ?1 AND experiment_key = ?2 AND state <> 'ended'",
        params![ctx.project()?, input.experiment_key, input.state],
    )?;
    if changed == 0 {
        return Err(bad("experiment has ended or does not exist"));
    }
    Ok(NoContent)
}

pub(crate) fn expose(ctx: &Ctx, Json(input): Json<ExposureRequest>) -> Result<NoContent> {
    if !valid_player(&input.player) || !key(&input.experiment_key) {
        return Err(bad("invalid exposure"));
    }
    let project = ctx.project()?;
    let rows: Vec<Summary> = ctx.db().query(
        "SELECT * FROM experiments WHERE project_id = ?1 AND experiment_key = ?2",
        params![project, input.experiment_key.as_str()],
    )?;
    let expected = rows
        .first()
        .and_then(|experiment| assigned(project, experiment, &input.player));
    if expected != Some(input.variant.as_str()) {
        return Err(bad(
            "experiment assignment is no longer available or does not match",
        ));
    }
    ctx.db().execute(
        "INSERT INTO experiment_exposures (project_id, experiment_key, platform, player_id, variant)
         SELECT ?1, ?2, ?3, ?4, ?5 WHERE EXISTS (
            SELECT 1 FROM experiments WHERE project_id = ?1 AND experiment_key = ?2 AND state = 'running'
         ) ON CONFLICT DO NOTHING",
        params![project, input.experiment_key, input.player.platform, input.player.player_id, input.variant],
    )?;
    Ok(NoContent)
}

pub(crate) fn expose_with_ack(ctx: &Ctx, input: Json<ExposureRequest>) -> Result<Json<Value>> {
    expose(ctx, input)?;
    Ok(Json(serde_json::json!({"accepted": true})))
}
