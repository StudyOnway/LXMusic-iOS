/*!
 * @name 冒烟坏声明源
 * @description T4 fixture：init 声明缺 actions，preload handleInit 应捕获并 init status=false
 * @version 0.1.0
 * @author lxmusic-ios
 */
'use strict'
const { EVENT_NAMES, send } = globalThis.lx
send(EVENT_NAMES.inited, {
  sources: {
    kw: { name: '酷我(坏)', type: 'music', qualitys: ['128k'] },
  },
})
