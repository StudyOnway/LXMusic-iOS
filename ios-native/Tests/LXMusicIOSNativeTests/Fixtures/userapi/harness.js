'use strict'
// T1 官方基线/超集脚本 harness：在 node 中以引擎同构的 native 桥运行真实 preload + fixture 脚本，
// 记录 script→host 的全部 nativeCall 事件与 log（基线快照对照 BR-007、超集能力断言）。
// 桥语义与 LXUserApiEngine.mm 对齐：str2b64=UTF-8 Base64、b642buf=JSON 有符号字节数组、
// str2md5=URL 解码后 UTF-8 MD5、zlib=node zlib（Uint8Array 结果）、失败返回 null。
// 用法：node harness.js <preload.js> <console.js> <script.js> <out.json> [scenario.json]
const fs = require('fs')
const vm = require('vm')
const zlib = require('zlib')
const crypto = require('crypto')

const [preloadPath, consolePath, scriptPath, outPath, scenarioPath] = process.argv.slice(2)
const scenario = scenarioPath ? JSON.parse(fs.readFileSync(scenarioPath, 'utf8')) : null
const key = 'harness-key'
const events = []
const nodeSetTimeout = setTimeout
const nodeClearTimeout = clearTimeout
const timers = new Map()
const timerMetrics = { scheduled: 0, cancelled: 0, fired: 0, peakActive: 0, maximumDelay: 0 }

const signedBytes = (buffer) => JSON.stringify(Array.from(buffer, (b) => (b > 127 ? b - 256 : b)))
globalThis.__lx_native_call__ = (k, action, data) => {
  if (k === key) events.push({ action, data: data == null ? null : JSON.parse(data) })
}
globalThis.__lx_native_call__set_timeout = (id, ms) => {
  const timer = nodeSetTimeout(() => {
    timers.delete(id)
    timerMetrics.fired++
    globalThis.__lx_native__(key, '__set_timeout__', JSON.stringify(Number(id)))
  }, ms)
  timer.unref()
  timers.set(id, timer)
  timerMetrics.scheduled++
  timerMetrics.peakActive = Math.max(timerMetrics.peakActive, timers.size)
  timerMetrics.maximumDelay = Math.max(timerMetrics.maximumDelay, ms)
  return true
}
globalThis.__lx_native_call__clear_timeout = (id) => {
  if (timers.has(id)) timerMetrics.cancelled++
  nodeClearTimeout(timers.get(id))
  timers.delete(id)
}
globalThis.__lx_native_call__utils_str2b64 = (s) => Buffer.from(s, 'utf8').toString('base64')
globalThis.__lx_native_call__utils_b642buf = (s) => signedBytes(Buffer.from(s, 'base64'))
globalThis.__lx_native_call__utils_str2md5 = (s) => crypto.createHash('md5').update(decodeURIComponent(s), 'utf8').digest('hex')
globalThis.__lx_native_call__utils_aes_encrypt = () => ''
globalThis.__lx_native_call__utils_rsa_encrypt = () => ''
globalThis.__lx_native_call__utils_zlib_inflate = (s) => {
  try { return new Uint8Array(zlib.inflateSync(Buffer.from(s, 'base64'), { maxOutputLength: 64 * 1024 * 1024 })) } catch { return null }
}
globalThis.__lx_native_call__utils_zlib_deflate = (s) => {
  try { return new Uint8Array(zlib.deflateSync(Buffer.from(s, 'base64'))) } catch { return null }
}

// 引擎加载链（date-polyfill 不需要：node 自带 Date）：console.js → stdout 钩子 → preload → 脚本。
// JSC 引擎环境没有 btoa/atob——先删掉 node 全局，preload 注入行为才能被真实覆盖。
delete globalThis.btoa
delete globalThis.atob
// preload 用 Math.random() 生成 requestKey——播种使事件快照确定性（Math.random 本身允许任意实现）。
let seed = 42
Math.random = () => {
  seed = (seed * 1103515245 + 12345) % 2147483648
  return seed / 2147483648
}
eval(fs.readFileSync(consolePath, 'utf8'))
console.stdout = (level, msg) => {
  events.push({ action: 'log', type: level === 'info' || level === 'warn' || level === 'error' ? level : 'log', log: msg })
}
const preloadSource = fs.readFileSync(preloadPath, 'utf8')
const scriptSource = fs.readFileSync(scriptPath, 'utf8')
vm.runInThisContext(preloadSource, { filename: 'user-api-preload.js' })
const executableScript = globalThis.lx_setup(key, 'fixture-id', '基线音源', 'T1 fixture', '1.0.0', 'LXMusic-iOS', 'https://fixture.example', scriptSource)
let scriptError
try { vm.runInThisContext(executableScript, { filename: scriptPath }) }
catch (error) { scriptError = error.message }

// 宿主角色（第二段）：按 MusicScriptSession 信封向脚本发 musicUrl / lyric 请求，
// 脚本经 lx.request 回查时由 drive() 应答，形成完整事件链。
const requests = scriptError ? [] : scenario ? scenario.requests : [{
  requestKey: 'host-music', data: { source: 'kw', action: 'musicUrl', info: { type: '320k', musicInfo: { songmid: '632', name: 'Title', singer: 'Artist' } } },
}, {
  requestKey: 'host-lyric', data: { source: 'kw', action: 'lyric', info: { type: 'music', musicInfo: { songmid: '632', name: 'Title' } } },
}]
for (const request of requests) globalThis.__lx_native__(key, 'request', JSON.stringify(request))

// 宿主角色：对脚本发起的每个 lx.request 回一个确定性 200 响应（引擎 httpReply 信封同构）。
const answered = new Set()
const flush = async () => { for (let i = 0; i < 25; i++) await new Promise(setImmediate) }
async function drive() {
  for (let round = 0; round < 10; round++) {
    await flush()
    const pending = []
    for (const event of events) {
      if (event.action === 'request' && event.data && !answered.has(event.data.requestKey)) {
        answered.add(event.data.requestKey)
        pending.push(event.data.requestKey)
        const mock = scenario && scenario.http && scenario.http[event.data.url]
        globalThis.__lx_native__(key, 'response', JSON.stringify({
          requestKey: event.data.requestKey,
          response: mock && mock.response || { statusCode: 200, statusMessage: 'OK', headers: { 'content-type': 'application/json' }, body: { ok: true }, url: event.data.url, ok: true },
          error: mock && mock.error || null,
        }))
      }
    }
    if (pending.length === 0) break
  }
  await flush()
}

drive().then(() => {
  fs.writeFileSync(outPath, JSON.stringify({ events, scriptError, timerMetrics: { ...timerMetrics, active: timers.size } }))
}).catch((err) => {
  fs.writeFileSync(outPath, JSON.stringify({ error: String(err && err.stack ? err.stack : err) }))
  process.exit(1)
})
