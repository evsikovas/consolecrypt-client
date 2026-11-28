use crate::{logs::LogDecoder, ContainerAction, DockerError, DockerIo, SharedConnector};
use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::{
    body::Incoming,
    header::{CONNECTION, CONTENT_TYPE, HOST, UPGRADE},
    Method, Request, Response, StatusCode,
};
use hyper_util::rt::TokioIo;
use serde::Serialize;
use serde_json::{json, Value};
use std::{collections::BTreeMap, fmt, time::Duration};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

mod image;
pub(crate) mod publish;
pub(crate) mod removal;
mod system;
mod telemetry;

const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_BODY: usize = 32 * 1024 * 1024;

#[derive(Debug, Clone, Serialize)]
pub struct EngineInfo {
    pub engine_version: String,
    pub api_version: String,
    pub os: String,
    pub arch: String,
    pub containers_running: u64,
    pub containers_total: u64,
    pub images: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct PortMapping {
    pub private_port: u16,
    pub public_port: Option<u16>,
    pub protocol: String,
    pub ip: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ContainerSummary {
    pub id: String,
    pub name: String,
    pub image: String,
    pub state: String,
    pub status: String,
    pub created: i64,
    pub ports: Vec<PortMapping>,
    pub compose_project: Option<String>,
    pub compose_service: Option<String>,
    /// Network name → container IP.
    pub networks: BTreeMap<String, String>,
    pub health: Option<String>,
}

/// A named volume and the containers that mount it.
#[derive(Debug, Clone, Serialize)]
pub struct VolumeSummary {
    pub identity: String,
    pub name: String,
    pub driver: String,
    pub mountpoint: String,
    pub scope: String,
    pub created_at: Option<String>,
    pub compose_project: Option<String>,
    /// Container names (running or not) that mount the volume.
    pub used_by: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct LogLine {
    pub stream: &'static str,
    pub text: String,
    pub timestamp: Option<String>,
}

/// What a non-interactive exec printed and how it ended.
#[derive(Default, Clone)]
pub struct ExecOutput {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    /// Exit code; None while the engine does not report one.
    pub exit_code: Option<i64>,
    /// Standard output was cut at the caller's limit.
    pub truncated: bool,
}

impl fmt::Debug for ExecOutput {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ExecOutput")
            .field("stdout_bytes", &self.stdout.len())
            .field("stderr_bytes", &self.stderr.len())
            .field("exit_code", &self.exit_code)
            .finish()
    }
}

/// An interactive exec: the hijacked stream carries terminal bytes both ways.
pub struct ExecSession {
    pub exec_id: String,
    pub io: DockerIo,
}

impl fmt::Debug for ExecSession {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ExecSession")
            .field("exec_id", &self.exec_id)
            .finish()
    }
}

#[derive(Debug, Clone)]
pub struct DockerClient {
    connector: SharedConnector,
}

/// Container ids and names only: no path or query characters.
fn checked(id: &str) -> Result<&str, DockerError> {
    checked_segment(id, 128)
}

fn checked_segment(id: &str, max_len: usize) -> Result<&str, DockerError> {
    let valid = !id.is_empty()
        && id.len() <= max_len
        && id.as_bytes()[0].is_ascii_alphanumeric()
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'));
    if valid {
        Ok(id)
    } else {
        Err(DockerError::InvalidRequest)
    }
}

fn volume_identity(obj: &Value) -> String {
    use std::fmt::Write;
    let mut result = String::with_capacity(64);
    for byte in removal::volume_fingerprint(obj) {
        let _ = write!(result, "{byte:02x}");
    }
    result
}

fn health(status: &str) -> Option<String> {
    if status.contains("(healthy)") {
        Some("healthy".into())
    } else if status.contains("(unhealthy)") {
        Some("unhealthy".into())
    } else if status.contains("health: starting") {
        Some("starting".into())
    } else {
        None
    }
}

impl DockerClient {
    /// Read all networks, including empty ones, without forwarding arbitrary driver options or labels.
    pub async fn networks(&self) -> Result<Vec<Value>, DockerError> {
        let list = self.json(Method::GET, "/networks", None).await?;
        let networks = list.as_array().ok_or(DockerError::Protocol)?;
        Ok(networks.iter().map(|net| {
            let ranges: Vec<_> = net["IPAM"]["Config"].as_array().into_iter().flatten()
                .map(|range| serde_json::json!({"subnet": range["Subnet"], "gateway": range["Gateway"]})).collect();
            serde_json::json!({"id":net["Id"], "name":net["Name"], "driver":net["Driver"], "scope":net["Scope"], "ranges":ranges})
        }).collect())
    }

    pub fn new(connector: SharedConnector) -> Self {
        Self { connector }
    }

    async fn send(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        upgrade: bool,
    ) -> Result<Response<Incoming>, DockerError> {
        self.send_with_registry_auth(method, path, body, upgrade, None)
            .await
    }

    async fn send_with_registry_auth(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        upgrade: bool,
        auth: Option<hyper::header::HeaderValue>,
    ) -> Result<Response<Incoming>, DockerError> {
        let io = self.connector.connect().await?;
        let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(io))
            .await
            .map_err(|_| DockerError::Connection)?;
        tokio::spawn(async move {
            let _ = connection.with_upgrades().await;
        });
        let mut request = Request::builder()
            .method(method)
            .uri(path)
            .header(HOST, "docker");
        if let Some(value) = auth {
            request = request.header("X-Registry-Auth", value);
        }
        if upgrade {
            request = request.header(CONNECTION, "Upgrade").header(UPGRADE, "tcp");
        }
        let body = match body {
            Some(value) => {
                request = request.header(CONTENT_TYPE, "application/json");
                Full::new(Bytes::from(value.to_string()))
            }
            None => Full::new(Bytes::new()),
        };
        let request = request
            .body(body)
            .map_err(|_| DockerError::InvalidRequest)?;
        let response = sender
            .send_request(request)
            .await
            .map_err(|_| DockerError::Connection)?;
        let status = response.status();
        if status.is_success() || status == StatusCode::SWITCHING_PROTOCOLS {
            return Ok(response);
        }
        let bytes = collect(response).await.unwrap_or_default();
        let message = serde_json::from_slice::<Value>(&bytes)
            .ok()
            .and_then(|value| value["message"].as_str().map(str::to_owned))
            .unwrap_or_default()
            .chars()
            .take(300)
            .collect();
        Err(match status {
            StatusCode::NOT_FOUND => DockerError::NotFound,
            _ => DockerError::Api {
                status: status.as_u16(),
                message,
            },
        })
    }

    async fn json(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
    ) -> Result<Value, DockerError> {
        let response = tokio::time::timeout(REQUEST_TIMEOUT, self.send(method, path, body, false))
            .await
            .map_err(|_| DockerError::Connection)??;
        let bytes = tokio::time::timeout(REQUEST_TIMEOUT, collect(response))
            .await
            .map_err(|_| DockerError::Connection)??;
        if bytes.is_empty() {
            return Ok(Value::Null);
        }
        serde_json::from_slice(&bytes).map_err(|_| DockerError::Protocol)
    }

    pub async fn info(&self) -> Result<EngineInfo, DockerError> {
        let version = self.json(Method::GET, "/version", None).await?;
        let info = self.json(Method::GET, "/info", None).await?;
        let text = |value: &Value, key: &str| value[key].as_str().unwrap_or_default().to_owned();
        Ok(EngineInfo {
            engine_version: text(&version, "Version"),
            api_version: text(&version, "ApiVersion"),
            os: text(&version, "Os"),
            arch: text(&version, "Arch"),
            containers_running: info["ContainersRunning"].as_u64().unwrap_or(0),
            containers_total: info["Containers"].as_u64().unwrap_or(0),
            images: info["Images"].as_u64().unwrap_or(0),
        })
    }

    pub async fn containers(&self, all: bool) -> Result<Vec<ContainerSummary>, DockerError> {
        let path = if all {
            "/containers/json?all=1"
        } else {
            "/containers/json"
        };
        let list = self.json(Method::GET, path, None).await?;
        let items = list.as_array().ok_or(DockerError::Protocol)?;
        Ok(items
            .iter()
            .map(|item| {
                let label = |key: &str| item["Labels"][key].as_str().map(str::to_owned);
                let status = item["Status"].as_str().unwrap_or_default().to_owned();
                let mut ports: Vec<PortMapping> = item["Ports"]
                    .as_array()
                    .map(|ports| {
                        ports
                            .iter()
                            .filter_map(|port| {
                                Some(PortMapping {
                                    private_port: u16::try_from(port["PrivatePort"].as_u64()?)
                                        .ok()?,
                                    public_port: port["PublicPort"]
                                        .as_u64()
                                        .and_then(|p| u16::try_from(p).ok()),
                                    protocol: port["Type"].as_str().unwrap_or("tcp").to_owned(),
                                    ip: port["IP"].as_str().map(str::to_owned),
                                })
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                // IPv4 and IPv6 bindings of one port read as one mapping.
                ports.sort_by_key(|port| (port.private_port, port.public_port, port.ip.clone()));
                ports.dedup_by(|a, b| {
                    a.private_port == b.private_port
                        && a.public_port == b.public_port
                        && a.protocol == b.protocol
                });
                let networks = item["NetworkSettings"]["Networks"]
                    .as_object()
                    .map(|networks| {
                        networks
                            .iter()
                            .filter_map(|(name, network)| {
                                let ip =
                                    network["IPAddress"].as_str().filter(|ip| !ip.is_empty())?;
                                Some((name.clone(), ip.to_owned()))
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                ContainerSummary {
                    id: item["Id"].as_str().unwrap_or_default().to_owned(),
                    name: item["Names"][0]
                        .as_str()
                        .unwrap_or_default()
                        .trim_start_matches('/')
                        .to_owned(),
                    image: item["Image"].as_str().unwrap_or_default().to_owned(),
                    state: item["State"].as_str().unwrap_or("unknown").to_owned(),
                    health: health(&status),
                    status,
                    created: item["Created"].as_i64().unwrap_or(0),
                    ports,
                    compose_project: label("com.docker.compose.project"),
                    compose_service: label("com.docker.compose.service"),
                    networks,
                }
            })
            .collect())
    }

    pub async fn remove_volume(&self, name: &str, identity: &str) -> Result<bool, DockerError> {
        let path = format!("/volumes/{}", checked_segment(name, 255)?);
        let current = match self.json(Method::GET, &path, None).await {
            Ok(volume) => volume,
            Err(DockerError::NotFound) => return Ok(true),
            Err(error) => return Err(error),
        };
        if current["Name"] != name || volume_identity(&current) != identity {
            return Err(DockerError::InvalidRequest);
        }
        match self.json(Method::DELETE, &path, None).await {
            Ok(_) | Err(DockerError::NotFound) => Ok(true),
            Err(DockerError::Api { status: 409, .. }) => Ok(false),
            Err(error) => Err(error),
        }
    }

    /// Volumes with the containers mounting them.
    pub async fn volumes(&self) -> Result<Vec<VolumeSummary>, DockerError> {
        let listed = self.json(Method::GET, "/volumes", None).await?;
        let containers = self
            .json(Method::GET, "/containers/json?all=1", None)
            .await?;
        let mut used: BTreeMap<String, Vec<String>> = BTreeMap::new();
        for container in containers.as_array().ok_or(DockerError::Protocol)? {
            let name = container["Names"][0]
                .as_str()
                .unwrap_or_default()
                .trim_start_matches('/')
                .to_owned();
            for mount in container["Mounts"].as_array().into_iter().flatten() {
                if let Some(volume) = mount["Name"].as_str().filter(|_| mount["Type"] == "volume") {
                    used.entry(volume.to_owned())
                        .or_default()
                        .push(name.clone());
                }
            }
        }
        let mut volumes: Vec<VolumeSummary> = listed["Volumes"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|volume| {
                let name = volume["Name"].as_str().unwrap_or_default().to_owned();
                let mut used_by = used.remove(&name).unwrap_or_default();
                used_by.sort();
                VolumeSummary {
                    identity: volume_identity(volume),
                    driver: volume["Driver"].as_str().unwrap_or_default().to_owned(),
                    mountpoint: volume["Mountpoint"].as_str().unwrap_or_default().to_owned(),
                    scope: volume["Scope"].as_str().unwrap_or_default().to_owned(),
                    created_at: volume["CreatedAt"].as_str().map(str::to_owned),
                    compose_project: volume["Labels"]["com.docker.compose.project"]
                        .as_str()
                        .map(str::to_owned),
                    used_by,
                    name,
                }
            })
            .collect();
        volumes.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(volumes)
    }

    /// The container's environment as configured, secrets included. Callers
    /// must have confirmed the vault passphrase first.
    pub async fn environment(&self, id: &str) -> Result<Vec<String>, DockerError> {
        let value = self
            .json(
                Method::GET,
                &format!("/containers/{}/json", checked(id)?),
                None,
            )
            .await?;
        Ok(value["Config"]["Env"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|entry| entry.as_str().map(str::to_owned))
            .collect())
    }

    /// Labels of every container (running or not) of one compose project,
    /// most recently created first.
    pub async fn compose_labels(
        &self,
        project: &str,
    ) -> Result<Vec<BTreeMap<String, String>>, DockerError> {
        if !crate::compose::valid_project_name(project) {
            return Err(DockerError::InvalidRequest);
        }
        let list = self
            .json(Method::GET, "/containers/json?all=1", None)
            .await?;
        let mut items: Vec<&Value> = list
            .as_array()
            .ok_or(DockerError::Protocol)?
            .iter()
            .filter(|item| item["Labels"][crate::compose::LABEL_PROJECT].as_str() == Some(project))
            .collect();
        items.sort_by_key(|item| std::cmp::Reverse(item["Created"].as_i64().unwrap_or(0)));
        Ok(items
            .into_iter()
            .map(|item| {
                item["Labels"]
                    .as_object()
                    .map(|labels| {
                        labels
                            .iter()
                            .filter(|(key, _)| key.starts_with("com.docker.compose."))
                            .filter_map(|(key, value)| {
                                Some((key.clone(), value.as_str()?.to_owned()))
                            })
                            .collect()
                    })
                    .unwrap_or_default()
            })
            .collect())
    }

    /// `docker inspect` with every secret hidden
    /// ([`crate::secrets::mask_inspect`]).
    pub async fn inspect(&self, id: &str) -> Result<Value, DockerError> {
        let mut value = self.inspect_unmasked(id).await?;
        crate::mask_inspect(&mut value);
        Ok(value)
    }

    /// `docker inspect` as the engine returns it, secrets included. Callers
    /// must have confirmed the vault passphrase first.
    pub async fn inspect_unmasked(&self, id: &str) -> Result<Value, DockerError> {
        self.json(
            Method::GET,
            &format!("/containers/{}/json", checked(id)?),
            None,
        )
        .await
    }

    pub async fn action(&self, id: &str, action: ContainerAction) -> Result<(), DockerError> {
        let id = checked(id)?;
        let (method, path) = match action {
            ContainerAction::Start => (Method::POST, format!("/containers/{id}/start")),
            ContainerAction::Stop => (Method::POST, format!("/containers/{id}/stop")),
            ContainerAction::Restart => (Method::POST, format!("/containers/{id}/restart")),
            ContainerAction::Pause => (Method::POST, format!("/containers/{id}/pause")),
            ContainerAction::Unpause => (Method::POST, format!("/containers/{id}/unpause")),
            ContainerAction::Kill => (Method::POST, format!("/containers/{id}/kill")),
            ContainerAction::Remove => (Method::DELETE, format!("/containers/{id}")),
        };
        // Stop and restart wait for the container's own stop timeout.
        let response = tokio::time::timeout(
            Duration::from_secs(90),
            self.send(method, &path, None, false),
        )
        .await
        .map_err(|_| DockerError::Connection)??;
        let _ = collect(response).await;
        Ok(())
    }

    /// Sends log lines in batches until the stream ends, `follow` is false and
    /// the tail was sent, or `cancel` fires.
    pub async fn logs(
        &self,
        id: &str,
        tail: u32,
        follow: bool,
        timestamps: bool,
        sink: mpsc::Sender<Vec<LogLine>>,
        cancel: CancellationToken,
    ) -> Result<(), DockerError> {
        let id = checked(id)?;
        let tty = self.inspect_unmasked(id).await?["Config"]["Tty"]
            .as_bool()
            .unwrap_or(false);
        let path = format!(
            "/containers/{id}/logs?stdout=1&stderr=1&tail={}&follow={}&timestamps={}",
            tail.clamp(1, 100_000),
            u8::from(follow),
            u8::from(timestamps)
        );
        let response = self.send(Method::GET, &path, None, false).await?;
        let mut body = response.into_body();
        let mut decoder = LogDecoder::new(!tty, timestamps);
        loop {
            let frame = tokio::select! {
                biased;
                _ = cancel.cancelled() => return Ok(()),
                frame = body.frame() => frame,
            };
            let mut lines = Vec::new();
            match frame {
                Some(Ok(frame)) => {
                    if let Some(data) = frame.data_ref() {
                        decoder.push(data, &mut lines);
                    }
                }
                Some(Err(_)) => return Err(DockerError::Connection),
                None => {
                    decoder.finish(&mut lines);
                    if !lines.is_empty() {
                        let _ = sink.send(lines).await;
                    }
                    return Ok(());
                }
            }
            if !lines.is_empty() && sink.send(lines).await.is_err() {
                return Ok(());
            }
        }
    }

    /// Starts an interactive TTY exec and returns its hijacked stream.
    pub async fn exec(
        &self,
        id: &str,
        command: &[String],
        cols: u16,
        rows: u16,
    ) -> Result<ExecSession, DockerError> {
        let id = checked(id)?;
        if command.is_empty() || command.len() > 64 {
            return Err(DockerError::InvalidRequest);
        }
        let created = self
            .json(
                Method::POST,
                &format!("/containers/{id}/exec"),
                Some(json!({
                    "AttachStdin": true,
                    "AttachStdout": true,
                    "AttachStderr": true,
                    "Tty": true,
                    "Cmd": command,
                    "Env": ["TERM=xterm-256color"],
                    "ConsoleSize": [rows, cols],
                })),
            )
            .await?;
        let exec_id = created["Id"]
            .as_str()
            .ok_or(DockerError::Protocol)?
            .to_owned();
        checked(&exec_id)?;
        let response = tokio::time::timeout(
            REQUEST_TIMEOUT,
            self.send(
                Method::POST,
                &format!("/exec/{exec_id}/start"),
                Some(json!({"Detach": false, "Tty": true})),
                true,
            ),
        )
        .await
        .map_err(|_| DockerError::Connection)??;
        let upgraded = hyper::upgrade::on(response)
            .await
            .map_err(|_| DockerError::Protocol)?;
        Ok(ExecSession {
            exec_id,
            io: Box::new(TokioIo::new(upgraded)),
        })
    }

    /// Runs `command` in the container without a terminal: writes `stdin`,
    /// closes it, and collects standard output (up to `stdout_limit` bytes)
    /// and error, then the exit code. Cancellation drops the stream.
    pub async fn exec_collect(
        &self,
        id: &str,
        command: &[String],
        stdin: &[u8],
        stdout_limit: usize,
        cancel: CancellationToken,
    ) -> Result<ExecOutput, DockerError> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let id = checked(id)?;
        if command.is_empty() || command.len() > 64 {
            return Err(DockerError::InvalidRequest);
        }
        let created = self
            .json(
                Method::POST,
                &format!("/containers/{id}/exec"),
                Some(json!({
                    "AttachStdin": true,
                    "AttachStdout": true,
                    "AttachStderr": true,
                    "Tty": false,
                    "Cmd": command,
                })),
            )
            .await?;
        let exec_id = created["Id"]
            .as_str()
            .ok_or(DockerError::Protocol)?
            .to_owned();
        checked(&exec_id)?;
        let response = tokio::time::timeout(
            REQUEST_TIMEOUT,
            self.send(
                Method::POST,
                &format!("/exec/{exec_id}/start"),
                Some(json!({"Detach": false, "Tty": false})),
                true,
            ),
        )
        .await
        .map_err(|_| DockerError::Connection)??;
        let upgraded = hyper::upgrade::on(response)
            .await
            .map_err(|_| DockerError::Protocol)?;
        let mut io = TokioIo::new(upgraded);
        let collect = async {
            io.write_all(stdin)
                .await
                .map_err(|_| DockerError::Connection)?;
            // Closing the write half ends the program's standard input.
            io.shutdown().await.map_err(|_| DockerError::Connection)?;
            let mut output = ExecOutput::default();
            let mut header = [0u8; 8];
            loop {
                match io.read_exact(&mut header).await {
                    Ok(_) => {}
                    Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => break,
                    Err(_) => return Err(DockerError::Connection),
                }
                let size =
                    u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
                if size > MAX_BODY {
                    return Err(DockerError::Protocol);
                }
                let mut frame = vec![0u8; size];
                io.read_exact(&mut frame)
                    .await
                    .map_err(|_| DockerError::Connection)?;
                match header[0] {
                    1 => {
                        let room = stdout_limit.saturating_sub(output.stdout.len());
                        if frame.len() > room {
                            output.truncated = true;
                        }
                        output
                            .stdout
                            .extend_from_slice(&frame[..frame.len().min(room)]);
                        if output.truncated {
                            break;
                        }
                    }
                    2 if output.stderr.len() < 64 * 1024 => output.stderr.extend_from_slice(&frame),
                    _ => {}
                }
            }
            Ok(output)
        };
        let mut output = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(DockerError::Connection),
            output = collect => output?,
        };
        drop(io);
        let inspected = self
            .json(Method::GET, &format!("/exec/{exec_id}/json"), None)
            .await?;
        output.exit_code = inspected["ExitCode"].as_i64();
        Ok(output)
    }

    pub async fn resize_exec(
        &self,
        exec_id: &str,
        cols: u16,
        rows: u16,
    ) -> Result<(), DockerError> {
        let path = format!(
            "/exec/{}/resize?h={}&w={}",
            checked(exec_id)?,
            rows.max(1),
            cols.max(1)
        );
        let response = self.send(Method::POST, &path, None, false).await?;
        let _ = collect(response).await;
        Ok(())
    }
}

async fn collect(response: Response<Incoming>) -> Result<Bytes, DockerError> {
    let mut body = response.into_body();
    let mut out = Vec::new();
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|_| DockerError::Connection)?;
        if let Some(data) = frame.data_ref() {
            if out.len() + data.len() > MAX_BODY {
                return Err(DockerError::Protocol);
            }
            out.extend_from_slice(data);
        }
    }
    Ok(Bytes::from(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_cannot_reach_other_paths() {
        assert!(checked("3f2a9c1d0e").is_ok());
        assert!(checked("shop-web-1").is_ok());
        for bad in ["", "../images", "a/b", "a?b", "-x", "a b"] {
            assert!(checked(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn health_comes_from_the_status_text() {
        assert_eq!(health("Up 3 hours (healthy)").as_deref(), Some("healthy"));
        assert_eq!(
            health("Up 2 seconds (health: starting)").as_deref(),
            Some("starting")
        );
        assert_eq!(health("Exited (0) 2 days ago"), None);
    }
}
