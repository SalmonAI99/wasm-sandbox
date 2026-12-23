// Classic worker: provide the compiler's CommonJS export object.
globalThis.module = { exports: {} }
importScripts('./compiler.js')
let compiler = module.exports

function resetCompiler() {
  // moonc-web retains diagnostics across calls after a failed build.
  globalThis.module = { exports: {} }
  importScripts('./compiler.js')
  compiler = module.exports
}
const cache = new Map()
let interfaces, libraries, policy

// Packages are explicitly registered by the host. Keep interfaces and
// implementations paired, using the same compiler revision for both.
function buildPackage(source, pkg, imports, isMain) {
  const built = compiler.buildPackage({
    mbtFiles: [['main.mbt', source]], miFiles: imports.map(lib => [lib.alias,lib.mi]),
    indirectImportMiFiles: [],
    stdMiFiles: interfaces, target: 'wasm', pkg, pkgSources: [], isMain,
    errorFormat: 'human', enableValueTracing: false, noOpt: false
  })
  if (!built.core) throw Error(built.diagnostics.join('\n'))
  return built
}

function compile(source, pkg, imports = []) {
  const built = buildPackage(source,pkg,imports,true)
  const { result } = compiler.linkCore({
    coreFiles: [...libraries, ...imports.map(lib => lib.core), built.core], main: pkg, pkgSources: [],
    target: 'wasm', exportedFunctions: [], outputFormat: 'wasm',
    testMode: false, debug: false, noOpt: false, sourceMap: false,
    sources: {}, stopOnMain: false
  })
  return new WebAssembly.Module(result)
}

async function init() {
  async function load(path) {
    const res = await fetch('./' + path)
    if (!res.ok) throw Error(path + ': ' + res.status)
    return res
  }
  const names = ['builtin', 'prelude']
  const bytes = async path => new Uint8Array(await (await load(path)).arrayBuffer())
  interfaces = await Promise.all(names.map(async n => [n + '.mi', await bytes(n + '.mi')]))
  libraries = await Promise.all(names.map(n => bytes(n + '.core')))
  policy = compile(await (await load('policy.mbt')).text(), 'policy')
}

// Only the statement subset of MBTX. No package resolution or subprocesses.
const bindings = `extern "wasm" fn size() -> Int = "data" "size"
extern "wasm" fn read(i : Int) -> Int = "data" "read"
extern "wasm" fn write(x : Int) -> Unit = "data" "write"
`

function runModule(mod, namespace, api) {
  for (const imp of WebAssembly.Module.imports(mod)) {
    if (imp.kind !== 'function' || imp.module !== namespace || !Object.hasOwn(api, imp.name))
      throw Error('Denied import: ' + imp.module + '.' + imp.name)
  }
  new WebAssembly.Instance(mod, { [namespace]: api }).exports._start()
}

function rollout(values, reuse) {
  const trace = []
  let buffer = ''
  runModule(policy, 'agent', {
    emit(c) {
      if (buffer.length >= 4096) throw Error('Script too long')
      buffer += String.fromCharCode(c)
    },
    execute() {
      if (trace.length >= 2) throw Error('Step limit')
      const source = buffer
      buffer = ''
      const start = performance.now()
      let mod = reuse && cache.get(source)
      const hit = Boolean(mod)
      if (!mod) {
        mod = compile(bindings + 'fn main {\n' + source + '\n}', 'script')
        if (reuse) cache.set(source, mod)
      }
      const ready = performance.now()
      let output
      runModule(mod, 'data', {
        size: () => values.length,
        read(i) {
          if (!Number.isInteger(i) || i < 0 || i >= values.length) throw Error('Bad index')
          return values[i]
        },
        write(x) {
          if (output !== undefined) throw Error('Multiple writes')
          output = x
        }
      })
      if (!Number.isInteger(output)) throw Error('Missing integer output')
      trace.push({ source, hit, output, compileMs: ready - start, runMs: performance.now() - ready })
      return output
    }
  })
  return trace
}

if (!self.onmessage) self.onmessage = async ({ data }) => {
  try {
    if (!policy) await init()
    postMessage({ trace: rollout(data.values, data.reuse) })
  } catch (e) {
    postMessage({ error: String(e) + '\n' + (e.stack || '') })
  }
}
