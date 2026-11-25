// SPDX-License-Identifier: MIT
// Copyright (c) 2026 LX Music iOS contributors.
#ifndef LX_QQ_MUSIC_DES_H
#define LX_QQ_MUSIC_DES_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Output must hold length bytes; in-place decryption is supported.
// Returns false for null buffers, empty input or a length not divisible by 8.
bool LXQQMusicDecrypt(const uint8_t *input, size_t length, uint8_t *output);
#ifdef __cplusplus
}
#endif
#endif
