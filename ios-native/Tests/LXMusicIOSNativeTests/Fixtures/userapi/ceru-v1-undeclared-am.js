/* @name Ceru v1 undeclared am fixture */
const { request } = cerumusic
const pluginInfo = { name: 'Fixture', version: '1.0' }
const sources = {
  kw: { name: 'Kuwo', qualitys: ['320k', 'flac'] },
  git: { name: 'Git', qualitys: ['320k'] },
}
async function musicUrl(source, musicInfo, quality) {
  const response = await request('https://fixture.example/' + musicInfo.songmid, {
    method: 'POST', body: JSON.stringify({ source, musicId: musicInfo.songmid, quality }),
    headers: { 'Content-Type': 'application/json', 'X-API-Key': 'fixture-only' }, timeout: 15000,
  })
  if (response.body.code !== 200) throw new Error(response.body.message)
  return response.body.url
}
module.exports = { pluginInfo, sources, musicUrl }
