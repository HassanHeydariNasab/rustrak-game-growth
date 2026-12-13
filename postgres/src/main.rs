use std::{env, time::Duration};

use axum::{
    Router,
    body::{Bytes, to_bytes},
    extract::{Path, Request, State},
    http::{HeaderMap, HeaderValue, Method, StatusCode, header},
    response::{IntoResponse, Response},
    routing::any,
};
use postgres::NoTls;
use r2d2::Pool;
use r2d2_postgres::PostgresConnectionManager;
use serde::de::DeserializeOwned;
use serde_json::json;

use crate::db::{Ctx, PgPool};
use crate::routes::{controls, events, report, widget_sql};

mod db;
mod routes {
    pub mod controls;
    pub mod events;
    pub mod report;
    pub mod widget_sql;
}

extern crate self as rustrak_plugin;
pub mod prelude {
    pub use crate::{Error, Json, NoContent, Query, Result, db::Ctx, params};
}

pub type Result<T> = std::result::Result<T, Error>;

#[derive(Debug)]
pub enum Error {
    BadRequest(String),
    Internal(String),
    Unavailable,
}

impl From<postgres::Error> for Error {
    fn from(error: postgres::Error) -> Self {
        if let Some(detail) = error.as_db_error() {
            Self::Internal(format!(
                "SQLSTATE {}: {}",
                detail.code().code(),
                detail.message()
            ))
        } else {
            Self::Internal(error.to_string())
        }
    }
}

impl From<serde_json::Error> for Error {
    fn from(error: serde_json::Error) -> Self {
        Self::Internal(error.to_string())
    }
}

impl IntoResponse for Error {
    fn into_response(self) -> Response {
        let (status, message) = match self {
            Self::BadRequest(message) => (StatusCode::BAD_REQUEST, message),
            Self::Internal(error) => {
                eprintln!("Game Growth request failed: {error}");
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "Game Growth could not complete the request".into(),
                )
            }
            Self::Unavailable => (
                StatusCode::SERVICE_UNAVAILABLE,
                "Game Growth is temporarily unavailable".into(),
            ),
        };
        (status, axum::Json(json!({"detail": message}))).into_response()
    }
}

pub struct Json<T>(pub T);
pub struct Query<T>(pub T);
pub struct NoContent;

impl<T: serde::Serialize> IntoResponse for Json<T> {
    fn into_response(self) -> Response {
        axum::Json(self.0).into_response()
    }
}

impl IntoResponse for NoContent {
    fn into_response(self) -> Response {
        StatusCode::NO_CONTENT.into_response()
    }
}

#[derive(Clone)]
struct App {
    pool: PgPool,
    auth: reqwest::Client,
    rustrak: String,
}

#[derive(Clone, Copy)]
enum Permission {
    Public,
    Analytics,
    Preview,
    WidgetSql,
    Controls,
    Finance,
}

impl Permission {
    fn gate(self) -> (&'static str, Method) {
        match self {
            Self::Public => ("public", Method::GET),
            Self::Analytics => ("analytics", Method::GET),
            Self::Preview => ("preview", Method::POST),
            Self::WidgetSql => ("widget-sql", Method::POST),
            Self::Controls => ("controls", Method::POST),
            Self::Finance => ("finance", Method::POST),
        }
    }
}

fn permission(method: &Method, route: &str) -> Option<Permission> {
    match (method, route) {
        (&Method::GET, "report" | "controls" | "widgets/fields") => Some(Permission::Analytics),
        (
            &Method::POST,
            "sessions/receipts"
            | "config/evaluate"
            | "experiments/expose"
            | "experiments/expose/ack",
        ) => Some(Permission::Public),
        (&Method::POST, "widgets/sql") => Some(Permission::WidgetSql),
        (&Method::POST, "config/preview") => Some(Permission::Preview),
        (&Method::POST, "config/publish" | "experiments/create" | "experiments/state") => {
            Some(Permission::Controls)
        }
        (&Method::POST, "finance") => Some(Permission::Finance),
        _ => None,
    }
}

fn query<T: DeserializeOwned>(input: &str) -> Result<Query<T>> {
    serde_urlencoded::from_str(input)
        .map(Query)
        .map_err(|_| Error::BadRequest("invalid query".into()))
}

fn body<T: DeserializeOwned>(input: &Bytes) -> Result<Json<T>> {
    serde_json::from_slice(input)
        .map(Json)
        .map_err(|_| Error::BadRequest("invalid JSON body".into()))
}

fn dispatch(ctx: &Ctx, route: &str, search: &str, payload: &Bytes) -> Result<Response> {
    let reply = match route {
        "report" => report::report(ctx, query(search)?)?.into_response(),
        "controls" => controls::controls(ctx)?.into_response(),
        "widgets/sql" => widget_sql::run(ctx, body(payload)?)?.into_response(),
        "widgets/fields" => widget_sql::fields(ctx)?.into_response(),
        "finance" => events::record_finance(ctx, body(payload)?)?.into_response(),
        "sessions/receipts" => events::receipts(ctx, body(payload)?)?.into_response(),
        "config/evaluate" => controls::evaluate(ctx, body(payload)?)?.into_response(),
        "config/preview" => controls::preview(ctx, body(payload)?)?.into_response(),
        "config/publish" => controls::publish(ctx, body(payload)?)?.into_response(),
        "experiments/create" => controls::create(ctx, body(payload)?)?.into_response(),
        "experiments/state" => controls::set_state(ctx, body(payload)?)?.into_response(),
        "experiments/expose" => controls::expose(ctx, body(payload)?)?.into_response(),
        "experiments/expose/ack" => controls::expose_with_ack(ctx, body(payload)?)?.into_response(),
        _ => return Ok(StatusCode::NOT_FOUND.into_response()),
    };
    Ok(reply)
}

async fn authorize(
    app: &App,
    project: u64,
    permission: Permission,
    headers: &HeaderMap,
) -> std::result::Result<(), Response> {
    let (path, method) = permission.gate();
    let url = format!(
        "{}/api/projects/{project}/plugins/game-growth/authorize/{path}",
        app.rustrak
    );
    let mut request = app.auth.request(method, url);
    for name in [
        "authorization",
        "cookie",
        "x-rustrak-key",
        "origin",
        "referer",
    ] {
        if let Some(value) = headers.get(name) {
            request = request.header(name, value);
        }
    }
    let result = request
        .send()
        .await
        .map_err(|_| Error::Unavailable.into_response())?;
    match result.status() {
        StatusCode::NO_CONTENT => Ok(()),
        status @ (StatusCode::UNAUTHORIZED
        | StatusCode::FORBIDDEN
        | StatusCode::NOT_FOUND
        | StatusCode::BAD_REQUEST) => Err((
            status,
            axum::Json(json!({"detail": "Rustrak denied access to this project or action"})),
        )
            .into_response()),
        _ => Err(Error::Unavailable.into_response()),
    }
}

fn cors(mut response: Response) -> Response {
    let headers = response.headers_mut();
    headers.insert(
        header::ACCESS_CONTROL_ALLOW_ORIGIN,
        HeaderValue::from_static("*"),
    );
    headers.insert(
        header::ACCESS_CONTROL_ALLOW_METHODS,
        HeaderValue::from_static("POST, OPTIONS"),
    );
    headers.insert(
        header::ACCESS_CONTROL_ALLOW_HEADERS,
        HeaderValue::from_static("content-type, x-rustrak-key"),
    );
    response
}

async fn handle(
    State(app): State<App>,
    Path((project, route)): Path<(u64, String)>,
    request: Request,
) -> Response {
    if project == 0 || project > i32::MAX as u64 {
        return StatusCode::NOT_FOUND.into_response();
    }
    if request.method() == Method::OPTIONS
        && matches!(permission(&Method::POST, &route), Some(Permission::Public))
    {
        return cors(StatusCode::OK.into_response());
    }
    let Some(permission) = permission(request.method(), &route) else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let response = handle_authorized(app, project, permission, route, request).await;
    let mut response = response.unwrap_or_else(|error| error);
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    if matches!(permission, Permission::Public) {
        cors(response)
    } else {
        response
    }
}

async fn handle_authorized(
    app: App,
    project: u64,
    permission: Permission,
    route: String,
    request: Request,
) -> std::result::Result<Response, Response> {
    let headers = request.headers();
    authorize(&app, project, permission, headers).await?;
    let search = request.uri().query().unwrap_or_default().to_owned();
    let data = to_bytes(request.into_body(), 1024 * 1024)
        .await
        .map_err(|_| StatusCode::PAYLOAD_TOO_LARGE.into_response())?;
    let reply = tokio::task::spawn_blocking(move || {
        let connection = app.pool.get().map_err(|_| Error::Unavailable)?;
        let ctx = Ctx::new(project, connection);
        if !matches!(permission, Permission::Controls) {
            return dispatch(&ctx, &route, &search, &data);
        }
        if let Err(error) = ctx.begin_control_update() {
            let _ = ctx.finish_control_update(false);
            return Err(error);
        }
        let result = dispatch(&ctx, &route, &search, &data);
        ctx.finish_control_update(result.is_ok())?;
        result
    })
    .await
    .map_err(|_| Error::Unavailable.into_response())?;
    reply.map_err(IntoResponse::into_response)
}

#[tokio::main]
async fn main() -> std::result::Result<(), Box<dyn std::error::Error>> {
    let mut config = env::var("DATABASE_URL")?.parse::<postgres::Config>()?;
    config.options("-c search_path=game_growth,pg_catalog");
    let pool = Pool::builder()
        .max_size(16)
        .min_idle(Some(1))
        .connection_timeout(Duration::from_secs(5))
        .build(PostgresConnectionManager::new(config, NoTls))?;
    let app = App {
        pool,
        auth: reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(5))
            .build()?,
        rustrak: env::var("RUSTRAK_INTERNAL_URL")?
            .trim_end_matches('/')
            .to_owned(),
    };
    let router = Router::new()
        .route(
            "/api/projects/{project}/plugins/game-growth/{*route}",
            any(handle),
        )
        .with_state(app);
    let listener = tokio::net::TcpListener::bind(
        env::var("BIND_ADDRESS").unwrap_or_else(|_| "0.0.0.0:8081".into()),
    )
    .await?;
    axum::serve(listener, router)
        .with_graceful_shutdown(async {
            let mut term =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                    .expect("SIGTERM");
            tokio::select! { _ = term.recv() => {}, _ = tokio::signal::ctrl_c() => {} }
        })
        .await?;
    Ok(())
}
