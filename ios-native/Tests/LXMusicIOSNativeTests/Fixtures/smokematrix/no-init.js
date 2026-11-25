/*!
 * @name 冒烟不握手源
 * @description T4 fixture：只注册 request 不发 inited，验证"未握手"结论形态
 * @version 0.1.0
 * @author lxmusic-ios
 */
'use strict'
const { EVENT_NAMES, on } = globalThis.lx
on(EVENT_NAMES.request, ({ action }) => {
  if (action === 'musicUrl') return 'https://fixture.example/audio.mp3'
  throw new Error('unsupported action: ' + action)
})
