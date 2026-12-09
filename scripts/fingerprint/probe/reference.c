/* SPDX-License-Identifier: MIT */
#define _POSIX_C_SOURCE 200809L
#include "reference.h"
#include "goodix_sift.h"
#include "gxfp5120.h"
#include <fcntl.h>
#include <math.h>
#include <mbedtls/platform_util.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static int cmp_double(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return (x > y) - (x < y);
}

static void report_spectrum(const double *raw, const double *debanded,
                            const char *tag, size_t sample) {
  enum { N = GX_IMG_W * GX_IMG_H };
  double sorted[N];
  unsigned int clip_lo = 0, clip_hi = 0;
  for (size_t i = 0; i < N; i++) {
    sorted[i] = raw[i];
    if (raw[i] <= 16.0)
      clip_lo++;
    if (raw[i] >= 4080.0)
      clip_hi++;
  }
  qsort(sorted, N, sizeof(sorted[0]), cmp_double);
  double mean = 0, var = 0;
  for (size_t i = 0; i < N; i++)
    mean += debanded[i];
  mean /= N;
  for (size_t i = 0; i < N; i++) {
    double d = debanded[i] - mean;
    var += d * d;
  }
  double acx[6] = {0}, acy[6] = {0};
  if (var > 1e-6) {
    for (int lag = 1; lag <= 6; lag++) {
      double sx = 0, sy = 0;
      size_t nx = 0, ny = 0;
      for (int y = 0; y < GX_IMG_H; y++) {
        for (int x = 0; x + lag < GX_IMG_W; x++) {
          sx += (debanded[y * GX_IMG_W + x] - mean) *
                (debanded[y * GX_IMG_W + x + lag] - mean);
          nx++;
        }
      }
      for (int y = 0; y + lag < GX_IMG_H; y++) {
        for (int x = 0; x < GX_IMG_W; x++) {
          sy += (debanded[y * GX_IMG_W + x] - mean) *
                (debanded[(y + lag) * GX_IMG_W + x] - mean);
          ny++;
        }
      }
      acx[lag - 1] = (sx / nx) / (var / N);
      acy[lag - 1] = (sy / ny) / (var / N);
    }
  }
  printf("image_diag%s=%zu,p10:%.0f,p50:%.0f,p90:%.0f,max:%.0f,clip:%u/%u,"
         "dstd:%.1f,acx:%.2f/%.2f/%.2f/%.2f/%.2f/%.2f,"
         "acy:%.2f/%.2f/%.2f/%.2f/%.2f/%.2f\n",
         tag, sample, sorted[N / 10], sorted[N / 2], sorted[(N * 9) / 10],
         sorted[N - 1], clip_lo, clip_hi, sqrt(var / N), acx[0], acx[1], acx[2],
         acx[3], acx[4], acx[5], acy[0], acy[1], acy[2], acy[3], acy[4],
         acy[5]);
  mbedtls_platform_zeroize(sorted, sizeof(sorted));
}

static GxSiftFeatures *extract(const uint16_t pixels[PIXEL_COUNT],
                               const uint16_t *background, size_t sample) {
  double raw[GX_IMG_W * GX_IMG_H], image[GX_IMG_W * GX_IMG_H];
  /* Transpose from wire order and drop the first three marker rows, as in
   * gx_img_decode_content. The shared unpacker has already decoded 12 bits. */
  for (size_t y = 0; y < GX_IMG_H; y++)
    for (size_t x = 0; x < GX_IMG_W; x++) {
      size_t wire = x * PIXEL_WIDTH + y + 3;
      raw[y * GX_IMG_W + x] =
          pixels[wire] - (background ? background[wire] : 0);
      image[y * GX_IMG_W + x] = raw[y * GX_IMG_W + x];
    }

  double min = gx_img_min(image, GX_IMG_W * GX_IMG_H);
  double std = gx_img_std(image, GX_IMG_W * GX_IMG_H);
  gx_img_deband(image, GX_IMG_W, GX_IMG_H);
  report_spectrum(raw, image, background ? "_background" : "", sample);
  mbedtls_platform_zeroize(raw, sizeof(raw));
  int width, height;
  double *upscaled =
      gx_img_upscale(image, GX_IMG_W, GX_IMG_H, GX_UPSCALE, &width, &height);
  GxSiftFeatures *features = gx_sift_extract(upscaled, width, height);
  unsigned int keypoints = features ? gx_sift_keypoints(features) : 0;
  printf("reference%s_sample=%zu,min:%.0f,std:%.1f,keypoints:%u\n",
         background ? "_background" : "", sample, min, std, keypoints);
  mbedtls_platform_zeroize(upscaled, (size_t)width * height * sizeof(double));
  mbedtls_platform_zeroize(image, sizeof(image));
  g_free(upscaled);
  return features;
}

void compare_reference(const uint16_t (*images)[PIXEL_COUNT], size_t count,
                       const uint16_t *background) {
  GxSiftFeatures **features = g_new0(GxSiftFeatures *, count);
  int same_min = G_MAXINT, different_max = 0;

  for (size_t i = 0; i < count; i++)
    features[i] = extract(images[i], background, i + 1);

  for (size_t i = 0; i < count; i++) {
    for (size_t j = i + 1; j < count; j++) {
      bool same = i % 2 == j % 2;
      int score = gx_sift_match(features[i], features[j]);
      int overlap, zncc;
      bool aligned = gx_sift_pixel_overlap_metrics(features[i], features[j],
                                                   NULL, &overlap, &zncc, NULL);
      if (same)
        same_min = MIN(same_min, score);
      else
        different_max = MAX(different_max, score);
      printf("reference%s_pair=%s,%zu,%zu,score:%d,aligned:%d,overlap:%d,zncc_"
             "milli:%d\n",
             background ? "_background" : "", same ? "same" : "different",
             i + 1, j + 1, score, aligned, overlap, zncc);
    }
  }

  printf("reference%s_range=same_min:%d,different_max:%d,gap:%d\n",
         background ? "_background" : "", same_min, different_max,
         same_min - different_max);
  for (size_t i = 0; i < count; i++)
    if (features[i])
      gx_sift_free(features[i]);
  g_free(features);
}

static int write_pgm(const char *name, const double *img, int w, int h) {
  size_t n = (size_t)w * (size_t)h;
  double *sorted = g_memdup2(img, n * sizeof(double));
  qsort(sorted, n, sizeof(double), cmp_double);
  double lo = sorted[n / 100], hi = sorted[(n * 99) / 100];
  double scale = hi > lo + 1e-6 ? 255.0 / (hi - lo) : 0.0;
  int fd = open(name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                0600);
  if (fd < 0) {
    g_free(sorted);
    return -1;
  }
  FILE *f = fdopen(fd, "wb");
  if (!f) {
    close(fd);
    g_free(sorted);
    return -1;
  }
  fprintf(f, "P5\n%d %d\n255\n", w, h);
  for (size_t i = 0; i < n; i++) {
    double v = (img[i] - lo) * scale;
    uint8_t b = v <= 0.0 ? 0 : v >= 255.0 ? 255 : (uint8_t)lround(v);
    fputc(b, f);
  }
  int ret = fclose(f) == 0 ? 0 : -1;
  mbedtls_platform_zeroize(sorted, n * sizeof(double));
  g_free(sorted);
  return ret;
}

int save_preview_pgms(const uint16_t touched[PIXEL_COUNT],
                      const uint16_t untouched[PIXEL_COUNT]) {
  enum { N = GX_IMG_W * GX_IMG_H };
  double raw[N], deb[N], bg[N];
  for (size_t y = 0; y < GX_IMG_H; y++)
    for (size_t x = 0; x < GX_IMG_W; x++) {
      size_t wire = x * PIXEL_WIDTH + y + 3;
      raw[y * GX_IMG_W + x] = touched[wire];
      deb[y * GX_IMG_W + x] = touched[wire];
      bg[y * GX_IMG_W + x] = (double)touched[wire] - (double)untouched[wire];
    }
  gx_img_deband(deb, GX_IMG_W, GX_IMG_H);
  gx_img_deband(bg, GX_IMG_W, GX_IMG_H);
  report_spectrum(raw, deb, "_preview_raw", 1);
  report_spectrum(raw, bg, "_preview_bg", 1);
  int ret = write_pgm("touched-raw.pgm", raw, GX_IMG_W, GX_IMG_H) == 0 &&
                    write_pgm("touched-debanded.pgm", deb, GX_IMG_W,
                              GX_IMG_H) == 0 &&
                    write_pgm("touched-bgsub-debanded.pgm", bg, GX_IMG_W,
                              GX_IMG_H) == 0
                ? 0
                : -1;
  mbedtls_platform_zeroize(raw, sizeof(raw));
  mbedtls_platform_zeroize(deb, sizeof(deb));
  mbedtls_platform_zeroize(bg, sizeof(bg));
  return ret;
}
