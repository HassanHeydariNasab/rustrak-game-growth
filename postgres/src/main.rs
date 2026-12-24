use std::{
    collections::HashMap,
    env, io,
    io::{BufRead, BufReader, Write},
    net::{Ipv4Addr, SocketAddr, TcpStream},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use axum::{
    Router,
    body::{Body, to_bytes},
    extract::{Path, Request, State},
    http::{StatusCode, header},
    response::{IntoResponse, Response},
    routing::{any, get},
};
use game_growth_backend::Backend;
use subtle::ConstantTimeEq;
use tokio::sync::Semaphore;

const MAX_REQUEST: usize = 1024 * 1024;
const MAX_CALLS: usize = 8;
const MAX_ANALYTICS_JOBS: usize = 64;
const MAX_RUNNING_ANALYTICS: usize = 4;
const ANALYTICS_RESULT_TTL: Duration = Duration::from_secs(120);

type JobKey = (i32, String);
struct AnalyticsJob {
    input: JobInput,
    transformation: String,
    result: Option<(Instant, game_growth_backend::Response)>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct SqlJobRequest {
    id: String,
    sql: String,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct ReportJobRequest {
    id: String,
    filters: serde_json::Value,
}

#[derive(PartialEq)]
enum JobInput {
    Sql(String),
    Report(serde_json::Value),
}

#[derive(Clone)]
struct App {
    backend: Arc<Backend>,
    key: Arc<str>,
    calls: Arc<Semaphore>,
    analytics_calls: Arc<Semaphore>,
    analytics_jobs: Arc<Mutex<HashMap<JobKey, AnalyticsJob>>>,
}

fn authorized(key: &str, req: &Request) -> bool {
    req.headers()
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .is_some_and(|value| bool::from(value.as_bytes().ct_eq(key.as_bytes())))
}

async fn dispatch(
    State(app): State<App>,
    Path((project, route)): Path<(i32, String)>,
    req: Request,
) -> Response {
    if !authorized(&app.key, &req) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    if project <= 0 {
        return StatusCode::NOT_FOUND.into_response();
    }
    let transformation = match req.headers().get("x-game-growth-transformation") {
        None => String::new(),
        Some(header) => match header
            .to_str()
            .ok()
            .and_then(game_growth_backend::decode_transformation)
        {
            Some(rules) => rules,
            None => {
                return (
                    StatusCode::BAD_REQUEST,
                    axum::Json(serde_json::json!({"detail": "Event transformation must be one SELECT over event"})),
                )
                    .into_response();
            }
        },
    };
    let (parts, body) = req.into_parts();
    let Ok(body) = to_bytes(body, MAX_REQUEST).await else {
        return StatusCode::PAYLOAD_TOO_LARGE.into_response();
    };
    if matches!(route.as_str(), "widgets/sql/job" | "report/job")
        && parts.method == axum::http::Method::POST
    {
        return analytics_job(app, project, &route, &body, transformation);
    }
    let Ok(permit) = app.calls.clone().try_acquire_owned() else {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    let result = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        app.backend.call(
            parts.method.as_str(),
            &format!("/{route}"),
            Some(project as u64),
            parts.uri.query().unwrap_or_default(),
            &body,
            &transformation,
        )
    })
    .await;
    let Ok(reply) = result else {
        eprintln!("Game Growth database request failed");
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    };
    backend_response(reply)
}

fn backend_response(reply: game_growth_backend::Response) -> Response {
    let mut response = Response::builder().status(reply.status);
    for (name, value) in reply.headers {
        response = response.header(name, value);
    }
    response
        .body(Body::from(reply.body))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

// Each poll is short enough for Rustrak's fixed plugin execution budget.
// Only the background worker holds a database connection while the SQL runs.
fn analytics_job(
    app: App,
    project: i32,
    route: &str,
    body: &[u8],
    transformation: String,
) -> Response {
    let invalid = || {
        (
            StatusCode::BAD_REQUEST,
            axum::Json(serde_json::json!({"detail": "Invalid analytics job"})),
        )
            .into_response()
    };
    let (id, input) = if route == "report/job" {
        let Ok(request) = serde_json::from_slice::<ReportJobRequest>(body) else {
            return invalid();
        };
        if !request.filters.is_object() || body.len() > 4096 {
            return invalid();
        }
        (request.id, JobInput::Report(request.filters))
    } else {
        let Ok(request) = serde_json::from_slice::<SqlJobRequest>(body) else {
            return invalid();
        };
        if request.sql.len() > 12_000 {
            return invalid();
        }
        (request.id, JobInput::Sql(request.sql))
    };
    if id.len() != 36 || !id.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-') {
        return invalid();
    }
    let key = (project, id);
    let mut jobs = app.analytics_jobs.lock().unwrap();
    jobs.retain(|_, job| {
        job.result
            .as_ref()
            .is_none_or(|(finished, _)| finished.elapsed() < ANALYTICS_RESULT_TTL)
    });
    let pending = || axum::Json(serde_json::json!({"pending": true})).into_response();
    if let Some(job) = jobs.get(&key) {
        if job.input != input || job.transformation != transformation {
            return invalid();
        }
        return job
            .result
            .as_ref()
            .map_or_else(pending, |(_, reply)| backend_response(reply.clone()));
    }
    if jobs.len() >= MAX_ANALYTICS_JOBS {
        let oldest = jobs
            .iter()
            .filter_map(|(key, job)| {
                job.result
                    .as_ref()
                    .map(|(finished, _)| (key.clone(), *finished))
            })
            .min_by_key(|(_, finished)| *finished);
        if let Some((key, _)) = oldest {
            jobs.remove(&key);
        } else {
            return StatusCode::SERVICE_UNAVAILABLE.into_response();
        }
    }
    let (path, data) = match &input {
        JobInput::Sql(sql) => ("/widgets/sql", serde_json::json!({"sql": sql})),
        JobInput::Report(filters) => ("/report/job", filters.clone()),
    };
    jobs.insert(
        key.clone(),
        AnalyticsJob {
            input,
            transformation: transformation.clone(),
            result: None,
        },
    );
    drop(jobs);

    tokio::spawn(async move {
        let _analytics_permit = app.analytics_calls.acquire().await.unwrap();
        let _permit = app.calls.acquire().await.unwrap();
        let backend = app.backend.clone();
        let data = serde_json::to_vec(&data).unwrap();
        let reply = tokio::task::spawn_blocking(move || {
            backend.call(
                "POST",
                path,
                Some(project as u64),
                "",
                &data,
                &transformation,
            )
        })
        .await
        .unwrap_or_else(|_| game_growth_backend::Response {
            status: 500,
            headers: vec![("content-type".into(), "application/json".into())],
            body: br#"{"detail":"Game Growth could not complete the query"}"#.to_vec(),
        });
        if let Some(job) = app.analytics_jobs.lock().unwrap().get_mut(&key) {
            job.result = Some((Instant::now(), reply));
        }
    });
    pending()
}

async fn serve(app: App, port: u16) -> io::Result<()> {
    let listener = tokio::net::TcpListener::bind((Ipv4Addr::UNSPECIFIED, port)).await?;
    println!("Game Growth database service listening on port {port}");
    axum::serve(
        listener,
        Router::new()
            .route("/health", get(|| async { StatusCode::OK }))
            .route(
                "/api/projects/{project}/plugins/game-growth/{*route}",
                any(dispatch),
            )
            .with_state(app),
    )
    .with_graceful_shutdown(shutdown())
    .await
}

async fn shutdown() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        if let Ok(mut terminate) = signal(SignalKind::terminate()) {
            tokio::select! {
                _ = terminate.recv() => {},
                _ = tokio::signal::ctrl_c() => {},
            }
            return;
        }
    }
    let _ = tokio::signal::ctrl_c().await;
}

fn healthcheck(port: u16) -> io::Result<()> {
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    let timeout = Duration::from_secs(2);
    let mut stream = TcpStream::connect_timeout(&address, timeout)?;
    stream.set_read_timeout(Some(timeout))?;
    stream.set_write_timeout(Some(timeout))?;
    write!(
        stream,
        "GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )?;
    let mut line = String::new();
    BufReader::new(stream).read_line(&mut line)?;
    if line.split_whitespace().nth(1) == Some("200") {
        Ok(())
    } else {
        Err(io::Error::other(
            "Game Growth database service is unhealthy",
        ))
    }
}

fn main() -> io::Result<()> {
    let port = env::var("PORT")
        .unwrap_or_else(|_| "8081".into())
        .parse::<u16>()
        .ok()
        .filter(|port| *port != 0)
        .ok_or_else(|| io::Error::other("PORT must be a valid port number"))?;
    if env::args().nth(1).as_deref() == Some("healthcheck") {
        return healthcheck(port);
    }

    let key = env::var("GAME_GROWTH_BACKEND_TOKEN")
        .map_err(|_| io::Error::other("GAME_GROWTH_BACKEND_TOKEN is required"))?;
    if key.len() != 64 || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(io::Error::other(
            "GAME_GROWTH_BACKEND_TOKEN must be 64 hexadecimal characters",
        ));
    }
    let url = env::var("DATABASE_URL").map_err(|_| io::Error::other("DATABASE_URL is required"))?;
    let schema_admin = env::var("GAME_GROWTH_SCHEMA_ADMIN_URL")
        .ok()
        .filter(|value| !value.is_empty());
    // The sync PostgreSQL drivers must initialize outside Tokio.
    let backend = Backend::new(&url, schema_admin.as_deref())
        .map_err(|_| io::Error::other("Invalid Game Growth database configuration"))?;
    backend
        .prepare()
        .map_err(|error| io::Error::other(format!("Game Growth database setup: {error:?}")))?;
    let app = App {
        backend: Arc::new(backend),
        key: key.into(),
        calls: Arc::new(Semaphore::new(MAX_CALLS)),
        analytics_calls: Arc::new(Semaphore::new(MAX_RUNNING_ANALYTICS)),
        analytics_jobs: Arc::new(Mutex::new(HashMap::new())),
    };
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .max_blocking_threads(MAX_CALLS)
        .enable_all()
        .build()?
        .block_on(serve(app, port))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn database_service_requires_the_exact_shared_token() {
        let key = "a".repeat(64);
        for (header, expected) in [
            (None, false),
            (Some(format!("Bearer {}", "b".repeat(64))), false),
            (Some(key.clone()), false),
            (Some(format!("Bearer {key}")), true),
        ] {
            let mut request = Request::builder();
            if let Some(header) = header {
                request = request.header(header::AUTHORIZATION, header);
            }
            let request = request.body(Body::empty()).unwrap();
            assert_eq!(authorized(&key, &request), expected);
        }
    }
}
