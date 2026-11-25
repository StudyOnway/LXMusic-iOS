/*!
 * @name 冒烟超集声明源
 * @description T4 fixture：声明已支持的 hires 和未知 future 档，验证声明层与运行时接受层分离
 * @version 0.9.0
 * @author lxmusic-ios
 */
'use strict'
const { EVENT_NAMES, on, send } = globalThis.lx
on(EVENT_NAMES.request, ({ action }) => {
  if (action === 'musicUrl') return 'https://fixture.example/audio.mp3'
  throw new Error('unsupported action: ' + action)
})
send(EVENT_NAMES.inited, {
  sources: {
    kw: { name: '酷我(超集)', type: 'music', actions: ['musicUrl'], qualitys: ['128k', 'hires', '320k', 'future'] },
  },
})
