/* SPDX-License-Identifier: MIT */
#ifndef GXFP_COMPARE_H
#define GXFP_COMPARE_H
#include "image.h"
#include <math.h>

enum { PIXEL_WIDTH = 64, PIXEL_HEIGHT = 80, PIXEL_COUNT = 5120 };

static inline void unpack_pixels(const uint8_t *image, uint16_t *pixels) {
  for (size_t i = 0; i < PIXEL_COUNT; i += 4, image += 6) {
    pixels[i] = (image[0] & 15u) << 8 | image[1];
    pixels[i + 1] = (unsigned int)image[3] << 4 | image[0] >> 4;
    pixels[i + 2] = (image[5] & 15u) << 8 | image[2];
    pixels[i + 3] = (unsigned int)image[4] << 4 | image[5] >> 4;
  }
}

/* Exploratory only: compare horizontal gradients in a fixed central crop,
 * allowing small translations. No threshold, rotation model, or login use. */
/* Remove additive row and column offsets without clipping the residual. */
static inline void remove_bands(uint16_t *pixels) {
  int rows[PIXEL_HEIGHT] = {0}, cols[PIXEL_WIDTH] = {0}, total = 0;
  for (int y = 0; y < PIXEL_HEIGHT; y++) {
    for (int x = 0; x < PIXEL_WIDTH; x++) {
      int p = pixels[y * PIXEL_WIDTH + x];
      rows[y] += p;
      cols[x] += p;
      total += p;
    }
  }
  for (int y = 0; y < PIXEL_HEIGHT; y++)
    for (int x = 0; x < PIXEL_WIDTH; x++)
      pixels[y * PIXEL_WIDTH + x] =
          8192 + pixels[y * PIXEL_WIDTH + x] - rows[y] / PIXEL_WIDTH -
          cols[x] / PIXEL_HEIGHT + total / PIXEL_COUNT;
}

static inline double compare_pixels(const uint16_t *a, const uint16_t *b) {
  double best = -1;
  for (int dy = -6; dy <= 6; dy++) {
    for (int dx = -6; dx <= 6; dx++) {
      int64_t aa = 0, bb = 0, ab = 0;
      for (int y = 12; y < PIXEL_HEIGHT - 12; y++) {
        for (int x = 12; x < PIXEL_WIDTH - 12; x++) {
          int i = y * PIXEL_WIDTH + x, j = i + dy * PIXEL_WIDTH + dx;
          int u = a[i + 1] - a[i], v = b[j + 1] - b[j];
          aa += u * u;
          bb += v * v;
          ab += u * v;
        }
      }
      if (aa && bb) {
        double score = ab / sqrt((double)aa * bb);
        if (score > best)
          best = score;
      }
    }
  }
  return best;
}
#endif
