mod sandbox;

use minato::ourin::Session;
use std::fs::File;
use std::io::{self, BufRead, Read, Write};
use std::os::fd::FromRawFd;
use std::path::Path;

const LIMIT: usize = 1_048_576;
const BAD_RESPONSE: &[u8] = b"SHIORI/3.0 500 Internal Server Error\r\n\r\n";

fn wire_error() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid SHIOLINK frame")
}

fn read_line(input: &mut impl BufRead, line: &mut Vec<u8>, limit: usize) -> io::Result<bool> {
    line.clear();
    let count = Read::by_ref(input)
        .take((limit + 1) as u64)
        .read_until(b'\n', line)?;
    if count == 0 {
        return Ok(false);
    }
    if count > limit || line.pop() != Some(b'\n') {
        return Err(wire_error());
    }
    if line.last() == Some(&b'\r') {
        line.pop();
    }
    if line.contains(&0) || line.contains(&b'\r') {
        return Err(wire_error());
    }
    Ok(true)
}

fn read_request(
    input: &mut impl BufRead,
    line: &mut Vec<u8>,
    wire: &mut Vec<u8>,
) -> io::Result<()> {
    wire.clear();
    while read_line(input, line, LIMIT - wire.len())? {
        if wire.len() + line.len() + 2 > LIMIT {
            return Err(wire_error());
        }
        wire.extend_from_slice(line);
        wire.extend_from_slice(b"\r\n");
        if line.is_empty() {
            return Ok(());
        }
    }
    Err(io::Error::new(
        io::ErrorKind::UnexpectedEof,
        "incomplete SHIORI request",
    ))
}

fn well_framed(response: &[u8]) -> bool {
    if response.len() > LIMIT || !response.starts_with(b"SHIORI/3.0 ") || response.contains(&0) {
        return false;
    }
    let mut lines = response.split_inclusive(|&byte| byte == b'\n');
    lines.any(|line| line == b"\r\n" || line == b"\n") && lines.next().is_none()
}

fn protocol_pipe() -> io::Result<File> {
    // Keep Minato diagnostics separate from the SHIOLINK byte stream.
    let duplicate = unsafe { libc::fcntl(libc::STDOUT_FILENO, libc::F_DUPFD_CLOEXEC, 3) };
    if duplicate < 0 {
        return Err(io::Error::last_os_error());
    }
    let pipe = unsafe { File::from_raw_fd(duplicate) };
    if unsafe { libc::dup2(libc::STDERR_FILENO, libc::STDOUT_FILENO) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(pipe)
}

fn run(
    input: &mut impl BufRead,
    output: &mut impl Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut line = Vec::new();
    if !read_line(input, &mut line, LIMIT)? {
        return Err(wire_error().into());
    }
    let path = std::str::from_utf8(line.strip_prefix(b"*L:").ok_or_else(wire_error)?)?;
    let scope = sandbox::GhostScope::new(Path::new(path))?;
    scope.enter()?;
    let mut session = Session::load(scope.directory())?;
    let mut request = Vec::new();
    while read_line(input, &mut line, LIMIT)? {
        if line == b"*U:" {
            return Ok(());
        }
        if !line.starts_with(b"*S:") || line.len() == 3 {
            return Err(wire_error().into());
        }
        output.write_all(&line)?;
        output.write_all(b"\r\n")?;
        output.flush()?;
        read_request(input, &mut line, &mut request)?;
        let response = session.request(&request);
        output.write_all(if well_framed(&response) {
            &response
        } else {
            BAD_RESPONSE
        })?;
        output.flush()?;
    }
    Ok(())
}

fn main() -> std::process::ExitCode {
    let launch = || -> Result<(), Box<dyn std::error::Error>> {
        if std::env::args_os().len() != 1 {
            return Err("minato-shiolink takes no arguments".into());
        }
        sandbox::close_inherited_descriptors()?;
        run(&mut io::stdin().lock(), &mut protocol_pipe()?)
    };
    match launch() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("minato-shiolink: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_non_utf8_requests_and_normalizes_line_endings() {
        let mut input = &b"GET SHIORI/3.0\nReference0: \x93\xfa\x96\x7b\r\n\n"[..];
        let mut line = Vec::new();
        let mut request = Vec::new();
        read_request(&mut input, &mut line, &mut request).unwrap();
        assert_eq!(
            request,
            b"GET SHIORI/3.0\r\nReference0: \x93\xfa\x96\x7b\r\n\r\n"
        );
    }

    #[test]
    fn rejects_unterminated_overlength_and_injected_frames() {
        let oversized = vec![b'a'; LIMIT + 1];
        assert!(read_line(&mut oversized.as_slice(), &mut Vec::new(), LIMIT).is_err());
        assert!(!well_framed(b"SHIORI/3.0 204 No Content\r\n"));
        assert!(!well_framed(b"SHIORI/3.0 204 No Content\r\n\r\n*S:2\r\n"));
        assert!(well_framed(b"SHIORI/3.0 204 No Content\r\n\r\n"));
    }
}
