/* @name Ceru v1 contract fixture */
const { request, NoticeCenter } = cerumusic
const pluginInfo = { name: 'Fixture', version: '1.0' }
const sources = {
  kw: { name: 'Kuwo', qualitys: ['320k', 'flac'] },
  am: { name: 'Apple', qualitys: ['flac', 'future-quality'] },
  unknown: { name: 'Unknown', qualitys: ['320k'] },
}
async function musicUrl(source, musicInfo, quality) {
  const response = await request('https://fixture.example/' + musicInfo.songmid, {
    method: 'POST', body: JSON.stringify({ source, musicId: musicInfo.songmid, quality }),
    headers: { 'Content-Type': 'application/json', 'X-API-Key': 'fixture-only' }, timeout: 15000,
  })
  if (response.body.code !== 200) {
    NoticeCenter('error', { title: '取链失败', content: response.body.message })
    throw new Error(response.body.message)
  }
  return response.body.url
}
NoticeCenter('update', { title: 'Update', content: 'Fixture update', url: 'https://fixture.example/update' })
request('https://fixture.example/callback', {}, (error, response) => {
  console.log('CALLBACK', error === null && response.body.ok === true)
})
module.exports = { pluginInfo, sources, musicUrl }
