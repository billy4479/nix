/* SPDX-License-Identifier: MIT */
#ifndef GXFP_SESSION_H
#define GXFP_SESSION_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
int gxfp_session(int fd, const uint8_t *hello, size_t length, bool capture,
                 bool compare, bool preview, uint16_t counter);
#endif
