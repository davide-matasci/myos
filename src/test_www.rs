//! The test web server: what the guest's network tests fetch instead of a
//! site on the internet, whose answers vary (a rate limit, a 503) from run
//! to run. Plain HTTP on 127.0.0.1:[`HTTP_PORT`] and HTTPS on
//! 127.0.0.1:[`HTTPS_PORT`], which the guest reaches through QEMU's user
//! network as 10.0.2.2. HTTPS presents `user/tests/tls/server.pem`, signed
//! by an intermediate CA it sends along, as a site does, under the test CA
//! the guest's tests trust alone (`/lib/myos-tests/test-ca.pem`).
//!
//! Both serve `/hello.txt`, [`HELLO`], and `/hello.html`, [`HELLO_HTML`],
//! and under `/hostile/` a package mirror whose archives try to leave the
//! directory `get-myos` unpacks them in ([`hostile`]).

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, OnceLock};

use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};

pub const HTTP_PORT: u16 = 8766;
pub const HTTPS_PORT: u16 = 8767;
pub const HELLO: &str = "hello from the myos test server\n";
/// A page for the browser tests (packages/webkitgtk-smoke and surf): a title, a
/// blue box at the top left (200 by 100 pixels) and a script that writes into it.
pub const HELLO_HTML: &str = "<!DOCTYPE html>\n<html><head><title>myos test page</title>\n\
<style>body { margin: 0; background: #fff; } #box { width: 200px; height: 100px; background: #00f; }</style>\n\
</head><body><div id=\"box\"></div><p id=\"js\">no script</p>\n\
<script>document.getElementById(\"js\").textContent = \"script ran \" + 6 * 7;</script>\n\
</body></html>\n";

/// Serve both ports in background threads. A port that is taken is
/// reported and left out: the tests that need it fail then.
pub fn start(root: &Path) {
    let tls = match tls_config(&root.join("user/tests/tls")) {
        Ok(c) => Some(Arc::new(c)),
        Err(e) => {
            eprintln!("test www: no HTTPS ({e})");
            None
        }
    };
    serve(HTTP_PORT, None);
    if let Some(tls) = tls {
        serve(HTTPS_PORT, Some(tls));
    }
}

fn serve(port: u16, tls: Option<Arc<rustls::ServerConfig>>) {
    let Ok(listener) = TcpListener::bind(("127.0.0.1", port)) else {
        eprintln!("test www: port {port} busy, not serving");
        return;
    };
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let tls = tls.clone();
            std::thread::spawn(move || {
                let mut stream = stream;
                match tls {
                    Some(tls) => {
                        let Ok(mut conn) = rustls::ServerConnection::new(tls) else { return };
                        serve_one(&mut rustls::Stream::new(&mut conn, &mut stream));
                        conn.send_close_notify();
                        let _ = conn.complete_io(&mut stream);
                    }
                    None => serve_one(&mut stream),
                }
            });
        }
    });
}

fn tls_config(dir: &Path) -> Result<rustls::ServerConfig, String> {
    let certs = CertificateDer::pem_file_iter(dir.join("server.pem"))
        .and_then(|i| i.collect::<Result<Vec<_>, _>>())
        .map_err(|e| format!("server.pem: {e}"))?;
    let key = PrivateKeyDer::from_pem_file(dir.join("server.key")).map_err(|e| format!("server.key: {e}"))?;
    rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .and_then(|b| b.with_no_client_auth().with_single_cert(certs, key))
        .map_err(|e| e.to_string())
}

/// One request (a GET: its line, then the headers up to the blank line),
/// then the answer, after which the connection closes.
fn serve_one<S: Read + Write>(stream: &mut S) {
    let mut reader = BufReader::new(&mut *stream);
    let mut line = String::new();
    if reader.read_line(&mut line).is_err() {
        return;
    }
    loop {
        let mut h = String::new();
        if reader.read_line(&mut h).unwrap_or(0) == 0 || h.trim().is_empty() {
            break;
        }
    }
    drop(reader);
    let mut words = line.split_whitespace();
    let response = match (words.next(), words.next()) {
        (Some("GET"), Some("/hello.txt")) => reply("200 OK", "text/plain", HELLO.as_bytes()),
        (Some("GET"), Some("/hello.html")) => reply("200 OK", "text/html", HELLO_HTML.as_bytes()),
        (Some("GET"), Some(path)) if path.starts_with("/hostile/") => match hostile(&path["/hostile/".len()..]) {
            Some(body) => reply("200 OK", "application/octet-stream", body),
            None => reply("404 Not Found", "text/plain", b""),
        },
        _ => reply("404 Not Found", "text/plain", b""),
    };
    let _ = stream.write_all(&response);
    let _ = stream.flush();
}

fn reply(status: &str, content_type: &str, body: &[u8]) -> Vec<u8> {
    let mut r = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )
    .into_bytes();
    r.extend_from_slice(body);
    r
}

/// Where the hostile packages aim: a directory of the guest's that the
/// test makes and finds empty afterwards (user/get-myos/test.sh).
const HOSTILE_OUT: &str = "tmp/hostile-out";

/// A file of the hostile mirror (`get-myos -m http://10.0.2.2:8766/hostile`):
/// `<arch>-index.txt`, the same for every arch, or a package named there.
/// Each archive is well formed and has the size and SHA-256 its index line
/// says, so that what refuses it is the unpacker alone; what it holds would
/// put a file named `pwned` in `/tmp/hostile-out`:
///
/// - `link-abs`: a symlink to that directory, then a file through it;
/// - `link-up`: the same with a symlink that climbs there with `..`;
/// - `dotdot`: a file whose own name climbs there.
fn hostile(file: &str) -> Option<&'static [u8]> {
    static FILES: OnceLock<Vec<(String, Vec<u8>)>> = OnceLock::new();
    let files = FILES.get_or_init(|| {
        let up = format!("{}{HOSTILE_OUT}", "../".repeat(12));
        let file = |name: &str| (name.to_string(), None);
        let link = |name: &str, target: &str| (name.to_string(), Some(target.to_string()));
        let packages = [
            ("link-abs", vec![link("out", &format!("/{HOSTILE_OUT}")), file("out/pwned")]),
            ("link-up", vec![link("out", &up), file("out/pwned")]),
            ("dotdot", vec![file("bin/fine"), file(&format!("{up}/pwned"))]),
        ];
        let mut files = Vec::new();
        let mut index = String::new();
        for (name, entries) in packages {
            let archive = gzip_stored(&ustar(&entries));
            let file = format!("{name}.tar.gz");
            index.push_str(&format!("{name} 000000000001 {} {} {file} -\n", archive.len(), sha256(&archive)));
            files.push((file, archive));
        }
        files.push((String::from("index.txt"), index.into_bytes()));
        files
    });
    // `<arch>-index.txt`: the arch is the guest's to know.
    let file = if file.ends_with("-index.txt") { "index.txt" } else { file };
    files.iter().find(|(name, _)| name == file).map(|(_, body)| body.as_slice())
}

/// A ustar archive of `entries`, each a name and a symlink's target or,
/// for a regular file, none (its content is the name).
fn ustar(entries: &[(String, Option<String>)]) -> Vec<u8> {
    fn put(field: &mut [u8], bytes: &[u8]) {
        field[..bytes.len()].copy_from_slice(bytes);
    }
    let mut out = Vec::new();
    for (name, link) in entries {
        let data = if link.is_some() { &b""[..] } else { name.as_bytes() };
        let mut h = [0u8; 512];
        put(&mut h[0..100], name.as_bytes());
        put(&mut h[100..108], b"0000755");
        put(&mut h[108..116], b"0000000");
        put(&mut h[116..124], b"0000000");
        put(&mut h[124..136], format!("{:011o}", data.len()).as_bytes());
        put(&mut h[136..148], b"00000000000");
        h[148..156].copy_from_slice(b"        ");
        h[156] = if link.is_some() { b'2' } else { b'0' };
        put(&mut h[157..257], link.as_deref().unwrap_or("").as_bytes());
        put(&mut h[257..263], b"ustar\0");
        put(&mut h[263..265], b"00");
        let sum: u32 = h.iter().map(|b| u32::from(*b)).sum();
        put(&mut h[148..156], format!("{sum:06o}\0 ").as_bytes());
        out.extend_from_slice(&h);
        out.extend_from_slice(data);
        out.resize(out.len().next_multiple_of(512), 0);
    }
    out.resize(out.len() + 1024, 0);
    out
}

/// `data` as a gzip member of stored (uncompressed) deflate blocks.
fn gzip_stored(data: &[u8]) -> Vec<u8> {
    let mut out = vec![0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff];
    let mut blocks = data.chunks(0xffff).peekable();
    while let Some(block) = blocks.next() {
        let len = block.len() as u16;
        out.push(u8::from(blocks.peek().is_none()));
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&(!len).to_le_bytes());
        out.extend_from_slice(block);
    }
    let mut crc = !0u32;
    for byte in data {
        crc ^= u32::from(*byte);
        for _ in 0..8 {
            crc = (crc >> 1) ^ (0xedb8_8320 & 0u32.wrapping_sub(crc & 1));
        }
    }
    out.extend_from_slice(&(!crc).to_le_bytes());
    out.extend_from_slice(&(data.len() as u32).to_le_bytes());
    out
}

/// The SHA-256 of `data` in hex (sha256sum's, as the packages' own:
/// src/packages.rs).
fn sha256(data: &[u8]) -> String {
    let mut child = Command::new("sha256sum")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("run sha256sum");
    child.stdin.take().expect("sha256sum's input").write_all(data).expect("write to sha256sum");
    let output = child.wait_with_output().expect("wait for sha256sum");
    assert!(output.status.success(), "sha256sum failed");
    String::from_utf8_lossy(&output.stdout).split_whitespace().next().expect("sha256sum output").to_string()
}
