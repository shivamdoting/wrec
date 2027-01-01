use domain::{
    CaptureDimensions, CaptureSourceKind, CaptureTarget, PermissionStatus, RecorderEngine,
    RecorderError, RecorderEvent, RecorderMetrics, RecorderSettings, RecordingSession, Result,
};

static LAST_SESSION_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

#[derive(Default)]
pub struct MacosRecorder {
    active: Option<RecordingSession>,
    events: Option<std::sync::mpsc::Sender<RecorderEvent>>,
}

impl MacosRecorder {
    pub fn new(events: std::sync::mpsc::Sender<RecorderEvent>) -> Self {
        Self {
            active: None,
            events: Some(events),
        }
    }

    fn emit(&self, event: RecorderEvent) {
        if let Some(events) = &self.events {
            let _ = events.send(event);
        }
    }

    fn emit_log(&self, session_id: Option<u64>, message: impl Into<String>) {
        self.emit(RecorderEvent::Log {
            session_id,
            message: message.into(),
        });
    }

    pub fn screen_recording_permission_status(&self) -> Result<PermissionStatus> {
        platform::screen_recording_permission_status()
    }

    pub fn request_screen_recording_permission(&self) -> Result<PermissionStatus> {
        platform::request_screen_recording_permission()
    }
}

pub fn microphone_permission_status() -> Result<PermissionStatus> {
    platform::microphone_permission_status()
}

pub fn request_microphone_permission() -> Result<PermissionStatus> {
    platform::request_microphone_permission()
}

pub fn open_microphone_privacy_settings() -> Result<()> {
    platform::open_microphone_privacy_settings()
}

/// Tells any listening app (the menu bar UI, if one is running) that a job's
/// status changed, so it can re-query the daemon instead of polling at idle.
pub fn post_distributed_notification(name: &str) {
    platform::post_distributed_notification(name);
}

impl RecorderEngine for MacosRecorder {
    fn list_targets(&self) -> Result<Vec<CaptureTarget>> {
        platform::list_targets()
    }

    fn start(
        &mut self,
        target: CaptureTarget,
        settings: RecorderSettings,
    ) -> Result<RecordingSession> {
        let session_id = next_session_id();
        let output_path = recording_output_path(&settings);
        self.emit(RecorderEvent::Starting {
            session_id,
            target: target.clone(),
            settings: settings.clone(),
            output_path: output_path.clone(),
        });
        let session = match platform::start_recording(
            session_id,
            target,
            settings,
            output_path,
            self.events.clone(),
        ) {
            Ok(session) => session,
            Err(err) => {
                self.emit(RecorderEvent::Failed {
                    session_id: Some(session_id),
                    message: err.to_string(),
                });
                return Err(err);
            }
        };
        self.active = Some(session.clone());
        self.emit_log(
            Some(session.id),
            format!("recording output: {}", session.output_path.display()),
        );
        Ok(session)
    }

    fn stop(&mut self) -> Result<()> {
        let session_id = self.active.as_ref().map(|session| session.id);
        self.emit_log(session_id, "stopping recording");
        platform::stop_recording()?;
        self.active = None;
        self.emit_log(session_id, "recording stopped");
        Ok(())
    }

    fn pause(&mut self) -> Result<()> {
        let session_id = self.active.as_ref().map(|session| session.id);
        self.emit_log(session_id, "pausing recording");
        platform::pause_recording()?;
        self.emit_log(session_id, "recording pause requested");
        Ok(())
    }

    fn resume(&mut self) -> Result<()> {
        let session_id = self.active.as_ref().map(|session| session.id);
        self.emit_log(session_id, "resuming recording");
        platform::resume_recording()?;
        self.emit_log(session_id, "recording resume requested");
        Ok(())
    }
}

impl Drop for MacosRecorder {
    fn drop(&mut self) {
        if self.owns_active_session() {
            let _ = platform::stop_recording();
        }
    }
}

impl MacosRecorder {
    fn owns_active_session(&self) -> bool {
        self.active.is_some()
    }
}

fn next_session_id() -> u64 {
    use std::time::{SystemTime, UNIX_EPOCH};

    let now_micros = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_micros().min(u64::MAX as u128) as u64)
        .unwrap_or_default();

    loop {
        let current = LAST_SESSION_ID.load(std::sync::atomic::Ordering::Relaxed);
        let next = now_micros.max(current.saturating_add(1));
        if LAST_SESSION_ID
            .compare_exchange(
                current,
                next,
                std::sync::atomic::Ordering::Relaxed,
                std::sync::atomic::Ordering::Relaxed,
            )
            .is_ok()
        {
            return next;
        }
    }
}

fn recording_output_path(settings: &RecorderSettings) -> std::path::PathBuf {
    let ts = chrono_like_timestamp();
    let candidate = settings.output_dir.join(format!("wrec-{ts}.mov"));
    if !candidate.exists() {
        return candidate;
    }
    for n in 1u64..10_000 {
        let next = settings.output_dir.join(format!("wrec-{ts}-{n}.mov"));
        if !next.exists() {
            return next;
        }
    }
    settings
        .output_dir
        .join(format!("wrec-{ts}-{}.mov", next_session_id()))
}

fn chrono_like_timestamp() -> String {
    use std::time::{SystemTime, UNIX_EPOCH};
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or_default();
    secs.to_string()
}

#[cfg(target_os = "macos")]
mod platform {
    use super::*;
    use domain::{Codec, Quality, Resolution};
    use std::ffi::{c_char, c_int, c_void, CStr, CString};
    use std::os::unix::ffi::OsStrExt;
    use std::process::{Command, Stdio};
    use std::sync::{mpsc, Mutex, OnceLock};

    const WREC_EX_NOPERM: c_int = 77;

    #[repr(C)]
    struct WrecSession {
        _private: [u8; 0],
    }

    #[repr(C)]
    #[derive(Copy, Clone, PartialEq, Eq)]
    #[allow(dead_code)]
    enum WrecPermStatus {
        Missing = 0,
        Granted = 1,
        Unknown = 2,
    }

    #[repr(C)]
    #[derive(Copy, Clone, PartialEq, Eq)]
    #[allow(dead_code)]
    enum WrecTargetKind {
        Display = 0,
        Window = 1,
    }

    type WrecTargetCb = extern "C" fn(*mut c_void, WrecTargetKind, u64, *const c_char);

    #[repr(C)]
    struct WrecStartConfig {
        output_path: *const c_char,
        fps: u32,
        include_cursor: bool,
        is_window: bool,
        target_id: u32,
        is_hevc: bool,
        quality_tier: c_int,
        resolution_tier: c_int,
        include_system_audio: bool,
        hide_wrec: bool,
        include_microphone: bool,
    }

    #[repr(C)]
    struct WrecCallbacks {
        ctx: *mut c_void,
        on_started: extern "C" fn(*mut c_void, i64, i64, i64, i64),
        on_metrics: extern "C" fn(*mut c_void, u64, u64, u64, u64),
        on_log: extern "C" fn(*mut c_void, *const c_char),
        on_failed: extern "C" fn(*mut c_void, *const c_char),
        on_external_stop: extern "C" fn(*mut c_void, bool, *const c_char),
    }

    extern "C" {
        fn wrec_screen_permission_status() -> WrecPermStatus;
        fn wrec_request_screen_permission() -> WrecPermStatus;
        fn wrec_mic_permission_status() -> WrecPermStatus;
        fn wrec_request_mic_permission() -> WrecPermStatus;
        fn wrec_post_distributed_notification(name: *const c_char);
        fn wrec_list_targets(
            cb: WrecTargetCb,
            ctx: *mut c_void,
            err_buf: *mut c_char,
            err_cap: usize,
        ) -> c_int;
        fn wrec_start_recording(
            cfg: *const WrecStartConfig,
            cbs: *const WrecCallbacks,
            err_buf: *mut c_char,
            err_cap: usize,
        ) -> *mut WrecSession;
        fn wrec_pause_recording(session: *mut WrecSession) -> c_int;
        fn wrec_resume_recording(session: *mut WrecSession) -> c_int;
        fn wrec_stop_recording(
            session: *mut WrecSession,
            err_buf: *mut c_char,
            err_cap: usize,
        ) -> c_int;
    }

    struct CallbackContext {
        session_id: u64,
        events: Option<mpsc::Sender<RecorderEvent>>,
    }

    struct ActiveRecording {
        ptr: *mut WrecSession,
        cb_ctx: *mut CallbackContext,
        session_id: u64,
        events: Option<mpsc::Sender<RecorderEvent>>,
    }

    // SAFETY: `WrecSession` is thread-safe across start/pause/resume/stop, and
    // access to `ActiveRecording` is serialized by `ACTIVE`.
    unsafe impl Send for ActiveRecording {}

    static ACTIVE: OnceLock<Mutex<Option<ActiveRecording>>> = OnceLock::new();

    fn active_slot() -> &'static Mutex<Option<ActiveRecording>> {
        ACTIVE.get_or_init(|| Mutex::new(None))
    }

    fn map_perm(st: WrecPermStatus) -> PermissionStatus {
        match st {
            WrecPermStatus::Granted => PermissionStatus::Granted,
            WrecPermStatus::Missing => PermissionStatus::Missing,
            WrecPermStatus::Unknown => PermissionStatus::Unknown,
        }
    }

    pub fn screen_recording_permission_status() -> Result<PermissionStatus> {
        Ok(map_perm(unsafe { wrec_screen_permission_status() }))
    }

    pub fn request_screen_recording_permission() -> Result<PermissionStatus> {
        Ok(map_perm(unsafe { wrec_request_screen_permission() }))
    }

    pub fn microphone_permission_status() -> Result<PermissionStatus> {
        Ok(map_perm(unsafe { wrec_mic_permission_status() }))
    }

    pub fn request_microphone_permission() -> Result<PermissionStatus> {
        Ok(map_perm(unsafe { wrec_request_mic_permission() }))
    }

    pub fn open_microphone_privacy_settings() -> Result<()> {
        let status = Command::new("/usr/bin/open")
            .arg("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map_err(|err| {
                RecorderError::Backend(format!("failed to open System Settings: {err}"))
            })?;
        if !status.success() {
            return Err(RecorderError::Backend(format!(
                "failed to open System Settings: open exited with {status}"
            )));
        }
        Ok(())
    }

    pub fn post_distributed_notification(name: &str) {
        if let Ok(cname) = CString::new(name) {
            unsafe { wrec_post_distributed_notification(cname.as_ptr()) };
        }
    }

    extern "C" fn collect_target(
        ctx: *mut c_void,
        kind: WrecTargetKind,
        id: u64,
        name: *const c_char,
    ) {
        if ctx.is_null() {
            return;
        }
        let targets = unsafe { &mut *(ctx as *mut Vec<CaptureTarget>) };
        let name_str = if name.is_null() {
            "Unknown".to_string()
        } else {
            unsafe { CStr::from_ptr(name) }
                .to_string_lossy()
                .into_owned()
        };
        targets.push(CaptureTarget {
            id,
            name: name_str,
            kind: match kind {
                WrecTargetKind::Display => CaptureSourceKind::Display,
                WrecTargetKind::Window => CaptureSourceKind::Window,
            },
        });
    }

    pub fn list_targets() -> Result<Vec<CaptureTarget>> {
        let mut targets = Vec::new();
        let mut err_buf = [0 as c_char; 256];
        let rc = unsafe {
            wrec_list_targets(
                collect_target,
                (&mut targets as *mut Vec<CaptureTarget>).cast(),
                err_buf.as_mut_ptr(),
                err_buf.len(),
            )
        };
        if rc == WREC_EX_NOPERM {
            return Err(RecorderError::MissingScreenRecordingPermission);
        }
        if rc != 0 {
            let msg = unsafe { CStr::from_ptr(err_buf.as_ptr()) }
                .to_string_lossy()
                .into_owned();
            return Err(RecorderError::Backend(format!(
                "target listing failed: {msg}"
            )));
        }

        if targets.is_empty() {
            targets.push(CaptureTarget {
                id: 0,
                name: "Main Display".to_string(),
                kind: CaptureSourceKind::Display,
            });
        }
        Ok(targets)
    }

    extern "C" fn cb_started(
        ctx: *mut c_void,
        native_width: i64,
        native_height: i64,
        output_width: i64,
        output_height: i64,
    ) {
        if ctx.is_null() {
            return;
        }
        let cb = unsafe { &*(ctx as *const CallbackContext) };
        if let Some(tx) = &cb.events {
            let _ = tx.send(RecorderEvent::Started {
                session_id: cb.session_id,
                dimensions: Some(CaptureDimensions {
                    native_width,
                    native_height,
                    output_width,
                    output_height,
                }),
            });
        }
    }

    extern "C" fn cb_metrics(
        ctx: *mut c_void,
        elapsed_secs: u64,
        output_bytes: u64,
        frames: u64,
        dropped_frames: u64,
    ) {
        if ctx.is_null() {
            return;
        }
        let cb = unsafe { &*(ctx as *const CallbackContext) };
        let estimated_bitrate_mbps = if elapsed_secs > 0 {
            output_bytes as f32 * 8.0 / elapsed_secs as f32 / 1_000_000.0
        } else {
            0.0
        };
        if let Some(tx) = &cb.events {
            let _ = tx.send(RecorderEvent::Metrics {
                session_id: cb.session_id,
                metrics: RecorderMetrics {
                    elapsed_secs,
                    output_bytes,
                    estimated_bitrate_mbps,
                    frames: Some(frames),
                    dropped_frames: Some(dropped_frames),
                },
            });
        }
    }

    extern "C" fn cb_log(ctx: *mut c_void, message: *const c_char) {
        if ctx.is_null() || message.is_null() {
            return;
        }
        let cb = unsafe { &*(ctx as *const CallbackContext) };
        let msg = unsafe { CStr::from_ptr(message) }
            .to_string_lossy()
            .into_owned();
        tracing::debug!(target: "capture_engine", "{msg}");
        if let Some(tx) = &cb.events {
            let _ = tx.send(RecorderEvent::Log {
                session_id: Some(cb.session_id),
                message: msg,
            });
        }
    }

    extern "C" fn cb_failed(ctx: *mut c_void, message: *const c_char) {
        if ctx.is_null() || message.is_null() {
            return;
        }
        let cb = unsafe { &*(ctx as *const CallbackContext) };
        let msg = unsafe { CStr::from_ptr(message) }
            .to_string_lossy()
            .into_owned();
        if let Some(tx) = &cb.events {
            let _ = tx.send(RecorderEvent::Failed {
                session_id: Some(cb.session_id),
                message: msg,
            });
        }
    }

    extern "C" fn cb_external_stop(ctx: *mut c_void, user_stopped: bool, message: *const c_char) {
        if ctx.is_null() {
            return;
        }
        let msg = if message.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(message) }
                .to_string_lossy()
                .into_owned()
        };
        // Finalize off ScreenCaptureKit's delegate queue so Rust remains the
        // sole owner of `ACTIVE` and `CallbackContext` teardown.
        std::thread::spawn(move || {
            let _ = stop_recording_with_reason(user_stopped, msg);
        });
    }

    pub fn start_recording(
        session_id: u64,
        target: CaptureTarget,
        settings: RecorderSettings,
        output_path: std::path::PathBuf,
        events: Option<std::sync::mpsc::Sender<RecorderEvent>>,
    ) -> Result<RecordingSession> {
        std::fs::create_dir_all(&settings.output_dir)
            .map_err(|err| RecorderError::Backend(err.to_string()))?;

        {
            let guard = active_slot().lock().unwrap();
            if guard.is_some() {
                return Err(RecorderError::Backend("recording is already active".into()));
            }
        }

        let c_output = CString::new(output_path.as_os_str().as_bytes())
            .map_err(|err| RecorderError::Backend(format!("invalid output path: {err}")))?;

        let cfg = WrecStartConfig {
            output_path: c_output.as_ptr(),
            fps: settings.fps.as_u32(),
            include_cursor: settings.include_cursor,
            is_window: matches!(target.kind, CaptureSourceKind::Window),
            target_id: target.id as u32,
            is_hevc: matches!(settings.codec, Codec::Hevc),
            quality_tier: match settings.quality {
                Quality::Efficient => 0,
                Quality::Balanced => 1,
                Quality::High => 2,
            },
            resolution_tier: match settings.resolution {
                Resolution::Native => 0,
                Resolution::R720p => 1,
                Resolution::R1080p => 2,
                Resolution::R2k => 3,
                Resolution::R4k => 4,
            },
            include_system_audio: settings.include_system_audio,
            hide_wrec: settings.hide_wrec,
            include_microphone: settings.include_microphone,
        };

        let cb_ctx = Box::into_raw(Box::new(CallbackContext {
            session_id,
            events: events.clone(),
        }));

        let cbs = WrecCallbacks {
            ctx: cb_ctx.cast(),
            on_started: cb_started,
            on_metrics: cb_metrics,
            on_log: cb_log,
            on_failed: cb_failed,
            on_external_stop: cb_external_stop,
        };

        let mut err_buf = [0 as c_char; 512];
        let ptr = unsafe { wrec_start_recording(&cfg, &cbs, err_buf.as_mut_ptr(), err_buf.len()) };

        if ptr.is_null() {
            unsafe { drop(Box::from_raw(cb_ctx)) };
            let _ = std::fs::remove_file(&output_path);
            let msg = unsafe { CStr::from_ptr(err_buf.as_ptr()) }
                .to_string_lossy()
                .into_owned();
            return Err(RecorderError::Backend(format!(
                "capture engine failed to start recording: {msg}"
            )));
        }

        let mut guard = active_slot().lock().unwrap();
        *guard = Some(ActiveRecording {
            ptr,
            cb_ctx,
            session_id,
            events,
        });
        drop(guard);

        tracing::info!(
            ?target,
            ?settings,
            ?output_path,
            "started in-process capture engine"
        );
        Ok(RecordingSession {
            id: session_id,
            output_path,
        })
    }

    pub fn stop_recording() -> Result<()> {
        stop_recording_with_reason(true, String::new())
    }

    fn stop_recording_with_reason(clean_external: bool, external_msg: String) -> Result<()> {
        let Some(active) = active_slot().lock().unwrap().take() else {
            return Ok(());
        };

        let mut err_buf = [0 as c_char; 512];
        let rc = unsafe { wrec_stop_recording(active.ptr, err_buf.as_mut_ptr(), err_buf.len()) };

        // Native session is fully stopped and all queues are drained before we
        // free the callback context.
        unsafe { drop(Box::from_raw(active.cb_ctx)) };

        let ok = rc == 0 && clean_external;
        let status = if ok {
            "exit status: 0".to_string()
        } else if !external_msg.is_empty() {
            external_msg
        } else {
            unsafe { CStr::from_ptr(err_buf.as_ptr()) }
                .to_string_lossy()
                .into_owned()
        };

        if let Some(tx) = &active.events {
            let _ = tx.send(RecorderEvent::Exited {
                session_id: active.session_id,
                success: ok,
                status: status.clone(),
            });
        }

        if !ok {
            return Err(RecorderError::Backend(format!(
                "capture engine stop failed: {status}"
            )));
        }
        Ok(())
    }

    pub fn pause_recording() -> Result<()> {
        let guard = active_slot().lock().unwrap();
        let Some(active) = guard.as_ref() else {
            return Err(RecorderError::Backend("no active recording".into()));
        };
        let rc = unsafe { wrec_pause_recording(active.ptr) };
        if rc != 0 {
            return Err(RecorderError::Backend("failed to pause recording".into()));
        }
        Ok(())
    }

    pub fn resume_recording() -> Result<()> {
        let guard = active_slot().lock().unwrap();
        let Some(active) = guard.as_ref() else {
            return Err(RecorderError::Backend("no active recording".into()));
        };
        let rc = unsafe { wrec_resume_recording(active.ptr) };
        if rc != 0 {
            return Err(RecorderError::Backend("failed to resume recording".into()));
        }
        Ok(())
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use super::*;

    pub fn screen_recording_permission_status() -> Result<PermissionStatus> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn request_screen_recording_permission() -> Result<PermissionStatus> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn microphone_permission_status() -> Result<PermissionStatus> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn request_microphone_permission() -> Result<PermissionStatus> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn open_microphone_privacy_settings() -> Result<()> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn post_distributed_notification(_name: &str) {}

    pub fn list_targets() -> Result<Vec<CaptureTarget>> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn start_recording(
        _session_id: u64,
        _target: CaptureTarget,
        _settings: RecorderSettings,
        _output_path: std::path::PathBuf,
        _events: Option<std::sync::mpsc::Sender<RecorderEvent>>,
    ) -> Result<RecordingSession> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn stop_recording() -> Result<()> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn pause_recording() -> Result<()> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }

    pub fn resume_recording() -> Result<()> {
        Err(RecorderError::Backend("wrec only supports macOS".into()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_recorder_does_not_own_an_active_session() {
        let (tx, _rx) = std::sync::mpsc::channel();
        let recorder = MacosRecorder::new(tx);

        assert!(!recorder.owns_active_session());
    }
}
