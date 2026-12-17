// On MoonBit's linear-memory wasm target, a FixedArray points at its
// element storage. WASI fd_read fills the byte buffer and writes an i32 size.
// The host sends exactly one JSON line per turn and waits for a reply.

///|
#borrow(buf)
extern "wasm" fn pointer(buf : FixedArray[Int32]) -> Int32 =
  #|(func (param i32) (result i32) local.get 0)

///|
extern "wasm" fn fd_read(
  fd : Int32,
  vec : Int32,
  count : Int32,
  size : Int32,
) -> Int32 = "wasi_snapshot_preview1" "fd_read"

///|
#borrow(buf)
extern "wasm" fn address(buf : FixedArray[Byte]) -> Int32 =
  #|(func (param i32) (result i32) local.get 0)

///|
fn receive() -> Json {
  let buf : FixedArray[Byte] = FixedArray::make(4096, 0)
  let vec : FixedArray[Int32] = [address(buf), buf.length()]
  let size : FixedArray[Int32] = [0]
  let bytes = []
  while bytes.length() < 65536 {
    let status = fd_read(0, pointer(vec), 1, pointer(size))
    guard status == 0 && size[0] > 0 else {
      abort("read failed")
    }
    for i in 0..<size[0] {
      if buf[i] == 10 {
        return @json.parse(@utf8.decode_lossy(Bytes::from_array(bytes))) catch {
          _ => abort("bad JSON")
        }
      }
      bytes.push(buf[i])
    }
  }
  abort("response too large")
}

///|
fn send(message : Json) -> Unit {
  println(message.stringify())
}

///|
fn main {
  let task = receive()
  let history : Array[Json] = []
  for _ in 0..<5 {
    send({ "op": "model", "task": task, "history": history })
    match receive() {
      { "read": String(path), .. } => {
        send({ "op": "read", "path": path })
        let observation = receive()
        history.push({ "path": path, "observation": observation })
      }
      { "answer": String(value), .. } => {
        send({ "op": "finish", "answer": value })
        return
      }
      _ => abort("invalid model action")
    }
  }
  abort("step limit exceeded")
}
