/**
 * @name 未声明 am
 * @description am-script-resolve T1 fixture：LX 形态脚本未声明 am（另声明宿主表外源 git），
 * 锁定 init 后 am 运行时接纳注入（musicUrl + ['320k','flac','hires']）与未声明源不接纳
 * @version 1.0.0
 * @author LXMusic-iOS
 * @homepage https://fixture.example
 */
const { send, EVENT_NAMES } = globalThis.lx

send(EVENT_NAMES.inited, {
  sources: {
    kw: { type: 'music', actions: ['musicUrl', 'lyric'], qualitys: ['128k', '320k', 'flac'] },
    git: { type: 'music', actions: ['musicUrl'], qualitys: ['320k', 'flac', 'hires'] },
  },
}).catch(err => console.log('inited rejected:', err.message))
