# Goodix OEM capture trace

Static trace of the same `gfspi.dll` 1.1.17.140 used in the
[upload investigation](FINGERPRINT-UPLOAD.md), SHA-256
`074c7425704bc61cab63ab61ff9c50dcae6eb0dd896c87b0e2f0c862e585aa34`.
Addresses below are RVAs (subtract `0x180000000` from `objdump -d -Mintel`
addresses). This trace does not execute the DLL or touch the sensor.

## Transport and dispatch

- The ITE ISR calls the 256-byte mailbox reader (`0x00fde4`) at `0x01ae12`.
  The header validator (`0x014ec4`) accepts tags with high nibble A, B, or C
  and checks that tag + both length bytes equals the header check byte modulo
  256. At `0x01af2a` the ISR sets its total to header length + four. At
  `0x01b07c` it appends up to 256 bytes per invocation until that total is met.
- At `0x01bab0` the ISR routes B-tag bodies to the TLS receive queue; otherwise
  `0x01bca0` calls `0x0205bc`, whose A and C branches both pass the body to
  the same command dispatcher (`0x0606ec`). A C0 envelope while TLS is active
  is therefore not a protocol contradiction. It does not authenticate the
  image, nor establish why this hardware chooses that envelope over B0.
- At `0x060b4a` the generic command checksum includes the opcode and both
  inner length bytes, in addition to the payload. A final `0x88` takes an
  explicit skip branch at `0x060ba3`. The earlier Linux probe omitted both
  length bytes, so its `unverified` value is not proof of corrupted data.
- The image branch (`0x060dfc`, reached for command group 2) separately calls
  an image-check callback at `0x060e75`, with the payload pointer advanced by
  five bytes and the inner length reduced by six (the five metadata bytes and
  the generic trailer). It logs CRC success or failure based on the callback
  result. For the observed 7693-byte body, the callback's span is bytes
  `[8, 7692)`: 7680 packed pixel bytes plus four candidate CRC bytes.

## Next validation

The DLL contains an MSB-first CRC-32 implementation (`0x015b4c`, `0x015bf0`)
with polynomial `0x04c11db7` and initialization to `0xffffffff` at known
call sites. The related GXFP5130 community image code uses that CRC on pixels
with the four trailer bytes in 16-bit word-swapped order. The exact callback
binding at `0x0ecbb0` has not been resolved, so that ordering is a candidate,
not an OEM-proven rule for this GXFP5120. Likewise, the OEM capture entry at
`0x068234` calls a sensor-specific command callback; the trace has not shown
a host command that forces B0 on `20066`.

V12 keeps the working v10 capture sequence unchanged. It reports the corrected
generic checksum, the explicit skip marker if present, the candidate pixel CRC,
and aggregate pixel statistics only. Compare one untouched and one touched
capture. No frames, pixels, templates, or keys are saved by this diagnostic.
Neither checksum provides cryptographic authentication, and login remains
out of scope for C0 captures.

Neither v12 run reached the integrity check: the untouched run failed to get
the second mode reply, and the touched run got the delayed `82` response but
no image ACK. V13 drops ImageBase for this diagnostic. The bare image request
already produced the target C0 frame on v7, so this avoids making the integrity
comparison depend on unrelated navigation and mode replies.

V13 received two complete frames on portatilo, one untouched and one touched.
Both matched the word-swapped CRC-32/MPEG-2 over the 7680 packed pixel bytes,
and both ended with the OEM's `0x88` skip marker. The mean decoded sample
changed from 2699 untouched to 1614 touched. The touched run returned valid
pixels even though the firmware TLS status bit was off at the preceding
sample. The probe now requires the pixel CRC before reporting a successful
C0 capture. This confirms working contact-sensitive acquisition and transport
integrity, not ridge quality, matching accuracy, or cryptographic protection.

The `--compare` diagnostic now takes three CRC-checked or TLS-authenticated
samples within one session: two placements of the same finger and one of a
different finger. It reports translation-tolerant gradient correlation scores,
without an acceptance threshold or an authentication decision. It does not
write pixels or templates. A single comparison cannot establish false-accept
rates or readiness for login.

On portatilo, the first comparison captured three complete CRC-valid images,
but the same-finger score (0.2931) was below both different-finger scores
(0.4476 and 0.4715). This rejects this metric as a login gate on the evidence
so far. The second probe adds a fourth sample without lifting the first finger
and uses the same metric. A weak same-hold score points toward unstable image
content or a metric that cannot see it; a strong score only shows that the
unchanged placement is repeatable and may also reflect fixed sensor artifacts.

V2 returned four CRC-valid images and scored 0.9989 for the unchanged hold,
0.2984 for the repositioned same finger, and 0.1323 and 0.4313 for the two
cross-finger pairs. The repeatability problem is across placements, not
between consecutive captures in the same hold. These scores do not distinguish
pose changes from sensor artifacts. V3 reports the same scores before and
after subtracting additive row and column offsets from the same four frames.
This isolates the effect of band removal without changing capture or setting
an authentication threshold.

V3 completed all four captures. The same-finger score after repositioning was
0.6596 before band removal and 0.6571 after; the highest different-finger
score went from 0.3598 to 0.3742. Band removal did not improve separation in
this run. This single successful trial does not overturn the earlier overlap.

For follow-up runs, read only the aggregate comparison scores and exit/cleanup
status from the archive's `report.txt` over SSH after the user runs the probe.
There is no need to relay the terminal transcript or publish a preview endpoint.
Do not fetch raw SPI captures for routine comparisons.

V4 alternates four fresh placements of each of two fingers in a single
session. It logs 12 same-finger and 16 cross-finger pair scores for each
preprocessing mode, plus the gap between the weakest same-finger score and
strongest cross-finger score. A positive gap means separation only for this
batch. The pair scores share captures and are not independent error-rate trials.

V4 collected all eight images with valid pixel CRCs and cleaned up normally.
Results (higher similarity is better):

| Processing | Lowest same-finger | Highest different-finger | Gap |
| --- | ---: | ---: | ---: |
| Raw | 0.1205 | 0.6495 | -0.5290 |
| Row/column offsets removed | 0.1664 | 0.6720 | -0.5055 |

No threshold separates this batch in either mode. Do not repeat this test
unchanged or use its scores for authentication. The next useful comparison is
against the community driver's image preprocessing and feature matcher, using
the same captures in memory. Its reference notes also warn that fixed sensor
artifacts can dominate that matcher, so better scores alone would not resolve
the capture-quality or unauthenticated-image concerns.

The OEM checksum and pixel layout are now resolved for the reference driver's
`2504` chip ID. The OEM chip switch at `0x0643bf` selects profile 12 and
calls the ChicagoHS initializer at `0x02ae58` with context `0x0d8e60`.
The initializer stores `0x02d1f0` at context offset `0x13d50`, which is
the image callback slot `0x0ecbb0`. That callback calls `0x028204` to
compare CRC-32/MPEG-2 against the word-swapped trailer and `0x028508` to
unpack and transpose the 5120 samples to an 80×64 image. Emulation of
these two leaf routines agreed with the Linux CRC and transposed unpacker
on three synthetic frames, including rejection of all 12 one-bit
modifications. The earlier live CRC results are consistent with this
profile. The community driver's optional three-row crop is separate from
the OEM transpose.

V5 runs the pinned GXFP5120 community implementation on the same eight
captures as the two gradient baselines. It transposes the wire image,
removes the three marker rows, applies the community driver's row/column
median subtraction and 2× bilinear upscale, then extracts FAST/BRIEF features.
The report includes the per-capture minimum, contrast and keypoint count,
and per-pair matcher scores and aligned raster correlation. This diagnostic
reports scores for all captures, including ones the reference driver's
quality gates would reject. It makes no enrollment or login decision.

The OEM `GetMcuState` routine at `0x05cd3a` extracts two separate TLS
flags. It stores payload byte 9 bit 5 at `0x0c3dc1` and payload byte 1 bit 1
at `0x0c5419`. The latter is the connected flag already reported by the
probe. At `0x0682b2`, `gf_get_oneframe` consults the first flag before
requesting host TLS reconnect when the MCU or host reports a down session.
V5 also reports that first flag from the state query as
`capture_mcu_tls_flag`. The flag observes the latest MCU reply and does
not select the image envelope.

The reference configuration command `0x90` also has a specific OEM
counterpart. At `0x06ae85` the OEM passes a 224-byte profile to the
configuration helper. For chip ID `2504`, `0x0646b8` selects row 12
of the table at `0x0c2e90`. Comparing just those 224 bytes to the
community driver's known-working configuration shows 214 bytes equal.
The ten differences are at offsets 115, 116, 119, 120, 123, 127, 131,
176, 222 and 223, relative to the payload. This identifies a concrete
initialization difference for further work. The differing fields and
the corresponding chip ID on portatilo still need verification before
using this configuration on it.

The OEM reads the chip ID at `0x06a8e3` by calling `ChipRegRead`
(`0x05c058`) at register address zero for four bytes. The call at
`0x05c154` sends command `0x82` with payload `00 00 00 04 00`; the
driver combines response bytes 1 and 2 as a little-endian ID at
`0x06a9a1`. The `--identify` diagnostic sends the same read after
the firmware preflight and requires a fresh ACK and four-byte response.
It reports the ID and cleanup status.

The OEM's TLS receive worker passes the decrypted record body to the same
dispatcher at `0x0606ec` (`call` at `0x025629`). That dispatcher checks
that the buffer covers the declared inner length plus three header bytes.
An image header of `20 0a 1e` therefore requires the full 7693-byte
body, including the CRC and generic trailer. Earlier probes only allowed
7688 bytes on the TLS path, which could discard an authentic image matching
the OEM format. The probe now checks the full body after mbed TLS verifies
the record. Both paths use the OEM inner checksum over the body alone,
with the explicit `0x88` marker handled separately. Live tests so far
have exercised that marker on C0.

On portatilo, V5 captured eight CRC-valid C0 images and both probes cleaned
up successfully. The OEM chip read returned `2504`, identifying profile 12.
The host verified TLS Finished, while the MCU reported its connected bit off
and its separate TLS flag clear before capture. All images used the C0
envelope. All eight captures passed the community driver's raw minimum,
contrast and keypoint gates. The same-finger FAST/BRIEF scores ranged from
0 to 3, while different-finger scores ranged from 2 to 4. With the original
gradient matcher the weakest same-finger score was 0.1049 and the strongest
different-finger score was 0.6261. Removing additive bands gave 0.1051 and
0.6522. No matcher separates this batch.

V6 adds one untouched image after the eight placements. The probe subtracts
that image pixel by pixel in memory before running the same community
preprocessing and matching, and reports both passes on the same touched
frames. This tests whether background correction helps across placements
without changing sensor configuration.

V6 captured the eight touched frames and one untouched frame with valid CRCs
and clean teardown. Without background subtraction the lowest same-finger
score was 2 and the highest different-finger score was 3. With subtraction
they were 2 and 4. The untouched mean was 2717, compared with 1560 to 1761
for touched frames. A bare untouched frame does not correct the matching
failure on this batch.

The OEM's 214-byte configuration overlap with the reference is explained
in part by per-sensor calibration. The differing typed entries are
`0x005c`, `0x0220`, `0x0236`, `0x0238`, `0x023a`, and `0x0082`.
The ChicagoHS initializer adjusts temperature and finger-detection
thresholds in `0x02afa0` and DAC values in `0x02bd98`. The table
editor at `0x01564c` recomputes the last two bytes using `0x0155e0`:
the little-endian word sum across the completed 224 bytes is `0x5a5b`.
The reference configuration satisfies this checksum.

`--calibration` verifies chip ID `2504` before reading the one-time
programmed calibration block. The OEM initialization invokes
`0x0668f0` for this read, sending `A6` with two zero bytes. The
reply must follow a fresh ACK and have the profile's 64-byte length.
The diagnostic reports only temperature and DAC inputs, omitting the
rest of the block. The read does not apply the configuration.

Portatilo returned a fresh ACK and the full 64-byte calibration reply.
The three temperature calibration bytes agree under the OEM's redundancy
rule. The decoded temperature and finger-detection values match the
community profile, while the DAC values differ.

`--compare-configured` checks the firmware, reads chip ID and OTP again,
then verifies the temperature redundancy and both matching DAC copies
using the OEM's complemented CRC-8. It patches the six calibration entries
in the pinned profile, recomputes both checksums and sends a single
`0x90` download. An ACK and successful completion are required before
TLS and the nine-frame comparison. This changes operating configuration
on the sensor. The OEM reapplies it during initialization, but retention
across a full power cycle on this unit remains unverified. The tool does
not upload firmware or replace the PSK.

The first configured run stopped before sending the download. It saw 119
matching register responses without observing the fresh ACK required by the
chip preflight. The standalone calibration read had worked without sending
D5 first. The follow-up reads chip ID and OTP in that same order, then
ends the prior session before downloading the configuration.

The reordered run read the chip and calibration, passed both local integrity
checks and got a fresh ACK for the download. It stopped before capture
because the completion did not match the probe's one-byte success rule.
The OEM dispatcher at `0x0612d7` checks the first response byte and has no
one-byte length requirement. The follow-up logs the received length and
first byte, and requires a nonempty response beginning with `01`.
