// LXUserApiZlib.c — UserApi 脚本 zlib 桥计算核心（T1，BR-007 桌面超集）。
// 语义 = 官方桌面版 node zlib.inflate/deflate（带 zlib 头的 zlib 流；deflate 默认压缩级别）。
// 独立纯 C 翻译单元：Linux host swift test 与 Apple 引擎（LXUserApiEngine.mm 桥）共用同一实现。
#include "LXUserApiZlib.h"

#include <stdlib.h>
#include <string.h>
#include <zlib.h>

// inflate 输出上限：防解压炸弹（preload 输入侧已限 1 MiB，64 MiB 输出余量充足；
// 桌面版未设限，超限按失败处理）。deflate 走 compressBound，单缓冲必然写完。
#define LX_ZLIB_MAX_OUTPUT (64LL * 1024 * 1024)
#define LX_ZLIB_CHUNK (64 * 1024)

static int lx_zlib_process(int compressing, const uint8_t *input, int64_t inputLength,
                           uint8_t **output, int64_t *outputLength) {
  *output = NULL;
  *outputLength = 0;
  if (inputLength < 0 || inputLength > INT32_MAX || (input == NULL && inputLength > 0)) return -1;
  z_stream stream;
  memset(&stream, 0, sizeof(stream));
  // windowBits 缺省 = zlib 包裹格式（raw 流需 -15）；deflateInit 缺省级别 = 6（node deflateSync 同值）。
  int status = compressing ? deflateInit(&stream, Z_DEFAULT_COMPRESSION) : inflateInit(&stream);
  if (status != Z_OK) return -1;
  size_t capacity = compressing ? (size_t)compressBound((uLong)inputLength) + 32 : LX_ZLIB_CHUNK;
  uint8_t *buffer = malloc(capacity);
  int result = -1;
  if (buffer != NULL) {
    stream.next_in = (Bytef *)(input != NULL ? input : (const uint8_t *)"");
    stream.avail_in = (uInt)inputLength;
    for (;;) {
      stream.next_out = buffer + stream.total_out;
      stream.avail_out = (uInt)(capacity - stream.total_out);
      status = compressing ? deflate(&stream, Z_FINISH) : inflate(&stream, Z_NO_FLUSH);
      if (status == Z_STREAM_END) {
        result = 0;
        break;
      }
      if (status == Z_OK && stream.avail_out == 0 && !compressing) {
        // 输出满：扩容一倍再续跑（deflate 侧 compressBound 已保证一次写完，不会走到这里）。
        if ((int64_t)capacity >= LX_ZLIB_MAX_OUTPUT) {
          result = -3;
          break;
        }
        uint8_t *grown = realloc(buffer, capacity * 2);
        if (grown == NULL) {
          result = -1;
          break;
        }
        buffer = grown;
        capacity *= 2;
        continue;
      }
      result = -2; // Z_DATA_ERROR/Z_BUF_ERROR（损坏、截断）等
      break;
    }
    if (result == 0) {
      // Uint8Array 接管缓冲后可能长期持有；不保留扩容时多分配的空间。
      uint8_t *compact = realloc(buffer, stream.total_out > 0 ? (size_t)stream.total_out : 1);
      if (compact != NULL) buffer = compact;
      *output = buffer;
      *outputLength = (int64_t)stream.total_out;
    } else {
      free(buffer);
    }
  }
  if (compressing) deflateEnd(&stream);
  else inflateEnd(&stream);
  return result;
}

int LXUserApiZlibInflate(const uint8_t *input, int64_t inputLength, uint8_t **output, int64_t *outputLength) {
  return lx_zlib_process(0, input, inputLength, output, outputLength);
}

int LXUserApiZlibDeflate(const uint8_t *input, int64_t inputLength, uint8_t **output, int64_t *outputLength) {
  return lx_zlib_process(1, input, inputLength, output, outputLength);
}
