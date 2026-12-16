use std::sync::Arc;

use game_growth_backend::{Backend, ROUTES};

use rustrak::error::{AppError, AppResult};
use rustrak::models::rbac::Scope;

use rustrak::plugins::host::{NativeBackend, PluginHost};
use rustrak::plugins::manifest::{Auth, Method, Route};
use rustrak::plugins::runtime::Response;

pub(crate) fn register(host: PluginHost) -> AppResult<PluginHost> {
    let Ok(url) = std::env::var("GAME_GROWTH_DATABASE_URL") else {
        return Ok(host);
    };
    let admin = std::env::var("GAME_GROWTH_SCHEMA_ADMIN_URL")
        .ok()
        .filter(|value| !value.is_empty());
    let backend = Arc::new(Backend::new(&url, admin.as_deref()).map_err(|error| {
        AppError::Internal(format!(
            "Invalid Game Growth database configuration: {error}"
        ))
    })?);
    let routes = ROUTES
        .iter()
        .map(|route| {
            let requires = route.access.requirement().map(str::to_owned);
            Route {
                method: match route.method {
                    "GET" => Method::Get,
                    "POST" => Method::Post,
                    method => unreachable!("Invalid Game Growth route method {method}"),
                },
                path: route.path.to_owned(),
                auth: if requires.is_some() {
                    Auth::User
                } else {
                    Auth::Public
                },
                scope: Scope::Project,
                requires,
            }
        })
        .collect();

    let prepare_backend = Arc::clone(&backend);
    Ok(host.with_native_backend(
        "game-growth",
        NativeBackend {
            routes,
            prepare: Arc::new(move || {
                prepare_backend.prepare().map_err(|error| {
                    AppError::Unavailable(format!("Game Growth backend setup: {error:?}"))
                })
            }),
            call: Arc::new(move |request| {
                let reply = backend.call(
                    &request.method,
                    &request.path,
                    request.project_id,
                    &request.query,
                    &request.body,
                );
                Ok(Response {
                    status: reply.status,
                    headers: reply.headers,
                    body: reply.body,
                })
            }),
        },
    ))
}
