/* SPDX-License-Identifier: MIT */
#include "reference.h"
#include "goodix_sift.h"
#include "gxfp5120.h"
#include <mbedtls/platform_util.h>
#include <stdio.h>

static GxSiftFeatures *extract(const uint16_t pixels[PIXEL_COUNT],
                               const uint16_t *background, size_t sample) {
  double image[GX_IMG_W * GX_IMG_H];
  /* Transpose from wire order and drop the first three marker rows, as in
   * gx_img_decode_content. The shared unpacker has already decoded 12 bits. */
  for (size_t y = 0; y < GX_IMG_H; y++)
    for (size_t x = 0; x < GX_IMG_W; x++) {
      size_t wire = x * PIXEL_WIDTH + y + 3;
      image[y * GX_IMG_W + x] =
          pixels[wire] - (background ? background[wire] : 0);
    }

  double min = gx_img_min(image, GX_IMG_W * GX_IMG_H);
  double std = gx_img_std(image, GX_IMG_W * GX_IMG_H);
  gx_img_deband(image, GX_IMG_W, GX_IMG_H);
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
