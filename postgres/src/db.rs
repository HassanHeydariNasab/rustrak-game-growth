use std::cell::RefCell;

use postgres::{
    NoTls,
    types::{ToSql, Type},
};
use r2d2::{Pool, PooledConnection};
use r2d2_postgres::PostgresConnectionManager;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use crate::{Error, Result};

type Connection = PooledConnection<PostgresConnectionManager<NoTls>>;
pub type PgPool = Pool<PostgresConnectionManager<NoTls>>;

pub struct Ctx {
    project: u64,
    client: RefCell<Connection>,
    transformation: String,
}

impl Ctx {
    pub fn new(project: u64, client: Connection, transformation: &str) -> Self {
        Self {
            project,
            transformation: transformation.to_owned(),
            client: RefCell::new(client),
        }
    }

    pub fn project(&self) -> Result<u64> {
        Ok(self.project)
    }

    pub fn db(&self) -> Db<'_> {
        Db {
            client: &self.client,
        }
    }

    pub fn widget_sql(&self, sql: &str) -> Result<Value> {
        const ROW_LIMIT: usize = 500;
        const TIME_SERIES_ROW_LIMIT: usize = 2_184;
        const MAX_BYTES: usize = 2 * 1024 * 1024;
        let project = self.project.to_string();
        let mut connection = self.client.borrow_mut();
        let mut transaction = connection.build_transaction().read_only(true).start()?;
        transaction.batch_execute(
            "SET LOCAL statement_timeout = '5min';
             SET LOCAL lock_timeout = '0';
             SET LOCAL timezone = 'UTC';
             SET LOCAL standard_conforming_strings = on;
             SET LOCAL search_path = pg_catalog, game_growth;
             SET LOCAL ROLE game_growth_reader;",
        )?;
        transaction.query_one(
            "SELECT set_config('game_growth.project_id', $1, true),
                    set_config('game_growth.transformation', $2, true)",
            &[&project, &self.transformation],
        )?;
        let statement = transaction.prepare(sql).map_err(widget_error)?;
        if !statement.params().is_empty() {
            return Err(Error::BadRequest(
                "Write filter values directly in the SQL query".into(),
            ));
        }
        let mut names = std::collections::HashSet::new();
        let columns = statement
            .columns()
            .iter()
            .map(|column| {
                if !names.insert(column.name()) {
                    return Err(Error::BadRequest(
                        "Give every result column a unique name".into(),
                    ));
                }
                let kind = match column.type_().name() {
                    "int2" | "int4" | "int8" | "float4" | "float8" | "numeric" => "number",
                    "bool" => "boolean",
                    "date" | "timestamp" | "timestamptz" => "datetime",
                    "json" | "jsonb" => "json",
                    _ => "string",
                };
                Ok(json!({"name": column.name(), "type": kind}))
            })
            .collect::<Result<Vec<_>>>()?;
        let limit = match statement.columns().first().map(|column| column.type_()) {
            Some(&Type::TIMESTAMP | &Type::TIMESTAMPTZ) => TIME_SERIES_ROW_LIMIT,
            _ => ROW_LIMIT,
        };
        let bounded = format!(
            "SELECT to_jsonb(result.*) FROM ({sql}) AS result LIMIT {}",
            limit + 1
        );
        let result = transaction.query(&bounded, &[]).map_err(widget_error)?;
        let mut rows = Vec::with_capacity(result.len().min(limit));
        let mut bytes = 0;
        let mut truncated = result.len() > limit;
        for row in result.into_iter().take(limit) {
            let value: Value = row.try_get(0)?;
            bytes += value.to_string().len();
            if bytes > MAX_BYTES {
                truncated = true;
                break;
            }
            rows.push(value);
        }
        transaction.rollback()?;
        Ok(json!({"columns": columns, "rows": rows, "truncated": truncated}))
    }

    pub fn report_snapshot<T>(&self, run: impl FnOnce() -> Result<T>) -> Result<T> {
        self.client.borrow_mut().batch_execute("BEGIN READ ONLY")?;
        let result = (|| {
            let mut client = self.client.borrow_mut();
            client.batch_execute("SET LOCAL statement_timeout = '5min'")?;
            client.query_one(
                "SELECT set_config('game_growth.project_id', $1, true),
                        set_config('game_growth.transformation', $2, true)",
                &[&self.project.to_string(), &self.transformation],
            )?;
            drop(client);
            run()
        })();
        self.client.borrow_mut().batch_execute("ROLLBACK")?;
        result
    }

    pub fn begin_control_update(&self) -> Result<()> {
        self.client.borrow_mut().batch_execute("BEGIN")?;
        self.client.borrow_mut().query_one(
            "SELECT pg_advisory_xact_lock($1)",
            &[&(self.project as i64)],
        )?;
        Ok(())
    }

    pub fn finish_control_update(&self, commit: bool) -> Result<()> {
        self.client
            .borrow_mut()
            .batch_execute(if commit { "COMMIT" } else { "ROLLBACK" })?;
        Ok(())
    }
}

pub struct Db<'a> {
    client: &'a RefCell<Connection>,
}

impl Db<'_> {
    pub fn execute(&self, sql: &str, args: Vec<Param>) -> Result<u64> {
        let (sql, values) = bind(sql, &args);
        Ok(self.client.borrow_mut().execute(&sql, &values)?)
    }

    pub fn query<T: DeserializeOwned>(&self, sql: &str, args: Vec<Param>) -> Result<Vec<T>> {
        self.read(sql, args, |row| {
            serde_json::from_value(row).map_err(Error::from)
        })
    }

    pub fn scalar<T: DeserializeOwned>(&self, sql: &str, args: Vec<Param>) -> Result<T> {
        let result = self.read(sql, args, |row| {
            let value = row
                .as_object()
                .filter(|fields| fields.len() == 1)
                .and_then(|fields| fields.values().next())
                .cloned()
                .ok_or_else(|| Error::Internal("expected one SQL column".into()))?;
            Ok(serde_json::from_value(value)?)
        })?;
        if result.len() != 1 {
            return Err(Error::Internal("expected one SQL row".into()));
        }
        Ok(result.into_iter().next().unwrap())
    }

    fn read<T>(
        &self,
        sql: &str,
        args: Vec<Param>,
        decode: impl Fn(Value) -> Result<T>,
    ) -> Result<Vec<T>> {
        let (sql, values) = bind(sql, &args);
        let sql = format!("SELECT to_jsonb(result.*) FROM ({sql}) AS result");
        self.client
            .borrow_mut()
            .query(&sql, &values)?
            .into_iter()
            .map(|row| decode(row.try_get(0)?))
            .collect()
    }
}

fn widget_error(error: postgres::Error) -> Error {
    match error.as_db_error() {
        Some(detail) if detail.code() == &postgres::error::SqlState::QUERY_CANCELED => {
            Error::BadRequest(
                "The query timed out. Try a smaller date range or a simpler query.".into(),
            )
        }
        Some(detail) => Error::BadRequest(detail.message().to_owned()),
        None => Error::from(error),
    }
}

pub enum Param {
    Integer(i64),
    Text(Option<String>),
}

fn bind<'a>(sql: &str, args: &'a [Param]) -> (String, Vec<&'a (dyn ToSql + Sync)>) {
    // The shared route code uses numbered placeholders. Values are always
    // bound separately, with casts to type nullable parameters in scope CTEs.
    let mut bound = sql.trim().trim_end_matches(';').to_owned();
    for (offset, param) in args.iter().enumerate().rev() {
        let index = offset + 1;
        let kind = match param {
            Param::Integer(_) => "bigint",
            Param::Text(_) => "text",
        };
        bound = bound.replace(&format!("?{index}"), &format!("${index}::{kind}"));
    }
    let values = args
        .iter()
        .map(|arg| -> &(dyn ToSql + Sync) {
            match arg {
                Param::Integer(value) => value,
                Param::Text(value) => value,
            }
        })
        .collect();
    (bound, values)
}

macro_rules! integer_params {
    ($($type:ty),*) => {$(
        impl From<$type> for Param {
            fn from(value: $type) -> Self { Self::Integer(value as i64) }
        }
    )*};
}
integer_params!(u8, u32, u64, i64);

impl From<String> for Param {
    fn from(value: String) -> Self {
        Self::Text(Some(value))
    }
}
impl From<&str> for Param {
    fn from(value: &str) -> Self {
        Self::from(value.to_owned())
    }
}
impl From<Option<String>> for Param {
    fn from(value: Option<String>) -> Self {
        Self::Text(value)
    }
}
impl From<Option<&str>> for Param {
    fn from(value: Option<&str>) -> Self {
        Self::Text(value.map(str::to_owned))
    }
}

#[macro_export]
macro_rules! params {
    ($($value:expr),* $(,)?) => { vec![$($crate::db::Param::from($value)),*] };
}
