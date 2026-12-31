#include "ort_shim.h"

#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <onnxruntime_c_api.h>

#define YUNET_SIZE 640
#define MBF_SIZE 112
#define EMB_DIM 512

struct ErhaiOrtEngine {
    const OrtApi *ort;
    OrtEnv *env;
    OrtSession *yunet_sess;
    OrtSession *mbf_sess;
    OrtMemoryInfo *mem_info;
    char *yunet_in_name;
    char *yunet_out_names[12];
    size_t yunet_out_count;
    char *mbf_in_name;
    char *mbf_out_name;
    float *yunet_buf;   /* 1 * 3 * 640 * 640 BGR float [0..255] */
    float *mbf_buf;     /* 1 * 3 * 112 * 112 RGB float [-1..1] */
    pthread_mutex_t mu;
};

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static inline float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

/* BT.709 video-range YCbCr -> RGB [0..255] */
static inline void ycbcr_to_rgb(uint8_t yv, uint8_t cb, uint8_t cr, float *r, float *g, float *b) {
    float yf = 1.16438356f * ((float)yv - 16.0f);
    float cbf = (float)cb - 128.0f;
    float crf = (float)cr - 128.0f;
    *r = clampf(yf + 1.79274107f * crf, 0.0f, 255.0f);
    *g = clampf(yf - 0.21324861f * cbf - 0.53290933f * crf, 0.0f, 255.0f);
    *b = clampf(yf + 2.11240179f * cbf, 0.0f, 255.0f);
}

static void set_err(char *buf, size_t len, const char *msg) {
    if (buf && len > 0) {
        snprintf(buf, len, "%s", msg);
    }
}

ErhaiOrtEngine *erhai_ort_create(const char *yunet_path,
                                 const char *mbf_path,
                                 int num_threads,
                                 char *err_buf,
                                 size_t err_len) {
    const OrtApi *ort = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (!ort) {
        set_err(err_buf, err_len, "OrtGetApi returned NULL");
        return NULL;
    }
    ErhaiOrtEngine *eng = calloc(1, sizeof(ErhaiOrtEngine));
    if (!eng) {
        set_err(err_buf, err_len, "out of memory");
        return NULL;
    }
    eng->ort = ort;
    pthread_mutex_init(&eng->mu, NULL);

    OrtStatus *st = ort->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "erhai-face", &eng->env);
    if (st) {
        set_err(err_buf, err_len, ort->GetErrorMessage(st));
        ort->ReleaseStatus(st);
        erhai_ort_destroy(eng);
        return NULL;
    }

    OrtSessionOptions *opts = NULL;
    st = ort->CreateSessionOptions(&opts);
    if (st) goto ort_fail;
    int t = num_threads > 0 ? num_threads : 4;
    st = ort->SetIntraOpNumThreads(opts, t);
    if (st) goto ort_fail;
    st = ort->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL);
    if (st) goto ort_fail;

    st = ort->CreateSession(eng->env, yunet_path, opts, &eng->yunet_sess);
    if (st) goto ort_fail;
    st = ort->CreateSession(eng->env, mbf_path, opts, &eng->mbf_sess);
    if (st) goto ort_fail;
    ort->ReleaseSessionOptions(opts);
    opts = NULL;

    st = ort->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &eng->mem_info);
    if (st) goto ort_fail;

    OrtAllocator *alloc = NULL;
    st = ort->GetAllocatorWithDefaultOptions(&alloc);
    if (st) goto ort_fail;

    st = ort->SessionGetInputName(eng->yunet_sess, 0, alloc, &eng->yunet_in_name);
    if (st) goto ort_fail;
    st = ort->SessionGetOutputCount(eng->yunet_sess, &eng->yunet_out_count);
    if (st) goto ort_fail;
    if (eng->yunet_out_count != 12) {
        set_err(err_buf, err_len, "unexpected YuNet output count (expected 12)");
        erhai_ort_destroy(eng);
        return NULL;
    }
    for (size_t i = 0; i < 12; i++) {
        st = ort->SessionGetOutputName(eng->yunet_sess, i, alloc, &eng->yunet_out_names[i]);
        if (st) goto ort_fail;
    }

    st = ort->SessionGetInputName(eng->mbf_sess, 0, alloc, &eng->mbf_in_name);
    if (st) goto ort_fail;
    st = ort->SessionGetOutputName(eng->mbf_sess, 0, alloc, &eng->mbf_out_name);
    if (st) goto ort_fail;

    eng->yunet_buf = calloc((size_t)3 * YUNET_SIZE * YUNET_SIZE, sizeof(float));
    eng->mbf_buf = calloc((size_t)3 * MBF_SIZE * MBF_SIZE, sizeof(float));
    if (!eng->yunet_buf || !eng->mbf_buf) {
        set_err(err_buf, err_len, "out of memory allocating tensor buffers");
        erhai_ort_destroy(eng);
        return NULL;
    }

    /* Quick warm-up pass so first wake has zero graph allocation lag */
    int64_t yn_dims[4] = {1, 3, YUNET_SIZE, YUNET_SIZE};
    OrtValue *yn_in = NULL;
    if (!ort->CreateTensorWithDataAsOrtValue(eng->mem_info, eng->yunet_buf,
            (size_t)3 * YUNET_SIZE * YUNET_SIZE * sizeof(float), yn_dims, 4,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &yn_in)) {
        const char *in_names[] = {eng->yunet_in_name};
        OrtValue *outs[12] = {0};
        if (!ort->Run(eng->yunet_sess, NULL, in_names, (const OrtValue *const *)&yn_in, 1,
                (const char *const *)eng->yunet_out_names, 12, outs)) {
            for (size_t i = 0; i < 12; i++) if (outs[i]) ort->ReleaseValue(outs[i]);
        }
        ort->ReleaseValue(yn_in);
    }

    int64_t mb_dims[4] = {1, 3, MBF_SIZE, MBF_SIZE};
    OrtValue *mb_in = NULL;
    if (!ort->CreateTensorWithDataAsOrtValue(eng->mem_info, eng->mbf_buf,
            (size_t)3 * MBF_SIZE * MBF_SIZE * sizeof(float), mb_dims, 4,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &mb_in)) {
        const char *in_names[] = {eng->mbf_in_name};
        const char *out_names[] = {eng->mbf_out_name};
        OrtValue *out_v = NULL;
        if (!ort->Run(eng->mbf_sess, NULL, in_names, (const OrtValue *const *)&mb_in, 1,
                out_names, 1, &out_v)) {
            if (out_v) ort->ReleaseValue(out_v);
        }
        ort->ReleaseValue(mb_in);
    }

    return eng;

ort_fail:
    if (st) {
        set_err(err_buf, err_len, ort->GetErrorMessage(st));
        ort->ReleaseStatus(st);
    }
    if (opts) ort->ReleaseSessionOptions(opts);
    erhai_ort_destroy(eng);
    return NULL;
}

void erhai_ort_destroy(ErhaiOrtEngine *eng) {
    if (!eng) return;
    const OrtApi *ort = eng->ort;
    OrtAllocator *alloc = NULL;
    if (ort) (void)ort->GetAllocatorWithDefaultOptions(&alloc);
    if (eng->yunet_in_name && alloc) (void)ort->AllocatorFree(alloc, eng->yunet_in_name);
    for (size_t i = 0; i < 12; i++) {
        if (eng->yunet_out_names[i] && alloc) (void)ort->AllocatorFree(alloc, eng->yunet_out_names[i]);
    }
    if (eng->mbf_in_name && alloc) (void)ort->AllocatorFree(alloc, eng->mbf_in_name);
    if (eng->mbf_out_name && alloc) (void)ort->AllocatorFree(alloc, eng->mbf_out_name);
    if (eng->mem_info) ort->ReleaseMemoryInfo(eng->mem_info);
    if (eng->yunet_sess) ort->ReleaseSession(eng->yunet_sess);
    if (eng->mbf_sess) ort->ReleaseSession(eng->mbf_sess);
    if (eng->env) ort->ReleaseEnv(eng->env);
    free(eng->yunet_buf);
    free(eng->mbf_buf);
    pthread_mutex_destroy(&eng->mu);
    free(eng);
}

/* Closed-form 2D similarity transform (Umeyama 4-DOF: s*R*dst + t = src)
 * maps canonical 112x112 ArcFace destination points -> original image points
 * so we can inverse-sample directly from the full-res camera buffer. */
static int compute_dst_to_src_similarity(const float src_pts[10], float *a, float *b, float *tx, float *ty) {
    /* Canonical InsightFace ArcFace 112x112 5-point template:
     * viewer's left eye, viewer's right eye, nose tip, left mouth, right mouth */
    static const float dst[5][2] = {
        {38.2946f, 51.6963f},
        {73.5318f, 51.5014f},
        {56.0252f, 71.7366f},
        {41.5493f, 92.3655f},
        {70.7299f, 92.2041f}
    };

    float dm_x = 0, dm_y = 0, sm_x = 0, sm_y = 0;
    for (int i = 0; i < 5; i++) {
        dm_x += dst[i][0]; dm_y += dst[i][1];
        sm_x += src_pts[2 * i]; sm_y += src_pts[2 * i + 1];
    }
    dm_x /= 5.0f; dm_y /= 5.0f;
    sm_x /= 5.0f; sm_y /= 5.0f;

    float num_a = 0, num_b = 0, den = 0;
    for (int i = 0; i < 5; i++) {
        float dx = dst[i][0] - dm_x;
        float dy = dst[i][1] - dm_y;
        float sx = src_pts[2 * i] - sm_x;
        float sy = src_pts[2 * i + 1] - sm_y;
        num_a += dx * sx + dy * sy;
        num_b += dx * sy - dy * sx;
        den += dx * dx + dy * dy;
    }
    if (den < 1e-6f) return 0;
    *a = num_a / den;
    *b = num_b / den;
    *tx = sm_x - (*a * dm_x - *b * dm_y);
    *ty = sm_y - (*b * dm_x + *a * dm_y);
    return 1;
}

static int run_yunet_best_face(ErhaiOrtEngine *eng, float scale, int orig_w, int orig_h,
                               float score_thr, ErhaiOrtResult *out) {
    const OrtApi *ort = eng->ort;
    int64_t dims[4] = {1, 3, YUNET_SIZE, YUNET_SIZE};
    OrtValue *in_val = NULL;
    OrtStatus *st = ort->CreateTensorWithDataAsOrtValue(
        eng->mem_info, eng->yunet_buf, (size_t)3 * YUNET_SIZE * YUNET_SIZE * sizeof(float),
        dims, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    const char *in_names[] = {eng->yunet_in_name};
    OrtValue *outs[12] = {0};
    st = ort->Run(eng->yunet_sess, NULL, in_names, (const OrtValue *const *)&in_val, 1,
                  (const char *const *)eng->yunet_out_names, 12, outs);
    ort->ReleaseValue(in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    static const int strides[3] = {8, 16, 32};
    float best_metric = 0.0f;
    int found = 0;

    for (int s = 0; s < 3; s++) {
        int stride = strides[s];
        int grid = YUNET_SIZE / stride;
        float *cls_p = NULL, *obj_p = NULL, *bbox_p = NULL, *kps_p = NULL;
        ort->GetTensorMutableData(outs[s], (void **)&cls_p);
        ort->GetTensorMutableData(outs[s + 3], (void **)&obj_p);
        ort->GetTensorMutableData(outs[s + 6], (void **)&bbox_p);
        ort->GetTensorMutableData(outs[s + 9], (void **)&kps_p);

        for (int r = 0; r < grid; r++) {
            for (int c = 0; c < grid; c++) {
                int idx = r * grid + c;
                float cls = clampf(cls_p[idx], 0.0f, 1.0f);
                float obj = clampf(obj_p[idx], 0.0f, 1.0f);
                float score = sqrtf(cls * obj);
                if (score < score_thr) continue;

                const float *bb = bbox_p + idx * 4;
                float cx = ((float)c + bb[0]) * (float)stride;
                float cy = ((float)r + bb[1]) * (float)stride;
                float bw = expf(bb[2]) * (float)stride;
                float bh = expf(bb[3]) * (float)stride;
                float area = bw * bh;
                /* Prefer largest confident face (matches tablet single-user unlock) */
                float metric = area * score;
                if (metric > best_metric) {
                    best_metric = metric;
                    found = 1;
                    out->found = 1;
                    out->score = score;
                    float ox = (cx - bw * 0.5f) / scale;
                    float oy = (cy - bh * 0.5f) / scale;
                    float ow = bw / scale;
                    float oh = bh / scale;
                    out->x = ox / (float)orig_w;
                    out->y = oy / (float)orig_h;
                    out->w = ow / (float)orig_w;
                    out->h = oh / (float)orig_h;
                    const float *kp = kps_p + idx * 10;
                    for (int k = 0; k < 5; k++) {
                        out->kps[2 * k]     = ((float)c + kp[2 * k])     * (float)stride / scale;
                        out->kps[2 * k + 1] = ((float)r + kp[2 * k + 1]) * (float)stride / scale;
                    }
                }
            }
        }
    }

    for (size_t i = 0; i < 12; i++) {
        if (outs[i]) ort->ReleaseValue(outs[i]);
    }
    return found ? 1 : 0;
}

static int run_mbf_embedding(ErhaiOrtEngine *eng, float out_emb[EMB_DIM]) {
    const OrtApi *ort = eng->ort;
    int64_t dims[4] = {1, 3, MBF_SIZE, MBF_SIZE};
    OrtValue *in_val = NULL;
    OrtStatus *st = ort->CreateTensorWithDataAsOrtValue(
        eng->mem_info, eng->mbf_buf, (size_t)3 * MBF_SIZE * MBF_SIZE * sizeof(float),
        dims, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    const char *in_names[] = {eng->mbf_in_name};
    const char *out_names[] = {eng->mbf_out_name};
    OrtValue *out_val = NULL;
    st = ort->Run(eng->mbf_sess, NULL, in_names, (const OrtValue *const *)&in_val, 1, out_names, 1, &out_val);
    ort->ReleaseValue(in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    float *raw = NULL;
    st = ort->GetTensorMutableData(out_val, (void **)&raw);
    if (st || !raw) {
        if (st) ort->ReleaseStatus(st);
        ort->ReleaseValue(out_val);
        return -1;
    }

    float sum_sq = 0.0f;
    for (int i = 0; i < EMB_DIM; i++) {
        out_emb[i] = raw[i];
        sum_sq += raw[i] * raw[i];
    }
    ort->ReleaseValue(out_val);

    float norm = sqrtf(sum_sq);
    if (norm > 1e-6f) {
        float inv = 1.0f / norm;
        for (int i = 0; i < EMB_DIM; i++) out_emb[i] *= inv;
    }
    return 0;
}

int erhai_ort_extract_nv12(ErhaiOrtEngine *eng,
                           const uint8_t *y_plane, int y_stride,
                           const uint8_t *uv_plane, int uv_stride,
                           int width, int height,
                           float score_threshold,
                           ErhaiOrtResult *out) {
    if (!eng || !y_plane || !uv_plane || !out || width <= 0 || height <= 0) return -1;
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&eng->mu);

    double t0 = now_ms();
    float scale_x = (float)YUNET_SIZE / (float)width;
    float scale_y = (float)YUNET_SIZE / (float)height;
    float scale = scale_x < scale_y ? scale_x : scale_y;
    int dst_w = (int)lrintf((float)width * scale);
    int dst_h = (int)lrintf((float)height * scale);
    if (dst_w > YUNET_SIZE) dst_w = YUNET_SIZE;
    if (dst_h > YUNET_SIZE) dst_h = YUNET_SIZE;

    size_t plane_sz = (size_t)YUNET_SIZE * YUNET_SIZE;
    memset(eng->yunet_buf, 0, plane_sz * 3 * sizeof(float));
    float *ch_b = eng->yunet_buf;
    float *ch_g = eng->yunet_buf + plane_sz;
    float *ch_r = eng->yunet_buf + plane_sz * 2;

    float inv_scale = 1.0f / scale;
    for (int dy = 0; dy < dst_h; dy++) {
        int sy = (int)((float)dy * inv_scale);
        if (sy >= height) sy = height - 1;
        const uint8_t *y_row = y_plane + (size_t)sy * y_stride;
        const uint8_t *uv_row = uv_plane + (size_t)(sy >> 1) * uv_stride;
        size_t row_off = (size_t)dy * YUNET_SIZE;
        for (int dx = 0; dx < dst_w; dx++) {
            int sx = (int)((float)dx * inv_scale);
            if (sx >= width) sx = width - 1;
            int uvx = (sx >> 1) << 1;
            float r, g, b;
            ycbcr_to_rgb(y_row[sx], uv_row[uvx], uv_row[uvx + 1], &r, &g, &b);
            ch_b[row_off + dx] = b;
            ch_g[row_off + dx] = g;
            ch_r[row_off + dx] = r;
        }
    }

    int det = run_yunet_best_face(eng, scale, width, height, score_threshold, out);
    double t1 = now_ms();
    out->det_ms = (int)(t1 - t0);
    if (det <= 0) {
        pthread_mutex_unlock(&eng->mu);
        return det;
    }

    float a, b, tx, ty;
    if (!compute_dst_to_src_similarity(out->kps, &a, &b, &tx, &ty)) {
        out->found = 0;
        pthread_mutex_unlock(&eng->mu);
        return 0;
    }

    /* Sample aligned 112x112 RGB normalized [-1..1] directly from NV12 Y/UV planes */
    size_t mp = (size_t)MBF_SIZE * MBF_SIZE;
    float *mr = eng->mbf_buf;
    float *mg = eng->mbf_buf + mp;
    float *mb = eng->mbf_buf + mp * 2;
    double sum_lum = 0.0;

    for (int dy = 0; dy < MBF_SIZE; dy++) {
        size_t roff = (size_t)dy * MBF_SIZE;
        for (int dx = 0; dx < MBF_SIZE; dx++) {
            float fx = a * (float)dx - b * (float)dy + tx;
            float fy = b * (float)dx + a * (float)dy + ty;
            int ix = (int)floorf(fx);
            int iy = (int)floorf(fy);
            if (ix < 0 || iy < 0 || ix >= width || iy >= height) {
                mr[roff + dx] = -1.0f;
                mg[roff + dx] = -1.0f;
                mb[roff + dx] = -1.0f;
                continue;
            }
            int ix1 = ix + 1 < width ? ix + 1 : ix;
            int iy1 = iy + 1 < height ? iy + 1 : iy;
            float wx = fx - (float)ix;
            float wy = fy - (float)iy;
            /* Bilinear luma */
            float y00 = y_plane[(size_t)iy * y_stride + ix];
            float y01 = y_plane[(size_t)iy * y_stride + ix1];
            float y10 = y_plane[(size_t)iy1 * y_stride + ix];
            float y11 = y_plane[(size_t)iy1 * y_stride + ix1];
            float yv = (y00 * (1.0f - wx) + y01 * wx) * (1.0f - wy)
                     + (y10 * (1.0f - wx) + y11 * wx) * wy;
            int uvx = (ix >> 1) << 1;
            const uint8_t *uvr = uv_plane + (size_t)(iy >> 1) * uv_stride;
            float r, g, bl;
            ycbcr_to_rgb((uint8_t)clampf(yv, 0.0f, 255.0f), uvr[uvx], uvr[uvx + 1], &r, &g, &bl);
            sum_lum += (0.299 * r + 0.587 * g + 0.114 * bl) / 255.0;
            mr[roff + dx] = (r - 127.5f) / 127.5f;
            mg[roff + dx] = (g - 127.5f) / 127.5f;
            mb[roff + dx] = (bl - 127.5f) / 127.5f;
        }
    }
    out->brightness = (float)(sum_lum / (double)mp);

    int rc = run_mbf_embedding(eng, out->embedding);
    out->emb_ms = (int)(now_ms() - t1);
    pthread_mutex_unlock(&eng->mu);
    return rc == 0 ? 1 : -1;
}

int erhai_ort_extract_rgba(ErhaiOrtEngine *eng,
                           const uint8_t *rgba, int stride,
                           int width, int height,
                           float score_threshold,
                           ErhaiOrtResult *out) {
    if (!eng || !rgba || !out || width <= 0 || height <= 0) return -1;
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&eng->mu);

    double t0 = now_ms();
    float scale_x = (float)YUNET_SIZE / (float)width;
    float scale_y = (float)YUNET_SIZE / (float)height;
    float scale = scale_x < scale_y ? scale_x : scale_y;
    int dst_w = (int)lrintf((float)width * scale);
    int dst_h = (int)lrintf((float)height * scale);
    if (dst_w > YUNET_SIZE) dst_w = YUNET_SIZE;
    if (dst_h > YUNET_SIZE) dst_h = YUNET_SIZE;

    size_t plane_sz = (size_t)YUNET_SIZE * YUNET_SIZE;
    memset(eng->yunet_buf, 0, plane_sz * 3 * sizeof(float));
    float *ch_b = eng->yunet_buf;
    float *ch_g = eng->yunet_buf + plane_sz;
    float *ch_r = eng->yunet_buf + plane_sz * 2;

    float inv_scale = 1.0f / scale;
    for (int dy = 0; dy < dst_h; dy++) {
        int sy = (int)((float)dy * inv_scale);
        if (sy >= height) sy = height - 1;
        const uint8_t *row = rgba + (size_t)sy * stride;
        size_t roff = (size_t)dy * YUNET_SIZE;
        for (int dx = 0; dx < dst_w; dx++) {
            int sx = (int)((float)dx * inv_scale);
            if (sx >= width) sx = width - 1;
            const uint8_t *p = row + sx * 4;
            ch_r[roff + dx] = (float)p[0];
            ch_g[roff + dx] = (float)p[1];
            ch_b[roff + dx] = (float)p[2];
        }
    }

    int det = run_yunet_best_face(eng, scale, width, height, score_threshold, out);
    double t1 = now_ms();
    out->det_ms = (int)(t1 - t0);
    if (det <= 0) {
        pthread_mutex_unlock(&eng->mu);
        return det;
    }

    float a, b, tx, ty;
    if (!compute_dst_to_src_similarity(out->kps, &a, &b, &tx, &ty)) {
        out->found = 0;
        pthread_mutex_unlock(&eng->mu);
        return 0;
    }

    size_t mp = (size_t)MBF_SIZE * MBF_SIZE;
    float *mr = eng->mbf_buf;
    float *mg = eng->mbf_buf + mp;
    float *mb = eng->mbf_buf + mp * 2;
    double sum_lum = 0.0;

    for (int dy = 0; dy < MBF_SIZE; dy++) {
        size_t roff = (size_t)dy * MBF_SIZE;
        for (int dx = 0; dx < MBF_SIZE; dx++) {
            float fx = a * (float)dx - b * (float)dy + tx;
            float fy = b * (float)dx + a * (float)dy + ty;
            int ix = (int)lrintf(fx);
            int iy = (int)lrintf(fy);
            if (ix < 0 || iy < 0 || ix >= width || iy >= height) {
                mr[roff + dx] = -1.0f;
                mg[roff + dx] = -1.0f;
                mb[roff + dx] = -1.0f;
                continue;
            }
            const uint8_t *p = rgba + (size_t)iy * stride + ix * 4;
            float r = (float)p[0], g = (float)p[1], bl = (float)p[2];
            sum_lum += (0.299 * r + 0.587 * g + 0.114 * bl) / 255.0;
            mr[roff + dx] = (r - 127.5f) / 127.5f;
            mg[roff + dx] = (g - 127.5f) / 127.5f;
            mb[roff + dx] = (bl - 127.5f) / 127.5f;
        }
    }
    out->brightness = (float)(sum_lum / (double)mp);

    int rc = run_mbf_embedding(eng, out->embedding);
    out->emb_ms = (int)(now_ms() - t1);
    pthread_mutex_unlock(&eng->mu);
    return rc == 0 ? 1 : -1;
}
