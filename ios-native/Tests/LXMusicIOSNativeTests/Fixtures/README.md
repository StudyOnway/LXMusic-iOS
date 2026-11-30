# Generated playback fixtures

`userapi/ceru-v1*` are original synthetic plugin contract fixtures. They cover exports, request/response bridging, update notices, unsupported operations and load failures; no user scripts, credentials or music are included.

Original synthesized 440 Hz, 0.2 second test tones generated for this repository; no recorded music.

- tone-24bit.flac: ffmpeg sine, 96000 Hz, stereo, FLAC s32 encoder input / 24 bits per sample. PyAV confirms nonzero low eight significant bits.
- tone.m4a: 44100 Hz mono AAC at 128k.
- tone-32bit.wav: 48000 Hz signed32PCM; kept byte-for-byte instead of normalizing through Float32.
- tone.mp3: 44100 Hz mono MP3 at 128k.

These are test target resources only; production app does not bundle them. Linux tests verify sniffing/staging/cleanup. Apple-only branches in MusicPlaybackPreparationTests additionally decode and compare PCM samples, frame count, sample rate and channels. Those Apple decoder assertions require an Apple test host; do not report them as executed by Linux tests.

## Synthetic lyric fixtures

`karaoke/` contains original synthetic Chinese text, with no commercial lyrics.
QQ fixture: UTF-8 XML, Python zlib compression, zero padding to 8-byte blocks,
then encryption using the original MIT QQMusicDecoder `DESHelper.cs` at commit
`0e1494194523dd885405812a91ee9b9702bfb30c` (EDE, key from its `Decrypter.cs`).
Kugou fixture: UTF-8 KRC text, zlib compression, cyclic protocol XOR and `krc1` prefix.
The fixed DES vector in `KaraokeLyricsTests.swift` independently encrypts bytes 0...15
with that original C# implementation; it is not computed by the C code under test.

`kugou-krc-translated-*` adds a synthetic `[language:]` translation track to the
KRC fixture. Its encrypted counterpart uses the same zlib/XOR/`krc1` format and
tests decryption plus translation extraction without requesting a live service.

## Incremental fMP4 playback fixture

`tone-fragmented.m4a` is an original synthesized 440 Hz, eight-second mono tone,
AAC 44.1 kHz at 64 kbit/s, generated with:

```sh
ffmpeg -f lavfi -i sine=frequency=440:sample_rate=44100:duration=8 -c:a aac -b:a 64k -movflags empty_moov+default_base_moof+frag_keyframe -frag_duration 8000000 -f mp4 tone-fragmented.m4a
```

The first fragment spans about eight seconds. The Apple-only native playback test
withholds three quarters of its mdat to test player-clock progress before the
fragment is complete. That assertion requires an Apple test host; Linux tests and
ffprobe validation do not execute AVFoundation or measure acoustic output.
