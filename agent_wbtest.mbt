///|
async test "the agent appends tool results in order and keeps prior turns" {
  let root = @fs.tmpdir(prefix="nano-moon-turn")
  defer @fs.remove(root, recursive=true)
  let messages : Array[Json] = [
    { "role": "system", "content": "system prompt" },
    { "role": "user", "content": "create and read a file" },
  ]
  let mut requests = 0
  run_turn(root, messages, history => {
    requests += 1
    match requests {
      1 => {
        assert_eq(history.length(), 2)
        @json.parse(
          (
            #|{"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[
            #|{"id":"create","type":"function","function":{"name":"write","arguments":"{\"path\":\"note.txt\",\"content\":\"hello\\nworld\\n\"}"}},
            #|{"id":"page","type":"function","function":{"name":"read","arguments":"{\"path\":\"note.txt\",\"offset\":1,\"limit\":1}"}},
            #|{"id":"bad","type":"function","function":{"name":"read","arguments":"{"}}
            #|]}}]}
          ),
        )
      }
      2 => {
        assert_true(history[2] is { "role": "assistant", .. })
        assert_true(
          history[3]
          is { "role": "tool", "tool_call_id": "create", "content": "ok", .. },
        )
        assert_true(
          history[4]
          is {
            "role": "tool",
            "tool_call_id": "page",
            "content": "2| world",
            ..
          },
        )
        assert_true(
          history[5]
          is {
            "role": "tool",
            "tool_call_id": "bad",
            "content": String(error),
            ..
          } &&
          error.has_prefix("Error:"),
        )
        {
          "choices": [{ "message": { "role": "assistant", "content": "Done" } }],
        }
      }
      _ => fail("Expected two model requests.")
    }
  })
  assert_true(messages[6] is { "role": "assistant", "content": "Done", .. })
  messages.push({ "role": "user", "content": "what did you create?" })
  run_turn(root, messages, history => {
    assert_eq(history.length(), 8)
    {
      "choices": [{ "message": { "role": "assistant", "content": "note.txt" } }],
    }
  })
}

///|
async test "limit a turn to twenty model requests" {
  let messages : Array[Json] = []
  let mut requests = 0
  run_turn(".", messages, _ => {
    requests += 1
    @json.parse(
      (
        #|{"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[
        #|{"id":"unknown","type":"function","function":{"name":"missing","arguments":"{}"}}
        #|]}}]}
      ),
    )
  })
  assert_eq(requests, 20)
  assert_eq(messages.length(), 40)
}

///|
test "reject malformed response envelopes before running any tool" {
  let response_text =
    #|{"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[
    #|{"id":"one","type":"function","function":{"name":"write","arguments":"{}"}},
    #|{"id":"one","type":"function","function":{"name":"read","arguments":"{}"}}
    #|]}}]}
  let response = @json.parse(response_text)
  let message = try {
    ignore(parse_assistant(response))
    ""
  } catch {
    error => error_message(error)
  }
  assert_eq(message, "Invalid or duplicate assistant tool call.")
}
