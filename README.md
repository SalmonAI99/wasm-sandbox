# Nano Moon Agent

A small, interactive coding agent for Linux, written in MoonBit. It uses an OpenAI-compatible Chat Completions endpoint and keeps conversation history for the lifetime of the session.

## WASM benchmark prototype

The standalone `benchmark/` module runs a MoonBit agent as a WASI command.
On Linux with MoonBit, Python 3.10+ and the Wasmtime CLI on PATH, run

```sh
cd benchmark
moon build --target wasm --release
python3 run.py
```

The default scripted model exercises a direct lookup and a chain of three
virtual files. Each trial starts a fresh worker. The runner prints one JSON
record per task and a pass count, exiting with status 1 if any task fails.
The scripted score checks the protocol. For model evaluation, set
`OPENAI_MODEL`, `OPENAI_API_KEY` and optionally `OPENAI_BASE_URL` as below,
then run `python3 run.py --live`. The Python host calls Chat Completions.
Wall time includes startup and model latency. Token counts use reported usage.

To compare another WASI Preview 1 agent, run `python3 run.py path/to/agent.wasm`.
Use newline-delimited JSON on stdin/stdout, flushing each message. The host
sends a task with `goal` and `start`. The guest owns the loop and sends

- `{"op":"model","task":task,"history":[]}` to receive a `read` or `answer` action.
- `{"op":"read","path":"index.json"}` to receive a virtual file or error.
  Append a `{"path":path,"observation":reply}` entry to the guest history.
- `{"op":"finish","answer":"..."}` to submit the answer and exit.

The host allows five model calls, four reads and 64 KiB per message, with
a 10-second trial deadline (90 seconds live). Wasmtime gets 100 million
fuel units, one linear memory capped at 64 MiB, and no directory or
environment grants. These limits cover guest execution. The prototype
does not cap total worker RSS or isolate compilation at the OS level.

For a trusted local smoke test with Node 24, `python3 run.py --node-check`
runs the same artifact through Node WASI without Wasmtime's resource limits.

## Run it

Use a MoonBit toolchain with `moonbitlang/core/async` (verified with `moon 0.1.20261126`). Put `bash`, GNU `timeout`, and `rg` on `PATH`. On Ubuntu, the `ripgrep` package supplies `rg`.

```sh
moon build --target native
export OPENAI_MODEL='your-tool-calling-model'
export OPENAI_API_KEY='your-provider-key'
```

Set `OPENAI_BASE_URL` if your provider uses a different API base. It defaults to `https://api.openai.com/v1`. The agent appends `/chat/completions`. For a local endpoint that accepts unauthenticated requests, set its API base and leave `OPENAI_API_KEY` unset.

Run the built executable from the project you want to work on. `moon build` prints the path to the executable.

```sh
cd /path/to/project
/path/to/nano-moon-agent/_build/native/debug/build/cmd/main/main.exe
```

Type a request, such as "Find the command-line parser, fix its help text, and run the tests." Use `/c` to clear the conversation or `/q`, `exit`, or EOF to quit.

## Tools

| Tool | Behavior |
| --- | --- |
| `read` | Reads numbered UTF-8 lines, with a zero-based offset and a default limit of 200 lines. |
| `write` | Creates or overwrites a file in an existing directory. |
| `edit` | Replaces exact text. The old text must occur once unless `all` is true. |
| `glob` | Lists up to 100 files matching a ripgrep glob. |
| `grep` | Returns up to 50 file-and-line matches for a regular expression. |
| `bash` | Runs a shell command automatically, with a 30-second deadline and up to 16 KiB of combined output. |

The file and search tools resolve paths relative to the launch directory and reject paths that resolve outside it. Search uses ripgrep's ignore rules. Bash commands run with your account's permissions, so launch the harness in projects you trust. A prompt can make up to 20 model requests, including requests that follow tool calls.

## Verify

```sh
moon check --target native
moon test --target native
moon build --target native
python3 tests/smoke.py
```

The smoke test uses Python's standard library to run a mock Chat Completions endpoint on loopback. It needs permission to bind a local TCP socket and takes about 30 seconds to verify the shell timeout.
# wasm-sandbox
