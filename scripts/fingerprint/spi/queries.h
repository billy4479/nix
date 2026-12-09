/* SPDX-License-Identifier: MIT */
#ifndef GXFP_QUERIES_H
#define GXFP_QUERIES_H
#include <stddef.h>
#include <stdint.h>

enum sensor_query {
  QUERY_VERSION,
  QUERY_STATE,
  QUERY_HASH,
  QUERY_WRAPPED,
  QUERY_TLS_START,
  QUERY_TLS_END,
  QUERY_TLS_READY,
  QUERY_TLS_STATE,
  QUERY_CHIP_ID,
  QUERY_OTP,
  QUERY_CONFIGURATION,
  QUERY_DRIVER_STATE_ON,
  QUERY_DRIVER_STATE_OFF,
  QUERY_IDLE,
  QUERY_DAC,
  QUERY_SENSOR_RESET
};
#define KEY_HASH_TYPE 0xbb020003U
#define KEY_WRAPPED_TYPE 0xbb010003U
/* No arbitrary command, tag, payload, length or offset can be supplied. */
size_t sensor_query_packet(enum sensor_query query, uint16_t counter,
                           uint16_t timestamp, uint8_t packet[24]);
#endif
