#ifndef ERHAI_ORT_SHIM_H
#define ERHAI_ORT_SHIM_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ErhaiOrtEngine ErhaiOrtEngine;

typedef struct {
    int found;              /* 1 if face detected, 0 if noFace */
    float score;            /* YuNet detection confidence */
    float x, y, w, h;       /* normalized [0..1] bbox in original image */
    float kps[10];          /* 5 landmarks (x,y) in original image pixels */
    float brightness;       /* mean luminance [0..1] of aligned 112x112 face */
    float embedding[512];   /* L2-normalized ArcFace MobileFaceNet embedding */
    int det_ms;             /* detection + preprocessing ms */
    int emb_ms;             /* alignment + embedding ms */
} ErhaiOrtResult;

/* Create an ONNX Runtime engine holding YuNet + MobileFaceNet sessions.
 * Returns NULL on failure (writes message into err_buf if provided). */
ErhaiOrtEngine *erhai_ort_create(const char *yunet_path,
                                 const char *mbf_path,
                                 int num_threads,
                                 char *err_buf,
                                 size_t err_len);

void erhai_ort_destroy(ErhaiOrtEngine *eng);

/* Run full detection + 5-point ArcFace alignment + 512-dim embedding directly on
 * native YCbCr 420v (BT.709 video range) bi-planar buffer (zero copy, zero CoreImage). */
int erhai_ort_extract_nv12(ErhaiOrtEngine *eng,
                           const uint8_t *y_plane, int y_stride,
                           const uint8_t *uv_plane, int uv_stride,
                           int width, int height,
                           float score_threshold,
                           ErhaiOrtResult *out);

/* Run full detection + 5-point ArcFace alignment + 512-dim embedding on RGBA8 buffer. */
int erhai_ort_extract_rgba(ErhaiOrtEngine *eng,
                           const uint8_t *rgba, int stride,
                           int width, int height,
                           float score_threshold,
                           ErhaiOrtResult *out);

#ifdef __cplusplus
}
#endif

#endif /* ERHAI_ORT_SHIM_H */
