// EasyScanner's engine for the iOS app: the C side of android/core/ios/src/lib.rs.
// Every call for one engine comes from one thread at a time. A string that comes
// back, `error` included, is given to es_string_free.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct EsEngine EsEngine;

/// One 4:2:0 frame. The chroma planes share a stride; uv_pixel_stride is 2 when interleaved.
typedef struct EsFrame {
    size_t width, height;
    const uint8_t *_Nullable y;
    size_t y_len, y_stride;
    const uint8_t *_Nullable u;
    size_t u_len;
    const uint8_t *_Nullable v;
    size_t v_len, uv_stride, uv_pixel_stride;
    int64_t timestamp_ns;
    /// Each -1 when the camera did not report it.
    int64_t exposure_ns, skew_ns, duration_ns;
} EsFrame;

void es_string_free(char *_Nullable s);
EsEngine *_Nullable es_engine_new(const char *_Nonnull dir, char *_Nullable *_Nullable error);
void es_engine_free(EsEngine *_Nullable e);
bool es_engine_configure(EsEngine *_Nonnull e, const char *_Nonnull json, char *_Nullable *_Nullable error);
char *_Nullable es_engine_command(EsEngine *_Nonnull e, int32_t code, const char *_Nonnull arg, char *_Nullable *_Nullable error);
char *_Nullable es_engine_messages(EsEngine *_Nonnull e, char *_Nullable *_Nullable error);
/// kind: 1 gyroscope (rad/s), 2 accelerometer (m/s^2). ts: n values in ns; xyz: 3n floats.
void es_engine_imu(EsEngine *_Nonnull e, int32_t kind, const int64_t *_Nonnull ts, const float *_Nonnull xyz, size_t n);
/// The number of floats written, -needed when out is too small, 0 on an error.
int64_t es_engine_process(EsEngine *_Nonnull e, const EsFrame *_Nonnull f, float *_Nullable out, size_t cap, char *_Nullable *_Nullable error);

#ifdef __cplusplus
}
#endif
