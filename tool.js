// Classic compiler worker, discarded after each call. The module only gets
// string input/output. In particular, it cannot request inference or file IO.
importScripts('./compiler-host.js')
// Controllers run in the agent worker. These imports are bound to the same
// budgeted callbacks used by the built-in controller, never to browser APIs.
const sdk = `
extern "wasm" fn host_ask() -> Unit = "io" "ask"
extern "wasm" fn host_action() -> Unit = "io" "library_action"
extern "wasm" fn host_finish() -> Unit = "io" "finish"
fn ask(prompt : String) -> String {
  send_text(prompt)
  host_ask()
  receive_text()
}
fn action(name : String, input : String) -> String {
  send_text(name + "\\n" + input)
  host_action()
  receive_text()
}
fn main {
  send_text(run(receive_text()))
  host_finish()
}
`
self.onmessage = async ({data:{source,query,controller}}) => {
  try {
    await init()
    const bridge = await (await fetch('./bridge.mbt')).text()
    const mod = compile(bridge+'\n'+source+'\n'+(controller ? sdk :
      'fn main { send_text(run(receive_text())) }'),'tool')
    if (controller) {
      for (const imp of WebAssembly.Module.imports(mod)) {
        if (imp.kind!=='function' || imp.module!=='io' ||
            !['send','receive','ask','library_action','finish'].includes(imp.name))
          throw Error('Denied controller import: '+imp.module+'.'+imp.name)
      }
      return postMessage({output:mod})
    }
    const input = query[Symbol.iterator]()
    let output = ''
    runModule(mod,'io',{
      receive:()=>input.next().value?.codePointAt(0) ?? -1,
      send(c) {
        if (output.length >= 16384) throw Error('Tool output exceeds 16K')
        output += String.fromCodePoint(c)
      }
    })
    postMessage({output})
  } catch (error) { postMessage({error:error.message}) }
}
