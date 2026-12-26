//! Newline-delimited JSON over stdio:
//! - request: `{ "request_id": "req-1", "method": "<method>", "params": { ... } }`
//! - reply: `{ "type": "result", "request_id": "req-1", "ok": true, "result": <value> }`
//! - refusal or failure: `{ "type": "result", "request_id": "req-1", "ok": false, "error": { ... } }`
//! - event: `{ "type": "event", "event": "foreground_ended" | "lease_stopped" | "shutdown_ack", ... }`
//! - unreadable line: `{ "type": "protocol_error", "message": "..." }`

use std::collections::VecDeque;
use std::io::{self, BufRead, Read, Write};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::driver::DriverError;
use crate::engine::ComputerEngine;
use crate::protocol::{
    AsyncEvent, CommandEnvelope, DEFAULT_IDLE_EXIT_SECS, HEARTBEAT_TIMEOUT_SECS, HealthReport, MAX_NDJSON_LINE_BYTES,
    PROTOCOL_VERSION, ProtocolError, ServerMessage, ShutdownResponse,
};
use crate::receipt::RefusalCode;

const WORKER_JOIN_TIMEOUT: Duration = Duration::from_secs(5);
const WRITER_JOIN_TIMEOUT: Duration = Duration::from_secs(2);
const MAX_QUEUED_DATA_JOBS: usize = 16;
const MAX_QUEUED_DATA_REPLIES: usize = 4;
const MAX_QUEUED_CONTROL_REPLIES: usize = 256;
const RESERVED_CRITICAL_CONTROL_SLOTS: usize = 32;

/// Stateful NDJSON command server driving a `ComputerEngine`.
pub struct NdjsonServer {
    engine: ComputerEngine,
    started_at: Instant,
    idle_exit: Option<Duration>,
    writer_join_timeout: Duration,
}

impl NdjsonServer {
    #[must_use]
    pub fn new(engine: ComputerEngine) -> Self {
        Self {
            engine,
            started_at: Instant::now(),
            idle_exit: (DEFAULT_IDLE_EXIT_SECS > 0).then(|| Duration::from_secs(DEFAULT_IDLE_EXIT_SECS)),
            writer_join_timeout: WRITER_JOIN_TIMEOUT,
        }
    }

    #[must_use]
    pub fn with_idle_exit_secs(mut self, secs: u64) -> Self {
        self.idle_exit = (secs > 0).then(|| Duration::from_secs(secs));
        self
    }

    #[cfg(test)]
    #[must_use]
    fn with_idle_exit_duration(mut self, duration: Duration) -> Self {
        self.idle_exit = Some(duration);
        self
    }

    #[cfg(test)]
    #[must_use]
    fn with_writer_join_timeout(mut self, timeout: Duration) -> Self {
        self.writer_join_timeout = timeout;
        self
    }

    /// Answer one request with its encoded reply line.
    fn dispatch(&self, CommandEnvelope { request_id: id, method, params }: CommandEnvelope) -> Vec<u8> {
        let engine = &self.engine;
        match method.as_str() {
            "health" => {
                engine.touch_activity();
                reply(id, Ok(self.health()))
            }
            "displays" => reply(id, engine.list_displays()),
            "apps" => reply(id, engine.list_apps()),
            "windows" => reply(id, parse_or_default(params).and_then(|req| engine.list_windows(&req))),
            "start" => reply(id, parse(params).and_then(|req| engine.start(&req))),
            "stop" => reply(id, parse(params).and_then(|req| engine.stop(&req))),
            "observe" => reply(id, parse(params).and_then(|req| engine.observe(&req))),
            "act" => reply(id, parse(params).map(|req| engine.act(&req))),
            "foreground" => reply(id, parse(params).and_then(|req| engine.foreground(&req))),
            "end_foreground" => reply(id, parse_or_default(params).and_then(|req| engine.end_foreground(&req))),
            unknown => encode(&ServerMessage::<()>::Result {
                request_id: id,
                ok: false,
                result: None,
                error: Some(ProtocolError {
                    code: "unknown_method".to_string(),
                    message: format!("unknown RPC method \"{unknown}\""),
                    refusal: None,
                }),
            }),
        }
    }

    /// `dispatch`, with a panic turned into an error reply. True when the panic left the leases unusable.
    fn dispatch_guarded(&self, env: CommandEnvelope) -> (Vec<u8>, bool) {
        let (id, is_act) = (env.request_id.clone(), env.method == "act");
        match catch_driver_panic(|| self.dispatch(env)) {
            Ok(line) => (line, false),
            Err(mut err) => {
                if is_act {
                    err.message = format!("internal panic during act (delivery uncertain): {}", err.message);
                }
                (error_reply(id, err), self.engine.is_poisoned())
            }
        }
    }

    /// Answer requests from `input` on `writer` until shutdown, end of input, idle timeout or a termination signal.
    /// Reading happens on its own thread, so this returns promptly even while the peer keeps the pipe open.
    /// `wait_for_signal` must return once the process receives a termination signal.
    pub fn run<R: BufRead, W: Write + Send + 'static>(
        self,
        input: impl FnOnce() -> R + Send + 'static,
        writer: W,
        wait_for_signal: Option<Box<dyn FnOnce() + Send>>,
    ) -> io::Result<()> {
        let control = Arc::new(LiveControl::default());
        if let Some(wait) = wait_for_signal {
            let control = Arc::clone(&control);
            thread::Builder::new().name("computah-signal".into()).spawn(move || {
                wait();
                control.request_stop(StopReason::Signal);
            })?;
        }
        let stdin_control = Arc::clone(&control);
        // A blocked read owns no engine state and is deliberately not joined.
        thread::Builder::new().name("computah-stdin".into()).spawn(move || {
            let mut reader = input();
            while stdin_control.wait_for_input_slot() {
                let line = read_bounded_line(&mut reader, MAX_NDJSON_LINE_BYTES);
                let done = matches!(line, Ok(BoundedLine::Eof) | Err(_));
                let mut state = stdin_control.lock();
                if state.stop.is_some() {
                    return;
                }
                state.input = Some(line);
                stdin_control.changed.notify_all();
                if done {
                    return;
                }
            }
        })?;
        self.serve(writer, control)
    }

    fn serve<W: Write + Send + 'static>(self, writer: W, control: Arc<LiveControl>) -> io::Result<()> {
        let server = Arc::new(self);
        let output = Arc::new(WriterQueue::default());
        control.attach_output(Arc::clone(&output));
        let writer_queue = Arc::clone(&output);
        let writer_control = Arc::clone(&control);
        let writer_done = Arc::new(Completion::default());
        let on_writer_exit = NotifyOnDrop(Arc::clone(&writer_done));
        let writer_handle = thread::Builder::new().name("computah-writer".into()).spawn(move || {
            let _done = on_writer_exit;
            let mut writer = writer;
            let result = catch_driver_panic(|| writer_queue.write_frames(&mut writer))
                .map_err(|err| io::Error::other(err.message))
                .and_then(std::convert::identity);
            if result.is_err() {
                writer_queue.broken.store(true, Ordering::Release);
                writer_queue.close();
                writer_control.request_stop(StopReason::WriterFailed);
            }
            result
        })?;

        let sink_queue = Arc::clone(&output);
        server
            .engine
            .set_event_sink(move |event| sink_queue.push_critical_event(encode(&ServerMessage::<()>::Event(event))));

        let (data_tx, data_rx) = mpsc::sync_channel::<DataPlaneJob>(MAX_QUEUED_DATA_JOBS);
        let worker_server = Arc::clone(&server);
        let worker_output = Arc::clone(&output);
        let worker_done = Arc::new(Completion::default());
        let on_worker_exit = NotifyOnDrop(Arc::clone(&worker_done));
        let worker_handle = thread::Builder::new().name("computah-worker".into()).spawn(move || {
            let _done = on_worker_exit;
            while let Ok(job) = data_rx.recv() {
                if !worker_output.wait_for_data_slot(&job.in_flight.0.shutting_down) {
                    worker_output.push_data(error_reply(
                        job.envelope.request_id,
                        DriverError::refused(RefusalCode::LeaseRevoked, "helper shutting down"),
                    ));
                    continue;
                }
                let (encoded, poisoned) = worker_server.dispatch_guarded(job.envelope);
                worker_output.push_data(encoded);
                if poisoned {
                    job.in_flight.0.request_stop(StopReason::InputFinished);
                    break;
                }
            }
        });

        let monitor_control = Arc::clone(&control);
        let monitor_server = Arc::clone(&server);
        let monitor_done = Arc::new(Completion::default());
        let on_monitor_exit = NotifyOnDrop(Arc::clone(&monitor_done));
        let monitor = thread::Builder::new().name("computah-monitor".into()).spawn(move || {
            let _done = on_monitor_exit;
            monitor_server.monitor(&monitor_control);
        });

        let input_result = (|| -> io::Result<Option<String>> {
            let worker_error = match (&worker_handle, &monitor) {
                (Err(err), _) | (_, Err(err)) => Some(err),
                _ => None,
            };
            if let Some(err) = worker_error {
                return Err(io::Error::new(err.kind(), err.to_string()));
            }
            while !control.shutting_down.load(Ordering::Acquire) {
                let input = control.read_input()?;
                if control.shutting_down.load(Ordering::Acquire) {
                    break;
                }
                let env = match input {
                    BoundedLine::Eof => break,
                    BoundedLine::TooLong => Err(format!("NDJSON line exceeds {MAX_NDJSON_LINE_BYTES}-byte limit")),
                    BoundedLine::InvalidUtf8 => Err("NDJSON line is not valid UTF-8".to_string()),
                    BoundedLine::Line(line) if line.trim().is_empty() => continue,
                    BoundedLine::Line(line) => parse_envelope(&line),
                };
                let env = match env {
                    Ok(env) => env,
                    Err(message) => {
                        if !output.push_control(encode(&ServerMessage::<()>::ProtocolError { message })) {
                            control.request_stop(StopReason::WriterFailed);
                            break;
                        }
                        continue;
                    }
                };

                let data_plane = is_data_plane_method(&env.method);
                // Admission and the idle predicate use the same mutex, including the count bump.
                let state = control.lock();
                if state.stop.is_some() {
                    break;
                }
                server.engine.touch_activity();
                let in_flight = data_plane.then(|| InFlightJob::new(Arc::clone(&control)));
                control.changed.notify_all();
                drop(state);

                if let Some(in_flight) = in_flight {
                    let job = DataPlaneJob { envelope: env, in_flight };
                    if let Err(err) = data_tx.try_send(job) {
                        let (job, message) = match err {
                            mpsc::TrySendError::Full(job) => (job, "data-plane worker queue full"),
                            mpsc::TrySendError::Disconnected(job) => (job, "data-plane worker channel closed"),
                        };
                        if !output.push_control(error_reply(job.envelope.request_id, DriverError::new(message))) {
                            control.request_stop(StopReason::WriterFailed);
                            break;
                        }
                    }
                } else if env.method == "shutdown" {
                    return Ok(Some(env.request_id));
                } else {
                    let (encoded, poisoned) = server.dispatch_guarded(env);
                    if !output.push_control(encoded) {
                        control.request_stop(StopReason::WriterFailed);
                        break;
                    }
                    if poisoned {
                        control.request_stop(StopReason::InputFinished);
                        break;
                    }
                }
            }
            Ok(None)
        })();

        // On clean stdin EOF (no signal, idle timeout, writer failure, or explicit `shutdown`),
        // drain already-queued data-plane jobs before tearing down the engine so piped requests
        // (`echo '...' | computah`) never race EOF against queued work. On explicit shutdown or
        // external stop, revoke fences immediately without waiting behind a blocked stdout pipe.
        drop(data_tx);
        let clean_eof = matches!(&input_result, Ok(None)) && !control.shutting_down.load(Ordering::Acquire);
        let (stop, cleanup, worker_result) = if clean_eof {
            let worker_result =
                worker_handle.and_then(|handle| worker_done.join(handle, WORKER_JOIN_TIMEOUT, "worker"));
            let stop = control.request_stop(StopReason::InputFinished);
            output.wake();
            let cleanup = catch_driver_panic(|| server.engine.shutdown_all());
            (stop, cleanup, worker_result)
        } else {
            let stop = control.request_stop(StopReason::InputFinished);
            output.wake();
            let cleanup = catch_driver_panic(|| server.engine.shutdown_all());
            let worker_result =
                worker_handle.and_then(|handle| worker_done.join(handle, WORKER_JOIN_TIMEOUT, "worker"));
            (stop, cleanup, worker_result)
        };
        match &input_result {
            Ok(Some(id)) => {
                let done = match (&cleanup, &worker_result) {
                    (Err(err), _) => Err(err.clone()),
                    (_, Err(err)) => Err(DriverError::new(err.to_string())),
                    _ => Ok(ShutdownResponse { ok: true, shutdown: true }),
                };
                // Enqueue the shutdown reply in the data lane AFTER the worker has stopped so it
                // is strictly emitted after every already-completed data-plane receipt.
                output.push_data(reply(id.clone(), done));
            }
            Ok(None)
                if matches!(stop, StopReason::Idle | StopReason::Signal)
                    && cleanup.is_ok()
                    && worker_result.is_ok() =>
            {
                output.push_data(encode(&ServerMessage::<()>::Event(AsyncEvent::ShutdownAck)));
            }
            _ => {}
        }
        output.close();
        let writer_result = writer_done.join(writer_handle, server.writer_join_timeout, "writer").inspect_err(|_| {
            output.broken.store(true, Ordering::Release);
            output.close();
        });
        // Always join the monitor thread before surfacing writer/input/cleanup errors so no thread leaks.
        let monitor_result = monitor.and_then(|handle| monitor_done.join(handle, WORKER_JOIN_TIMEOUT, "monitor"));
        writer_result??;
        input_result?;
        cleanup.map_err(|err| io::Error::other(err.message))?;
        monitor_result?;
        worker_result?;
        if server.engine.is_poisoned() {
            return Err(io::Error::other("engine lease lock poisoned"));
        }
        Ok(())
    }

    fn monitor(&self, control: &LiveControl) {
        let heartbeat = Duration::from_secs(HEARTBEAT_TIMEOUT_SECS);
        let idle_limit = self.idle_exit;
        let mut state = control.lock();
        while state.stop.is_none() {
            let (active_leases, foreground) = self.engine.leases();
            let in_flight = control.in_flight_data_jobs.load(Ordering::Acquire);
            let elapsed = self.engine.last_activity().elapsed();
            let mut wait = Duration::from_secs(if foreground.is_some() { 1 } else { 10 });
            if let Some(limit) = idle_limit.filter(|_| active_leases == 0 && in_flight == 0) {
                if elapsed >= limit {
                    control.set_stop(&mut state, StopReason::Idle);
                    drop(state);
                    control.wake_output();
                    return;
                }
                wait = wait.min(limit.saturating_sub(elapsed));
            }
            (state, _) = control.changed.wait_timeout(state, wait).unwrap_or_else(|err| err.into_inner());
            if state.stop.is_none() && self.engine.last_activity().elapsed() >= heartbeat {
                drop(state);
                let _ = self.engine.check_heartbeat_timeout(heartbeat);
                state = control.lock();
            }
        }
    }

    fn health(&self) -> HealthReport {
        let (active_leases, _) = self.engine.leases();
        let uptime_ms = u64::try_from(self.started_at.elapsed().as_millis()).unwrap_or(u64::MAX);
        HealthReport {
            ok: true,
            protocol_version: PROTOCOL_VERSION,
            pid: std::process::id(),
            uptime_ms,
            active_leases,
            idle: active_leases == 0,
            permissions: self.engine.permissions(),
        }
    }
}

enum BoundedLine {
    Eof,
    Line(String),
    TooLong,
    InvalidUtf8,
}

fn read_bounded_line<R: BufRead>(reader: &mut R, max_bytes: usize) -> io::Result<BoundedLine> {
    let mut buf = Vec::new();
    let cap = u64::try_from(max_bytes).unwrap_or(u64::MAX).saturating_add(1);
    let read = reader.by_ref().take(cap).read_until(b'\n', &mut buf)?;
    if read == 0 {
        return Ok(BoundedLine::Eof);
    }
    let has_newline = buf.ends_with(b"\n");
    let content_len = if has_newline { buf.len().saturating_sub(1) } else { buf.len() };
    if content_len > max_bytes {
        drop(buf);
        if !has_newline {
            drain_until_newline(reader)?;
        }
        return Ok(BoundedLine::TooLong);
    }
    match String::from_utf8(buf) {
        Ok(line) => Ok(BoundedLine::Line(line)),
        Err(_) => Ok(BoundedLine::InvalidUtf8),
    }
}

fn drain_until_newline<R: BufRead>(reader: &mut R) -> io::Result<()> {
    loop {
        let avail = reader.fill_buf()?;
        if avail.is_empty() {
            return Ok(());
        }
        if let Some(pos) = avail.iter().position(|&b| b == b'\n') {
            reader.consume(pos + 1);
            return Ok(());
        }
        let len = avail.len();
        reader.consume(len);
    }
}

#[derive(Clone, Copy)]
enum StopReason {
    InputFinished,
    WriterFailed,
    Idle,
    Signal,
}

#[derive(Default)]
struct LiveState {
    stop: Option<StopReason>,
    input: Option<io::Result<BoundedLine>>,
}

#[derive(Default)]
struct LiveControl {
    state: Mutex<LiveState>,
    changed: Condvar,
    shutting_down: AtomicBool,
    in_flight_data_jobs: AtomicUsize,
    output: std::sync::OnceLock<Arc<WriterQueue>>,
}

impl LiveControl {
    fn attach_output(&self, output: Arc<WriterQueue>) {
        drop(self.output.set(output));
    }

    fn wake_output(&self) {
        if let Some(output) = self.output.get() {
            output.wake();
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, LiveState> {
        self.state.lock().unwrap_or_else(|err| err.into_inner())
    }

    fn set_stop(&self, state: &mut LiveState, reason: StopReason) -> StopReason {
        let reason = *state.stop.get_or_insert(reason);
        self.shutting_down.store(true, Ordering::Release);
        self.changed.notify_all();
        reason
    }

    fn request_stop(&self, reason: StopReason) -> StopReason {
        let reason = self.set_stop(&mut self.lock(), reason);
        self.wake_output();
        reason
    }

    fn wait_for_input_slot(&self) -> bool {
        let state = self
            .changed
            .wait_while(self.lock(), |s| s.stop.is_none() && s.input.is_some())
            .unwrap_or_else(|err| err.into_inner());
        state.stop.is_none()
    }

    fn read_input(&self) -> io::Result<BoundedLine> {
        let mut state = self
            .changed
            .wait_while(self.lock(), |s| s.stop.is_none() && s.input.is_none())
            .unwrap_or_else(|err| err.into_inner());
        if state.stop.is_some() {
            return Ok(BoundedLine::Eof);
        }
        let line = state.input.take().unwrap_or(Ok(BoundedLine::Eof));
        self.changed.notify_all();
        line
    }
}

struct InFlightJob(Arc<LiveControl>);

impl InFlightJob {
    fn new(control: Arc<LiveControl>) -> Self {
        control.in_flight_data_jobs.fetch_add(1, Ordering::AcqRel);
        Self(control)
    }
}

impl Drop for InFlightJob {
    fn drop(&mut self) {
        let _state = self.0.lock();
        self.0.in_flight_data_jobs.fetch_sub(1, Ordering::AcqRel);
        self.0.changed.notify_all();
    }
}

struct DataPlaneJob {
    envelope: CommandEnvelope,
    in_flight: InFlightJob,
}

#[derive(Default)]
struct Completion {
    done: Mutex<bool>,
    changed: Condvar,
}

impl Completion {
    fn join<T>(&self, thread: thread::JoinHandle<T>, timeout: Duration, name: &str) -> io::Result<T> {
        let done = self.done.lock().unwrap_or_else(|err| err.into_inner());
        let (done, _) =
            self.changed.wait_timeout_while(done, timeout, |done| !*done).unwrap_or_else(|err| err.into_inner());
        if !*done {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                format!("helper {name} did not stop within {timeout:?}"),
            ));
        }
        drop(done);
        thread.join().map_err(|_| io::Error::other(format!("helper {name} panicked")))
    }
}

struct NotifyOnDrop(Arc<Completion>);

impl Drop for NotifyOnDrop {
    fn drop(&mut self) {
        *self.0.done.lock().unwrap_or_else(|err| err.into_inner()) = true;
        self.0.changed.notify_all();
    }
}

#[derive(Default)]
struct Frames {
    closed: bool,
    critical_events: VecDeque<Vec<u8>>,
    control: VecDeque<Vec<u8>>,
    data: VecDeque<Vec<u8>>,
}

#[derive(Default)]
struct WriterQueue {
    frames: Mutex<Frames>,
    changed: Condvar,
    broken: AtomicBool,
}

impl WriterQueue {
    fn lock(&self) -> std::sync::MutexGuard<'_, Frames> {
        self.frames.lock().unwrap_or_else(|err| err.into_inner())
    }

    fn push_control(&self, frame: Vec<u8>) -> bool {
        let mut frames = self.lock();
        if frames.closed || self.broken.load(Ordering::Acquire) {
            return false;
        }
        if frames.control.len() < MAX_QUEUED_CONTROL_REPLIES {
            frames.control.push_back(frame);
            self.changed.notify_all();
            true
        } else {
            // Never silently discard an RPC reply (which would hang the waiting client forever);
            // fail the stalled writer lane so the server tears down cleanly and the client sees EOF.
            self.broken.store(true, Ordering::Release);
            frames.closed = true;
            frames.critical_events.clear();
            frames.control.clear();
            frames.data.clear();
            self.changed.notify_all();
            false
        }
    }

    fn push_critical_event(&self, frame: Vec<u8>) {
        let mut frames = self.lock();
        if frames.closed || self.broken.load(Ordering::Acquire) {
            return;
        }
        if frames.critical_events.len() >= RESERVED_CRITICAL_CONTROL_SLOTS {
            // Evict only the oldest async event — never an RPC reply in `frames.control`.
            frames.critical_events.pop_front();
        }
        frames.critical_events.push_back(frame);
        self.changed.notify_all();
    }

    // Only the data worker produces data replies. Once it sees a slot, no other producer can
    // take it. Backpressure stops new native work before dispatch, not after losing its receipt.
    fn wait_for_data_slot(&self, shutting_down: &AtomicBool) -> bool {
        let frames = self
            .changed
            .wait_while(self.lock(), |q| {
                !q.closed && !shutting_down.load(Ordering::Acquire) && q.data.len() >= MAX_QUEUED_DATA_REPLIES
            })
            .unwrap_or_else(|err| err.into_inner());
        !frames.closed && !shutting_down.load(Ordering::Acquire)
    }

    fn push_data(&self, frame: Vec<u8>) {
        let mut frames = self.lock();
        if !frames.closed && !self.broken.load(Ordering::Acquire) {
            frames.data.push_back(frame);
            self.changed.notify_all();
        }
    }

    fn wake(&self) {
        let _frames = self.lock();
        self.changed.notify_all();
    }

    fn close(&self) {
        let mut frames = self.lock();
        frames.closed = true;
        if self.broken.load(Ordering::Acquire) {
            frames.critical_events.clear();
            frames.control.clear();
            frames.data.clear();
        }
        self.changed.notify_all();
    }

    fn write_frames(&self, writer: &mut impl Write) -> io::Result<()> {
        loop {
            let frame = {
                let mut frames = self
                    .changed
                    .wait_while(self.lock(), |q| {
                        !q.closed && q.critical_events.is_empty() && q.control.is_empty() && q.data.is_empty()
                    })
                    .unwrap_or_else(|err| err.into_inner());
                let frame = frames
                    .critical_events
                    .pop_front()
                    .or_else(|| frames.control.pop_front())
                    .or_else(|| frames.data.pop_front());
                self.changed.notify_all();
                frame
            };
            let Some(frame) = frame else {
                return if self.broken.load(Ordering::Acquire) {
                    Err(io::Error::new(io::ErrorKind::BrokenPipe, "writer queue overflowed"))
                } else {
                    Ok(())
                };
            };
            write_line(writer, &frame)?;
        }
    }
}

fn catch_driver_panic<T>(dispatch: impl FnOnce() -> T) -> Result<T, DriverError> {
    catch_unwind(AssertUnwindSafe(dispatch)).map_err(|payload| {
        let message = payload
            .downcast_ref::<&str>()
            .copied()
            .or_else(|| payload.downcast_ref::<String>().map(String::as_str))
            .unwrap_or("non-string panic payload");
        DriverError::new(format!("internal panic in helper: {message}"))
    })
}

/// Requests that talk to the desktop wait their turn on one worker. The rest (`health`, `displays`, `stop`,
/// `end_foreground`, `shutdown`) are answered at once, so a stop never queues behind a slow act.
fn is_data_plane_method(method: &str) -> bool {
    matches!(method, "apps" | "windows" | "start" | "observe" | "act" | "foreground")
}

fn parse_envelope(line: &str) -> Result<CommandEnvelope, String> {
    let trimmed = line.trim();
    let envelope: CommandEnvelope =
        serde_json::from_str(trimmed).map_err(|err| format!("invalid NDJSON command envelope: {err}"))?;
    if envelope.request_id.trim().is_empty() || envelope.method.trim().is_empty() {
        return Err("NDJSON request requires non-empty request_id and method".to_string());
    }
    Ok(envelope)
}

fn encode<T: Serialize>(message: &ServerMessage<T>) -> Vec<u8> {
    let mut line = serde_json::to_vec(message)
        .unwrap_or_else(|_| br#"{"type":"protocol_error","message":"serialize failed"}"#.to_vec());
    line.push(b'\n');
    line
}

fn reply<T: Serialize>(request_id: String, result: Result<T, DriverError>) -> Vec<u8> {
    let (result, error) = match result {
        Ok(result) => (Some(result), None),
        Err(DriverError { refusal, message }) => {
            // A refusal's code is its wire name.
            let code = refusal.and_then(|r| serde_json::to_value(r).ok()?.as_str().map(ToString::to_string));
            (None, Some(ProtocolError { code: code.unwrap_or_else(|| "driver_error".to_string()), message, refusal }))
        }
    };
    encode(&ServerMessage::Result { request_id, ok: error.is_none(), result, error })
}

fn error_reply(request_id: String, err: DriverError) -> Vec<u8> {
    reply::<()>(request_id, Err(err))
}

fn write_line(writer: &mut impl Write, line: &[u8]) -> io::Result<()> {
    writer.write_all(line)?;
    writer.flush()
}

fn parse<T: DeserializeOwned>(params: Value) -> Result<T, DriverError> {
    serde_json::from_value(params).map_err(|err| DriverError::new(format!("invalid command params: {err}")))
}

fn parse_or_default<T: DeserializeOwned + Default>(params: Value) -> Result<T, DriverError> {
    if params.is_null() { Ok(T::default()) } else { parse(params) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::driver::{ActionContext, SurfaceDriver, TreeRequest};
    use crate::protocol::{AppInfo, CapturedImage, PermissionStatus, Rect, RootKind, WindowInfo};
    use crate::receipt::{ActionEffect, RefusalCode};
    use crate::tree::{AxFlags, AxNode, AxTree};

    struct BlockingActionDriver {
        entered: Arc<(Mutex<bool>, Condvar)>,
        unblocked_by_fence: Arc<AtomicBool>,
        panic_in_apps: AtomicBool,
        panic_in_permissions: AtomicBool,
        apps_probe: Option<Box<dyn Fn() + Send + Sync>>,
        stopped: Option<mpsc::Sender<String>>,
        large_capture: bool,
    }

    impl BlockingActionDriver {
        fn new() -> Self {
            Self {
                entered: Arc::new((Mutex::new(false), Condvar::new())),
                unblocked_by_fence: Arc::new(AtomicBool::new(false)),
                panic_in_apps: AtomicBool::new(false),
                panic_in_permissions: AtomicBool::new(false),
                apps_probe: None,
                stopped: None,
                large_capture: false,
            }
        }
    }

    impl SurfaceDriver for BlockingActionDriver {
        fn permissions(&self) -> PermissionStatus {
            assert!(!self.panic_in_permissions.swap(false, Ordering::AcqRel), "permission panic");
            PermissionStatus {
                accessibility_trusted: true,
                screen_recording_trusted: true,
                input_monitoring_trusted: true,
                screen_locked: false,
                secure_input_active: false,
                responsible_self: true,
            }
        }

        fn list_apps(&self) -> Result<Vec<AppInfo>, DriverError> {
            assert!(!self.panic_in_apps.swap(false, Ordering::AcqRel), "test driver panic");
            if let Some(probe) = &self.apps_probe {
                probe();
            }
            Ok(vec![
                AppInfo {
                    app_id: "com.example.slow".to_string(),
                    name: "SlowApp".to_string(),
                    pid: 4242,
                    bundle_path: None,
                    code_identity: Some("team:com.example.slow:abc".to_string()),
                    active: false,
                    hidden: false,
                },
                AppInfo {
                    app_id: "com.example.other".to_string(),
                    name: "OtherApp".to_string(),
                    pid: 4243,
                    bundle_path: None,
                    code_identity: None,
                    active: false,
                    hidden: false,
                },
            ])
        }

        fn list_windows(&self, _pid: Option<u32>) -> Result<Vec<WindowInfo>, DriverError> {
            Ok(vec![WindowInfo {
                window_id: 77,
                pid: 4242,
                title: "Main".to_string(),
                bounds: Rect { x: 0.0, y: 0.0, width: 800.0, height: 600.0 },
                focused: true,
                selectable: true,
                minimized: false,
                off_space: false,
                on_screen: true,
                layer: 0,
            }])
        }

        fn window_bounds(&self, _pid: u32, _window_id: u64) -> Result<Option<Rect>, DriverError> {
            Ok(Some(Rect { x: 0.0, y: 0.0, width: 800.0, height: 600.0 }))
        }

        fn verify_app_identity(&self, _app: &AppInfo) -> Result<(), RefusalCode> {
            Ok(())
        }

        fn human_interacted_since(&self, _pid: u32, _window_id: u64, _since_epoch_ms: u64) -> bool {
            false
        }

        fn observe_tree(&self, _: &TreeRequest<'_>) -> Result<AxTree, DriverError> {
            Ok(AxTree {
                root_kind: RootKind::Window,
                window_id: 77,
                title: "Main".to_string(),
                bounds: Rect { x: 0.0, y: 0.0, width: 800.0, height: 600.0 },
                nodes: vec![AxNode {
                    id: 1,
                    parent_id: None,
                    depth: 0,
                    role: "AXButton".to_string(),
                    label: "Go".to_string(),
                    value: None,
                    bounds: Some(Rect { x: 100.0, y: 100.0, width: 80.0, height: 30.0 }),
                    flags: AxFlags { enabled: true, ..AxFlags::default() },
                    shortcut: None,
                }],
            })
        }

        fn capture_window(&self, _pid: u32, _window_id: u64) -> Result<CapturedImage, DriverError> {
            if !self.large_capture {
                return Err(DriverError::new("unused"));
            }
            Ok(CapturedImage {
                data_url: format!("data:image/jpeg;base64,{}", "a".repeat(2 * 1024 * 1024)),
                width: 800,
                height: 600,
                scale_x: 1.0,
                scale_y: 1.0,
                window_id: 77,
                captured_bounds: Rect { x: 0.0, y: 0.0, width: 800.0, height: 600.0 },
                capture_backend: None,
            })
        }

        fn on_lease_stopped(&self, lease_id: &str) {
            if let Some(tx) = &self.stopped {
                drop(tx.send(lease_id.to_string()));
            }
        }

        fn perform_action(&self, ctx: &ActionContext<'_>) -> ActionEffect {
            if let Ok(mut guard) = self.entered.0.lock() {
                *guard = true;
                self.entered.1.notify_all();
            }
            let deadline = Instant::now() + Duration::from_secs(5);
            while Instant::now() < deadline {
                if let Err(refused) = ctx.fence.check() {
                    self.unblocked_by_fence.store(true, Ordering::Release);
                    return refused;
                }
                thread::sleep(Duration::from_millis(5));
            }
            ActionEffect::unverifiable("timed out waiting for fence")
        }

        fn enter_foreground(&self, _foreground_id: &str, _reason: &str) -> Result<(), DriverError> {
            Ok(())
        }

        fn leave_foreground(&self, _foreground_id: &str) {}
    }

    struct ChannelBufReader {
        rx: mpsc::Receiver<Vec<u8>>,
        buf: Vec<u8>,
        pos: usize,
    }

    impl ChannelBufReader {
        fn new(rx: mpsc::Receiver<Vec<u8>>) -> Self {
            Self { rx, buf: Vec::new(), pos: 0 }
        }
    }

    impl Read for ChannelBufReader {
        fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
            let avail = self.fill_buf()?;
            if avail.is_empty() {
                return Ok(0);
            }
            let n = avail.len().min(out.len());
            out[..n].copy_from_slice(&avail[..n]);
            self.consume(n);
            Ok(n)
        }
    }

    impl BufRead for ChannelBufReader {
        fn fill_buf(&mut self) -> io::Result<&[u8]> {
            while self.pos >= self.buf.len() {
                match self.rx.recv() {
                    Ok(chunk) => {
                        self.buf = chunk;
                        self.pos = 0;
                    }
                    Err(_) => return Ok(&[]),
                }
            }
            Ok(&self.buf[self.pos..])
        }

        fn consume(&mut self, amt: usize) {
            self.pos = (self.pos + amt).min(self.buf.len());
        }
    }

    struct ChannelLineWriter {
        tx: mpsc::Sender<String>,
        pending: Vec<u8>,
    }

    impl ChannelLineWriter {
        fn new(tx: mpsc::Sender<String>) -> Self {
            Self { tx, pending: Vec::new() }
        }
    }

    impl Write for ChannelLineWriter {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            self.pending.extend_from_slice(buf);
            while let Some(pos) = self.pending.iter().position(|&b| b == b'\n') {
                let line_bytes: Vec<u8> = self.pending.drain(..=pos).collect();
                let line = String::from_utf8_lossy(&line_bytes).trim().to_string();
                drop(self.tx.send(line));
            }
            Ok(buf.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    struct GatedWriter {
        inner: ChannelLineWriter,
        gate: Option<(mpsc::Sender<()>, mpsc::Receiver<()>)>,
    }

    impl Write for GatedWriter {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            if buf.len() >= 1024 * 1024
                && let Some((entered, release)) = self.gate.take()
            {
                let _sent = entered.send(());
                release.recv().map_err(|err| io::Error::other(err.to_string()))?;
            }
            self.inner.write(buf)
        }

        fn flush(&mut self) -> io::Result<()> {
            self.inner.flush()
        }
    }

    fn send_request(input: &mpsc::Sender<Vec<u8>>, id: &str, method: &str, params: Value) -> Result<(), String> {
        let env = serde_json::json!({"request_id": id, "method": method, "params": params});
        input.send(format!("{env}\n").into_bytes()).map_err(|e| e.to_string())
    }

    fn receive_response(output: &mpsc::Receiver<String>) -> Result<Value, String> {
        let line = output.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?;
        serde_json::from_str(&line).map_err(|e| e.to_string())
    }

    fn start_mock_lease(engine: &ComputerEngine, app_id: &str) -> Result<String, String> {
        let req = parse(serde_json::json!({"app_id": app_id, "window_id": 77})).map_err(|e| e.message)?;
        engine.start(&req).map(|res| res.lease_id).map_err(|e| e.message)
    }

    #[test]
    fn stopped_pipe_does_not_serialize_stop_shutdown_or_events_behind_data() -> Result<(), String> {
        let (stopped_tx, stopped_rx) = mpsc::channel();
        let (apps_tx, apps_rx) = mpsc::channel();
        let driver = BlockingActionDriver {
            large_capture: true,
            stopped: Some(stopped_tx),
            apps_probe: Some(Box::new(move || {
                let _sent = apps_tx.send(());
            })),
            ..BlockingActionDriver::new()
        };
        let engine = ComputerEngine::new(Arc::new(driver));
        let foreground_lease = start_mock_lease(&engine, "com.example.slow")?;
        let shutdown_lease = start_mock_lease(&engine, "com.example.other")?;
        for _ in 0..2 {
            apps_rx.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?;
        }
        engine
            .foreground(
                &parse(serde_json::json!({
                    "lease_id": foreground_lease, "reason": "test"
                }))
                .map_err(|e| e.message)?,
            )
            .map_err(|e| e.message)?;

        let (input, rx) = mpsc::channel();
        let (tx, output) = mpsc::channel();
        let (entered, blocked) = mpsc::channel();
        let (unblock, gate) = mpsc::channel();
        let handle = thread::spawn(move || {
            NdjsonServer::new(engine).with_idle_exit_secs(0).run(
                || ChannelBufReader::new(rx),
                GatedWriter { inner: ChannelLineWriter::new(tx), gate: Some((entered, gate)) },
                None,
            )
        });
        send_request(
            &input,
            "screenshot",
            "observe",
            serde_json::json!({"lease_id": foreground_lease, "include_screenshot": true}),
        )?;
        blocked.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?;

        // The second apps call entering the worker proves the first is already queued for stdout.
        send_request(&input, "queued-data", "apps", Value::Null)?;
        send_request(&input, "more-data", "apps", Value::Null)?;
        for _ in 0..2 {
            apps_rx.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?;
        }
        send_request(&input, "stop", "stop", serde_json::json!({"lease_id": foreground_lease}))?;
        assert_eq!(stopped_rx.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?, foreground_lease);
        send_request(&input, "shutdown", "shutdown", Value::Null)?;
        assert_eq!(stopped_rx.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?, shutdown_lease);
        unblock.send(()).map_err(|e| e.to_string())?;

        assert_eq!(receive_response(&output)?["request_id"], "screenshot");
        assert_eq!(receive_response(&output)?["event"], "foreground_ended");
        let stop = receive_response(&output)?;
        assert_eq!(stop["request_id"], "stop");
        assert_eq!(stop["result"]["stopped"], true);
        let mut data = Vec::new();
        let mut shutdown_seen = false;
        for _ in 0..3 {
            let reply = receive_response(&output)?;
            if reply["request_id"] == "shutdown" {
                assert_eq!(reply["ok"], true);
                shutdown_seen = true;
            } else {
                data.push(reply["request_id"].clone());
            }
        }
        assert!(shutdown_seen);
        assert_eq!(data, ["queued-data", "more-data"]);
        handle.join().map_err(|_| "server panicked".to_string())?.map_err(|e| e.to_string())
    }

    #[test]
    fn shutdown_returns_on_timeout_even_when_stdout_never_unblocks() -> Result<(), String> {
        let driver = BlockingActionDriver { large_capture: true, ..BlockingActionDriver::new() };
        let engine = ComputerEngine::new(Arc::new(driver));
        let lease = start_mock_lease(&engine, "com.example.slow")?;
        let (input, rx) = mpsc::channel();
        let (tx, _output) = mpsc::channel();
        let (entered, blocked) = mpsc::channel();
        let (unblock, gate) = mpsc::channel();
        let (finished, result) = mpsc::channel();
        let writer_timeout = Duration::from_millis(60);
        let handle = thread::spawn(move || {
            let res = NdjsonServer::new(engine).with_idle_exit_secs(0).with_writer_join_timeout(writer_timeout).run(
                || ChannelBufReader::new(rx),
                GatedWriter { inner: ChannelLineWriter::new(tx), gate: Some((entered, gate)) },
                None,
            );
            drop(finished.send(res));
        });
        send_request(
            &input,
            "screenshot",
            "observe",
            serde_json::json!({"lease_id": lease, "include_screenshot": true}),
        )?;
        blocked.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?;
        send_request(&input, "shutdown", "shutdown", Value::Null)?;
        let err = result
            .recv_timeout(writer_timeout + Duration::from_secs(2))
            .map_err(|e| e.to_string())?
            .err()
            .ok_or("wedged writer reported success")?;
        assert_eq!(err.kind(), io::ErrorKind::TimedOut);
        assert!(err.to_string().contains("writer"));
        drop(unblock);
        handle.join().map_err(|_| "server panicked".to_string())
    }

    #[test]
    fn writer_broken_pipe_revokes_lease_with_input_open() -> Result<(), String> {
        struct BrokenPipe;
        impl Write for BrokenPipe {
            fn write(&mut self, _: &[u8]) -> io::Result<usize> {
                Err(io::Error::from(io::ErrorKind::BrokenPipe))
            }

            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        let (stopped_tx, stopped_rx) = mpsc::channel();
        let driver = BlockingActionDriver { stopped: Some(stopped_tx), ..BlockingActionDriver::new() };
        let engine = ComputerEngine::new(Arc::new(driver));
        let lease = start_mock_lease(&engine, "com.example.slow")?;
        let (input, rx) = mpsc::channel();
        let (finished, result) = mpsc::channel();
        let handle = thread::spawn(move || {
            let res =
                NdjsonServer::new(engine).with_idle_exit_secs(0).run(|| ChannelBufReader::new(rx), BrokenPipe, None);
            drop(finished.send(res));
        });
        send_request(&input, "health", "health", Value::Null)?;
        assert_eq!(stopped_rx.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?, lease);
        let err = result
            .recv_timeout(Duration::from_secs(2))
            .map_err(|e| e.to_string())?
            .err()
            .ok_or("expected broken pipe")?;
        handle.join().map_err(|_| "server panicked".to_string())?;
        assert_eq!(err.kind(), io::ErrorKind::BrokenPipe);
        drop(input);
        Ok(())
    }

    #[test]
    fn idle_exit_waits_for_lease_free_data_job_then_exits_with_stdin_open() -> Result<(), String> {
        let (entered, blocked) = mpsc::channel();
        let (unblock, gate) = mpsc::channel();
        let gate = Mutex::new(gate);
        let driver = BlockingActionDriver {
            apps_probe: Some(Box::new(move || {
                let _sent = entered.send(());
                if let Ok(gate) = gate.lock() {
                    let _released = gate.recv_timeout(Duration::from_secs(5));
                }
            })),
            ..BlockingActionDriver::new()
        };
        let engine = ComputerEngine::new(Arc::new(driver));
        assert_eq!(engine.leases().0, 0);
        let (input, rx) = mpsc::channel();
        let (tx, output) = mpsc::channel();
        let (finished, result) = mpsc::channel();
        let handle = thread::spawn(move || {
            let res = NdjsonServer::new(engine).with_idle_exit_duration(Duration::from_millis(50)).run(
                || ChannelBufReader::new(rx),
                ChannelLineWriter::new(tx),
                None,
            );
            drop(finished.send(res));
        });

        send_request(&input, "lease-free-job", "apps", Value::Null)?;
        blocked.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?;
        assert_eq!(output.recv_timeout(Duration::from_millis(90)), Err(mpsc::RecvTimeoutError::Timeout));
        unblock.send(()).map_err(|e| e.to_string())?;

        let first = receive_response(&output)?;
        let second = receive_response(&output)?;
        let (ack, reply) = if first["type"] == "event" { (first, second) } else { (second, first) };
        assert_eq!(ack["event"], "shutdown_ack");
        assert_eq!(reply["request_id"], "lease-free-job");
        assert_eq!(reply["ok"], true);
        result.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?.map_err(|e| e.to_string())?;
        handle.join().map_err(|_| "server panicked".to_string())?;
        drop(input);
        Ok(())
    }

    #[test]
    fn every_line_has_the_shape_the_app_reads() {
        let line = |bytes: Vec<u8>| String::from_utf8(bytes).unwrap_or_default();
        assert_eq!(
            line(reply("r1".into(), Ok(ShutdownResponse { ok: true, shutdown: true }))),
            "{\"type\":\"result\",\"request_id\":\"r1\",\"ok\":true,\"result\":{\"ok\":true,\"shutdown\":true}}\n"
        );
        assert_eq!(
            line(error_reply("r2".into(), DriverError::refused(RefusalCode::StaleElement, "gone"))),
            "{\"type\":\"result\",\"request_id\":\"r2\",\"ok\":false,\"error\":{\"code\":\"stale_element\",\"message\":\"gone\",\"refusal\":\"stale_element\"}}\n"
        );
        assert_eq!(
            line(error_reply("r3".into(), DriverError::new("broke"))),
            "{\"type\":\"result\",\"request_id\":\"r3\",\"ok\":false,\"error\":{\"code\":\"driver_error\",\"message\":\"broke\"}}\n"
        );
        assert_eq!(
            line(encode(&ServerMessage::<()>::ProtocolError { message: "bad frame".into() })),
            "{\"type\":\"protocol_error\",\"message\":\"bad frame\"}\n"
        );
        let ended =
            AsyncEvent::ForegroundEnded { lease_id: "l".into(), foreground_id: "fg".into(), reason: "released".into() };
        for (event, want) in [
            (AsyncEvent::ShutdownAck, "\"event\":\"shutdown_ack\"".to_string()),
            (
                AsyncEvent::LeaseStopped { lease_id: "l".into(), reason: "stop".into() },
                "\"event\":\"lease_stopped\",\"lease_id\":\"l\",\"reason\":\"stop\"".into(),
            ),
            (
                ended,
                "\"event\":\"foreground_ended\",\"lease_id\":\"l\",\"foreground_id\":\"fg\",\"reason\":\"released\""
                    .into(),
            ),
        ] {
            assert_eq!(line(encode(&ServerMessage::<()>::Event(event))), format!("{{\"type\":\"event\",{want}}}\n"));
        }
    }

    #[test]
    fn live_dispatch_panics_are_replies_and_both_lanes_stay_alive() -> Result<(), String> {
        let driver = Arc::new(BlockingActionDriver::new());
        driver.panic_in_apps.store(true, Ordering::Release);
        driver.panic_in_permissions.store(true, Ordering::Release);
        let server = NdjsonServer::new(ComputerEngine::new(driver)).with_idle_exit_secs(0);
        let (input, rx) = mpsc::channel();
        let (tx, output) = mpsc::channel();
        let server_thread =
            thread::spawn(move || server.run(|| ChannelBufReader::new(rx), ChannelLineWriter::new(tx), None));
        for (id, method, panic) in [
            ("data-panic", "apps", Some("test driver panic")),
            ("control-panic", "health", Some("permission panic")),
            ("data-recovered", "apps", None),
            ("control-recovered", "health", None),
        ] {
            input
                .send(format!("{}\n", serde_json::json!({"request_id": id, "method": method})).into_bytes())
                .map_err(|e| e.to_string())?;
            let line = output.recv_timeout(Duration::from_secs(2)).map_err(|e| e.to_string())?;
            let response: Value = serde_json::from_str(&line).map_err(|e| e.to_string())?;
            assert_eq!(response["request_id"], id);
            assert_eq!(response["ok"], panic.is_none());
            if let Some(message) = panic {
                assert_eq!(response["error"]["message"], format!("internal panic in helper: {message}"));
            }
        }
        drop(input);
        server_thread.join().map_err(|_| "server panicked".to_string())?.map_err(|e| e.to_string())
    }

    #[test]
    fn control_plane_health_and_stop_respond_immediately_during_blocked_act() -> Result<(), String> {
        let driver = Arc::new(BlockingActionDriver::new());
        let entered = Arc::clone(&driver.entered);
        let unblocked_by_fence = Arc::clone(&driver.unblocked_by_fence);

        let engine = ComputerEngine::new(driver);
        let server = NdjsonServer::new(engine).with_idle_exit_secs(0);

        let (stdin_tx, stdin_rx) = mpsc::channel::<Vec<u8>>();
        let (stdout_tx, stdout_rx) = mpsc::channel::<String>();

        let server_thread = thread::spawn(move || {
            server.run(|| ChannelBufReader::new(stdin_rx), ChannelLineWriter::new(stdout_tx), None)
        });

        let send = |line: &str| -> Result<(), String> {
            stdin_tx.send(format!("{line}\n").into_bytes()).map_err(|e| e.to_string())
        };
        let recv = |timeout: Duration| -> Result<Value, String> {
            let raw = stdout_rx.recv_timeout(timeout).map_err(|e| format!("recv timeout: {e}"))?;
            serde_json::from_str(&raw).map_err(|e| e.to_string())
        };

        // 1. Start lease & observe on the FIFO data plane.
        send(r#"{"request_id":"req-start","method":"start","params":{"app_id":"com.example.slow"}}"#)?;
        let start_resp = recv(Duration::from_secs(2))?;
        assert_eq!(start_resp["request_id"], "req-start");
        assert_eq!(start_resp["ok"], true);
        let lease_id = start_resp["result"]["lease_id"].as_str().ok_or("missing lease_id")?.to_string();

        send(
            &serde_json::json!({
                "request_id": "req-obs",
                "method": "observe",
                "params": { "lease_id": lease_id }
            })
            .to_string(),
        )?;
        let obs_resp = recv(Duration::from_secs(2))?;
        assert_eq!(obs_resp["request_id"], "req-obs");
        assert_eq!(obs_resp["ok"], true);
        let snap_id = obs_resp["result"]["snapshot_id"].as_str().ok_or("missing snapshot_id")?.to_string();
        let token =
            obs_resp["result"]["elements"][0]["element_token"].as_str().ok_or("missing element_token")?.to_string();

        // 2. Dispatch a slow blocking `act` on the data plane and wait until it is actively in flight.
        send(
            &serde_json::json!({
                "request_id": "req-act",
                "method": "act",
                "params": {
                    "lease_id": lease_id,
                    "snapshot_id": snap_id,
                    "kind": {
                        "action": "click",
                        "target": { "kind": "element", "element_id": 1, "element_token": token }
                    }
                }
            })
            .to_string(),
        )?;
        {
            let guard = entered.0.lock().map_err(|_| "entered lock poisoned".to_string())?;
            let (flag, _) = entered
                .1
                .wait_timeout_while(guard, Duration::from_secs(2), |in_flight| !*in_flight)
                .map_err(|_| "entered wait failed".to_string())?;
            assert!(*flag, "blocking act did not enter driver::perform_action in time");
        }

        // 3. Control-plane `health` must respond immediately while `act` is still blocked in flight!
        let t_health = Instant::now();
        send(r#"{"request_id":"req-health","method":"health","params":{}}"#)?;
        let health_resp = recv(Duration::from_millis(500))?;
        assert_eq!(health_resp["request_id"], "req-health");
        assert_eq!(health_resp["ok"], true);
        assert!(t_health.elapsed() < Duration::from_millis(500));

        // 4. Control-plane `stop` must respond immediately AND trip `RevocationFence` mid-action!
        let t_stop = Instant::now();
        send(
            &serde_json::json!({
                "request_id": "req-stop",
                "method": "stop",
                "params": { "lease_id": lease_id, "reason": "user_abort", "user_initiated": true }
            })
            .to_string(),
        )?;
        let r1 = recv(Duration::from_millis(500))?;
        let r2 = recv(Duration::from_millis(500))?;
        assert!(t_stop.elapsed() < Duration::from_millis(500));

        let (stop_resp, act_resp) = if r1["request_id"] == "req-stop" { (r1, r2) } else { (r2, r1) };
        assert_eq!(stop_resp["request_id"], "req-stop");
        assert_eq!(stop_resp["ok"], true);
        assert_eq!(stop_resp["result"]["stopped"], true);

        assert_eq!(act_resp["request_id"], "req-act");
        assert_eq!(act_resp["ok"], true);
        assert_eq!(act_resp["result"]["effect"], "refused");
        assert_eq!(act_resp["result"]["code"], "lease_revoked");
        assert!(unblocked_by_fence.load(Ordering::Acquire), "act should have been unblocked by RevocationFence");

        // 5. Clean shutdown.
        send(r#"{"request_id":"req-shutdown","method":"shutdown","params":{}}"#)?;
        let shutdown_resp = recv(Duration::from_secs(1))?;
        assert_eq!(shutdown_resp["request_id"], "req-shutdown");
        assert_eq!(shutdown_resp["ok"], true);
        drop(stdin_tx);

        server_thread.join().map_err(|_| "server thread panicked".to_string())?.map_err(|e| e.to_string())?;
        Ok(())
    }

    #[test]
    fn piped_stdin_eof_drains_queued_data_jobs_reliably() -> Result<(), String> {
        for _ in 0..5 {
            let driver = Arc::new(BlockingActionDriver::new());
            let (tx, output) = mpsc::channel();
            let input = br#"{"request_id":"a","method":"apps"}
{"request_id":"b","method":"apps"}
"#;
            NdjsonServer::new(ComputerEngine::new(driver))
                .with_idle_exit_secs(0)
                .run(|| &input[..], ChannelLineWriter::new(tx), None)
                .map_err(|e| e.to_string())?;
            let lines: Vec<Value> = output
                .try_iter()
                .map(|l| serde_json::from_str::<Value>(&l))
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| e.to_string())?;
            assert_eq!(lines.len(), 2);
            assert_eq!(lines[0]["request_id"], "a");
            assert_eq!(lines[0]["ok"], true);
            assert_eq!(lines[1]["request_id"], "b");
            assert_eq!(lines[1]["ok"], true);
        }
        Ok(())
    }

    #[test]
    fn writer_queue_overflow_fails_closed_and_critical_events_never_evict_rpc_replies() {
        let q = WriterQueue::default();
        // Burst more critical events than RESERVED_CRITICAL_CONTROL_SLOTS after queuing an RPC reply:
        // only oldest critical events evict; the control RPC reply must remain intact.
        assert!(q.push_control(b"{\"request_id\":\"rpc-1\"}\n".to_vec()));
        for i in 0..(RESERVED_CRITICAL_CONTROL_SLOTS * 2) {
            q.push_critical_event(format!("{{\"event\":{i}}}\n").into_bytes());
        }
        {
            let frames = q.lock();
            assert_eq!(frames.critical_events.len(), RESERVED_CRITICAL_CONTROL_SLOTS);
            assert_eq!(frames.control.len(), 1);
            assert_eq!(frames.control[0], b"{\"request_id\":\"rpc-1\"}\n");
        }
        // Filling the remaining control slots and pushing one more must fail closed.
        for _ in 1..MAX_QUEUED_CONTROL_REPLIES {
            assert!(q.push_control(b"{\"ok\":true}\n".to_vec()));
        }
        assert!(!q.push_control(b"{\"ok\":true}\n".to_vec()), "overflow must fail closed, not silently drop");
        assert!(q.broken.load(Ordering::Acquire));
    }
}
