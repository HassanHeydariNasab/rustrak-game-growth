use std::{collections::HashSet, ops::ControlFlow};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sqlparser::{
    ast::{
        BinaryOperator, DataType, Expr, ObjectName, ObjectNamePart, Query as SqlQuery, Select,
        SetExpr, Statement, TableFactor, Visit, Visitor,
    },
    dialect::PostgreSqlDialect,
    parser::Parser,
    tokenizer::{Location, Token},
};

use rustrak_plugin::prelude::*;

const MAX_SQL: usize = 12_000;

#[derive(Deserialize)]
pub(crate) struct Input {
    sql: String,
}

#[derive(Serialize)]
pub(crate) struct Field {
    name: String,
    #[serde(rename = "type")]
    kind: String,
}

pub(crate) fn run(ctx: &Ctx, Json(input): Json<Input>) -> Result<Json<Value>> {
    let query = validate_sql(&input.sql)?;
    execute(ctx, &query)
}

pub(crate) fn fields(ctx: &Ctx) -> Result<Json<Vec<Field>>> {
    let result = execute(
        ctx,
        r#"
        SELECT attribute.key AS name,
            CASE WHEN count(DISTINCT attribute.value->>'type') FILTER (
                WHERE attribute.value->>'type' NOT IN ('integer', 'double')
            ) = 0 THEN 'number'
            WHEN bool_and(attribute.value->>'type' = 'boolean') THEN 'boolean'
            WHEN bool_and(attribute.value->>'type' IN ('array', 'object')) THEN 'json'
            ELSE 'string' END AS kind
        FROM (SELECT attributes FROM events ORDER BY occurred_at DESC LIMIT 1000) recent
        CROSS JOIN LATERAL jsonb_each(recent.attributes) AS attribute
        WHERE attribute.value->>'type' IN ('string', 'integer', 'double', 'boolean', 'array', 'object')
          AND attribute.key ~ '^[A-Za-z0-9_.-]{1,96}$'
        GROUP BY attribute.key ORDER BY attribute.key LIMIT 100
    "#,
    )?;
    let fields = result.0["rows"].as_array().expect("SQL widget rows");
    Ok(Json(
        fields
            .iter()
            .filter_map(|row| {
                Some(Field {
                    name: row.get("name")?.as_str()?.to_owned(),
                    kind: row.get("kind")?.as_str()?.to_owned(),
                })
            })
            .collect(),
    ))
}

pub(crate) fn execute(ctx: &Ctx, query: &str) -> Result<Json<Value>> {
    ctx.widget_sql(query).map(Json)
}

fn name(object: &ObjectName) -> Option<String> {
    if let [ObjectNamePart::Identifier(ident)] = object.0.as_slice() {
        return Some(if ident.quote_style.is_none() {
            ident.value.to_ascii_lowercase()
        } else {
            ident.value.clone()
        });
    }
    None
}

fn source_offset(sql: &str, location: Location) -> Result<usize> {
    let mut lines = sql.split_inclusive('\n');
    let preceding_bytes = lines
        .by_ref()
        .take((location.line - 1) as usize)
        .map(str::len)
        .sum::<usize>();
    lines
        .next()
        .and_then(|line| line.char_indices().nth((location.column - 1) as usize))
        .map(|(offset, _)| preceding_bytes + offset)
        .ok_or_else(|| Error::BadRequest("Could not locate the SQL statement".into()))
}

pub(crate) fn validate_sql(sql: &str) -> Result<String> {
    validate_select(sql, "events")
}

pub(crate) fn validate_transformation(sql: &str) -> Result<String> {
    validate_select(sql, "event")
}

fn validate_select(sql: &str, relation: &str) -> Result<String> {
    if sql.len() > MAX_SQL {
        return Err(Error::BadRequest(
            "SQL must be 12,000 bytes or fewer".into(),
        ));
    }
    let mut parser = Parser::new(&PostgreSqlDialect {})
        .try_with_sql(sql)
        .map_err(|error| Error::BadRequest(error.to_string()))?;
    let mut start = 0;
    while parser.consume_token(&Token::SemiColon) {
        let next = parser.peek_token_ref();
        if next.token == Token::EOF {
            return Err(Error::BadRequest("Enter one SELECT query".into()));
        }
        start = source_offset(sql, next.span.start)?;
    }
    let Statement::Query(query) = parser
        .parse_statement()
        .map_err(|error| Error::BadRequest(error.to_string()))?
    else {
        return Err(Error::BadRequest("Enter one SELECT query".into()));
    };
    let mut end = sql.len();
    if parser.peek_token_ref().token == Token::SemiColon {
        end = source_offset(sql, parser.peek_token_ref().span.start)?;
        while parser.consume_token(&Token::SemiColon) {}
    }
    if parser.peek_token_ref().token != Token::EOF {
        return Err(Error::BadRequest("Enter one SELECT query".into()));
    }
    let mut validator = Validator {
        relations: HashSet::from([relation.into()]),
    };
    if let ControlFlow::Break(reason) = query.visit(&mut validator) {
        return Err(Error::BadRequest(reason.into()));
    }
    // Keep the user's SQL inside the scope for events. Delimiters end
    // the standalone statement and cannot appear inside the enclosing subquery.
    Ok(format!(
        "SELECT * FROM (\n{}\n) AS widget_query",
        &sql[start..end]
    ))
}

struct Validator {
    relations: HashSet<String>,
}

fn select_expression(expr: &SetExpr) -> bool {
    match expr {
        SetExpr::Select(_) | SetExpr::Query(_) | SetExpr::Values(_) => true,
        SetExpr::SetOperation { left, right, .. } => {
            select_expression(left) && select_expression(right)
        }
        _ => false,
    }
}

impl Visitor for Validator {
    type Break = &'static str;

    fn pre_visit_query(&mut self, query: &SqlQuery) -> ControlFlow<Self::Break> {
        if !select_expression(&query.body)
            || !query.locks.is_empty()
            || query.for_clause.is_some()
            || query.settings.is_some()
            || !query.pipe_operators.is_empty()
        {
            return ControlFlow::Break("Only read-only SELECT queries are supported");
        }
        if let Some(with) = &query.with {
            if with.recursive {
                return ControlFlow::Break("Recursive queries are unavailable in widgets");
            }
            for cte in &with.cte_tables {
                let alias = cte.alias.name.value.to_ascii_lowercase();
                if alias.starts_with("pg_") || matches!(alias.as_str(), "event" | "events") {
                    return ControlFlow::Break("Use a different CTE name");
                }
                self.relations.insert(alias);
            }
        }
        ControlFlow::Continue(())
    }

    fn pre_visit_select(&mut self, select: &Select) -> ControlFlow<Self::Break> {
        if select.into.is_some() {
            return ControlFlow::Break("SELECT INTO is unavailable in widgets");
        }
        ControlFlow::Continue(())
    }

    fn pre_visit_relation(&mut self, relation: &ObjectName) -> ControlFlow<Self::Break> {
        if name(relation).is_some_and(|name| self.relations.contains(&name)) {
            ControlFlow::Continue(())
        } else {
            ControlFlow::Break("Query the events dataset")
        }
    }

    fn pre_visit_table_factor(&mut self, factor: &TableFactor) -> ControlFlow<Self::Break> {
        match factor {
            TableFactor::Table { args: None, .. }
            | TableFactor::Derived { .. }
            | TableFactor::NestedJoin { .. } => ControlFlow::Continue(()),
            _ => ControlFlow::Break("Table-valued functions are unavailable in widgets"),
        }
    }

    fn pre_visit_expr(&mut self, expr: &Expr) -> ControlFlow<Self::Break> {
        match expr {
            Expr::Function(function)
                if !name(&function.name).is_some_and(|name| {
                    matches!(
                        name.as_str(),
                        "avg"
                            | "count"
                            | "min"
                            | "max"
                            | "sum"
                            | "round"
                            | "abs"
                            | "ceil"
                            | "floor"
                            | "percentile_cont"
                            | "percentile_disc"
                            | "stddev"
                            | "variance"
                            | "date_trunc"
                            | "date_part"
                            | "to_timestamp"
                            | "to_char"
                            | "coalesce"
                            | "nullif"
                            | "greatest"
                            | "least"
                            | "lower"
                            | "upper"
                            | "length"
                            | "concat"
                            | "left"
                            | "right"
                            | "trim"
                            | "regexp_replace"
                            | "split_part"
                            | "jsonb_build_object"
                            | "jsonb_typeof"
                            | "jsonb_extract_path_text"
                            | "row_number"
                            | "rank"
                            | "dense_rank"
                            | "lag"
                            | "lead"
                            | "now"
                            | "bool_and"
                            | "bool_or"
                    )
                }) =>
            {
                ControlFlow::Break("This SQL function is unavailable in widgets")
            }
            Expr::BinaryOp {
                op: BinaryOperator::PGCustomBinaryOperator(_),
                ..
            } => ControlFlow::Break("Custom SQL operators are unavailable in widgets"),
            Expr::Cast {
                data_type: DataType::Custom(..),
                ..
            } => ControlFlow::Break("Custom SQL types are unavailable in widgets"),
            _ => ControlFlow::Continue(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{validate_sql, validate_transformation};

    #[test]
    fn validates_football_mess_transformation() {
        let sql = include_str!("../../../examples/football-mess-transformation.sql");
        assert!(validate_transformation(sql).is_ok());
        assert!(validate_transformation("SELECT attributes FROM events").is_err());
        assert!(
            validate_transformation("SELECT current_setting('game_growth.project_id')").is_err()
        );
    }

    #[test]
    fn preserves_query_source() {
        let query = "-- hour group\nselect date_trunc('hour', occurred_at, 'Asia/Kolkata') AS \"时刻\"\nfrom events -- keep this comment";
        assert_eq!(
            validate_sql(query).unwrap(),
            format!("SELECT * FROM (\n{query}\n) AS widget_query"),
        );
    }

    #[test]
    fn removes_statement_delimiters_without_editing_the_query() {
        let query = "select '时刻;' AS \"时刻\"";
        assert_eq!(
            validate_sql(&format!(";  {query}; -- trailing comment")).unwrap(),
            format!("SELECT * FROM (\n{query}\n) AS widget_query"),
        );
        assert!(validate_sql(&format!("{query}; SELECT 1")).is_err());
    }
}
