/* SPDX-License-Identifier: MIT */
#ifndef GXFP_IMAGE_H
#define GXFP_IMAGE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { IMAGE_PLAINTEXT = 7688, IMAGE_C0_BODY = 7693, IMAGE_PIXEL_OFFSET = 8 };

/* C0 capture integrity only. A CRC is not biometric authentication. */
static inline bool c0_pixel_crc_valid(const uint8_t *body, size_t length) {
  if (length != IMAGE_C0_BODY)
    return false;
  uint32_t crc = UINT32_MAX;
  for (size_t i = IMAGE_PIXEL_OFFSET; i < IMAGE_PLAINTEXT; i++) {
    crc ^= (uint32_t)body[i] << 24;
    for (unsigned int bit = 0; bit < 8; bit++)
      crc = (crc << 1) ^ ((crc >> 31) ? UINT32_C(0x04c11db7) : 0);
  }
  const uint8_t *tail = body + IMAGE_PLAINTEXT;
  uint32_t swapped = (uint32_t)tail[2] << 24 | (uint32_t)tail[3] << 16 |
                     (uint32_t)tail[0] << 8 | tail[1];
  return crc == swapped;
}
#endif
