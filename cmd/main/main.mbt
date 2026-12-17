///|
async fn post_completion(
  endpoint : String,
  api_key : String?,
  body : Json,
) -> Json {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  if api_key is Some(key) {
    headers["authorization"] = "Bearer \{key}"
  }
  let (response, payload) = @async.with_timeout(120000, () => {
    @http.post_json(endpoint, body, headers~)
  })
  guard response.code >= 200 && response.code < 300 else {
    let detail = try {
      match payload.json() {
        { "error": { "message": String(message), .. }, .. } => message
        _ => response.reason
      }
    } catch {
      _ => response.reason
    }
    let detail = match api_key {
      Some(key) => detail.replace_all(old=key, new="[redacted]")
      None => detail
    }
    fail("HTTP \{response.code}: \{detail}")
  }
  payload.json() catch {
    _ => fail("Invalid JSON from the Chat Completions endpoint.")
  }
}

///|
async fn main {
  @agent.run(post_completion)
}
