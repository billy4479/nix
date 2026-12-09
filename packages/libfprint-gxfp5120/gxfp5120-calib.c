/* SPDX-License-Identifier: LGPL-2.1-or-later
 *
 * GXFP5120 — OEM chip 2504 per-die OTP calibration for 0x98 (SetDac) and
 * 0x90 (224-byte sensor configuration) Milan frames.
 */
#include "gxfp5120.h"

#include <string.h>

/* Base chip 2504 0x90 Milan frame (232 bytes: a0 e4 00 84 90 e1 00 <224B> <csum>). */
static const uint8_t default_cfg90[] = {
#include "config-frame.inc"
};

static uint8_t
otp_crc (const uint8_t *bytes)
{
    uint8_t crc = 0;

    for (size_t i = 0; i < 4; i++) {
        crc ^= bytes[i];
        for (unsigned int bit = 0; bit < 8; bit++)
            crc = (uint8_t) ((crc << 1) ^ ((crc & 0x80) ? 7 : 0));
    }
    return (uint8_t) ~crc;
}

static void
write_le16 (uint8_t *dst, uint16_t value)
{
    dst[0] = (uint8_t) (value & 0xff);
    dst[1] = (uint8_t) (value >> 8);
}

size_t
gx_calib_default_cfg90 (uint8_t *out, size_t max)
{
    _Static_assert (sizeof (default_cfg90) == GX_CFG90_LEN,
                    "unexpected cc90.hex frame length");
    if (max < sizeof (default_cfg90))
        return 0;
    memcpy (out, default_cfg90, sizeof (default_cfg90));
    return sizeof (default_cfg90);
}

gboolean
gx_calib_patch_cfg90 (const uint8_t otp[GX_OTP_LEN], uint8_t frame[GX_CFG90_LEN])
{
    const uint8_t *dac = otp + 46;

    if (otp[42] == 0 || otp[42] != otp[45] || (otp[42] ^ otp[43]) != 0xff ||
        memcmp (dac, otp + 50, 4) != 0 || otp_crc (dac) != otp[22] ||
        otp_crc (otp + 50) != otp[62])
        return FALSE;

    /* frame layout: [0..3] a0 e4 00 84, [4..6] 90 e1 00, [7..230] 224B profile, [231] trailer */
    uint8_t *profile = frame + 7;
    uint16_t temperature = (uint16_t) (((otp[42] >> 4) + 1) * 16 + 64);
    uint16_t delta = (uint16_t) (((otp[42] & 15) + 2) * 25600 / temperature / 3 / 16);

    write_le16 (profile + 115, temperature);                  /* register 005c */
    write_le16 (profile + 119, (uint16_t) (dac[0] << 4 | 8)); /* register 0220 */
    write_le16 (profile + 123, dac[1]);                       /* register 0236 */
    write_le16 (profile + 127, dac[2]);                       /* register 0238 */
    write_le16 (profile + 131, dac[3]);                       /* register 023a */

    if (otp[27]) {
        /* OEM ChicagoHU_check_and_parse_otp: 2-bit TMR fdtOffset. */
        uint8_t a = otp[27] & 3;
        uint8_t b = (uint8_t) (~otp[27] >> 2) & 3;
        uint8_t c = (otp[27] >> 4) & 3;
        uint8_t fdt_offset = (a == c || a == b) ? a : (c == b ? c : 0);

        if (fdt_offset)
            profile[155] = (uint8_t) (fdt_offset + 4);        /* register 0056 low byte */
    }
    profile[176] = (uint8_t) delta;                           /* register 0082 */

    uint16_t sum = 0xa5a5;
    for (size_t i = 0; i < 222; i += 2)
        sum = (uint16_t) (sum + (profile[i] | ((uint16_t) profile[i + 1] << 8)));
    write_le16 (profile + 222, (uint16_t) -sum);

    uint8_t trailer = 0xaa;
    for (size_t i = 4; i < GX_CFG90_LEN - 1; i++)
        trailer = (uint8_t) (trailer - frame[i]);
    frame[GX_CFG90_LEN - 1] = trailer;
    return TRUE;
}

gboolean
gx_calib_build_dac (const uint8_t otp[GX_OTP_LEN], uint8_t frame[GX_DAC_FRAME_LEN])
{
    const uint8_t *dac = otp + 46;

    if (memcmp (dac, otp + 50, 4) != 0 || otp_crc (dac) != otp[22] ||
        otp_crc (otp + 50) != otp[62])
        return FALSE;

    /* OEM ChicagoHUsetDac: cmd 0x98, 4x LE16 DACs. */
    memset (frame, 0, GX_DAC_FRAME_LEN);
    frame[0] = 0xa0;
    frame[1] = 12;
    frame[2] = 0x00;
    frame[3] = 0xac;
    frame[4] = 0x98;
    frame[5] = 9;
    frame[6] = 0x00;
    write_le16 (frame + 7, (uint16_t) (dac[0] << 4 | 8));
    write_le16 (frame + 9, dac[1]);
    write_le16 (frame + 11, dac[2]);
    write_le16 (frame + 13, dac[3]);

    uint8_t trailer = 0xaa;
    for (size_t i = 4; i < GX_DAC_FRAME_LEN - 1; i++)
        trailer = (uint8_t) (trailer - frame[i]);
    frame[GX_DAC_FRAME_LEN - 1] = trailer;
    return TRUE;
}
