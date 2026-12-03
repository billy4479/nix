/* SPDX-License-Identifier: MIT */
#define _GNU_SOURCE
#include "session.h"
#include "../spi/transport.h"
#include "protocol.h"
#include <errno.h>
#include <fcntl.h>
#include <linux/gpio.h>
#include <mbedtls/platform_util.h>
#include <mbedtls/ssl.h>
#include <poll.h>
#include <psa/crypto.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef KEY_PATH
#define KEY_PATH "/var/lib/fingerprint-gxfp5120.psk"
#endif

enum { IMAGE_RECORD = 9216, IMAGE_PLAINTEXT = 7688, IMAGE_C0_BODY = 7693 };

struct link {
  int fd;
  uint16_t counter;
  long start;
  uint8_t input[IMAGE_RECORD];
  size_t length, consumed;
  unsigned int sent, received;
};

static int load_key(uint8_t key[32]) {
  int fd = open(KEY_PATH, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
  if (fd < 0)
    return -1;
  struct stat st;
  int ok = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
           st.st_uid == geteuid() && (st.st_mode & 0777) == 0600 &&
           st.st_size == 32 && read(fd, key, 32) == 32;
  close(fd);
  return ok ? 0 : -1;
}

static int random_bytes(void *unused, unsigned char *buf, size_t length) {
  (void)unused;
  while (length) {
    ssize_t n = getrandom(buf, length, 0);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
    buf += n;
    length -= (size_t)n;
  }
  return 0;
}

static int expired(struct link *io) {
  long now = sensor_milliseconds();
  return now < 0 || now - io->start >= 5000;
}

static size_t record_size(const uint8_t *b, size_t n) {
  if (n < 5 || b[0] < 0x14 || b[0] > 0x16 || b[1] != 3 || b[2] != 3)
    return 0;
  size_t length = 5 + ((size_t)b[3] << 8 | b[4]);
  return length <= n ? length : 0;
}

static int send_tls(void *ctx, const unsigned char *buf, size_t length) {
  struct link *io = ctx;
  size_t n = record_size(buf, length);
  if (!n || n > 248 || expired(io))
    return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
  uint16_t counter = io->counter++;
  uint8_t frame[256] = {0xcc, 0xf2, counter, counter >> 8,
                        0xb0, n,    0,       (uint8_t)(0xb0 + n)};
  memcpy(frame + 8, buf, n);
  if (sensor_write_fragment(io->fd, frame, (n + 11) & ~(size_t)3) != 0)
    return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
  io->sent++;
  sensor_pause(15);
  return (int)n;
}

static int receive_tls(void *ctx, unsigned char *buf, size_t wanted) {
  struct link *io = ctx;
  while (io->consumed == io->length) {
    uint8_t status[4], window[256];
    if (expired(io))
      return MBEDTLS_ERR_SSL_TIMEOUT;
    if (sensor_read_mailbox(io->fd, status, window) != 0)
      return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
    /* Read at the mailbox head. Later offsets can be cached older parcels. */
    size_t start = !memcmp(window, (uint8_t[4]){0}, 4) ? 4 : 0;
    for (size_t i = start; i + 4 <= sizeof(window);) {
      const uint8_t *b = window + i;
      size_t n = (size_t)b[1] | (size_t)b[2] << 8;
      if ((b[0] != 0xa0 && b[0] != 0xb0) ||
          (uint8_t)(b[0] + b[1] + b[2]) != b[3] || n == 0 ||
          n > sizeof(window) - i - 4)
        break;
      i += 4 + n;
      if (b[0] != 0xb0 || record_size(b + 4, n) != n)
        continue;
      if (io->consumed == io->length && io->length == n &&
          memcmp(b + 4, io->input, n) == 0)
        continue;
      /* Multiple records can be queued together; pass them unchanged to TLS. */
      if (io->consumed == io->length)
        io->consumed = io->length = 0;
      if (n > sizeof(io->input) - io->length)
        return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
      memcpy(io->input + io->length, b + 4, n);
      io->length += n;
      io->received++;
    }
    if (io->consumed == io->length)
      sensor_pause(10);
  }
  size_t available = io->length - io->consumed;
  if (wanted > available)
    wanted = available;
  memcpy(buf, io->input + io->consumed, wanted);
  io->consumed += wanted;
  return (int)wanted;
}

static int image_irq(void) {
  char path[128];
  ssize_t n =
      readlink("/sys/bus/gpio/devices/gpiochip0", path, sizeof(path) - 1);
  if (n < 0 || n == sizeof(path) - 1)
    return -1;
  path[n] = 0;
  static const char suffix[] = "/INT34C5:00/gpiochip0";
  if ((size_t)n < sizeof(suffix) - 1 ||
      strcmp(path + n - sizeof(suffix) + 1, suffix) != 0)
    return -1;
  int chip = open("/dev/gpiochip0", O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (chip < 0)
    return -1;
  struct gpio_v2_line_request req = {
      .offsets = {279},
      .num_lines = 1,
      .consumer = "gxfp-capture-probe",
      .config.flags = GPIO_V2_LINE_FLAG_INPUT | GPIO_V2_LINE_FLAG_EDGE_RISING,
  };
  int ret = ioctl(chip, GPIO_V2_GET_LINE_IOCTL, &req);
  close(chip);
  return ret < 0 ? -1 : req.fd;
}

/* Assemble one TLS record or the reference driver's plaintext C0 frame.
 * Plain frames are diagnostic only and never passed to the TLS reader. */
static int collect_image(struct link *io, int irq, bool *plain) {
  size_t expected = 0;
  unsigned int parcels = 0, polls = 0, edges = 0;
  unsigned int control = 0, app = 0, matching_lengths = 0;
  size_t first_app_outer = 0, first_app_inner = 0;
  unsigned int first_app_version = 0, envelopes = 0;
  unsigned int capture_acks = 0;
  uint8_t input[8 + 256];
  size_t carry = 0;
  while (!expired(io) && parcels < 256) {
    struct pollfd p = {.fd = irq, .events = POLLIN};
    int ready = poll(&p, 1, 25);
    if (ready < 0 && errno == EINTR)
      continue;
    if (ready) {
      struct gpio_v2_line_event event;
      if (ready < 0 || !(p.revents & POLLIN) ||
          read(irq, &event, sizeof(event)) != sizeof(event))
        return -1;
      edges++;
    } else if (io->length || edges || sensor_milliseconds() - io->start < 500) {
      /* Prefer IRQs. Once they start, a speculative read could dequeue
       * a parcel before its IRQ is handled. */
      continue;
    } else {
      polls++;
    }
    uint8_t status[4];
    if (sensor_read_mailbox(io->fd, status, input + carry) != 0)
      return -1;
    size_t available = carry + 256;
    parcels++;
    size_t start = 0;
    if (!io->length) {
      for (; start + 9 <= available; start++) {
        const uint8_t *b = input + start;
        size_t outer = (size_t)b[1] | (size_t)b[2] << 8;
        size_t inner = 5 + ((size_t)b[7] << 8 | b[8]);
        if ((uint8_t)(b[0] + b[1] + b[2]) != b[3])
          continue;
        if (b[0] == 0xa0 && outer >= 4 && outer <= available - start - 4) {
          const uint8_t *body = b + 4;
          uint8_t sum = 0;
          for (size_t j = 0; j < outer; j++)
            sum += body[j];
          if (sum == 0xaa && (size_t)(body[1] | body[2] << 8) + 3 == outer) {
            control++;
            if (body[0] == 0xb0 && outer == 6 && (body[4] & 1)) {
              if (body[3] == 0x20)
                capture_acks |= 1;
              if (body[3] == 0x34)
                capture_acks |= 2;
              if (body[3] == 0x36)
                capture_acks |= 4;
            }
            if (control <= 8)
              printf("capture_control=opcode:%02x,len:%zu\n", body[0], outer);
          }
        }
        if (b[0] != 0xb0 && b[0] != 0xc0)
          continue;
        if (outer >= IMAGE_PLAINTEXT && outer <= IMAGE_RECORD &&
            envelopes++ < 8)
          printf("capture_envelope=tag:%02x,len:%zu,parcel:%u,app_record:%s\n",
                 b[0], outer, parcels, b[4] == 0x17 ? "yes" : "no");
        if ((capture_acks & 1) && b[0] == 0xc0 && outer == IMAGE_C0_BODY &&
            !memcmp(b + 4, "\x20\x0a\x1e\x00", 4)) {
          expected = outer;
          *plain = true;
          break;
        }
        if (b[4] != 0x17 || b[5] != 3 || b[6] > 3)
          continue;
        if (!app) {
          first_app_outer = outer;
          first_app_inner = inner;
          first_app_version = b[6];
        }
        app++;
        if (outer == inner)
          matching_lengths++;
        if (outer == inner && outer >= IMAGE_PLAINTEXT &&
            outer <= IMAGE_RECORD) {
          expected = outer;
          break;
        }
      }
      if (!expected) {
        carry = sizeof(input) - 256;
        memmove(input, input + available - carry, carry);
        continue;
      }
      start += 4;
    }
    carry = 0;
    size_t n = available - start;
    if (n > expected - io->length)
      n = expected - io->length;
    memcpy(io->input + io->length, input + start, n);
    io->length += n;
    if (io->length == expected)
      break;
  }
  printf("capture_parcels=%u\ncapture_polls=%u\ncapture_edges=%u\n"
         "capture_control_frames=%u\ncapture_app_headers=%u\n"
         "capture_matching_lengths=%u\ncapture_record_bytes=%zu\n",
         parcels, polls, edges, control, app, matching_lengths, io->length);
  printf("capture_image_ack=%s\ncapture_arm_ack=%s\ncapture_mode_ack=%s\n"
         "capture_large_envelopes=%u\n",
         capture_acks & 1 ? "yes" : "no", capture_acks & 2 ? "yes" : "no",
         capture_acks & 4 ? "yes" : "no", envelopes);
  if (app)
    printf("capture_first_app=outer:%zu,tls:%zu,version:3.%u\n",
           first_app_outer, first_app_inner, first_app_version);
  return expected && io->length == expected ? 0 : -1;
}

/* The host can verify Finished before the firmware has enabled image TLS.
 * Query the firmware using the reference live timestamp and literal checksum.
 */
static int report_tls_state(struct link *io) {
  long start = sensor_milliseconds();
  if (start < 0 ||
      sensor_send(io->fd, QUERY_TLS_STATE, io->counter++, (uint16_t)start) != 0)
    return -1;
  struct readback_parser reply = {.query = QUERY_STATE};
  sensor_pause(5);
  for (unsigned int i = 0; i < 32; i++) {
    uint8_t status[4], window[256];
    if (sensor_read_mailbox(io->fd, status, window) != 0)
      return -1;
    reply.used = 0;
    if (readback_feed(&reply, window, sizeof(window)) != 0)
      return -1;
    if (reply.done && reply.length == 20) {
      printf("capture_mcu_tls=%s\n", reply.data[1] & 2 ? "on" : "off");
      return 0;
    }
    if (reply.done)
      break;
    sensor_pause(10);
  }
  puts("capture_mcu_tls=no_valid_reply");
  return 0;
}

/* Drain transient setup replies without printing or persisting payloads. */
static int drain_setup(struct link *io, int irq) {
  for (unsigned int i = 0; i < 32; i++) {
    struct pollfd p = {.fd = irq, .events = POLLIN};
    int ready = poll(&p, 1, 100);
    if (!ready)
      return (int)i;
    if (ready < 0 && errno == EINTR)
      continue;
    struct gpio_v2_line_event event;
    uint8_t status[4], window[256];
    if (ready < 0 || !(p.revents & POLLIN) ||
        read(irq, &event, sizeof(event)) != sizeof(event) ||
        sensor_read_mailbox(io->fd, status, window) != 0)
      return -1;
  }
  return -1;
}

static int send_setup(struct link *io, const uint8_t *frame, size_t length) {
  uint16_t counter = io->counter++;
  uint8_t tx[28] = {0xcc, 0xf2, counter, counter >> 8};
  if (length > sizeof(tx) - 4)
    return -1;
  memcpy(tx + 4, frame, length);
  return sensor_write_fragment(io->fd, tx, (length + 7) & ~(size_t)3);
}

/* Read the mode reply before sending 20. The fixed delay in v8 left this
 * reply pending, and 20 never got an ACK. */
static int wait_finger_mode(struct link *io, int irq) {
  struct readback_parser reply = {.query = QUERY_FINGER_MODE,
                                  .require_ack = true};
  long start = sensor_milliseconds();
  if (start < 0)
    return -1;
  for (;;) {
    long now = sensor_milliseconds();
    if (now < 0)
      return -1;
    if (now - start >= 2500)
      break;
    struct pollfd p = {.fd = irq, .events = POLLIN};
    int ready = poll(&p, 1, 25);
    if (!ready || (ready < 0 && errno == EINTR))
      continue;
    struct gpio_v2_line_event event;
    if (ready < 0 || !(p.revents & POLLIN) ||
        read(irq, &event, sizeof(event)) != sizeof(event))
      return -1;
    uint8_t status[4], window[256];
    if (sensor_read_mailbox(io->fd, status, window) != 0)
      return -1;
    reply.used = 0;
    if (readback_feed(&reply, window, sizeof(window)) != 0)
      return -1;
    if (reply.done)
      break;
  }
  printf("capture_mode_ready=%s\n",
         reply.done && reply.length == 16 ? "yes" : "no");
  return reply.done && reply.length == 16 ? 0 : -1;
}

/* The reference starts a fresh session with ImageBase before trying its
 * shorter per-press sequence. Use only its volatile commands, not 90-config. */
static int prepare_image_base(struct link *io, int irq) {
  static const uint8_t boot_mode[] = {
      0xa0, 0x12, 0,    0xb2, 0x36, 0x0f, 0,    9,    1,    0xb0, 0xb0,
      0xc0, 0xc0, 0xa7, 0xa7, 0xb9, 0xb9, 0xae, 0xae, 0xbe, 0xbe, 0xe3};
  static const uint8_t nav[] = {0xa0, 6, 0, 0xa6, 0x50, 3, 0, 1, 0, 0x56};
  static const uint8_t finger_mode[] = {
      0xa0, 0x12, 0,    0xb2, 0x36, 0x0f, 0,    9,    1,    0x80, 0xb0,
      0x80, 0xc1, 0x80, 0xa7, 0x80, 0xb8, 0x80, 0xad, 0x80, 0xbe, 0x20};
  static const uint8_t setup[] = {0xa0, 9,    0, 0xa9, 0x82, 6,   0,
                                  0,    0x82, 0, 2,    0,    0x9e};
  if (send_setup(io, boot_mode, sizeof(boot_mode)) != 0 ||
      wait_finger_mode(io, irq) != 0 || send_setup(io, nav, sizeof(nav)) != 0)
    return -1;
  int count = drain_setup(io, irq);
  if (count < 0)
    return -1;
  printf("capture_nav_parcels=%d\n", count);
  if (send_setup(io, finger_mode, sizeof(finger_mode)) != 0 ||
      wait_finger_mode(io, irq) != 0 ||
      send_setup(io, setup, sizeof(setup)) != 0)
    return -1;
  count = drain_setup(io, irq);
  if (count < 0)
    return -1;
  printf("capture_setup_parcels=%d\n", count);
  return 0;
}

/* The first eight bytes are image metadata. The reference packs four
 * 12-bit samples into each six-byte group. Report only global statistics. */
static void report_plain_image(const uint8_t bytes[IMAGE_C0_BODY]) {
  unsigned int low = 4095, high = 0;
  uint64_t sum = 0, squares = 0;
  for (size_t i = 8; i < IMAGE_PLAINTEXT; i += 6) {
    const uint8_t *b = bytes + i;
    unsigned int pixels[] = {
        (b[0] & 15u) << 8 | b[1], (unsigned int)b[3] << 4 | b[0] >> 4,
        (b[5] & 15u) << 8 | b[2], (unsigned int)b[4] << 4 | b[5] >> 4};
    for (size_t j = 0; j < 4; j++) {
      unsigned int p = pixels[j];
      if (p < low)
        low = p;
      if (p > high)
        high = p;
      sum += p;
      squares += p * p;
    }
  }
  const uint64_t n = 5120;
  printf("capture_pixel_summary=min:%u,max:%u,mean:%llu,variance:%llu\n", low,
         high, (unsigned long long)(sum / n),
         (unsigned long long)((n * squares - sum * sum) / (n * n)));
  /* OEM generic message validation accepts 0x88 as an explicit skip.
   * For this image shape, five payload metadata bytes precede the pixels,
   * then four candidate CRC bytes precede the generic message trailer. */
  printf("capture_plain_trailer=%s\n", bytes[IMAGE_C0_BODY - 1] == 0x88
                                           ? "oem_checksum_skipped"
                                           : "not_fixed_88");
  uint32_t crc = UINT32_MAX;
  for (size_t i = 8; i < IMAGE_PLAINTEXT; i++) {
    crc ^= (uint32_t)bytes[i] << 24;
    for (unsigned int bit = 0; bit < 8; bit++)
      crc = (crc << 1) ^ ((crc >> 31) ? UINT32_C(0x04c11db7) : 0);
  }
  const uint8_t *tail = bytes + IMAGE_PLAINTEXT;
  uint32_t swapped = (uint32_t)tail[2] << 24 | (uint32_t)tail[3] << 16 |
                     (uint32_t)tail[0] << 8 | tail[1];
  printf("capture_pixel_crc_candidate=%s\n",
         crc == swapped ? "match" : "mismatch");
}

static int capture_image(struct link *io, mbedtls_ssl_context *tls) {
  /* The reference driver follows Finished with D4 before using the sensor. */
  if (sensor_send(io->fd, QUERY_TLS_READY, io->counter++, 0) != 0) {
    puts("result=capture_session_setup_failed");
    return -1;
  }
  sensor_pause(100);
  if (report_tls_state(io) != 0) {
    puts("result=capture_state_query_failed");
    return -1;
  }
  sensor_pause(100);
  int irq = image_irq();
  if (irq < 0) {
    puts("result=capture_irq_unavailable");
    return -1;
  }
  puts("capture_irq_input=279");
  if (prepare_image_base(io, irq) != 0) {
    close(irq);
    puts("result=capture_image_base_setup_failed");
    return -1;
  }
  sensor_pause(32);
  uint16_t counter = io->counter++;
  const uint8_t cmd[] = {
      0xcc, 0xf2, counter, counter >> 8, 0xa0, 6, 0, 0xa6, 0x20, 3,
      0,    1,    0,       0x86,         0,    0};
  io->start = sensor_milliseconds();
  io->length = io->consumed = 0;
  bool plain = false;
  int ret =
      io->start < 0 || sensor_write_fragment(io->fd, cmd, sizeof(cmd)) != 0
          ? -1
          : collect_image(io, irq, &plain);
  close(irq);
  if (plain) {
    /* The outer length is body length; its tag is not the inner opcode. */
    uint8_t sum = (uint8_t)(IMAGE_C0_BODY & 0xff) + (IMAGE_C0_BODY >> 8);
    for (size_t i = 0; i < io->length; i++)
      sum += io->input[i];
    bool skipped = !ret && io->input[IMAGE_C0_BODY - 1] == 0x88;
    if (!ret)
      report_plain_image(io->input);
    mbedtls_platform_zeroize(io->input, sizeof(io->input));
    printf("capture_plain_checksum=%s\n", skipped               ? "skipped"
                                          : !ret && sum == 0xaa ? "valid"
                                                                : "unverified");
    puts(ret ? "result=capture_plain_frame_incomplete"
             : "result=capture_plain_frame_received");
    return ret;
  }
  if (ret) {
    puts("result=capture_record_unavailable");
    return -1;
  }
  uint8_t image[IMAGE_PLAINTEXT];
  ret = mbedtls_ssl_read(tls, image, sizeof(image));
  bool valid = ret == IMAGE_PLAINTEXT &&
               !memcmp(image, "\x20\x0a\x1e\x00", 4) &&
               mbedtls_ssl_get_bytes_avail(tls) == 0;
  mbedtls_platform_zeroize(image, sizeof(image));
  if (!valid)
    printf("capture_tls_read=%d\nresult=capture_image_unverified\n", ret);
  else
    puts("result=capture_image_verified");
  return valid ? 0 : -1;
}

int gxfp_session(int fd, const uint8_t *hello, size_t length, bool capture,
                 uint16_t counter) {
  struct link io = {
      .fd = fd, .counter = counter, .start = sensor_milliseconds()};
  if (io.start < 0 || length > 252 || !length)
    return 1;
  memcpy(io.input, hello, length);
  io.length = length;
  uint8_t key[32];
  if (load_key(key) != 0) {
    mbedtls_platform_zeroize(key, sizeof(key));
    puts("result=invalid_local_psk_file");
    return 1;
  }
  mbedtls_ssl_config config;
  mbedtls_ssl_context tls;
  mbedtls_ssl_config_init(&config);
  mbedtls_ssl_init(&tls);
  static const int suites[] = {MBEDTLS_TLS_PSK_WITH_AES_128_CBC_SHA256, 0};
  static const uint8_t identity[] = "Client_identity";
  int ret = psa_crypto_init();
  if (!ret)
    ret = mbedtls_ssl_config_defaults(&config, MBEDTLS_SSL_IS_SERVER,
                                      MBEDTLS_SSL_TRANSPORT_STREAM,
                                      MBEDTLS_SSL_PRESET_DEFAULT);
  if (!ret)
    ret = mbedtls_ssl_conf_psk(&config, key, sizeof(key), identity,
                               sizeof(identity) - 1);
  mbedtls_platform_zeroize(key, sizeof(key));
  if (!ret) {
    mbedtls_ssl_conf_rng(&config, random_bytes, NULL);
    mbedtls_ssl_conf_min_tls_version(&config, MBEDTLS_SSL_VERSION_TLS1_2);
    mbedtls_ssl_conf_max_tls_version(&config, MBEDTLS_SSL_VERSION_TLS1_2);
    mbedtls_ssl_conf_ciphersuites(&config, suites);
    ret = mbedtls_ssl_setup(&tls, &config);
  }
  if (!ret) {
    mbedtls_ssl_set_bio(&tls, &io, send_tls, receive_tls, NULL);
    ret = mbedtls_ssl_handshake(&tls);
  }
  printf("tls_records_sent=%u\ntls_records_received=%u\n", io.sent,
         io.received);
  if (ret)
    printf("tls_error=%d\nresult=tls_handshake_failed\n", ret);
  else {
    puts("result=tls_handshake_verified");
    if (capture)
      ret = capture_image(&io, &tls);
  }
  if (capture) {
    int cleanup = sensor_send(fd, QUERY_TLS_END, io.counter, 0);
    printf("tls_cleanup_sent=%s\n", cleanup == 0 ? "yes" : "no");
    if (!ret && cleanup != 0)
      ret = cleanup;
  }
  mbedtls_ssl_free(&tls);
  mbedtls_ssl_config_free(&config);
  return ret ? 2 : 0;
}
