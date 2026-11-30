#ifndef LX_TEMARI_H
#define LX_TEMARI_H
#include <stddef.h>
#include <stdint.h>

void *lx_temari_create(const uint8_t *json, size_t length);
size_t lx_temari_decrypt(const void *handle, const uint8_t *sample, size_t length,
                        uint8_t *output, size_t capacity);
void lx_temari_destroy(void *handle);

/* Streaming decryptor: plaintexts are returned in submission order.
 * lx_temari_stream_next blocks until the next plaintext or stream close;
 * it returns the number of bytes written (0 once closed and drained). */
void *lx_temari_stream_create(const void *handle, size_t batch);
void lx_temari_stream_submit(void *stream, const uint8_t *sample, size_t length);
size_t lx_temari_stream_next(void *stream, uint8_t *output, size_t capacity);
void lx_temari_stream_finish(void *stream);
void lx_temari_stream_destroy(void *stream);

/* Parallel batch: decrypts count samples at offsets given by the prefix sum
 * of lengths into one output buffer; returns total bytes written, 0 on error. */
size_t lx_temari_decrypt_samples_par(const void *handle, const uint8_t *const *samples,
                                     const size_t *lengths, size_t count, uint8_t *output);
#endif
