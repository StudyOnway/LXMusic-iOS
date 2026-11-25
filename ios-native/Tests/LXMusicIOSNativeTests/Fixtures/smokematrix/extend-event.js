/*!
 * @name 冒烟扩展事件源
 * @description T4 fixture：引用非标准事件 showConfigView（素音形态），运行时未支持应如实记录
 * @version 0.1.0
 * @author lxmusic-ios
 */
'use strict'
const { EVENT_NAMES, on, send } = globalThis.lx
on(EVENT_NAMES.showConfigView, () => { return { title: '配置' } })
on(EVENT_NAMES.request, ({ action }) => {
  if (action === 'musicUrl') return 'https://fixture.example/audio.mp3'
  throw new Error('unsupported action: ' + action)
})
send(EVENT_NAMES.inited, {
  sources: {
    kw: { name: '酷我(扩展)', type: 'music', actions: ['musicUrl'], qualitys: ['128k'] },
  },
})
