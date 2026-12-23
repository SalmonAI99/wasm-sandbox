// Typesetting is local. No directory, environment, network,
// font lookup, or storage imports are granted to the renderer.
let engine
async function loadEngine() {
  const response = await fetch('./typst.wasm.gz')
  if (!response.ok) throw Error('Typst assets missing. Build the static site first.')
  // Some static hosts send Content-Encoding: gzip and decompress for us.
  let bytes = await response.arrayBuffer()
  if (new Uint8Array(bytes)[0] === 0x1f) {
    const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('gzip'))
    bytes = await new Response(stream).arrayBuffer()
  }
  return WebAssembly.compile(bytes)
}

async function render(markup,format='both') {
  const target=['both','svg','pdf','html'].indexOf(format)
  if (target<0) throw Error('Unknown Typst format')
  engine ??= await loadEngine()
  const input = markup[Symbol.iterator]()
  const warnings = [], errors = [], pages = []
  const decoder = new TextDecoder()
  let pdf, html, offset = 0, total = 0, bytes = new Uint8Array(65536)
  const instance = new WebAssembly.Instance(engine, {
    wasi_snapshot_preview1:{fd_write:()=>8},
    studio:{
      target:()=>target,
      read:()=>input.next().value?.codePointAt(0) ?? -1,
      push(byte) {
        if (++total > 33554432) throw Error('Document output exceeds 32 MiB')
        if (offset === bytes.length) {
          const grown = new Uint8Array(bytes.length*2)
          grown.set(bytes)
          bytes = grown
        }
        bytes[offset++] = byte
      },
      flush(kind) {
        const chunk = bytes.slice(0,offset)
        offset = 0
        if (kind === 0) errors.push(decoder.decode(chunk))
        if (kind === 1) warnings.push(decoder.decode(chunk))
        if (kind === 2) pages.push(chunk)
        if (kind === 3) pdf = chunk
        if (kind === 4) html = decoder.decode(chunk)
      }
    }
  })
  instance.exports._start()
  if (errors.length) throw Error(errors.slice(0,10).join('\n'))
  if (format==='html' && !html) throw Error('The document has no HTML output')
  if ((format==='both' || format==='pdf') && !pdf ||
      (format==='both' || format==='svg') && !pages.length)
    throw Error('The document has no printable pages')
  return {warnings,pages,pdf,html}
}

let generator, controller, pending, loadedSDK, loadedController, bridgeSource
function compileController(source) {
  const mod = compile(bridgeSource+'\n'+source,'document_agent')
  for (const imp of WebAssembly.Module.imports(mod)) {
    if (imp.kind !== 'function' || imp.module !== 'io' || !['send','receive','ask','preview'].includes(imp.name))
      throw Error('Unsupported controller import: '+imp.module+'.'+imp.name)
  }
  return mod
}
async function setup(sdkSource,controllerSource,progress=()=>{}) {
  if (controller) {
    if (sdkSource !== undefined && sdkSource !== loadedSDK) {
      progress('compiling authoring tools')
      generator = {alias:'typst', ...buildPackage(sdkSource,'studio/typst',[],false)}
      loadedSDK = sdkSource
    }
    if (controllerSource !== undefined && controllerSource !== loadedController) {
      progress('compiling the agent controller')
      controller = compileController(controllerSource)
      loadedController = controllerSource
    }
    return
  }
  progress('loading the MoonBit compiler')
  importScripts('./worker.js')
  progress('loading compiler libraries')
  await init()
  progress('loading agent source files')
  const [bridge,agent,sdk] = await Promise.all(['bridge','shader-agent','typst-sdk'].map(async file=>{
    const response = await fetch('./'+file+'.mbt')
    if (!response.ok) throw Error('Missing '+file)
    return response.text()
  }))
  loadedSDK = sdkSource ?? sdk
  progress('compiling authoring tools')
  generator = {alias:'typst', ...buildPackage(loadedSDK,'studio/typst',[],false)}
  bridgeSource = bridge
  loadedController = controllerSource ?? agent
  progress('compiling the agent controller')
  controller = compileController(loadedController)
}

function generate(source) {
  const driver = `
extern "wasm" fn emit_char(c : Int) -> Unit = "output" "emit"
fn main {
  for c in document() { emit_char(c.to_int()) }
}
`
  let mod
  try {
    mod = compile(source+'\n'+driver,'document',[generator])
  } catch(e) {
    resetCompiler()
    throw e
  }
  let text = ''
  runModule(mod,'output',{emit(c) {
    if (text.length >= 65536) throw Error('Generated markup exceeds 64K')
    text += String.fromCodePoint(c)
  }})
  return text
}

async function preview(source,mode) {
  const start = performance.now()
  postMessage({type:'source',source})
  let stage = mode === 'mbt' ? 'MoonBit' : 'Typst'
  try {
    const markup = mode === 'mbt' ? generate(source) : source
    stage = 'Typst'
    if (!markup.trim()) throw Error('Empty document')
    const result = await render(markup)
    postMessage({type:'render', ...result, markup, ms:performance.now()-start},
      [result.pdf.buffer, ...result.pages.map(page=>page.buffer)])
    return 'OK'
  } catch(e) {
    const error = (stage + ' · ' + e.message).slice(0,3500)
    postMessage({type:'diagnostic',error})
    return error
  }
}

async function run({source,mode,goal,sdk,controller:controllerSource}) {
  if (goal || mode === 'mbt') await setup(sdk,controllerSource)
  if (!goal) {
    postMessage({type:'done',result:await preview(source,mode)})
    return
  }
  if (!WebAssembly.Suspending) throw Error('AI generation requires WebAssembly JS promise integration. Use current Chrome.')
  let input = goal[Symbol.iterator](), output = '', requests = 0, previews = 0, lastPreview
  function take() {
    const value = output
    output = ''
    return value
  }
  const agent = new WebAssembly.Instance(controller,{io:{
    send(c) {
      if (output.length >= 65536) throw Error('Document source exceeds 64K')
      output += String.fromCodePoint(c)
    },
    receive:()=>input.next().value?.codePointAt(0) ?? -1,
    ask:new WebAssembly.Suspending(async()=>{
      if (++requests > 12) throw Error('Controller exceeded 12 model requests in one pass')
      const reply = await new Promise(resolve=>{
        pending = resolve
        postMessage({type:'ask',observation:take()})
      })
      input = reply.trim().replace(/^```(?:typst|typ|mbt|moonbit)?\s*\n([\s\S]*?)\n```$/i,'$1')[Symbol.iterator]()
    }),
    preview:new WebAssembly.Suspending(async()=>{
      if (++previews > 12) throw Error('Controller exceeded 12 previews in one pass')
      lastPreview = await preview(take(),mode)
      input = lastPreview[Symbol.iterator]()
    })
  }})
  await WebAssembly.promising(agent.exports._start)()
  postMessage({type:'done',result:lastPreview === 'OK' ? take() || 'OK' : lastPreview || 'Controller finished without rendering a document'})
}
onmessage = ({data}) => {
  if (data.type === 'typeset') {
    render(data.source,data.format).then(result=>{
      const buffers=result.pages.map(page=>page.buffer)
      if (result.pdf) buffers.push(result.pdf.buffer)
      postMessage(result,buffers)
    }).catch(error=>postMessage({error:error.message}))
  } else if (data.type === 'validate-sdk' || data.type === 'validate-agent') {
    setup(data.sdk,data.controller,stage=>postMessage({type:'validation-progress',stage})).then(()=>postMessage({type:'validated'}))
      .catch(e=>postMessage({type:'fatal',error:String(e)}))
  } else if (data.type === 'reply') {
    const resolve = pending
    pending = null
    resolve(data.text)
  } else {
    run(data).catch(e=>postMessage({type:'fatal',error:String(e)}))
  }
}
