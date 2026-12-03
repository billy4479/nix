/* SPDX-License-Identifier: MIT */
#include "image.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
  uint8_t body[IMAGE_C0_BODY] = {0x20, 0x0a, 0x1e, 0};
  for (size_t i = IMAGE_PIXEL_OFFSET; i < IMAGE_PLAINTEXT; i++)
    body[i] = (i - IMAGE_PIXEL_OFFSET) % 251;
  /* CRC-32/MPEG-2 of the synthetic pixel bytes is 0xe3ae2b40. */
  memcpy(body + IMAGE_PLAINTEXT, "\x2b\x40\xe3\xae\x88", 5);
  assert(c0_pixel_crc_valid(body, sizeof(body)));
  assert(!c0_pixel_crc_valid(body, sizeof(body) - 1));
  body[IMAGE_PIXEL_OFFSET] ^= 0x10;
  assert(!c0_pixel_crc_valid(body, sizeof(body)));
  body[IMAGE_PIXEL_OFFSET] ^= 0x10;
  body[IMAGE_PLAINTEXT] ^= 1;
  assert(!c0_pixel_crc_valid(body, sizeof(body)));
  puts("C0 image CRC: valid synthetic frame accepted; damaged and truncated "
       "frames rejected.");
}
