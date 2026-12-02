use crate::Perm;
use rustrak_plugin::prelude::*;

#[get("/authorize/public", public)]
fn ingest() -> NoContent {
    NoContent
}

#[get("/authorize/analytics", requires = Perm::Analytics.read())]
fn analytics() -> NoContent {
    NoContent
}

#[post("/authorize/preview", requires = Perm::Analytics.read())]
fn preview() -> NoContent {
    NoContent
}

#[post("/authorize/controls", requires = Perm::Controls.update())]
fn controls() -> NoContent {
    NoContent
}

#[post("/authorize/finance", requires = Perm::Finance.create())]
fn finance() -> NoContent {
    NoContent
}

#[post("/authorize/widget-sql", requires = Perm::Analytics.read())]
fn widget_sql() -> NoContent {
    NoContent
}
