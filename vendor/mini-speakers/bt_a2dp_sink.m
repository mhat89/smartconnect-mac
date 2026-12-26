// bt_a2dp_sink.m
// Native macOS Bluetooth A2DP 1.3 Audio Sink (SBC + AAC-LC) -> Snapcast FIFO
// Works with SIP enabled by disabling bluetoothd's built-in A2DP Source via:
//   ~/dev/bt-a2dp-sink/enable-bt-sink.sh

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <objc/runtime.h>
#import <objc/message.h>

#include <libavcodec/avcodec.h>
#include <libavutil/opt.h>
#include <libavutil/channel_layout.h>
#include <libswresample/swresample.h>

#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <errno.h>
#include <math.h>

#include "direct_audio.h"
#include "web_ui.h"

extern int IOBluetoothPreferenceSetDiscoverableState(int state);
extern int IOBluetoothPreferenceGetDiscoverableState(void);

// AVDTP & AVCTP (AVRCP) constants
#define AVDTP_PSM           0x0019
#define AVCTP_PSM           0x0017
#define AVDTP_PKT_SINGLE    0x00
#define AVDTP_PKT_START     0x01
#define AVDTP_PKT_CONTINUE  0x02
#define AVDTP_PKT_END       0x03

#define AVDTP_MSG_COMMAND   0x00
#define AVDTP_MSG_GEN_REJ   0x01
#define AVDTP_MSG_ACCEPT    0x02
#define AVDTP_MSG_REJECT    0x03

#define AVDTP_DISCOVER              0x01
#define AVDTP_GET_CAPABILITIES      0x02
#define AVDTP_SET_CONFIGURATION     0x03
#define AVDTP_GET_CONFIGURATION     0x04
#define AVDTP_RECONFIGURE           0x05
#define AVDTP_OPEN                  0x06
#define AVDTP_START                 0x07
#define AVDTP_CLOSE                 0x08
#define AVDTP_SUSPEND               0x09
#define AVDTP_ABORT                 0x0A
#define AVDTP_SECURITY_CONTROL      0x0B
#define AVDTP_GET_ALL_CAPABILITIES  0x0C
#define AVDTP_DELAYREPORT           0x0D

#define SEID_SBC 1
#define SEID_AAC 2

#define OUT_SAMPLE_RATE 48000
#define OUT_CHANNELS    2

static void logmsg(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void logmsg(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    localtime_r(&ts.tv_sec, &tm);
    fprintf(stdout, "%02d:%02d:%02d.%03ld %s\n",
            tm.tm_hour, tm.tm_min, tm.tm_sec, ts.tv_nsec / 1000000L,
            [s UTF8String]);
    fflush(stdout);
}

// ---------------------------------------------------------------------------
// Thread-safe PCM Ring Buffer -> Snapcast TCP (or FIFO/file) Writer Thread
// Supports tcp://host:port (default 127.0.0.1:4953) OR file/FIFO path.
// ---------------------------------------------------------------------------
#define RING_SIZE (1024 * 1024)

typedef struct {
    uint8_t buf[RING_SIZE];
    size_t head;
    size_t tail;
    size_t count;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int running;
    int close_requested;
    int use_tcp;
    char tcp_host[64];
    int tcp_port;
    char fifo_path[256];
    int out_fd;
    pthread_t thread;
} PcmFifoWriter;

static int open_tcp_output(const char *host, int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
        close(fd);
        return -1;
    }
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void *fifo_writer_main(void *arg) {
    PcmFifoWriter *w = (PcmFifoWriter *)arg;
    uint8_t chunk[16384];

    while (w->running) {
        pthread_mutex_lock(&w->mu);
        while (w->running && w->count == 0 && !w->close_requested) {
            pthread_cond_wait(&w->cv, &w->mu);
        }
        if (!w->running) {
            pthread_mutex_unlock(&w->mu);
            break;
        }
        if (w->close_requested) {
            w->close_requested = 0;
            w->head = w->tail = w->count = 0;
            pthread_mutex_unlock(&w->mu);
            if (w->out_fd >= 0) {
                close(w->out_fd);
                w->out_fd = -1;
                logmsg(@"Closed PCM output connection (stream paused/idle)");
            }
            continue;
        }
        size_t to_read = w->count < sizeof(chunk) ? w->count : sizeof(chunk);
        size_t first = RING_SIZE - w->tail;
        if (first > to_read) first = to_read;
        memcpy(chunk, w->buf + w->tail, first);
        if (to_read > first) {
            memcpy(chunk + first, w->buf, to_read - first);
        }
        w->tail = (w->tail + to_read) % RING_SIZE;
        w->count -= to_read;
        pthread_mutex_unlock(&w->mu);

        if (w->out_fd < 0) {
            if (w->use_tcp) {
                w->out_fd = open_tcp_output(w->tcp_host, w->tcp_port);
                if (w->out_fd < 0) {
                    usleep(50000);
                    continue;
                }
                logmsg(@"Connected PCM output to Snapcast TCP %s:%d (fd=%d)",
                       w->tcp_host, w->tcp_port, w->out_fd);
            } else {
                w->out_fd = open(w->fifo_path, O_WRONLY | O_NONBLOCK);
                if (w->out_fd < 0) {
                    usleep(20000);
                    continue;
                }
                int flags = fcntl(w->out_fd, F_GETFL, 0);
                if (flags >= 0) fcntl(w->out_fd, F_SETFL, flags & ~O_NONBLOCK);
                logmsg(@"Opened PCM output FIFO %s (fd=%d)", w->fifo_path, w->out_fd);
            }
        }

        size_t off = 0;
        while (off < to_read && w->running) {
            ssize_t n = w->use_tcp
                ? send(w->out_fd, chunk + off, to_read - off, 0)
                : write(w->out_fd, chunk + off, to_read - off);
            if (n > 0) {
                off += (size_t)n;
            } else if (n < 0 && errno == EINTR) {
                continue;
            } else {
                logmsg(@"PCM output write error (errno=%d), will reconnect...", errno);
                close(w->out_fd);
                w->out_fd = -1;
                break;
            }
        }
    }

    if (w->out_fd >= 0) {
        close(w->out_fd);
        w->out_fd = -1;
    }
    return NULL;
}

static void pcm_writer_init_tcp(PcmFifoWriter *w, const char *host, int port) {
    memset(w, 0, sizeof(*w));
    w->use_tcp = 1;
    strncpy(w->tcp_host, host, sizeof(w->tcp_host) - 1);
    w->tcp_port = port;
    snprintf(w->fifo_path, sizeof(w->fifo_path), "tcp://%s:%d", host, port);
    w->out_fd = -1;
    w->running = 1;
    pthread_mutex_init(&w->mu, NULL);
    pthread_cond_init(&w->cv, NULL);
    pthread_create(&w->thread, NULL, fifo_writer_main, w);
}

static void pcm_writer_init(PcmFifoWriter *w, const char *fifo_path) {
    memset(w, 0, sizeof(*w));
    w->use_tcp = 0;
    strncpy(w->fifo_path, fifo_path, sizeof(w->fifo_path) - 1);
    w->out_fd = -1;
    w->running = 1;
    pthread_mutex_init(&w->mu, NULL);
    pthread_cond_init(&w->cv, NULL);
    pthread_create(&w->thread, NULL, fifo_writer_main, w);
}

static void pcm_writer_push(PcmFifoWriter *w, const uint8_t *data, size_t len) {
    if (len == 0) return;
    pthread_mutex_lock(&w->mu);
    w->close_requested = 0;
    if (len > RING_SIZE) {
        data += (len - RING_SIZE);
        len = RING_SIZE;
    }
    if (w->count + len > RING_SIZE) {
        size_t drop = (w->count + len) - RING_SIZE;
        w->tail = (w->tail + drop) % RING_SIZE;
        w->count -= drop;
    }
    size_t first = RING_SIZE - w->head;
    if (first > len) first = len;
    memcpy(w->buf + w->head, data, first);
    if (len > first) {
        memcpy(w->buf, data + first, len - first);
    }
    w->head = (w->head + len) % RING_SIZE;
    w->count += len;
    pthread_cond_signal(&w->cv);
    pthread_mutex_unlock(&w->mu);
}

static void pcm_writer_flush(PcmFifoWriter *w) {
    pthread_mutex_lock(&w->mu);
    w->head = w->tail = w->count = 0;
    pthread_mutex_unlock(&w->mu);
}

static void pcm_writer_disconnect(PcmFifoWriter *w) {
    pthread_mutex_lock(&w->mu);
    w->head = w->tail = w->count = 0;
    w->close_requested = 1;
    pthread_cond_signal(&w->cv);
    pthread_mutex_unlock(&w->mu);
}

static void pcm_writer_shutdown(PcmFifoWriter *w) {
    pthread_mutex_lock(&w->mu);
    w->running = 0;
    pthread_cond_signal(&w->cv);
    pthread_mutex_unlock(&w->mu);
    pthread_join(w->thread, NULL);
    pthread_mutex_destroy(&w->mu);
    pthread_cond_destroy(&w->cv);
}

// ---------------------------------------------------------------------------
// Direct Low-Latency Stereo Output: Local CoreAudio (Right) + UDP (Left)
// Bypasses Snapcast's 300ms buffer for ~35-40ms total stereo latency!
// ---------------------------------------------------------------------------
typedef struct {
    DirectAudioPlayer localR;
    int udp_fd;
    struct sockaddr_in peer_addr;
    char peer_desc[128];
    int has_peer;
    BtUdpCrypto crypto;
    uint8_t session_salt[6];
    uint32_t stream_id;
    uint32_t seq;
    double target_ms;
    _Atomic uint32_t target_gain_q16; // fixed-point 0..65536 (1.0 = 65536)
    double cur_gain;
    int16_t *monoL;
    int16_t *monoR;
    int mono_cap;
    int stereo_split;
    uint64_t udp_pkts_sent;
    // Left-peer encrypted UDP heartbeat telemetry
    uint32_t ping_seq;
    uint64_t last_ping_sent_us;
    uint64_t last_pong_ms;
    double   peer_rtt_ms;
    double   peer_fill_ms;
    double   peer_hw_lat_ms;
    uint32_t peer_underruns;
    uint32_t peer_drops;
    int      peer_online;
    int initialized;
} DirectStereoOutput;

static int direct_stereo_init(DirectStereoOutput *d, const char *peer_host, int peer_port,
                              double latency_ms, int stereo_split, const char *key_file) {
    memset(d, 0, sizeof(*d));
    d->udp_fd = -1;
    d->target_ms = latency_ms;
    d->stereo_split = stereo_split;
    bt_udp_make_salt(d->session_salt);
    atomic_store(&d->target_gain_q16, 65536u);
    d->cur_gain = 1.0;

    if (key_file && key_file[0]) {
        int krc = bt_udp_crypto_load_keyfile(&d->crypto, key_file);
        if (krc != 0) {
            logmsg(@"ERROR: Failed to load --key-file '%s' (rc=%d; need >= 32 random bytes or 64 hex chars)",
                   key_file, krc);
            return -10;
        }
    }

    int rc = direct_audio_init(&d->localR, latency_ms, "Local-Right");
    if (rc != 0) {
        logmsg(@"ERROR: direct_audio_init failed (%d)", rc);
        return rc;
    }

    if (peer_host && peer_host[0] != '\0') {
        struct addrinfo hints, *res = NULL;
        memset(&hints, 0, sizeof(hints));
        hints.ai_family = AF_INET;
        hints.ai_socktype = SOCK_DGRAM;
        char portStr[16];
        snprintf(portStr, sizeof(portStr), "%d", peer_port);
        if (getaddrinfo(peer_host, portStr, &hints, &res) == 0 && res) {
            d->udp_fd = socket(AF_INET, SOCK_DGRAM, 0);
            if (d->udp_fd >= 0) {
                int sndbuf = 262144;
                setsockopt(d->udp_fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
                int uflags = fcntl(d->udp_fd, F_GETFL, 0);
                if (uflags >= 0) fcntl(d->udp_fd, F_SETFL, uflags | O_NONBLOCK);
                direct_udp_set_realtime_qos(d->udp_fd);
                memcpy(&d->peer_addr, res->ai_addr, sizeof(d->peer_addr));
                d->has_peer = 1;
                char ipbuf[INET_ADDRSTRLEN] = {0};
                inet_ntop(AF_INET, &d->peer_addr.sin_addr, ipbuf, sizeof(ipbuf));
                snprintf(d->peer_desc, sizeof(d->peer_desc), "%s:%d", ipbuf, peer_port);
            }
            freeaddrinfo(res);
        } else {
            logmsg(@"WARNING: Could not resolve UDP peer '%s:%d' (local speaker only)", peer_host, peer_port);
        }
    }

    d->initialized = 1;
    logmsg(@"Direct CoreAudio ready: target=%.1f ms | hw_lat=%.2f ms (dev=%u stream=%u safe=%u io=%u) | buf=%.2f ms | peer=%s | crypto=%s",
           d->localR.target_total_ms,
           d->localR.hw_latency_frames * 1000.0 / DIRECT_SAMPLE_RATE,
           d->localR.dev_latency_frames, d->localR.stream_latency_frames,
           d->localR.safety_offset_frames, d->localR.io_buffer_frames,
           d->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE,
           d->has_peer ? d->peer_desc : "none",
           d->crypto.enabled ? "AES-256-CTR+HMAC-SHA256" : "OFF");
    return 0;
}

static void direct_stereo_set_avrcp_volume(DirectStereoOutput *d, uint8_t vol) {
    if (!d || !d->initialized) return;
    double gain = (vol == 0) ? 0.0 : pow((double)vol / 127.0, 2.2);
    if (gain < 0.0) gain = 0.0;
    if (gain > 1.0) gain = 1.0;
    atomic_store_explicit(&d->target_gain_q16, (uint32_t)lrint(gain * 65536.0), memory_order_release);
}

static void direct_stereo_reset_gain(DirectStereoOutput *d) {
    if (!d || !d->initialized) return;
    atomic_store_explicit(&d->target_gain_q16, 65536u, memory_order_release);
    d->cur_gain = 1.0;
}

static void direct_stereo_send_ctrl(DirectStereoOutput *d, uint16_t flags) {
    if (!d->has_peer || d->udp_fd < 0) return;
    uint8_t pkt[sizeof(BtUdpHeader) + BT_UDP_TAG_LEN];
    BtUdpHeader hdr;
    hdr.magic         = htonl(BT_UDP_MAGIC);
    hdr.stream_id     = htonl(d->stream_id);
    hdr.seq           = htonl(d->seq++);
    hdr.num_frames    = htons(0);
    hdr.flags         = htons((uint16_t)(flags | (d->crypto.enabled ? BT_UDP_FLAG_ENC : 0)));
    hdr.target_ms_x10 = htons((uint16_t)lrint(d->target_ms * 10.0));
    hdr.reserved      = 0;
    memcpy(hdr.session_salt, d->session_salt, 6);
    hdr.salt_pad      = 0;
    memcpy(pkt, &hdr, sizeof(hdr));
    size_t pkt_len = bt_udp_seal_packet(&d->crypto, pkt, 0);
    if (pkt_len > 0) {
        sendto(d->udp_fd, pkt, pkt_len, 0, (struct sockaddr *)&d->peer_addr, sizeof(d->peer_addr));
    }
}

static void direct_stereo_send_ping(DirectStereoOutput *d) {
    if (!d || !d->has_peer || d->udp_fd < 0) return;
    uint8_t pkt[sizeof(BtUdpHeader) + BT_UDP_TAG_LEN];
    BtUdpHeader hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic         = htonl(BT_UDP_MAGIC);
    hdr.stream_id     = htonl(0xFFFEu);
    hdr.seq           = htonl(++d->ping_seq);
    hdr.num_frames    = htons(0);
    hdr.flags         = htons((uint16_t)(BT_UDP_FLAG_PING | (d->crypto.enabled ? BT_UDP_FLAG_ENC : 0)));
    hdr.target_ms_x10 = htons((uint16_t)lrint(d->target_ms * 10.0));
    memcpy(hdr.session_salt, d->session_salt, 6);
    memcpy(pkt, &hdr, sizeof(hdr));
    size_t pkt_len = bt_udp_seal_packet(&d->crypto, pkt, 0);
    if (pkt_len > 0) {
        d->last_ping_sent_us = direct_now_us();
        sendto(d->udp_fd, pkt, pkt_len, 0, (struct sockaddr *)&d->peer_addr, sizeof(d->peer_addr));
    }
}

static void direct_stereo_sync_peer_webui(DirectStereoOutput *d, WebUiServer *webUi) {
    if (!d || !webUi || !webUi->running) return;
    uint64_t now = direct_now_ms();
    int online = (d->last_pong_ms > 0 && (now - d->last_pong_ms) < 6500u) ? 1 : 0;
    d->peer_online = online;
    pthread_mutex_lock(&webUi->state.mu);
    webUi->state.peer_online    = online;
    webUi->state.peer_rtt_ms    = online ? d->peer_rtt_ms : 0.0;
    webUi->state.peer_fill_ms   = online ? d->peer_fill_ms : 0.0;
    webUi->state.peer_hw_lat_ms = online ? d->peer_hw_lat_ms : 0.0;
    webUi->state.peer_underruns = d->peer_underruns;
    webUi->state.peer_drops     = d->peer_drops;
    pthread_mutex_unlock(&webUi->state.mu);
}

static void direct_stereo_drain_pongs(DirectStereoOutput *d, WebUiServer *webUi) {
    if (!d || !d->has_peer || d->udp_fd < 0) return;
    uint8_t buf[sizeof(BtUdpHeader) + sizeof(BtUdpPongPayload) + BT_UDP_TAG_LEN + 32];
    for (;;) {
        struct sockaddr_in src;
        socklen_t slen = sizeof(src);
        ssize_t n = recvfrom(d->udp_fd, buf, sizeof(buf), MSG_DONTWAIT, (struct sockaddr *)&src, &slen);
        if (n < (ssize_t)(sizeof(BtUdpHeader) + sizeof(BtUdpPongPayload))) break;
        if (src.sin_addr.s_addr != d->peer_addr.sin_addr.s_addr) continue;

        BtUdpHeader hdr;
        memcpy(&hdr, buf, sizeof(hdr));
        if (ntohl(hdr.magic) != BT_UDP_MAGIC) continue;
        uint16_t flags = ntohs(hdr.flags);
        uint16_t nf = ntohs(hdr.num_frames);
        if (!(flags & BT_UDP_FLAG_PONG) || nf != (sizeof(BtUdpPongPayload) / sizeof(int16_t))) continue;
        if (d->crypto.enabled) {
            if (!(flags & BT_UDP_FLAG_ENC)) continue;
            if (bt_udp_open_packet(&d->crypto, buf, (size_t)n, sizeof(BtUdpPongPayload)) != 0) continue;
        }
        BtUdpPongPayload pl;
        memcpy(&pl, buf + sizeof(BtUdpHeader), sizeof(pl));
        uint64_t nowUs = direct_now_us();
        if (ntohl(hdr.seq) == d->ping_seq && d->last_ping_sent_us > 0 && nowUs >= d->last_ping_sent_us) {
            double rtt = (double)(nowUs - d->last_ping_sent_us) / 1000.0;
            if (rtt < 250.0) d->peer_rtt_ms = rtt;
        }
        d->last_pong_ms   = direct_now_ms();
        d->peer_underruns = ntohl(pl.underruns);
        d->peer_drops     = ntohl(pl.drops);
        d->peer_fill_ms   = (double)ntohs(pl.fill_ms_x10) / 10.0;
        d->peer_hw_lat_ms = (double)ntohs(pl.hw_lat_ms_x10) / 10.0;
        direct_stereo_sync_peer_webui(d, webUi);
    }
}

static void direct_stereo_start(DirectStereoOutput *d) {
    if (!d || !d->initialized) return;
    bt_udp_make_salt(d->session_salt);
    d->stream_id++;
    if (d->stream_id == 0 || d->stream_id > 0xFFFFu) {
        d->stream_id = 1;
    }
    d->seq = 0;
    d->udp_pkts_sent = 0;
    d->localR.underruns = 0;
    d->localR.overruns = 0;
    // Wake both AudioUnits simultaneously BEFORE first audio frames arrive
    direct_stereo_send_ctrl(d, BT_UDP_FLAG_RESET);
    direct_audio_prepare(&d->localR);
}

static void direct_stereo_stop(DirectStereoOutput *d) {
    if (!d || !d->initialized) return;
    direct_stereo_send_ctrl(d, BT_UDP_FLAG_STOP);
    direct_stereo_send_ctrl(d, BT_UDP_FLAG_STOP); // redundant in case of UDP drop
    direct_audio_stop(&d->localR);
}

static void direct_stereo_push(DirectStereoOutput *d, const int16_t *interleaved_lr, int num_samples) {
    if (!d || !d->initialized || num_samples <= 0) return;
    if (num_samples > d->mono_cap) {
        d->monoL = (int16_t *)realloc(d->monoL, (size_t)num_samples * sizeof(int16_t));
        d->monoR = (int16_t *)realloc(d->monoR, (size_t)num_samples * sizeof(int16_t));
        d->mono_cap = num_samples;
    }

    double target_gain = (double)atomic_load_explicit(&d->target_gain_q16, memory_order_acquire) / 65536.0;
    double g = d->cur_gain;

    for (int i = 0; i < num_samples; i++) {
        // Smooth per-sample volume ramp (~10 ms time constant) -> click-free AVRCP volume
        g += (target_gain - g) * 0.002;
        double l = (double)interleaved_lr[i * 2];
        double r = (double)interleaved_lr[i * 2 + 1];
        if (!d->stereo_split) {
            double m = 0.5 * (l + r);
            l = m;
            r = m;
        }
        int32_t sl = (int32_t)lrint(l * g);
        int32_t sr = (int32_t)lrint(r * g);
        if (sl > 32767) sl = 32767; else if (sl < -32768) sl = -32768;
        if (sr > 32767) sr = 32767; else if (sr < -32768) sr = -32768;
        d->monoL[i] = (int16_t)sl;
        d->monoR[i] = (int16_t)sr;
    }
    d->cur_gain = g;

    // Single-Mac mode: play full L+R stereo locally.
    // Dual-Mac mode: play Right locally and send Left over LAN UDP in 240-frame (5ms) packets.
    if (d->has_peer && d->udp_fd >= 0) {
        direct_audio_push(&d->localR, d->monoR, (size_t)num_samples);
    } else {
        direct_audio_push_stereo(&d->localR, d->monoL, d->monoR, (size_t)num_samples);
    }

    if (d->has_peer && d->udp_fd >= 0) {
        uint8_t pkt[sizeof(BtUdpHeader) + BT_UDP_MAX_FRAMES * sizeof(int16_t) + BT_UDP_TAG_LEN];
        int off = 0;
        const int chunkMax = 240; // 5.0 ms = 480 B payload (well under Ethernet MTU)
        while (off < num_samples) {
            int n = num_samples - off;
            if (n > chunkMax) n = chunkMax;
            BtUdpHeader hdr;
            hdr.magic         = htonl(BT_UDP_MAGIC);
            hdr.stream_id     = htonl(d->stream_id);
            hdr.seq           = htonl(d->seq++);
            hdr.num_frames    = htons((uint16_t)n);
            hdr.flags         = htons((uint16_t)(d->crypto.enabled ? BT_UDP_FLAG_ENC : 0));
            hdr.target_ms_x10 = htons((uint16_t)lrint(d->target_ms * 10.0));
            hdr.reserved      = 0;
            memcpy(hdr.session_salt, d->session_salt, 6);
            hdr.salt_pad      = 0;
            size_t payload_len = (size_t)n * sizeof(int16_t);
            memcpy(pkt, &hdr, sizeof(hdr));
            memcpy(pkt + sizeof(hdr), d->monoL + off, payload_len);
            size_t pkt_len = bt_udp_seal_packet(&d->crypto, pkt, payload_len);
            if (pkt_len > 0) {
                sendto(d->udp_fd, pkt, pkt_len, 0,
                       (struct sockaddr *)&d->peer_addr, sizeof(d->peer_addr));
                d->udp_pkts_sent++;
            }
            off += n;
        }
    }
}

static void direct_stereo_shutdown(DirectStereoOutput *d) {
    if (!d || !d->initialized) return;
    direct_stereo_stop(d);
    direct_audio_shutdown(&d->localR);
    if (d->udp_fd >= 0) {
        close(d->udp_fd);
        d->udp_fd = -1;
    }
    free(d->monoL); d->monoL = NULL;
    free(d->monoR); d->monoR = NULL;
    d->mono_cap = 0;
    d->initialized = 0;
}

// ---------------------------------------------------------------------------
// Zero-Latency 4-Band Biquad EQ + Soft Limiter (tuned for Mac mini speakers)
// ---------------------------------------------------------------------------
typedef struct {
    double b0, b1, b2, a1, a2;
    double z1[2], z2[2]; // per-channel DF-II transposed state
} Biquad;

typedef struct {
    Biquad hpf;      // High-pass (protects tiny speakers from sub-bass excursion)
    Biquad warmth;   // Low-mid punch peaking EQ
    Biquad debox;    // Midrange de-boxiness cut
    Biquad air;      // High-shelf presence / air
    // Psychoacoustic Virtual Bass (missing-fundamental 2nd/3rd harmonic synthesis, 0 ms lag)
    Biquad sub_hpf;  // 38 Hz HPF (strips DC/infrasonic before harmonic synthesis)
    Biquad sub_lpf;  // 115 Hz LPF (extracts sub-bass Mac mini drivers cannot reproduce)
    Biquad harm_bpf; // 185 Hz BPF (isolates warm 120-260 Hz harmonics & strips DC)
    // Mid/Side Stereo Widening (widens >300 Hz while keeping bass mono-centered, 0 ms lag)
    Biquad side_hpf; // 300 Hz HPF on Side channel
    double vbass_mix;
    double stereo_width;
    double comp_env; // Smooth RMS/peak envelope for gentle dynamic leveling
    int comp_enabled;
    int enabled;
} MiniSpeakerEQ;

static void biquad_set_hpf(Biquad *q, double fs, double fc, double Q) {
    memset(q, 0, sizeof(*q));
    double w0 = 2.0 * M_PI * fc / fs;
    double cw = cos(w0), sw = sin(w0);
    double alpha = sw / (2.0 * Q);
    double a0 = 1.0 + alpha;
    q->b0 = ((1.0 + cw) * 0.5) / a0;
    q->b1 = (-(1.0 + cw)) / a0;
    q->b2 = ((1.0 + cw) * 0.5) / a0;
    q->a1 = (-2.0 * cw) / a0;
    q->a2 = (1.0 - alpha) / a0;
}

static void biquad_set_lpf(Biquad *q, double fs, double fc, double Q) {
    memset(q, 0, sizeof(*q));
    double w0 = 2.0 * M_PI * fc / fs;
    double cw = cos(w0), sw = sin(w0);
    double alpha = sw / (2.0 * Q);
    double a0 = 1.0 + alpha;
    q->b0 = ((1.0 - cw) * 0.5) / a0;
    q->b1 = (1.0 - cw) / a0;
    q->b2 = ((1.0 - cw) * 0.5) / a0;
    q->a1 = (-2.0 * cw) / a0;
    q->a2 = (1.0 - alpha) / a0;
}

static void biquad_set_bpf(Biquad *q, double fs, double fc, double Q) {
    memset(q, 0, sizeof(*q));
    double w0 = 2.0 * M_PI * fc / fs;
    double cw = cos(w0), sw = sin(w0);
    double alpha = sw / (2.0 * Q);
    double a0 = 1.0 + alpha;
    q->b0 = alpha / a0;
    q->b1 = 0.0;
    q->b2 = -alpha / a0;
    q->a1 = (-2.0 * cw) / a0;
    q->a2 = (1.0 - alpha) / a0;
}

static void biquad_set_peak(Biquad *q, double fs, double fc, double Q, double dBgain) {
    memset(q, 0, sizeof(*q));
    double A = pow(10.0, dBgain / 40.0);
    double w0 = 2.0 * M_PI * fc / fs;
    double cw = cos(w0), sw = sin(w0);
    double alpha = sw / (2.0 * Q);
    double a0 = 1.0 + alpha / A;
    q->b0 = (1.0 + alpha * A) / a0;
    q->b1 = (-2.0 * cw) / a0;
    q->b2 = (1.0 - alpha * A) / a0;
    q->a1 = (-2.0 * cw) / a0;
    q->a2 = (1.0 - alpha / A) / a0;
}

static void biquad_set_highshelf(Biquad *q, double fs, double fc, double S, double dBgain) {
    memset(q, 0, sizeof(*q));
    double A = pow(10.0, dBgain / 40.0);
    double w0 = 2.0 * M_PI * fc / fs;
    double cw = cos(w0), sw = sin(w0);
    double alpha = (sw / 2.0) * sqrt((A + 1.0 / A) * (1.0 / S - 1.0) + 2.0);
    double sqA2 = 2.0 * sqrt(A) * alpha;
    double a0 = (A + 1.0) - (A - 1.0) * cw + sqA2;
    q->b0 = (A * ((A + 1.0) + (A - 1.0) * cw + sqA2)) / a0;
    q->b1 = (-2.0 * A * ((A - 1.0) + (A + 1.0) * cw)) / a0;
    q->b2 = (A * ((A + 1.0) + (A - 1.0) * cw - sqA2)) / a0;
    q->a1 = (2.0 * ((A - 1.0) - (A + 1.0) * cw)) / a0;
    q->a2 = ((A + 1.0) - (A - 1.0) * cw - sqA2) / a0;
}

static inline double biquad_step(Biquad *q, int ch, double x) {
    double y = q->b0 * x + q->z1[ch];
    q->z1[ch] = q->b1 * x - q->a1 * y + q->z2[ch];
    q->z2[ch] = q->b2 * x - q->a2 * y;
    return y;
}

static void mini_eq_set_preset(MiniSpeakerEQ *eq, const char *preset) {
    eq->comp_env = 0.0;
    biquad_set_hpf(&eq->sub_hpf, OUT_SAMPLE_RATE, 38.0, 0.707);
    biquad_set_lpf(&eq->sub_lpf, OUT_SAMPLE_RATE, 115.0, 0.707);
    biquad_set_bpf(&eq->harm_bpf, OUT_SAMPLE_RATE, 185.0, 0.85);
    biquad_set_hpf(&eq->side_hpf, OUT_SAMPLE_RATE, 300.0, 0.707);

    if (!preset || strcmp(preset, "mini") == 0) {
        eq->enabled = 1;
        biquad_set_hpf(&eq->hpf, OUT_SAMPLE_RATE, 120.0, 0.707);
        biquad_set_peak(&eq->warmth, OUT_SAMPLE_RATE, 210.0, 1.1, 2.5);
        biquad_set_peak(&eq->debox, OUT_SAMPLE_RATE, 1100.0, 1.2, -2.5);
        biquad_set_highshelf(&eq->air, OUT_SAMPLE_RATE, 6000.0, 0.7, 2.0);
        eq->vbass_mix = 0.28;
        eq->stereo_width = 1.18;
        eq->comp_enabled = 1;
    } else if (strcmp(preset, "gaming") == 0) {
        eq->enabled = 1;
        biquad_set_hpf(&eq->hpf, OUT_SAMPLE_RATE, 115.0, 0.707);
        biquad_set_peak(&eq->warmth, OUT_SAMPLE_RATE, 200.0, 1.0, 3.0);
        biquad_set_peak(&eq->debox, OUT_SAMPLE_RATE, 1050.0, 1.2, -3.0);
        biquad_set_highshelf(&eq->air, OUT_SAMPLE_RATE, 4500.0, 0.7, 2.8);
        eq->vbass_mix = 0.36;
        eq->stereo_width = 1.30;
        eq->comp_enabled = 1;
    } else if (strcmp(preset, "warm") == 0) {
        eq->enabled = 1;
        biquad_set_hpf(&eq->hpf, OUT_SAMPLE_RATE, 100.0, 0.707);
        biquad_set_peak(&eq->warmth, OUT_SAMPLE_RATE, 190.0, 1.0, 4.0);
        biquad_set_peak(&eq->debox, OUT_SAMPLE_RATE, 1200.0, 1.2, -1.5);
        biquad_set_highshelf(&eq->air, OUT_SAMPLE_RATE, 6000.0, 0.7, 0.5);
        eq->vbass_mix = 0.34;
        eq->stereo_width = 1.12;
        eq->comp_enabled = 1;
    } else if (strcmp(preset, "basscut") == 0) {
        eq->enabled = 1;
        biquad_set_hpf(&eq->hpf, OUT_SAMPLE_RATE, 190.0, 0.707);
        biquad_set_peak(&eq->warmth, OUT_SAMPLE_RATE, 240.0, 1.0, -3.0);
        biquad_set_peak(&eq->debox, OUT_SAMPLE_RATE, 1100.0, 1.2, -1.5);
        biquad_set_highshelf(&eq->air, OUT_SAMPLE_RATE, 5500.0, 0.7, 2.0);
        eq->vbass_mix = 0.0;
        eq->stereo_width = 1.08;
        eq->comp_enabled = 1;
    } else if (strcmp(preset, "vocal") == 0) {
        eq->enabled = 1;
        biquad_set_hpf(&eq->hpf, OUT_SAMPLE_RATE, 150.0, 0.707);
        biquad_set_peak(&eq->warmth, OUT_SAMPLE_RATE, 250.0, 1.0, 0.5);
        biquad_set_peak(&eq->debox, OUT_SAMPLE_RATE, 2500.0, 1.1, 2.5);
        biquad_set_highshelf(&eq->air, OUT_SAMPLE_RATE, 6000.0, 0.7, 2.5);
        eq->vbass_mix = 0.12;
        eq->stereo_width = 1.05;
        eq->comp_enabled = 1;
    } else {
        eq->enabled = 0; // "flat" (pure bit-exact bypass)
        eq->vbass_mix = 0.0;
        eq->stereo_width = 1.0;
        eq->comp_enabled = 0;
    }
}

static void mini_eq_init(MiniSpeakerEQ *eq, int enabled) {
    mini_eq_set_preset(eq, enabled ? "mini" : "flat");
}

static inline int16_t soft_limit_s16(double x) {
    // Soft-knee limiter above 0.88 to prevent tiny-speaker clipping
    const double knee = 0.88;
    double ax = fabs(x);
    if (ax > knee) {
        double excess = (ax - knee) / (1.0 - knee);
        double limited = knee + (1.0 - knee) * tanh(excess);
        x = (x >= 0.0) ? limited : -limited;
    }
    if (x > 0.999) x = 0.999;
    if (x < -0.999) x = -0.999;
    return (int16_t)lrint(x * 32767.0);
}

static void mini_eq_process(MiniSpeakerEQ *eq, int16_t *interleaved, int num_samples) {
    if (!eq->enabled) return;
    // Smooth attack (~1.5 ms) / release (~90 ms) coefficients at 48 kHz
    const double atk = 0.014;
    const double rel = 0.00023;
    const double comp_thresh = 0.55;
    const double comp_ratio = 2.2;
    const double comp_makeup = 1.07;

    for (int i = 0; i < num_samples; i++) {
        double inL = (double)interleaved[i * 2] / 32768.0;
        double inR = (double)interleaved[i * 2 + 1] / 32768.0;

        // 1. Psychoacoustic Virtual Sub-Bass (synthesize 120-260 Hz harmonics from 38-115 Hz sub)
        double vbass = 0.0;
        if (eq->vbass_mix > 0.001) {
            double subIn = 0.5 * (inL + inR);
            double sub = biquad_step(&eq->sub_lpf, 0, biquad_step(&eq->sub_hpf, 0, subIn));
            double harmRaw = fabs(sub) * 0.75 + (tanh(sub * 2.5) - sub) * 0.35;
            vbass = biquad_step(&eq->harm_bpf, 0, harmRaw) * eq->vbass_mix;
        }

        // 2. 4-band Mac mini speaker biquad EQ
        double yL = biquad_step(&eq->hpf, 0, inL) + vbass;
        yL = biquad_step(&eq->warmth, 0, yL);
        yL = biquad_step(&eq->debox, 0, yL);
        yL = biquad_step(&eq->air, 0, yL);

        double yR = biquad_step(&eq->hpf, 1, inR) + vbass;
        yR = biquad_step(&eq->warmth, 1, yR);
        yR = biquad_step(&eq->debox, 1, yR);
        yR = biquad_step(&eq->air, 1, yR);

        // 3. Mid/Side stereo widening above 300 Hz (keeps bass centered & tight)
        if (eq->stereo_width > 1.001) {
            double mid = 0.5 * (yL + yR);
            double side = 0.5 * (yL - yR);
            double sideHi = biquad_step(&eq->side_hpf, 0, side);
            double sideLo = side - sideHi;
            double sideOut = sideLo + sideHi * eq->stereo_width;
            yL = mid + sideOut;
            yR = mid - sideOut;
        }

        // 4. Stereo-linked smooth dynamic compressor + soft peak limiter
        if (eq->comp_enabled) {
            double peak = fabs(yL) > fabs(yR) ? fabs(yL) : fabs(yR);
            double coeff = (peak > eq->comp_env) ? atk : rel;
            eq->comp_env += coeff * (peak - eq->comp_env);
            double gain = comp_makeup;
            if (eq->comp_env > comp_thresh) {
                double over = eq->comp_env / comp_thresh;
                double targetOver = pow(over, 1.0 / comp_ratio);
                gain *= (targetOver / over);
            }
            yL *= gain;
            yR *= gain;
        }

        interleaved[i * 2]     = soft_limit_s16(yL);
        interleaved[i * 2 + 1] = soft_limit_s16(yR);
    }
}

// ---------------------------------------------------------------------------
// FFmpeg Real-Time Decoder (SBC + AAC-LATM -> 48kHz S16LE Stereo + L/R Split)
// ---------------------------------------------------------------------------
typedef struct {
    int codec_seid;
    AVCodecContext *dec_ctx;
    AVCodecParserContext *parser;
    AVPacket *pkt;
    AVFrame *frame;
    SwrContext *swr;
    int swr_in_rate;
    int swr_in_fmt;
    int swr_in_ch;
    uint8_t *out_buf;
    int out_buf_cap;
    int16_t *left_buf;
    int16_t *right_buf;
    int split_cap_samples;
    MiniSpeakerEQ eq;
    int eq_enabled;
    uint64_t decoded_frames;
    uint64_t decoded_bytes;
} AudioDecoder;

static void decoder_close(AudioDecoder *d) {
    if (d->swr) { swr_free(&d->swr); }
    if (d->frame) { av_frame_free(&d->frame); }
    if (d->pkt) { av_packet_free(&d->pkt); }
    if (d->parser) { av_parser_close(d->parser); d->parser = NULL; }
    if (d->dec_ctx) { avcodec_free_context(&d->dec_ctx); }
    if (d->out_buf) { free(d->out_buf); d->out_buf = NULL; d->out_buf_cap = 0; }
    if (d->left_buf) { free(d->left_buf); d->left_buf = NULL; }
    if (d->right_buf) { free(d->right_buf); d->right_buf = NULL; }
    d->split_cap_samples = 0;
    d->swr_in_rate = 0;
    d->swr_in_fmt = -1;
    d->swr_in_ch = 0;
}

static int decoder_init(AudioDecoder *d, int seid, int eq_enabled) {
    decoder_close(d);
    d->codec_seid = seid;
    d->eq_enabled = eq_enabled;
    d->decoded_frames = 0;
    d->decoded_bytes = 0;
    mini_eq_init(&d->eq, eq_enabled);

    enum AVCodecID cid = (seid == SEID_AAC) ? AV_CODEC_ID_AAC_LATM : AV_CODEC_ID_SBC;
    const AVCodec *codec = avcodec_find_decoder(cid);
    if (!codec) {
        logmsg(@"ERROR: FFmpeg decoder not found for codec id %d", cid);
        return -1;
    }

    d->dec_ctx = avcodec_alloc_context3(codec);
    if (!d->dec_ctx) return -1;
    if (avcodec_open2(d->dec_ctx, codec, NULL) < 0) {
        logmsg(@"ERROR: avcodec_open2 failed for %s", codec->name);
        decoder_close(d);
        return -1;
    }

    if (seid == SEID_SBC) {
        d->parser = av_parser_init(AV_CODEC_ID_SBC);
    }

    d->pkt = av_packet_alloc();
    d->frame = av_frame_alloc();
    logmsg(@"Initialized FFmpeg decoder: %s (SEID %d, mini-EQ=%s)",
           codec->name, seid, eq_enabled ? "ON" : "OFF");
    return 0;
}

static void decoder_emit_frames(AudioDecoder *d, PcmFifoWriter *writerR, PcmFifoWriter *writerL, DirectStereoOutput *directOut, WebUiServer *webUi) {
    while (avcodec_receive_frame(d->dec_ctx, d->frame) == 0) {
        int in_rate = d->frame->sample_rate;
        int in_fmt  = d->frame->format;
        int in_ch   = d->frame->ch_layout.nb_channels;

        if (!d->swr || d->swr_in_rate != in_rate || d->swr_in_fmt != in_fmt || d->swr_in_ch != in_ch) {
            if (d->swr) swr_free(&d->swr);
            AVChannelLayout out_layout = AV_CHANNEL_LAYOUT_STEREO;
            int rc = swr_alloc_set_opts2(&d->swr,
                                         &out_layout, AV_SAMPLE_FMT_S16, OUT_SAMPLE_RATE,
                                         &d->frame->ch_layout, (enum AVSampleFormat)in_fmt, in_rate,
                                         0, NULL);
            if (rc < 0 || swr_init(d->swr) < 0) {
                logmsg(@"ERROR: swr_init failed (in=%dHz ch=%d fmt=%d)", in_rate, in_ch, in_fmt);
                continue;
            }
            d->swr_in_rate = in_rate;
            d->swr_in_fmt  = in_fmt;
            d->swr_in_ch   = in_ch;
            if (webUi && webUi->running) {
                pthread_mutex_lock(&webUi->state.mu);
                webUi->state.in_sample_rate = in_rate;
                pthread_mutex_unlock(&webUi->state.mu);
            }
            logmsg(@"Audio stream active: %d Hz, %d ch -> 48000 Hz stereo S16LE (%s)",
                   in_rate, in_ch,
                   directOut ? (directOut->stereo_split ? "Direct CoreAudio+UDP True L/R Stereo" : "Direct CoreAudio+UDP Combined")
                             : (writerL ? "Snapcast True L/R Stereo Split" : "Snapcast Combined"));
        }

        int max_out_samples = (int)av_rescale_rnd(
            swr_get_delay(d->swr, in_rate) + d->frame->nb_samples,
            OUT_SAMPLE_RATE, in_rate, AV_ROUND_UP);
        int need_bytes = max_out_samples * OUT_CHANNELS * 2;
        if (need_bytes > d->out_buf_cap) {
            d->out_buf = (uint8_t *)realloc(d->out_buf, (size_t)need_bytes);
            d->out_buf_cap = need_bytes;
        }
        uint8_t *out_planes[1] = { d->out_buf };
        int out_samples = swr_convert(d->swr, out_planes, max_out_samples,
                                      (const uint8_t **)d->frame->extended_data,
                                      d->frame->nb_samples);
        if (out_samples > 0) {
            int16_t *pcm = (int16_t *)d->out_buf;
            mini_eq_process(&d->eq, pcm, out_samples);
            size_t nbytes = (size_t)out_samples * OUT_CHANNELS * 2;

            if (webUi && webUi->running) {
                double gain = directOut ? directOut->cur_gain : 1.0;
                web_ui_feed_pcm(webUi, pcm, out_samples, gain);
            }

            if (directOut) {
                direct_stereo_push(directOut, pcm, out_samples);
            } else if (writerL) {
                // True stereo split: Left channel -> [L, L] (new mini), Right channel -> [R, R] (old mini)
                if (out_samples > d->split_cap_samples) {
                    d->left_buf  = (int16_t *)realloc(d->left_buf,  (size_t)out_samples * 2 * sizeof(int16_t));
                    d->right_buf = (int16_t *)realloc(d->right_buf, (size_t)out_samples * 2 * sizeof(int16_t));
                    d->split_cap_samples = out_samples;
                }
                for (int i = 0; i < out_samples; i++) {
                    int16_t l = pcm[i * 2];
                    int16_t r = pcm[i * 2 + 1];
                    d->left_buf[i * 2]      = l;
                    d->left_buf[i * 2 + 1]  = l;
                    d->right_buf[i * 2]     = r;
                    d->right_buf[i * 2 + 1] = r;
                }
                pcm_writer_push(writerR, (const uint8_t *)d->right_buf, nbytes);
                pcm_writer_push(writerL, (const uint8_t *)d->left_buf,  nbytes);
            } else if (writerR) {
                pcm_writer_push(writerR, d->out_buf, nbytes);
            }

            d->decoded_frames++;
            d->decoded_bytes += nbytes;
            if (webUi && webUi->running) {
                pthread_mutex_lock(&webUi->state.mu);
                webUi->state.decoded_frames = d->decoded_frames;
                if (directOut) {
                    webUi->state.buf_fill_ms = directOut->localR.ewma_fill * 1000.0 / DIRECT_SAMPLE_RATE;
                    webUi->state.buf_target_ms = directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE;
                    webUi->state.pll_rate = directOut->localR.rate;
                    webUi->state.underruns = directOut->localR.underruns;
                    webUi->state.udp_pkts = directOut->udp_pkts_sent;
                }
                pthread_mutex_unlock(&webUi->state.mu);
            }
            if (d->decoded_frames == 1 || (d->decoded_frames % 500) == 0) {
                if (directOut) {
                    logmsg(@"Streaming direct audio: %llu frames (%.1f KB) | R fill=%.1f/%.1f ms rate=%.6f underruns=%llu | L udp=%llu pkts",
                           d->decoded_frames, (double)d->decoded_bytes / 1024.0,
                           directOut->localR.ewma_fill * 1000.0 / DIRECT_SAMPLE_RATE,
                           directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE,
                           directOut->localR.rate, directOut->localR.underruns,
                           directOut->udp_pkts_sent);
                } else {
                    logmsg(@"Streaming audio: %llu frames decoded (%.1f KB PCM)",
                           d->decoded_frames, (double)d->decoded_bytes / 1024.0);
                }
            }
        }
        av_frame_unref(d->frame);
    }
}

static void decoder_feed_rtp(AudioDecoder *d, const uint8_t *rtp, size_t rtp_len, PcmFifoWriter *writerR, PcmFifoWriter *writerL, DirectStereoOutput *directOut, WebUiServer *webUi) {
    if (!d->dec_ctx || rtp_len < 13) return;

    uint8_t v = (rtp[0] >> 6) & 0x03;
    if (v != 2) return;
    int padding = (rtp[0] >> 5) & 0x01;
    int ext     = (rtp[0] >> 4) & 0x01;
    int cc      = rtp[0] & 0x0F;

    size_t hdr_len = 12 + (size_t)cc * 4;
    if (hdr_len >= rtp_len) return;

    if (ext) {
        if (hdr_len + 4 > rtp_len) return;
        uint16_t ext_words = ((uint16_t)rtp[hdr_len + 2] << 8) | rtp[hdr_len + 3];
        hdr_len += 4 + (size_t)ext_words * 4;
        if (hdr_len >= rtp_len) return;
    }

    size_t payload_len = rtp_len - hdr_len;
    if (padding) {
        uint8_t pad = rtp[rtp_len - 1];
        if (pad >= payload_len) return;
        payload_len -= pad;
    }

    const uint8_t *payload = rtp + hdr_len;

    if (d->codec_seid == SEID_SBC) {
        if (payload_len < 2) return;
        const uint8_t *sbc_data = payload + 1;
        size_t sbc_len = payload_len - 1;

        if (d->parser) {
            while (sbc_len > 0) {
                uint8_t *parsed_data = NULL;
                int parsed_size = 0;
                int used = av_parser_parse2(d->parser, d->dec_ctx,
                                            &parsed_data, &parsed_size,
                                            sbc_data, (int)sbc_len,
                                            AV_NOPTS_VALUE, AV_NOPTS_VALUE, 0);
                if (used < 0) break;
                sbc_data += used;
                sbc_len -= (size_t)used;
                if (parsed_size > 0) {
                    av_packet_unref(d->pkt);
                    if (av_new_packet(d->pkt, parsed_size) == 0) {
                        memcpy(d->pkt->data, parsed_data, (size_t)parsed_size);
                        if (avcodec_send_packet(d->dec_ctx, d->pkt) == 0) {
                            decoder_emit_frames(d, writerR, writerL, directOut, webUi);
                        }
                    }
                }
            }
        } else {
            av_packet_unref(d->pkt);
            if (av_new_packet(d->pkt, (int)sbc_len) == 0) {
                memcpy(d->pkt->data, sbc_data, sbc_len);
                if (avcodec_send_packet(d->dec_ctx, d->pkt) == 0) {
                    decoder_emit_frames(d, writerR, writerL, directOut, webUi);
                }
            }
        }
    } else if (d->codec_seid == SEID_AAC) {
        if (payload_len == 0 || payload_len > 8191) return;
        av_packet_unref(d->pkt);
        if (av_new_packet(d->pkt, (int)(payload_len + 3)) == 0) {
            d->pkt->data[0] = 0x56;
            d->pkt->data[1] = (uint8_t)(0xE0 | ((payload_len >> 8) & 0x1F));
            d->pkt->data[2] = (uint8_t)(payload_len & 0xFF);
            memcpy(d->pkt->data + 3, payload, payload_len);
            if (avcodec_send_packet(d->dec_ctx, d->pkt) == 0) {
                decoder_emit_frames(d, writerR, writerL, directOut, webUi);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Snapcast Helpers (Stream switching + Serialized Dual-Mini Volume Sync)
// ---------------------------------------------------------------------------
static dispatch_queue_t snapcast_vol_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        q = dispatch_queue_create("bt.a2dp.snapvol", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static void set_snapcast_volume_all(int percent, BOOL muted) {
    if (percent < 0) percent = 0;
    if (percent > 100) percent = 100;
    dispatch_async(snapcast_vol_queue(), ^{
        NSURL *url = [NSURL URLWithString:@"http://127.0.0.1:1780/jsonrpc"];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 1.5;
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [@"{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"Server.GetStatus\"}" dataUsingEncoding:NSUTF8StringEncoding];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *respData = nil;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *r, NSError *err) {
            (void)r; (void)err;
            respData = data;
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC));
        if (!respData) return;

        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
        NSArray *groups = json[@"result"][@"server"][@"groups"];
        if (![groups isKindOfClass:[NSArray class]]) return;

        for (NSDictionary *g in groups) {
            NSArray *clients = g[@"clients"];
            if (![clients isKindOfClass:[NSArray class]]) continue;
            for (NSDictionary *c in clients) {
                NSString *cid = c[@"id"];
                if (!cid) continue;
                NSDictionary *body = @{
                    @"id": @3,
                    @"jsonrpc": @"2.0",
                    @"method": @"Client.SetVolume",
                    @"params": @{
                        @"id": cid,
                        @"volume": @{
                            @"muted": @(muted),
                            @"percent": @(percent)
                        }
                    }
                };
                NSMutableURLRequest *vreq = [NSMutableURLRequest requestWithURL:url];
                vreq.HTTPMethod = @"POST";
                vreq.timeoutInterval = 1.5;
                [vreq setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
                vreq.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
                dispatch_semaphore_t vsem = dispatch_semaphore_create(0);
                [[[NSURLSession sharedSession] dataTaskWithRequest:vreq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                    (void)d; (void)r; (void)e;
                    dispatch_semaphore_signal(vsem);
                }] resume];
                dispatch_semaphore_wait(vsem, dispatch_time(DISPATCH_TIME_NOW, 1000 * NSEC_PER_MSEC));
            }
        }
        logmsg(@"Snapcast volume synced on all minis -> %d%% (muted=%d)", percent, muted);
    });
}

static NSDictionary *snapcast_rpc_sync(NSDictionary *payload) {
    NSURL *url = [NSURL URLWithString:@"http://127.0.0.1:1780/jsonrpc"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 2.0;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *r, NSError *err) {
        (void)r; (void)err;
        respData = data;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2000 * NSEC_PER_MSEC));
    if (!respData) return nil;
    return [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
}

// Route right speaker -> Bluetooth-R and left speaker -> Bluetooth-L (Snapcast fallback mode)
static void route_snapcast_stereo_bluetooth(NSString *leftClientId) {
    dispatch_async(snapcast_vol_queue(), ^{
        NSDictionary *st = snapcast_rpc_sync(@{@"id": @1, @"jsonrpc": @"2.0", @"method": @"Server.GetStatus"});
        NSArray *groups = st[@"result"][@"server"][@"groups"];
        if (![groups isKindOfClass:[NSArray class]]) return;

        // Ensure clients are in separate groups so each gets its own L/R stream
        for (NSDictionary *g in groups) {
            NSArray *clients = g[@"clients"];
            if ([clients isKindOfClass:[NSArray class]] && clients.count > 1) {
                NSString *gid = g[@"id"];
                NSString *firstCid = clients[0][@"id"];
                if (gid && firstCid) {
                    snapcast_rpc_sync(@{
                        @"id": @2, @"jsonrpc": @"2.0", @"method": @"Group.SetClients",
                        @"params": @{ @"id": gid, @"clients": @[ firstCid ] }
                    });
                }
            }
        }

        st = snapcast_rpc_sync(@{@"id": @1, @"jsonrpc": @"2.0", @"method": @"Server.GetStatus"});
        groups = st[@"result"][@"server"][@"groups"];
        if (![groups isKindOfClass:[NSArray class]]) return;
        for (NSDictionary *g in groups) {
            NSString *gid = g[@"id"];
            NSString *cur = g[@"stream_id"];
            NSArray *clients = g[@"clients"];
            if (!gid || ![clients isKindOfClass:[NSArray class]] || clients.count == 0) continue;
            NSString *cid = clients[0][@"id"];
            NSString *target = (leftClientId.length > 0 && [cid isEqualToString:leftClientId]) ? @"Bluetooth-L" : @"Bluetooth-R";
            if (![cur isEqualToString:target]) {
                snapcast_rpc_sync(@{
                    @"id": @3, @"jsonrpc": @"2.0", @"method": @"Group.SetStream",
                    @"params": @{ @"id": gid, @"stream_id": target }
                });
                logmsg(@"Snapcast routed %@ -> '%@'", cid, target);
            }
        }
    });
}

static void switch_snapcast_to_stream(NSString *streamId) {
    dispatch_async(snapcast_vol_queue(), ^{
        NSDictionary *st = snapcast_rpc_sync(@{@"id": @1, @"jsonrpc": @"2.0", @"method": @"Server.GetStatus"});
        NSArray *groups = st[@"result"][@"server"][@"groups"];
        if (![groups isKindOfClass:[NSArray class]]) return;
        for (NSDictionary *g in groups) {
            NSString *gid = g[@"id"];
            NSString *cur = g[@"stream_id"];
            if (!gid || [cur isEqualToString:streamId]) continue;
            snapcast_rpc_sync(@{
                @"id": @2, @"jsonrpc": @"2.0", @"method": @"Group.SetStream",
                @"params": @{ @"id": gid, @"stream_id": streamId }
            });
            logmsg(@"Snapcast group %@ switched to stream '%@'", gid, streamId);
        }
    });
}

// ---------------------------------------------------------------------------
// SDP Record Helpers
// ---------------------------------------------------------------------------
static NSData *uuid16(uint16_t v) {
    uint8_t b[2] = { (uint8_t)(v >> 8), (uint8_t)(v & 0xFF) };
    return [NSData dataWithBytes:b length:2];
}

static NSDictionary *sdpUint(int size, int value) {
    return @{
        @"DataElementSize": @(size),
        @"DataElementType": @(1),
        @"DataElementValue": @(value)
    };
}

// ---------------------------------------------------------------------------
// Active L2CAP Socket Wrapper (backed directly by bluetoothd's PipeMgr fd!)
// ---------------------------------------------------------------------------
@interface SinkL2CAPSocket : NSObject
@property (nonatomic, assign) uint16_t psm;
@property (nonatomic, assign) uint16_t cid;
@property (nonatomic, assign) uint16_t outMTU;
@property (nonatomic, assign) int fd;
@property (nonatomic, strong) dispatch_source_t readSource;
@property (nonatomic, assign) BOOL isMedia;
@end

@implementation SinkL2CAPSocket
@end

// ---------------------------------------------------------------------------
// A2DP Sink Controller
// ---------------------------------------------------------------------------
@interface A2DPSink : NSObject {
@public
    AudioDecoder _decoder;
}
@property (nonatomic, strong) dispatch_queue_t avdtpQueue;
@property (nonatomic, strong) NSMutableArray<SinkL2CAPSocket *> *sockets;
@property (nonatomic, strong) SinkL2CAPSocket *sigSock;
@property (nonatomic, strong) SinkL2CAPSocket *mediaSock;
@property (nonatomic, strong) SinkL2CAPSocket *avrcpSock;
@property (nonatomic, assign) uint8_t avrcpVolume; // 0..127
@property (nonatomic, assign) BOOL avrcpVolNotifyPending;
@property (nonatomic, assign) uint8_t avrcpVolNotifyTx;
@property (nonatomic, assign) uint8_t avrcpCtrlTx;
@property (nonatomic, strong) NSMutableData *avrcpElemReasm;
@property (nonatomic, assign) int avrcpPlayStatus; // 0=stopped, 1=playing, 2=paused
@property (nonatomic, assign) BOOL peerSupportsAvrcpMedia;
@property (nonatomic, assign) int avrcpUnansweredPolls;
@property (nonatomic, strong) NSString *eqPresetName;
@property (nonatomic, assign) BOOL userSetEq;
@property (nonatomic, assign) BOOL userSetLatency;
@property (nonatomic, assign) double defaultLatencyMs;
@property (nonatomic, copy) NSString *connectedDeviceName;
@property (nonatomic, copy) NSString *connectedDeviceAddr;
@property (nonatomic, assign) BOOL peerIsGamingConsole;
@property (nonatomic, assign) BOOL peerHasDelayReport;
@property (nonatomic, strong) id<NSObject> rtActivity;
@property (nonatomic, assign) uint64_t lastMediaRecvMs;
@property (nonatomic, assign) uint64_t jitterWinStartMs;
@property (nonatomic, assign) double jitterWinMaxGapMs;
@property (nonatomic, assign) int jitterCalmWindows;
@property (nonatomic, assign) uint64_t jitterLastUnderruns;
@property (nonatomic, assign) WebUiServer *webUi;
@property (nonatomic, strong) NSMutableData *sigReasmBuf;
@property (nonatomic, assign) int activeSeid;
@property (nonatomic, assign) uint8_t intSeid;
@property (nonatomic, assign) BOOL streamOpen;
@property (nonatomic, assign) BOOL streaming;
@property (nonatomic, assign) BOOL sbcOnly;
@property (nonatomic, assign) BOOL eqEnabled;
@property (nonatomic, strong) NSData *savedConfigCaps;
@property (nonatomic, strong) NSString *snapStreamId;
@property (nonatomic, strong) NSString *snapLeftClientId;
@property (nonatomic, assign) PcmFifoWriter *writer;
@property (nonatomic, assign) PcmFifoWriter *writerL;
@property (nonatomic, assign) DirectStereoOutput *directOut;
@property (nonatomic, assign) uint8_t localTxLabel;
@property (nonatomic, assign) uint64_t mediaPktCount;
@property (nonatomic, assign) BOOL rtpSynced;
@property (nonatomic, assign) uint8_t rtpB0;
@property (nonatomic, assign) uint8_t rtpPT;
@property (nonatomic, assign) uint16_t rtpExpectedSeq;
@property (nonatomic, assign) uint32_t rtpSSRC;
- (void)handleIncomingSocketFD:(int)fd psm:(uint16_t)psm cid:(uint16_t)cid outMTU:(uint16_t)outMTU peerName:(NSString *)peerName peerAddr:(NSString *)peerAddr;
@end

static NSMutableArray<NSString *> *g_extraGamingPatterns = nil;

static BOOL is_gaming_console_name(NSString *name) {
    if (!name || name.length == 0) return NO;
    static NSArray<NSString *> *patterns = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        patterns = @[
            // Consoles
            @"Nintendo", @"Switch",
            @"PlayStation", @"PS5", @"PS4", @"DualSense",
            // Popular PS5 / Switch USB Bluetooth audio transmitters
            @"Creative", @"BT-W", @"Avantree", @"DG80", @"C81", @"Orbit",
            @"Audikast", @"HomeSpot", @"UGREEN", @"GuliKit", @"Skull",
            @"BTD 600", @"BTD600", @"Sennheiser BTD", @"FiiO", @"BTA"
        ];
    });
    for (NSString *pat in patterns) {
        if ([name rangeOfString:pat options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    for (NSString *pat in g_extraGamingPatterns) {
        if (pat.length > 0 && [name rangeOfString:pat options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static A2DPSink *g_sink = nil;

@implementation A2DPSink

- (instancetype)initWithWriter:(PcmFifoWriter *)writer
                       writerL:(PcmFifoWriter *)writerL
                     directOut:(DirectStereoOutput *)directOut
                    snapStream:(NSString *)snapStream
                       sbcOnly:(BOOL)sbcOnly
                     eqEnabled:(BOOL)eqEnabled {
    if ((self = [super init])) {
        dispatch_queue_attr_t qattr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _avdtpQueue = dispatch_queue_create("bt.a2dp.sink", qattr);
        _sockets = [NSMutableArray array];
        _sigReasmBuf = [NSMutableData data];
        _avrcpElemReasm = [NSMutableData data];
        _writer = writer;
        _writerL = writerL;
        _directOut = directOut;
        _snapStreamId = snapStream;
        _sbcOnly = sbcOnly;
        _eqEnabled = eqEnabled;
        _eqPresetName = eqEnabled ? @"mini" : @"flat";
        _activeSeid = 0;
        _avrcpVolume = 64; // ~50% initial reported to AVRCP
        _avrcpPlayStatus = 0;
        _peerSupportsAvrcpMedia = YES;
        _avrcpUnansweredPolls = 0;
        memset(&_decoder, 0, sizeof(_decoder));
    }
    return self;
}

- (void)updateConnectedPeerName:(NSString *)name addr:(NSString *)addr {
    if (addr.length > 0) {
        self.connectedDeviceAddr = addr;
    }
    if (name.length > 0) {
        BOOL changed = (!self.connectedDeviceName || ![self.connectedDeviceName isEqualToString:name]);
        self.connectedDeviceName = name;
        self.peerIsGamingConsole = is_gaming_console_name(name);
        if (self.peerIsGamingConsole) {
            self.peerSupportsAvrcpMedia = NO;
        }
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            strncpy(self.webUi->state.device_name, [name UTF8String], sizeof(self.webUi->state.device_name) - 1);
            self.webUi->state.device_name[sizeof(self.webUi->state.device_name) - 1] = '\0';
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
        if (changed) {
            logmsg(@"Connected Bluetooth audio source: \"%@\"%@%s",
                   name,
                   self.connectedDeviceAddr.length > 0 ? [NSString stringWithFormat:@" (%@)", self.connectedDeviceAddr] : @"",
                   self.peerIsGamingConsole ? " [Gaming Console: SBC ultra-low-latency mode]" : "");
        }
    }
}

- (void)onBluetoothDeviceConnected:(IOBluetoothUserNotification *)note device:(IOBluetoothDevice *)dev {
    (void)note;
    if (!dev) return;
    NSUInteger svcCount = dev.services.count;
    logmsg(@"ACL connected: \"%@\" (%@) cached_services=%lu",
           dev.name ?: @"?", dev.addressString ?: @"?", (unsigned long)svcCount);
    if (dev.deviceClassMajor != 5 && dev.name.length > 0) {
        NSString *devName = [dev.name copy];
        NSString *devAddr = [dev.addressString copy];
        dispatch_async(self.avdtpQueue, ^{
            if (!self.connectedDeviceName.length) {
                [self updateConnectedPeerName:devName addr:devAddr];
            }
        });
    }
    // macOS bluetoothd drops incoming L2CAP PSM 0x19 ("Can't find service UUID associated with psm:0x19")
    // if it has 0 cached SDP records for the remote device (common on Nintendo Switch!).
    // Trigger an immediate SDP query so bluetoothd caches A2DP Source (0x110A) right away.
    if (svcCount == 0) {
        logmsg(@"  -> Device \"%@\" has 0 cached SDP services; triggering performSDPQuery so bluetoothd accepts PSM 0x19!",
               dev.name ?: @"?");
        [dev performSDPQuery:nil];
    }
}

- (void)refreshConnectedDeviceName {
    NSString *found = nil;
    NSString *foundAddr = nil;
    if (self.connectedDeviceAddr.length > 0) {
        IOBluetoothDevice *byAddr = [IOBluetoothDevice deviceWithAddressString:self.connectedDeviceAddr];
        if (byAddr && byAddr.name.length > 0) {
            found = byAddr.name;
            foundAddr = byAddr.addressString;
        }
    }
    if (!found) {
        for (IOBluetoothDevice *dev in [IOBluetoothDevice pairedDevices]) {
            if (![dev isConnected]) continue;
            // Skip HID peripherals (keyboards/mice, major class 5) when picking the audio source
            if (dev.deviceClassMajor == 5) continue;
            if (dev.name.length > 0) {
                found = dev.name;
                foundAddr = dev.addressString;
                break;
            }
        }
    }
    if (!found) {
        for (IOBluetoothDevice *dev in [IOBluetoothDevice pairedDevices]) {
            if ([dev isConnected] && dev.name.length > 0) {
                found = dev.name;
                foundAddr = dev.addressString;
                break;
            }
        }
    }
    if (found) {
        [self updateConnectedPeerName:found addr:foundAddr];
    }
}

- (void)beginRealtimeActivity {
    if (self.rtActivity) return;
    self.rtActivity = [[NSProcessInfo processInfo]
        beginActivityWithOptions:(NSActivityLatencyCritical | NSActivityUserInitiated)
                          reason:@"Bluetooth A2DP Real-Time Stereo Audio"];
}

- (void)endRealtimeActivity {
    if (!self.rtActivity) return;
    [[NSProcessInfo processInfo] endActivity:self.rtActivity];
    self.rtActivity = nil;
}

- (void)resetAdaptiveJitter {
    self.lastMediaRecvMs = 0;
    self.jitterWinStartMs = 0;
    self.jitterWinMaxGapMs = 0.0;
    self.jitterCalmWindows = 0;
    self.jitterLastUnderruns = self.directOut ? self.directOut->localR.underruns : 0;
}

- (void)flushOutputs {
    [self beginRealtimeActivity];
    [self resetAdaptiveJitter];
    if (self.directOut) {
        direct_stereo_start(self.directOut);
    } else {
        if (self.writer) pcm_writer_flush(self.writer);
        if (self.writerL) pcm_writer_flush(self.writerL);
    }
}

- (void)disconnectOutputs {
    [self endRealtimeActivity];
    if (self.directOut) {
        direct_stereo_stop(self.directOut);
    } else {
        if (self.writer) pcm_writer_disconnect(self.writer);
        if (self.writerL) pcm_writer_disconnect(self.writerL);
    }
}

- (void)dealloc {
    decoder_close(&_decoder);
}

- (void)closeSocket:(SinkL2CAPSocket *)sock {
    if (!sock) return;
    if (sock.readSource) {
        dispatch_source_cancel(sock.readSource);
        sock.readSource = nil;
    } else if (sock.fd >= 0) {
        close(sock.fd);
        sock.fd = -1;
    }
    if (sock == self.avrcpSock) {
        self.avrcpSock = nil;
        self.avrcpVolNotifyPending = NO;
        self.avrcpPlayStatus = 0;
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            self.webUi->state.avrcp_connected = 0;
            self.webUi->state.play_status = 0;
            self.webUi->state.title[0] = '\0';
            self.webUi->state.artist[0] = '\0';
            self.webUi->state.album[0] = '\0';
            self.webUi->state.track_pos_ms = 0;
            self.webUi->state.track_dur_ms = 0;
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
        logmsg(@"  -> AVRCP channel cid=0x%04x closed", sock.cid);
    }
    if (sock == self.mediaSock) {
        self.mediaSock = nil;
        self.streaming = NO;
        self.streamOpen = NO;
        [self disconnectOutputs];
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            self.webUi->state.streaming = 0;
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
        logmsg(@"  -> Media channel cid=0x%04x closed; stopped streaming", sock.cid);
    }
    if (sock == self.sigSock) {
        self.sigSock = nil;
        if (self.mediaSock) {
            [self closeSocket:self.mediaSock];
        }
        self.streaming = NO;
        self.streamOpen = NO;
        self.activeSeid = 0;
        self.userSetLatency = NO;
        self.userSetEq = NO;
        self.peerHasDelayReport = NO;
        self.connectedDeviceName = nil;
        self.connectedDeviceAddr = nil;
        self.peerIsGamingConsole = NO;
        self.peerSupportsAvrcpMedia = YES;
        self.avrcpUnansweredPolls = 0;
        decoder_close(&_decoder);
        [self disconnectOutputs];
        if (self.directOut) {
            direct_stereo_reset_gain(self.directOut);
        } else if (self.snapStreamId.length > 0) {
            switch_snapcast_to_stream(@"Minis");
        }
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            self.webUi->state.connected = 0;
            self.webUi->state.streaming = 0;
            self.webUi->state.device_name[0] = '\0';
            strncpy(self.webUi->state.codec, "Idle", sizeof(self.webUi->state.codec) - 1);
            self.webUi->state.volume_pct = 100;
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
        logmsg(@"  -> Signaling channel cid=0x%04x closed; session reset", sock.cid);
    }
    [self.sockets removeObject:sock];
}

- (void)handleIncomingSocketFD:(int)fd psm:(uint16_t)psm cid:(uint16_t)cid outMTU:(uint16_t)outMTU peerName:(NSString *)peerName peerAddr:(NSString *)peerAddr {
    int soType = -1;
    socklen_t optLen = sizeof(soType);
    if (fd >= 0) getsockopt(fd, SOL_SOCKET, SO_TYPE, &soType, &optLen);

    logmsg(@"INCOMING L2CAP SOCKET! psm=0x%04x cid=0x%04x outMTU=%u fd=%d so_type=%d peer=\"%@\" (%@)",
           psm, cid, outMTU, fd, soType, peerName ?: @"?", peerAddr ?: @"?");

    if ((psm != AVDTP_PSM && psm != AVCTP_PSM) || fd < 0) {
        if (fd >= 0) close(fd);
        return;
    }

    NSString *pNameCopy = [peerName copy];
    NSString *pAddrCopy = [peerAddr copy];

    dispatch_async(self.avdtpQueue, ^{
        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

        if (pNameCopy.length > 0 || pAddrCopy.length > 0) {
            [self updateConnectedPeerName:pNameCopy addr:pAddrCopy];
        }

        SinkL2CAPSocket *sock = [[SinkL2CAPSocket alloc] init];
        sock.psm = psm;
        sock.cid = cid;
        sock.outMTU = outMTU;
        sock.fd = fd;

        if (psm == AVCTP_PSM) {
            if (self.avrcpSock) [self closeSocket:self.avrcpSock];
            sock.isMedia = NO;
            self.avrcpSock = sock;
            self.avrcpVolNotifyPending = NO;
            self.avrcpUnansweredPolls = 0;
            self.peerSupportsAvrcpMedia = !self.peerIsGamingConsole;
            if (self.webUi && self.webUi->running) {
                pthread_mutex_lock(&self.webUi->state.mu);
                self.webUi->state.avrcp_connected = 1;
                pthread_mutex_unlock(&self.webUi->state.mu);
            }
            logmsg(@"  -> Assigned cid=0x%04x (fd=%d) as AVRCP CONTROL channel (PSM 0x0017)%s",
                   cid, fd, self.peerSupportsAvrcpMedia ? "" : " [media polling disabled for gaming console]");
            if (self.peerSupportsAvrcpMedia) {
                // After a short delay for peer setup, subscribe to Now Playing & Play Status updates
                __weak typeof(self) weakAvrcp = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), self.avdtpQueue, ^{
                    __strong typeof(weakAvrcp) s = weakAvrcp;
                    if (!s || !s.avrcpSock || !s.peerSupportsAvrcpMedia) return;
                    [s sendAvrcpRegisterNotification:0x01]; // EVENT_PLAYBACK_STATUS_CHANGED
                    [s sendAvrcpRegisterNotification:0x02]; // EVENT_TRACK_CHANGED
                    [s sendAvrcpGetElementAttributes];
                    [s sendAvrcpGetPlayStatus];
                });
            }
        } else if (!self.sigSock || !self.streamOpen) {
            if (self.sigSock) {
                logmsg(@"  -> Closing stale signaling channel cid=0x%04x before accepting new one", self.sigSock.cid);
                [self closeSocket:self.sigSock];
                // Re-apply peer info after closeSocket reset
                if (pNameCopy.length > 0 || pAddrCopy.length > 0) {
                    [self updateConnectedPeerName:pNameCopy addr:pAddrCopy];
                }
            }
            sock.isMedia = NO;
            self.sigSock = sock;
            if (self.webUi && self.webUi->running) {
                pthread_mutex_lock(&self.webUi->state.mu);
                self.webUi->state.connected = 1;
                pthread_mutex_unlock(&self.webUi->state.mu);
            }
            if (!self.connectedDeviceName.length) {
                [self refreshConnectedDeviceName];
            }
            logmsg(@"  -> Assigned cid=0x%04x (fd=%d) as AVDTP SIGNALING channel", cid, fd);
        } else {
            sock.isMedia = YES;
            int rcvbuf = 262144;
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
            if (self.mediaSock) [self closeSocket:self.mediaSock];
            self.mediaSock = sock;
            self.mediaPktCount = 0;
            self.rtpSynced = NO;
            logmsg(@"  -> Assigned cid=0x%04x (fd=%d) as AVDTP MEDIA channel (SO_RCVBUF=256KB)", cid, fd);
        }
        [self.sockets addObject:sock];

        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.avdtpQueue);
        sock.readSource = src;
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_cancel_handler(src, ^{
            if (sock.fd >= 0) {
                close(sock.fd);
                sock.fd = -1;
            }
        });
        dispatch_source_set_event_handler(src, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            uint8_t buf[16384];
            for (;;) {
                ssize_t n = recv(sock.fd, buf, sizeof(buf), 0);
                if (n > 0) {
                    if (sock.psm == AVCTP_PSM) {
                        [strongSelf handleAvctpBytes:buf length:(size_t)n];
                    } else if (!sock.isMedia) {
                        [strongSelf handleAvdtpSignaling:buf length:(size_t)n];
                    } else {
                        [strongSelf handleMediaStreamBytes:buf length:(size_t)n];
                    }
                } else if (n == 0) {
                    logmsg(@"L2CAP socket EOF cid=0x%04x fd=%d", sock.cid, sock.fd);
                    [strongSelf closeSocket:sock];
                    break;
                } else {
                    if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    if (errno == EINTR) continue;
                    logmsg(@"L2CAP socket recv error cid=0x%04x fd=%d errno=%d", sock.cid, sock.fd, errno);
                    [strongSelf closeSocket:sock];
                    break;
                }
            }
        });
        dispatch_resume(src);
    });
}

- (void)updateAdaptiveJitter {
    if (!self.directOut || self.userSetLatency || self.activeSeid != SEID_SBC) return;
    uint64_t now = direct_now_ms();
    if (self.lastMediaRecvMs == 0) {
        self.lastMediaRecvMs = now;
        self.jitterWinStartMs = now;
        self.jitterLastUnderruns = self.directOut->localR.underruns;
        return;
    }
    double gap = (double)(now - self.lastMediaRecvMs);
    self.lastMediaRecvMs = now;
    if (gap > self.jitterWinMaxGapMs && gap < 250.0) {
        self.jitterWinMaxGapMs = gap;
    }

    if (now - self.jitterWinStartMs < 4000u) return;

    uint64_t curUnderruns = self.directOut->localR.underruns;
    uint64_t newUnderruns = curUnderruns > self.jitterLastUnderruns ? (curUnderruns - self.jitterLastUnderruns) : 0;
    double hwMs = self.directOut->localR.hw_latency_frames * 1000.0 / DIRECT_SAMPLE_RATE;
    double curTarget = self.directOut->target_ms;
    double curBuf = self.directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE;
    double maxGap = self.jitterWinMaxGapMs;
    double floorMs = self.peerIsGamingConsole ? 44.0 : 28.0;
    double ceilMs = 88.0;

    double nextTarget = curTarget;
    if (newUnderruns > 0 || maxGap > curBuf - 6.0) {
        double want = hwMs + maxGap + 12.0;
        if (want < curTarget + 8.0) want = curTarget + 8.0;
        if (want > ceilMs) want = ceilMs;
        nextTarget = ceil(want);
        self.jitterCalmWindows = 0;
    } else if (maxGap < curBuf - 18.0 && curTarget > floorMs + 0.5) {
        self.jitterCalmWindows++;
        if (self.jitterCalmWindows >= 7) { // ~28 s of calm RF & 0 underruns
            nextTarget = curTarget - 4.0;
            if (nextTarget < floorMs) nextTarget = floorMs;
            self.jitterCalmWindows = 0;
        }
    } else {
        self.jitterCalmWindows = 0;
    }

    self.jitterWinStartMs = now;
    self.jitterWinMaxGapMs = 0.0;
    self.jitterLastUnderruns = curUnderruns;

    if (fabs(nextTarget - curTarget) >= 2.0) {
        double actualMs = direct_audio_set_target_ms_ex(&self.directOut->localR, nextTarget, 12.0, 1);
        self.directOut->target_ms = actualMs;
        direct_stereo_send_ctrl(self.directOut, BT_UDP_FLAG_RESET);
        [self sendAvdtpDelayReport];
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            self.webUi->state.target_ms = actualMs;
            self.webUi->state.buf_target_ms = self.directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE;
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
        logmsg(@"Adaptive jitter buffer: %.1f ms -> %.1f ms (buf=%.1f ms, max_gap=%.1f ms, new_ur=%llu)",
               curTarget, actualMs,
               self.directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE,
               maxGap, (unsigned long long)newUnderruns);
    }
}

// De-coalesce back-to-back RTP packets delivered over bluetoothd's AF_UNIX SOCK_STREAM pipe.
// Matches exact 12-byte RTP header signature: V/P/X/CC byte, payload type, seq == expected+1, SSRC.
- (void)handleMediaStreamBytes:(const uint8_t *)buf length:(size_t)len {
    if (!self.streaming || len < 13) return;
    [self updateAdaptiveJitter];

    size_t pos = 0;
    while (pos + 13 <= len) {
        if (!self.rtpSynced) {
            if (((buf[pos] >> 6) & 0x03) != 2) break;
            self.rtpB0 = buf[pos];
            self.rtpPT = buf[pos + 1] & 0x7F;
            self.rtpExpectedSeq = (uint16_t)(((uint16_t)buf[pos + 2] << 8) | buf[pos + 3]);
            self.rtpSSRC = ((uint32_t)buf[pos + 8] << 24) |
                           ((uint32_t)buf[pos + 9] << 16) |
                           ((uint32_t)buf[pos + 10] << 8) |
                           (uint32_t)buf[pos + 11];
            self.rtpSynced = YES;
        }

        uint16_t curSeq = (uint16_t)(((uint16_t)buf[pos + 2] << 8) | buf[pos + 3]);
        uint8_t s0 = (uint8_t)(self.rtpSSRC >> 24);
        uint8_t s1 = (uint8_t)(self.rtpSSRC >> 16);
        uint8_t s2 = (uint8_t)(self.rtpSSRC >> 8);
        uint8_t s3 = (uint8_t)(self.rtpSSRC & 0xFF);

        // Find start of next coalesced RTP packet in this recv() buffer, if any
        // Tolerates 1..4 sequence jump in case an over-the-air packet was dropped
        size_t nextPos = len;
        uint16_t nextSeq = (uint16_t)(curSeq + 1);
        for (size_t k = pos + 13; k + 12 <= len; k++) {
            if (buf[k] == self.rtpB0 &&
                (buf[k + 1] & 0x7F) == self.rtpPT &&
                buf[k + 8] == s0 &&
                buf[k + 9] == s1 &&
                buf[k + 10] == s2 &&
                buf[k + 11] == s3) {
                uint16_t candSeq = (uint16_t)(((uint16_t)buf[k + 2] << 8) | buf[k + 3]);
                uint16_t delta = (uint16_t)(candSeq - curSeq);
                if (delta >= 1 && delta <= 4) {
                    nextPos = k;
                    nextSeq = candSeq;
                    break;
                }
            }
        }

        size_t pktLen = nextPos - pos;
        self.mediaPktCount++;
        if (self.webUi && self.webUi->running) {
            uint64_t now = web_now_ms();
            pthread_mutex_lock(&self.webUi->state.mu);
            self.webUi->state.rtp_packets = self.mediaPktCount;
            if (self.webUi->state.rtp_window_ms == 0) self.webUi->state.rtp_window_ms = now;
            self.webUi->state.rtp_bytes_window += (pktLen > 12 ? pktLen - 12 : 0);
            uint64_t dt = now - self.webUi->state.rtp_window_ms;
            if (dt >= 500) {
                self.webUi->state.bitrate_kbps = (double)self.webUi->state.rtp_bytes_window * 8.0 / (double)dt;
                self.webUi->state.rtp_bytes_window = 0;
                self.webUi->state.rtp_window_ms = now;
            }
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
        if (self.mediaPktCount == 1) {
            NSMutableString *hex = [NSMutableString string];
            for (size_t i = 0; i < pktLen && i < 24; i++) [hex appendFormat:@"%02x ", buf[pos + i]];
            logmsg(@"FIRST MEDIA RTP PKT (%zu B): %@", pktLen, hex);
        }
        decoder_feed_rtp(&_decoder, buf + pos, pktLen, self.writer, self.writerL, self.directOut, self.webUi);
        self.rtpExpectedSeq = nextSeq;
        pos = nextPos;
    }
}

- (void)sendAvrcp:(const uint8_t *)buf length:(size_t)len {
    if (!self.avrcpSock || self.avrcpSock.fd < 0 || len == 0) return;
    NSMutableString *hex = [NSMutableString string];
    for (size_t i = 0; i < len && i < 32; i++) [hex appendFormat:@"%02x ", buf[i]];
    logmsg(@"  AVRCP TX (%zu B): %@", len, hex);
    ssize_t n = send(self.avrcpSock.fd, buf, len, 0);
    if (n != (ssize_t)len) {
        logmsg(@"  WARNING: AVRCP send() returned %zd (expected %zu, errno=%d)", n, len, errno);
    }
}

- (uint8_t)nextAvrcpTx {
    self.avrcpCtrlTx = (uint8_t)((self.avrcpCtrlTx + 1) & 0x0F);
    return self.avrcpCtrlTx;
}

- (void)sendAvrcpPassThrough:(uint8_t)opId {
    if (!self.avrcpSock || self.avrcpSock.fd < 0) return;
    uint8_t tx1 = [self nextAvrcpTx];
    uint8_t press[8] = {
        (uint8_t)(tx1 << 4), 0x11, 0x0E, // AVCTP SINGLE COMMAND PID=0x110E
        0x00, 0x48, 0x7C,                // AV/C CONTROL, Panel 0, PASS_THROUGH
        (uint8_t)(opId & 0x7F), 0x00     // state=0 (pressed), data_len=0
    };
    logmsg(@"AVRCP CTRL TX PASS_THROUGH press op=0x%02x", opId & 0x7F);
    [self sendAvrcp:press length:sizeof(press)];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 55 * NSEC_PER_MSEC), self.avdtpQueue, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.avrcpSock || s.avrcpSock.fd < 0) return;
        uint8_t tx2 = [s nextAvrcpTx];
        uint8_t release[8] = {
            (uint8_t)(tx2 << 4), 0x11, 0x0E,
            0x00, 0x48, 0x7C,
            (uint8_t)((opId & 0x7F) | 0x80), 0x00 // state=1 (released)
        };
        [s sendAvrcp:release length:sizeof(release)];
    });
}

- (void)sendAvrcpGetElementAttributes {
    if (!self.avrcpSock || self.avrcpSock.fd < 0) return;
    uint8_t tx = [self nextAvrcpTx];
    // Request Title (1), Artist (2), Album (3), Playing Time ms (7)
    uint8_t cmd[38] = {
        (uint8_t)(tx << 4), 0x11, 0x0E,
        0x01, 0x48, 0x00,                // STATUS, Panel 0, VENDOR_DEPENDENT
        0x00, 0x19, 0x58,                // Bluetooth SIG OUI
        0x20, 0x00, 0x00, 0x19,          // PDU=GET_ELEMENT_ATTRIBUTES, SINGLE, len=25
        0, 0, 0, 0, 0, 0, 0, 0,          // Identifier = 0 (PLAYING)
        0x04,                            // 4 attributes
        0, 0, 0, 1,                      // Title
        0, 0, 0, 2,                      // Artist
        0, 0, 0, 3,                      // Album
        0, 0, 0, 7                       // Playing Time (ms)
    };
    [self.avrcpElemReasm setLength:0];
    [self sendAvrcp:cmd length:sizeof(cmd)];
}

- (void)sendAvrcpGetPlayStatus {
    if (!self.avrcpSock || self.avrcpSock.fd < 0) return;
    uint8_t tx = [self nextAvrcpTx];
    uint8_t cmd[13] = {
        (uint8_t)(tx << 4), 0x11, 0x0E,
        0x01, 0x48, 0x00,
        0x00, 0x19, 0x58,
        0x30, 0x00, 0x00, 0x00           // PDU=GET_PLAY_STATUS, len=0
    };
    [self sendAvrcp:cmd length:sizeof(cmd)];
}

- (void)sendAvrcpRegisterNotification:(uint8_t)eventId {
    if (!self.avrcpSock || self.avrcpSock.fd < 0) return;
    uint8_t tx = [self nextAvrcpTx];
    uint8_t cmd[18] = {
        (uint8_t)(tx << 4), 0x11, 0x0E,
        0x03, 0x48, 0x00,                // NOTIFY, Panel 0, VENDOR_DEPENDENT
        0x00, 0x19, 0x58,
        0x31, 0x00, 0x00, 0x05,          // PDU=REGISTER_NOTIFICATION, len=5
        eventId, 0, 0, 0, 0              // playback interval = 0
    };
    [self sendAvrcp:cmd length:sizeof(cmd)];
}

- (void)sendAvrcpContinueResponse:(uint8_t)pduId {
    if (!self.avrcpSock || self.avrcpSock.fd < 0) return;
    uint8_t tx = [self nextAvrcpTx];
    uint8_t cmd[14] = {
        (uint8_t)(tx << 4), 0x11, 0x0E,
        0x00, 0x48, 0x00,                // CONTROL
        0x00, 0x19, 0x58,
        0x40, 0x00, 0x00, 0x01, pduId    // PDU=REQUEST_CONTINUING_RESPONSE
    };
    [self sendAvrcp:cmd length:sizeof(cmd)];
}

- (void)notifyAvrcpVolumeChanged:(uint8_t)vol {
    if (!self.avrcpSock || self.avrcpSock.fd < 0 || !self.avrcpVolNotifyPending) return;
    self.avrcpVolNotifyPending = NO;
    uint8_t avctpRsp0 = (uint8_t)((self.avrcpVolNotifyTx << 4) | 0x02);
    uint8_t rsp[15] = {
        avctpRsp0, 0x11, 0x0E, 0x0D, 0x48, 0x00, // 0x0D = CHANGED
        0x00, 0x19, 0x58, 0x31, 0x00, 0x00, 0x02,
        0x0D, (uint8_t)(vol & 0x7F)
    };
    [self sendAvrcp:rsp length:sizeof(rsp)];
}

- (void)parseElementAttributesPayload:(const uint8_t *)d length:(size_t)len {
    if (len < 1) return;
    uint8_t count = d[0];
    size_t off = 1;
    char title[256] = {0}, artist[256] = {0}, album[256] = {0};
    uint32_t dur_ms = 0;
    BOOL gotAny = NO;

    for (uint8_t i = 0; i < count && off + 8 <= len; i++) {
        uint32_t attrId = ((uint32_t)d[off] << 24) | ((uint32_t)d[off + 1] << 16) |
                          ((uint32_t)d[off + 2] << 8) | d[off + 3];
        uint16_t vlen = ((uint16_t)d[off + 6] << 8) | d[off + 7];
        off += 8;
        if (off + vlen > len) vlen = (uint16_t)(len - off);
        char val[256];
        size_t copy = vlen < sizeof(val) - 1 ? vlen : sizeof(val) - 1;
        memcpy(val, d + off, copy);
        val[copy] = '\0';
        off += vlen;

        if (attrId == 1) { strncpy(title, val, sizeof(title) - 1); gotAny = YES; }
        else if (attrId == 2) { strncpy(artist, val, sizeof(artist) - 1); gotAny = YES; }
        else if (attrId == 3) { strncpy(album, val, sizeof(album) - 1); gotAny = YES; }
        else if (attrId == 7) { dur_ms = (uint32_t)strtoul(val, NULL, 10); }
    }

    if (gotAny && (title[0] || artist[0])) {
        logmsg(@"Now Playing: \"%s\" — %s%s%s",
               title[0] ? title : "(unknown)",
               artist[0] ? artist : "(unknown artist)",
               album[0] ? " | " : "", album);
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            strncpy(self.webUi->state.title, title, sizeof(self.webUi->state.title) - 1);
            strncpy(self.webUi->state.artist, artist, sizeof(self.webUi->state.artist) - 1);
            strncpy(self.webUi->state.album, album, sizeof(self.webUi->state.album) - 1);
            if (dur_ms > 0) self.webUi->state.track_dur_ms = dur_ms;
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
    }
}

- (void)handleAvctpResponse:(const uint8_t *)p length:(size_t)len {
    if (len < 6) return;
    uint8_t ctype  = p[3] & 0x0F;
    uint8_t opcode = p[5];
    if (opcode != 0x00 || len < 13) return; // only parse VENDOR_DEPENDENT responses

    uint8_t pdu      = p[9];
    uint8_t pktType  = p[10] & 0x03; // 0=SINGLE, 1=START, 2=CONTINUE, 3=END
    uint16_t plen    = ((uint16_t)p[11] << 8) | p[12];
    const uint8_t *params = p + 13;
    size_t avail = len - 13;
    if (plen > avail) plen = (uint16_t)avail;

    if (pdu == 0x20 && ctype == 0x0C) { // GET_ELEMENT_ATTRIBUTES (STABLE)
        if (pktType == 0) {
            [self parseElementAttributesPayload:params length:plen];
        } else if (pktType == 1) { // START
            [self.avrcpElemReasm setLength:0];
            [self.avrcpElemReasm appendBytes:params length:plen];
            [self sendAvrcpContinueResponse:0x20];
        } else if (pktType == 2) { // CONTINUE
            [self.avrcpElemReasm appendBytes:params length:plen];
            [self sendAvrcpContinueResponse:0x20];
        } else if (pktType == 3) { // END
            [self.avrcpElemReasm appendBytes:params length:plen];
            [self parseElementAttributesPayload:(const uint8_t *)self.avrcpElemReasm.bytes
                                         length:self.avrcpElemReasm.length];
            [self.avrcpElemReasm setLength:0];
        }
    } else if (pdu == 0x30 && ctype == 0x0C && plen >= 9) { // GET_PLAY_STATUS
        self.avrcpUnansweredPolls = 0;
        uint32_t dur = ((uint32_t)params[0] << 24) | ((uint32_t)params[1] << 16) |
                       ((uint32_t)params[2] << 8)  | params[3];
        uint32_t pos = ((uint32_t)params[4] << 24) | ((uint32_t)params[5] << 16) |
                       ((uint32_t)params[6] << 8)  | params[7];
        uint8_t st = params[8];
        if (dur == 0xFFFFFFFFu) dur = 0;
        if (pos == 0xFFFFFFFFu) pos = 0;
        self.avrcpPlayStatus = (int)st;
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            self.webUi->state.play_status = (int)st;
            if (dur > 0) self.webUi->state.track_dur_ms = dur;
            self.webUi->state.track_pos_ms = pos;
            self.webUi->state.track_pos_updated_ms = web_now_ms();
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
    } else if (pdu == 0x31 && (ctype == 0x0F || ctype == 0x0D) && plen >= 1) { // REGISTER_NOTIFICATION
        uint8_t eventId = params[0];
        if (eventId == 0x01 && plen >= 2) { // PLAYBACK_STATUS_CHANGED
            uint8_t st = params[1];
            self.avrcpPlayStatus = (int)st;
            if (self.webUi && self.webUi->running) {
                pthread_mutex_lock(&self.webUi->state.mu);
                self.webUi->state.play_status = (int)st;
                pthread_mutex_unlock(&self.webUi->state.mu);
            }
            if (ctype == 0x0D) { // CHANGED -> re-register & refresh position
                logmsg(@"AVRCP Playback status changed -> %s",
                       st == 1 ? "PLAYING" : (st == 2 ? "PAUSED" : "STOPPED"));
                [self sendAvrcpRegisterNotification:0x01];
                [self sendAvrcpGetPlayStatus];
            }
        } else if (eventId == 0x02) { // TRACK_CHANGED
            if (ctype == 0x0D) { // CHANGED -> re-register & fetch new track metadata!
                logmsg(@"AVRCP Track changed -> fetching Now Playing metadata...");
                [self sendAvrcpRegisterNotification:0x02];
                [self sendAvrcpGetElementAttributes];
                [self sendAvrcpGetPlayStatus];
            }
        }
    }
}

- (void)handleWebMediaCmd:(NSString *)cmd {
    dispatch_async(self.avdtpQueue, ^{
        if ([cmd isEqualToString:@"play"]) {
            [self sendAvrcpPassThrough:0x44];
        } else if ([cmd isEqualToString:@"pause"]) {
            [self sendAvrcpPassThrough:0x46];
        } else if ([cmd isEqualToString:@"toggle"]) {
            uint8_t op = (self.avrcpPlayStatus == 1 || self.streaming) ? 0x46 : 0x44;
            if (self.avrcpPlayStatus == 2) op = 0x44;
            [self sendAvrcpPassThrough:op];
        } else if ([cmd isEqualToString:@"next"]) {
            [self sendAvrcpPassThrough:0x4B];
        } else if ([cmd isEqualToString:@"prev"]) {
            [self sendAvrcpPassThrough:0x4C];
        }
    });
}

- (void)handleWebEqPreset:(NSString *)preset {
    dispatch_async(self.avdtpQueue, ^{
        self.userSetEq = YES;
        self.eqPresetName = preset ?: @"mini";
        self.eqEnabled = ![self.eqPresetName isEqualToString:@"flat"];
        mini_eq_set_preset(&self->_decoder.eq, [self.eqPresetName UTF8String]);
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            strncpy(self.webUi->state.eq_preset, [self.eqPresetName UTF8String], sizeof(self.webUi->state.eq_preset) - 1);
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
        logmsg(@"Web UI switched EQ preset -> %s", [self.eqPresetName UTF8String]);
    });
}

- (void)handleWebVolume:(int)pct {
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    dispatch_async(self.avdtpQueue, ^{
        uint8_t vol = (uint8_t)lround((pct * 127.0) / 100.0);
        self.avrcpVolume = vol;
        if (self.directOut) {
            direct_stereo_set_avrcp_volume(self.directOut, vol);
        } else {
            set_snapcast_volume_all(pct, vol == 0);
        }
        [self notifyAvrcpVolumeChanged:vol];
        if (self.webUi && self.webUi->running) {
            pthread_mutex_lock(&self.webUi->state.mu);
            self.webUi->state.volume_pct = pct;
            pthread_mutex_unlock(&self.webUi->state.mu);
        }
    });
}

- (void)sendAvdtpDelayReport {
    if (!self.peerHasDelayReport || !self.sigSock || self.activeSeid <= 0) return;
    uint16_t delayTenthMs = self.directOut
        ? (uint16_t)lrint((self.directOut->target_ms + 8.0) * 10.0)
        : 1500;
    uint8_t dr[5] = {
        (uint8_t)(((++self.localTxLabel & 0x0F) << 4) | AVDTP_MSG_COMMAND),
        AVDTP_DELAYREPORT,
        (uint8_t)(self.activeSeid << 2),
        (uint8_t)(delayTenthMs >> 8), (uint8_t)(delayTenthMs & 0xFF)
    };
    [self sendSig:dr length:5];
}

- (void)handleWebLatency:(double)ms {
    if (ms < 20.0) ms = 20.0;
    if (ms > 150.0) ms = 150.0;
    dispatch_async(self.avdtpQueue, ^{
        self.userSetLatency = YES;
        if (self.directOut) {
            // AAC-LC frames are 21.33 ms each so require >= 38 ms software buffer; SBC works down to 12 ms
            double minBufMs = (self.activeSeid == SEID_AAC) ? 38.0 : 12.0;
            double actualMs = direct_audio_set_target_ms_ex(&self.directOut->localR, ms, minBufMs, 1);
            self.directOut->target_ms = actualMs;
            if (self.streaming) {
                direct_stereo_send_ctrl(self.directOut, BT_UDP_FLAG_RESET);
            }
            [self sendAvdtpDelayReport];
            if (self.webUi && self.webUi->running) {
                pthread_mutex_lock(&self.webUi->state.mu);
                self.webUi->state.target_ms = actualMs;
                self.webUi->state.buf_target_ms = self.directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE;
                pthread_mutex_unlock(&self.webUi->state.mu);
            }
            logmsg(@"Web UI updated sync latency target -> %.1f ms (effective %.1f ms, buf=%.1f ms, snap=1)",
                   ms, actualMs, self.directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE);
        }
    });
}

- (void)handleAvctpPacket:(const uint8_t *)p length:(size_t)len {
    if (len < 6) return;
    uint8_t b0 = p[0];
    uint8_t tx = (b0 >> 4) & 0x0F;
    uint8_t cr = (b0 >> 1) & 0x01; // 0 = command, 1 = response
    uint16_t pid = ((uint16_t)p[1] << 8) | p[2];

    if (pid != 0x110E) return;
    if (cr == 1) {
        [self handleAvctpResponse:p length:len];
        return;
    }

    uint8_t ctype   = p[3] & 0x0F;
    uint8_t subunit = p[4];
    uint8_t opcode  = p[5];

    NSMutableString *hex = [NSMutableString string];
    for (size_t i = 0; i < len && i < 32; i++) [hex appendFormat:@"%02x ", p[i]];
    logmsg(@"AVRCP RX CMD tx=%u ctype=0x%x op=0x%02x (%zu B): %@", tx, ctype, opcode, len, hex);

    uint8_t avctpRsp0 = (uint8_t)((tx << 4) | 0x02); // SINGLE, RESPONSE, valid PID

    if (opcode == 0x30) { // UNIT_INFO
        uint8_t rsp[11] = { avctpRsp0, 0x11, 0x0E, 0x0C, 0xFF, 0x30, 0x07, 0x48, 0x00, 0x19, 0x58 };
        [self sendAvrcp:rsp length:sizeof(rsp)];
        return;
    }
    if (opcode == 0x31) { // SUBUNIT_INFO
        uint8_t page = (len > 6) ? (p[6] & 0x70) : 0;
        uint8_t rsp[11] = { avctpRsp0, 0x11, 0x0E, 0x0C, 0xFF, 0x31, (uint8_t)(page | 0x07), 0x48, 0xFF, 0xFF, 0xFF };
        [self sendAvrcp:rsp length:sizeof(rsp)];
        return;
    }
    if (opcode == 0x7C && len >= 8) { // PASS_THROUGH
        uint8_t rsp[32];
        size_t rlen = len < sizeof(rsp) ? len : sizeof(rsp);
        memcpy(rsp, p, rlen);
        rsp[0] = avctpRsp0;
        rsp[3] = 0x09; // ACCEPTED
        [self sendAvrcp:rsp length:rlen];
        return;
    }
    if (opcode == 0x00 && len >= 13) { // VENDOR_DEPENDENT (Bluetooth SIG 00:19:58)
        uint8_t pdu = p[9];
        uint16_t plen = ((uint16_t)p[11] << 8) | p[12];
        const uint8_t *params = (len >= 13) ? (p + 13) : NULL;
        size_t avail = (len >= 13) ? (len - 13) : 0;
        if (plen > avail) plen = (uint16_t)avail;

        if (pdu == 0x10 && plen >= 1) { // GET_CAPABILITIES
            uint8_t capId = params[0];
            if (capId == 0x02) { // COMPANY_ID
                uint8_t rsp[18] = {
                    avctpRsp0, 0x11, 0x0E, 0x0C, subunit, 0x00,
                    0x00, 0x19, 0x58, 0x10, 0x00, 0x00, 0x05,
                    0x02, 0x01, 0x00, 0x19, 0x58
                };
                logmsg(@"  -> AVRCP GET_CAPABILITIES(COMPANY_ID)");
                [self sendAvrcp:rsp length:sizeof(rsp)];
                return;
            } else if (capId == 0x03) { // EVENTS_SUPPORTED -> EVENT_VOLUME_CHANGED (0x0D)
                uint8_t rsp[16] = {
                    avctpRsp0, 0x11, 0x0E, 0x0C, subunit, 0x00,
                    0x00, 0x19, 0x58, 0x10, 0x00, 0x00, 0x03,
                    0x03, 0x01, 0x0D
                };
                logmsg(@"  -> AVRCP GET_CAPABILITIES(EVENTS_SUPPORTED: EVENT_VOLUME_CHANGED)");
                [self sendAvrcp:rsp length:sizeof(rsp)];
                return;
            }
        } else if (pdu == 0x31 && plen >= 1) { // REGISTER_NOTIFICATION
            uint8_t eventId = params[0];
            if (eventId == 0x0D) { // EVENT_VOLUME_CHANGED
                self.avrcpVolNotifyPending = YES;
                self.avrcpVolNotifyTx = tx;
                uint8_t rsp[15] = {
                    avctpRsp0, 0x11, 0x0E, 0x0F, subunit, 0x00, // 0x0F = INTERIM
                    0x00, 0x19, 0x58, 0x31, 0x00, 0x00, 0x02,
                    0x0D, (uint8_t)(self.avrcpVolume & 0x7F)
                };
                logmsg(@"  -> AVRCP REGISTER_NOTIFICATION(VOLUME_CHANGED) INTERIM vol=0x%02x (%d%%)",
                       self.avrcpVolume, (int)lround((self.avrcpVolume * 100.0) / 127.0));
                [self sendAvrcp:rsp length:sizeof(rsp)];
                return;
            } else {
                // Unsupported event -> REJECTED with invalid parameter (0x01)
                uint8_t rsp[14] = {
                    avctpRsp0, 0x11, 0x0E, 0x0A, subunit, 0x00,
                    0x00, 0x19, 0x58, 0x31, 0x00, 0x00, 0x01, 0x01
                };
                [self sendAvrcp:rsp length:sizeof(rsp)];
                return;
            }
        } else if (pdu == 0x50 && plen >= 1) { // SET_ABSOLUTE_VOLUME
            uint8_t vol = params[0] & 0x7F;
            self.avrcpVolume = vol;
            int pct = (int)lround((vol * 100.0) / 127.0);
            BOOL muted = (vol == 0);
            logmsg(@"  -> AVRCP SET_ABSOLUTE_VOLUME: 0x%02x -> %d%% (muted=%d, mode=%s)",
                   vol, pct, muted, self.directOut ? "direct" : "snapcast");
            if (self.directOut) {
                direct_stereo_set_avrcp_volume(self.directOut, vol);
            } else {
                set_snapcast_volume_all(pct, muted);
            }
            if (self.webUi && self.webUi->running) {
                pthread_mutex_lock(&self.webUi->state.mu);
                self.webUi->state.volume_pct = pct;
                pthread_mutex_unlock(&self.webUi->state.mu);
            }

            uint8_t rsp[14] = {
                avctpRsp0, 0x11, 0x0E, 0x09, subunit, 0x00, // 0x09 = ACCEPTED
                0x00, 0x19, 0x58, 0x50, 0x00, 0x00, 0x01, vol
            };
            [self sendAvrcp:rsp length:sizeof(rsp)];
            return;
        }
    }

    // Fallback: NOT_IMPLEMENTED
    uint8_t rsp[32];
    size_t rlen = len < sizeof(rsp) ? len : sizeof(rsp);
    memcpy(rsp, p, rlen);
    rsp[0] = avctpRsp0;
    rsp[3] = 0x08; // NOT_IMPLEMENTED
    [self sendAvrcp:rsp length:rlen];
}

// Split any coalesced AVCTP commands arriving on bluetoothd's SOCK_STREAM pipe
- (void)handleAvctpBytes:(const uint8_t *)buf length:(size_t)len {
    size_t pos = 0;
    while (pos + 6 <= len) {
        const uint8_t *p = buf + pos;
        size_t rem = len - pos;
        size_t pktLen = rem;
        uint8_t opcode = p[5];
        if (opcode == 0x00 && rem >= 13) {
            uint16_t plen = ((uint16_t)p[11] << 8) | p[12];
            if ((size_t)(13 + plen) <= rem) pktLen = (size_t)(13 + plen);
        } else if ((opcode == 0x30 || opcode == 0x31) && rem >= 11) {
            pktLen = 11;
        } else if (opcode == 0x7C && rem >= 8) {
            size_t dlen = p[7];
            if (8 + dlen <= rem) pktLen = 8 + dlen;
        }
        [self handleAvctpPacket:p length:pktLen];
        pos += pktLen;
    }
}

- (void)sendSig:(const uint8_t *)buf length:(size_t)len {
    if (!self.sigSock || self.sigSock.fd < 0 || len == 0) return;
    NSMutableString *hex = [NSMutableString string];
    for (size_t i = 0; i < len && i < 32; i++) [hex appendFormat:@"%02x ", buf[i]];
    logmsg(@"  AVDTP TX (%zu B): %@", len, hex);
    ssize_t n = send(self.sigSock.fd, buf, len, 0);
    if (n != (ssize_t)len) {
        logmsg(@"  WARNING: send() returned %zd (expected %zu, errno=%d)", n, len, errno);
    }
}

- (void)handleAvdtpSignaling:(const uint8_t *)data length:(size_t)len {
    if (len < 2) return;
    uint8_t b0 = data[0];
    uint8_t tx  = (b0 >> 4) & 0x0F;
    uint8_t pkt = (b0 >> 2) & 0x03;
    uint8_t msg = b0 & 0x03;

    if (pkt == AVDTP_PKT_START) {
        [self.sigReasmBuf setLength:0];
        if (len < 3) return;
        uint8_t synthetic[2] = { (uint8_t)((tx << 4) | msg), data[2] };
        [self.sigReasmBuf appendBytes:synthetic length:2];
        if (len > 3) [self.sigReasmBuf appendBytes:data + 3 length:len - 3];
        return;
    } else if (pkt == AVDTP_PKT_CONTINUE) {
        if (len > 1) [self.sigReasmBuf appendBytes:data + 1 length:len - 1];
        return;
    } else if (pkt == AVDTP_PKT_END) {
        if (len > 1) [self.sigReasmBuf appendBytes:data + 1 length:len - 1];
        data = (const uint8_t *)self.sigReasmBuf.bytes;
        len  = self.sigReasmBuf.length;
        if (len < 2) return;
        tx  = (data[0] >> 4) & 0x0F;
        msg = data[0] & 0x03;
    }

    uint8_t sig = data[1] & 0x3F;

    if (msg != AVDTP_MSG_COMMAND) {
        logmsg(@"AVDTP RX response msg=%u sig=0x%02x tx=%u len=%zu", msg, sig, tx, len);
        return;
    }

    NSMutableString *hex = [NSMutableString string];
    for (size_t i = 0; i < len && i < 32; i++) [hex appendFormat:@"%02x ", data[i]];
    logmsg(@"AVDTP RX CMD sig=0x%02x tx=%u (%zu B): %@", sig, tx, len, hex);

    uint8_t hdrAccept = (uint8_t)((tx << 4) | (AVDTP_PKT_SINGLE << 2) | AVDTP_MSG_ACCEPT);
    uint8_t hdrReject = (uint8_t)((tx << 4) | (AVDTP_PKT_SINGLE << 2) | AVDTP_MSG_REJECT);

    switch (sig) {
        case AVDTP_DISCOVER: {
            BOOL forceSbc = self.sbcOnly || self.peerIsGamingConsole;
            uint8_t rsp[6];
            size_t rlen = 2;
            rsp[0] = hdrAccept;
            rsp[1] = AVDTP_DISCOVER;
            rsp[rlen++] = (uint8_t)((SEID_SBC << 2) | ((self.activeSeid == SEID_SBC && self.streamOpen) ? 0x02 : 0x00));
            rsp[rlen++] = 0x08; // Audio Sink
            if (!forceSbc) {
                rsp[rlen++] = (uint8_t)((SEID_AAC << 2) | ((self.activeSeid == SEID_AAC && self.streamOpen) ? 0x02 : 0x00));
                rsp[rlen++] = 0x08; // Audio Sink
            }
            logmsg(@"  -> DISCOVER reply (%s%s)",
                   forceSbc ? "SBC" : "SBC + AAC",
                   (self.peerIsGamingConsole && !self.sbcOnly) ? " — gaming low-latency mode" : "");
            [self sendSig:rsp length:rlen];
            break;
        }

        case AVDTP_GET_CAPABILITIES:
        case AVDTP_GET_ALL_CAPABILITIES: {
            if (len < 3) break;
            uint8_t seid = (data[2] >> 2) & 0x3F;
            BOOL all = (sig == AVDTP_GET_ALL_CAPABILITIES);
            BOOL forceSbc = self.sbcOnly || self.peerIsGamingConsole;
            uint8_t rsp[32];
            size_t n = 0;
            rsp[n++] = hdrAccept;
            rsp[n++] = sig;
            rsp[n++] = 0x01; rsp[n++] = 0x00; // Media Transport

            if (seid == SEID_SBC) {
                rsp[n++] = 0x07; rsp[n++] = 0x06;
                rsp[n++] = 0x00; // Audio
                rsp[n++] = 0x00; // SBC
                rsp[n++] = 0x3F; // 44.1/48kHz + all channel modes
                rsp[n++] = 0xFF; // all blocks/subbands/alloc
                rsp[n++] = 0x02; // min bitpool
                rsp[n++] = 0x35; // max bitpool 53
            } else if (seid == SEID_AAC && !forceSbc) {
                rsp[n++] = 0x07; rsp[n++] = 0x08;
                rsp[n++] = 0x00; // Audio
                rsp[n++] = 0x02; // MPEG-2,4 AAC
                rsp[n++] = 0xC0; // MPEG-2 AAC LC | MPEG-4 AAC LC
                rsp[n++] = 0x01; // 44.1 kHz
                rsp[n++] = 0x8C; // 48 kHz | 1ch | 2ch
                rsp[n++] = 0x84; // VBR | bitrate[22:16]
                rsp[n++] = 0xE2; // bitrate[15:8] (320kbps)
                rsp[n++] = 0x00; // bitrate[7:0]
            } else {
                uint8_t rej[3] = { hdrReject, sig, 0x12 };
                [self sendSig:rej length:3];
                break;
            }
            if (all) {
                rsp[n++] = 0x08; rsp[n++] = 0x00; // Delay Reporting
            }
            logmsg(@"  -> GET_%sCAPABILITIES reply for SEID %u", all ? "ALL_" : "", seid);
            [self sendSig:rsp length:n];
            break;
        }

        case AVDTP_SET_CONFIGURATION: {
            if (len < 4) break;
            uint8_t acp = (data[2] >> 2) & 0x3F;
            uint8_t intl = (data[3] >> 2) & 0x3F;
            BOOL forceSbc = self.sbcOnly || self.peerIsGamingConsole;
            if (acp != SEID_SBC && (acp != SEID_AAC || forceSbc)) {
                uint8_t rej[4] = { hdrReject, sig, 0x00, 0x12 };
                [self sendSig:rej length:4];
                break;
            }
            self.activeSeid = acp;
            self.intSeid = intl;
            self.savedConfigCaps = [NSData dataWithBytes:data + 4 length:len - 4];

            BOOL hasDelayReport = NO;
            size_t pos = 4;
            while (pos + 2 <= len) {
                uint8_t cat = data[pos];
                uint8_t losc = data[pos + 1];
                if (cat == 0x08) hasDelayReport = YES;
                pos += 2 + losc;
            }
            self.peerHasDelayReport = hasDelayReport;

            if (decoder_init(&_decoder, acp, self.eqEnabled ? 1 : 0) != 0) {
                uint8_t rej[4] = { hdrReject, sig, 0x07, 0x29 };
                [self sendSig:rej length:4];
                break;
            }
            if (!self.userSetEq && self.eqEnabled) {
                self.eqPresetName = self.peerIsGamingConsole ? @"gaming" : @"mini";
                if (self.webUi && self.webUi->running) {
                    pthread_mutex_lock(&self.webUi->state.mu);
                    strncpy(self.webUi->state.eq_preset, [self.eqPresetName UTF8String], sizeof(self.webUi->state.eq_preset) - 1);
                    pthread_mutex_unlock(&self.webUi->state.mu);
                }
            }
            mini_eq_set_preset(&_decoder.eq, [self.eqPresetName UTF8String]);
            // Auto-tune buffer depth by codec & device unless user manually pinned latency:
            // - Gaming console SBC (e.g. Nintendo Switch 2) -> start at 56 ms, live adaptive jitter tracks RF bursts (44-88 ms)
            // - Standard SBC -> defaultLatencyMs (min 28 ms)
            // - AAC-LC (e.g. iPhone) batches 3-4 frames (~65 ms radio bursts) -> 80 ms for 0 underruns
            if (self.directOut && !self.userSetLatency) {
                double autoMs;
                double minBufMs;
                if (acp == SEID_AAC) {
                    autoMs = 80.0;
                    minBufMs = 38.0;
                } else if (self.peerIsGamingConsole) {
                    autoMs = 56.0;
                    minBufMs = 12.0;
                } else {
                    autoMs = self.defaultLatencyMs < 28.0 ? 28.0 : self.defaultLatencyMs;
                    minBufMs = 12.0;
                }
                double actualMs = direct_audio_set_target_ms_ex(&self.directOut->localR, autoMs, minBufMs, 0);
                self.directOut->target_ms = actualMs;
                logmsg(@"  -> Auto-tuned direct sync latency for %s -> %.1f ms (buf=%.1f ms)",
                       acp == SEID_AAC ? "AAC-LC" : "SBC", actualMs,
                       self.directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE);
            }
            if (self.webUi && self.webUi->running) {
                pthread_mutex_lock(&self.webUi->state.mu);
                strncpy(self.webUi->state.codec, acp == SEID_AAC ? "AAC-LC" : "SBC", sizeof(self.webUi->state.codec) - 1);
                if (self.directOut) {
                    self.webUi->state.target_ms = self.directOut->target_ms;
                    self.webUi->state.buf_target_ms = self.directOut->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE;
                }
                pthread_mutex_unlock(&self.webUi->state.mu);
            }

            uint8_t rsp[2] = { hdrAccept, AVDTP_SET_CONFIGURATION };
            logmsg(@"  -> SET_CONFIGURATION accepted: SEID=%u (%s) intSEID=%u delayReport=%d",
                   acp, acp == SEID_AAC ? "AAC" : "SBC", intl, hasDelayReport);
            [self sendSig:rsp length:2];

            if (hasDelayReport) {
                [self sendAvdtpDelayReport];
            }
            break;
        }

        case AVDTP_GET_CONFIGURATION: {
            NSMutableData *rsp = [NSMutableData dataWithCapacity:2 + self.savedConfigCaps.length];
            uint8_t hdr[2] = { hdrAccept, AVDTP_GET_CONFIGURATION };
            [rsp appendBytes:hdr length:2];
            if (self.savedConfigCaps) [rsp appendData:self.savedConfigCaps];
            [self sendSig:(const uint8_t *)rsp.bytes length:rsp.length];
            break;
        }

        case AVDTP_RECONFIGURE: {
            if (len >= 3) {
                self.savedConfigCaps = [NSData dataWithBytes:data + 3 length:len - 3];
                decoder_init(&_decoder, self.activeSeid, self.eqEnabled ? 1 : 0);
            }
            uint8_t rsp[2] = { hdrAccept, AVDTP_RECONFIGURE };
            [self sendSig:rsp length:2];
            break;
        }

        case AVDTP_OPEN: {
            self.streamOpen = YES;
            uint8_t rsp[2] = { hdrAccept, AVDTP_OPEN };
            logmsg(@"  -> OPEN accepted (waiting for Media L2CAP channel on PSM 0x0019)");
            [self sendSig:rsp length:2];
            break;
        }

        case AVDTP_START: {
            self.streaming = YES;
            self.rtpSynced = NO;
            [self flushOutputs];
            if (self.webUi && self.webUi->running) {
                pthread_mutex_lock(&self.webUi->state.mu);
                self.webUi->state.streaming = 1;
                if (self.avrcpPlayStatus != 1) self.webUi->state.play_status = 1;
                pthread_mutex_unlock(&self.webUi->state.mu);
            }
            if (self.avrcpSock && self.peerSupportsAvrcpMedia) {
                [self sendAvrcpGetElementAttributes];
                [self sendAvrcpGetPlayStatus];
            }
            if (!self.connectedDeviceName.length) {
                [self refreshConnectedDeviceName];
            }
            if (!self.directOut) {
                if (self.writerL) {
                    route_snapcast_stereo_bluetooth(self.snapLeftClientId);
                } else if (self.snapStreamId.length > 0) {
                    switch_snapcast_to_stream(self.snapStreamId);
                }
            }
            uint8_t rsp[2] = { hdrAccept, AVDTP_START };
            if (self.directOut) {
                logmsg(@"  -> START accepted! Direct low-latency stereo LIVE -> Local CoreAudio (R) + UDP %s (L) @ %.1f ms",
                       self.directOut->has_peer ? self.directOut->peer_desc : "none",
                       self.directOut->target_ms);
            } else {
                logmsg(@"  -> START accepted! Audio streaming LIVE -> %s%s%s",
                       self.writer->fifo_path,
                       self.writerL ? " (R) + " : "",
                       self.writerL ? self.writerL->fifo_path : "");
            }
            [self sendSig:rsp length:2];
            break;
        }

        case AVDTP_SUSPEND: {
            self.streaming = NO;
            self.rtpSynced = NO;
            [self disconnectOutputs];
            if (self.webUi && self.webUi->running) {
                pthread_mutex_lock(&self.webUi->state.mu);
                self.webUi->state.streaming = 0;
                pthread_mutex_unlock(&self.webUi->state.mu);
            }
            uint8_t rsp[2] = { hdrAccept, AVDTP_SUSPEND };
            logmsg(@"  -> SUSPEND accepted");
            [self sendSig:rsp length:2];
            break;
        }

        case AVDTP_CLOSE: {
            self.streaming = NO;
            self.streamOpen = NO;
            [self disconnectOutputs];
            uint8_t rsp[2] = { hdrAccept, AVDTP_CLOSE };
            logmsg(@"  -> CLOSE accepted");
            [self sendSig:rsp length:2];
            break;
        }

        case AVDTP_ABORT: {
            self.streaming = NO;
            self.streamOpen = NO;
            self.activeSeid = 0;
            [self disconnectOutputs];
            uint8_t rsp[2] = { hdrAccept, AVDTP_ABORT };
            logmsg(@"  -> ABORT accepted");
            [self sendSig:rsp length:2];
            break;
        }

        case AVDTP_DELAYREPORT: {
            uint8_t rsp[2] = { hdrAccept, AVDTP_DELAYREPORT };
            [self sendSig:rsp length:2];
            break;
        }

        default: {
            uint8_t rej[2] = { (uint8_t)((tx << 4) | AVDTP_MSG_GEN_REJ), sig };
            logmsg(@"  -> Unknown AVDTP signal 0x%02x, sending GENERAL_REJECT", sig);
            [self sendSig:rej length:2];
            break;
        }
    }
}

@end

// ---------------------------------------------------------------------------
// Local Process Hook on CBClassicManager -handleMsg:args:
// Directly intercepts XPC msg 0x1b (Classic L2CAP Channel Opened) from bluetoothd
// with kCBMsgArgSocket (raw POSIX fd) before CoreBluetooth can drop/close it!
// ---------------------------------------------------------------------------
static IMP orig_classicHandleMsg = NULL;

static int extract_fd(id val) {
    if (!val) return -1;
    if ([val isKindOfClass:[NSNumber class]]) return [(NSNumber *)val intValue];
    if ([val respondsToSelector:@selector(fileDescriptor)]) {
        return ((int (*)(id, SEL))objc_msgSend)(val, @selector(fileDescriptor));
    }
    return -1;
}

static void swizzled_classicHandleMsg(id self, SEL _cmd, unsigned short msg, id args) {
    if (msg == 0x1b && [args isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)args;
        uint16_t psm = (uint16_t)[d[@"kCBMsgArgPSM"] unsignedIntValue];
        uint16_t cid = (uint16_t)[d[@"kCBMsgArgCID"] unsignedIntValue];
        uint16_t mtu = (uint16_t)[d[@"kCBMsgArgOutMTU"] unsignedIntValue];
        int res      = [d[@"kCBMsgArgResult"] intValue];
        int rawFd    = extract_fd(d[@"kCBMsgArgSocket"]);

        // Resolve peer name & BT address directly from CBClassicManager before AVDTP_DISCOVER arrives
        NSString *peerName = nil;
        NSString *peerAddr = nil;
        id peerObj = nil;
        id uuidObj = d[@"kCBMsgArgDeviceUUID"];
        NSUUID *nsuuid = nil;
        if ([uuidObj isKindOfClass:[NSUUID class]]) {
            nsuuid = (NSUUID *)uuidObj;
        } else if ([uuidObj isKindOfClass:[NSString class]]) {
            nsuuid = [[NSUUID alloc] initWithUUIDString:(NSString *)uuidObj];
        }
        SEL selById = NSSelectorFromString(@"peerWithIdentifier:");
        if (nsuuid && [self respondsToSelector:selById]) {
            peerObj = ((id (*)(id, SEL, id))objc_msgSend)(self, selById, nsuuid);
        }
        SEL selByInfo = NSSelectorFromString(@"peerWithInfo:");
        if (!peerObj && [self respondsToSelector:selByInfo]) {
            peerObj = ((id (*)(id, SEL, id))objc_msgSend)(self, selByInfo, d);
        }
        if (peerObj) {
            SEL selName = NSSelectorFromString(@"name");
            SEL selAddr = NSSelectorFromString(@"addressString");
            if ([peerObj respondsToSelector:selName]) {
                id n = ((id (*)(id, SEL))objc_msgSend)(peerObj, selName);
                if ([n isKindOfClass:[NSString class]]) peerName = (NSString *)n;
            }
            if ([peerObj respondsToSelector:selAddr]) {
                id a = ((id (*)(id, SEL))objc_msgSend)(peerObj, selAddr);
                if ([a isKindOfClass:[NSString class]]) peerAddr = (NSString *)a;
            }
        }

        logmsg(@"[CBClassicManager] msg=0x1b (L2CAP OPEN) psm=0x%04x cid=0x%04x mtu=%u res=%d fd=%d peer=\"%@\" (%@)",
               psm, cid, mtu, res, rawFd, peerName ?: @"?", peerAddr ?: @"?");
        if ((psm == AVDTP_PSM || psm == AVCTP_PSM) && res == 0 && rawFd >= 0 && g_sink) {
            // Take direct ownership of rawFd — do NOT let CoreBluetooth drop or close it!
            [g_sink handleIncomingSocketFD:rawFd psm:psm cid:cid outMTU:mtu peerName:peerName peerAddr:peerAddr];
            return;
        }
    } else if (msg == 0x1c && [args isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)args;
        logmsg(@"[CBClassicManager] msg=0x1c (L2CAP DISCONNECTED) psm=0x%04x res=%d",
               [d[@"kCBMsgArgPSM"] unsignedIntValue], [d[@"kCBMsgArgResult"] intValue]);
    }
    if (orig_classicHandleMsg) {
        ((void (*)(id, SEL, unsigned short, id))orig_classicHandleMsg)(self, _cmd, msg, args);
    }
}

static IMP orig_pairingFailed = NULL;

static void swizzled_pairingFailed(id self, SEL _cmd, id agent, id peer, NSError *error) {
    if (orig_pairingFailed) {
        ((void (*)(id, SEL, id, id, id))orig_pairingFailed)(self, _cmd, agent, peer, error);
    }
    if (!error || !peer) return;
    // macOS bluetoothd rejects Just Works re-pairing from an already-paired Nintendo Switch
    // with CBInternalErrorDomain Code=11 ("Pincode or Link Key was incorrect").
    // Auto-heal ONLY for Nintendo Switch so its automatic 3-second retry pairs cleanly!
    if (error.code == 11 && [error.domain containsString:@"CBInternalErrorDomain"]) {
        NSString *pName = nil;
        NSString *pAddr = nil;
        SEL selName = NSSelectorFromString(@"name");
        SEL selAddr = NSSelectorFromString(@"addressString");
        if ([peer respondsToSelector:selName]) {
            id n = ((id (*)(id, SEL))objc_msgSend)(peer, selName);
            if ([n isKindOfClass:[NSString class]]) pName = (NSString *)n;
        }
        if ([peer respondsToSelector:selAddr]) {
            id a = ((id (*)(id, SEL))objc_msgSend)(peer, selAddr);
            if ([a isKindOfClass:[NSString class]]) pAddr = (NSString *)a;
        }
        if (is_gaming_console_name(pName)) {
            logmsg(@"Auto-healing stale gaming pairing for \"%@\" (%@) after Code=11 rejection — removing stale record so retry pairs cleanly!",
                   pName, pAddr ?: @"?");
            dispatch_async(dispatch_get_main_queue(), ^{
                SEL selRemove = NSSelectorFromString(@"remove");
                for (IOBluetoothDevice *dev in [IOBluetoothDevice pairedDevices]) {
                    BOOL match = NO;
                    if (pAddr.length > 0 && dev.addressString) {
                        match = ([[dev.addressString stringByReplacingOccurrencesOfString:@"-" withString:@":"]
                                     caseInsensitiveCompare:[pAddr stringByReplacingOccurrencesOfString:@"-" withString:@":"]] == NSOrderedSame);
                    } else if (pName.length > 0 && dev.name) {
                        match = ([dev.name caseInsensitiveCompare:pName] == NSOrderedSame);
                    }
                    if (match && [dev respondsToSelector:selRemove]) {
                        ((void (*)(id, SEL))objc_msgSend)(dev, selRemove);
                        logmsg(@"  -> Removed stale pairing record for \"%@\" (%@)", dev.name ?: @"?", dev.addressString ?: @"?");
                    }
                }
            });
        }
    }
}

static void install_classic_l2cap_hook(void) {
    Class mgrCls = NSClassFromString(@"CBClassicManager");
    if (!mgrCls) {
        logmsg(@"ERROR: CBClassicManager class not found!");
        return;
    }
    Method m = class_getInstanceMethod(mgrCls, NSSelectorFromString(@"handleMsg:args:"));
    if (m) {
        orig_classicHandleMsg = method_setImplementation(m, (IMP)swizzled_classicHandleMsg);
        logmsg(@"Installed CBClassicManager -handleMsg:args: hook (intercepts msg 0x1b L2CAP fd)");
    } else {
        logmsg(@"ERROR: CBClassicManager -handleMsg:args: method not found!");
    }

    Class coordCls = NSClassFromString(@"IOBluetoothCoreBluetoothCoordinator");
    if (coordCls) {
        Method pm = class_getInstanceMethod(coordCls, NSSelectorFromString(@"pairingAgent:peerDidFailToCompletePairing:error:"));
        if (pm) {
            orig_pairingFailed = method_setImplementation(pm, (IMP)swizzled_pairingFailed);
            logmsg(@"Installed Switch pairing auto-heal hook (recovers stale Code=11 Just Works rejections)");
        }
    }
}

// ---------------------------------------------------------------------------
// Signal Handling & Main
// ---------------------------------------------------------------------------
static volatile sig_atomic_t g_stop = 0;
static void on_signal(int sig) { (void)sig; g_stop = 1; }

static void set_audio_cod(IOBluetoothHostController *ctl, double durationSec) {
    uint32_t audioCoD = 0x240414;
    SEL sel = NSSelectorFromString(@"setClassOfDevice:forTimeInterval:");
    if ([ctl respondsToSelector:sel]) {
        typedef IOReturn (*SetCoDFn)(id, SEL, uint32_t, NSTimeInterval);
        SetCoDFn fn = (SetCoDFn)[ctl methodForSelector:sel];
        IOReturn r = fn(ctl, sel, audioCoD, durationSec);
        logmsg(@"Set Class of Device = 0x%06x (Loudspeaker) for %.0fs -> status=%d", audioCoD, durationSec, r);
    }
}

static void web_cb_media(void *ctx, const char *cmd) {
    A2DPSink *sink = (__bridge A2DPSink *)ctx;
    if (sink && cmd) [sink handleWebMediaCmd:[NSString stringWithUTF8String:cmd]];
}
static void web_cb_eq(void *ctx, const char *preset) {
    A2DPSink *sink = (__bridge A2DPSink *)ctx;
    if (sink && preset) [sink handleWebEqPreset:[NSString stringWithUTF8String:preset]];
}
static void web_cb_volume(void *ctx, int pct) {
    A2DPSink *sink = (__bridge A2DPSink *)ctx;
    if (sink) [sink handleWebVolume:pct];
}
static void web_cb_latency(void *ctx, double ms) {
    A2DPSink *sink = (__bridge A2DPSink *)ctx;
    if (sink) [sink handleWebLatency:ms];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        signal(SIGPIPE, SIG_IGN);
        signal(SIGINT, on_signal);
        signal(SIGTERM, on_signal);

        NSString *fifoPath = nil;
        NSString *tcpHost = @"127.0.0.1";
        int tcpPortR = 4953;
        int tcpPortL = 4954;
        BOOL directMode = YES;
        const char *envPeer = getenv("BT_UDP_PEER");
        NSString *peerHost = (envPeer && envPeer[0]) ? [NSString stringWithUTF8String:envPeer] : nil;
        const char *envKeyFile = getenv("BT_UDP_KEY_FILE");
        NSString *keyFile = (envKeyFile && envKeyFile[0]) ? [NSString stringWithUTF8String:envKeyFile] : nil;
        int peerPort = BT_UDP_PORT;
        double latencyMs = 38.0;
        BOOL stereoSplit = YES;
        BOOL eqEnabled = YES;
        NSString *snapStream = @"Bluetooth";
        NSString *snapLeftClient = @"left-mini";
        NSString *serviceName = @"Mac mini Speakers";
        NSString *testFile = nil;
        int testSeid = 0;
        BOOL discoverable = YES;
        BOOL sbcOnly = NO;
        BOOL webEnabled = YES;
        NSString *webBind = @"127.0.0.1";
        int webPort = 8787;

        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--fifo") == 0 && i + 1 < argc) {
                fifoPath = [NSString stringWithUTF8String:argv[++i]];
                directMode = NO;
                stereoSplit = NO;
            } else if (strcmp(argv[i], "--snapcast") == 0) {
                directMode = NO;
            } else if (strcmp(argv[i], "--peer") == 0 && i + 1 < argc) {
                NSString *hp = [NSString stringWithUTF8String:argv[++i]];
                NSArray *parts = [hp componentsSeparatedByString:@":"];
                peerHost = parts[0];
                if (parts.count == 2) peerPort = [parts[1] intValue];
            } else if (strcmp(argv[i], "--key-file") == 0 && i + 1 < argc) {
                keyFile = [NSString stringWithUTF8String:argv[++i]];
            } else if (strcmp(argv[i], "--latency-ms") == 0 && i + 1 < argc) {
                latencyMs = atof(argv[++i]);
            } else if (strcmp(argv[i], "--tcp") == 0 && i + 1 < argc) {
                directMode = NO;
                NSString *hp = [NSString stringWithUTF8String:argv[++i]];
                NSArray *parts = [hp componentsSeparatedByString:@":"];
                if (parts.count == 2) {
                    tcpHost = parts[0];
                    tcpPortR = [parts[1] intValue];
                }
            } else if (strcmp(argv[i], "--no-stereo-split") == 0) {
                stereoSplit = NO;
            } else if (strcmp(argv[i], "--no-eq") == 0) {
                eqEnabled = NO;
            } else if (strcmp(argv[i], "--stream") == 0 && i + 1 < argc) {
                snapStream = [NSString stringWithUTF8String:argv[++i]];
            } else if (strcmp(argv[i], "--snap-left-client") == 0 && i + 1 < argc) {
                snapLeftClient = [NSString stringWithUTF8String:argv[++i]];
            } else if (strcmp(argv[i], "--name") == 0 && i + 1 < argc) {
                serviceName = [NSString stringWithUTF8String:argv[++i]];
            } else if (strcmp(argv[i], "--no-discoverable") == 0) {
                discoverable = NO;
            } else if (strcmp(argv[i], "--sbc-only") == 0) {
                sbcOnly = YES;
            } else if (strcmp(argv[i], "--gaming-match") == 0 && i + 1 < argc) {
                if (!g_extraGamingPatterns) g_extraGamingPatterns = [NSMutableArray array];
                [g_extraGamingPatterns addObject:[NSString stringWithUTF8String:argv[++i]]];
            } else if (strcmp(argv[i], "--web-port") == 0 && i + 1 < argc) {
                webPort = atoi(argv[++i]);
            } else if (strcmp(argv[i], "--web-bind") == 0 && i + 1 < argc) {
                webBind = [NSString stringWithUTF8String:argv[++i]];
            } else if (strcmp(argv[i], "--no-web") == 0) {
                webEnabled = NO;
            } else if (strcmp(argv[i], "--test-sbc") == 0 && i + 1 < argc) {
                testFile = [NSString stringWithUTF8String:argv[++i]];
                testSeid = SEID_SBC;
            } else if (strcmp(argv[i], "--test-latm") == 0 && i + 1 < argc) {
                testFile = [NSString stringWithUTF8String:argv[++i]];
                testSeid = SEID_AAC;
            }
        }

        if (testFile) {
            NSData *raw = [NSData dataWithContentsOfFile:testFile];
            if (!raw || raw.length == 0) { logmsg(@"Test file empty"); return 1; }
            PcmFifoWriter w;
            pcm_writer_init(&w, "/dev/null");
            AudioDecoder dec;
            memset(&dec, 0, sizeof(dec));
            if (decoder_init(&dec, testSeid, eqEnabled ? 1 : 0) != 0) return 1;
            const uint8_t *p = (const uint8_t *)raw.bytes;
            size_t rem = raw.length;
            if (testSeid == SEID_SBC) {
                while (rem > 0) {
                    size_t n = rem < 512 ? rem : 512;
                    uint8_t rtp[13 + 512];
                    memset(rtp, 0, 13);
                    rtp[0] = 0x80; rtp[1] = 0x60; rtp[12] = 0x05;
                    memcpy(rtp + 13, p, n);
                    decoder_feed_rtp(&dec, rtp, 13 + n, &w, NULL, NULL, NULL);
                    p += n; rem -= n;
                }
            } else {
                A2DPSink *testSink = [[A2DPSink alloc] initWithWriter:&w writerL:NULL directOut:NULL snapStream:@"" sbcOnly:NO eqEnabled:eqEnabled];
                testSink.streaming = YES;
                decoder_init(&testSink->_decoder, SEID_AAC, eqEnabled ? 1 : 0);
                NSMutableData *batch = [NSMutableData data];
                uint16_t seq = 1;
                uint32_t ts = 0x006657a8;
                size_t off = 0;
                int inBatch = 0;
                while (off + 3 <= raw.length) {
                    if (p[off] == 0x56 && (p[off + 1] & 0xE0) == 0xE0) {
                        size_t mlen = ((size_t)(p[off + 1] & 0x1F) << 8) | p[off + 2];
                        if (off + 3 + mlen > raw.length) break;
                        uint8_t hdr[12] = {
                            0x80, 0x60,
                            (uint8_t)(seq >> 8), (uint8_t)(seq & 0xFF),
                            (uint8_t)(ts >> 24), (uint8_t)(ts >> 16), (uint8_t)(ts >> 8), (uint8_t)(ts & 0xFF),
                            0x00, 0x00, 0x00, 0x00
                        };
                        [batch appendBytes:hdr length:12];
                        [batch appendBytes:p + off + 3 length:mlen];
                        seq++;
                        ts += 1024;
                        inBatch++;
                        if (inBatch == 4) {
                            [testSink handleMediaStreamBytes:(const uint8_t *)batch.bytes length:batch.length];
                            [batch setLength:0];
                            inBatch = 0;
                        }
                        off += 3 + mlen;
                    } else {
                        off++;
                    }
                }
                if (batch.length > 0) {
                    [testSink handleMediaStreamBytes:(const uint8_t *)batch.bytes length:batch.length];
                }
                logmsg(@"TEST RESULT (COALESCED AAC-LATM): mediaPkts=%llu decoded=%llu frames, %llu bytes PCM",
                       testSink.mediaPktCount, testSink->_decoder.decoded_frames, testSink->_decoder.decoded_bytes);
                uint64_t ok = testSink->_decoder.decoded_frames;
                decoder_close(&dec);
                pcm_writer_shutdown(&w);
                return ok > 0 ? 0 : 1;
            }
            logmsg(@"TEST RESULT (SEID %d): decoded %llu frames, %llu bytes PCM",
                   testSeid, dec.decoded_frames, dec.decoded_bytes);
            decoder_close(&dec);
            pcm_writer_shutdown(&w);
            return dec.decoded_frames > 0 ? 0 : 1;
        }

        logmsg(@"=== macOS Native Bluetooth A2DP Sink v6 (Direct Encrypted Stereo + AVRCP Controls/Now Playing + Live Web UI) ===");
        PcmFifoWriter writerR;
        PcmFifoWriter writerL;
        PcmFifoWriter *writerRPtr = NULL;
        PcmFifoWriter *writerLPtr = NULL;
        DirectStereoOutput directOut;
        DirectStereoOutput *directPtr = NULL;

        if (directMode) {
            if (peerHost.length > 0) {
                logmsg(@"Output Direct Low-Latency Stereo Pair: Right=Local CoreAudio | Left=UDP %@:%d | Target=%.1f ms | Codecs=%s | Mini-EQ=%s",
                       peerHost, peerPort, latencyMs, sbcOnly ? "SBC" : "SBC + AAC-LC", eqEnabled ? "ON" : "OFF");
            } else {
                logmsg(@"Output Direct Low-Latency CoreAudio (Single Mac Stereo) | Target=%.1f ms | Codecs=%s | Mini-EQ=%s",
                       latencyMs, sbcOnly ? "SBC" : "SBC + AAC-LC", eqEnabled ? "ON" : "OFF");
            }
            if (direct_stereo_init(&directOut, peerHost ? [peerHost UTF8String] : NULL, peerPort, latencyMs, stereoSplit ? 1 : 0, keyFile ? [keyFile UTF8String] : NULL) != 0) {
                return 1;
            }
            directPtr = &directOut;
        } else if (fifoPath) {
            logmsg(@"Output FIFO: %@ | Codecs: %s | Mini-EQ: %s",
                   fifoPath, sbcOnly ? "SBC" : "SBC + AAC-LC", eqEnabled ? "ON" : "OFF");
            pcm_writer_init(&writerR, [fifoPath UTF8String]);
            writerRPtr = &writerR;
        } else if (stereoSplit) {
            logmsg(@"Output Snapcast True Stereo: Right=%@:%d (old mini) | Left=%@:%d (new mini) | Codecs: %s | Mini-EQ: %s",
                   tcpHost, tcpPortR, tcpHost, tcpPortL, sbcOnly ? "SBC" : "SBC + AAC-LC", eqEnabled ? "ON" : "OFF");
            pcm_writer_init_tcp(&writerR, [tcpHost UTF8String], tcpPortR);
            pcm_writer_init_tcp(&writerL, [tcpHost UTF8String], tcpPortL);
            writerRPtr = &writerR;
            writerLPtr = &writerL;
        } else {
            logmsg(@"Output Snapcast TCP: %@:%d | Snapcast stream: %@ | Codecs: %s | Mini-EQ: %s",
                   tcpHost, tcpPortR, snapStream, sbcOnly ? "SBC" : "SBC + AAC-LC", eqEnabled ? "ON" : "OFF");
            pcm_writer_init_tcp(&writerR, [tcpHost UTF8String], tcpPortR);
            writerRPtr = &writerR;
        }

        g_sink = [[A2DPSink alloc] initWithWriter:writerRPtr writerL:writerLPtr directOut:directPtr snapStream:snapStream sbcOnly:sbcOnly eqEnabled:eqEnabled];
        g_sink.snapLeftClientId = snapLeftClient;
        g_sink.defaultLatencyMs = latencyMs;

        WebUiServer webUi;
        WebUiServer *webUiPtr = NULL;
        if (webEnabled) {
            if (web_ui_start(&webUi, [webBind UTF8String], webPort,
                             (__bridge void *)g_sink,
                             web_cb_media, web_cb_eq, web_cb_volume, web_cb_latency) == 0) {
                webUiPtr = &webUi;
                g_sink.webUi = webUiPtr;
                pthread_mutex_lock(&webUi.state.mu);
                strncpy(webUi.state.eq_preset, eqEnabled ? "mini" : "flat", sizeof(webUi.state.eq_preset) - 1);
                if (directPtr) {
                    webUi.state.target_ms = directPtr->target_ms;
                    webUi.state.hw_lat_ms = directPtr->localR.hw_latency_frames * 1000.0 / DIRECT_SAMPLE_RATE;
                    webUi.state.buf_target_ms = directPtr->localR.target_buf_frames * 1000.0 / DIRECT_SAMPLE_RATE;
                    webUi.state.has_peer = directPtr->has_peer;
                    if (directPtr->has_peer) {
                        strncpy(webUi.state.peer_desc, directPtr->peer_desc, sizeof(webUi.state.peer_desc) - 1);
                    }
                    webUi.state.encrypted = directPtr->crypto.enabled;
                }
                pthread_mutex_unlock(&webUi.state.mu);
                logmsg(@"Live Web UI running at http://%@:%d", webBind, webPort);
            } else {
                logmsg(@"WARNING: Could not start Web UI on %@:%d (errno=%d)", webBind, webPort, errno);
            }
        }

        // Install CBClassicPeer hook BEFORE initializing IOBluetooth/CBClassicManager
        install_classic_l2cap_hook();

        IOBluetoothUserNotification *aclConnNotif = [IOBluetoothDevice registerForConnectNotifications:g_sink
                                                                                             selector:@selector(onBluetoothDeviceConnected:device:)];
        (void)aclConnNotif;

        IOBluetoothHostController *ctl = [IOBluetoothHostController defaultController];
        if (!ctl) {
            logmsg(@"ERROR: Could not get default Bluetooth host controller");
            if (directPtr) direct_stereo_shutdown(directPtr);
            if (writerRPtr) pcm_writer_shutdown(writerRPtr);
            if (writerLPtr) pcm_writer_shutdown(writerLPtr);
            return 1;
        }
        logmsg(@"Bluetooth controller: \"%@\" address=%@",
               ctl.nameAsString ?: @"?", ctl.addressAsString ?: @"?");

        NSDictionary *sdpDict = @{
            @"0001 - ServiceClassIDList": @[ uuid16(0x110B) ],
            @"0004 - ProtocolDescriptorList": @[
                @[ uuid16(0x0100), sdpUint(2, AVDTP_PSM) ],
                @[ uuid16(0x0019), sdpUint(2, 0x0103) ]
            ],
            @"0005 - BrowseGroupList*": @[ uuid16(0x1002) ],
            @"0009 - BluetoothProfileDescriptorList": @[
                @[ uuid16(0x110D), sdpUint(2, 0x0103) ]
            ],
            @"0100 - ServiceName*": serviceName,
            @"0311 - SupportedFeatures": sdpUint(2, 0x0001)
        };

        // Local patch (smart-connect-mac): retry publishing for up to ~15 s.
        // When spawned by a GUI app or launchd (not an interactive Terminal),
        // the first attempt can race bluetoothd's SDP server readiness and
        // return nil even though the same binary publishes fine seconds later.
        IOBluetoothSDPServiceRecord *rec = nil;
        for (int attempt = 0; attempt < 30 && !rec; attempt++) {
            rec = [IOBluetoothSDPServiceRecord publishedServiceRecordWithDictionary:sdpDict];
            if (!rec) {
                logmsg(@"Publish attempt %d failed, retrying...", attempt + 1);
                if (attempt == 2) {
                    // Local patch (smart-connect-mac): on this Mac, publishing consistently
                    // fails while a classic ACL to the phone is already up (the Smart Connect
                    // BLE/HFP path keeps it connected), and succeeds when the sink starts
                    // before the phone connects. Drop classic connections (not HID) so
                    // bluetoothd releases PSM 0x0019, then keep retrying; the phone reconnects
                    // its media profile to the published sink on its own. Note: isConnected
                    // reflects open profile channels, not the raw ACL, so close every paired
                    // non-HID device unconditionally.
                    for (IOBluetoothDevice *dev in [IOBluetoothDevice pairedDevices]) {
                        if (dev.deviceClassMajor != 5) {
                            logmsg(@"Closing existing ACL to \"%@\" (%@) so PSM 0x0019 can be published",
                                   dev.name ?: @"?", dev.addressString ?: @"?");
                            [dev closeConnection];
                        }
                    }
                    usleep(2000000);
                }
                usleep(500000);
            }
        }
        if (!rec) {
            logmsg(@"ERROR: Failed to publish A2DP Sink SDP record on PSM 0x0019!");
            if (directPtr) direct_stereo_shutdown(directPtr);
            if (writerRPtr) pcm_writer_shutdown(writerRPtr);
            if (writerLPtr) pcm_writer_shutdown(writerLPtr);
            return 2;
        }
        logmsg(@"SUCCESS! Published A2DP Audio Sink (0x110B) SDP record on PSM 0x0019!");

        // Publish AVRCP 1.6 Target (0x110C) SDP record on PSM 0x0017 with Category 2 (0x0002)
        // so iOS enables Absolute Volume sync from the iPhone's hardware volume buttons!
        NSDictionary *avrcpSdpDict = @{
            @"0001 - ServiceClassIDList": @[ uuid16(0x110C) ],
            @"0004 - ProtocolDescriptorList": @[
                @[ uuid16(0x0100), sdpUint(2, AVCTP_PSM) ],
                @[ uuid16(0x0017), sdpUint(2, 0x0104) ]
            ],
            @"0005 - BrowseGroupList*": @[ uuid16(0x1002) ],
            @"0009 - BluetoothProfileDescriptorList": @[
                @[ uuid16(0x110E), sdpUint(2, 0x0106) ]
            ],
            @"0100 - ServiceName*": @"AVRCP Target",
            @"0311 - SupportedFeatures": sdpUint(2, 0x0002) // Category 2: Monitor / Amplifier (Absolute Volume!)
        };
        IOBluetoothSDPServiceRecord *avrcpRec = [IOBluetoothSDPServiceRecord publishedServiceRecordWithDictionary:avrcpSdpDict];
        if (avrcpRec) {
            logmsg(@"SUCCESS! Published AVRCP Target (0x110C, Cat 2 Absolute Volume) SDP record on PSM 0x0017!");
        } else {
            logmsg(@"WARNING: Could not publish AVRCP Target SDP record on PSM 0x0017 (volume sync unavailable)");
        }

        // Publish AVRCP 1.6 Controller (0x110E / 0x110F, Category 1) SDP record on PSM 0x0017
        // so we can send Play/Pause/Next/Prev and read Now Playing metadata from iOS/macOS/Android!
        NSDictionary *avrcpCtrlSdpDict = @{
            @"0001 - ServiceClassIDList": @[ uuid16(0x110E), uuid16(0x110F) ],
            @"0004 - ProtocolDescriptorList": @[
                @[ uuid16(0x0100), sdpUint(2, AVCTP_PSM) ],
                @[ uuid16(0x0017), sdpUint(2, 0x0104) ]
            ],
            @"0005 - BrowseGroupList*": @[ uuid16(0x1002) ],
            @"0009 - BluetoothProfileDescriptorList": @[
                @[ uuid16(0x110E), sdpUint(2, 0x0106) ]
            ],
            @"0100 - ServiceName*": @"AVRCP Controller",
            @"0311 - SupportedFeatures": sdpUint(2, 0x0001) // Category 1: Player / Recorder
        };
        IOBluetoothSDPServiceRecord *avrcpCtrlRec = [IOBluetoothSDPServiceRecord publishedServiceRecordWithDictionary:avrcpCtrlSdpDict];
        if (avrcpCtrlRec) {
            logmsg(@"SUCCESS! Published AVRCP Controller (0x110E/0x110F, Cat 1 Media Controls & Now Playing) SDP record!");
        }

        set_audio_cod(ctl, 3600.0);

        int wasDiscoverable = IOBluetoothPreferenceGetDiscoverableState();
        if (discoverable) {
            IOBluetoothPreferenceSetDiscoverableState(1);
            logmsg(@"Bluetooth discoverable: ON — connect from your phone now!");
        }

        NSTimer *codTimer = [NSTimer scheduledTimerWithTimeInterval:1800.0 repeats:YES block:^(NSTimer *t) {
            (void)t;
            set_audio_cod(ctl, 3600.0);
        }];

        NSTimer *idleTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
            (void)t;
            if (directPtr) {
                direct_audio_check_idle(&directPtr->localR, 15000);
            }
            if (webUiPtr) {
                web_ui_decay_idle(webUiPtr);
            }
        }];

        NSTimer *avrcpPollTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
            (void)t;
            if (g_sink && g_sink.avrcpSock && g_sink.streaming) {
                dispatch_async(g_sink.avdtpQueue, ^{
                    if (!g_sink.peerSupportsAvrcpMedia) return;
                    if (g_sink.avrcpUnansweredPolls >= 3) {
                        g_sink.peerSupportsAvrcpMedia = NO;
                        logmsg(@"AVRCP peer did not respond to PlayStatus; disabling periodic polling");
                        return;
                    }
                    g_sink.avrcpUnansweredPolls++;
                    [g_sink sendAvrcpGetPlayStatus];
                });
            }
        }];

        dispatch_source_t udpPongSrc = nil;
        if (directPtr && directPtr->has_peer && directPtr->udp_fd >= 0) {
            udpPongSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                (uintptr_t)directPtr->udp_fd, 0, g_sink.avdtpQueue);
            dispatch_source_set_event_handler(udpPongSrc, ^{
                direct_stereo_drain_pongs(directPtr, webUiPtr);
            });
            dispatch_resume(udpPongSrc);
            // Send an initial heartbeat immediately on startup
            dispatch_async(g_sink.avdtpQueue, ^{
                direct_stereo_send_ping(directPtr);
            });
        }

        NSTimer *peerPingTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
            (void)t;
            if (directPtr && directPtr->has_peer && g_sink) {
                dispatch_async(g_sink.avdtpQueue, ^{
                    direct_stereo_sync_peer_webui(directPtr, webUiPtr);
                    direct_stereo_send_ping(directPtr);
                });
            }
        }];

        while (!g_stop) {
            @autoreleasepool {
                [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                         beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
            }
        }

        logmsg(@"Shutting down...");
        [codTimer invalidate];
        [idleTimer invalidate];
        [avrcpPollTimer invalidate];
        [peerPingTimer invalidate];
        if (udpPongSrc) dispatch_source_cancel(udpPongSrc);
        if (discoverable) {
            IOBluetoothPreferenceSetDiscoverableState(wasDiscoverable);
        }
        [rec removeServiceRecord];
        if (avrcpRec) [avrcpRec removeServiceRecord];
        if (avrcpCtrlRec) [avrcpCtrlRec removeServiceRecord];
        if (aclConnNotif) [aclConnNotif unregister];
        if (webUiPtr) web_ui_stop(webUiPtr);
        g_sink = nil;
        if (directPtr) direct_stereo_shutdown(directPtr);
        if (writerRPtr) pcm_writer_shutdown(writerRPtr);
        if (writerLPtr) pcm_writer_shutdown(writerLPtr);
        logmsg(@"Clean exit.");
    }
    return 0;
}
