"""Exercise the native CLI against a local Chat Completions endpoint."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer


def tool(call_id, name, **arguments):
    return {
        "id": call_id,
        "type": "function",
        "function": {"name": name, "arguments": json.dumps(arguments)},
    }


def assistant(text=None, calls=None):
    message = {"role": "assistant", "content": text}
    if calls:
        message["tool_calls"] = calls
    return {"choices": [{"message": message}]}


def smoke(binary, parent):
    root = parent / "project"
    root.mkdir()
    (root / ".ignore").write_text("ignored.txt\n")
    (root / "ignored.txt").write_text("needle\n")
    (root / "notes.txt").write_text("first\nold needle\nrepeat repeat\n")
    outside = parent / "outside.txt"
    outside.write_text("outside\n")
    (root / "escape.txt").symlink_to(outside)
    (root / "dangling.txt").symlink_to(parent / "missing.txt")

    calls = [
        tool("list", "glob", pat="*.txt"),
        tool("matches", "grep", pat="needle"),
        tool("page", "read", path="notes.txt", offset=1, limit=1),
        tool("write", "write", path="new.txt", content="created\n"),
        tool("edit", "edit", path="notes.txt", old="old", new="updated"),
        tool("ambiguous", "edit", path="notes.txt", old="repeat", new="once"),
        tool("replace_all", "edit", path="notes.txt", old="repeat", new="done", all=True),
        tool("escaped", "read", path="escape.txt"),
        tool("traversal", "read", path="../outside.txt"),
        tool("dangling", "write", path="dangling.txt", content="unexpected"),
        tool("invalid", "read", path="notes.txt", limit=1.5),
        tool("unknown", "unavailable"),
        tool(
            "command",
            "bash",
            cmd="test -z \"${OPENAI_API_KEY+x}\" && test -f new.txt || exit 1; "
            "printf stdout; printf stderr >&2; exit 7",
        ),
        tool("large", "bash", cmd="head -c 18000 /dev/zero | tr '\\000' x"),
        tool(
            "timeout",
            "bash",
            cmd="(sleep 34; touch timeout-leaked) & wait",
        ),
    ]
    requests = []
    responses = [
        assistant(calls=calls),
        assistant("Finished editing and checking."),
        assistant("I remember."),
        assistant("Fresh session."),
        (200, b"not JSON"),
        (429, b'{"error":{"message":"Slow down"}}'),
        assistant("Recovered."),
    ]
    responses.extend(
        assistant(calls=[tool(f"cap-{index}", "read", path="new.txt")])
        for index in range(20)
    )

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers["Content-Length"])
            requests.append(
                (self.path, self.headers.get("Authorization"), json.loads(self.rfile.read(length)))
            )
            response = responses[len(requests) - 1]
            code, body = response if isinstance(response, tuple) else (200, json.dumps(response).encode())
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            completed = subprocess.run(
                [binary],
                cwd=root,
                env={
                    **os.environ,
                    "OPENAI_MODEL": "mock-model",
                    "OPENAI_BASE_URL": f"http://127.0.0.1:{server.server_port}/v1/",
                    "OPENAI_API_KEY": "mock-key",
                },
                input="find, edit, and test\nwhat changed?\n/c\nfresh\nmalformed\nrate-limited\nrecover\ncap\n",
                text=True,
                capture_output=True,
                check=True,
                timeout=50,
            )
        finally:
            server.shutdown()
            thread.join()

    assert len(requests) == len(responses), (len(requests), completed)
    for url, auth, body in requests:
        assert url == "/v1/chat/completions", url
        assert auth == "Bearer mock-key"
        assert body["model"] == "mock-model" and body["stream"] is False
        assert [entry["function"]["name"] for entry in body["tools"]] == [
            "read", "write", "edit", "glob", "grep", "bash"
        ]

    history = requests[1][2]["messages"]
    assert history[2]["tool_calls"] == calls
    assert [entry["tool_call_id"] for entry in history[3:]] == [call["id"] for call in calls]
    results = {entry["tool_call_id"]: entry["content"] for entry in history[3:]}
    assert "notes.txt" in results["list"] and "ignored.txt" not in results["list"], results
    assert "notes.txt:2:old needle" in results["matches"], results["matches"]
    assert results["page"] == "2| old needle", results["page"]
    assert results["write"] == results["edit"] == results["replace_all"] == "ok"
    for key in ("ambiguous", "escaped", "traversal", "dangling", "invalid", "unknown"):
        assert results[key].startswith("Error:"), (key, results[key])
    assert results["command"] == "Exit status 7\nstdoutstderr", results["command"]
    assert results["large"] == "Exit status 0\n" + "x" * 16384 + "\n[output truncated]"
    assert "timed out" in results["timeout"], results["timeout"]
    assert (root / "notes.txt").read_text() == "first\nupdated needle\ndone done\n"
    assert outside.read_text() == "outside\n"
    assert not (parent / "missing.txt").exists()
    assert not (root / "timeout-leaked").exists()

    follow_up = requests[2][2]["messages"]
    assert follow_up[:-2] == history
    assert follow_up[-2]["content"] == "Finished editing and checking."
    assert len(requests[3][2]["messages"]) == 2
    assert len(requests[6][2]["messages"]) == 4
    assert "Conversation cleared." in completed.stdout
    assert "Recovered." in completed.stdout
    assert "Invalid JSON" in completed.stderr
    assert "HTTP 429: Slow down" in completed.stderr
    assert "Model request limit reached (20)" in completed.stderr


if __name__ == "__main__":
    default = Path(__file__).resolve().parents[1] / "_build/native/debug/build/cmd/main/main.exe"
    executable = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else default
    with tempfile.TemporaryDirectory() as directory:
        smoke(executable, Path(directory))
    print("Nano Moon Agent smoke test passed.")
