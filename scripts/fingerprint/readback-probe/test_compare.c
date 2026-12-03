/* SPDX-License-Identifier: MIT */
#include "compare.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
  uint16_t a[PIXEL_COUNT], b[PIXEL_COUNT] = {0}, c[PIXEL_COUNT];
  uint32_t state = 1;
  for (size_t i = 0; i < PIXEL_COUNT; i++) {
    state = state * 1664525u + 1013904223u;
    a[i] = state >> 24;
    state = state * 1664525u + 1013904223u;
    c[i] = state >> 24;
  }
  for (int y = 0; y + 3 < PIXEL_HEIGHT; y++)
    for (int x = 0; x + 2 < PIXEL_WIDTH; x++)
      b[(y + 3) * PIXEL_WIDTH + x + 2] = 2 * a[y * PIXEL_WIDTH + x] + 30;
  assert(compare_pixels(a, b) > 0.999);
  assert(compare_pixels(a, c) < 0.2);
  /* Pure row and column offsets must leave no contrast after centering. */
  for (int y = 0; y < PIXEL_HEIGHT; y++)
    for (int x = 0; x < PIXEL_WIDTH; x++)
      b[y * PIXEL_WIDTH + x] = 100 + (y % 3) * 70 + (x % 5) * 90;
  remove_bands(b);
  for (size_t i = 1; i < PIXEL_COUNT; i++)
    assert(b[i] == b[0]);
  const uint8_t packed[7680] = {0x21, 0x34, 0x67, 0x89, 0xab, 0xcd};
  unpack_pixels(packed, b);
  assert(b[0] == 0x134 && b[1] == 0x892 && b[2] == 0xd67 && b[3] == 0xabc);
  puts("Capture scoring: packed samples, translated signal, and unrelated "
       "signal passed.");
}
