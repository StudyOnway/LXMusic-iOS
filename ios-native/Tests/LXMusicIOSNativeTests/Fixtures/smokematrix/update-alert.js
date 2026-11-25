/*!
 * @name 冒烟更新提示源
 * @description T4 fixture：握手时顺带 updateAlert，验证 showUpdateAlert 事件捕获
 * @version 0.2.0
 * @author lxmusic-ios
 */
'use strict'
const { EVENT_NAMES, on, send } = globalThis.lx
on(EVENT_NAMES.request, ({ action }) => {
  if (action === 'musicUrl') return 'https://fixture.example/audio.mp3'
  throw new Error('unsupported action: ' + action)
})
send(EVENT_NAMES.updateAlert, {
  log: '[smoke] fixture 有新版本 0.3.0',
  updateUrl: 'https://fixture.example/update',
}).catch(() => {})
send(EVENT_NAMES.inited, {
  sources: {
    kw: { name: '酷我(更新)', type: 'music', actions: ['musicUrl'], qualitys: ['128k'] },
  },
})
