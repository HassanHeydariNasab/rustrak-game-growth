use std::{sync::OnceLock, time::Duration};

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

impl Error {
    fn into_response(self) -> Response {
        let (status, message) = match self {
            Self::BadRequest(message) => (400, message),
            Self::Internal(error) => {
                eprintln!("Game Growth request failed: {error}");
                (500, "Game Growth could not complete the request".into())
            }
            Self::Unavailable => (503, "Game Growth is temporarily unavailable".into()),
        };
        Response::json(status, json!({"detail": message}))
    }
}

pub struct Json<T>(pub T);
pub struct Query<T>(pub T);
pub struct NoContent;

#[derive(Clone)]
pub struct Response {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Response {
    fn empty(status: u16) -> Self {
        Self {
            status,
            headers: Vec::new(),
            body: Vec::new(),
        }
    }

    fn json(status: u16, data: impl serde::Serialize) -> Self {
        match serde_json::to_vec(&data) {
            Ok(body) => Self {
                status,
                body,
                headers: vec![("content-type".into(), "application/json".into())],
            },
            Err(error) => Error::Internal(error.to_string()).into_response(),
        }
    }
}
impl<T: serde::Serialize> Json<T> {
    fn into_response(self) -> Response {
        Response::json(200, self.0)
    }
}
impl NoContent {
    fn into_response(self) -> Response {
        Response::empty(204)
    }
}

#[derive(Clone, Copy)]
enum Access {
    Public,
    Analytics,
    Controls,
    Finance,
}

/// Internal route dispatch. Rustrak authenticates and authorizes the plugin routes.
struct Route {
    method: &'static str,
    path: &'static str,
    access: Access,
    handler: fn(&Ctx, &str, &[u8]) -> Result<Response>,
}

macro_rules! get {
    ($path:literal, $handler:path) => {
        Route {
            method: "GET",
            path: $path,
            access: Access::Analytics,
            handler: |ctx, _, _| Ok($handler(ctx)?.into_response()),
        }
    };
}
macro_rules! post {
    ($path:literal, $access:ident, $handler:path) => {
        Route {
            method: "POST",
            path: $path,
            access: Access::$access,
            handler: |ctx, _, data| Ok($handler(ctx, body(data)?)?.into_response()),
        }
    };
}

static ROUTES: &[Route] = &[
    Route {
        method: "GET",
        path: "/report",
        access: Access::Analytics,
        handler: |ctx, search, _| Ok(report::report(ctx, query(search)?)?.into_response()),
    },
    post!("/report/job", Analytics, report::background),
    get!("/controls", controls::controls),
    get!("/widgets/fields", widget_sql::fields),
    post!("/widgets/sql", Analytics, widget_sql::run),
    post!("/finance", Finance, events::record_finance),
    post!("/events/receipts", Public, events::receipts),
    post!("/sessions/receipts", Public, events::receipts),
    post!("/config/evaluate", Public, controls::evaluate),
    post!("/config/preview", Analytics, controls::preview),
    post!("/config/publish", Controls, controls::publish),
    post!("/experiments/create", Controls, controls::create),
    post!("/experiments/state", Controls, controls::set_state),
    post!("/experiments/expose", Public, controls::expose),
    post!("/experiments/expose/ack", Public, controls::expose_with_ack),
];

fn query<T: DeserializeOwned>(input: &str) -> Result<Query<T>> {
    serde_urlencoded::from_str(input)
        .map(Query)
        .map_err(|_| Error::BadRequest("invalid query".into()))
}

fn body<T: DeserializeOwned>(input: &[u8]) -> Result<Json<T>> {
    serde_json::from_slice(input)
        .map(Json)
        .map_err(|_| Error::BadRequest("invalid JSON body".into()))
}

pub fn decode_transformation(header: &str) -> Option<String> {
    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Setting {
        sql: String,
    }

    let Setting { sql } = serde_urlencoded::from_str(header).ok()?;
    if sql.len() > 4096 {
        return None;
    }
    widget_sql::validate_transformation(&sql).ok()
}

pub struct Backend {
    config: postgres::Config,
    pool: OnceLock<PgPool>,
    schema_admin: Option<postgres::Config>,
}

impl Backend {
    pub fn new(
        url: &str,
        schema_admin_url: Option<&str>,
    ) -> std::result::Result<Self, postgres::Error> {
        let mut config = url.parse::<postgres::Config>()?;
        config.options(
            "-c search_path=game_growth,pg_catalog -c statement_timeout=1400 -c lock_timeout=500",
        );
        config.connect_timeout(Duration::from_secs(3));
        let schema_admin = schema_admin_url
            .map(str::parse::<postgres::Config>)
            .transpose()?;
        Ok(Self {
            config,
            pool: OnceLock::new(),
            schema_admin,
        })
    }

    /// Check or initialize the schema before the service starts accepting requests.
    pub fn prepare(&self) -> Result<()> {
        let pool = match self.pool.get() {
            Some(pool) => pool,
            None => {
                let pool = Pool::builder()
                    .max_size(8)
                    .min_idle(Some(0))
                    .connection_timeout(Duration::from_millis(300))
                    .build(PostgresConnectionManager::new(self.config.clone(), NoTls))
                    .map_err(|error| Error::Internal(error.to_string()))?;
                self.pool.get_or_init(|| pool)
            }
        };
        let mut client = pool
            .get()
            .map_err(|error| Error::Internal(error.to_string()))?;
        let schema_current: bool = client
            .query_one(
                "SELECT to_regprocedure('game_growth.apply_event_sql(bigint,text,jsonb)') IS NOT NULL",
                &[],
            )?
            .get(0);
        if !schema_current && let Some(config) = &self.schema_admin {
            let mut admin = config.connect(NoTls)?;
            let database =
                "SELECT concat_ws('/', current_database(), inet_server_addr(), inet_server_port())";
            let expected: String = client.query_one(database, &[])?.get(0);
            let destination: String = admin.query_one(database, &[])?.get(0);
            if expected != destination {
                return Err(Error::Internal(
                    "Schema credentials target a different PostgreSQL database".into(),
                ));
            }
            admin.batch_execute(include_str!("../logs-schema.sql"))?;
        }
        let ready: bool = client
            .query_one(
                "SELECT to_regclass('game_growth.event_receipts') IS NOT NULL
                AND to_regprocedure('game_growth.apply_event_sql(bigint,text,jsonb)') IS NOT NULL
                AND EXISTS (SELECT FROM pg_catalog.pg_attribute
                    WHERE attrelid = to_regclass('game_growth.events')
                      AND attname = 'installer' AND NOT attisdropped)",
                &[],
            )?
            .get(0);
        if !ready {
            return Err(Error::Internal(
                "Apply the current Game Growth PostgreSQL schema before enabling the plugin".into(),
            ));
        }
        Ok(())
    }

    pub fn call(
        &self,
        method: &str,
        path: &str,
        project: Option<u64>,
        search: &str,
        data: &[u8],
        transformation: &str,
    ) -> Response {
        let Some(route) = ROUTES
            .iter()
            .find(|route| route.method == method && route.path == path)
        else {
            return Response::empty(404);
        };
        let Some(project) = project.filter(|id| *id > 0 && *id <= i32::MAX as u64) else {
            return Response::empty(404);
        };
        let mut response = self
            .run(route, project, search, data, transformation)
            .map_err(|error| match error {
                Error::Internal(detail) => {
                    Error::Internal(format!("{method} {path} project {project}: {detail}"))
                }
                error => error,
            })
            .unwrap_or_else(Error::into_response);
        response
            .headers
            .push(("cache-control".into(), "no-store".into()));
        response
    }

    fn run(
        &self,
        route: &Route,
        project: u64,
        search: &str,
        data: &[u8],
        transformation: &str,
    ) -> Result<Response> {
        let pool = self.pool.get().ok_or(Error::Unavailable)?;
        let connection = pool.get().map_err(|_| Error::Unavailable)?;
        let ctx = Ctx::new(project, connection, transformation);
        if route.path == "/report/job"
            || (!transformation.is_empty()
                && matches!(route.path, "/report" | "/controls" | "/widgets/fields"))
        {
            return ctx.report_snapshot(|| (route.handler)(&ctx, search, data));
        }
        if !matches!(route.access, Access::Controls) {
            return (route.handler)(&ctx, search, data);
        }
        if let Err(error) = ctx.begin_control_update() {
            let _ = ctx.finish_control_update(false);
            return Err(error);
        }
        let result = (route.handler)(&ctx, search, data);
        ctx.finish_control_update(result.is_ok())?;
        result
    }
}

impl Drop for Backend {
    fn drop(&mut self) {
        if let Some(pool) = self.pool.take() {
            // Synchronous PostgreSQL clients close outside the async runtime.
            let _ = std::thread::spawn(move || drop(pool)).join();
        }
    }
}
