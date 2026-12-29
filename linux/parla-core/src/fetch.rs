//! Fetch a whisper.cpp model without exposing a partial file to the daemon.
use std::fs::{self, File};
use std::io::{self, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

const SOURCE: &str = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main";
// The smallest allowed models (tiny and tiny.en) are about 77.7 MB each.
// Leave headroom for format changes while rejecting implausibly small responses.
const MIN_MODEL_BYTES: u64 = 64 * 1024 * 1024;
const MODELS: &[&str] = &[
    "tiny.en",
    "base.en",
    "small.en",
    "medium.en",
    "tiny",
    "base",
    "small",
    "medium",
    "large-v3-turbo",
];

/// Use the default model's directory even when the user configured a custom path.
pub async fn model(default_path: &Path, name: Option<&str>) -> io::Result<()> {
    fetch(
        default_path,
        name.unwrap_or("base.en"),
        SOURCE,
        Duration::from_secs(30),
        MIN_MODEL_BYTES,
    )
    .await
}

async fn fetch(default_path: &Path, name: &str, base: &str, stall: Duration, min_bytes: u64) -> io::Result<()> {
    if !MODELS.contains(&name) {
        return Err(io::Error::other(format!(
            "unknown model; choose one of: {}",
            MODELS.join(", ")
        )));
    }
    let filename = format!("ggml-{name}.bin");
    let path = default_path.with_file_name(&filename);
    let config_path = (name != "base.en").then(|| serde_json::to_string(&path)).transpose()?;
    if path.try_exists()? {
        eprintln!("Model already exists at {}", path.display());
    } else {
        fs::create_dir_all(path.parent().expect("model has a filename"))?;
        eprintln!("Downloading {filename}...");
        let client = reqwest::Client::builder()
            .read_timeout(stall)
            .build()
            .map_err(http_error)?;
        let response = client
            .get(format!("{base}/{filename}"))
            .send()
            .await
            .map_err(http_error)?;
        if response.status() != reqwest::StatusCode::OK {
            return Err(io::Error::other(format!(
                "model download returned HTTP {}",
                response.status()
            )));
        }

        let temp = path.with_extension(format!("bin.{}.part", std::process::id()));
        let file = File::create_new(&temp)?;
        let part = PartialFile(temp);
        download(response, file, min_bytes).await?;
        // A hard link publishes the complete file only if the name is still free.
        // PartialFile drops the temporary name in every case.
        match fs::hard_link(&part.0, &path) {
            Ok(()) => eprintln!("Saved {}", path.display()),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                eprintln!("Model already exists at {}", path.display())
            }
            Err(e) => return Err(e),
        }
    }
    if let Some(quoted) = config_path {
        eprintln!("Add this line at the top of your config:");
        println!("whisper_model = {quoted}");
    }
    Ok(())
}

struct PartialFile(PathBuf);

impl Drop for PartialFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn http_error(err: reqwest::Error) -> io::Error {
    if err.is_timeout() {
        io::Error::new(io::ErrorKind::TimedOut, "model download stalled")
    } else {
        io::Error::other(err.without_url())
    }
}

async fn download(mut response: reqwest::Response, file: File, min_bytes: u64) -> io::Result<()> {
    // whisper-rs-sys 0.15.0: whisper.cpp:1499 (whisper_model_load) compares a
    // little-endian u32 with GGML_FILE_MAGIC (ggml/include/ggml.h:216).
    const MAGIC: [u8; 4] = 0x67676d6c_u32.to_le_bytes();
    const MIB: u64 = 1024 * 1024;
    let total = response.content_length();
    let mut out = BufWriter::new(file);
    let mut received = 0_u64;
    let mut progress = 0;
    while let Some(chunk) = response.chunk().await.map_err(http_error)? {
        if received < MAGIC.len() as u64 {
            let expected = &MAGIC[received as usize..];
            if !chunk.iter().zip(expected).all(|(a, b)| a == b) {
                return Err(io::Error::other("not a ggml model"));
            }
        }
        out.write_all(&chunk)?;
        received += chunk.len() as u64;
        match total {
            Some(size) if size > 0 && received * 100 / size >= progress + 5 => {
                progress = received * 100 / size;
                eprintln!("{progress}%");
            }
            None if received / MIB >= progress + 4 => {
                progress = received / MIB;
                eprintln!("{progress} MiB");
            }
            _ => {}
        }
    }
    if received < min_bytes || total.is_some_and(|size| received != size) {
        return Err(io::Error::other("incomplete model download"));
    }
    out.flush()?;
    out.get_ref().sync_all()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener;

    struct Server {
        listener: TcpListener,
        default: PathBuf,
        base: String,
        copy_during_request: bool,
        min_bytes: u64,
    }

    impl Server {
        async fn new() -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let dir = std::env::temp_dir().join(format!("parla-fetch-{}-{}", std::process::id(), addr.port()));
            fs::create_dir(&dir).unwrap();
            Self {
                listener,
                default: dir.join("ggml-base.en.bin"),
                base: format!("http://{addr}"),
                copy_during_request: false,
                min_bytes: 9, // Size of our synthetic model.
            }
        }

        async fn reply(&self, headers: &str, body: &str, stall: bool) -> io::Result<()> {
            let send = async {
                let (mut socket, _) = self.listener.accept().await.unwrap();
                let mut lines = BufReader::new(&mut socket).lines();
                assert_eq!(
                    lines.next_line().await.unwrap().unwrap(),
                    "GET /ggml-tiny.en.bin HTTP/1.1"
                );
                while !lines.next_line().await.unwrap().unwrap().is_empty() {}
                if self.copy_during_request {
                    fs::write(self.default.with_file_name("ggml-tiny.en.bin"), b"lmggother").unwrap();
                }
                let response = format!("HTTP/1.1 {headers}\r\nConnection: close\r\n\r\n{body}");
                socket.write_all(response.as_bytes()).await.unwrap();
                if stall {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            };
            let limit = if stall {
                Duration::from_millis(150)
            } else {
                Duration::from_secs(5)
            };
            let get = fetch(&self.default, "tiny.en", &self.base, limit, self.min_bytes);
            tokio::pin!(get);
            tokio::select! {
                result = &mut get => result,
                () = send => get.await,
            }
        }

        async fn offline(&self, name: &str) -> io::Result<()> {
            tokio::select! {
                _ = self.listener.accept() => panic!("unexpected connection"),
                result = fetch(&self.default, name, &self.base, Duration::from_secs(1), MIN_MODEL_BYTES) => result,
            }
        }

        fn empty(&self) {
            assert_eq!(fs::read_dir(self.default.parent().unwrap()).unwrap().count(), 0);
        }
    }

    impl Drop for Server {
        fn drop(&mut self) {
            fs::remove_dir_all(self.default.parent().unwrap()).unwrap();
        }
    }

    #[tokio::test]
    async fn installs_the_complete_named_model() {
        let s = Server::new().await;
        s.reply("200 OK\r\nContent-Length: 9", "lmggmodel", false)
            .await
            .unwrap();
        assert_eq!(
            fs::read(s.default.with_file_name("ggml-tiny.en.bin")).unwrap(),
            b"lmggmodel"
        );
    }

    #[tokio::test]
    async fn accepts_split_magic_without_a_content_length() {
        let s = Server::new().await;
        s.reply(
            "200 OK\r\nTransfer-Encoding: chunked",
            "2\r\nlm\r\n7\r\nggmodel\r\n0\r\n\r\n",
            false,
        )
        .await
        .unwrap();
        assert_eq!(
            fs::read(s.default.with_file_name("ggml-tiny.en.bin")).unwrap(),
            b"lmggmodel"
        );
    }

    #[tokio::test]
    async fn refuses_undersized_models_even_when_the_transfer_is_complete() {
        let mut s = Server::new().await;
        s.min_bytes = MIN_MODEL_BYTES;
        for (headers, body) in [("200 OK\r\nContent-Length: 9", "lmggmodel"), ("200 OK", "lmgg")] {
            let err = s.reply(headers, body, false).await.unwrap_err();
            assert!(err.to_string().contains("incomplete model"));
            s.empty();
        }
    }

    #[tokio::test]
    async fn keeps_a_model_copied_during_the_request() {
        let mut s = Server::new().await;
        s.copy_during_request = true;
        s.reply("200 OK\r\nContent-Length: 9", "lmggmodel", false)
            .await
            .unwrap();
        let path = s.default.with_file_name("ggml-tiny.en.bin");
        assert_eq!(fs::read(&path).unwrap(), b"lmggother");
        fs::remove_file(path).unwrap();
        s.empty();
    }

    #[tokio::test]
    async fn short_body_leaves_no_files() {
        let s = Server::new().await;
        s.reply("200 OK\r\nContent-Length: 99", "lmggmodel", false)
            .await
            .unwrap_err();
        s.empty();
    }

    #[tokio::test]
    async fn bad_or_incomplete_magic_leaves_no_files() {
        let s = Server::new().await;
        for body in ["<html>error</html>", "lmg", ""] {
            s.reply("200 OK", body, false).await.unwrap_err();
            s.empty();
        }
    }

    #[tokio::test]
    async fn refuses_partial_content_even_with_valid_magic() {
        let s = Server::new().await;
        s.reply("206 Partial Content", "lmggmodel", false).await.unwrap_err();
        s.empty();
    }

    #[tokio::test]
    async fn unknown_name_lists_choices_without_connecting() {
        let s = Server::new().await;
        let err = s.offline("https://example.org").await.unwrap_err();
        assert!(err.to_string().contains(&MODELS.join(", ")));
        s.empty();
    }

    #[tokio::test]
    async fn keeps_existing_model_without_connecting() {
        let s = Server::new().await;
        fs::write(&s.default, "existing").unwrap();
        s.offline("base.en").await.unwrap();
        assert_eq!(fs::read(&s.default).unwrap(), b"existing");
    }

    #[tokio::test]
    async fn stalled_body_is_reported_and_leaves_no_files() {
        let s = Server::new().await;
        let err = s.reply("200 OK", "lmgg", true).await.unwrap_err();
        assert!(err.to_string().contains("stalled"), "{err}");
        s.empty();
    }
}
