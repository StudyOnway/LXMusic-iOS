// LXUserApiZlib.h — UserApi 脚本 zlib 桥计算核心（纯 C，Linux host 单测与 Apple 引擎共用）。
// 语义 = 官方桌面版 node zlib.inflate/deflate（带 zlib 头的 zlib 流；deflate 默认压缩级别）。
#ifndef LX_USER_API_ZLIB_H
#define LX_USER_API_ZLIB_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// 成功回 0，并置 *output（malloc 分配，调用方 free）与 *outputLength；
// 失败回非 0（-1 参数/内存，-2 数据损坏，-3 超出输出上限），*output 置 NULL。
int LXUserApiZlibInflate(const uint8_t *input, int64_t inputLength, uint8_t **output, int64_t *outputLength);

// 语义 = node zlib.deflate（默认压缩级别，带 zlib 头流）；成功/失败约定同上。
int LXUserApiZlibDeflate(const uint8_t *input, int64_t inputLength, uint8_t **output, int64_t *outputLength);

#ifdef __cplusplus
}
#endif

#endif // LX_USER_API_ZLIB_H
