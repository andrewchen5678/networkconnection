//! Serves an endless 200 Hz tone as WAV over HTTP: 5 seconds at once, then 96,000 bytes per second.
//! Run with --help for usage.

use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::ExitCode;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant};

/// Every address of the machine, IPv4 and IPv6.
const DEFAULT_ADDRESS: &str = "[::]:8200";
const TONE_HZ: u32 = 200;
const SAMPLE_RATE: u32 = 48_000;
const AMPLITUDE: f64 = 0.25;
const CHUNK: Duration = Duration::from_millis(100);
const CHUNK_SAMPLES: u32 = SAMPLE_RATE / 10;
/// Sent at once, since players such as ffplay start only after reading about 4 seconds of audio.
const HEAD_START_CHUNKS: u32 = 50;
const MAX_CLIENTS: usize = 64;
const MAX_REQUEST: usize = 8192;
const TIMEOUT: Duration = Duration::from_secs(10);

static CLIENTS: AtomicUsize = AtomicUsize::new(0);

/// Holds one of the client places, and gives it back when dropped.
struct Place;

impl Place {
    fn take() -> Option<Self> {
        CLIENTS
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |count| {
                (count < MAX_CLIENTS).then_some(count + 1)
            })
            .ok()
            .map(|_| Self)
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        CLIENTS.fetch_sub(1, Ordering::Relaxed);
    }
}

/// 100 ms of 16-bit mono samples. That is a whole number of cycles, so repeating it is seamless.
fn tone_chunk() -> Vec<u8> {
    (0..CHUNK_SAMPLES)
        .flat_map(|n| {
            let phase = f64::from(n * TONE_HZ % SAMPLE_RATE) / f64::from(SAMPLE_RATE);
            let level = (phase * std::f64::consts::TAU).sin() * AMPLITUDE;
            ((level * f64::from(i16::MAX)).round() as i16).to_le_bytes()
        })
        .collect()
}

/// The length is unknown, so both sizes are the maximum. Some players stop there, after 12 hours.
fn wav_header() -> Vec<u8> {
    let mut header = Vec::with_capacity(44);
    header.extend(b"RIFF");
    header.extend(u32::MAX.to_le_bytes());
    header.extend(b"WAVEfmt ");
    header.extend(16u32.to_le_bytes());
    header.extend(1u16.to_le_bytes()); // PCM
    header.extend(1u16.to_le_bytes()); // channels
    header.extend(SAMPLE_RATE.to_le_bytes());
    header.extend((SAMPLE_RATE * 2).to_le_bytes()); // bytes per second
    header.extend(2u16.to_le_bytes()); // bytes per sample
    header.extend(16u16.to_le_bytes()); // bits per sample
    header.extend(b"data");
    header.extend(u32::MAX.to_le_bytes());
    header
}

#[derive(Debug, PartialEq)]
enum Reply {
    Stream,
    Headers,
    Error(&'static str),
}

fn route(request: &[u8]) -> Reply {
    let line = request.split(|&byte| byte == b'\r').next().unwrap_or(&[]);
    let Ok(line) = std::str::from_utf8(line) else {
        return Reply::Error("400 Bad Request");
    };
    let mut parts = line.split(' ');
    let (Some(method), Some(target), Some(version)) = (parts.next(), parts.next(), parts.next())
    else {
        return Reply::Error("400 Bad Request");
    };
    if !version.starts_with("HTTP/1.") {
        return Reply::Error("400 Bad Request");
    }
    if target.split('?').next() != Some("/") {
        return Reply::Error("404 Not Found");
    }
    match method {
        "GET" => Reply::Stream,
        "HEAD" => Reply::Headers,
        _ => Reply::Error("405 Method Not Allowed"),
    }
}

/// Stops early if the data can't be HTTP, so that an https:// URL fails at once instead of timing out.
fn read_request(stream: &mut TcpStream) -> io::Result<Vec<u8>> {
    let mut request: Vec<u8> = Vec::new();
    let mut buffer = [0; 4096];
    let deadline = Instant::now() + TIMEOUT; // for the whole request, so slow clients can't hold a place
    while !request.windows(4).any(|end| end == b"\r\n\r\n") {
        // Fails once no time is left, since a zero timeout is an error.
        stream.set_read_timeout(Some(deadline.saturating_duration_since(Instant::now())))?;
        let count = stream.read(&mut buffer)?;
        if count == 0 || request.len() + count > MAX_REQUEST {
            return Err(io::ErrorKind::InvalidData.into());
        }
        request.extend(&buffer[..count]);
        if !request[0].is_ascii_uppercase() {
            break;
        }
    }
    Ok(request)
}

fn send_error(stream: &mut TcpStream, status: &str) -> io::Result<()> {
    let allow = if status.starts_with("405") {
        "Allow: GET, HEAD\r\n"
    } else {
        ""
    };
    write!(
        stream,
        "HTTP/1.1 {status}\r\n{allow}Content-Length: 0\r\nConnection: close\r\n\r\n"
    )
}

/// Returns only once the client is gone, or on an error reply.
fn serve(stream: &mut TcpStream) -> io::Result<()> {
    stream.set_write_timeout(Some(TIMEOUT))?;
    stream.set_nodelay(true)?;
    let reply = route(&read_request(stream)?);
    if let Reply::Error(status) = reply {
        return send_error(stream, status);
    }
    stream.write_all(
        b"HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nCache-Control: no-store\r\n\
          Connection: close\r\n\r\n",
    )?;
    if reply == Reply::Headers {
        return Ok(());
    }
    stream.write_all(&wav_header())?;
    let chunk = tone_chunk();
    for _ in 0..HEAD_START_CHUNKS {
        stream.write_all(&chunk)?;
    }
    // Each chunk is due at a fixed time after the first, so delays don't add up.
    let mut due = Instant::now();
    loop {
        stream.write_all(&chunk)?;
        due += CHUNK;
        thread::sleep(due.saturating_duration_since(Instant::now()));
    }
}

fn usage() -> String {
    format!("Usage: tone-server [ADDR:PORT]    (default {DEFAULT_ADDRESS})")
}

fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let address = match arguments.as_slice() {
        [] => DEFAULT_ADDRESS,
        [flag] if flag == "-h" || flag == "--help" => {
            println!("{}", usage());
            return ExitCode::SUCCESS;
        }
        [flag] if flag == "-V" || flag == "--version" => {
            println!("tone-server {}", env!("CARGO_PKG_VERSION"));
            return ExitCode::SUCCESS;
        }
        [address] if !address.starts_with('-') => address,
        _ => {
            eprintln!("{}", usage());
            return ExitCode::from(2);
        }
    };
    let listener = match TcpListener::bind(address) {
        Ok(listener) => listener,
        Err(error) => {
            eprintln!("Can't listen on {address}: {error}");
            return ExitCode::FAILURE;
        }
    };
    println!("Serving a {TONE_HZ} Hz tone on http://{address}/");
    for stream in listener.incoming() {
        let Ok(mut stream) = stream else {
            thread::sleep(CHUNK); // out of file descriptors, for example
            continue;
        };
        // Refused here, so that extra connections never get a thread. Their request is left unread, so
        // some see the connection drop instead of the 503.
        let Some(place) = Place::take() else {
            let _ = send_error(&mut stream, "503 Service Unavailable");
            continue;
        };
        // If no thread can start, the closure is dropped, which closes the connection.
        let _ = thread::Builder::new().spawn(move || {
            let _place = place;
            let _ = serve(&mut stream);
        });
    }
    ExitCode::SUCCESS
}

#[cfg(test)]
mod tests {
    use super::*;

    fn samples() -> Vec<i16> {
        tone_chunk()
            .as_chunks::<2>()
            .0
            .iter()
            .map(|&pair| i16::from_le_bytes(pair))
            .collect()
    }

    #[test]
    fn chunk_is_a_200_hz_tone() {
        let samples = samples();
        assert_eq!(samples.len(), 4800);
        let rising = (0..samples.len())
            .filter(|&n| samples[n] <= 0 && samples[(n + 1) % samples.len()] > 0)
            .count();
        assert_eq!(rising, 20); // in 100 ms
        assert_eq!(samples.iter().max(), Some(&8192));
    }

    #[test]
    fn chunk_repeats_seamlessly() {
        let samples = samples();
        let step = |a: i16, b: i16| (i32::from(b) - i32::from(a)).abs();
        let largest = samples.windows(2).map(|w| step(w[0], w[1])).max().unwrap();
        assert!(step(samples[4799], samples[0]) <= largest);
    }

    #[test]
    fn header_describes_the_samples() {
        let header = wav_header();
        assert_eq!(header.len(), 44);
        assert_eq!(&header[..4], b"RIFF");
        assert_eq!(header[24..28], 48_000u32.to_le_bytes());
        assert_eq!(header[28..32], 96_000u32.to_le_bytes());
        assert_eq!(&header[36..40], b"data");
    }

    #[test]
    fn routes() {
        assert_eq!(route(b"GET / HTTP/1.1\r\n\r\n"), Reply::Stream);
        assert_eq!(route(b"GET /?x=1 HTTP/1.1\r\n\r\n"), Reply::Stream);
        assert_eq!(route(b"HEAD / HTTP/1.1\r\n\r\n"), Reply::Headers);
        assert_eq!(
            route(b"GET /x HTTP/1.1\r\n\r\n"),
            Reply::Error("404 Not Found")
        );
        assert_eq!(
            route(b"POST / HTTP/1.1\r\n\r\n"),
            Reply::Error("405 Method Not Allowed")
        );
        assert_eq!(route(b"\x16\x03\x01"), Reply::Error("400 Bad Request"));
        assert_eq!(route(b"hello\r\n\r\n"), Reply::Error("400 Bad Request"));
    }
}
