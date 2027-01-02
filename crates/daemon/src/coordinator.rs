use crate::backend::{
    build_settings_report, load_config, selected_target_id, BackendEvent, RecordingOverrides,
};
use crate::{
    jobs::JobRecord,
    runtime::RecordingRuntime,
    target_resolution::{resolve_record_target, settings_for_target},
};
use control::{
    daemon_log_path, now_ms, socket_path, wrec_home, AgentError, AgentWarning, ClipSummary,
    EventLevel, JobSnapshot, JobStatus, RecordingOptions, StartRecordingParams, WatchEvent,
    PROTOCOL_VERSION,
};
use domain::{CaptureTarget, RecorderEngine, RecorderEvent};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, VecDeque},
    sync::{mpsc, Arc, Condvar, Mutex, MutexGuard, OnceLock},
    thread,
    time::{Duration, Instant},
};
use wrec_channel::Channel;

pub(crate) type SharedCoordinator<R> = Arc<Mutex<Coordinator<R>>>;

static TARGET_LIST_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
const MAX_RETAINED_TERMINAL_JOBS: usize = 64;

struct WatchSubscriber {
    job_id: Option<u64>,
    tx: mpsc::Sender<WatchEvent>,
}

pub(crate) struct Coordinator<R: RecordingRuntime> {
    runtime: R,
    backend: crate::backend::WrecBackend,
    jobs: BTreeMap<u64, JobRecord<R::Engine>>,
    queue: VecDeque<u64>,
    target_cache: Vec<CaptureTarget>,
    active_job_id: Option<u64>,
    next_job_id: u64,
    shutdown_requested: bool,
    watch_notify: Arc<(Mutex<u64>, Condvar)>,
    watchers: Vec<WatchSubscriber>,
}

impl<R: RecordingRuntime> Coordinator<R> {
    pub(crate) fn new(runtime: R) -> Self {
        Self {
            runtime,
            backend: crate::backend::WrecBackend::open(),
            jobs: BTreeMap::new(),
            queue: VecDeque::new(),
            target_cache: Vec::new(),
            active_job_id: None,
            next_job_id: now_ms(),
            shutdown_requested: false,
            watch_notify: Arc::new((Mutex::new(0), Condvar::new())),
            watchers: Vec::new(),
        }
    }

    pub(crate) fn watch_notifier(&self) -> Arc<(Mutex<u64>, Condvar)> {
        self.watch_notify.clone()
    }

    pub(crate) fn watch_seq(&self) -> u64 {
        self.watch_notify
            .0
            .lock()
            .map(|seq| *seq)
            .unwrap_or_default()
    }

    pub(crate) fn is_shutdown_requested(&self) -> bool {
        self.shutdown_requested
    }

    pub(crate) fn job_snapshot(&self, id: u64) -> Result<JobSnapshot, AgentError> {
        let job = self.jobs.get(&id).ok_or_else(|| missing_job_error(id))?;
        Ok(job.snapshot(self.queued_position(id)))
    }

    fn notify_watchers(&self) {
        let (lock, cvar) = &*self.watch_notify;
        if let Ok(mut seq) = lock.lock() {
            *seq = seq.wrapping_add(1);
            cvar.notify_all();
        }
    }

    fn prune_terminal_jobs(&mut self) {
        let terminal_ids: Vec<u64> = self
            .jobs
            .iter()
            .filter(|(id, job)| job.is_terminal() && self.active_job_id != Some(**id))
            .map(|(id, _)| *id)
            .collect();
        if terminal_ids.len() > MAX_RETAINED_TERMINAL_JOBS {
            let remove_count = terminal_ids.len() - MAX_RETAINED_TERMINAL_JOBS;
            for id in terminal_ids.into_iter().take(remove_count) {
                self.jobs.remove(&id);
            }
        }
    }

    pub(crate) fn subscribe_watch(
        &mut self,
        job_id: Option<u64>,
    ) -> (Vec<WatchEvent>, mpsc::Receiver<WatchEvent>) {
        let (tx, rx) = mpsc::channel();
        let mut initial = Vec::new();
        if let Some(id) = job_id {
            if let Some(job) = self.jobs.get(&id) {
                let snap = job.snapshot(self.queued_position(id));
                initial.push(WatchEvent {
                    event: "job.snapshot".into(),
                    timestamp_ms: now_ms(),
                    job_id: Some(id),
                    status: Some(snap.status.clone()),
                    metrics: None,
                    job: Some(snap),
                });
            }
        } else if let Some(active_id) = self.active_job_id {
            if let Some(job) = self.jobs.get(&active_id) {
                let snap = job.snapshot(None);
                initial.push(WatchEvent {
                    event: "job.snapshot".into(),
                    timestamp_ms: now_ms(),
                    job_id: Some(active_id),
                    status: Some(snap.status.clone()),
                    metrics: None,
                    job: Some(snap),
                });
            }
        }
        self.watchers.push(WatchSubscriber { job_id, tx });
        (initial, rx)
    }

    pub(crate) fn emit_watch_event(&mut self, ev: WatchEvent) {
        self.watchers.retain(|sub| {
            let matches = match (sub.job_id, ev.job_id) {
                (Some(wanted), Some(actual)) => wanted == actual,
                (None, _) => true,
                _ => false,
            };
            if matches {
                sub.tx.send(ev.clone()).is_ok()
            } else {
                true
            }
        });
    }

    pub(crate) fn default_output_dir(&self) -> std::path::PathBuf {
        load_config().settings.output_dir
    }

    pub(crate) fn clips_list(&self) -> Vec<ClipSummary> {
        let mut by_path = std::collections::BTreeMap::<std::path::PathBuf, ClipSummary>::new();

        // 1. Include completed jobs from this daemon session.
        for (id, job) in &self.jobs {
            if job.status != JobStatus::Completed {
                continue;
            }
            if let Some(ref path) = job.output_path {
                if let Ok(meta) = std::fs::metadata(path) {
                    let filename = path
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or("recording.mov")
                        .to_string();
                    let duration_ms = match (job.started_at_ms, job.finished_at_ms) {
                        (Some(s), Some(f)) => Some(f.saturating_sub(s) as i64),
                        _ => None,
                    };
                    by_path.insert(
                        path.clone(),
                        ClipSummary {
                            id: *id,
                            filename,
                            path: path.clone(),
                            started_at_ms: job.started_at_ms.unwrap_or(job.created_at_ms) as i64,
                            duration_ms,
                            file_size_bytes: meta.len(),
                            codec: job.settings.codec.as_arg().to_string(),
                            resolution: job.settings.resolution.as_arg().to_string(),
                            fps: job.settings.fps.as_u32(),
                            target_name: job.target.name.clone(),
                        },
                    );
                }
            }
        }

        // 2. Scan default output_dir for prior/uploaded .mov and .mp4 clips on disk.
        let out_dir = self.default_output_dir();
        if let Ok(entries) = std::fs::read_dir(&out_dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if by_path.contains_key(&path) {
                    continue;
                }
                let ext = path
                    .extension()
                    .and_then(|e| e.to_str())
                    .map(|s| s.to_ascii_lowercase());
                if !matches!(ext.as_deref(), Some("mov" | "mp4")) {
                    continue;
                }
                let Ok(meta) = entry.metadata() else {
                    continue;
                };
                if !meta.is_file() {
                    continue;
                }
                let filename = path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("clip.mov")
                    .to_string();
                let mtime_ms = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as i64)
                    .unwrap_or(0);
                by_path.insert(
                    path.clone(),
                    ClipSummary {
                        id: stable_clip_id(&path),
                        filename,
                        path,
                        started_at_ms: mtime_ms,
                        duration_ms: None,
                        file_size_bytes: meta.len(),
                        codec: "hevc".into(),
                        resolution: "native".into(),
                        fps: 30,
                        target_name: "Mac".into(),
                    },
                );
            }
        }

        let mut clips: Vec<ClipSummary> = by_path.into_values().collect();
        clips.sort_by_key(|a| std::cmp::Reverse(a.started_at_ms));
        clips.truncate(50);
        clips
    }

    pub(crate) fn clip_path(&self, id: u64) -> Option<std::path::PathBuf> {
        self.clips_list()
            .into_iter()
            .find(|c| c.id == id)
            .map(|c| c.path)
    }

    pub(crate) fn shutdown_requested(state: &SharedCoordinator<R>) -> bool {
        lock_state(state)
            .map(|state| state.shutdown_requested)
            .unwrap_or(true)
    }

    pub(crate) fn status(&self) -> Value {
        json!({
            "daemon_version": env!("CARGO_PKG_VERSION"),
            "protocol_version": PROTOCOL_VERSION,
            "channel": Channel::current(),
            "runtime_path": std::env::current_exe().ok(),
            "pid": std::process::id(),
            "home": wrec_home(),
            "socket": socket_path(),
            "daemon_log": daemon_log_path(),
            "active_job_id": self.active_job_id,
            "queued_jobs": self.queue.iter().copied().collect::<Vec<_>>(),
            "stopping": self.shutdown_requested,
        })
    }

    pub(crate) fn daemon_stop(state: SharedCoordinator<R>) -> Result<Value, AgentError> {
        let mut state = lock_state(&state)?;
        if let Some(active) = state.active_job_id {
            return Err(AgentError {
                code: "daemon_busy".into(),
                message: format!("Daemon cannot stop gracefully while job {active} is active."),
                recoverable: true,
                next: format!(
                    "Use `wrec job stop {active}`, wait for it to finish, then retry `wrec daemon stop`."
                ),
            });
        }
        if !state.queue.is_empty() {
            return Err(AgentError {
                code: "daemon_busy".into(),
                message: format!(
                    "Daemon cannot stop gracefully with {} queued job(s).",
                    state.queue.len()
                ),
                recoverable: true,
                next:
                    "Run `wrec jobs --json`, cancel queued jobs with `wrec job cancel <id>`, then retry `wrec daemon stop`."
                        .into(),
            });
        }

        state.shutdown_requested = true;
        state.notify_watchers();
        crate::server::wake_server();
        tracing::info!("shutdown requested");
        Ok(json!({
            "stopping": true,
            "home": wrec_home(),
            "socket": socket_path(),
            "daemon_log": daemon_log_path(),
        }))
    }

    pub(crate) fn targets_list(state: SharedCoordinator<R>) -> Result<Value, AgentError> {
        let targets = list_targets_with_cache(&state, true)?;
        Ok(json!({ "targets": targets }))
    }

    pub(crate) fn permission_status(state: SharedCoordinator<R>) -> Result<Value, AgentError> {
        let status = lock_state(&state)?
            .runtime
            .screen_recording_permission_status()?;
        Ok(json!({ "status": status }))
    }

    pub(crate) fn permission_request(state: SharedCoordinator<R>) -> Result<Value, AgentError> {
        let status = lock_state(&state)?
            .runtime
            .request_screen_recording_permission()?;
        Ok(json!({ "status": status }))
    }

    pub(crate) fn record_start(
        state: SharedCoordinator<R>,
        params: StartRecordingParams,
    ) -> Result<Value, AgentError> {
        if lock_state(&state)?.shutdown_requested {
            return Err(AgentError {
                code: "daemon_stopping".into(),
                message: "Daemon is stopping and is not accepting new recording jobs.".into(),
                recoverable: true,
                next: "Wait a moment, then run `wrec daemon start` and retry the recording.".into(),
            });
        }

        let (job, should_launch) = {
            let config = load_config();
            let overrides = recording_overrides(&params.options);
            let (settings, warning) = build_settings_report(&config.settings, &overrides);
            let warnings = warning
                .map(|message| AgentWarning {
                    code: "preset_limited".into(),
                    message,
                    next: "Use --quality high to allow native/60 FPS, or accept the effective capped settings.".into(),
                })
                .into_iter()
                .collect::<Vec<_>>();
            let targets = list_targets_with_cache(&state, true)?;
            let target = resolve_record_target(
                &targets,
                settings.source,
                params.selector.as_ref(),
                selected_target_id(&config, settings.source),
            )?;
            let settings = settings_for_target(settings, &target);

            let mut state = lock_state(&state)?;
            let id = state.allocate_job_id();
            let mut job = JobRecord::new(
                id,
                params.selector,
                target,
                settings,
                params.duration_ms,
                warnings,
            );

            let should_launch = state.active_job_id.is_none();
            if should_launch {
                job.mark_starting();
                state.active_job_id = Some(id);
            } else if params.queue {
                state.queue.push_back(id);
                job.push_event(
                    EventLevel::Info,
                    format!(
                        "job queued behind active job {}",
                        state.active_job_id.unwrap_or_default()
                    ),
                );
            } else {
                return Err(AgentError {
                    code: "recording_active".into(),
                    message: format!(
                        "Job {} is already active; this request was not queued.",
                        state.active_job_id.unwrap_or_default()
                    ),
                    recoverable: true,
                    next: "Retry with `--queue`, wait for the active job, or stop it with `wrec job stop <id>`.".into(),
                });
            }

            let snapshot = job.snapshot(state.queued_position(id));
            state.jobs.insert(id, job);
            tracing::info!("accepted job {id}");
            (snapshot, should_launch)
        };

        if should_launch {
            launch_job(state.clone(), job.id);
        }

        Ok(json!({
            "job": job,
            "next": if should_launch {
                "Job is starting. Use `wrec job show <id> --json` to inspect it."
            } else {
                "Job is queued. Use `wrec jobs --json` to watch queue position."
            }
        }))
    }

    pub(crate) fn jobs_list(&self) -> Value {
        let jobs = self
            .jobs
            .values()
            .map(|job| job.snapshot(self.queued_position(job.id)))
            .collect::<Vec<_>>();
        json!({ "jobs": jobs, "active_job_id": self.active_job_id })
    }

    pub(crate) fn job_show(&self, id: u64) -> Result<Value, AgentError> {
        let job = self.jobs.get(&id).ok_or_else(|| missing_job_error(id))?;
        Ok(json!({ "job": job.snapshot(self.queued_position(id)) }))
    }

    pub(crate) fn job_logs(&self, id: u64) -> Result<Value, AgentError> {
        let job = self.jobs.get(&id).ok_or_else(|| missing_job_error(id))?;
        Ok(json!({ "job_id": id, "events": job.events }))
    }

    pub(crate) fn job_cancel(state: SharedCoordinator<R>, id: u64) -> Result<Value, AgentError> {
        let mut state = lock_state(&state)?;
        if state.active_job_id == Some(id) {
            return Err(AgentError {
                code: "job_active".into(),
                message: format!("Job {id} is active and cannot be cancelled as a queued job."),
                recoverable: true,
                next: format!("Use `wrec job stop {id}` to stop the active recording."),
            });
        }
        let Some(position) = state.queue.iter().position(|job_id| *job_id == id) else {
            return Err(missing_job_error(id));
        };
        state.queue.remove(position);
        let queued_position = state.queued_position(id);
        let job = state
            .jobs
            .get_mut(&id)
            .ok_or_else(|| missing_job_error(id))?;
        job.mark_cancelled();
        let snapshot = job.snapshot(queued_position);
        state.notify_watchers();
        state.prune_terminal_jobs();
        Ok(json!({ "job": snapshot }))
    }

    pub(crate) fn job_pause(state: SharedCoordinator<R>, id: u64) -> Result<Value, AgentError> {
        let control = {
            let mut state = lock_state(&state)?;
            let job = active_job_mut(&mut state, id)?;
            if job.status != JobStatus::Recording {
                return Err(job_state_error(
                    id,
                    "job_not_recording",
                    format!("Job {id} is {} and cannot be paused.", status_name(&job.status)),
                    "Wait until the job status is recording, or inspect it with `wrec job show <id> --json`.",
                ));
            }
            job.control.clone()
        };

        let Some(control) = control else {
            return Err(missing_job_control_error(id));
        };
        lock_control(&control, id)?
            .pause()
            .map_err(|err| record_control_error("job_pause_failed", id, err.to_string()))?;

        let mut state = lock_state(&state)?;
        let job = active_job_mut(&mut state, id)?;
        job.status = JobStatus::Paused;
        job.push_event(EventLevel::Info, "pause requested");
        let snapshot = job.snapshot(None);
        state.notify_watchers();
        state.emit_watch_event(WatchEvent {
            event: "job.snapshot".into(),
            timestamp_ms: now_ms(),
            job_id: Some(id),
            status: Some(snapshot.status.clone()),
            metrics: None,
            job: Some(snapshot.clone()),
        });
        drop(state);
        notify_job_changed();
        Ok(json!({ "job": snapshot }))
    }

    pub(crate) fn job_resume(state: SharedCoordinator<R>, id: u64) -> Result<Value, AgentError> {
        let control =
            {
                let mut state = lock_state(&state)?;
                let job = active_job_mut(&mut state, id)?;
                if job.status != JobStatus::Paused {
                    return Err(job_state_error(
                    id,
                    "job_not_paused",
                    format!("Job {id} is {} and cannot be resumed.", status_name(&job.status)),
                    "Pause the active job first, or inspect it with `wrec job show <id> --json`.",
                ));
                }
                job.control.clone()
            };

        let Some(control) = control else {
            return Err(missing_job_control_error(id));
        };
        lock_control(&control, id)?
            .resume()
            .map_err(|err| record_control_error("job_resume_failed", id, err.to_string()))?;

        let mut state = lock_state(&state)?;
        let job = active_job_mut(&mut state, id)?;
        job.status = JobStatus::Recording;
        job.push_event(EventLevel::Info, "resume requested");
        let snapshot = job.snapshot(None);
        state.notify_watchers();
        state.emit_watch_event(WatchEvent {
            event: "job.snapshot".into(),
            timestamp_ms: now_ms(),
            job_id: Some(id),
            status: Some(snapshot.status.clone()),
            metrics: None,
            job: Some(snapshot.clone()),
        });
        drop(state);
        notify_job_changed();
        Ok(json!({ "job": snapshot }))
    }

    pub(crate) fn job_stop(state: SharedCoordinator<R>, id: u64) -> Result<Value, AgentError> {
        let control = {
            let mut state = lock_state(&state)?;
            let job = active_job_mut(&mut state, id)?;
            let control = job
                .control
                .clone()
                .ok_or_else(|| missing_job_control_error(id))?;
            job.mark_finishing();
            state.notify_watchers();
            control
        };
        notify_job_changed();

        if let Err(err) = lock_control(&control, id)?.stop() {
            {
                let mut state = lock_state(&state)?;
                if let Ok(job) = active_job_mut(&mut state, id) {
                    job.status = JobStatus::Recording;
                    job.push_event(EventLevel::Error, format!("stop failed: {err}"));
                }
                state.notify_watchers();
            }
            // The finishing notification already went out; announce the
            // revert too so observers re-query instead of trusting it.
            notify_job_changed();
            return Err(record_control_error("job_stop_failed", id, err.to_string()));
        }

        let state = lock_state(&state)?;
        let job = state.jobs.get(&id).ok_or_else(|| missing_job_error(id))?;
        Ok(json!({ "job": job.snapshot(state.queued_position(id)) }))
    }

    fn allocate_job_id(&mut self) -> u64 {
        self.next_job_id = self.next_job_id.saturating_add(1);
        self.next_job_id
    }

    fn queued_position(&self, id: u64) -> Option<usize> {
        self.queue
            .iter()
            .position(|job_id| *job_id == id)
            .map(|index| index + 1)
    }
}

fn recording_overrides(options: &RecordingOptions) -> RecordingOverrides {
    RecordingOverrides {
        source_kind: options.source_kind,
        fps: options.fps,
        codec: options.codec,
        quality: options.quality,
        resolution: options.resolution,
        output_dir: options.output_dir.clone(),
        include_cursor: options.include_cursor,
        include_system_audio: options.include_system_audio,
        include_microphone: options.include_microphone,
        hide_wrec: options.hide_wrec,
        show_mic_indicator: options.show_mic_indicator,
    }
}

pub(crate) fn lock_state<R: RecordingRuntime>(
    state: &SharedCoordinator<R>,
) -> Result<MutexGuard<'_, Coordinator<R>>, AgentError> {
    state.lock().map_err(|_| AgentError {
        code: "daemon_state_poisoned".into(),
        message: "Daemon state lock was poisoned by an earlier internal failure.".into(),
        recoverable: true,
        next: "Stop active recordings if possible, then restart the daemon.".into(),
    })
}

fn list_targets_with_cache<R: RecordingRuntime>(
    state: &SharedCoordinator<R>,
    allow_active_cache: bool,
) -> Result<Vec<CaptureTarget>, AgentError> {
    if allow_active_cache {
        if let Some(targets) = {
            let state = lock_state(state)?;
            (state.active_job_id.is_some() && !state.target_cache.is_empty())
                .then(|| state.target_cache.clone())
        } {
            return Ok(targets);
        }
    }

    let _guard = target_list_lock().lock().map_err(|_| AgentError {
        code: "target_listing_lock_poisoned".into(),
        message: "Target listing lock was poisoned by an earlier internal failure.".into(),
        recoverable: true,
        next: "Restart the daemon and retry target listing.".into(),
    })?;

    if allow_active_cache {
        if let Some(targets) = {
            let state = lock_state(state)?;
            (state.active_job_id.is_some() && !state.target_cache.is_empty())
                .then(|| state.target_cache.clone())
        } {
            return Ok(targets);
        }
    }

    let runtime = lock_state(state)?.runtime.clone();
    let targets = runtime.list_targets()?;
    lock_state(state)?.target_cache = targets.clone();
    Ok(targets)
}

fn launch_job<R: RecordingRuntime>(state: SharedCoordinator<R>, job_id: u64) {
    let runtime = match lock_state(&state).map(|state| state.runtime.clone()) {
        Ok(runtime) => runtime,
        Err(err) => {
            tracing::error!("job {job_id} launch failed: {}", err.message);
            finish_job_failed(
                &state,
                job_id,
                format!("recording failed to launch: {}", err.message),
            );
            launch_next_queued_job(state.clone());
            return;
        }
    };
    let (tx, rx) = mpsc::channel();
    let engine = Arc::new(Mutex::new(runtime.new_engine(tx)));
    let job_parts = {
        let mut state = match lock_state(&state) {
            Ok(state) => state,
            Err(err) => {
                tracing::error!("job {job_id} launch failed: {}", err.message);
                finish_job_failed(
                    &state,
                    job_id,
                    format!("recording failed to launch: {}", err.message),
                );
                launch_next_queued_job(state.clone());
                return;
            }
        };
        let Some(job) = state.jobs.get_mut(&job_id) else {
            return;
        };
        if job.is_terminal() {
            return;
        }
        job.status = JobStatus::Starting;
        job.started_at_ms.get_or_insert_with(now_ms);
        job.control = Some(engine.clone());
        (
            job.target.clone(),
            job.settings.clone(),
            job.duration_ms,
            engine,
            rx,
        )
    };

    thread::spawn(move || {
        let (target, settings, duration_ms, engine, rx) = job_parts;
        run_job(
            state.clone(),
            job_id,
            target,
            settings,
            duration_ms,
            engine,
            rx,
        );
        launch_next_queued_job(state);
    });
}

fn run_job<R: RecordingRuntime>(
    state: SharedCoordinator<R>,
    job_id: u64,
    target: CaptureTarget,
    settings: domain::RecorderSettings,
    duration_ms: Option<u64>,
    engine: Arc<Mutex<R::Engine>>,
    rx: mpsc::Receiver<RecorderEvent>,
) {
    tracing::info!("job {job_id} starting");

    if settings.include_microphone {
        let runtime = lock_state(&state).map(|state| state.runtime.clone());
        match runtime {
            Ok(runtime) => {
                if let Err(message) = ensure_microphone_permission(&state, job_id, &runtime) {
                    finish_job_failed(&state, job_id, message);
                    return;
                }
            }
            Err(err) => {
                finish_job_failed(&state, job_id, err.message);
                return;
            }
        }
    }

    let start_result = match lock_control(&engine, job_id) {
        Ok(mut engine) => engine.start(target, settings),
        Err(err) => {
            finish_job_failed(&state, job_id, err.message);
            return;
        }
    };
    if let Err(err) = start_result {
        drain_recorder_events(&state, job_id, &rx);
        finish_job_failed(&state, job_id, format!("recording failed to start: {err}"));
        return;
    }

    if let Ok(mut state) = lock_state(&state) {
        let snap = if let Some(job) = state.jobs.get_mut(&job_id) {
            job.mark_recording();
            Some(job.snapshot(None))
        } else {
            None
        };
        if let Some(snap) = snap {
            state.emit_watch_event(WatchEvent {
                event: "job.snapshot".into(),
                timestamp_ms: now_ms(),
                job_id: Some(job_id),
                status: Some(snap.status.clone()),
                metrics: None,
                job: Some(snap),
            });
        }
        state.notify_watchers();
    }
    notify_job_changed();

    let deadline = duration_ms.map(|ms| Instant::now() + Duration::from_millis(ms));
    let mut duration_stop_requested = false;
    loop {
        let recv_result = match (deadline, duration_stop_requested) {
            (Some(deadline), false) => {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    Err(mpsc::RecvTimeoutError::Timeout)
                } else {
                    rx.recv_timeout(remaining)
                }
            }
            _ => rx.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected),
        };
        match recv_result {
            Ok(event) => {
                let done = handle_recorder_event(&state, job_id, event);
                if done {
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                finish_job_failed(&state, job_id, "recorder event channel closed");
                break;
            }
        }

        if let Some(deadline) = deadline {
            if !duration_stop_requested && Instant::now() >= deadline {
                duration_stop_requested = true;
                append_job_message(
                    &state,
                    job_id,
                    EventLevel::Info,
                    "duration elapsed; stopping",
                );
                let _ = lock_control(&engine, job_id).and_then(|mut engine| {
                    engine.stop().map_err(|err| {
                        record_control_error("job_stop_failed", job_id, err.to_string())
                    })
                });
            }
        }
    }
}

fn drain_recorder_events<R: RecordingRuntime>(
    state: &SharedCoordinator<R>,
    job_id: u64,
    rx: &mpsc::Receiver<RecorderEvent>,
) {
    while let Ok(event) = rx.try_recv() {
        handle_recorder_event(state, job_id, event);
    }
}

fn handle_recorder_event<R: RecordingRuntime>(
    state: &SharedCoordinator<R>,
    job_id: u64,
    event: RecorderEvent,
) -> bool {
    let mut state = match lock_state(state) {
        Ok(state) => state,
        Err(err) => {
            tracing::error!("job {job_id} event failed: {}", err.message);
            return true;
        }
    };
    let backend_event = state.backend.handle_recorder_event(&event);
    let active_matches = state.active_job_id == Some(job_id);
    let job = match state.jobs.get_mut(&job_id) {
        Some(job) => job,
        None => return true,
    };
    if job.is_terminal() {
        if active_matches {
            state.active_job_id = None;
        }
        return true;
    }

    let mut watch_to_emit: Option<WatchEvent> = None;
    let done = match backend_event {
        BackendEvent::Starting { output_path, .. } => {
            job.output_path = Some(output_path.clone());
            job.push_event(
                EventLevel::Info,
                format!("starting capture -> {}", output_path.display()),
            );
            false
        }
        BackendEvent::Started => {
            job.push_event(EventLevel::Info, "recording started".to_string());
            let snap = job.snapshot(None);
            watch_to_emit = Some(WatchEvent {
                event: "job.snapshot".into(),
                timestamp_ms: now_ms(),
                job_id: Some(job_id),
                status: Some(snap.status.clone()),
                metrics: None,
                job: Some(snap),
            });
            false
        }
        BackendEvent::Log { message, .. } => {
            job.push_event(EventLevel::Info, message);
            false
        }
        BackendEvent::Metrics { metrics, .. } => {
            let status = job.status.clone();
            job.push_metrics(metrics.clone());
            watch_to_emit = Some(WatchEvent {
                event: "job.metrics".into(),
                timestamp_ms: now_ms(),
                job_id: Some(job_id),
                status: Some(status),
                metrics: Some(metrics),
                job: None,
            });
            false
        }
        BackendEvent::Failed { message, .. } => {
            job.mark_failed(message);
            let snap = job.snapshot(None);
            watch_to_emit = Some(WatchEvent {
                event: "job.finished".into(),
                timestamp_ms: now_ms(),
                job_id: Some(job_id),
                status: Some(snap.status.clone()),
                metrics: None,
                job: Some(snap),
            });
            if active_matches {
                state.active_job_id = None;
            }
            true
        }
        BackendEvent::Exited {
            success,
            status,
            output_path,
            ..
        } => {
            job.output_path = output_path.or_else(|| job.output_path.clone());
            if success {
                job.mark_completed(format!("capture engine exited: {status}"));
            } else {
                job.mark_failed(format!("capture engine exited: {status}"));
            }
            let snap = job.snapshot(None);
            watch_to_emit = Some(WatchEvent {
                event: "job.finished".into(),
                timestamp_ms: now_ms(),
                job_id: Some(job_id),
                status: Some(snap.status.clone()),
                metrics: None,
                job: Some(snap),
            });
            if active_matches {
                state.active_job_id = None;
            }
            true
        }
    };
    state.notify_watchers();
    if let Some(ev) = watch_to_emit {
        state.emit_watch_event(ev);
    }
    if done {
        state.prune_terminal_jobs();
        drop(state);
        notify_job_changed();
    }
    done
}

fn stable_clip_id(path: &std::path::Path) -> u64 {
    // FNV-1a 64-bit hash of path so disk-scanned clips keep stable numeric ids.
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in path.as_os_str().as_encoded_bytes() {
        hash ^= u64::from(*b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash & 0x7FFF_FFFF_FFFF_FFFF
}

fn finish_job_failed<R: RecordingRuntime>(
    state: &SharedCoordinator<R>,
    job_id: u64,
    message: impl Into<String>,
) {
    let mut state = match state.lock() {
        Ok(state) => state,
        Err(err) => {
            tracing::warn!("job {job_id} fail handling recovered poisoned state");
            state.clear_poison();
            err.into_inner()
        }
    };
    if let Some(job) = state.jobs.get_mut(&job_id) {
        job.mark_failed(message);
    }
    if state.active_job_id == Some(job_id) {
        state.active_job_id = None;
    }
    state.notify_watchers();
    state.prune_terminal_jobs();
    drop(state);
    notify_job_changed();
}

/// Recording with the microphone needs mic access before the capture engine
/// launches: the engine's start handshake times out in seconds, far shorter
/// than a person needs to read and answer the system permission dialog.
fn ensure_microphone_permission<R: RecordingRuntime>(
    state: &SharedCoordinator<R>,
    job_id: u64,
    runtime: &R,
) -> Result<(), String> {
    let status = runtime
        .microphone_permission_status()
        .map_err(|err| err.message)?;
    if status.is_granted() {
        return Ok(());
    }

    append_job_message(
        state,
        job_id,
        EventLevel::Info,
        "microphone access not granted; approve the system dialog if one appears",
    );
    let status = runtime
        .request_microphone_permission()
        .map_err(|err| err.message)?;
    if status.is_granted() {
        append_job_message(state, job_id, EventLevel::Info, "microphone access granted");
        return Ok(());
    }

    // macOS never re-shows the dialog once access is denied, so take the user
    // to the settings pane instead of leaving them a URL to copy.
    match runtime.open_microphone_settings() {
        Ok(()) => Err(
            "microphone access is denied. System Settings was opened at \
            Privacy & Security > Microphone — enable the app that launched wrec \
            (your terminal or Wrec), then retry, or record with --no-mic."
                .into(),
        ),
        Err(_) => Err(
            "microphone access is denied. Enable it in System Settings > Privacy & Security > Microphone \
            (open \"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone\"), \
            then retry, or record with --no-mic."
                .into(),
        ),
    }
}

fn append_job_message<R: RecordingRuntime>(
    state: &SharedCoordinator<R>,
    job_id: u64,
    level: EventLevel,
    message: impl Into<String>,
) {
    if let Ok(mut state) = lock_state(state) {
        if let Some(job) = state.jobs.get_mut(&job_id) {
            job.push_event(level, message);
        }
        state.notify_watchers();
    }
}

fn launch_next_queued_job<R: RecordingRuntime>(state: SharedCoordinator<R>) {
    let next_job = {
        let mut state = match lock_state(&state) {
            Ok(state) => state,
            Err(err) => {
                tracing::error!("queue launch failed: {}", err.message);
                return;
            }
        };
        if state.active_job_id.is_some() {
            None
        } else {
            let next = loop {
                let Some(job_id) = state.queue.pop_front() else {
                    break None;
                };
                if state
                    .jobs
                    .get(&job_id)
                    .is_some_and(|job| job.status == JobStatus::Queued)
                {
                    break Some(job_id);
                }
            };
            if let Some(job_id) = next {
                state.active_job_id = Some(job_id);
            }
            next
        }
    };

    if let Some(job_id) = next_job {
        launch_job(state, job_id);
    }
}

fn active_job_mut<R: RecordingRuntime>(
    state: &mut Coordinator<R>,
    id: u64,
) -> Result<&mut JobRecord<R::Engine>, AgentError> {
    if state.active_job_id != Some(id) {
        return Err(AgentError {
            code: "job_not_active".into(),
            message: format!("Job {id} is not the active recording."),
            recoverable: true,
            next: "Use `wrec jobs --json` to find the active job, or `wrec job cancel <id>` for queued jobs.".into(),
        });
    }
    state.jobs.get_mut(&id).ok_or_else(|| missing_job_error(id))
}

fn lock_control<E>(control: &Arc<Mutex<E>>, id: u64) -> Result<MutexGuard<'_, E>, AgentError> {
    control.lock().map_err(|_| AgentError {
        code: "job_control_poisoned".into(),
        message: format!("Job {id} recorder control lock was poisoned."),
        recoverable: true,
        next: format!("Inspect `wrec job show {id} --json`; if it is stuck, restart the daemon."),
    })
}

fn target_list_lock() -> &'static Mutex<()> {
    TARGET_LIST_LOCK.get_or_init(|| Mutex::new(()))
}

/// The menu bar app has zero idle polling by design, so it only learns about
/// jobs it didn't start itself (e.g. a CLI recording) by observing this. No
/// payload: observers just re-query `wrec jobs`/`job show`, so a stale or
/// coalesced delivery is harmless.
fn notify_job_changed() {
    macos::post_distributed_notification(&Channel::current().notification_name("job-changed"));
}

fn job_state_error(
    id: u64,
    code: &str,
    message: impl Into<String>,
    next: impl Into<String>,
) -> AgentError {
    AgentError {
        code: code.into(),
        message: message.into(),
        recoverable: true,
        next: next.into().replace("<id>", &id.to_string()),
    }
}

fn missing_job_control_error(id: u64) -> AgentError {
    AgentError {
        code: "job_control_missing".into(),
        message: format!("Job {id} does not have an active recorder handle."),
        recoverable: true,
        next: "Wait for the job to fail or inspect `wrec job show <id> --json`.".into(),
    }
}

fn record_control_error(code: &str, id: u64, message: String) -> AgentError {
    AgentError {
        code: code.into(),
        message,
        recoverable: true,
        next: format!(
            "Inspect `wrec job show {id} --json`; if the capture engine is stuck, restart the daemon."
        ),
    }
}

fn status_name(status: &JobStatus) -> &'static str {
    match status {
        JobStatus::Queued => "queued",
        JobStatus::Starting => "starting",
        JobStatus::Recording => "recording",
        JobStatus::Paused => "paused",
        JobStatus::Finishing => "finishing",
        JobStatus::Completed => "completed",
        JobStatus::Failed => "failed",
        JobStatus::Cancelled => "cancelled",
    }
}

pub(crate) fn missing_job_error(id: u64) -> AgentError {
    AgentError {
        code: "job_not_found".into(),
        message: format!("No job with id {id} is known to this daemon."),
        recoverable: true,
        next: "Run `wrec jobs --json` to list jobs known to the current daemon.".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{env_lock, isolate_env, FakeRuntime};
    use control::{JobSnapshot, RecordingOptions, TargetSelector};
    use domain::{CaptureSourceKind, PermissionStatus};

    #[test]
    fn queued_job_launches_after_active_job_stops() {
        let _guard = env_lock();
        isolate_env();
        let state = Arc::new(Mutex::new(Coordinator::new(FakeRuntime::new())));
        let first = start_job(state.clone()).id;
        wait_for_status(&state, first, JobStatus::Recording);

        let second = start_job(state.clone()).id;
        assert_eq!(
            lock_state(&state)
                .unwrap()
                .jobs
                .get(&second)
                .unwrap()
                .status,
            JobStatus::Queued
        );

        Coordinator::job_stop(state.clone(), first).unwrap();
        wait_for_status(&state, first, JobStatus::Completed);
        wait_for_status(&state, second, JobStatus::Recording);

        Coordinator::job_stop(state.clone(), second).unwrap();
        wait_for_status(&state, second, JobStatus::Completed);
    }

    #[test]
    fn queued_job_can_be_cancelled() {
        let _guard = env_lock();
        isolate_env();
        let state = Arc::new(Mutex::new(Coordinator::new(FakeRuntime::new())));
        let first = start_job(state.clone()).id;
        wait_for_status(&state, first, JobStatus::Recording);
        let second = start_job(state.clone()).id;

        Coordinator::job_cancel(state.clone(), second).unwrap();
        assert_eq!(
            lock_state(&state)
                .unwrap()
                .jobs
                .get(&second)
                .unwrap()
                .status,
            JobStatus::Cancelled
        );

        Coordinator::job_stop(state.clone(), first).unwrap();
        wait_for_status(&state, first, JobStatus::Completed);
    }

    #[test]
    fn active_job_pause_resume_and_stop_are_state_checked() {
        let _guard = env_lock();
        isolate_env();
        let state = Arc::new(Mutex::new(Coordinator::new(FakeRuntime::new())));
        let job_id = start_job(state.clone()).id;
        wait_for_status(&state, job_id, JobStatus::Recording);

        Coordinator::job_pause(state.clone(), job_id).unwrap();
        assert_eq!(job_status(&state, job_id), JobStatus::Paused);
        assert_eq!(
            Coordinator::job_pause(state.clone(), job_id)
                .unwrap_err()
                .code,
            "job_not_recording"
        );

        Coordinator::job_resume(state.clone(), job_id).unwrap();
        assert_eq!(job_status(&state, job_id), JobStatus::Recording);
        Coordinator::job_stop(state.clone(), job_id).unwrap();
        wait_for_status(&state, job_id, JobStatus::Completed);
    }

    #[test]
    fn targets_list_uses_cache_while_recording() {
        let _guard = env_lock();
        isolate_env();
        let runtime = FakeRuntime::new();
        let state = Arc::new(Mutex::new(Coordinator::new(runtime.clone())));

        Coordinator::targets_list(state.clone()).unwrap();
        assert_eq!(runtime.list_calls(), 1);

        let job_id = start_job(state.clone()).id;
        wait_for_status(&state, job_id, JobStatus::Recording);
        let calls_after_start = runtime.list_calls();

        Coordinator::targets_list(state.clone()).unwrap();
        assert_eq!(runtime.list_calls(), calls_after_start);

        Coordinator::job_stop(state.clone(), job_id).unwrap();
        wait_for_status(&state, job_id, JobStatus::Completed);
    }

    #[test]
    fn mic_job_skips_permission_request_when_already_granted() {
        let _guard = env_lock();
        isolate_env();
        let runtime = FakeRuntime::new();
        let state = Arc::new(Mutex::new(Coordinator::new(runtime.clone())));

        let job_id = start_mic_job(state.clone()).id;
        wait_for_status(&state, job_id, JobStatus::Recording);
        assert_eq!(runtime.mic_requests(), 0);

        Coordinator::job_stop(state.clone(), job_id).unwrap();
        wait_for_status(&state, job_id, JobStatus::Completed);
    }

    #[test]
    fn mic_job_records_after_permission_dialog_grants_access() {
        let _guard = env_lock();
        isolate_env();
        let runtime = FakeRuntime::new();
        runtime.set_mic_permission(PermissionStatus::Missing, PermissionStatus::Granted);
        let state = Arc::new(Mutex::new(Coordinator::new(runtime.clone())));

        let job_id = start_mic_job(state.clone()).id;
        wait_for_status(&state, job_id, JobStatus::Recording);
        assert_eq!(runtime.mic_requests(), 1);
        assert!(job_messages(&state, job_id)
            .iter()
            .any(|message| message.contains("approve the system dialog")));

        Coordinator::job_stop(state.clone(), job_id).unwrap();
        wait_for_status(&state, job_id, JobStatus::Completed);
    }

    #[test]
    fn mic_job_fails_with_settings_hint_when_permission_denied() {
        let _guard = env_lock();
        isolate_env();
        let runtime = FakeRuntime::new();
        runtime.set_mic_permission(PermissionStatus::Missing, PermissionStatus::Missing);
        let state = Arc::new(Mutex::new(Coordinator::new(runtime.clone())));

        let job_id = start_mic_job(state.clone()).id;
        wait_for_status(&state, job_id, JobStatus::Failed);
        assert_eq!(runtime.mic_requests(), 1);
        assert_eq!(runtime.mic_settings_opens(), 1);
        let messages = job_messages(&state, job_id);
        assert!(messages
            .iter()
            .any(|message| message.contains("System Settings was opened")));
        assert!(messages.iter().any(|message| message.contains("--no-mic")));
    }

    fn start_job(state: SharedCoordinator<FakeRuntime>) -> JobSnapshot {
        start_job_with_options(
            state,
            RecordingOptions {
                output_dir: Some(std::env::temp_dir()),
                ..RecordingOptions::default()
            },
        )
    }

    fn start_mic_job(state: SharedCoordinator<FakeRuntime>) -> JobSnapshot {
        start_job_with_options(
            state,
            RecordingOptions {
                output_dir: Some(std::env::temp_dir()),
                include_microphone: Some(true),
                ..RecordingOptions::default()
            },
        )
    }

    fn start_job_with_options(
        state: SharedCoordinator<FakeRuntime>,
        options: RecordingOptions,
    ) -> JobSnapshot {
        let value = Coordinator::record_start(
            state,
            StartRecordingParams {
                selector: Some(TargetSelector::Id {
                    kind: CaptureSourceKind::Display,
                    id: 1,
                }),
                options,
                duration_ms: None,
                queue: true,
            },
        )
        .unwrap();

        serde_json::from_value(value.get("job").unwrap().clone()).unwrap()
    }

    fn job_messages(state: &SharedCoordinator<FakeRuntime>, job_id: u64) -> Vec<String> {
        lock_state(state)
            .unwrap()
            .jobs
            .get(&job_id)
            .unwrap()
            .events
            .iter()
            .map(|event| event.message.clone())
            .collect()
    }

    fn wait_for_status(state: &SharedCoordinator<FakeRuntime>, job_id: u64, status: JobStatus) {
        for _ in 0..50 {
            if job_status(state, job_id) == status {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!(
            "job {job_id} did not reach {status:?}; last status was {:?}",
            job_status(state, job_id)
        );
    }

    fn job_status(state: &SharedCoordinator<FakeRuntime>, job_id: u64) -> JobStatus {
        lock_state(state)
            .unwrap()
            .jobs
            .get(&job_id)
            .unwrap()
            .status
            .clone()
    }
}
