"""Run one fresh WASI command per task. Python 3.10+, Linux."""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import time
import urllib.request

ROOT = Path(__file__).resolve().parent
AGENT = ROOT / "_build/wasm/release/build/agent/agent.wasm"
CASES = [
    ("direct", "release.json", {"release.json": {"code": "luna-42"}}, "luna-42"),
    ("linked", "index.json", {
        "index.json": {"next": "stable.json"},
        "stable.json": {"next": "build.json"},
        "build.json": {"code": "月-17"},
        "old.json": {"code": "obsolete"},
    }, "月-17"),
]
RULES = (
    'Find the release code. Read the start file, then follow each "next" path '
    'until you see "code". Use the supplied history. Return just one JSON object: '
    '{"read":"path"} to read a file or {"answer":"code value"} to finish.'
)


def model_action(request, live, metrics):
    history = request["history"]
    if not live:
        if not history:
            return {"read": request["task"]["start"]}
        last = history[-1]["observation"]
        if "next" in last:
            return {"read": last["next"]}
        return {"answer": last["code"]}

    base = os.getenv("OPENAI_BASE_URL", "https://api.openai.com/v1").rstrip("/")
    headers = {"Content-Type": "application/json"}
    if key := os.getenv("OPENAI_API_KEY"):
        headers["Authorization"] = f"Bearer {key}"
    body = {
        "model": os.environ["OPENAI_MODEL"],
        "messages": [
            {"role": "system", "content": RULES},
            {"role": "user", "content": json.dumps(request)},
        ],
        "max_completion_tokens": 1024,
    }
    call = urllib.request.Request(
        base + "/chat/completions", json.dumps(body).encode(), headers
    )
    with urllib.request.urlopen(call, timeout=30) as response:
        result = json.load(response)
    metrics["tokens"] += result.get("usage", {}).get("total_tokens", 0)
    action = json.loads(result["choices"][0]["message"]["content"])
    if not isinstance(action, dict):
        raise ValueError("model did not return a JSON object")
    return action


def exchange(process, message):
    line = json.dumps(message).encode() + b"\n"
    if len(line) > 65536:
        raise ValueError("host response too large")
    process.stdin.write(line)
    process.stdin.flush()
    reply = process.stdout.readline(65537)
    if not reply.endswith(b"\n") or len(reply) > 65536:
        raise ValueError("missing or oversized guest message")
    return json.loads(reply)


def run_case(command, case, live):
    name, start, files, expected = case
    metrics = dict(task=name, passed=False, model_calls=0, reads=0, model_ms=0, tokens=0)
    started = time.monotonic()
    # Pass only the executable search path to the runtime. No WASI env or mounts.
    with subprocess.Popen(
        command,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        env={"PATH": os.environ["PATH"]},
    ) as process:
        try:
            signal.alarm(90 if live else 10)
            response = {"goal": "Find the release code", "start": start}
            while True:
                request = exchange(process, response)
                match request:
                    case {"op": "model"}:
                        if metrics["model_calls"] >= 5:
                            raise ValueError("model call budget exceeded")
                        metrics["model_calls"] += 1
                        before = time.monotonic()
                        response = model_action(request, live, metrics)
                        metrics["model_ms"] += round((time.monotonic() - before) * 1000)
                    case {"op": "read", "path": str(path)}:
                        if metrics["reads"] >= 4:
                            raise ValueError("read budget exceeded")
                        metrics["reads"] += 1
                        response = files.get(path, {"error": "unknown file"})
                    case {"op": "finish", "answer": str(answer)}:
                        process.stdin.close()
                        if process.stdout.read(1) or process.wait() != 0:
                            raise ValueError("guest failed to exit cleanly")
                        metrics.update(answer=answer, passed=answer == expected)
                        break
                    case _:
                        raise ValueError("unsupported guest request")
        except (OSError, ValueError, KeyError, TypeError, IndexError, RecursionError) as exc:
            metrics["error"] = str(exc)
        finally:
            signal.alarm(0)
            if process.poll() is None:
                process.kill()
    metrics["wall_ms"] = round((time.monotonic() - started) * 1000)
    return metrics


def deadline(signum, frame):
    raise TimeoutError("trial deadline exceeded")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("agent", nargs="?", type=Path, default=AGENT)
    parser.add_argument("--live", action="store_true", help="use Chat Completions")
    parser.add_argument("--node-check", action="store_true", help="trusted guest smoke test only")
    args = parser.parse_args()
    if not args.agent.is_file():
        parser.error("build the guest first with moon build --target wasm --release in benchmark/")
    if args.live and not os.getenv("OPENAI_MODEL"):
        parser.error("set OPENAI_MODEL for live mode")
    if args.node_check:
        command = ["node", "--no-warnings", ROOT / "check-wasi.mjs"]
    else:
        command = [
            "wasmtime", "run",
            "-W", "fuel=100000000",
            "-W", "max-memory-size=67108864",
            "-W", "max-memories=1",
        ]
    command.append(args.agent.resolve())
    signal.signal(signal.SIGALRM, deadline)
    passed = 0
    for case in CASES:
        try:
            result = run_case(command, case, args.live)
        except FileNotFoundError:
            parser.error(f"{command[0]} missing from PATH")
        result.update(
            runtime=command[0],
            model=os.environ["OPENAI_MODEL"] if args.live else "scripted",
        )
        print(json.dumps(result, ensure_ascii=False), flush=True)
        passed += result["passed"]
    print(json.dumps({"passed": passed, "total": len(CASES)}))
    return int(passed != len(CASES))


if __name__ == "__main__":
    raise SystemExit(main())
