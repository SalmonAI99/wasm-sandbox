///|
priv suberror AgentError {
  AgentError(String)
}

///|
priv struct Config {
  endpoint : String
  model : String
  api_key : String?
}

///|
fn load_config() -> Config raise {
  let model = @env.get_env_var("OPENAI_MODEL").unwrap_or("").trim().to_owned()
  guard !model.is_empty() else {
    raise AgentError("Set OPENAI_MODEL to a model that supports tool calling.")
  }
  let base = @env.get_env_var("OPENAI_BASE_URL")
    .unwrap_or("https://api.openai.com/v1")
    .trim()
    .to_owned()
  guard base.has_prefix("http://") || base.has_prefix("https://") else {
    raise AgentError("OPENAI_BASE_URL must start with http:// or https://.")
  }
  {
    endpoint: base.trim_end(chars="/").to_owned() + "/chat/completions",
    model,
    api_key: @env.get_env_var("OPENAI_API_KEY").filter(key => !key.is_empty()),
  }
}

///|
priv struct ToolCall {
  id : String
  name : String
  arguments : String
}

///|
fn parse_assistant(response : Json) -> (Json, String?, Array[ToolCall]) raise {
  guard response is { "choices": [{ "message": message, .. }, ..], .. } &&
    message
    is { "role": "assistant", "content"? : content, "tool_calls"? : calls, .. } else {
    raise AgentError(
      "Invalid Chat Completions response. Expected an assistant message.",
    )
  }
  let text = match content {
    Some(String(text)) => Some(text)
    Some(Null) | None => None
    _ => raise AgentError("Invalid assistant content.")
  }
  let call_values = match calls {
    Some(Array(values)) => values
    Some(Null) | None => []
    _ => raise AgentError("Invalid assistant tool_calls.")
  }
  let tool_calls : Array[ToolCall] = []
  let seen_ids : Map[String, Bool] = Map([])
  for value in call_values {
    guard value
      is {
        "id": String(id),
        "type": "function",
        "function": { "name": String(name), "arguments": String(arguments), .. },
        ..
      } &&
      !id.is_empty() &&
      !seen_ids.contains(id) else {
      raise AgentError("Invalid or duplicate assistant tool call.")
    }
    seen_ids[id] = true
    tool_calls.push({ id, name, arguments, })
  }
  if text is None && tool_calls.is_empty() {
    raise AgentError("The endpoint returned neither text nor tool calls.")
  }
  (message, text, tool_calls)
}

///|
fn error_message(error : Error) -> String {
  match error {
    AgentError(message) => message
    _ => "\{error}"
  }
}

///|
async fn say(text : String) -> Unit {
  @stdio.stdout.write(@utf8.encode(text))
}

///|
async fn report(text : String) -> Unit {
  @stdio.stderr.write(@utf8.encode(text + "\n"))
}

///|
async fn run_turn(
  root : String,
  messages : Array[Json],
  complete : async (Array[Json]) -> Json,
) -> Unit {
  for _ in 0..<20 {
    let (message, text, calls) = parse_assistant(complete(messages))
    messages.push(message)
    if text is Some(text) && !text.is_empty() {
      say(text + "\n")
    }
    if calls.is_empty() {
      return
    }
    for call in calls {
      let result = call_tool(root, call)
      let reply : Json = {
        "role": "tool",
        "tool_call_id": Json::string(call.id),
        "content": Json::string(result),
      }
      messages.push(reply)
    }
  }
  report("Model request limit reached (20). Enter a new prompt to continue.")
}

///|
pub async fn run(
  post_completion : async (String, String?, Json) -> Json,
) -> Unit {
  let config = load_config()
  let root = @fs.realpath(".")
  let tools = tool_schemas()
  let system : Json = {
    "role": "system",
    "content": Json::string(
      "You are a concise coding assistant working in \{root}. Use relative paths for file tools. Use bash for local project commands such as builds and tests.",
    ),
  }
  let messages = [system]
  say("Nano Moon Agent | \{config.model} | \{root}\n")
  while true {
    say("> ")
    guard @stdio.stdin.read_until(b"\n") is Some(line) else { return }
    let prompt = @utf8.decode(line).trim().to_owned()
    match prompt {
      "" => continue
      "/q" | "exit" => return
      "/c" => {
        messages.clear()
        messages.push(system)
        say("Conversation cleared.\n")
      }
      _ => {
        let user : Json = { "role": "user", "content": Json::string(prompt) }
        let previous_length = messages.length()
        messages.push(user)
        run_turn(root, messages, history => {
          let body : Json = {
            "model": Json::string(config.model),
            "messages": Json::array(history),
            "tools": tools,
            "stream": false,
          }
          post_completion(config.endpoint, config.api_key, body)
        }) catch {
          error => {
            if @async.is_being_cancelled() {
              raise error
            }
            if messages.length() == previous_length + 1 {
              ignore(messages.pop())
            }
            report("Error: " + error_message(error))
          }
        }
      }
    }
  }
}
