extern "wasm" fn send_char(c : Int) -> Unit = "io" "send"
extern "wasm" fn receive_char() -> Int = "io" "receive"

fn send_text(text : String) -> Unit {
  for c in text {
    send_char(c.to_int())
  }
}

fn receive_text() -> String {
  let buffer = []
  while true {
    let n = receive_char()
    if n < 0 { break }
    if n.to_char() is Some(c) { buffer.push(c) }
  }
  String::from_array(buffer)
}
