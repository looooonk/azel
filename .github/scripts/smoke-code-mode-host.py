#!/usr/bin/env python3
"""Run JavaScript in the packaged host over its production gRPC stdio transport."""

from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile

import grpc


def run_session(channel, messages, services):
    host = services.CodeModeHostStub(channel)
    lease = host.OpenSession(messages.OpenSessionRequest(), timeout=30)
    try:
        opened = next(lease)
        assert opened.HasField("opened") and opened.opened.session_id, opened
        session_id = opened.opened.session_id
        request = messages.ExecuteRequest(
            session_id=session_id, execution_id="release-smoke", tool_call_id="release-smoke",
            source="text(6 * 7);", yield_time_ms=10000, max_output_tokens=100,
        )
        started, result = host.Execute(request, timeout=20)
        assert started.started.execution_id == request.execution_id, started
        outcome = result.outcome
        assert outcome.HasField("completed") and not outcome.completed.HasField("error_text"), result
        assert list(outcome.content_items) == [
            messages.ContentItem(text=messages.TextContent(text="42"))
        ], outcome
        host.CloseSession(messages.CloseSessionRequest(session_id=session_id), timeout=5)
    finally:
        lease.cancel()


def smoke(binary, schema):
    with tempfile.TemporaryDirectory() as directory:
        # Generate the client from the schema shipped by the source revision under test.
        shutil.copyfile(schema, Path(directory) / "code_mode.proto")
        sys.path.insert(0, directory)
        messages, services = grpc.protos_and_services("code_mode.proto")

        # Give the host the accepted socket as stdin/stdout so the gRPC client can
        # exercise the default stdio transport without starting a network service.
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(10)
            port = listener.getsockname()[1]
            with grpc.insecure_channel(f"127.0.0.1:{port}") as channel:
                ready = grpc.channel_ready_future(channel)
                connection, _ = listener.accept()
                with connection:
                    host = subprocess.Popen([binary], stdin=connection, stdout=connection)
                try:
                    ready.result(timeout=10)
                    run_session(channel, messages, services)
                    channel.close()
                    if host.wait(timeout=10) != 0:
                        raise RuntimeError(f"Code-mode host exited with status {host.returncode}")
                finally:
                    if host.poll() is None:
                        host.kill()
                        host.wait()


if __name__ == "__main__":
    smoke(*sys.argv[1:])
    print("Code-mode runtime executed JavaScript successfully")
