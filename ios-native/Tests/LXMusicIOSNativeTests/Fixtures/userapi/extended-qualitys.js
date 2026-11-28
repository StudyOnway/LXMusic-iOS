/**
 * @name 扩档声明
 * @description T5 AC-017 fixture：声明官方四档 + hires/atmos/atmos_plus/master 与表外未知档，锁定透传表交集行为
 * @version 1.0.0
 * @author LXMusic-iOS
 * @homepage https://fixture.example
 */
const { send, EVENT_NAMES } = globalThis.lx

send(EVENT_NAMES.inited, {
  sources: {
    kw: { type: 'music', actions: ['musicUrl', 'lyric'], qualitys: ['128k', '320k', 'flac', 'flac24bit', 'hires', 'atmos', 'atmos_plus', 'master', 'hires_x', 'super_audio'] },
    wy: { type: 'music', actions: ['musicUrl'], qualitys: ['master', '320k', 'lossless'] },
    tx: { type: 'music', actions: ['musicUrl', 'lyric'], qualitys: ['flac24bit'] },
    am: { type: 'music', actions: ['musicUrl', 'lyric', 'unknown'], qualitys: ['320k', 'flac', 'hires', 'future-quality'] },
  },
}).catch(err => console.log('inited rejected:', err.message))
