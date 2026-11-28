'use strict'
// T4 冒烟矩阵工具：对洛雪音源脚本逐源产出「导入 / 握手 / 声明解析 / 取链探测」结论记录（本地文件，不入库）。
// 复用 iOS 真实 preload（user-api-preload.js）与 console.js，桥语义对齐 LXUserApiEngine.mm
// （同 Tests/Fixtures/userapi/harness.js：str2b64=UTF-8 Base64、b642buf=JSON 有符号字节数组、
//  str2md5=URL 解码后 UTF-8 MD5、aes/rsa 冒烟用空实现桩、zlib=node zlib 的 Uint8Array/失败 null）。
// 两层结论通道：
//   decl    —— 规范 shim 探测「脚本声明层」：lx.send('inited', info) 原始参数逐字记录（未经交集过滤）；
//   runtime —— 真实 preload 握手「运行时接受层」+ 可选联网取链探针（对某测试歌曲请求一次 musicUrl，
//              15s 硬超时；记录 code/错误形态/URL 形态分类，不记录完整签名 URL 与 key）。
// 引擎保真：删除 node 独有全局（process/Buffer/fetch/crypto/URL/TextEncoder/setInterval/…），
// 脚本可见面 = JSC 引擎面（btoa/atob 由 preload 注入）。console.group 等 iOS 缺面不加——如实记录差异。
// 记录脱敏：日志/错误信息长 token（40+ 位 base64/hex）替换为 <token>；URL 只记形态（host/长度/参数名）。
//
// 用法：
//   node smoke-matrix.cjs --one <script.js> --pass decl|runtime [--online] [--probe-force]
//        [--probe-source kw] --out <result.json> --preload <preload.js> --console <console.js>
//   node smoke-matrix.cjs --dir <scripts-dir> [--online] [--only <子串>]... --out <results.json> [--md <draft.md>]
//        --preload <preload.js> --console <console.js>

// ---- 模块级捕获（沙箱净化只删 globalThis 面；CJS require/module 作用域不受影响） ----
const nodeRequire = require
const fs = nodeRequire('fs')
const path = nodeRequire('path')
const crypto = nodeRequire('crypto')
const nodeZlib = nodeRequire('zlib')
const nodeHttp = nodeRequire('http')
const nodeHttps = nodeRequire('https')
const { URL: NodeURL } = nodeRequire('url')
const vm = nodeRequire('vm')
const nodeOs = nodeRequire('os')

// ---- 主流程引用（沙箱净化会删全局，先捕获）。
// 桥/shim 代码一律用 nodeBuffer 等模块捕获引用——脚本调用桥发生在净化之后，
// bare Buffer 在 globalThis 上已不存在（sixyin 首轮冒烟实测踩坑）。 ----
const nodeProcess = process
const nodeSetTimeout = setTimeout
const nodeClearTimeout = clearTimeout
const nodeSetImmediate = setImmediate
const nodeSpawn = nodeRequire('child_process').spawn
const nodeBuffer = Buffer

const PROBE_SONG = {
  name: '晴天', singer: '周杰伦', interval: 270,
  // 固定测试歌曲：晴天（周杰伦）。kw/tx/wy 为该曲已知平台 id；kg 用聚合源兼容形态
  // （多数实现 musicInfo.hash 缺省回退 songmid），如实记录——kg 探针失败可能含 id 形态因素。
  ids: { kw: '228808', wy: '186016', tx: '0039MnYb0qx6hV', kg: '186016', mg: '186016' },
}
const PROBE_QUALITY = '128k'
const PROBE_DEADLINE_MS = 15_000
const SITE_PRIORITY = ['kw', 'kg', 'tx', 'wy', 'mg'] // preload allSources 顺序
const INIT_GRACE_OFFLINE_MS = 3_000
const INIT_GRACE_ONLINE_MS = 10_000
const PASS_DEADLINE_MS = { decl: 20_000, runtime: 30_000 }
const PASS_DEADLINE_ONLINE_MS = { decl: 25_000, runtime: 75_000 }

// ---- 参数解析 ----
function parseArgs(argv) {
  const args = { flags: new Set(), kv: {}, list: [] }
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]
    if (a === '--online' || a === '--probe-force') args.flags.add(a)
    else if (a === '--only') args.list.push(argv[++i])
    else if (a.startsWith('--')) args.kv[a.slice(2)] = argv[++i]
  }
  return args
}

function die(message) {
  nodeProcess.stderr.write(`smoke-matrix: ${message}\n`)
  nodeProcess.exit(1)
}

// ---- 脱敏：长 token 消隐 + 凭据类查询参数消隐 + 截断（记录不落签名 URL/key） ----
const TOKEN_RE = /[A-Za-z0-9+/=]{40,}/g
const CREDENTIAL_PARAM_RE = /([?&])(k|key|token|authkey|auth|card|secret|sign|signature|vkey|cardkey)[=]([^&\s]{4,})/gi
function sanitize(text, maxLen = 200) {
  if (text == null) return null
  let out = String(text).replace(TOKEN_RE, '<token>').replace(CREDENTIAL_PARAM_RE, '$1$2=<redacted>')
  if (out.length > maxLen) out = out.slice(0, maxLen) + '…'
  return out
}
function capLogs(list, cap = 40) {
  return list.filter((l) => l != null && l !== '').slice(0, cap)
}

// ---- 头部解析（导入层） ----
function parseHeader(source, fileName) {
  const header = { name: null, version: null, author: null, description: null, homepage: null }
  const end = source.indexOf('*/')
  const block = source.slice(0, end === -1 ? Math.min(source.length, 4000) : end)
  for (const field of Object.keys(header)) {
    const m = block.match(new RegExp(`@${field}\\s+(.*)`))
    const value = m ? m[1].trim() : null
    // 头部字段过脱敏（个别脚本 @author 内嵌带 authkey/token 的 URL）+ 截断，记录不落凭据。
    header[field] = value && value !== '' ? sanitize(value, 120) : null
  }
  if (header.name == null) header.name = fileName.replace(/\.js$/i, '')
  return header
}

function fileFacts(filePath) {
  const bytes = fs.readFileSync(filePath)
  return {
    size: bytes.length,
    md5: crypto.createHash('md5').update(bytes).digest('hex'),
    source: bytes.toString('utf8'),
  }
}

// ---- 沙箱净化：脚本可见面 = JSC 引擎面（删除 node 独有全局） ----
const NODE_ONLY_GLOBALS = [
  'process', 'Buffer', 'global', 'fetch', 'crypto', 'performance', 'URL', 'URLSearchParams',
  'TextEncoder', 'TextDecoder', 'structuredClone', 'Blob', 'File', 'FileReader',
  'ReadableStream', 'WritableStream', 'TransformStream', 'AbortController', 'AbortSignal',
  'Event', 'EventTarget', 'MessageChannel', 'MessagePort', 'MessageEvent',
  'setInterval', 'clearInterval', 'setImmediate', 'clearImmediate', 'atob', 'btoa',
]
function stripNodeGlobals() {
  // node 惰性全局（fetch/undici 家族等）在"删后枚举描述符"时会触发懒加载并引用已删的
  // bare Buffer → ReferenceError。先在 Buffer 仍在时预触取（物化模块缓存），再删除。
  try { Object.getOwnPropertyDescriptors(globalThis); void globalThis.fetch; void globalThis.Blob; void globalThis.File; void globalThis.AbortController; void globalThis.structuredClone; void globalThis.crypto } catch { /* 预触取失败不阻断 */ }
  const removed = []
  for (const name of NODE_ONLY_GLOBALS) {
    try {
      if (name in globalThis) { delete globalThis[name]; removed.push(name) }
    } catch { /* 不可配置的全局保留即可（best effort） */ }
  }
  return removed
}

// ---- 确定性随机（对齐 harness.js：Math.random 播种 LCG） ----
function seedRandom() {
  let seed = 42
  globalThis.Math.random = () => {
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed / 2147483648
  }
}

// ---- HTTP 桥（对齐 MusicScriptHTTP.swift 语义） ----
// 信封：{statusCode,statusMessage,headers(小写),body(JSON 尽试|UTF-8 串|binary Buffer 形),url(最终),ok(2xx)}
// form→x-www-form-urlencoded（键排序+转义）；formData→multipart；body 字符串原样/对象 JSON。
// 默认 UA 桌面 Chrome 69（仅脚本未自带 UA 时兜底）；Accept 常置 application/json；timeout 缺省 13s 钳 1..60s；
// follow_max：0=不跟随（30x 原样返回）/N=最多 N 次/缺省=默认 5 次。
const DEFAULT_UA = 'Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36'
const MAX_BODY_BYTES = 32 * 1024 * 1024

function buildRequest(urlString, options) {
  let target
  try { target = new NodeURL(urlString) } catch { throw new Error('invalid url') }
  if (target.protocol !== 'http:' && target.protocol !== 'https:') throw new Error('invalid url scheme')
  const headers = { accept: 'application/json' }
  const scriptHeaders = (options && typeof options.headers === 'object' && options.headers) || {}
  for (const [k, v] of Object.entries(scriptHeaders)) {
    if (v == null) continue
    headers[String(k).toLowerCase()] = String(v)
  }
  if (headers['user-agent'] == null) headers['user-agent'] = DEFAULT_UA
  let body = null
  const contentType = (name) => { if (headers['content-type'] == null) headers['content-type'] = name }
  if (options && options.form && typeof options.form === 'object') {
    body = Object.keys(options.form).sort()
      .map((k) => `${encodeURIComponent(k)}=${encodeURIComponent(String(options.form[k]))}`)
      .join('&')
    contentType('application/x-www-form-urlencoded')
  } else if (options && options.formData && typeof options.formData === 'object') {
    const boundary = '----LXSmokeForm' + crypto.randomBytes(8).toString('hex')
    body = Object.entries(options.formData)
      .map(([k, v]) => `--${boundary}\r\nContent-Disposition: form-data; name="${k}"\r\n\r\n${v}\r\n`)
      .join('') + `--${boundary}--\r\n`
    contentType('multipart/form-data; boundary=' + boundary)
  } else if (options && options.body != null) {
    if (typeof options.body === 'string') body = options.body
    else { body = JSON.stringify(options.body); contentType('application/json') }
  }
  let timeout = 13_000
  if (options && typeof options.timeout === 'number' && options.timeout > 0) {
    timeout = Math.min(60_000, Math.max(1_000, options.timeout))
  }
  const method = String((options && options.method) || 'get').toUpperCase()
  return { target, method, headers, body, timeout }
}

function decompressBody(buffer, encoding) {
  const enc = String(encoding || '').toLowerCase()
  try {
    if (enc.includes('gzip')) return nodeZlib.gunzipSync(buffer)
    if (enc.includes('deflate')) { try { return nodeZlib.inflateSync(buffer) } catch { return nodeZlib.inflateRawSync(buffer) } }
    if (enc.includes('br')) return nodeZlib.brotliDecompressSync(buffer)
  } catch { /* 解压失败回原文（engine 行为未定义区，如实呈现原文） */ }
  return buffer
}

function envelope(buffer, response, finalUrl, binary) {
  let body
  if (binary) body = { type: 'Buffer', data: Array.from(buffer, (b) => (b > 127 ? b - 256 : b)) }
  else {
    const text = decompressBody(buffer, response.headers['content-encoding']).toString('utf8')
    try { body = JSON.parse(text) } catch { body = text }
  }
  const headers = {}
  for (const [k, v] of Object.entries(response.headers)) headers[k.toLowerCase()] = Array.isArray(v) ? v.join(', ') : String(v)
  const statusCode = response.statusCode
  return {
    statusCode,
    statusMessage: nodeHttp.STATUS_CODES[statusCode] || '',
    headers,
    body,
    url: finalUrl,
    ok: statusCode >= 200 && statusCode <= 299,
  }
}

function httpFetch(urlString, options = {}) {
  return new Promise((resolve, reject) => {
    const hops = []
    const followMax = typeof options.follow_max === 'number' && options.follow_max >= 0 && Number.isFinite(options.follow_max)
      ? Math.floor(options.follow_max) : 5
    const attempt = (urlString, redirectsLeft, keepBody) => {
      let req
      try { req = buildRequest(urlString, options) } catch (err) { reject(err); return }
      hops.push(req.target.host)
      const payload = keepBody && req.body != null ? nodeBuffer.from(req.body, 'utf8') : null
      const transport = req.target.protocol === 'https:' ? nodeHttps : nodeHttp
      const request = transport.request(req.target, {
        method: req.method,
        headers: payload != null
          ? { ...req.headers, 'content-length': nodeBuffer.byteLength(payload) }
          : req.headers,
      }, (response) => {
        const chunks = []
        let size = 0
        response.on('data', (chunk) => {
          size += chunk.length
          if (size > MAX_BODY_BYTES) { request.destroy(new Error('响应超过大小限制。')); chunks.length = 0; return }
          chunks.push(chunk)
        })
        response.on('end', () => {
          const status = response.statusCode
          const location = response.headers.location
          const isRedirect = status >= 300 && status < 400 && location != null
          if (isRedirect && redirectsLeft > 0) {
            let next
            try { next = new NodeURL(location, req.target) } catch { reject(new Error('invalid redirect location')); return }
            const downgrade = status === 303 || ((status === 301 || status === 302) && req.method !== 'GET' && req.method !== 'HEAD')
            attempt(next.toString(), redirectsLeft - 1, !downgrade)
            return
          }
          resolve({ envelope: envelope(nodeBuffer.concat(chunks), response, req.target.toString(), options.binary === true), hops })
        })
        response.on('error', (err) => reject(err))
      })
      request.setTimeout(req.timeout, () => request.destroy(new Error('请求超时')))
      request.on('error', (err) => reject(err))
      if (payload != null) request.write(payload)
      request.end()
    }
    attempt(urlString, followMax === 0 ? 0 : Math.max(0, followMax), true)
  })
}

function offlineFetch() {
  return Promise.reject(new Error('offline-smoke: 网络不可用（离线冒烟）'))
}

// ---- 共用：utils shim（与 preload 暴露面同语义，桥用 node 实装 / aes+rsa 空桩对齐 harness） ----
function bytesToString(bytes) {
  let result = ''
  let i = 0
  while (i < bytes.length) {
    const byte = bytes[i]
    if (byte < 128) { result += String.fromCharCode(byte); i++ }
    else if (byte >= 192 && byte < 224) { result += String.fromCharCode(((byte & 31) << 6) | (bytes[i + 1] & 63)); i += 2 }
    else { result += String.fromCharCode(((byte & 15) << 12) | ((bytes[i + 1] & 63) << 6) | (bytes[i + 2] & 63)); i += 3 }
  }
  return result
}
function stringToBytes(inputString) {
  const bytes = []
  for (let i = 0; i < inputString.length; i++) {
    const charCode = inputString.charCodeAt(i)
    if (charCode < 128) bytes.push(charCode)
    else if (charCode < 2048) { bytes.push((charCode >> 6) | 192); bytes.push((charCode & 63) | 128) }
    else { bytes.push((charCode >> 12) | 224); bytes.push(((charCode >> 6) & 63) | 128); bytes.push((charCode & 63) | 128) }
  }
  return bytes
}
function makeUtils() {
  const utils = {
    crypto: {
      aesEncrypt() { return new Uint8Array(0) }, // 冒烟空桩（对齐 harness 桥），真实能力差异不在冒烟结论内
      rsaEncrypt() { return new Uint8Array(0) },
      randomBytes(size) {
        const byteArray = new Uint8Array(size)
        for (let i = 0; i < size; i++) byteArray[i] = Math.floor(Math.random() * 256)
        return byteArray
      },
      md5(str) {
        if (typeof str !== 'string') throw new Error('param required a string')
        return crypto.createHash('md5').update(decodeURIComponent(str), 'utf8').digest('hex')
      },
    },
    buffer: {
      from(input, encoding) {
        if (typeof input === 'string') {
          switch (encoding) {
            case 'binary': throw new Error('Binary encoding is not supported for input strings')
            case 'base64': return new Uint8Array(nodeBuffer.from(input, 'base64'))
            case 'hex': return new Uint8Array(input.match(/.{1,2}/g).map((byte) => parseInt(byte, 16)))
            default: return new Uint8Array(stringToBytes(input))
          }
        } else if (Array.isArray(input)) return new Uint8Array(input)
        throw new Error('Unsupported input type: ' + input + ' encoding: ' + encoding)
      },
      bufToString(buf, format) {
        if (Array.isArray(buf) || ArrayBuffer.isView(buf)) {
          const u8 = new Uint8Array(buf)
          switch (format) {
            case 'binary': return buf
            case 'hex': return u8.reduce((str, byte) => str + byte.toString(16).padStart(2, '0'), '')
            case 'base64': return nodeBuffer.from(u8).toString('base64')
            default: return bytesToString(Array.from(u8))
          }
        }
        throw new Error('Input is not a valid buffer: ' + buf + ' format: ' + format)
      },
    },
    zlib: {
      inflate(buf) {
        return new Promise((resolve, reject) => {
          const b64 = typeof buf === 'string' ? nodeBuffer.from(buf, 'utf8') : nodeBuffer.from(Array.isArray(buf) || ArrayBuffer.isView(buf) ? new Uint8Array(buf) : [], 'utf8')
          try { resolve(new Uint8Array(nodeZlib.inflateSync(nodeBuffer.from(b64.toString('utf8'), 'base64')))) }
          catch (error) { reject(error) }
        })
      },
      deflate(data) {
        return new Promise((resolve, reject) => {
          try {
            const bytes = typeof data === 'string' ? nodeBuffer.from(data, 'utf8') : nodeBuffer.from(new Uint8Array(Array.isArray(data) || ArrayBuffer.isView(data) ? data : []))
            resolve(new Uint8Array(nodeZlib.deflateSync(bytes)))
          } catch (error) { reject(error) }
        })
      },
    },
  }
  return utils
}

// WHATWG latin1 语义 btoa/atob（JSC 引擎缺省，真实环境由 preload 注入；shim 通道保持同面）。
const B64_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
function b64FromBytes(bytes) {
  let out = ''
  for (let i = 0; i < bytes.length; i += 3) {
    const b1 = bytes[i]; const b2 = bytes[i + 1]; const b3 = bytes[i + 2]
    out += B64_ALPHABET[b1 >> 2] + B64_ALPHABET[((b1 & 3) << 4) | ((b2 == null ? 0 : b2) >> 4)]
    out += (b2 == null ? '=' : B64_ALPHABET[((b2 & 15) << 2) | ((b3 == null ? 0 : b3) >> 6)]) +
      (b3 == null ? '=' : B64_ALPHABET[b3 & 63])
  }
  return out
}
function makeBtoaAtob() {
  const btoa = (value) => {
    const source = String(value); const bytes = []
    for (let i = 0; i < source.length; i++) {
      const code = source.charCodeAt(i)
      if (code > 255) throw new Error('btoa failed: string contains characters outside of the Latin1 range')
      bytes.push(code)
    }
    return b64FromBytes(bytes)
  }
  const atob = (value) => {
    const data = String(value).replace(/[\t\n\f\r ]/g, '')
    if (data.length % 4 == 1) throw new Error('atob failed: invalid base64')
    const body = data.replace(/=+$/, '')
    let out = ''; let buffer = 0; let bits = 0
    for (const ch of body) {
      const index = B64_ALPHABET.indexOf(ch)
      if (index < 0) throw new Error('atob failed: invalid character')
      buffer = (buffer << 6) | index; bits += 6
      if (bits >= 8) { bits -= 8; out += String.fromCharCode((buffer >> bits) & 255) }
    }
    return out
  }
  return { btoa, atob }
}

function makeConsoleSink(sink) {
  // 逐字加载引擎 console.js，再挂 stdout 钩子（对齐 harness.js 链）。
  return (consoleSource) => {
    eval(consoleSource)
    globalThis.console.stdout = (level, msg) => {
      sink({ action: 'log', type: level === 'info' || level === 'warn' || level === 'error' ? level : 'log', log: msg })
    }
  }
}

function loadLogSink(cap = 40) {
  const logs = []
  return { logs, push(event) { if (logs.length < cap * 3) logs.push(event) } }
}

// ---- 声明通道（decl）：规范 shim 记录脚本原始声明 ----
async function runDeclPass({ scriptPath, online, outPath, preloadPath, consolePath, header }) {
  const { source } = fileFacts(scriptPath)
  const fileName = path.basename(scriptPath)
  stripNodeGlobals() // 先净化再装 shim 面（脚本可见面 = JSC 引擎面 + shim 提供的 btoa/atob）
  const logs = loadLogSink()
  const declaration = {
    status: 'not-declared',
    sources: {},
    nonstandardEvents: [],
    unsupportedEventCalls: [],
    requestHandlerRegistered: false,
    errorMessage: null,
  }
  let pendingNonstandard = null
  const recordNonstandard = (key) => {
    if (typeof key === 'string' && key !== '' && !['request', 'inited', 'updateAlert'].includes(key)) {
      pendingNonstandard = key
      if (!declaration.nonstandardEvents.includes(key)) declaration.nonstandardEvents.push(key)
    } else pendingNonstandard = null
  }
  const requestBridge = online ? httpFetch : offlineFetch
  const STANDARD_EVENTS = ['request', 'inited', 'updateAlert']
  const EVENT_NAMES = new Proxy({ request: 'request', inited: 'inited', updateAlert: 'updateAlert' }, {
    get(target, prop) {
      recordNonstandard(prop)
      return Reflect.get(target, prop)
    },
  })
  const lx = {
    EVENT_NAMES,
    request(url, options, callback) {
      requestBridge(url, options || {})
        .then(({ envelope }) => callback(null, envelope, envelope.body))
        .catch((err) => callback(err, null, null))
      return () => {}
    },
    on(eventName, handler) {
      if (typeof eventName !== 'string' || !STANDARD_EVENTS.includes(eventName)) {
        const name = (eventName == null && pendingNonstandard != null) ? pendingNonstandard : String(eventName)
        if (!declaration.unsupportedEventCalls.includes(name)) declaration.unsupportedEventCalls.push(name)
        return Promise.reject(new Error('The event is not supported: ' + name))
      }
      if (eventName === 'request') {
        declaration.requestHandlerRegistered = typeof handler === 'function'
        return Promise.resolve()
      }
      return Promise.resolve()
    },
    send(eventName, data) {
      if (eventName === 'inited') {
        if (declaration.status === 'declared') return Promise.reject(new Error('Script is inited'))
        try {
          const clone = JSON.parse(JSON.stringify(data == null ? null : data))
          const sources = (clone && typeof clone.sources === 'object' && clone.sources) || {}
          for (const [site, value] of Object.entries(sources)) {
            if (typeof site !== 'string' || typeof value !== 'object' || value == null) continue
            declaration.sources[site] = {
              name: typeof value.name === 'string' ? value.name : null,
              type: typeof value.type === 'string' ? value.type : null,
              actions: Array.isArray(value.actions) ? value.actions.map(String) : [],
              qualitys: Array.isArray(value.qualitys) ? value.qualitys.map(String) : [],
            }
          }
          declaration.status = 'declared'
        } catch (err) {
          declaration.status = 'error'
          declaration.errorMessage = sanitize(err && err.message)
        }
        return Promise.resolve()
      }
      if (eventName === 'updateAlert') {
        declaration.updateAlert = { logHead: sanitize(data && data.log, 120), updateUrl: sanitize(data && data.updateUrl, 160) }
        return Promise.resolve()
      }
      return Promise.reject(new Error('Unknown event name: ' + String(eventName)))
    },
    utils: makeUtils(),
    currentScriptInfo: {
      name: header.name, description: header.description, version: header.version,
      author: header.author, homepage: header.homepage, rawScript: source,
    },
    version: '2.0.0',
    env: 'mobile',
  }
  globalThis.lx = lx
  const { btoa, atob } = makeBtoaAtob()
  globalThis.btoa = btoa
  globalThis.atob = atob
  globalThis.setTimeout = (callback, timeout, ...rest) => nodeSetTimeout(() => callback(...rest), Number(timeout) || 0)

  const warnings = []
  nodeProcess.on('unhandledRejection', (reason) => {
    warnings.push('unhandledRejection: ' + sanitize(reason && reason.message ? reason.message : String(reason), 160))
  })
  nodeProcess.on('uncaughtException', (err) => {
    warnings.push('uncaughtException: ' + sanitize(err && err.message ? err.message : String(err), 160))
  })

  makeConsoleSink((event) => logs.push(event))(fs.readFileSync(consolePath, 'utf8'))
  seedRandom()
  let importError = null
  try {
    vm.runInThisContext(source, { filename: fileName })
  } catch (err) {
    importError = sanitize(err && err.stack ? String(err.stack).split('\n').slice(0, 4).join(' | ') : String(err), 300)
    declaration.status = 'error'
    declaration.errorMessage = importError
  }

  const deadline = Date.now() + (online ? INIT_GRACE_ONLINE_MS : INIT_GRACE_OFFLINE_MS)
  const wait = () => new Promise((resolve) => nodeSetTimeout(resolve, 50))
  while (declaration.status === 'not-declared' && Date.now() < deadline) await wait()
  await new Promise((resolve) => nodeSetImmediate(resolve))

  const result = {
    pass: 'decl',
    file: scriptPath, md5: crypto.createHash('md5').update(fs.readFileSync(scriptPath)).digest('hex'),
    bytes: fs.statSync(scriptPath).size,
    header,
    declaration,
    warnings: capLogs(warnings),
    logs: capLogs(logs.logs.map((e) => sanitize(e.log))),
  }
  fs.writeFileSync(outPath, JSON.stringify(result, null, 2))
  nodeProcess.exit(0)
}

// ---- 运行时通道（runtime）：真实 preload 握手 + 可选联网探针 ----
async function runRuntimePass({ scriptPath, online, probeForce, probeSource, probeId, probeQuality, outPath, preloadPath, consolePath, header }) {
  const { source } = fileFacts(scriptPath)
  const fileName = path.basename(scriptPath)
  const events = []
  const httpRequests = []
  const warnings = []
  const key = 'smoke-key-' + crypto.randomBytes(6).toString('hex')
  const logSink = loadLogSink()
  const signedBytes = (buffer) => JSON.stringify(Array.from(buffer, (b) => (b > 127 ? b - 256 : b)))

  nodeProcess.on('unhandledRejection', (reason) => {
    warnings.push('unhandledRejection: ' + sanitize(reason && reason.message ? reason.message : String(reason), 160))
  })
  nodeProcess.on('uncaughtException', (err) => {
    warnings.push('uncaughtException: ' + sanitize(err && err.message ? err.message : String(err), 160))
  })

  const requestBridge = online ? httpFetch : offlineFetch
  const pendingHttp = new Map()
  globalThis.__lx_native_call__ = (k, action, data) => {
    if (k !== key) return
    const parsed = data == null ? null : JSON.parse(data)
    events.push({ action, data: parsed })
    if (action === 'request' && parsed && parsed.requestKey) {
      const url = String(parsed.url || '')
      let host = null
      try { host = new NodeURL(url).host } catch { host = null }
      const entry = { host, method: String((parsed.options && parsed.options.method) || 'get').toUpperCase(), statusCode: null, ok: null, error: null, hops: [] }
      httpRequests.push(entry)
      const startedAt = Date.now()
      pendingHttp.set(parsed.requestKey, entry)
      requestBridge(url, (parsed.options || {}))
        .then(({ envelope, hops }) => {
          entry.statusCode = envelope.statusCode
          entry.ok = envelope.ok
          entry.hops = hops.slice(1)
          entry.ms = Date.now() - startedAt
          globalThis.__lx_native__(key, 'response', JSON.stringify({
            requestKey: parsed.requestKey, response: envelope, error: null,
          }))
        })
        .catch((err) => {
          entry.error = sanitize(err && err.message ? err.message : String(err), 160)
          entry.ms = Date.now() - startedAt
          globalThis.__lx_native__(key, 'response', JSON.stringify({
            requestKey: parsed.requestKey, response: null, error: entry.error,
          }))
        })
    }
  }
  const scriptTimers = new Map()
  globalThis.__lx_native_call__set_timeout = (id, ms) => {
    const timer = nodeSetTimeout(() => {
      scriptTimers.delete(id)
      globalThis.__lx_native__(key, '__set_timeout__', JSON.stringify(Number(id)))
    }, Number(ms) || 0)
    scriptTimers.set(id, timer)
    return true
  }
  globalThis.__lx_native_call__clear_timeout = (id) => {
    nodeClearTimeout(scriptTimers.get(id))
    scriptTimers.delete(id)
  }
  globalThis.__lx_native_call__utils_str2b64 = (s) => nodeBuffer.from(s, 'utf8').toString('base64')
  globalThis.__lx_native_call__utils_b642buf = (s) => signedBytes(nodeBuffer.from(s, 'base64'))
  globalThis.__lx_native_call__utils_str2md5 = (s) => crypto.createHash('md5').update(decodeURIComponent(s), 'utf8').digest('hex')
  globalThis.__lx_native_call__utils_aes_encrypt = () => ''
  globalThis.__lx_native_call__utils_rsa_encrypt = () => ''
  globalThis.__lx_native_call__utils_zlib_inflate = (s) => {
    try { return new Uint8Array(nodeZlib.inflateSync(nodeBuffer.from(s, 'base64'), { maxOutputLength: 64 * 1024 * 1024 })) } catch { return null }
  }
  globalThis.__lx_native_call__utils_zlib_deflate = (s) => {
    try { return new Uint8Array(nodeZlib.deflateSync(nodeBuffer.from(s, 'base64'))) } catch { return null }
  }

  const removedGlobals = stripNodeGlobals()
  makeConsoleSink((event) => logSink.push(event))(fs.readFileSync(consolePath, 'utf8'))
  seedRandom()
  vm.runInThisContext(fs.readFileSync(preloadPath, 'utf8'), { filename: 'user-api-preload.js' })
  const executableScript = globalThis.lx_setup(key, crypto.createHash('md5').update(source).digest('hex').slice(0, 12),
    header.name, header.description || '', header.version || '', header.author || '', header.homepage || '', source)
  let importError = null
  try {
    vm.runInThisContext(executableScript, { filename: fileName })
  } catch (err) {
    importError = sanitize(err && err.stack ? String(err.stack).split('\n').slice(0, 4).join(' | ') : String(err), 300)
  }

  const findEvent = (action, predicate = () => true) => events.find((e) => e.action === action && predicate(e))
  const wait = () => new Promise((resolve) => nodeSetTimeout(resolve, 50))
  const initDeadline = Date.now() + (online ? INIT_GRACE_ONLINE_MS : INIT_GRACE_OFFLINE_MS)
  while (Date.now() < initDeadline && !findEvent('init')) await wait()
  await new Promise((resolve) => nodeSetImmediate(resolve))

  const initEvent = findEvent('init')
  const initStatus = initEvent ? initEvent.data.status === true : null
  const errorMessage = initEvent && initEvent.data.status !== true
    ? sanitize(initEvent.data.errorMessage, 300)
    : (importError ? importError : null)
  const acceptedSources = initEvent && initEvent.data.status === true
    ? initEvent.data.info.sources : null
  const alertEvent = findEvent('showUpdateAlert')
  const handshake = {
    status: importError != null || initStatus === false ? 'error' : (initStatus === true ? 'inited' : 'not-inited'),
    initStatus,
    errorMessage,
    acceptedSources,
    updateAlert: {
      shown: alertEvent != null,
      logHead: alertEvent ? sanitize(alertEvent.data.log, 120) : null,
      updateUrl: alertEvent ? sanitize(alertEvent.data.updateUrl, 160) : null,
    },
    httpRequests: capLogs(httpRequests.slice(), 20).map(({ host, method, statusCode, ok, error, hops, ms }) => ({ host, method, statusCode, ok, error, hops, ms })),
    warnings: capLogs(warnings, 10),
    importError,
  }
  if (removedGlobals.length > 0) handshake.warnings.unshift(`sandbox-stripped: ${removedGlobals.join(',')}`)

  // ---- 取链探针（可选联网）：对固定测试歌曲任选站点请求一次 musicUrl，15s 硬超时 ----
  let probe = { status: 'skipped', reason: 'offline', site: null, quality: null, httpRequests: [], url: null, errorMessage: null }
  if (online || probeForce) {
    const sites = acceptedSources ? Object.keys(acceptedSources) : []
    const site = probeSource || SITE_PRIORITY.find((s) => sites.includes(s)) || 'kw'
    const id = probeId || PROBE_SONG.ids[site] || '186016'
    const quality = probeQuality || PROBE_QUALITY
    const musicInfo = { songmid: id, name: PROBE_SONG.name, singer: PROBE_SONG.singer, interval: PROBE_SONG.interval }
    if (site === 'kg') musicInfo.hash = id
    const probeRequestStart = httpRequests.length // 探针窗口 = 驱动点之后新增的 HTTP 条目
    globalThis.__lx_native__(key, 'request', JSON.stringify({
      requestKey: 'smoke-probe', data: { source: site, action: 'musicUrl', info: { type: quality, musicInfo } },
    }))
    const probeDeadline = Date.now() + PROBE_DEADLINE_MS
    let responseEvent = null
    while (Date.now() < probeDeadline) {
      responseEvent = events.find((e) => e.action === 'response' && e.data && e.data.requestKey === 'smoke-probe')
      if (responseEvent) break
      await wait()
    }
    await new Promise((resolve) => nodeSetImmediate(resolve))
    const probeRequests = httpRequests.slice(probeRequestStart)
    probe = {
      status: 'skipped', reason: null, site, quality,
      httpRequests: capLogs(probeRequests, 10).map(({ host, method, statusCode, ok, error, hops, ms }) => ({ host, method, statusCode, ok, error, hops, ms })),
      url: null, errorMessage: null,
    }
    if (!responseEvent) {
      probe.status = 'failed'
      probe.errorMessage = `probe timeout ${PROBE_DEADLINE_MS / 1000}s（探针未在时限内回包）`
    } else if (responseEvent.data.status === true) {
      const url = responseEvent.data.result && responseEvent.data.result.data && responseEvent.data.result.data.url
      probe.status = classifyUrl(url, probe)
    } else {
      probe.status = 'failed'
      probe.errorMessage = sanitize(responseEvent.data.errorMessage, 300)
    }
  }

  const result = {
    pass: 'runtime',
    file: scriptPath, md5: crypto.createHash('md5').update(fs.readFileSync(scriptPath)).digest('hex'),
    bytes: fs.statSync(scriptPath).size,
    header,
    handshake,
    probe,
    warnings: capLogs(warnings, 10),
    logs: capLogs(logSink.logs.map((e) => sanitize(e.log)), 30),
  }
  fs.writeFileSync(outPath, JSON.stringify(result, null, 2))
  nodeProcess.exit(0)
}

function classifyUrl(url, probe) {
  if (typeof url !== 'string' || !/^https?:/i.test(url)) {
    probe.errorMessage = url == null ? '脚本未返回 URL（result 缺失）' : '返回非 http(s) URL 形态'
    return 'invalid-url'
  }
  let parsed = null
  try { parsed = new NodeURL(url) } catch { parsed = null }
  probe.url = {
    host: parsed ? parsed.host : null,
    length: url.length,
    paramNames: [],
    shape: '直链(其他)',
  }
  if (!parsed) return 'url-ok'
  try {
    // 参数名也可能嵌凭据（鱼音实测 user$<16hex> 形态）——名内长 hex/长 token 一并消隐，只留形态。
    probe.url.paramNames = [...parsed.searchParams.keys()].slice(0, 12)
      .map((name) => name.replace(/[0-9a-fA-F]{12,}/g, '<hex>').replace(TOKEN_RE, '<token>'))
  } catch { /* 忽略 */ }
  const query = parsed.search
  const target = parsed.pathname + query
  if (/\/[A-Za-z0-9+/_=-]{60,}(\?|$)/.test(parsed.pathname)) probe.url.shape = '直链(长密文路径)'
  else if (/[?&]vkey=/.test(query)) probe.url.shape = '直链(vkey 签名)'
  else if (/[?&](sign|signature|signa)[=/&]|\bsign\b=/i.test(query)) probe.url.shape = '直链(签名参数)'
  else if (/\.(mp3|flac|m4a|aac|ogg|opus|ape|wav|mgflac|mga|kgma|mp4)([?#]|$)/i.test(parsed.pathname)) probe.url.shape = '直链(音频扩展名)'
  else if ((parsed.pathname === '/' || parsed.pathname === '') && query === '') probe.url.shape = '裸域名'
  return 'url-ok'
}

// ---- 编排器（--dir）：逐源跑 decl + runtime 两个通道，汇总为矩阵 ----
async function runMatrix(args) {
  const scriptDir = args.kv.dir
  if (!scriptDir || !fs.existsSync(scriptDir)) die('--dir 目录不存在')
  const preloadPath = args.kv.preload
  const consolePath = args.kv.console
  const outPath = args.kv.out
  if (!preloadPath || !consolePath || !outPath) die('需要 --out --preload --console')
  const online = args.flags.has('--online')
  const only = args.list
  const files = fs.readdirSync(scriptDir).filter((f) => f.toLowerCase().endsWith('.js')).sort()
    .filter((f) => only.length === 0 || only.some((s) => f.includes(s)))
    .map((f) => path.join(scriptDir, f))
  const sources = []
  for (const scriptPath of files) {
    const fileName = path.basename(scriptPath)
    nodeProcess.stderr.write(`[smoke] ${fileName} ...\n`)
    const headerSource = fileFacts(scriptPath)
    const header = parseHeader(headerSource.source, fileName)
    const combined = { file: fileName, md5: headerSource.md5, bytes: headerSource.size, header }
    for (const pass of ['decl', 'runtime']) {
      const out = path.join(nodeOs.tmpdir(), `smoke-${crypto.randomBytes(6).toString('hex')}.json`)
      const extra = []
      if (online) extra.push('--online')
      if (args.flags.has('--probe-force') && pass === 'runtime') extra.push('--probe-force')
      if (args.kv['probe-source'] && pass === 'runtime') extra.push('--probe-source', args.kv['probe-source'])
      if (args.kv['probe-id'] && pass === 'runtime') extra.push('--probe-id', args.kv['probe-id'])
      if (args.kv['probe-quality'] && pass === 'runtime') extra.push('--probe-quality', args.kv['probe-quality'])
      const child = nodeSpawn(nodeProcess.execPath, [
        __filename, '--one', scriptPath, '--pass', pass, '--out', out,
        '--preload', preloadPath, '--console', consolePath, ...extra,
      ], { stdio: ['ignore', 'ignore', 'pipe'] })
      let stderrText = ''
      child.stderr.on('data', (d) => { stderrText += String(d) })
      const deadline = (online ? PASS_DEADLINE_ONLINE_MS : PASS_DEADLINE_MS)[pass]
      const outcome = await new Promise((resolve) => {
        const killer = nodeSetTimeout(() => { try { child.kill('SIGKILL') } catch { /* 已退出 */ } }, deadline)
        child.on('exit', (code) => { clearTimeout(killer); resolve({ code, killed: false }) })
        child.on('error', (err) => { clearTimeout(killer); resolve({ code: -1, error: String(err) }) })
      })
      if (outcome.code === 0 && fs.existsSync(out)) {
        const data = JSON.parse(fs.readFileSync(out, 'utf8'))
        if (pass === 'decl') combined.declaration = data.declaration
        else { combined.handshake = data.handshake; combined.probe = data.probe }
      } else {
        const failNote = outcome.killed || outcome.code === null
          ? `通道超时（>${deadline / 1000}s）`
          : `通道异常退出 code=${outcome.code}${outcome.error ? ' ' + outcome.error : ''}`
        if (pass === 'decl') combined.declaration = { status: 'error', errorMessage: failNote + ' ' + sanitize(stderrText, 200), sources: {}, nonstandardEvents: [], unsupportedEventCalls: [], requestHandlerRegistered: false }
        else combined.handshake = { status: 'error', initStatus: null, errorMessage: failNote, acceptedSources: null, updateAlert: { shown: false, logHead: null, updateUrl: null }, httpRequests: [], warnings: [sanitize(stderrText, 200)], importError: null }
      }
      try { fs.unlinkSync(out) } catch { /* 临时产物 */ }
    }
    sources.push(combined)
  }
  const report = {
    tool: 'smoke-matrix', generatedAt: new Date().toISOString(), online,
    scriptDir, sourceCount: sources.length,
    probeSong: `${PROBE_SONG.name}（${PROBE_SONG.singer}），探针音质 ${PROBE_QUALITY}，硬超时 ${PROBE_DEADLINE_MS / 1000}s，每源 1 次 musicUrl`,
    sources,
  }
  fs.writeFileSync(outPath, JSON.stringify(report, null, 2))
  nodeProcess.stderr.write(`[smoke] 完成 ${sources.length} 源 → ${outPath}\n`)
  if (args.kv.md) fs.writeFileSync(args.kv.md, renderMarkdownDraft(report))
  nodeProcess.exit(0)
}

function renderMarkdownDraft(report) {
  const lines = [
    `# 20 源冒烟矩阵（草稿，生成于 ${report.generatedAt}）`,
    '',
    `- 运行模式：${report.online ? '联网（探针开启）' : '离线（探针跳过）'}；源数 ${report.sourceCount}`,
    `- 探针歌曲：${report.probeSong}`,
    '',
    '| 文件 | @name/@ver/@author | 声明层（站点×音质） | 运行时接受（站点×音质） | 探针 |',
    '|---|---|---|---|---|',
  ]
  for (const s of report.sources) {
    const meta = `${s.header.name ?? '?'}/${s.header.version ?? '?'}/${s.header.author ?? '?'}`
    const decl = describeDecl(s.declaration)
    const acc = describeAccepted(s.handshake)
    const probe = describeProbe(s.probe)
    lines.push(`| ${s.file} | ${meta} | ${decl} | ${acc} | ${probe} |`)
  }
  return lines.join('\n') + '\n'
}
function qualityTable(sources) {
  return Object.keys(sources || {}).sort().map((site) => `${site}:${(sources[site].qualitys || []).join('/')}`).join(' ') || '—'
}
function describeDecl(d) {
  if (!d) return '—'
  if (d.status !== 'declared') return `${d.status}${d.errorMessage ? '：' + d.errorMessage : ''}`
  return qualityTable(d.sources) + (d.nonstandardEvents.length ? ` +非标准事件 ${d.nonstandardEvents.join(',')}` : '')
}
function describeAccepted(h) {
  if (!h) return '—'
  if (h.status !== 'inited') return `${h.status}${h.errorMessage ? '：' + h.errorMessage : ''}`
  return qualityTable(h.acceptedSources)
}
function describeProbe(p) {
  if (!p || p.status === 'skipped') return '跳过'
  if (p.status !== 'url-ok') return `${p.status}：${p.errorMessage ?? ''}（${(p.httpRequests || []).map((r) => `${r.host ?? '?'}→${r.statusCode ?? r.error ?? '?'}`).join(' ')}）`
  return `${p.url.shape} @ ${p.url.host}（${p.url.length}B）`
}

// ---- 入口 ----
async function main() {
  const args = parseArgs(process.argv.slice(2))
  if (args.kv.dir) return runMatrix(args)
  const scriptPath = args.kv.one
  const pass = args.kv.pass
  const outPath = args.kv.out
  const preloadPath = args.kv.preload
  const consolePath = args.kv.console
  if (!scriptPath || !outPath || !preloadPath || !consolePath) die('--one 模式需要 --one --out --preload --console')
  if (pass !== 'decl' && pass !== 'runtime') die('--pass 须为 decl|runtime')
  const header = parseHeader(fileFacts(scriptPath).source, path.basename(scriptPath))
  const common = {
    scriptPath, online: args.flags.has('--online'), outPath, preloadPath, consolePath, header,
    probeForce: args.flags.has('--probe-force'), probeSource: args.kv['probe-source'] || null,
    probeId: args.kv['probe-id'] || null, probeQuality: args.kv['probe-quality'] || null,
  }
  if (pass === 'decl') return runDeclPass(common)
  return runRuntimePass(common)
}

main().catch((err) => {
  nodeProcess.stderr.write(`smoke-matrix: ${err && err.stack ? err.stack : err}\n`)
  nodeProcess.exit(1)
})
