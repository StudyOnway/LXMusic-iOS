/**
 * @name 超集探测
 * @description T1 超集能力探测脚本：btoa/atob、utils.zlib、lx.request follow_max 透传。结果经 console.log('RESULT ' + JSON.stringify(...)) 回传；follow_max 信封经事件快照比对。
 * @version 1.0.0
 * @author LXMusic-iOS
 */
const { on, send, request, utils, EVENT_NAMES } = globalThis.lx

send(EVENT_NAMES.inited, {
  sources: { kw: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } },
})

on(EVENT_NAMES.request, async ({ action }) => {
  if (action === 'musicUrl') {
    await new Promise(resolve => request('https://fixture.example/fm0', { follow_max: 0 }, () => resolve()))
    await new Promise(resolve => request('https://fixture.example/fm2', { follow_max: 2 }, () => resolve()))
    await new Promise(resolve => request('https://fixture.example/nofm', {}, () => resolve()))
    return 'https://media.example/done'
  }
})

const results = {}
;(async () => {
  // btoa/atob（浏览器 latin1 语义）
  try { results.btoaLx = btoa('lx') } catch (e) { results.btoaLx = 'ERR:' + e.message }
  try { results.atobLx = atob('bHg=') } catch (e) { results.atobLx = 'ERR:' + e.message }
  try { results.btoaCafe = btoa('café') } catch (e) { results.btoaCafe = 'ERR:' + e.message }
  try { results.roundTripCafe = atob(btoa('café')) } catch (e) { results.roundTripCafe = 'ERR:' + e.message }
  try { btoa('中文'); results.btoaNonLatin1 = 'no-throw' } catch (e) { results.btoaNonLatin1 = 'ERR:' + e.message }
  try { results.btoaUndefined = String(btoa(undefined)) } catch (e) { results.btoaUndefined = 'ERR:' + e.message }
  try { results.atobUnpadded = atob('bHg') } catch (e) { results.atobUnpadded = 'ERR:' + e.message }

  // utils.zlib（桌面版 node zlib 语义；向量与 LXUserApiZlibTests 共用 zlib-vector.json）
  const INFLATE_HEX = '789c012e00d1ff4c5820e99fb3e4b990207a6c696220e59fbae7babfe59091e9878f20e28094206465736b746f7020706172697479483117aa'
  const INFLATE_TEXT = 'LX 音乐 zlib 基线向量 — desktop parity'
  try {
    const buf = await utils.zlib.inflate(utils.buffer.from(INFLATE_HEX, 'hex'))
    results.inflateText = utils.buffer.bufToString(buf, 'utf8')
    results.inflateIsView = ArrayBuffer.isView(buf)
  } catch (e) { results.inflateText = 'ERR:' + e.message }
  try {
    const z = await utils.zlib.deflate(utils.buffer.from(INFLATE_TEXT, 'utf8'))
    const back = await utils.zlib.inflate(Array.from(z))
    results.roundTrip = utils.buffer.bufToString(back, 'utf8')
    results.deflateIsZlib = (z[0] & 0xff) === 0x78
  } catch (e) { results.roundTrip = 'ERR:' + e.message }
  try { await utils.zlib.inflate(utils.buffer.from('00', 'hex')); results.inflateGarbage = 'no-throw' } catch (e) { results.inflateGarbage = 'ERR:' + e.message }

  console.log('RESULT ' + JSON.stringify(results))

  send(EVENT_NAMES.updateAlert, { log: '超集更新', updateUrl: 'https://fixture.example/update' })
    .catch(err => console.log('updateAlert rejected:', err.message))
  send(EVENT_NAMES.updateAlert, { log: '第二次' })
    .catch(err => console.log('updateAlert again rejected:', err.message))
})().catch(err => console.log('RESULT-ERROR ' + err.message))
