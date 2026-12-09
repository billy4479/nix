/* SPDX-License-Identifier: MIT */
#include "configuration.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
  uint8_t otp[OTP_SIZE] = {
      [22] = 0x1c, [42] = 0xa5, [43] = 0x5a, [45] = 0xa5, 1, 2,          3,
      4,           1,           2,           3,           4, [62] = 0x1c};
  uint8_t packet[CONFIG_PACKET_SIZE];
  assert(sensor_configuration(otp, 0x3210, packet));
  assert(!memcmp(packet, "\xcc\xf2\x10\x32\xa0\xe4\x00\x84\x90\xe1\x00", 11));
  uint8_t *profile = packet + 11;
  assert(profile[115] == 240 && profile[116] == 0);
  assert(profile[119] == 0x18 && profile[120] == 0);
  assert(profile[123] == 2 && profile[127] == 3 && profile[131] == 4);
  assert(profile[155] == 4); /* default reg 0056 low byte when otp[27]==0 */
  assert(profile[176] == 15);
  uint16_t words = 0;
  for (size_t i = 0; i < 224; i += 2)
    words += profile[i] | (uint16_t)profile[i + 1] << 8;
  assert(words == 0x5a5b);
  uint8_t sum = 0;
  for (size_t i = 8; i < sizeof(packet); i++)
    sum += packet[i];
  assert(sum == 0xaa);

  /* Non-zero otp[27]: TMR fdtOffset=2 (a=2, ~b=2 -> 0x04, c=2 -> 0x20 => 0x26)
   * patches register 0x0056 low byte (profile[155]) to 2 + 4 = 6. */
  otp[27] = 0x26;
  assert(sensor_configuration(otp, 0x3210, packet));
  assert(profile[155] == 6);
  words = 0;
  for (size_t i = 0; i < 224; i += 2)
    words += profile[i] | (uint16_t)profile[i + 1] << 8;
  assert(words == 0x5a5b);
  /* Single-bit corruption in copy a (a=3, b=2, c=2 -> 0x27) still yields 2. */
  otp[27] = 0x27;
  assert(sensor_configuration(otp, 0x3210, packet));
  assert(profile[155] == 6);
  otp[27] = 0;
  otp[46] ^= 1;
  assert(!sensor_configuration(otp, 0, packet));
  uint8_t dac_packet[DAC_PACKET_SIZE];
  assert(!sensor_dac_packet(otp, 0, dac_packet));
  otp[46] ^= 1;
  assert(sensor_dac_packet(otp, 0x1234, dac_packet));
  const uint8_t expected_dac[DAC_PACKET_SIZE] = {
      0xcc, 0xf2, 0x34, 0x12, 0xa0, 0x0c, 0x00, 0xac, 0x98, 0x09,
      0x00, 0x18, 0x00, 0x02, 0x00, 0x03, 0x00, 0x04, 0x00, 0xe8};
  assert(!memcmp(dac_packet, expected_dac, sizeof(expected_dac)));
  otp[62] ^= 1;
  assert(!sensor_configuration(otp, 0, packet));
  puts("Configuration checks: calibration integrity, register values and "
       "checksums passed.");
}
