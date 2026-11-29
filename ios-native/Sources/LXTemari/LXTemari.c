#include "LXTemari.h"

extern void *tmpl_from_json(const char *, size_t);
extern size_t decrypt_sample_ffi(const void *, const uint8_t *, size_t, uint8_t *);
extern void tmpl_destroy(void *);

void *lx_temari_create(const uint8_t *json, size_t length) {
    if (!json || !length || length > 1024 * 1024) return NULL;
    return tmpl_from_json((const char *)json, length);
}

size_t lx_temari_decrypt(const void *handle, const uint8_t *sample, size_t length,
                        uint8_t *output, size_t capacity) {
    if (!handle || !sample || !output || !length || length > capacity ||
        length > 31 * 1024 * 1024) return 0;
    return decrypt_sample_ffi(handle, sample, length, output);
}

void lx_temari_destroy(void *handle) {
    if (handle) tmpl_destroy(handle);
}
