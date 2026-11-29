//! Desktop SQL Server sessions. A cancelled operation drops its leased client
//! even when the caller drops the entire future. Never replay a submitted batch.
use crate::{
    streaming::RowConsumer, transport::DbCredentials, DbCell, DbColumn, DbError, DbParameter,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use cc_models::database::{DbConnection, DbRoute, DbTlsMode};
use futures::StreamExt;
use mssql_rs::{AuthMethod, Client, ColumnValues, Config, EncryptionLevel, QueryItem, Row, ToSql};
use secrecy::{ExposeSecret, SecretString};
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;

pub(crate) struct Mssql {
    config: DbConnection,
    password: SecretString,
    client: Option<Client>,
    scope: CancellationToken,
    pub version: String,
}

impl Mssql {
    pub(crate) async fn connect(
        config: &DbConnection,
        credentials: &DbCredentials,
        scope: CancellationToken,
    ) -> Result<Self, DbError> {
        if !matches!(config.route, DbRoute::Direct)
            || config.auth.client_certificate.is_some()
            || config.tls.certificate_authority_pem.is_some()
            || !matches!(config.tls.mode, DbTlsMode::Verify | DbTlsMode::Require)
        {
            return Err(DbError::InvalidRequest);
        }
        let mut session = Self {
            password: credentials
                .password
                .clone()
                .ok_or(DbError::AuthenticationFailed)?,
            config: config.clone(),
            scope,
            client: None,
            version: String::new(),
        };
        let cancel = session.scope.child_token();
        let mut client = session.open(&cancel).await?;
        let check = async {
            let result = client.simple_query("SELECT 1 AS ok, CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')) AS version").await.map_err(classify)?;
            let rows = result.into_first_result();
            let row = rows.first().ok_or(DbError::QueryFailed)?;
            if row.try_get::<i32, _>(0).map_err(|_| DbError::QueryFailed)? != Some(1) {
                return Err(DbError::QueryFailed);
            }
            row.try_get::<&str, _>(1)
                .map_err(|_| DbError::QueryFailed)?
                .map(str::to_owned)
                .ok_or(DbError::QueryFailed)
        };
        session.version = session.bounded(&cancel, check).await?;
        session.client = Some(client);
        Ok(session)
    }

    async fn open(&self, cancel: &CancellationToken) -> Result<Client, DbError> {
        let mut conf = Config::new();
        conf.host(&self.config.host)
            .port(self.config.port)
            .application_name("ConsoleCrypt")
            .multi_subnet_failover(true)
            .encryption(EncryptionLevel::Required)
            .authentication(AuthMethod::sql_server(
                &self.config.username,
                self.password.expose_secret(),
            ));
        if !self.config.database.is_empty() {
            conf.database(&self.config.database);
        }
        if let Some(name) = &self.config.tls.server_name {
            conf.host_name_in_certificate(name);
        }
        if self.config.tls.mode == DbTlsMode::Require {
            conf.trust_cert();
        }
        tokio::select! {
            biased;
            _ = self.scope.cancelled() => Err(DbError::Cancelled),
            _ = cancel.cancelled() => Err(DbError::Cancelled),
            result = tokio::time::timeout(Duration::from_secs(self.config.limits.connect_timeout_seconds as u64), Client::connect(&conf)) => {
                let mut client = result.map_err(|_| DbError::Timeout)?.map_err(classify)?;
                if !client.inner_mut().is_encrypted() { return Err(DbError::TlsUnavailable); }
                Ok(client)
            }
        }
    }

    async fn bounded<T>(
        &self,
        cancel: &CancellationToken,
        future: impl std::future::Future<Output = Result<T, DbError>>,
    ) -> Result<T, DbError> {
        tokio::select! { biased;
            _ = self.scope.cancelled() => Err(DbError::Cancelled),
            _ = cancel.cancelled() => Err(DbError::Cancelled),
            result = tokio::time::timeout(Duration::from_secs(self.config.limits.statement_timeout_seconds as u64), future) => result.map_err(|_| DbError::Timeout)?,
        }
    }

    pub(crate) async fn query(
        &mut self,
        sql: &str,
        bindings: &[DbParameter],
        sink: &mut (dyn RowConsumer + Send),
        cancel: CancellationToken,
    ) -> Result<(), DbError> {
        let params = bindings
            .iter()
            .map(|p| parameter(&p.value))
            .collect::<Result<Vec<_>, _>>()?;
        let refs: Vec<&dyn ToSql> = params.iter().map(|p| p.as_ref() as &dyn ToSql).collect();
        let mut client = match self.client.take() {
            Some(c) if !c.is_connection_dead() => c,
            _ => self.open(&cancel).await?,
        };
        let start = Instant::now();
        let mut remaining =
            Duration::from_secs(self.config.limits.statement_timeout_seconds.into());
        let run = async {
            let mut stream = client.query_compat(sql, &refs);
            let mut metadata = false;
            // Charge time spent waiting for SQL Server, including the first response.
            // The user may leave the results paused between pages.
            loop {
                let before = Instant::now();
                let item = tokio::time::timeout(remaining, stream.next())
                    .await
                    .map_err(|_| DbError::Timeout)?;
                remaining = remaining.saturating_sub(before.elapsed());
                let Some(item) = item else { break };
                match item.map_err(classify)? {
                    QueryItem::Metadata(m) => {
                        if metadata {
                            sink.statement_done(start.elapsed().as_millis() as u64, None)
                                .await?;
                        }
                        let columns = m
                            .columns()
                            .iter()
                            .map(|c| DbColumn {
                                name: c.name().into(),
                                type_name: format!("{:?}", c.column_type()),
                                nullable: c.nullable(),
                                sensitive: crate::sensitive_column(c.name()),
                                primary_key: false,
                            })
                            .collect();
                        sink.start(columns, None).await?;
                        metadata = true;
                    }
                    QueryItem::Row(row) => {
                        let cells = (0..row.columns().len())
                            .map(|i| cell(&row, i))
                            .collect::<Result<Vec<_>, _>>()?;
                        if !sink.row(cells).await? {
                            sink.statement_done(start.elapsed().as_millis() as u64, None)
                                .await?;
                            return Ok(false);
                        }
                    }
                }
            }
            sink.statement_done(start.elapsed().as_millis() as u64, None)
                .await?;
            Ok(true)
        };
        let finished = tokio::select! {
            biased;
            _ = self.scope.cancelled() => return Err(DbError::Cancelled),
            _ = cancel.cancelled() => return Err(DbError::Cancelled),
            result = run => result?,
        };
        if finished {
            self.client = Some(client);
        }
        Ok(())
    }

    pub(crate) async fn browse(
        &mut self,
        parent: Option<&crate::DbObjectRef>,
        cursor: Option<&str>,
        cancel: CancellationToken,
    ) -> Result<crate::DbTreePage, DbError> {
        use crate::{DbObjectKind as K, DbObjectRef, DbTreeNode, DbTreePage};
        const PAGE: usize = 250;
        let offset = cursor
            .unwrap_or("0")
            .parse::<u32>()
            .map_err(|_| DbError::InvalidRequest)?;
        let mut bindings = Vec::new();
        let (sql, kind) = match parent {
            None => (
                "SELECT name FROM sys.databases \
                 WHERE state = 0 AND HAS_DBACCESS(name) = 1 ORDER BY name"
                    .to_owned(),
                K::Database,
            ),
            Some(object) => {
                let database = &object.database;
                if database.is_empty()
                    || database.encode_utf16().count() > 128
                    || database.contains('\0')
                {
                    return Err(DbError::InvalidRequest);
                }
                let db = format!("[{}]", database.replace(']', "]]"));
                let bind = |name: &str| DbParameter {
                    name: String::new(),
                    value: DbCell::Text(name.to_owned()),
                    type_hint: None,
                };
                match object.kind {
                    K::Database => (
                        format!("SELECT name FROM {db}.sys.schemas ORDER BY name"),
                        K::Schema,
                    ),
                    K::Schema => {
                        bindings.push(bind(&object.name));
                        let sql = format!(
                            "SELECT o.name, o.type FROM {db}.sys.objects AS o \
                             JOIN {db}.sys.schemas AS s ON s.schema_id = o.schema_id \
                             WHERE s.name = @P1 AND o.type IN ('U', 'V') ORDER BY o.name"
                        );
                        (sql, K::Table)
                    }
                    K::Table | K::View => {
                        bindings.push(bind(
                            object.schema.as_deref().ok_or(DbError::InvalidRequest)?,
                        ));
                        bindings.push(bind(&object.name));
                        let sql = format!(
                            "SELECT c.name, t.name, c.is_nullable FROM {db}.sys.columns AS c \
                             JOIN {db}.sys.objects AS o ON o.object_id = c.object_id \
                             JOIN {db}.sys.schemas AS s ON s.schema_id = o.schema_id \
                             JOIN {db}.sys.types AS t ON t.user_type_id = c.user_type_id \
                             WHERE s.name = @P1 AND o.name = @P2 ORDER BY c.column_id"
                        );
                        (sql, K::Column)
                    }
                    _ => {
                        return Ok(DbTreePage {
                            nodes: Vec::new(),
                            next_cursor: None,
                        })
                    }
                }
            }
        };
        let sql = format!(
            "{sql} OFFSET {offset} ROWS FETCH NEXT {} ROWS ONLY",
            PAGE + 1
        );
        let mut sink = crate::session::Collect::default();
        self.query(&sql, &bindings, &mut sink, cancel).await?;
        let next_cursor = if sink.rows.len() > PAGE {
            sink.rows.truncate(PAGE);
            Some(
                offset
                    .checked_add(PAGE as u32)
                    .ok_or(DbError::ResultLimit)?
                    .to_string(),
            )
        } else {
            None
        };
        let mut nodes = Vec::with_capacity(sink.rows.len());
        for row in sink.rows {
            let name = row.first().ok_or(DbError::QueryFailed)?.clone();
            let kind = if kind == K::Table && row.get(1).is_some_and(|t| t.trim() == "V") {
                K::View
            } else {
                kind
            };
            let schema = parent.and_then(|p| {
                if p.kind == K::Schema {
                    Some(p.name.clone())
                } else {
                    p.schema.clone()
                }
            });
            nodes.push(DbTreeNode {
                reference: DbObjectRef {
                    database: parent.map_or_else(|| name.clone(), |p| p.database.clone()),
                    schema,
                    kind,
                    name,
                    parent_name: parent.filter(|_| kind == K::Column).map(|p| p.name.clone()),
                },
                has_children: kind != K::Column,
                detail: row.get(1).filter(|_| kind == K::Column).cloned(),
                nullable: row.get(2).map(|s| s == "true"),
                default_value: None,
                primary_key: false,
                foreign_key: None,
            });
        }
        Ok(DbTreePage { nodes, next_cursor })
    }
}

fn classify(err: mssql_rs::Error) -> DbError {
    use mssql_tds::error::Error as Tds;
    match err {
        mssql_rs::Error::Tds(Tds::SqlServerError { diagnostics })
            if diagnostics
                .errors
                .iter()
                .any(|e| matches!(e.number, 18452 | 18456 | 18470 | 18486 | 18487 | 18488)) =>
        {
            DbError::AuthenticationFailed
        }
        mssql_rs::Error::Tds(
            Tds::TlsError(_)
            | Tds::TlsHandshakeError { .. }
            | Tds::CertificateMismatch
            | Tds::CertificateExpired
            | Tds::NoServerCertificate,
        ) => DbError::TlsFailed,
        mssql_rs::Error::Tds(Tds::TimeoutError(_)) => DbError::Timeout,
        mssql_rs::Error::Tds(Tds::OperationCancelledError(_)) => DbError::Cancelled,
        mssql_rs::Error::Tds(Tds::Io(_) | Tds::ConnectionClosed(_) | Tds::ConnectionError(_)) => {
            DbError::ConnectionFailed
        }
        _ => DbError::QueryFailed,
    }
}

fn parameter(cell: &DbCell) -> Result<Box<dyn ToSql + Send + Sync>, DbError> {
    Ok(match cell {
        DbCell::Null => Box::new(None::<String>),
        DbCell::Bool(v) => Box::new(*v),
        DbCell::Int(v) => Box::new(v.parse::<i64>().map_err(|_| DbError::InvalidRequest)?),
        DbCell::Float(v) => Box::new(v.parse::<f64>().map_err(|_| DbError::InvalidRequest)?),
        DbCell::Binary(v) => Box::new(STANDARD.decode(v).map_err(|_| DbError::InvalidRequest)?),
        DbCell::Uint(v)
        | DbCell::Decimal(v)
        | DbCell::Json(v)
        | DbCell::Text(v)
        | DbCell::Date(v)
        | DbCell::Time(v)
        | DbCell::Timestamp(v) => Box::new(v.clone()),
    })
}

fn cell(row: &Row, index: usize) -> Result<DbCell, DbError> {
    use ColumnValues as V;
    let text = || {
        row.try_get::<&str, _>(index)
            .map_err(|_| DbError::QueryFailed)?
            .map(str::to_owned)
            .ok_or(DbError::QueryFailed)
    };
    Ok(match row.raw_value(index).ok_or(DbError::QueryFailed)? {
        V::Null => DbCell::Null,
        V::Bit(v) => DbCell::Bool(*v),
        V::TinyInt(v) => DbCell::Uint(v.to_string()),
        V::SmallInt(v) => DbCell::Int(v.to_string()),
        V::Int(v) => DbCell::Int(v.to_string()),
        V::BigInt(v) => DbCell::Int(v.to_string()),
        V::Real(v) => DbCell::Float(v.to_string()),
        V::Float(v) => DbCell::Float(v.to_string()),
        V::Numeric(v) | V::Decimal(v) => {
            DbCell::Decimal(decimal(v.is_positive, v.magnitude(), v.scale))
        }
        V::SmallMoney(v) => {
            DbCell::Decimal(decimal(v.int_val >= 0, v.int_val.unsigned_abs().into(), 4))
        }
        V::Money(v) => {
            let n = ((v.msb_part as i64) << 32) | i64::from(v.lsb_part as u32);
            DbCell::Decimal(decimal(n >= 0, n.unsigned_abs().into(), 4))
        }
        V::String(_) => DbCell::Text(text()?),
        V::Xml(v) => DbCell::Text(v.as_string()),
        V::Json(v) => DbCell::Json(v.as_string()),
        V::Uuid(v) => DbCell::Text(v.to_string()),
        V::Bytes(v) => DbCell::Binary(STANDARD.encode(v)),
        V::Date(_) => DbCell::Date(
            row.try_get::<chrono::NaiveDate, _>(index)
                .map_err(|_| DbError::QueryFailed)?
                .ok_or(DbError::QueryFailed)?
                .to_string(),
        ),
        V::Time(_) => DbCell::Time(
            row.try_get::<chrono::NaiveTime, _>(index)
                .map_err(|_| DbError::QueryFailed)?
                .ok_or(DbError::QueryFailed)?
                .to_string(),
        ),
        V::DateTime(_) | V::SmallDateTime(_) | V::DateTime2(_) => DbCell::Timestamp(
            row.try_get::<chrono::NaiveDateTime, _>(index)
                .map_err(|_| DbError::QueryFailed)?
                .ok_or(DbError::QueryFailed)?
                .to_string(),
        ),
        V::DateTimeOffset(_) => DbCell::Timestamp(
            row.try_get::<chrono::DateTime<chrono::FixedOffset>, _>(index)
                .map_err(|_| DbError::QueryFailed)?
                .ok_or(DbError::QueryFailed)?
                .to_rfc3339(),
        ),
        V::Vector(_) => return Err(DbError::QueryFailed),
    })
}

fn decimal(positive: bool, magnitude: u128, scale: u8) -> String {
    let mut digits = format!("{:0width$}", magnitude, width = usize::from(scale) + 1);
    if scale > 0 {
        digits.insert(digits.len() - usize::from(scale), '.');
    }
    if !positive && magnitude != 0 {
        digits.insert(0, '-');
    }
    digits
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::Collect;
    use cc_models::database::DbEngine;

    #[test]
    fn decimal_38_retains_scale_and_sign() {
        assert_eq!(decimal(false, 12, 5), "-0.00012");
        assert_eq!(decimal(true, 10_u128.pow(38) - 1, 0), "9".repeat(38));
    }

    #[tokio::test]
    #[ignore = "requires disposable SQL Server on CC_SQLSERVER_PORT with CC_SQLSERVER_PASSWORD"]
    async fn live_server_checks_auth_tls_timeouts_cancel_and_new_socket() {
        let port = std::env::var("CC_SQLSERVER_PORT").unwrap().parse().unwrap();
        let password = std::env::var("CC_SQLSERVER_PASSWORD").unwrap();
        let mut conn = DbConnection::new("test", "localhost", DbEngine::Mssql);
        conn.username = "sa".into();
        conn.port = port;
        conn.tls.mode = DbTlsMode::Require;
        conn.limits.connect_timeout_seconds = 8;
        conn.limits.statement_timeout_seconds = 1;
        let credentials = DbCredentials {
            password: Some(password.into()),
            client_key_pem: None,
        };
        let scope = CancellationToken::new();
        let mut db = Mssql::connect(&conn, &credentials, scope.clone())
            .await
            .unwrap();
        assert!(!db.version.is_empty());
        let original = &mut Collect::default();
        db.query("SELECT @@SPID", &[], original, scope.child_token())
            .await
            .unwrap();
        let timed = db
            .query(
                "WAITFOR DELAY '00:00:10'; SELECT 123",
                &[],
                &mut Collect::default(),
                scope.child_token(),
            )
            .await;
        assert_eq!(timed, Err(DbError::Timeout));
        assert!(db.client.is_none());
        let cancel = scope.child_token();
        let watch = cancel.clone();
        let mut sink = Collect::default();
        let (cancelled, ()) = tokio::join!(
            db.query("WAITFOR DELAY '00:00:10'", &[], &mut sink, cancel),
            async move {
                tokio::time::sleep(Duration::from_millis(150)).await;
                watch.cancel();
            }
        );
        assert_eq!(cancelled, Err(DbError::Cancelled));
        assert!(db.client.is_none());
        let mut fresh = Collect::default();
        db.query(
            "SELECT CAST('12345678901234567890123456789012345678' AS decimal(38,0)), N'Привет'",
            &[],
            &mut fresh,
            scope.child_token(),
        )
        .await
        .unwrap();
        assert_eq!(
            fresh.rows[0],
            ["12345678901234567890123456789012345678", "Привет"]
        );
        let root = db.browse(None, None, scope.child_token()).await.unwrap();
        let master = root
            .nodes
            .iter()
            .find(|n| n.reference.name == "master")
            .unwrap();
        let schemas = db
            .browse(Some(&master.reference), None, scope.child_token())
            .await
            .unwrap();
        assert!(schemas.nodes.iter().any(|n| n.reference.name == "dbo"));
        let tempdb = root
            .nodes
            .iter()
            .find(|n| n.reference.name == "tempdb")
            .unwrap();
        let db_schemas = db
            .browse(Some(&tempdb.reference), None, scope.child_token())
            .await
            .unwrap();
        let dbo = db_schemas
            .nodes
            .iter()
            .find(|n| n.reference.name == "dbo")
            .unwrap();
        // A global temporary table is visible to the catalog and disappears with this socket.
        let name = format!("##cc_mssql_{}", uuid::Uuid::new_v4().simple());
        db.query(
            &format!("CREATE TABLE [{name}] (key_id int NOT NULL, label nvarchar(10) NULL)"),
            &[],
            &mut Collect::default(),
            scope.child_token(),
        )
        .await
        .unwrap();
        let tables = db
            .browse(Some(&dbo.reference), None, scope.child_token())
            .await
            .unwrap();
        let table = tables
            .nodes
            .iter()
            .find(|n| n.reference.name == name)
            .unwrap();
        let columns = db
            .browse(Some(&table.reference), None, scope.child_token())
            .await
            .unwrap();
        assert_eq!(columns.nodes.len(), 2);
        assert_eq!(columns.nodes[0].reference.name, "key_id");
        assert_eq!(columns.nodes[0].nullable, Some(false));
        assert_eq!(columns.nodes[1].nullable, Some(true));
        assert_eq!(
            db.query(
                "SELECT 1 / 0",
                &[],
                &mut Collect::default(),
                scope.child_token()
            )
            .await,
            Err(DbError::QueryFailed)
        );
        scope.cancel();
        assert_eq!(
            db.query(
                "SELECT 1",
                &[],
                &mut Collect::default(),
                CancellationToken::new()
            )
            .await,
            Err(DbError::Cancelled)
        );
        let scope = CancellationToken::new();
        let wrong = DbCredentials {
            password: Some("not-the-fixture-password".to_string().into()),
            client_key_pem: None,
        };
        assert_eq!(
            Mssql::connect(&conn, &wrong, scope.clone()).await.err(),
            Some(DbError::AuthenticationFailed)
        );
        // Drive the same guarded, paged stream that backs the query editor.
        conn.limits.max_rows = 1;
        let session = std::sync::Arc::new(
            crate::DbSession::open(
                "live".into(),
                &conn,
                &credentials,
                std::sync::Arc::new(crate::transport::DirectConnector),
                false,
            )
            .await
            .unwrap(),
        );
        let prepared = crate::parser::editor::prepare_query(
            cc_models::database::DbEngine::Mssql,
            "SELECT TOP (1) {{label}} AS label UNION ALL SELECT N'two' AS label;",
            crate::parser::editor::QueryScope::Current,
            0,
            0,
        )
        .unwrap();
        assert_eq!(prepared.parameter_names, ["label"]);
        let request = crate::DbQueryRequest {
            text: prepared.text,
            parameters: vec![DbParameter {
                name: "label".into(),
                value: DbCell::Text("one".into()),
                type_hint: None,
            }],
            approval_ticket: None,
        };
        let mut stream = session.execute(&request).unwrap();
        let mut values = Vec::new();
        let mut paused = false;
        tokio::time::timeout(Duration::from_secs(8), async {
            while let Some(event) = stream.events.recv().await {
                match event {
                    crate::DbQueryEvent::Rows { rows, .. } => values.extend(rows),
                    crate::DbQueryEvent::Paused { .. } => {
                        assert!(!paused);
                        paused = true;
                        tokio::time::sleep(Duration::from_millis(1200)).await;
                        stream.control().load_more(5).unwrap();
                    }
                    crate::DbQueryEvent::Done => break,
                    crate::DbQueryEvent::Error { code, .. } => panic!("query failed: {code}"),
                    _ => {}
                }
            }
        })
        .await
        .unwrap();
        assert!(paused);
        assert_eq!(
            values,
            [
                vec![DbCell::Text("one".into())],
                vec![DbCell::Text("two".into())]
            ]
        );
        session.close();
        assert!(session.execute(&request).is_err());

        conn.tls.mode = DbTlsMode::Verify;
        assert_eq!(
            Mssql::connect(&conn, &credentials, scope).await.err(),
            Some(DbError::TlsFailed)
        );
    }
}
