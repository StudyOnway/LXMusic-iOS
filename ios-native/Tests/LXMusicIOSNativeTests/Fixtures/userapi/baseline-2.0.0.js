/**
 * @name 官方基线 2.0.0
 * @description 官方自定义源规范（桌面/移动 2.0.0 API 面）编写的基线脚本，事件快照锁定 BR-007（只增不改）
 * @version 1.0.0
 * @author LXMusic-iOS
 * @homepage https://fixture.example
 */
const { on, send, request, utils, EVENT_NAMES, currentScriptInfo, version, env } = globalThis.lx

console.log('api', version, env, currentScriptInfo.name)

send(EVENT_NAMES.inited, {
  sources: { kw: { type: 'music', actions: ['musicUrl', 'lyric'], qualitys: ['128k', '320k'] } },
})

on(EVENT_NAMES.request, async ({ source, action, info }) => {
  if (action === 'musicUrl') {
    const sign = utils.crypto.md5(info.musicInfo.songmid + currentScriptInfo.version)
    return await new Promise((resolve, reject) => {
      request('https://fixture.example/api', {
        method: 'post',
        timeout: 5000,
        headers: { 'User-Agent': 'baseline/1.0', Accept: 'application/json' },
        body: utils.buffer.bufToString(utils.buffer.from(sign + '|' + source), 'utf8'),
      }, (err, resp, body) => { err ? reject(err) : resolve('https://media.example/track/' + resp.statusCode) })
    })
  }
  if (action === 'lyric') return { lyric: '[00:01]baseline', tlyric: null }
})

send(EVENT_NAMES.updateAlert, { log: '基线更新日志\n第二行', updateUrl: 'https://fixture.example/update' })
  .catch(err => console.log('updateAlert rejected:', err.message))
send(EVENT_NAMES.updateAlert, { log: '第二次' })
  .catch(err => console.log('updateAlert again rejected:', err.message))
