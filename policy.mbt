// Deterministic two-turn agent. Only this module can request execution.
extern "wasm" fn emit(c : Int) -> Unit = "agent" "emit"
extern "wasm" fn execute() -> Int = "agent" "execute"

fn run(source : String) -> Int {
  for i in 0..<source.length() {
    emit(source.code_unit_at(i).to_int())
  }
  execute()
}

fn main {
  let balance = run((
    #|let mut total = 0
    #|for i in 0..<size() {
    #|  total = total + read(i)
    #|}
    #|write(total)
  ))
  if balance < 0 {
    ignore(run((
      #|let mut losses = 0
      #|for i in 0..<size() {
      #|  if read(i) < 0 { losses = losses + 1 }
      #|}
      #|write(losses)
    )))
  } else {
    ignore(run((
      #|let mut gains = 0
      #|for i in 0..<size() {
      #|  if read(i) > 0 { gains = gains + 1 }
      #|}
      #|write(gains)
    )))
  }
}
