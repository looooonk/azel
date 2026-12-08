//! Helpers shared by this crate's unit tests.

use std::io::Write;
use std::path::Path;
use std::process::Command;
use std::process::Stdio;

/// Writes an executable script at `path`. Needs `sh`.
///
/// A short-lived `sh` process writes the file, so this test process never holds
/// it open for writing. Otherwise a concurrent test that forks could inherit that
/// descriptor, and Linux would refuse to run the script with "Text file busy".
#[cfg(unix)]
pub(crate) fn write_executable(path: &Path, contents: &str) {
    let mut writer = Command::new("sh")
        .args(["-c", "cat > \"$1\" && chmod 755 \"$1\"", "sh"])
        .arg(path)
        .stdin(Stdio::piped())
        .spawn()
        .expect("start sh to write the script");
    writer
        .stdin
        .take()
        .expect("sh stdin")
        .write_all(contents.as_bytes())
        .expect("send the script to sh");
    assert!(
        writer.wait().expect("wait for sh").success(),
        "sh failed to write {}",
        path.display()
    );
}

/// The agent's end of an in-memory ACP transport.
pub(crate) struct FakeAgent {
    lines: tokio::io::Lines<tokio::io::BufReader<tokio::io::ReadHalf<tokio::io::DuplexStream>>>,
    writer: tokio::io::WriteHalf<tokio::io::DuplexStream>,
}

/// The client's ends of the transport.
pub(crate) type ClientEnds = (
    tokio::io::ReadHalf<tokio::io::DuplexStream>,
    tokio::io::WriteHalf<tokio::io::DuplexStream>,
);

/// An in-memory transport between a client and a scripted agent.
pub(crate) fn fake_agent() -> (ClientEnds, FakeAgent) {
    use tokio::io::AsyncBufReadExt;
    let (client, agent) = tokio::io::duplex(1 << 20);
    let (client_reader, client_writer) = tokio::io::split(client);
    let (agent_reader, agent_writer) = tokio::io::split(agent);
    let agent = FakeAgent {
        lines: tokio::io::BufReader::new(agent_reader).lines(),
        writer: agent_writer,
    };
    ((client_reader, client_writer), agent)
}

impl FakeAgent {
    /// The next message the client sent.
    pub(crate) async fn next(&mut self) -> serde_json::Value {
        let line = tokio::time::timeout(std::time::Duration::from_secs(10), self.lines.next_line())
            .await
            .expect("the client sent something in time")
            .expect("readable")
            .expect("the client is still connected");
        serde_json::from_str(&line).expect("the client sends JSON")
    }

    pub(crate) async fn send(&mut self, message: serde_json::Value) {
        self.send_line(&message.to_string()).await;
    }

    pub(crate) async fn send_line(&mut self, line: &str) {
        use tokio::io::AsyncWriteExt;
        self.writer.write_all(line.as_bytes()).await.unwrap();
        self.writer.write_all(b"\n").await.unwrap();
        self.writer.flush().await.unwrap();
    }

    /// Answers the client's `initialize` with what agy 1.5.26 sent.
    pub(crate) async fn complete_handshake(&mut self) -> serde_json::Value {
        let request = self.next().await;
        let mut reply: serde_json::Value =
            serde_json::from_str(include_str!("../tests/fixtures/1.5.26/initialize.jsonl").trim())
                .unwrap();
        reply["id"] = request["id"].clone();
        self.send(reply).await;
        request
    }
}
