/* SPDX-License-Identifier: MIT */
#ifndef GXFP_CONFIGURATION_H
#define GXFP_CONFIGURATION_H
#include <stdbool.h>
#include <stdint.h>

enum { OTP_SIZE = 64, CONFIG_PACKET_SIZE = 236, DAC_PACKET_SIZE = 20 };
bool sensor_configuration(const uint8_t otp[OTP_SIZE], uint16_t counter,
                          uint8_t packet[CONFIG_PACKET_SIZE]);
bool sensor_dac_packet(const uint8_t otp[OTP_SIZE], uint16_t counter,
                       uint8_t packet[DAC_PACKET_SIZE]);
#endif
