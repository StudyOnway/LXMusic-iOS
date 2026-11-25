/*!
 * @name 冒烟基础源
 * @description T4 冒烟矩阵基础 fixture：标准声明 + musicUrl 应答
 * @version 1.0.0
 * @author lxmusic-ios
 * @homepage https://fixture.example/smoke
 */
'use strict'
const { EVENT_NAMES, on, send } = globalThis.lx
on(EVENT_NAMES.request, ({ action, info }) => {
  if (action === 'musicUrl') return 'https://fixture.example/audio/' + info.type + '.mp3'
  throw new Error('unsupported action: ' + action)
})
send(EVENT_NAMES.inited, {
  sources: {
    kw: { name: '酷我(冒烟)', type: 'music', actions: ['musicUrl', 'lyric'], qualitys: ['128k', '320k'] },
  },
})
