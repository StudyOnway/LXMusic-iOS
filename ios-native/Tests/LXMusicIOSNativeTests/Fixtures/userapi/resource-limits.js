'use strict'

const results = {}
const unexpectedCallback = () => { throw new Error('cancelled timer fired') }
for (let i = 0; i < 5000; i++) clearTimeout(setTimeout(unexpectedCallback, 60000))

const pending = []
for (let i = 0; i < 4096; i++) pending.push(setTimeout(unexpectedCallback, 60000))
try { setTimeout(unexpectedCallback, 60000); results.limit = false } catch { results.limit = true }
for (const id of pending) {
  clearTimeout(id)
  clearTimeout(id) // 重复取消不应再次触发原生桥。
}
results.invalid = 0
for (const delay of [NaN, Infinity, -Infinity, -1]) {
  try { setTimeout(unexpectedCallback, delay) } catch { results.invalid++ }
}
clearTimeout(setTimeout(unexpectedCallback, 1e21))
clearTimeout(setTimeout(unexpectedCallback, 0.0000001))

;(async () => {
  const { zlib } = lx.utils
  const empty = await zlib.inflate(await zlib.deflate(new Uint8Array()))
  results.empty = empty instanceof Uint8Array && empty.length === 0
  const binary = new Uint8Array([0, 127, 128, 255, 192, 1])
  const restored = await zlib.inflate(await zlib.deflate(binary))
  results.binary = Array.from(restored).join(',')
  try { await zlib.deflate(new Uint8Array(786433)); results.inputLimit = false } catch { results.inputLimit = true }
  console.log('RESULT ' + JSON.stringify(results))
})().catch(error => console.log('RESULT-ERROR ' + error.message))
