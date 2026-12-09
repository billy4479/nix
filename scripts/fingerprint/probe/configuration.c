/* SPDX-License-Identifier: MIT */
#include "configuration.h"
#include <stddef.h>
#include <string.h>

/* This reference frame is pinned to the OEM's chip 2504 profile. Its
 * per-device values are replaced with CRC-checked local calibration. */
static const uint8_t reference[] = {
#include "config-frame.inc"
};

static uint8_t otp_crc(const uint8_t *bytes) {
  uint8_t crc = 0;
  for (size_t i = 0; i < 4; i++) {
    crc ^= bytes[i];
    for (unsigned int bit = 0; bit < 8; bit++)
      crc = (crc << 1) ^ ((crc & 0x80) ? 7 : 0);
  }
  return (uint8_t)~crc;
}

static void write_le16(uint8_t *dst, uint16_t value) {
  dst[0] = value;
  dst[1] = value >> 8;
}

bool sensor_configuration(const uint8_t otp[OTP_SIZE], uint16_t counter,
                          uint8_t packet[CONFIG_PACKET_SIZE]) {
  const uint8_t *dac = otp + 46;
  /* The confirmed unit has redundant temperature entries. Require the
   * same form and two matching, independently checked DAC copies. */
  if (otp[42] == 0 || otp[42] != otp[45] || (otp[42] ^ otp[43]) != 0xff ||
      memcmp(dac, otp + 50, 4) || otp_crc(dac) != otp[22] ||
      otp_crc(otp + 50) != otp[62])
    return false;

  _Static_assert(sizeof(reference) == CONFIG_PACKET_SIZE - 4,
                 "unexpected profile length");
  packet[0] = 0xcc;
  packet[1] = 0xf2;
  write_le16(packet + 2, counter);
  memcpy(packet + 4, reference, sizeof(reference));
  uint8_t *profile = packet + 11;

  uint16_t temperature = ((otp[42] >> 4) + 1) * 16 + 64;
  uint16_t delta = ((otp[42] & 15) + 2) * 25600 / temperature / 3 / 16;
  write_le16(profile + 115, temperature);               /* register 005c */
  write_le16(profile + 119, (uint16_t)dac[0] << 4 | 8); /* register 0220 */
  write_le16(profile + 123, dac[1]);                    /* register 0236 */
  write_le16(profile + 127, dac[2]);                    /* register 0238 */
  write_le16(profile + 131, dac[3]);                    /* register 023a */
  if (otp[27]) {
    /* OEM ChicagoHU_check_and_parse_otp (0x02b59e): 2-bit TMR fdtOffset. */
    uint8_t a = otp[27] & 3, b = (uint8_t)(~otp[27] >> 2) & 3,
            c = (otp[27] >> 4) & 3;
    uint8_t fdt_offset = (a == c || a == b) ? a : (c == b ? c : 0);
    if (fdt_offset)
      profile[155] = fdt_offset + 4; /* register 0056 low byte */
  }
  profile[176] = delta; /* register 0082 */
  uint16_t sum = 0xa5a5;
  for (size_t i = 0; i < 222; i += 2)
    sum += profile[i] | (uint16_t)profile[i + 1] << 8;
  write_le16(profile + 222, (uint16_t)-sum);

  uint8_t trailer = 0xaa;
  for (size_t i = 8; i < CONFIG_PACKET_SIZE - 1; i++)
    trailer -= packet[i];
  packet[CONFIG_PACKET_SIZE - 1] = trailer;
  return true;
}

bool sensor_dac_packet(const uint8_t otp[OTP_SIZE], uint16_t counter,
                       uint8_t packet[DAC_PACKET_SIZE]) {
  const uint8_t *dac = otp + 46;
  if (memcmp(dac, otp + 50, 4) || otp_crc(dac) != otp[22] ||
      otp_crc(otp + 50) != otp[62])
    return false;
  /* OEM ChicagoHUsetDac (0x2c140): cmd0=9, cmd1=4 -> 0x98, 4x LE16 DACs. */
  memset(packet, 0, DAC_PACKET_SIZE);
  packet[0] = 0xcc;
  packet[1] = 0xf2;
  write_le16(packet + 2, counter);
  packet[4] = 0xa0;
  packet[5] = 12;
  packet[7] = 0xac;
  packet[8] = 0x98;
  packet[9] = 9;
  write_le16(packet + 11, (uint16_t)dac[0] << 4 | 8);
  write_le16(packet + 13, dac[1]);
  write_le16(packet + 15, dac[2]);
  write_le16(packet + 17, dac[3]);
  uint8_t trailer = 0xaa;
  for (size_t i = 8; i < 19; i++)
    trailer -= packet[i];
  packet[19] = trailer;
  return true;
}
