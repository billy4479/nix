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
