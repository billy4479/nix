/* SPDX-License-Identifier: MIT */
#define _GNU_SOURCE
#include "../spi/transport.h"
#include "configuration.h"
#include "protocol.h"
#include "session.h"
#include <errno.h>
#include <fcntl.h>
#include <mbedtls/platform_util.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <unistd.h>

static int private_file(const char *name) {
  return open(name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
}
static int save(const char *name, const uint8_t *data, size_t size) {
  int fd = private_file(name);
  if (fd < 0) {
    perror("create private data file");
    return -1;
  }
  size_t offset = 0;
  while (offset < size) {
    ssize_t n = write(fd, data + offset, size - offset);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0) {
      close(fd);
      return -1;
    }
    offset += n;
  }
  return close(fd);
}
static void dump(FILE *file, const char *name, const uint8_t *data,
                 size_t size) {
  fprintf(file, "%s=", name);
  for (size_t i = 0; i < size; i++)
    fprintf(file, "%02x", data[i]);
  fputc('\n', file);
}
/* Return 0 for a checksum-valid matching reply (including a refusal),
 * 2 for no reply, 1 for an I/O, framing or output error. No command retries.
 */
static int collect_reply(int fd, FILE *raw, enum sensor_query kind,
                         struct readback_parser *parser) {
  *parser = (struct readback_parser){
      .query = kind,
      .require_ack = kind == QUERY_CONFIGURATION || kind == QUERY_DAC};
  long start = sensor_milliseconds();
  if (start < 0)
    return 1;
  sensor_pause(5);
  for (unsigned int window = 0; window < 128; window++) {
    long now = sensor_milliseconds();
    if (now < 0)
      return 1;
    if (now - start >= 1500)
      break;
    uint8_t status[4], data[256];
    if (sensor_read_mailbox(fd, status, data) != 0)
      return 1;
    if (raw) {
      dump(raw, "status", status, sizeof(status));
      dump(raw, "rx", data, sizeof(data));
      if (fflush(raw) != 0)
        return 1;
    }
    /* Each mailbox poll has a new read-command phase and can contain a new
     * reply, not a contiguous continuation of the previous window. Do not let
     * an incomplete old frame swallow a new ACK at the next window's start.
     * All allowlisted responses fit in one complete 256-byte window.
     */
    parser->used = 0;
    if (readback_feed(parser, data, sizeof(data)) != 0)
      return 1;
    if (parser->done)
      break;
    sensor_pause(10);
  }
  printf("query_%u_frames=%u\nquery_%u_rejected=%u\nquery_%u_foreign=%u\n",
         kind, parser->frames, kind, parser->rejected, kind, parser->foreign);
  if (parser->malformed)
    return 1;
  return parser->done ? 0 : 2;
}

static int query(int fd, FILE *raw, enum sensor_query kind, uint16_t sequence,
                 struct readback_parser *parser) {
  if (raw) {
    fprintf(raw, "\nquery=%u\nsequence=%u\n", kind, sequence);
    uint8_t packet[24];
    size_t length = sensor_query_packet(kind, sequence, 0, packet);
    dump(raw, "tx", packet, length);
  }
  if (sensor_send(fd, kind, sequence, 0) != 0)
    return 1;
  return collect_reply(fd, raw, kind, parser);
}

/* Identify chip 2504, read 64-byte OTP calibration, and (unless identify or
 * calibration-only) run the OEM init_FPSensor sequence:
 * A2 reset -> 82/A6 -> D5 unlock -> 97 driver state -> A2 -> 70 -> 98 -> 90.
 * Returns -1 to continue into TLS/capture, or a process exit code (>= 0). */
static int configure_sensor(int fd, uint16_t *counter, bool identify,
                            bool calibration, bool configured) {
  struct readback_parser reply;
  if (configured) {
    if (sensor_send(fd, QUERY_SENSOR_RESET, (*counter)++, 0) != 0) {
      puts("result=sensor_reset_failed");
      return 1;
    }
    sensor_pause(50);
  }
  int result = query(fd, NULL, QUERY_CHIP_ID, (*counter)++, &reply);
  if ((result != 0 || reply.length != 4) && configured) {
    /* Recover if a previous run left the MCU in SetDriverState(0). */
    if (sensor_send(fd, QUERY_DRIVER_STATE_ON, (*counter)++, 0) == 0) {
      sensor_pause(50);
      result = query(fd, NULL, QUERY_CHIP_ID, (*counter)++, &reply);
    }
  }
  if (result != 0 || reply.length != 4) {
    puts("result=chip_id_unavailable");
    return result == 0 ? 2 : result;
  }
  unsigned int chip = (unsigned int)reply.data[2] << 8 | reply.data[1];
  printf("chip_id=%04x\n", chip);
  if (identify) {
    puts("result=chip_id_read");
    return 0;
  }
  if (chip != 0x2504) {
    puts("result=unexpected_chip_stop");
    return 2;
  }
  for (unsigned int attempt = 0; attempt < 3; attempt++) {
    sensor_pause(20);
    result = query(fd, NULL, QUERY_OTP, (*counter)++, &reply);
    if ((result == 0 && reply.length == OTP_SIZE) || reply.ack)
      break;
  }
  printf("otp_ack=%s\notp_length=%zu\n", reply.ack ? "yes" : "no",
         reply.length);
  if (result != 0 || reply.length != OTP_SIZE) {
    puts("result=calibration_unavailable");
    return result == 0 ? 2 : result;
  }
  if (calibration) {
    /* Report the relevant inputs without logging the whole OTP block. */
    printf("otp_tcode=%02x,%02x,%02x\n", reply.data[42], reply.data[43],
           reply.data[45]);
    printf("otp_dac=%02x,%02x,%02x,%02x\n", reply.data[46], reply.data[47],
           reply.data[48], reply.data[49]);
    puts("result=calibration_read");
    return 0;
  }

  uint8_t otp[OTP_SIZE];
  uint8_t dac_packet[DAC_PACKET_SIZE];
  uint8_t packet[CONFIG_PACKET_SIZE];
  memcpy(otp, reply.data, OTP_SIZE);
  int exit_code = -1;
  if (!sensor_dac_packet(otp, 0, dac_packet) ||
      !sensor_configuration(otp, 0, packet)) {
    puts("result=otp_calibration_integrity_failed");
    exit_code = 2;
    goto out;
  }
  if (sensor_send(fd, QUERY_TLS_END, (*counter)++, 0) != 0) {
    puts("result=tls_initial_cleanup_failed");
    exit_code = 1;
    goto out;
  }
  sensor_pause(100);
  if (sensor_send(fd, QUERY_DRIVER_STATE_ON, (*counter)++, 0) != 0) {
    puts("result=driver_state_failed");
    exit_code = 1;
    goto out;
  }
  sensor_pause(10);
  if (sensor_send(fd, QUERY_SENSOR_RESET, (*counter)++, 0) != 0) {
    puts("result=sensor_reset_failed");
    exit_code = 1;
    goto out;
  }
  sensor_pause(50);
  if (sensor_send(fd, QUERY_IDLE, (*counter)++, 0) != 0) {
    puts("result=idle_transfer_failed");
    exit_code = 1;
    goto out;
  }
  for (unsigned int attempt = 0; attempt < 3; attempt++) {
    sensor_pause(20);
    sensor_dac_packet(otp, (*counter)++, dac_packet);
    if (sensor_write_fragment(fd, dac_packet, sizeof(dac_packet)) != 0) {
      puts("result=dac_transfer_failed");
      exit_code = 1;
      goto out;
    }
    result = collect_reply(fd, NULL, QUERY_DAC, &reply);
    if (result == 0 || reply.ack)
      break;
  }
  printf("dac_ack=%s\ndac_reply_length=%zu\n", reply.ack ? "yes" : "no",
         reply.length);
  if (reply.length)
    printf("dac_status=%u\n", reply.data[0]);
  for (unsigned int attempt = 0; attempt < 3; attempt++) {
    sensor_pause(20);
    sensor_configuration(otp, (*counter)++, packet);
    if (sensor_write_fragment(fd, packet, sizeof(packet)) != 0) {
      puts("result=configuration_transfer_failed");
      exit_code = 1;
      goto out;
    }
    result = collect_reply(fd, NULL, QUERY_CONFIGURATION, &reply);
    if (result == 0 || reply.ack)
      break;
  }
  printf("configuration_ack=%s\nconfiguration_reply_length=%zu\n",
         reply.ack ? "yes" : "no", reply.length);
  if (reply.length)
    printf("configuration_status=%u\n", reply.data[0]);
  if (result != 0 || !reply.length || reply.data[0] != 1) {
    puts("result=configuration_unconfirmed");
    exit_code = result == 0 ? 2 : result;
    goto out;
  }
  puts("result=configuration_accepted");
out:
  mbedtls_platform_zeroize(otp, sizeof(otp));
  return exit_code;
}

static int run(int fd, FILE *raw, bool hash_only, bool hello_only,
               bool handshake, bool capture, bool compare, bool preview,
               bool identify, bool calibration, bool configured) {
  if (sensor_configure(fd) != 0)
    return 1;
  puts(preview       ? "profile=ite-20066-configured-preview"
       : configured  ? "profile=ite-20066-configured-compare"
       : calibration ? "profile=ite-20066-calibration-read"
       : identify    ? "profile=ite-20066-chip-id"
       : compare     ? "profile=ite-20066-compare-v6"
       : capture     ? "profile=ite-20066-capture-v13"
       : handshake   ? "profile=ite-20066-tls-handshake-v1"
       : hello_only  ? "profile=ite-20066-tls-hello-v1"
       : hash_only   ? "profile=ite-20066-hash-diagnostic-v1"
                     : "profile=ite-20066-key-readback-v2");
  if (!capture)
    puts("mcu_state=not_requested");
  struct readback_parser reply;
  uint16_t counter = 1;
  if (capture && !configured) {
    /* The reference uses D5 to end the previous volatile session. */
    if (sensor_send(fd, QUERY_TLS_END, counter++, 0) != 0) {
      puts("result=tls_initial_cleanup_failed");
      return 1;
    }
    sensor_pause(100);
  }
  int result = query(fd, raw, QUERY_VERSION, counter++, &reply);
  if (result != 0) {
    puts("result=version_unavailable");
    return result;
  }
  static const char expected[] = "GF_ITE_EC_20066";
  if (reply.length != sizeof(expected) ||
      memcmp(reply.data, expected, sizeof(expected))) {
    puts("result=unexpected_firmware_stop");
    return 2;
  }
  puts("firmware=GF_ITE_EC_20066");
  if (identify || calibration || configured) {
    int cfg = configure_sensor(fd, &counter, identify, calibration, configured);
    if (cfg >= 0)
      return cfg;
  }
  if (hello_only || handshake) {
    if (capture && !configured) {
      if (sensor_send(fd, QUERY_DRIVER_STATE_ON, counter++, 0) != 0) {
        puts("result=driver_state_failed");
        return 1;
      }
      sensor_pause(10);
    }
    sensor_pause(100);
    result = query(fd, raw, QUERY_TLS_START, counter++, &reply);
    printf("tls_start_ack=%s\n", reply.ack ? "yes" : "no");
    if (result == 0 && handshake) {
      puts("tls_clienthello=received");
      return gxfp_session(fd, reply.data, reply.length, capture, compare,
                          preview, counter);
    }
    puts(result == 0 ? "result=tls_clienthello_received"
                     : "result=tls_clienthello_unavailable");
    return result;
  }

  /* Leave MCU-state probing paused: v1 obtained no AE reply on this firmware.
   * Key discovery does not require it, so do not try alternate state requests.
   */
  result = query(fd, raw, QUERY_HASH, 2, &reply);
  printf("hash_ack=%s\n", reply.ack ? "yes" : "no");
  if (result != 0) {
    puts("result=hash_unavailable");
    return result;
  }
  if (reply.status) {
    printf("key_hash_status=%u\nresult=hash_read_refused_stop\n", reply.status);
    return 2;
  }
  if (save("key-hash.bin", reply.data, reply.length) != 0)
    return 1;
  if (reply.length != 32) {
    puts("result=unexpected_hash_length_stop");
    return 2;
  }
  puts("key_hash=collected");
  if (hash_only) {
    puts("result=hash_preflight_passed");
    return 0;
  }

  result = query(fd, raw, QUERY_WRAPPED, 3, &reply);
  if (result != 0) {
    puts("result=wrapped_key_unavailable");
    return result;
  }
  if (reply.status) {
    printf("wrapped_key_status=%u\nresult=wrapped_key_read_refused\n",
           reply.status);
    return 2;
  }
  if (save("wrapped-key.bin", reply.data, reply.length) != 0)
    return 1;
  const uint8_t marker[6] = {2, 0xff, 32, 0, 0, 0};
  if (reply.length != 102 || memcmp(reply.data + 32, marker, sizeof(marker))) {
    puts("result=unexpected_wrapped_key_format");
    return 2;
  }
  puts("wrapped_key=collected\nresult=readback_collected_crypto_not_yet_"
       "verified");
  return 0;
}

int main(int argc, char **argv) {
  if (argc == 2 && !strcmp(argv[1], "--help")) {
    puts("Use the reviewed run.sh as sudo. Fixed "
         "version/hash/wrapped-key queries only. --check-hash skips "
         "wrapped-key.\n"
         "--check-clienthello sends a TLS start command instead of querying "
         "keys.\n"
         "--verify-tls tests the handshake using the existing local key.\n"
         "--identify reads the sensor chip ID.\n"
         "--calibration reads the OEM calibration inputs for chip 2504.\n"
         "--compare-configured sends the calibrated OEM configuration once "
         "before comparison.\n"
         "--preview captures one touched and one untouched configured frame "
         "as private 80x61 PGMs.\n"
         "Requires a private output directory. No GPIO requests, reset, "
         "configuration,\n"
         "enrollment, key upload or fallback. --capture-one uses IRQ input\n"
         "and attempts one capture without saving pixels. --compare takes "
         "eight alternating samples plus one untouched sample.");
    return 0;
  }
  bool hash_only = argc == 3 && !strcmp(argv[1], "--check-hash");
  bool hello_only = argc == 3 && !strcmp(argv[1], "--check-clienthello");
  bool calibration = argc == 3 && !strcmp(argv[1], "--calibration");
  bool identify = argc == 3 && !strcmp(argv[1], "--identify");
  bool preview = argc == 3 && !strcmp(argv[1], "--preview");
  bool configured = preview || (argc == 3 && !strcmp(argv[1], "--compare-configured"));
  bool compare = !preview && (configured || (argc == 3 && !strcmp(argv[1], "--compare")));
  bool capture = preview || compare || (argc == 3 && !strcmp(argv[1], "--capture-one"));
  bool handshake = capture || (argc == 3 && !strcmp(argv[1], "--verify-tls"));
  if (argc != 2 && !hash_only && !hello_only && !handshake && !identify &&
      !calibration) {
    fprintf(stderr, "Use the reviewed run.sh as sudo\n");
    return 1;
  }
  struct stat directory;
  if (stat(".", &directory) || directory.st_uid != geteuid() ||
      (directory.st_mode & 077)) {
    fprintf(stderr,
            "Requires a private directory owned by the executing user\n");
    return 1;
  }
  if (prctl(PR_SET_DUMPABLE, 0UL, 0UL, 0UL, 0UL) != 0) {
    perror("disable process dumps");
    return 1;
  }
  FILE *raw = NULL;
  if (!capture && !identify && !calibration) {
    int raw_fd = private_file("raw-spi.txt");
    if (raw_fd < 0) {
      perror("create private raw log");
      return 1;
    }
    raw = fdopen(raw_fd, "w");
    if (!raw) {
      close(raw_fd);
      return 1;
    }
  }
  setvbuf(stdout, NULL, _IOLBF, 0);
  int fd = sensor_open(argv[argc == 3 ? 2 : 1]);
  int result = fd < 0 ? 1
                      : run(fd, raw, hash_only, hello_only, handshake, capture,
                            compare, preview, identify, calibration, configured);
  if (fd >= 0)
    close(fd);
  if (raw && fclose(raw) != 0)
    result = 1;
  return result;
}
