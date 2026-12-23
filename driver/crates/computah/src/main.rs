//! The `computah` helper: reads newline-delimited JSON requests on stdin and answers on stdout until it is told to
//! shut down, its stdin closes, it has been idle too long, or it gets SIGTERM or SIGINT.
//!
//! `--attended` tells it a person is watching (see `policy::set_attended`). Other flags are ignored: the app still
//! passes `--no-shared-daemon`, from when there was one.

use std::io::{self, BufReader, Read, Write};
use std::os::fd::{AsFd, IntoRawFd};
use std::os::unix::net::UnixStream;
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicI32, Ordering};

use computah::{ComputerEngine, MacOsDriver, NdjsonServer};

fn main() -> ExitCode {
    computah::policy::set_attended(std::env::args().any(|arg| arg == "--attended"));
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            drop(writeln!(io::stderr(), "computah error: {err}"));
            ExitCode::FAILURE
        }
    }
}

fn run() -> io::Result<()> {
    let wait_for_signal = termination_signal()?;
    let server = NdjsonServer::new(ComputerEngine::new(Arc::new(MacOsDriver::new())));
    // A detached, blocked writer must not hold Rust's shared stdout lock when main returns.
    let stdout = std::fs::File::from(io::stdout().as_fd().try_clone_to_owned()?);
    server.run(|| BufReader::new(io::stdin()), stdout, Some(Box::new(wait_for_signal)))
}

static SIGNAL_FD: AtomicI32 = AtomicI32::new(-1);

#[allow(unsafe_code)]
extern "C" fn handle_termination(_signal: libc::c_int) {
    // SAFETY: `__error()` is this thread's `errno`, saved and restored around the handler. The descriptor is
    // nonblocking and retained until process exit; `write` is async-signal-safe and its byte lives on this stack.
    unsafe {
        let errno = libc::__error();
        let saved = *errno;
        let fd = SIGNAL_FD.swap(-1, Ordering::AcqRel);
        let byte = 1_u8;
        while fd >= 0 && libc::write(fd, (&raw const byte).cast(), 1) < 0 && *errno == libc::EINTR {}
        *errno = saved;
    }
}

/// Ignores SIGPIPE and returns a function that blocks until SIGTERM or SIGINT arrives.
#[allow(unsafe_code)]
fn termination_signal() -> io::Result<impl FnOnce() + Send + 'static> {
    // SAFETY: SIG_IGN is an allowed disposition for SIGPIPE.
    if unsafe { libc::signal(libc::SIGPIPE, libc::SIG_IGN) } == libc::SIG_ERR {
        return Err(io::Error::last_os_error());
    }
    let (mut read_end, write_end) = UnixStream::pair()?;
    write_end.set_nonblocking(true)?;
    SIGNAL_FD.store(write_end.into_raw_fd(), Ordering::Relaxed);

    // SAFETY: sigaction is initialized before installation, with a C-ABI handler, valid mask,
    // and a valid termination signal. The kernel copies the disposition during sigaction.
    unsafe {
        let mut action: libc::sigaction = std::mem::zeroed();
        action.sa_sigaction = handle_termination as *const () as libc::sighandler_t;
        action.sa_flags = libc::SA_RESTART;
        libc::sigemptyset(&raw mut action.sa_mask);
        for sig in [libc::SIGTERM, libc::SIGINT] {
            if libc::sigaction(sig, &raw const action, std::ptr::null_mut()) != 0 {
                return Err(io::Error::last_os_error());
            }
        }
    }
    Ok(move || drop(read_end.read_exact(&mut [0])))
}
