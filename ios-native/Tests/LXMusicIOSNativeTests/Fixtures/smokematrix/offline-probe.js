/*!
 * @name 冒烟联网取链源
 * @description T4 fixture：musicUrl 先经 lx.request 回查再返回，供离线强探针验证失败形态记录
 * @version 0.1.0
 * @author lxmusic-ios
 */
'use strict'
const { EVENT_NAMES, on, send, request } = globalThis.lx
on(EVENT_NAMES.request, ({ action, info }) => new Promise((resolve, reject) => {
  request('https://fixture.example/resolve?type=' + info.type, { method: 'GET' }, (err, resp) => {
    if (err) return reject(err)
    resolve(resp.body.url)
  })
}))
send(EVENT_NAMES.inited, {
  sources: {
    kw: { name: '酷我(联网)', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k'] },
  },
})
