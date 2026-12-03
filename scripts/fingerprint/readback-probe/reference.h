/* SPDX-License-Identifier: MIT */
#ifndef GXFP_REFERENCE_H
#define GXFP_REFERENCE_H
#include "compare.h"

void compare_reference(const uint16_t (*images)[PIXEL_COUNT], size_t count,
                       const uint16_t *background);
#endif
