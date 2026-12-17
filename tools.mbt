///|
fn tool_schemas() -> Json {
  let definitions = [
    (
      "read",
      "Read a UTF-8 file with line numbers. Offset is zero-based. Default limit is 200 lines.",
      [
        ("path", "string", true),
        ("offset", "integer", false),
        ("limit", "integer", false),
      ],
    ),
    (
      "write",
      "Create or overwrite a UTF-8 file. The parent directory must exist.",
      [("path", "string", true), ("content", "string", true)],
    ),
    (
      "edit",
      "Replace exact text in a UTF-8 file. The old text must occur once unless all is true.",
      [
        ("path", "string", true),
        ("old", "string", true),
        ("new", "string", true),
        ("all", "boolean", false),
      ],
    ),
    (
      "glob",
      "List files matching a ripgrep glob under an optional project-relative directory.",
      [("pat", "string", true), ("path", "string", false)],
    ),
    (
      "grep",
      "Find file and line matches for a regular expression under an optional project-relative directory.",
      [("pat", "string", true), ("path", "string", false)],
    ),
    (
      "bash",
      "Run a Bash command in the project directory and return its exit status and combined output.",
      [("cmd", "string", true)],
    ),
  ]
  let schemas : Array[Json] = []
  for definition in definitions {
    let (name, description, parameters) = definition
    let properties : Map[String, Json] = Map([])
    let required : Array[Json] = []
    for parameter in parameters {
      let (key, kind, is_required) = parameter
      properties[key] = { "type": Json::string(kind) }
      if is_required {
        required.push(Json::string(key))
      }
    }
    schemas.push({
      "type": "function",
      "function": {
        "name": Json::string(name),
        "description": Json::string(description),
        "parameters": {
          "type": "object",
          "properties": Json::object(properties),
          "required": Json::array(required),
          "additionalProperties": false,
        },
      },
    })
  }
  Json::array(schemas)
}

///|
fn argument_string(args : Map[String, Json], key : String) -> String raise {
  guard args.get(key) is Some(String(value)) else {
    raise AgentError("Expected a string for \{key}.")
  }
  value
}

///|
fn argument_count(
  args : Map[String, Json],
  key : String,
  fallback : Int32,
) -> Int32 raise {
  match args.get(key) {
    None => fallback
    Some(Number(value, ..)) if value >= 0.0 &&
      value <= 2147483647.0 &&
      value == value.to_int().to_double() => value.to_int()
    _ => raise AgentError("Expected a nonnegative integer for \{key}.")
  }
}

///|
fn project_path(root : String, path : String) -> String raise {
  guard !path.is_empty() && !path.has_prefix("/") && !path.contains("\u0000") else {
    raise AgentError("Expected a relative project path.")
  }
  root + "/" + path
}

///|
async fn resolve_path(root : String, path : String) -> String {
  let resolved = @fs.realpath(project_path(root, path))
  guard resolved == root ||
    resolved.has_prefix(root.trim_end(chars="/").to_owned() + "/") else {
    raise AgentError("Path is outside the project: \{path}")
  }
  resolved
}

///|
async fn regular_file(root : String, path : String) -> String {
  let resolved = resolve_path(root, path)
  guard @fs.kind(resolved) is Regular else {
    raise AgentError("Expected a regular file: \{path}")
  }
  resolved
}

///|
async fn read_numbered(path : String, offset : Int32, limit : Int32) -> String {
  let file = @fs.open(path, mode=ReadOnly)
  defer file.close()
  let lines : Array[String] = []
  let mut number = 0L
  while lines.length() < limit && file.read_until(b"\n") is Some(bytes) {
    number += 1
    if number > offset.to_int64() {
      let line = @utf8.decode(bytes)
      lines.push("\{number}| \{line}")
    }
  }
  if lines.is_empty() {
    "(no lines)"
  } else {
    lines.join("\n")
  }
}

///|
async fn write_project_file(
  root : String,
  path : String,
  content : String,
) -> Unit {
  if @fs.exists(project_path(root, path)) {
    let existing = regular_file(root, path)
    @fs.write_text(existing, content, create_mode=TruncateExisting)
  } else {
    let parent = path.rev_before("/").unwrap_or(".").to_owned()
    let name = path.rev_after("/").unwrap_or(path[:]).to_owned()
    guard name != "" && name != "." && name != ".." else {
      raise AgentError("Expected a file name.")
    }
    let directory = resolve_path(root, parent)
    // CreateNew also rejects dangling symbolic links.
    @fs.write_text(directory + "/" + name, content, create_mode=CreateNew)
  }
}

///|
fn replace_text(
  text : String,
  old : String,
  new : String,
  replace_all : Bool,
) -> String raise {
  guard !old.is_empty() && text.find(old) is Some(first) else {
    raise AgentError("The old text must be nonempty and occur in the file.")
  }
  if !replace_all && text[first + old.length():].contains(old) {
    raise AgentError(
      "The old text occurs more than once. Use all=true to replace all matches.",
    )
  }
  text.replace_all(old~, new~)
}

///|
async fn capture(
  root : String,
  executable : String,
  args : Array[String],
  byte_limit : Int32,
  deadline_ms : Int32,
) -> (Int32?, String, Bool) {
  let environment = @env.get_env_vars()
  environment.remove("OPENAI_API_KEY")
  let captured : Array[Byte] = []
  let mut truncated = false
  let mut status = None
  let finished = @async.with_timeout_opt(deadline_ms, () => {
    @async.with_task_group(group => {
      let (reader, writer) = @process.read_from_process()
      defer reader.close()
      let child = {
        defer writer.close()
        @process.spawn(
          group,
          executable,
          args,
          cwd=root,
          stdin=Empty,
          stdout=Shared(writer),
          stderr=Shared(writer),
          inherit_env=false,
          extra_env=environment,
          accepted_exit_code=_ => true,
        )
      }
      while reader.read() is Some(chunk) {
        let keep = if chunk.length() < byte_limit - captured.length() {
          chunk.length()
        } else {
          byte_limit - captured.length()
        }
        for i in 0..<keep {
          captured.push(chunk[i])
        }
        if keep < chunk.length() {
          truncated = true
        }
      }
      status = Some(child.wait())
    })
  })
  let output = @utf8.decode_lossy(Bytes::from_array(captured))
  (if finished is None { None } else { status }, output, truncated)
}

///|
async fn search(
  root : String,
  path : String,
  pattern : String,
  glob : Bool,
) -> String {
  let resolved = resolve_path(root, path)
  guard @fs.kind(resolved) is Directory else {
    raise AgentError("Expected a search directory: \{path}")
  }
  let relative = if root == resolved {
    "."
  } else {
    "./" + resolved[root.trim_end(chars="/").length() + 1:].to_owned()
  }
  let args = if glob {
    [
      "--no-config", "--color", "never", "--files", "--glob", pattern, "--", relative,
    ]
  } else {
    [
      "--no-config", "--color", "never", "--line-number", "--with-filename", "--no-heading",
      "--", pattern, relative,
    ]
  }
  let (status, output, truncated) = capture(root, "rg", args, 65536, 30000)
  match status {
    Some(0) => {
      let cap = if glob { 100 } else { 50 }
      let lines = output.trim_end(chars="\n").split("\n").collect()
      let readable = if truncated { lines.length() - 1 } else { lines.length() }
      let shown = if readable < cap { readable } else { cap }
      let selected : Array[String] = []
      for i in 0..<shown {
        selected.push(lines[i].to_owned())
      }
      let text = selected.join("\n")
      if truncated || readable > cap {
        text + "\n[results truncated]"
      } else {
        text
      }
    }
    Some(1) => "(no matches)"
    Some(code) => raise AgentError("rg exited with \{code}: \{output}")
    None => raise AgentError("rg timed out.")
  }
}

///|
async fn run_tool(
  root : String,
  name : String,
  args : Map[String, Json],
) -> String {
  match name {
    "read" => {
      let path = regular_file(root, argument_string(args, "path"))
      read_numbered(
        path,
        argument_count(args, "offset", 0),
        argument_count(args, "limit", 200),
      )
    }
    "write" => {
      write_project_file(
        root,
        argument_string(args, "path"),
        argument_string(args, "content"),
      )
      "ok"
    }
    "edit" => {
      let path = regular_file(root, argument_string(args, "path"))
      let all = match args.get("all") {
        None => false
        Some(True) => true
        Some(False) => false
        _ => raise AgentError("Expected a boolean for all.")
      }
      let old = argument_string(args, "old")
      let new = argument_string(args, "new")
      let updated = replace_text(@fs.read_text(path), old, new, all)
      @fs.write_text(path, updated, create_mode=TruncateExisting)
      "ok"
    }
    "glob" | "grep" => {
      let path = if args.contains("path") {
        argument_string(args, "path")
      } else {
        "."
      }
      search(root, path, argument_string(args, "pat"), name == "glob")
    }
    "bash" => {
      let command = argument_string(args, "cmd")
      say("  $ " + command.escape(quote=false) + "\n")
      let args = ["--kill-after=1s", "30s", "bash", "-c", command]
      let (status, output, truncated) = capture(
        root, "timeout", args, 16384, 33000,
      )
      let summary = match status {
        Some(124) | Some(137) | Some(-9) =>
          "Command timed out or was killed (exit status \{status.unwrap()})."
        Some(code) => "Exit status \{code}"
        None => "Command output timed out."
      }
      summary +
      "\n" +
      output +
      (if truncated { "\n[output truncated]" } else { "" })
    }
    _ => raise AgentError("Unknown tool: \{name}")
  }
}

///|
async fn call_tool(root : String, call : ToolCall) -> String {
  say("  " + call.name.escape(quote=false) + "\n")
  let result = try {
    guard @json.parse(call.arguments) is Object(args) else {
      raise AgentError("Tool arguments must be a JSON object.")
    }
    run_tool(root, call.name, args)
  } catch {
    error => {
      if @async.is_being_cancelled() {
        raise error
      }
      "Error: " + error_message(error)
    }
  }
  let preview = result.before("\n").unwrap_or(result[:]).to_owned()
  let preview = if preview.length() <= 120 {
    preview
  } else {
    String::from_iter(preview.iter().take(120)) + "..."
  }
  say("  > " + preview.escape(quote=false) + "\n")
  result
}
