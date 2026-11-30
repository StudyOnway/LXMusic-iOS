#include "LXTemari.h"

extern void *tmpl_from_json(const char *, size_t);
extern size_t decrypt_sample_ffi(const void *, const uint8_t *, size_t, uint8_t *);
extern void tmpl_destroy(void *);
extern void *stream_new(const void *, size_t);
extern void stream_submit(const void *, const uint8_t *, size_t);
extern size_t stream_next(const void *, uint8_t *, size_t);
extern void stream_finish(const void *);
extern void stream_destroy(void *);
extern size_t decrypt_samples_par(const void *, const uint8_t *const *, const size_t *,
                                  size_t, uint8_t *);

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

void *lx_temari_stream_create(const void *handle, size_t batch) {
    if (!handle) return NULL;
    return stream_new(handle, batch);
}

void lx_temari_stream_submit(void *stream, const uint8_t *sample, size_t length) {
    if (!stream || (!sample && length) || length > 31 * 1024 * 1024) return;
    stream_submit(stream, sample, length);
}

size_t lx_temari_stream_next(void *stream, uint8_t *output, size_t capacity) {
    if (!stream || !output) return 0;
    return stream_next(stream, output, capacity);
}

void lx_temari_stream_finish(void *stream) {
    if (stream) stream_finish(stream);
}

void lx_temari_stream_destroy(void *stream) {
    if (stream) stream_destroy(stream);
}

size_t lx_temari_decrypt_samples_par(const void *handle, const uint8_t *const *samples,
                                     const size_t *lengths, size_t count, uint8_t *output) {
    if (!handle || !samples || !lengths || !output || !count) return 0;
    for (size_t i = 0; i < count; i++)
        if (lengths[i] > 31 * 1024 * 1024) return 0;
    return decrypt_samples_par(handle, samples, lengths, count, output);
}
