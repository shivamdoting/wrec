use crate::{
    paths::{daemon_log_path, now_ms, socket_path, wrec_home},
    protocol::{
        generic_daemon_error, AgentError, IpcRequest, IpcResponse, JobEvent, JobSnapshot,
        JobStatus, StartRecordingParams,
    },
    PROTOCOL_VERSION,
};
use domain::{CaptureTarget, PermissionStatus};
use serde_json::{json, Value};
use std::{
    ffi::OsString,
    fs::OpenOptions,
    io::{BufRead, BufReader, Write},
    os::unix::{net::UnixStream, process::CommandExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};
use wrec_channel::{Channel, CHANNEL_ENV};

// First exec of a freshly built daemon can eat seconds in Gatekeeper
// assessment and store migration before the socket appears.
const STARTUP_TIMEOUT: Duration = Duration::from_secs(10);
#[cfg(debug_assertions)]
const CARGO_STARTUP_TIMEOUT: Duration = Duration::from_secs(30);
const STARTUP_INITIAL_POLL: Duration = Duration::from_millis(5);
const STARTUP_MAX_POLL: Duration = Duration::from_millis(50);
const WAIT_POLL_INTERVAL: Duration = Duration::from_millis(500);
const IPC_READ_TIMEOUT: Duration = Duration::from_secs(10);
const IPC_WRITE_TIMEOUT: Duration = Duration::from_secs(10);

struct DaemonLaunch {
    program: PathBuf,
    args: Vec<OsString>,
    startup_timeout: Duration,
}

impl DaemonLaunch {
    fn executable(path: PathBuf) -> Self {
        Self {
            program: path,
            args: Vec::new(),
            startup_timeout: STARTUP_TIMEOUT,
        }
    }

    fn command(&self) -> Command {
        let mut command = Command::new(&self.program);
        command.args(&self.args);
        command.env(CHANNEL_ENV, Channel::current().as_str());
        command
    }
}

#[derive(Clone, Debug, Default)]
pub struct DaemonClient;

impl DaemonClient {
    pub fn new() -> Self {
        Self
    }

    pub fn ensure(&self) -> Result<(), AgentError> {
        ensure_daemon()
    }

    pub fn send_request(&self, method: &str, params: Value) -> Result<IpcResponse, AgentError> {
        let mut stream = UnixStream::connect(socket_path()).map_err(|err| AgentError {
            code: "daemon_unreachable".into(),
            message: format!("Could not connect to {}: {err}", socket_path().display()),
            recoverable: true,
            next: "Run `wrec daemon start` or retry a command that auto-starts the daemon.".into(),
        })?;
        stream
            .set_write_timeout(Some(IPC_WRITE_TIMEOUT))
            .map_err(|err| AgentError {
                code: "request_timeout_config_failed".into(),
                message: format!("Could not configure IPC write timeout: {err}"),
                recoverable: true,
                next: "Retry the command; if it repeats, restart the daemon.".into(),
            })?;
        stream
            .set_read_timeout(Some(IPC_READ_TIMEOUT))
            .map_err(|err| AgentError {
                code: "response_timeout_config_failed".into(),
                message: format!("Could not configure IPC read timeout: {err}"),
                recoverable: true,
                next: "Retry the command; if it repeats, restart the daemon.".into(),
            })?;

        let request = IpcRequest {
            id: now_ms(),
            method: method.to_string(),
            params,
        };
        let line = serde_json::to_string(&request).map_err(|err| AgentError {
            code: "request_encode_failed".into(),
            message: err.to_string(),
            recoverable: false,
            next: "Report this as a wrec IPC serialization bug.".into(),
        })?;
        stream
            .write_all(line.as_bytes())
            .map_err(|err| AgentError {
                code: "request_write_failed".into(),
                message: format!("Could not write IPC request: {err}"),
                recoverable: true,
                next: "Retry the command; if it repeats, run `wrec daemon status`.".into(),
            })?;
        stream.write_all(b"\n").map_err(|err| AgentError {
            code: "request_write_failed".into(),
            message: format!("Could not finish IPC request: {err}"),
            recoverable: true,
            next: "Retry the command; if it repeats, run `wrec daemon status`.".into(),
        })?;
        stream.flush().map_err(|err| AgentError {
            code: "request_write_failed".into(),
            message: format!("Could not flush IPC request: {err}"),
            recoverable: true,
            next: "Retry the command; if it repeats, run `wrec daemon status`.".into(),
        })?;

        let mut response = String::new();
        BufReader::new(stream)
            .read_line(&mut response)
            .map_err(|err| AgentError {
                code: "response_read_failed".into(),
                message: format!("Could not read IPC response: {err}"),
                recoverable: true,
                next: "Retry the command; if it repeats, restart the daemon.".into(),
            })?;
        if response.is_empty() {
            return Err(AgentError {
                code: "response_read_failed".into(),
                message: "Daemon closed the IPC stream without a response.".into(),
                recoverable: true,
                next: "Retry the command; if it repeats, restart the daemon.".into(),
            });
        }
        serde_json::from_str(&response).map_err(|err| AgentError {
            code: "response_decode_failed".into(),
            message: format!("Could not decode IPC response: {err}"),
            recoverable: false,
            next: format!(
                "Inspect {} and report this as a wrec IPC protocol bug.",
                daemon_log_path().display()
            ),
        })
    }

    pub fn status(&self) -> Result<Value, AgentError> {
        self.request_result("daemon.status", json!({}))
    }

    pub fn stop_daemon(&self) -> Result<Value, AgentError> {
        self.request_result("daemon.stop", json!({}))
    }

    pub fn screen_recording_permission_status(&self) -> Result<PermissionStatus, AgentError> {
        let result = self.request_result("permission.status", json!({}))?;
        decode_result_field(result, "status", "permission_status_decode_failed")
    }

    pub fn request_screen_recording_permission(&self) -> Result<PermissionStatus, AgentError> {
        let result = self.request_result("permission.request", json!({}))?;
        decode_result_field(result, "status", "permission_status_decode_failed")
    }

    pub fn list_targets(&self) -> Result<Vec<CaptureTarget>, AgentError> {
        let result = self.request_result("targets.list", json!({}))?;
        serde_json::from_value(result.get("targets").cloned().unwrap_or_else(|| json!([])))
            .map_err(|err| protocol_mismatch("targets_decode_failed", err))
    }

    pub fn start_recording(&self, params: StartRecordingParams) -> Result<JobSnapshot, AgentError> {
        let value = serde_json::to_value(params).map_err(|err| AgentError {
            code: "record_request_encode_failed".into(),
            message: format!("Could not encode record.start request: {err}"),
            recoverable: false,
            next: "Report this as a wrec IPC serialization bug.".into(),
        })?;
        self.request_job("record.start", value)
    }

    pub fn list_jobs(&self) -> Result<Vec<JobSnapshot>, AgentError> {
        let result = self.request_result("jobs.list", json!({}))?;
        serde_json::from_value(result.get("jobs").cloned().unwrap_or_else(|| json!([])))
            .map_err(|err| protocol_mismatch("jobs_decode_failed", err))
    }

    pub fn show_job(&self, job_id: u64) -> Result<JobSnapshot, AgentError> {
        self.request_job("job.show", json!({ "job_id": job_id }))
    }

    pub fn job_logs(&self, job_id: u64) -> Result<Vec<JobEvent>, AgentError> {
        let result = self.request_result("job.logs", json!({ "job_id": job_id }))?;
        serde_json::from_value(result.get("events").cloned().unwrap_or_else(|| json!([])))
            .map_err(|err| protocol_mismatch("job_logs_decode_failed", err))
    }

    pub fn pause_job(&self, job_id: u64) -> Result<JobSnapshot, AgentError> {
        self.request_job("job.pause", json!({ "job_id": job_id }))
    }

    pub fn resume_job(&self, job_id: u64) -> Result<JobSnapshot, AgentError> {
        self.request_job("job.resume", json!({ "job_id": job_id }))
    }

    pub fn stop_job(&self, job_id: u64) -> Result<JobSnapshot, AgentError> {
        self.request_job("job.stop", json!({ "job_id": job_id }))
    }

    pub fn cancel_job(&self, job_id: u64) -> Result<JobSnapshot, AgentError> {
        self.request_job("job.cancel", json!({ "job_id": job_id }))
    }

    fn request_job(&self, method: &str, params: Value) -> Result<JobSnapshot, AgentError> {
        let result = self.request_result(method, params)?;
        serde_json::from_value(result.get("job").cloned().unwrap_or(Value::Null))
            .map_err(|err| protocol_mismatch("job_decode_failed", err))
    }

    fn request_result(&self, method: &str, params: Value) -> Result<Value, AgentError> {
        let response = self.send_request(method, params)?;
        if response.ok {
            Ok(response.result.unwrap_or_else(|| json!({})))
        } else {
            Err(response.error.unwrap_or_else(generic_daemon_error))
        }
    }
}

pub fn ensure_daemon() -> Result<(), AgentError> {
    let client = DaemonClient::new();
    if let Ok(status) = client.status() {
        validate_daemon_status(&status)?;
        return Ok(());
    }

    std::fs::create_dir_all(wrec_home()).map_err(|err| AgentError {
        code: "daemon_home_unavailable".into(),
        message: format!("Could not create {}: {err}", wrec_home().display()),
        recoverable: true,
        next: "Create the directory manually or set WREC_HOME to a writable path.".into(),
    })?;

    if std::env::var_os("WREC_DAEMON_BIN").is_none()
        && std::env::var_os("WREC_HEADLESS").as_deref() != Some(std::ffi::OsStr::new("1"))
    {
        return launch_app_daemon(&client);
    }

    let log = OpenOptions::new()
        .create(true)
        .append(true)
        .open(daemon_log_path())
        .map_err(|err| AgentError {
            code: "daemon_log_unavailable".into(),
            message: format!("Could not open {}: {err}", daemon_log_path().display()),
            recoverable: true,
            next: format!(
                "Check permissions for {} or set WREC_HOME to a writable path.",
                wrec_home().display()
            ),
        })?;
    let stderr = log.try_clone().map_err(|err| AgentError {
        code: "daemon_log_unavailable".into(),
        message: format!("Could not duplicate daemon log handle: {err}"),
        recoverable: true,
        next: format!(
            "Check permissions for {} and try again.",
            wrec_home().display()
        ),
    })?;
    let launch = daemon_launch()?;

    let mut child = launch
        .command()
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::from(log))
        .stderr(Stdio::from(stderr))
        .spawn()
        .map_err(|err| AgentError {
            code: "daemon_start_failed".into(),
            message: format!(
                "Could not start wrec daemon at {}: {err}",
                launch.program.display()
            ),
            recoverable: true,
            next: format!(
                "Run `wrec daemon serve` manually and inspect {}.",
                daemon_log_path().display()
            ),
        })?;

    let started = Instant::now();
    let mut backoff = STARTUP_INITIAL_POLL;
    while started.elapsed() < launch.startup_timeout {
        if let Ok(status) = client.status() {
            validate_daemon_status(&status)?;
            return Ok(());
        }
        thread::sleep(backoff);
        backoff = (backoff * 2).min(STARTUP_MAX_POLL);
    }

    // The timeout alone hides what actually happened; report the spawned
    // process's fate so a silent death is distinguishable from a slow start.
    let child_fate = match child.try_wait() {
        Ok(Some(status)) => format!("the spawned daemon exited with {status}"),
        Ok(None) => "the spawned daemon is still running but not reachable".to_string(),
        Err(err) => format!("the spawned daemon could not be inspected: {err}"),
    };

    Err(AgentError {
        code: "daemon_unreachable".into(),
        message: format!(
            "wrec daemon ({}) did not become reachable at {} within {}s; {child_fate}",
            launch.program.display(),
            socket_path().display(),
            launch.startup_timeout.as_secs()
        ),
        recoverable: true,
        next: format!(
            "Inspect {}, then run `wrec daemon serve` manually if needed.",
            daemon_log_path().display()
        ),
    })
}

fn launch_app_daemon(client: &DaemonClient) -> Result<(), AgentError> {
    let channel = Channel::current();
    let status = Command::new("/usr/bin/open")
        .args(["-g", "-j", "-b", channel.bundle_id()])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|err| AgentError {
            code: "app_start_failed".into(),
            message: format!("Could not launch {}: {err}", channel.app_name()),
            recoverable: true,
            next: format!(
                "Install or open {} once, then retry with `{}`.",
                channel.app_name(),
                channel.cli_name()
            ),
        })?;
    if !status.success() {
        return Err(AgentError {
            code: "app_not_installed".into(),
            message: format!(
                "{} is not installed, so macOS cannot attribute Screen Recording permission to it.",
                channel.app_name()
            ),
            recoverable: true,
            next: format!(
                "Install/open {}, then retry. WREC_HEADLESS=1 is reserved for controlled benchmarks.",
                channel.app_name()
            ),
        });
    }

    let started = Instant::now();
    let mut backoff = STARTUP_INITIAL_POLL;
    while started.elapsed() < STARTUP_TIMEOUT {
        if let Ok(status) = client.status() {
            validate_daemon_status(&status)?;
            return Ok(());
        }
        thread::sleep(backoff);
        backoff = (backoff * 2).min(STARTUP_MAX_POLL);
    }

    Err(AgentError {
        code: "daemon_unreachable".into(),
        message: format!(
            "{} launched but its daemon did not become reachable at {} within {}s.",
            channel.app_name(),
            socket_path().display(),
            STARTUP_TIMEOUT.as_secs()
        ),
        recoverable: true,
        next: format!(
            "Open {} and inspect {}.",
            channel.app_name(),
            daemon_log_path().display()
        ),
    })
}

pub fn run_daemon_foreground() -> Result<(), AgentError> {
    let status = daemon_launch()?
        .command()
        .status()
        .map_err(|err| AgentError {
            code: "daemon_start_failed".into(),
            message: format!("Could not run wrec daemon: {err}"),
            recoverable: true,
            next: "Set WREC_DAEMON_BIN to a daemon executable and retry.".into(),
        })?;

    if status.success() {
        Ok(())
    } else {
        Err(AgentError {
            code: "daemon_exited".into(),
            message: format!("wrec daemon exited with {status}"),
            recoverable: true,
            next: format!("Inspect {} and retry.", daemon_log_path().display()),
        })
    }
}

pub fn send_request(method: &str, params: Value) -> Result<IpcResponse, AgentError> {
    DaemonClient::new().send_request(method, params)
}

pub fn wait_for_job(job_id: u64, json_output: bool) -> Result<JobSnapshot, AgentError> {
    let mut seen_events = 0;
    let mut last_metrics_timestamp = None;

    match watch_job_stream(
        job_id,
        json_output,
        &mut seen_events,
        &mut last_metrics_timestamp,
    ) {
        Ok(Some(job)) => return Ok(job),
        Ok(None) => {} // Fall back to polling if connected to an older daemon without `job.watch`.
        Err(err) => return Err(err),
    }

    let client = DaemonClient::new();
    loop {
        let job = client.show_job(job_id)?;
        emit_unseen_job_events(
            &job,
            json_output,
            &mut seen_events,
            &mut last_metrics_timestamp,
        );

        if matches!(
            job.status,
            JobStatus::Completed | JobStatus::Failed | JobStatus::Cancelled
        ) {
            return Ok(job);
        }
        thread::sleep(WAIT_POLL_INTERVAL);
    }
}

fn watch_job_stream(
    job_id: u64,
    json_output: bool,
    seen_events: &mut usize,
    last_metrics_timestamp: &mut Option<u64>,
) -> Result<Option<JobSnapshot>, AgentError> {
    let mut stream = UnixStream::connect(socket_path()).map_err(|err| AgentError {
        code: "daemon_unreachable".into(),
        message: format!("Could not connect to {}: {err}", socket_path().display()),
        recoverable: true,
        next: "Run `wrec daemon start` or retry a command that auto-starts the daemon.".into(),
    })?;
    let _ = stream.set_write_timeout(Some(IPC_WRITE_TIMEOUT));
    // Watch connections stay open for the entire recording; no short read timeout.
    let _ = stream.set_read_timeout(None);

    let request = IpcRequest {
        id: now_ms(),
        method: "job.watch".into(),
        params: json!({ "job_id": job_id }),
    };
    let line = serde_json::to_string(&request).map_err(|err| AgentError {
        code: "request_encode_failed".into(),
        message: err.to_string(),
        recoverable: false,
        next: "Report this as a wrec IPC serialization bug.".into(),
    })?;
    stream
        .write_all(line.as_bytes())
        .and_then(|()| stream.write_all(b"\n"))
        .and_then(|()| stream.flush())
        .map_err(|err| AgentError {
            code: "request_write_failed".into(),
            message: format!("Could not write job.watch request: {err}"),
            recoverable: true,
            next: "Retry the command; if it repeats, run `wrec daemon status`.".into(),
        })?;

    let mut reader = BufReader::new(stream);
    let mut buf = String::new();
    let mut last_job: Option<JobSnapshot> = None;

    loop {
        buf.clear();
        match reader.read_line(&mut buf) {
            Ok(0) => {
                if let Some(job) = last_job {
                    if matches!(
                        job.status,
                        JobStatus::Completed | JobStatus::Failed | JobStatus::Cancelled
                    ) {
                        return Ok(Some(job));
                    }
                }
                return Ok(None);
            }
            Ok(_) => {
                let response: IpcResponse =
                    serde_json::from_str(&buf).map_err(|err| AgentError {
                        code: "response_decode_failed".into(),
                        message: format!("Could not decode IPC response: {err}"),
                        recoverable: false,
                        next: format!(
                            "Inspect {} and report this as a wrec IPC protocol bug.",
                            daemon_log_path().display()
                        ),
                    })?;
                if !response.ok {
                    if let Some(err) = response.error {
                        if err.code == "unknown_method" {
                            return Ok(None);
                        }
                        return Err(err);
                    }
                    return Err(generic_daemon_error());
                }
                let result = response.result.unwrap_or_else(|| json!({}));
                let job: JobSnapshot =
                    serde_json::from_value(result.get("job").cloned().unwrap_or(Value::Null))
                        .map_err(|err| protocol_mismatch("job_decode_failed", err))?;
                emit_unseen_job_events(&job, json_output, seen_events, last_metrics_timestamp);
                if matches!(
                    job.status,
                    JobStatus::Completed | JobStatus::Failed | JobStatus::Cancelled
                ) {
                    return Ok(Some(job));
                }
                last_job = Some(job);
            }
            Err(err) => {
                return Err(AgentError {
                    code: "response_read_failed".into(),
                    message: format!("Could not read job.watch stream: {err}"),
                    recoverable: true,
                    next: "Retry the command; if it repeats, restart the daemon.".into(),
                });
            }
        }
    }
}

fn emit_unseen_job_events(
    job: &JobSnapshot,
    json_output: bool,
    seen_events: &mut usize,
    last_metrics_timestamp: &mut Option<u64>,
) {
    for (index, event) in job.events.iter().enumerate() {
        if should_emit_job_event(index, *seen_events, event, *last_metrics_timestamp) {
            emit_job_event(json_output, job.id, event);
        }
        if event.metrics.is_some()
            && last_metrics_timestamp
                .map(|timestamp| event.timestamp_ms > timestamp)
                .unwrap_or(true)
        {
            *last_metrics_timestamp = Some(event.timestamp_ms);
        }
    }
    *seen_events = job.events.len();
}

fn should_emit_job_event(
    index: usize,
    seen_events: usize,
    event: &JobEvent,
    last_metrics_timestamp: Option<u64>,
) -> bool {
    index >= seen_events
        || (event.metrics.is_some()
            && last_metrics_timestamp
                .map(|timestamp| event.timestamp_ms > timestamp)
                .unwrap_or(true))
}

pub fn emit_error(error: &AgentError, json_output: bool) {
    if json_output {
        println!(
            "{}",
            json!({
                "event": "error",
                "code": error.code,
                "message": error.message,
                "recoverable": error.recoverable,
                "next": error.next,
            })
        );
    } else {
        eprintln!("error: {}", error.message);
        eprintln!("next: {}", error.next);
    }
}

pub fn emit_job_event(json_output: bool, job_id: u64, event: &JobEvent) {
    if json_output {
        println!(
            "{}",
            json!({
                "event": "job_event",
                "job_id": job_id,
                "level": event.level,
                "message": event.message,
                "metrics": event.metrics,
                "timestamp_ms": event.timestamp_ms,
            })
        );
    } else {
        println!("{}", event.message);
    }
}

fn decode_result_field<T: serde::de::DeserializeOwned>(
    result: Value,
    field: &str,
    code: &str,
) -> Result<T, AgentError> {
    serde_json::from_value(result.get(field).cloned().unwrap_or(Value::Null))
        .map_err(|err| protocol_mismatch(code, err))
}

fn protocol_mismatch(code: &str, err: serde_json::Error) -> AgentError {
    AgentError {
        code: code.into(),
        message: format!("Could not decode daemon response: {err}"),
        recoverable: false,
        next: format!(
            "Inspect {} and report this as a wrec IPC protocol bug.",
            daemon_log_path().display()
        ),
    }
}

fn validate_daemon_status(status: &Value) -> Result<(), AgentError> {
    let Some(protocol_version) = status.get("protocol_version").and_then(Value::as_u64) else {
        return Err(incompatible_daemon_error("missing protocol_version"));
    };

    if protocol_version != PROTOCOL_VERSION {
        return Err(incompatible_daemon_error(format!(
            "protocol_version {protocol_version}, expected {PROTOCOL_VERSION}"
        )));
    }

    let expected = Channel::current().as_str();
    let actual = status.get("channel").and_then(Value::as_str).unwrap_or("");
    if actual != expected {
        return Err(incompatible_daemon_error(format!(
            "channel {actual:?}, expected {expected:?}"
        )));
    }

    Ok(())
}

fn incompatible_daemon_error(reason: impl Into<String>) -> AgentError {
    AgentError {
        code: "daemon_incompatible".into(),
        message: format!("Running daemon is incompatible: {}", reason.into()),
        recoverable: true,
        next: "Stop the daemon with `wrec daemon stop`, then retry with matching app/CLI/runtime versions.".into(),
    }
}

fn daemon_launch() -> Result<DaemonLaunch, AgentError> {
    if let Some(path) = std::env::var_os("WREC_DAEMON_BIN").map(PathBuf::from) {
        return Ok(DaemonLaunch::executable(path));
    }

    let current = std::env::current_exe().map_err(|err| AgentError {
        code: "daemon_start_failed".into(),
        message: format!("Could not locate current executable: {err}"),
        recoverable: false,
        next: "Set WREC_DAEMON_BIN to a daemon executable and retry.".into(),
    })?;

    let candidates = daemon_candidates(&current);
    let installed_daemon = installed_daemon_path();

    if let Some(launch) = candidates
        .iter()
        .filter(|path| **path != installed_daemon)
        .find_map(|path| daemon_executable_launch(path.clone()))
    {
        return Ok(launch);
    }

    if let Some(launch) = dev_cargo_daemon_launch() {
        return Ok(launch);
    }

    if let Some(launch) = daemon_executable_launch(installed_daemon) {
        return Ok(launch);
    }

    Err(AgentError {
        code: "daemon_start_failed".into(),
        message: "Could not locate a complete wrec daemon runtime.".into(),
        recoverable: true,
        next: "Build the daemon through Cargo, install the full wrec runtime, or set WREC_DAEMON_BIN and WREC_CAPTURE_ENGINE_PATH to matching executables.".into(),
    })
}

fn daemon_candidates(current: &Path) -> Vec<PathBuf> {
    let Some(current_dir) = current.parent() else {
        return vec![installed_daemon_path()];
    };
    let profile_dir = current_dir
        .parent()
        .filter(|_| current_dir.file_name().is_some_and(|name| name == "deps"));

    [
        Some(current_dir.join("daemon")),
        profile_dir.map(|dir| dir.join("daemon")),
        Some(installed_daemon_path()),
    ]
    .into_iter()
    .flatten()
    .collect()
}

fn installed_daemon_path() -> PathBuf {
    PathBuf::from("/usr/local/lib")
        .join(Channel::current().runtime_dir_name())
        .join("daemon")
}

fn daemon_executable_launch(path: PathBuf) -> Option<DaemonLaunch> {
    if !path.is_file() {
        return None;
    }

    Some(DaemonLaunch::executable(path))
}

fn dev_cargo_daemon_launch() -> Option<DaemonLaunch> {
    #[cfg(debug_assertions)]
    {
        let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let workspace = manifest_dir.parent()?.parent()?;
        let manifest = workspace.join("Cargo.toml");
        if !manifest.is_file() {
            return None;
        }

        Some(DaemonLaunch {
            program: std::env::var_os("CARGO")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("cargo")),
            args: vec![
                "run".into(),
                "--manifest-path".into(),
                manifest.into_os_string(),
                "-p".into(),
                "daemon".into(),
                "--bin".into(),
                "daemon".into(),
                "--".into(),
            ],
            startup_timeout: CARGO_STARTUP_TIMEOUT,
        })
    }
    #[cfg(not(debug_assertions))]
    {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::{daemon_candidates, daemon_executable_launch, should_emit_job_event};
    use crate::protocol::{EventLevel, JobEvent};
    use domain::RecorderMetrics;
    use std::path::PathBuf;

    fn metrics_event(timestamp_ms: u64) -> JobEvent {
        JobEvent {
            timestamp_ms,
            level: EventLevel::Info,
            message: "metrics".into(),
            metrics: Some(RecorderMetrics {
                elapsed_secs: 2,
                output_bytes: 2048,
                estimated_bitrate_mbps: 1.0,
                frames: Some(60),
                dropped_frames: Some(0),
            }),
        }
    }

    #[test]
    fn replaced_metrics_snapshot_is_emitted_when_its_timestamp_advances() {
        let event = metrics_event(200);

        assert!(should_emit_job_event(4, 5, &event, Some(100)));
        assert!(!should_emit_job_event(4, 5, &event, Some(200)));
        assert!(should_emit_job_event(5, 5, &event, Some(200)));
    }

    #[test]
    fn daemon_candidates_prefer_sibling_daemon() {
        let candidates = daemon_candidates(&PathBuf::from("/tmp/wrec/bin/wrec"));

        assert_eq!(candidates[0], PathBuf::from("/tmp/wrec/bin/daemon"));
    }

    #[test]
    fn daemon_candidates_include_profile_dir_for_deps_binary() {
        let candidates = daemon_candidates(&PathBuf::from("/tmp/wrec/target/debug/deps/wrec-abc"));

        assert_eq!(
            candidates[0],
            PathBuf::from("/tmp/wrec/target/debug/deps/daemon")
        );
        assert_eq!(
            candidates[1],
            PathBuf::from("/tmp/wrec/target/debug/daemon")
        );
    }

    #[test]
    fn cargo_daemon_launch_does_not_override_embedded_capture_engine() {
        let dir =
            std::env::temp_dir().join(format!("wrec-control-cargo-daemon-{}", std::process::id()));
        let debug = dir.join("target").join("debug");
        let daemon = debug.join("daemon");
        std::fs::create_dir_all(&debug).unwrap();
        std::fs::write(&daemon, "").unwrap();

        let launch = daemon_executable_launch(daemon.clone()).unwrap();

        assert_eq!(launch.program, daemon);

        let _ = std::fs::remove_file(launch.program);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn packaged_daemon_launch_uses_in_process_engine() {
        let dir = std::env::temp_dir().join(format!(
            "wrec-control-packaged-daemon-{}",
            std::process::id()
        ));
        let daemon = dir.join("daemon");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(&daemon, "").unwrap();

        let launch = daemon_executable_launch(daemon.clone()).unwrap();

        assert_eq!(launch.program, daemon);

        let _ = std::fs::remove_dir_all(dir);
    }
}
