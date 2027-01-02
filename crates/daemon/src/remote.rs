//! Opt-in LAN / Tailscale remote companion bridge for Wrec Mobile.
//!
//! Dormant by default (`enabled: false` in `~/.wrec/remote.json`): zero open ports,
//! zero threads, zero Bonjour advertisements until the user explicitly enables it
//! via `wrec remote enable` or `wrec remote pair`.
//!
//! Uses stdlib-only HTTP/1.1 on a single port (default `:7420`) with:
//! - One-time expiring pairing code (`POST /pair`) -> issues 256-bit bearer token
//! - Constant-time SHA-256 hashed per-device bearer token auth (individually revocable)
//! - `POST /rpc` -> executes exact `IpcRequest` / `IpcResponse` protocol
//! - `GET /watch[?job_id=<id>]` -> streaming `application/x-ndjson` `WatchEvent`s
//! - `GET /clips` -> recent clips list
//! - `GET /clips/<id>` -> HTTP `Range:` (`206 Partial Content`) disk streaming
//! - `PUT /clips?filename=<name>` -> push iPhone `.mov` directly into Mac Movies folder

use crate::{
    coordinator::{lock_state, SharedCoordinator},
    runtime::RecordingRuntime,
    server::handle_request,
};
use control::{
    now_ms, remote_config_path, AgentError, IpcRequest, PairedDeviceSummary, PairingInfo,
    RemoteStatus,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write},
    net::{TcpListener, TcpStream},
    path::Path,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex,
    },
    thread,
    time::Duration,
};
use wrec_channel::Channel;

pub const DEFAULT_REMOTE_PORT: u16 = 7420;
const PAIRING_TTL_MS: u64 = 5 * 60 * 1000;
const STREAM_CHUNK_BYTES: usize = 64 * 1024;
const MAX_UPLOAD_BYTES: u64 = 4 * 1024 * 1024 * 1024; // 4 GiB safety cap

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredDevice {
    id: String,
    name: String,
    token_sha256: String,
    paired_at_ms: u64,
    last_seen_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RemoteDiskConfig {
    enabled: bool,
    port: u16,
    #[serde(default)]
    devices: Vec<StoredDevice>,
}

impl Default for RemoteDiskConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            port: DEFAULT_REMOTE_PORT,
            devices: Vec::new(),
        }
    }
}

#[derive(Debug, Clone)]
struct PendingPair {
    code_sha256: String,
    expires_at_ms: u64,
}

struct RemoteInner {
    config: RemoteDiskConfig,
    pending_pair: Option<PendingPair>,
    listening: bool,
    bound_port: u16,
    stop_flag: Option<Arc<AtomicBool>>,
    bonjour_child: Option<Child>,
}

#[derive(Clone)]
pub struct RemoteManager {
    inner: Arc<Mutex<RemoteInner>>,
}

impl RemoteManager {
    pub fn load() -> Self {
        let config = load_disk_config();
        let port = config.port;
        Self {
            inner: Arc::new(Mutex::new(RemoteInner {
                config,
                pending_pair: None,
                listening: false,
                bound_port: port,
                stop_flag: None,
                bonjour_child: None,
            })),
        }
    }

    pub fn start_if_enabled<R: RecordingRuntime + 'static>(
        &self,
        coordinator: SharedCoordinator<R>,
    ) {
        let enabled = self.inner.lock().map(|g| g.config.enabled).unwrap_or(false);
        if enabled {
            if let Err(err) = self.ensure_listener_running(coordinator, None) {
                tracing::warn!("remote bridge failed to auto-start: {}", err.message);
            }
        }
    }

    pub fn shutdown(&self) {
        if let Ok(mut guard) = self.inner.lock() {
            if let Some(flag) = guard.stop_flag.take() {
                flag.store(true, Ordering::SeqCst);
            }
            if let Some(mut child) = guard.bonjour_child.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
            guard.listening = false;
        }
    }

    pub fn status(&self) -> RemoteStatus {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let port = if guard.listening {
            guard.bound_port
        } else {
            guard.config.port
        };
        RemoteStatus {
            enabled: guard.config.enabled,
            listening: guard.listening,
            port,
            host_name: local_host_name(),
            lan_ip: detect_lan_ip(),
            tailscale_ip: detect_tailscale_ip(),
            paired_devices: guard
                .config
                .devices
                .iter()
                .map(|d| PairedDeviceSummary {
                    id: d.id.clone(),
                    name: d.name.clone(),
                    paired_at_ms: d.paired_at_ms,
                    last_seen_ms: d.last_seen_ms,
                })
                .collect(),
        }
    }

    pub fn enable<R: RecordingRuntime + 'static>(
        &self,
        coordinator: SharedCoordinator<R>,
        port_override: Option<u16>,
    ) -> Result<RemoteStatus, AgentError> {
        {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.config.enabled = true;
            if let Some(p) = port_override {
                guard.config.port = p;
            }
            save_disk_config(&guard.config)?;
        }
        self.ensure_listener_running(coordinator, port_override)?;
        Ok(self.status())
    }

    pub fn disable(&self) -> Result<RemoteStatus, AgentError> {
        {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.config.enabled = false;
            guard.pending_pair = None;
            if let Some(flag) = guard.stop_flag.take() {
                flag.store(true, Ordering::SeqCst);
            }
            if let Some(mut child) = guard.bonjour_child.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
            guard.listening = false;
            save_disk_config(&guard.config)?;
        }
        Ok(self.status())
    }

    pub fn begin_pair<R: RecordingRuntime + 'static>(
        &self,
        coordinator: SharedCoordinator<R>,
        port_override: Option<u16>,
    ) -> Result<PairingInfo, AgentError> {
        self.enable(coordinator, port_override)?;
        let raw_code = random_pairing_code()?;
        let expires_at_ms = now_ms().saturating_add(PAIRING_TTL_MS);
        let port = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.pending_pair = Some(PendingPair {
                code_sha256: sha256_hex(raw_code.as_bytes()),
                expires_at_ms,
            });
            guard.bound_port
        };
        let host_name = local_host_name();
        let lan_ip = detect_lan_ip();
        let tailscale_ip = detect_tailscale_ip();
        let mut params = vec![
            format!("code={raw_code}"),
            format!("port={port}"),
            format!("host={}", url_encode(&host_name)),
        ];
        if let Some(ref ip) = lan_ip {
            params.push(format!("lan={ip}"));
        }
        if let Some(ref ts) = tailscale_ip {
            params.push(format!("ts={ts}"));
        }
        let pair_uri = format!("wrec://pair?{}", params.join("&"));
        Ok(PairingInfo {
            code: raw_code,
            expires_at_ms,
            port,
            host_name,
            lan_ip,
            tailscale_ip,
            pair_uri,
        })
    }

    pub fn revoke(&self, device_id: &str) -> Result<RemoteStatus, AgentError> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let before = guard.config.devices.len();
        guard.config.devices.retain(|d| d.id != device_id);
        if guard.config.devices.len() == before {
            return Err(AgentError {
                code: "device_not_found".into(),
                message: format!("No paired device found with id `{device_id}`."),
                recoverable: true,
                next: "Run `wrec remote status --json` to list paired device ids.".into(),
            });
        }
        save_disk_config(&guard.config)?;
        drop(guard);
        Ok(self.status())
    }

    fn ensure_listener_running<R: RecordingRuntime + 'static>(
        &self,
        coordinator: SharedCoordinator<R>,
        port_override: Option<u16>,
    ) -> Result<(), AgentError> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if guard.listening && port_override.map_or(true, |p| p == guard.bound_port) {
            return Ok(());
        }
        if let Some(flag) = guard.stop_flag.take() {
            flag.store(true, Ordering::SeqCst);
        }
        if let Some(mut child) = guard.bonjour_child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }

        let desired_port = port_override.unwrap_or(guard.config.port);
        let listener = TcpListener::bind(("0.0.0.0", desired_port)).map_err(|err| AgentError {
            code: "remote_bind_failed".into(),
            message: format!("Could not bind remote companion port {desired_port}: {err}"),
            recoverable: true,
            next: "Choose another port with `wrec remote enable --port <port>`.".into(),
        })?;
        let bound_port = listener
            .local_addr()
            .map(|a| a.port())
            .unwrap_or(desired_port);
        listener.set_nonblocking(true).map_err(|err| AgentError {
            code: "remote_socket_config_failed".into(),
            message: format!("Could not configure remote listener: {err}"),
            recoverable: true,
            next: "Restart the daemon and retry.".into(),
        })?;

        let stop_flag = Arc::new(AtomicBool::new(false));
        guard.listening = true;
        guard.bound_port = bound_port;
        guard.stop_flag = Some(stop_flag.clone());
        guard.bonjour_child = spawn_bonjour_advertisement(bound_port);

        let manager = self.clone();
        thread::spawn(move || {
            tracing::info!("remote companion listening on 0.0.0.0:{bound_port}");
            while !stop_flag.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((stream, _peer)) => {
                        let mgr = manager.clone();
                        let coord = coordinator.clone();
                        thread::spawn(move || handle_http_connection(stream, mgr, coord));
                    }
                    Err(err) if err.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(50));
                    }
                    Err(err) => {
                        tracing::warn!("remote accept failed: {err}");
                        thread::sleep(Duration::from_millis(100));
                    }
                }
            }
            tracing::info!("remote companion listener stopped");
        });

        Ok(())
    }

    fn complete_pairing(&self, code: &str, device_name: &str) -> Result<(String, String), String> {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(pending) = guard.pending_pair.clone() else {
            return Err("no active pairing session on this Mac; run `wrec remote pair`".into());
        };
        if now_ms() > pending.expires_at_ms {
            guard.pending_pair = None;
            return Err("pairing code expired; run `wrec remote pair` again".into());
        }
        let provided_hash = sha256_hex(code.trim().as_bytes());
        if !constant_time_eq(provided_hash.as_bytes(), pending.code_sha256.as_bytes()) {
            return Err("invalid pairing code".into());
        }
        guard.pending_pair = None;

        let token = random_hex_bytes(32).map_err(|e| e.message)?;
        let device_id = format!("dev-{}", random_hex_bytes(6).map_err(|e| e.message)?);
        let clean_name = if device_name.trim().is_empty() {
            "iPhone".to_string()
        } else {
            device_name.trim().chars().take(64).collect()
        };
        let now = now_ms();
        guard.config.devices.push(StoredDevice {
            id: device_id.clone(),
            name: clean_name,
            token_sha256: sha256_hex(token.as_bytes()),
            paired_at_ms: now,
            last_seen_ms: Some(now),
        });
        let _ = save_disk_config(&guard.config);
        Ok((device_id, token))
    }

    fn authorize_bearer(&self, auth_header: Option<&str>) -> bool {
        let Some(raw) = auth_header else {
            return false;
        };
        let Some(token) = raw.strip_prefix("Bearer ").map(str::trim) else {
            return false;
        };
        if token.is_empty() {
            return false;
        }
        let hash = sha256_hex(token.as_bytes());
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        for dev in &mut guard.config.devices {
            if constant_time_eq(hash.as_bytes(), dev.token_sha256.as_bytes()) {
                dev.last_seen_ms = Some(now_ms());
                return true;
            }
        }
        false
    }
}

fn handle_http_connection<R: RecordingRuntime>(
    stream: TcpStream,
    manager: RemoteManager,
    coordinator: SharedCoordinator<R>,
) {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));

    let Ok(read_clone) = stream.try_clone() else {
        return;
    };
    let mut reader = BufReader::new(read_clone);
    let mut request_line = String::new();
    if reader.read_line(&mut request_line).unwrap_or(0) == 0 {
        return;
    }
    let parts: Vec<&str> = request_line.split_whitespace().collect();
    if parts.len() < 2 {
        let _ = send_json(
            stream,
            400,
            "Bad Request",
            &json!({ "error": "malformed request" }),
        );
        return;
    }
    let method = parts[0];
    let target = parts[1];
    let (path, query) = target.split_once('?').unwrap_or((target, ""));

    let mut content_length: u64 = 0;
    let mut auth_header: Option<String> = None;
    let mut range_header: Option<String> = None;

    loop {
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) => break,
            Ok(_) => {
                let trimmed = line.trim_end_matches(['\r', '\n']);
                if trimmed.is_empty() {
                    break;
                }
                if let Some((k, v)) = trimmed.split_once(':') {
                    let key = k.trim().to_ascii_lowercase();
                    let val = v.trim();
                    match key.as_str() {
                        "content-length" => {
                            content_length = val.parse::<u64>().unwrap_or(0);
                        }
                        "authorization" => auth_header = Some(val.to_string()),
                        "range" => range_header = Some(val.to_string()),
                        _ => {}
                    }
                }
            }
            Err(_) => return,
        }
    }

    // Public unauthenticated endpoints: health + 1-time QR pairing.
    if method == "GET" && path == "/health" {
        let _ = send_json(
            stream,
            200,
            "OK",
            &json!({
                "ok": true,
                "host_name": local_host_name(),
                "channel": Channel::current(),
                "daemon_version": env!("CARGO_PKG_VERSION"),
            }),
        );
        return;
    }

    if method == "POST" && path == "/pair" {
        let body = match read_bounded_body(&mut reader, content_length, 16 * 1024) {
            Ok(b) => b,
            Err(msg) => {
                let _ = send_json(
                    stream,
                    400,
                    "Bad Request",
                    &json!({ "ok": false, "error": msg }),
                );
                return;
            }
        };
        let parsed: Value = match serde_json::from_slice(&body) {
            Ok(v) => v,
            Err(e) => {
                let _ = send_json(
                    stream,
                    400,
                    "Bad Request",
                    &json!({ "ok": false, "error": format!("invalid json: {e}") }),
                );
                return;
            }
        };
        let code = parsed.get("code").and_then(Value::as_str).unwrap_or("");
        let device_name = parsed
            .get("device_name")
            .and_then(Value::as_str)
            .unwrap_or("iPhone");
        match manager.complete_pairing(code, device_name) {
            Ok((device_id, token)) => {
                let _ = send_json(
                    stream,
                    200,
                    "OK",
                    &json!({
                        "ok": true,
                        "device_id": device_id,
                        "token": token,
                        "host_name": local_host_name(),
                        "channel": Channel::current(),
                    }),
                );
            }
            Err(msg) => {
                let _ = send_json(
                    stream,
                    401,
                    "Unauthorized",
                    &json!({ "ok": false, "error": msg }),
                );
            }
        }
        return;
    }

    // All remaining routes require a valid paired device bearer token.
    if !manager.authorize_bearer(auth_header.as_deref()) {
        let _ = send_json(
            stream,
            401,
            "Unauthorized",
            &json!({ "ok": false, "error": "unauthorized; pair this device via `wrec remote pair`" }),
        );
        return;
    }

    match (method, path) {
        ("POST", "/rpc") => {
            let body = match read_bounded_body(&mut reader, content_length, 256 * 1024) {
                Ok(b) => b,
                Err(msg) => {
                    let _ = send_json(
                        stream,
                        400,
                        "Bad Request",
                        &json!({ "ok": false, "error": msg }),
                    );
                    return;
                }
            };
            let req: IpcRequest = match serde_json::from_slice(&body) {
                Ok(r) => r,
                Err(e) => {
                    let _ = send_json(
                        stream,
                        400,
                        "Bad Request",
                        &json!({ "ok": false, "error": format!("invalid rpc json: {e}") }),
                    );
                    return;
                }
            };
            let resp = handle_request(req, coordinator);
            let _ = send_json(stream, 200, "OK", &resp);
        }
        ("GET", "/watch") => {
            let filter_job_id = query_param(query, "job_id").and_then(|v| v.parse::<u64>().ok());
            handle_watch_stream(stream, coordinator, filter_job_id);
        }
        ("GET", "/clips") => {
            let clips = lock_state(&coordinator)
                .map(|s| s.clips_list())
                .unwrap_or_default();
            let _ = send_json(stream, 200, "OK", &json!({ "ok": true, "clips": clips }));
        }
        ("GET", p) if p.starts_with("/clips/") => {
            let id_str = &p["/clips/".len()..];
            let Some(clip_id) = id_str.parse::<u64>().ok() else {
                let _ = send_json(
                    stream,
                    400,
                    "Bad Request",
                    &json!({ "error": "invalid clip id" }),
                );
                return;
            };
            let clip_path = lock_state(&coordinator)
                .ok()
                .and_then(|s| s.clip_path(clip_id));
            let Some(path) = clip_path else {
                let _ = send_json(
                    stream,
                    404,
                    "Not Found",
                    &json!({ "error": "clip not found" }),
                );
                return;
            };
            serve_clip_file(stream, &path, range_header.as_deref());
        }
        ("PUT", "/clips") => {
            let filename =
                query_param(query, "filename").unwrap_or_else(|| format!("ios-{}.mov", now_ms()));
            handle_clip_upload(stream, &mut reader, coordinator, &filename, content_length);
        }
        _ => {
            let _ = send_json(stream, 404, "Not Found", &json!({ "error": "not found" }));
        }
    }
}

fn handle_watch_stream<R: RecordingRuntime>(
    mut stream: TcpStream,
    coordinator: SharedCoordinator<R>,
    job_id: Option<u64>,
) {
    let Ok((initial, rx)) = lock_state(&coordinator).map(|mut s| s.subscribe_watch(job_id)) else {
        let _ = send_json(
            stream,
            500,
            "Internal Server Error",
            &json!({ "error": "coordinator unavailable" }),
        );
        return;
    };

    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));
    let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
    if stream.write_all(headers.as_bytes()).is_err() {
        return;
    }

    for ev in initial {
        if write_ndjson_line(&mut stream, &ev).is_err() {
            return;
        }
    }

    loop {
        match rx.recv_timeout(Duration::from_secs(15)) {
            Ok(ev) => {
                if write_ndjson_line(&mut stream, &ev).is_err() {
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                // Lightweight keepalive JSON event so mobile connections stay warm.
                let ping = json!({ "event": "ping", "timestamp_ms": now_ms() });
                if write_ndjson_line(&mut stream, &ping).is_err() {
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }
}

fn write_ndjson_line<T: Serialize>(stream: &mut TcpStream, value: &T) -> io::Result<()> {
    let line =
        serde_json::to_string(value).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    stream.write_all(line.as_bytes())?;
    stream.write_all(b"\n")?;
    stream.flush()
}

fn serve_clip_file(mut stream: TcpStream, path: &Path, range_header: Option<&str>) {
    let Ok(mut file) = File::open(path) else {
        let _ = send_json(
            stream,
            404,
            "Not Found",
            &json!({ "error": "file missing on disk" }),
        );
        return;
    };
    let Ok(meta) = file.metadata() else {
        let _ = send_json(
            stream,
            500,
            "Internal Server Error",
            &json!({ "error": "stat failed" }),
        );
        return;
    };
    let total_len = meta.len();
    let (start, end, is_partial) = match parse_http_range(range_header, total_len) {
        Some((s, e)) => (s, e, true),
        None => (0, total_len.saturating_sub(1), false),
    };
    if total_len > 0 && start > end {
        let hdr = format!(
            "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total_len}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        );
        let _ = stream.write_all(hdr.as_bytes());
        return;
    }

    let send_len = if total_len == 0 { 0 } else { end - start + 1 };
    let content_type = if path.extension().and_then(|e| e.to_str()) == Some("mp4") {
        "video/mp4"
    } else {
        "video/quicktime"
    };
    let fname = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("recording.mov");

    let header = if is_partial && total_len > 0 {
        format!(
            "HTTP/1.1 206 Partial Content\r\n\
             Content-Type: {content_type}\r\n\
             Content-Disposition: attachment; filename=\"{fname}\"\r\n\
             Accept-Ranges: bytes\r\n\
             Content-Range: bytes {start}-{end}/{total_len}\r\n\
             Content-Length: {send_len}\r\n\
             Connection: close\r\n\r\n"
        )
    } else {
        format!(
            "HTTP/1.1 200 OK\r\n\
             Content-Type: {content_type}\r\n\
             Content-Disposition: attachment; filename=\"{fname}\"\r\n\
             Accept-Ranges: bytes\r\n\
             Content-Length: {send_len}\r\n\
             Connection: close\r\n\r\n"
        )
    };
    if stream.write_all(header.as_bytes()).is_err() {
        return;
    }
    if send_len == 0 {
        return;
    }
    if file.seek(SeekFrom::Start(start)).is_err() {
        return;
    }

    let mut buf = [0u8; STREAM_CHUNK_BYTES];
    let mut remaining = send_len;
    while remaining > 0 {
        let to_read = remaining.min(buf.len() as u64) as usize;
        match file.read(&mut buf[..to_read]) {
            Ok(0) => break,
            Ok(n) => {
                if stream.write_all(&buf[..n]).is_err() {
                    break;
                }
                remaining -= n as u64;
            }
            Err(_) => break,
        }
    }
    let _ = stream.flush();
}

fn handle_clip_upload<R: RecordingRuntime>(
    stream: TcpStream,
    reader: &mut BufReader<TcpStream>,
    coordinator: SharedCoordinator<R>,
    raw_filename: &str,
    content_length: u64,
) {
    if content_length == 0 || content_length > MAX_UPLOAD_BYTES {
        let _ = send_json(
            stream,
            400,
            "Bad Request",
            &json!({ "ok": false, "error": "invalid content-length for clip upload" }),
        );
        return;
    }
    let out_dir = lock_state(&coordinator)
        .map(|s| s.default_output_dir())
        .unwrap_or_else(|_| domain::RecorderSettings::default().output_dir);
    if let Err(e) = fs::create_dir_all(&out_dir) {
        let _ = send_json(
            stream,
            500,
            "Internal Server Error",
            &json!({ "ok": false, "error": format!("mkdir failed: {e}") }),
        );
        return;
    }
    let safe_name = sanitize_filename(raw_filename);
    let final_path = out_dir.join(&safe_name);
    let part_path = out_dir.join(format!(".{safe_name}.part"));

    let Ok(mut file) = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .open(&part_path)
    else {
        let _ = send_json(
            stream,
            500,
            "Internal Server Error",
            &json!({ "ok": false, "error": "could not create destination file" }),
        );
        return;
    };

    let mut remaining = content_length;
    let mut buf = [0u8; STREAM_CHUNK_BYTES];
    while remaining > 0 {
        let want = remaining.min(buf.len() as u64) as usize;
        match reader.read(&mut buf[..want]) {
            Ok(0) => {
                let _ = fs::remove_file(&part_path);
                let _ = send_json(
                    stream,
                    400,
                    "Bad Request",
                    &json!({ "ok": false, "error": "unexpected EOF during upload" }),
                );
                return;
            }
            Ok(n) => {
                if file.write_all(&buf[..n]).is_err() {
                    let _ = fs::remove_file(&part_path);
                    let _ = send_json(
                        stream,
                        500,
                        "Internal Server Error",
                        &json!({ "ok": false, "error": "disk write failed" }),
                    );
                    return;
                }
                remaining -= n as u64;
            }
            Err(_) => {
                let _ = fs::remove_file(&part_path);
                return;
            }
        }
    }
    drop(file);
    if let Err(e) = fs::rename(&part_path, &final_path) {
        let _ = fs::remove_file(&part_path);
        let _ = send_json(
            stream,
            500,
            "Internal Server Error",
            &json!({ "ok": false, "error": format!("rename failed: {e}") }),
        );
        return;
    }

    let _ = send_json(
        stream,
        201,
        "Created",
        &json!({
            "ok": true,
            "filename": safe_name,
            "path": final_path,
            "bytes": content_length,
        }),
    );
}

fn sanitize_filename(name: &str) -> String {
    let base = Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("ios-clip.mov");
    let cleaned: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    if cleaned.is_empty() || cleaned.starts_with('.') {
        format!("ios-{}.mov", now_ms())
    } else if !cleaned.ends_with(".mov") && !cleaned.ends_with(".mp4") {
        format!("{cleaned}.mov")
    } else {
        cleaned
    }
}

fn parse_http_range(header: Option<&str>, total_len: u64) -> Option<(u64, u64)> {
    let raw = header?.trim().strip_prefix("bytes=")?;
    let first = raw.split(',').next()?.trim();
    let (s_str, e_str) = first.split_once('-')?;
    if total_len == 0 {
        return Some((0, 0));
    }
    if s_str.is_empty() {
        let suffix = e_str.parse::<u64>().ok()?;
        let start = total_len.saturating_sub(suffix);
        Some((start, total_len - 1))
    } else {
        let start = s_str.parse::<u64>().ok()?;
        let end = if e_str.is_empty() {
            total_len - 1
        } else {
            e_str.parse::<u64>().ok()?.min(total_len - 1)
        };
        Some((start, end))
    }
}

fn read_bounded_body(
    reader: &mut BufReader<TcpStream>,
    len: u64,
    max: usize,
) -> Result<Vec<u8>, String> {
    if len as usize > max {
        return Err("request body too large".into());
    }
    let mut buf = vec![0u8; len as usize];
    reader
        .read_exact(&mut buf)
        .map_err(|e| format!("failed reading body: {e}"))?;
    Ok(buf)
}

fn send_json<T: Serialize>(
    mut stream: TcpStream,
    status: u16,
    reason: &str,
    body: &T,
) -> io::Result<()> {
    let payload =
        serde_json::to_vec(body).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    let header = format!(
        "HTTP/1.1 {status} {reason}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         Connection: close\r\n\r\n",
        payload.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(&payload)?;
    stream.flush()
}

fn query_param(query: &str, key: &str) -> Option<String> {
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k == key {
                return Some(url_decode(v));
            }
        }
    }
    None
}

fn url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn url_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(if bytes[i] == b'+' { b' ' } else { bytes[i] });
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn load_disk_config() -> RemoteDiskConfig {
    let path = remote_config_path();
    fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn save_disk_config(cfg: &RemoteDiskConfig) -> Result<(), AgentError> {
    let path = remote_config_path();
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let data = serde_json::to_string_pretty(cfg).map_err(|e| AgentError {
        code: "remote_config_encode_failed".into(),
        message: format!("Could not encode remote config: {e}"),
        recoverable: false,
        next: "Report this as a wrec bug.".into(),
    })?;
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, data).map_err(|e| AgentError {
        code: "remote_config_write_failed".into(),
        message: format!("Could not write {}: {e}", tmp.display()),
        recoverable: true,
        next: "Check permissions on ~/.wrec and retry.".into(),
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp, &path).map_err(|e| AgentError {
        code: "remote_config_write_failed".into(),
        message: format!("Could not replace {}: {e}", path.display()),
        recoverable: true,
        next: "Check permissions on ~/.wrec and retry.".into(),
    })
}

fn spawn_bonjour_advertisement(port: u16) -> Option<Child> {
    #[cfg(target_os = "macos")]
    {
        let name = format!("{} ({})", local_host_name(), Channel::current().app_name());
        Command::new("/usr/bin/dns-sd")
            .args([
                "-R",
                &name,
                "_wrec._tcp",
                "local",
                &port.to_string(),
                &format!("channel={}", Channel::current().as_str()),
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .ok()
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = port;
        None
    }
}

fn local_host_name() -> String {
    Command::new("scutil")
        .args(["--get", "ComputerName"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Mac".to_string())
}

fn detect_lan_ip() -> Option<String> {
    for iface in ["en0", "en1"] {
        if let Ok(out) = Command::new("ipconfig").args(["getifaddr", iface]).output() {
            if out.status.success() {
                let ip = String::from_utf8_lossy(&out.stdout).trim().to_string();
                if !ip.is_empty() {
                    return Some(ip);
                }
            }
        }
    }
    None
}

fn detect_tailscale_ip() -> Option<String> {
    for bin in [
        "tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
    ] {
        if let Ok(out) = Command::new(bin).args(["ip", "-4"]).output() {
            if out.status.success() {
                if let Some(first) = String::from_utf8_lossy(&out.stdout).lines().next() {
                    let ip = first.trim();
                    if ip.starts_with("100.") {
                        return Some(ip.to_string());
                    }
                }
            }
        }
    }
    None
}

fn random_hex_bytes(count: usize) -> Result<String, AgentError> {
    let mut bytes = vec![0u8; count];
    File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|e| AgentError {
            code: "csprng_failed".into(),
            message: format!("Could not read /dev/urandom: {e}"),
            recoverable: true,
            next: "Retry the command.".into(),
        })?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

fn random_pairing_code() -> Result<String, AgentError> {
    let hex = random_hex_bytes(4)?;
    let num = u32::from_str_radix(&hex, 16).unwrap_or(0) % 1_000_000;
    Ok(format!("{num:06}"))
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Self-contained FIPS 180-4 SHA-256 so the daemon needs zero external crypto crates.
fn sha256_hex(input: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (input.len() as u64) * 8;
    let mut msg = input.to_vec();
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (slot, delta) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *slot = slot.wrapping_add(delta);
        }
    }
    h.iter().map(|word| format!("{word:08x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        coordinator::Coordinator,
        test_support::{env_lock, isolate_env, FakeRuntime},
    };
    use std::io::Write;

    #[test]
    fn sha256_matches_standard_vector() {
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    fn http_roundtrip(port: u16, raw_req: &[u8]) -> String {
        let mut s = TcpStream::connect(("127.0.0.1", port)).expect("connect remote");
        s.write_all(raw_req).expect("write");
        let mut resp = String::new();
        s.read_to_string(&mut resp).expect("read");
        resp
    }

    #[test]
    fn pair_auth_rpc_clips_and_range_download_work_end_to_end() {
        let _guard = env_lock();
        let _home = isolate_env();
        let coord = Arc::new(Mutex::new(Coordinator::new(FakeRuntime::new())));
        let mgr = RemoteManager::load();

        // Bind on ephemeral port 0 so parallel tests never collide.
        let pair = mgr.begin_pair(coord.clone(), Some(0)).expect("begin pair");
        let port = pair.port;
        assert!(pair.pair_uri.starts_with("wrec://pair?"));

        // Unauthenticated RPC must be rejected.
        let unauth = http_roundtrip(
            port,
            b"POST /rpc HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n{}",
        );
        assert!(unauth.starts_with("HTTP/1.1 401"), "got: {unauth}");

        // Pair with the 1-time code.
        let pair_body = json!({ "code": pair.code, "device_name": "Test iPhone" }).to_string();
        let pair_req = format!(
            "POST /pair HTTP/1.1\r\nHost: localhost\r\nContent-Length: {}\r\n\r\n{}",
            pair_body.len(),
            pair_body
        );
        let pair_resp = http_roundtrip(port, pair_req.as_bytes());
        assert!(pair_resp.starts_with("HTTP/1.1 200"), "got: {pair_resp}");
        let body_json: Value =
            serde_json::from_str(pair_resp.split("\r\n\r\n").nth(1).unwrap()).unwrap();
        let token = body_json["token"].as_str().unwrap().to_string();
        let device_id = body_json["device_id"].as_str().unwrap().to_string();

        // Reusing the same 1-time code must fail.
        let replay_resp = http_roundtrip(port, pair_req.as_bytes());
        assert!(replay_resp.starts_with("HTTP/1.1 401"));

        // Authenticated RPC: daemon.status
        let rpc_body = json!({ "id": 1, "method": "daemon.status", "params": {} }).to_string();
        let rpc_req = format!(
            "POST /rpc HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Length: {}\r\n\r\n{}",
            rpc_body.len(),
            rpc_body
        );
        let rpc_resp = http_roundtrip(port, rpc_req.as_bytes());
        assert!(rpc_resp.starts_with("HTTP/1.1 200"), "got: {rpc_resp}");
        assert!(rpc_resp.contains("\"ok\":true"));

        // Upload a clip via PUT /clips
        let payload = b"FAKE_MOV_CONTENT_0123456789";
        let put_req = format!(
            "PUT /clips?filename=iphone-test.mov HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Length: {}\r\n\r\n",
            payload.len()
        );
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        s.write_all(put_req.as_bytes()).unwrap();
        s.write_all(payload).unwrap();
        let mut put_resp = String::new();
        s.read_to_string(&mut put_resp).unwrap();
        assert!(put_resp.starts_with("HTTP/1.1 201"), "got: {put_resp}");

        // List clips via GET /clips and pull a byte range via GET /clips/<id>
        let list_req = format!(
            "GET /clips HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\n\r\n"
        );
        let list_resp = http_roundtrip(port, list_req.as_bytes());
        assert!(list_resp.starts_with("HTTP/1.1 200"), "got: {list_resp}");
        let list_json: Value =
            serde_json::from_str(list_resp.split("\r\n\r\n").nth(1).unwrap()).unwrap();
        let clip_id = list_json["clips"][0]["id"]
            .as_u64()
            .expect("uploaded clip listed");

        let range_req = format!(
            "GET /clips/{clip_id} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nRange: bytes=0-7\r\n\r\n"
        );
        let range_resp = http_roundtrip(port, range_req.as_bytes());
        assert!(range_resp.starts_with("HTTP/1.1 206"), "got: {range_resp}");
        assert!(range_resp.ends_with("FAKE_MOV"), "got: {range_resp}");

        // Revoke device -> token stops working immediately.
        mgr.revoke(&device_id).expect("revoke");
        let revoked_resp = http_roundtrip(port, rpc_req.as_bytes());
        assert!(revoked_resp.starts_with("HTTP/1.1 401"));

        mgr.shutdown();
    }
}
