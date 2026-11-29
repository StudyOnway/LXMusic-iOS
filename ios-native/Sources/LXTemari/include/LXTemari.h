#ifndef LX_TEMARI_H
#define LX_TEMARI_H
#include <stddef.h>
#include <stdint.h>

void *lx_temari_create(const uint8_t *json, size_t length);
size_t lx_temari_decrypt(const void *handle, const uint8_t *sample, size_t length,
                        uint8_t *output, size_t capacity);
void lx_temari_destroy(void *handle);
#endif
