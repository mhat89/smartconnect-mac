// web_ui.h
// Zero-dependency embedded HTTP server + 512-point FFT spectrum/waveform/VU analyzer
// + real-time dark glassmorphic Web UI for mini-speakers (default http://127.0.0.1:8787).

#ifndef WEB_UI_H
#define WEB_UI_H

#include <arpa/inet.h>
#include <errno.h>
#include <math.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define VIZ_FFT_N    512
#define VIZ_BANDS    24
#define VIZ_WAVE_N   128

typedef struct {
    pthread_mutex_t mu;

    // Live audio visualizer state
    float fft_ring[VIZ_FFT_N];
    int   fft_pos;
    float bands[VIZ_BANDS];      // 0..1 normalized log-spaced spectrum bars
    float wave[VIZ_WAVE_N];      // -1..1 oscilloscope snapshot
    float vu_l, vu_r;            // 0..1 smoothed RMS
    float peak_l, peak_r;        // 0..1 peak-hold with decay

    // Stream & sync stats
    int      connected;
    int      streaming;
    char     device_name[128];
    char     codec[24];
    int      in_sample_rate;
    uint64_t decoded_frames;
    uint64_t rtp_packets;
    uint64_t rtp_bytes_window;
    uint64_t rtp_window_ms;
    double   bitrate_kbps;

    double   target_ms;
    double   hw_lat_ms;
    double   buf_fill_ms;
    double   buf_target_ms;
    double   pll_rate;
    uint64_t underruns;
    uint64_t udp_pkts;
    int      has_peer;
    char     peer_desc[96];
    int      encrypted;
    int      peer_online;
    double   peer_rtt_ms;
    double   peer_fill_ms;
    double   peer_hw_lat_ms;
    uint32_t peer_underruns;
    uint32_t peer_drops;

    // AVRCP Now Playing & Playback state
    int      avrcp_connected;
    int      play_status;        // 0=stopped, 1=playing, 2=paused
    uint32_t track_pos_ms;
    uint32_t track_dur_ms;
    uint64_t track_pos_updated_ms;
    char     title[256];
    char     artist[256];
    char     album[256];

    // Live controls state
    int      volume_pct;         // 0..100
    char     eq_preset[24];      // "mini", "flat", "warm", "vocal"
} WebUiState;

typedef void (*WebMediaCmdFn)(void *ctx, const char *cmd);
typedef void (*WebEqPresetFn)(void *ctx, const char *preset);
typedef void (*WebVolumeFn)(void *ctx, int pct);
typedef void (*WebLatencyFn)(void *ctx, double ms);

typedef struct {
    WebUiState    state;
    char          bind_ip[64];
    int           port;
    int           listen_fd;
    int           running;
    pthread_t     thread;
    void         *cb_ctx;
    WebMediaCmdFn on_media_cmd;
    WebEqPresetFn on_eq_preset;
    WebVolumeFn   on_volume;
    WebLatencyFn  on_latency;
} WebUiServer;

static inline uint64_t web_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

// In-place radix-2 Cooley-Tukey FFT (N = 512)
static inline void web_fft_512(float *re, float *im) {
    const int n = VIZ_FFT_N;
    for (int i = 1, j = 0; i < n; i++) {
        int bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            float tr = re[i]; re[i] = re[j]; re[j] = tr;
            float ti = im[i]; im[i] = im[j]; im[j] = ti;
        }
    }
    for (int len = 2; len <= n; len <<= 1) {
        float ang = -2.0f * (float)M_PI / (float)len;
        float wlen_r = cosf(ang), wlen_i = sinf(ang);
        for (int i = 0; i < n; i += len) {
            float wr = 1.0f, wi = 0.0f;
            int half = len >> 1;
            for (int j = 0; j < half; j++) {
                int u = i + j;
                int v = u + half;
                float vr = re[v] * wr - im[v] * wi;
                float vi = re[v] * wi + im[v] * wr;
                re[v] = re[u] - vr;
                im[v] = im[u] - vi;
                re[u] += vr;
                im[u] += vi;
                float nwr = wr * wlen_r - wi * wlen_i;
                wi = wr * wlen_i + wi * wlen_r;
                wr = nwr;
            }
        }
    }
}

// Feed decoded 48 kHz interleaved S16LE stereo PCM into the visualizer
static inline void web_ui_feed_pcm(WebUiServer *srv, const int16_t *lr, int num_samples, double gain) {
    if (!srv || !srv->running || num_samples <= 0) return;

    // Compute L/R RMS and peak (post-gain so VU reflects actual speaker level)
    double sumL = 0.0, sumR = 0.0;
    float pkL = 0.0f, pkR = 0.0f;
    float g = (float)gain;
    for (int i = 0; i < num_samples; i++) {
        float fl = ((float)lr[i * 2]     / 32768.0f) * g;
        float fr = ((float)lr[i * 2 + 1] / 32768.0f) * g;
        sumL += (double)(fl * fl);
        sumR += (double)(fr * fr);
        float al = fabsf(fl), ar = fabsf(fr);
        if (al > pkL) pkL = al;
        if (ar > pkR) pkR = ar;
    }
    float rmsL = (float)sqrt(sumL / (double)num_samples);
    float rmsR = (float)sqrt(sumR / (double)num_samples);

    // Pre-gain mono mix for spectrum + waveform so visuals stay lively even at low volume
    float re[VIZ_FFT_N], im[VIZ_FFT_N];
    float local_wave[VIZ_WAVE_N];
    int step = num_samples / VIZ_WAVE_N;
    if (step < 1) step = 1;
    for (int i = 0; i < VIZ_WAVE_N; i++) {
        int idx = i * step;
        if (idx >= num_samples) idx = num_samples - 1;
        local_wave[i] = 0.5f * ((float)lr[idx * 2] + (float)lr[idx * 2 + 1]) / 32768.0f;
    }

    pthread_mutex_lock(&srv->state.mu);
    WebUiState *st = &srv->state;
    st->vu_l = st->vu_l * 0.65f + rmsL * 0.35f;
    st->vu_r = st->vu_r * 0.65f + rmsR * 0.35f;
    st->peak_l = (pkL > st->peak_l) ? pkL : (st->peak_l * 0.92f);
    st->peak_r = (pkR > st->peak_r) ? pkR : (st->peak_r * 0.92f);
    memcpy(st->wave, local_wave, sizeof(local_wave));

    for (int i = 0; i < num_samples; i++) {
        float m = 0.5f * ((float)lr[i * 2] + (float)lr[i * 2 + 1]) / 32768.0f;
        st->fft_ring[st->fft_pos] = m;
        st->fft_pos = (st->fft_pos + 1) & (VIZ_FFT_N - 1);
    }

    // Copy ring with Hann window for FFT
    int pos = st->fft_pos;
    for (int i = 0; i < VIZ_FFT_N; i++) {
        float w = 0.5f * (1.0f - cosf(2.0f * (float)M_PI * (float)i / (float)(VIZ_FFT_N - 1)));
        re[i] = st->fft_ring[(pos + i) & (VIZ_FFT_N - 1)] * w;
        im[i] = 0.0f;
    }
    pthread_mutex_unlock(&srv->state.mu);

    web_fft_512(re, im);

    // Map 256 FFT bins (93.75 Hz/bin at 48 kHz) into 24 log-spaced perceptual bands (60 Hz .. 16 kHz)
    static const int band_edges[VIZ_BANDS + 1] = {
        1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 19, 24,
        30, 38, 48, 60, 74, 92, 112, 134, 156, 178, 200, 224, 250
    };
    float new_bands[VIZ_BANDS];
    for (int b = 0; b < VIZ_BANDS; b++) {
        int b0 = band_edges[b];
        int b1 = band_edges[b + 1];
        if (b1 <= b0) b1 = b0 + 1;
        float mag_sum = 0.0f;
        for (int k = b0; k < b1 && k < VIZ_FFT_N / 2; k++) {
            float m = sqrtf(re[k] * re[k] + im[k] * im[k]) / (float)(VIZ_FFT_N / 2);
            mag_sum += m;
        }
        float avg = mag_sum / (float)(b1 - b0);
        // Perceptual dB scale: -62 dB -> 0.0, -4 dB -> 1.0 (gentle tilt boost for highs)
        float db = 20.0f * log10f(avg + 1e-6f) + (float)b * 0.45f;
        float norm = (db + 62.0f) / 58.0f;
        if (norm < 0.0f) norm = 0.0f;
        if (norm > 1.0f) norm = 1.0f;
        new_bands[b] = norm;
    }

    pthread_mutex_lock(&srv->state.mu);
    for (int b = 0; b < VIZ_BANDS; b++) {
        float cur = srv->state.bands[b];
        srv->state.bands[b] = (new_bands[b] > cur) ? (cur * 0.35f + new_bands[b] * 0.65f)
                                                   : (cur * 0.78f + new_bands[b] * 0.22f);
    }
    pthread_mutex_unlock(&srv->state.mu);
}

static inline void web_ui_decay_idle(WebUiServer *srv) {
    if (!srv || !srv->running) return;
    pthread_mutex_lock(&srv->state.mu);
    if (!srv->state.streaming) {
        srv->state.vu_l *= 0.75f;
        srv->state.vu_r *= 0.75f;
        srv->state.peak_l *= 0.80f;
        srv->state.peak_r *= 0.80f;
        for (int b = 0; b < VIZ_BANDS; b++) srv->state.bands[b] *= 0.75f;
        for (int i = 0; i < VIZ_WAVE_N; i++) srv->state.wave[i] *= 0.75f;
        srv->state.bitrate_kbps *= 0.5;
    }
    pthread_mutex_unlock(&srv->state.mu);
}

static inline void web_json_escape(const char *src, char *dst, size_t cap) {
    size_t j = 0;
    for (size_t i = 0; src && src[i] && j + 6 < cap; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            dst[j++] = '\\';
            dst[j++] = (char)c;
        } else if (c == '\n') {
            dst[j++] = '\\'; dst[j++] = 'n';
        } else if (c == '\r') {
            dst[j++] = '\\'; dst[j++] = 'r';
        } else if (c == '\t') {
            dst[j++] = '\\'; dst[j++] = 't';
        } else if (c < 0x20) {
            j += (size_t)snprintf(dst + j, cap - j, "\\u%04x", c);
        } else {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
}

static const char *WEB_UI_HTML =
"<!DOCTYPE html><html lang='en'><head><meta charset='utf-8'/>"
"<meta name='viewport' content='width=device-width,initial-scale=1'/>"
"<title>mini-speakers — Live Audio Monitor</title>"
"<style>"
":root{--bg:#090d16;--card:rgba(18,25,40,.82);--border:rgba(148,163,184,.16);"
"--text:#f1f5f9;--muted:#94a3b8;--accent:#38bdf8;--accent2:#a855f7;--green:#34d399;--amber:#fbbf24}"
"*{box-sizing:border-box;margin:0;padding:0}"
"body{font-family:-apple-system,BlinkMacSystemFont,'SF Pro Display',system-ui,sans-serif;"
"background:radial-gradient(ellipse at top,#131e36 0%,var(--bg) 65%);color:var(--text);"
"min-height:100vh;padding:24px;display:flex;justify-content:center}"
".wrap{width:100%;max-width:980px;display:flex;flex-direction:column;gap:16px}"
"header{display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:12px}"
".brand{display:flex;align-items:center;gap:12px}"
".dot{width:11px;height:11px;border-radius:50%;background:#475569;box-shadow:0 0 0 3px rgba(71,85,105,.25);transition:.25s}"
".dot.live{background:var(--green);box-shadow:0 0 12px var(--green)}"
".dot.conn{background:var(--accent);box-shadow:0 0 10px var(--accent)}"
"h1{font-size:20px;font-weight:700;letter-spacing:-.02em}"
".badges{display:flex;gap:8px;flex-wrap:wrap}"
".badge{font-size:12px;font-weight:600;padding:4px 10px;border-radius:999px;background:rgba(30,41,59,.85);border:1px solid var(--border);color:var(--muted)}"
".badge.ok{color:var(--green);border-color:rgba(52,211,153,.35);background:rgba(52,211,153,.09)}"
".badge.hi{color:var(--accent);border-color:rgba(56,189,248,.35);background:rgba(56,189,248,.09)}"
".badge.err{color:#f87171;border-color:rgba(248,113,113,.4);background:rgba(248,113,113,.1)}"
".grid{display:grid;grid-template-columns:1.25fr 1fr;gap:16px}"
"@media(max-width:780px){.grid{grid-template-columns:1fr}}"
".card{background:var(--card);border:1px solid var(--border);border-radius:16px;padding:18px;backdrop-filter:blur(14px)}"
".card h2{font-size:11px;text-transform:uppercase;letter-spacing:.1em;color:var(--muted);margin-bottom:12px;display:flex;justify-content:space-between;align-items:center}"
"canvas{width:100%;display:block;border-radius:10px;background:rgba(6,10,18,.75);border:1px solid rgba(148,163,184,.08)}"
"#spec{height:175px}#wave{height:74px;margin-top:10px}"
".vu-row{display:grid;grid-template-columns:28px 1fr 48px;align-items:center;gap:10px;margin-top:10px;font-size:12px;color:var(--muted);font-variant-numeric:tabular-nums}"
".vu-track{height:10px;border-radius:999px;background:rgba(15,23,42,.95);overflow:hidden;position:relative;border:1px solid rgba(148,163,184,.1)}"
".vu-fill{height:100%;width:0%;border-radius:999px;background:linear-gradient(90deg,#38bdf8 0%,#34d399 65%,#fbbf24 88%,#f87171 100%);transition:width 45ms linear}"
".vu-peak{position:absolute;top:0;bottom:0;width:2px;background:#fff;opacity:.85;left:0%}"
".np-title{font-size:21px;font-weight:700;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-bottom:4px}"
".np-sub{font-size:14px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-bottom:14px}"
".prog-wrap{display:flex;align-items:center;gap:10px;font-size:11px;color:var(--muted);font-variant-numeric:tabular-nums;margin-bottom:16px}"
".prog{flex:1;height:5px;border-radius:999px;background:rgba(148,163,184,.18);overflow:hidden}"
".prog-fill{height:100%;width:0%;background:linear-gradient(90deg,var(--accent),var(--accent2));border-radius:999px;transition:width .25s linear}"
".controls{display:flex;justify-content:center;align-items:center;gap:14px;margin-bottom:18px}"
".btn{cursor:pointer;border:1px solid var(--border);background:rgba(30,41,59,.85);color:var(--text);border-radius:999px;width:44px;height:44px;display:flex;align-items:center;justify-content:center;font-size:17px;transition:.15s}"
".btn:hover{background:rgba(56,189,248,.18);border-color:rgba(56,189,248,.5);transform:translateY(-1px)}"
".btn:active{transform:scale(.95)}"
".btn.play{width:54px;height:54px;font-size:20px;background:linear-gradient(135deg,var(--accent),var(--accent2));border:none;color:#050810;font-weight:700}"
".slider-row{display:flex;align-items:center;gap:10px;margin:8px 0 14px}"
"input[type=range]{flex:1;accent-color:var(--accent);cursor:pointer}"
".pills{display:flex;gap:6px;flex-wrap:wrap;margin-top:6px}"
".pill{cursor:pointer;font-size:12px;font-weight:600;padding:6px 12px;border-radius:999px;border:1px solid var(--border);background:rgba(15,23,42,.7);color:var(--muted);transition:.15s}"
".pill:hover{color:var(--text);border-color:rgba(148,163,184,.4)}"
".pill.active{background:rgba(56,189,248,.18);color:var(--accent);border-color:rgba(56,189,248,.55)}"
".stats{display:grid;grid-template-columns:repeat(4,1fr);gap:10px}"
"@media(max-width:720px){.stats{grid-template-columns:repeat(2,1fr)}}"
".stat{background:rgba(10,15,28,.7);border:1px solid rgba(148,163,184,.1);border-radius:12px;padding:12px}"
".stat .k{font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.06em}"
".stat .v{font-size:17px;font-weight:700;margin-top:4px;font-variant-numeric:tabular-nums}"
".stat .s{font-size:11px;color:var(--muted);margin-top:2px}"
"</style></head><body><div class='wrap'>"
"<header><div class='brand'><div id='dot' class='dot'></div><h1>mini-speakers</h1></div>"
"<div class='badges'>"
"<span id='b-codec' class='badge'>Idle</span>"
"<span id='b-crypto' class='badge'>AES-256</span>"
"<span id='b-peer' class='badge'>Single Mac</span>"
"</div></header>"
"<div class='grid'>"
"<div class='card'><h2><span>Live Audio Spectrum & Waveform</span><span id='rate-lbl'>48 kHz</span></h2>"
"<canvas id='spec' width='560' height='175'></canvas>"
"<canvas id='wave' width='560' height='74'></canvas>"
"<div class='vu-row'><strong>L</strong><div class='vu-track'><div id='vu-l' class='vu-fill'></div><div id='pk-l' class='vu-peak'></div></div><span id='db-l'>-&infin; dB</span></div>"
"<div class='vu-row'><strong>R</strong><div class='vu-track'><div id='vu-r' class='vu-fill'></div><div id='pk-r' class='vu-peak'></div></div><span id='db-r'>-&infin; dB</span></div>"
"</div>"
"<div class='card'><h2><span>Now Playing & Controls</span><span id='avrcp-lbl'>AVRCP Idle</span></h2>"
"<div id='np-title' class='np-title'>Waiting for Bluetooth audio...</div>"
"<div id='np-sub' class='np-sub'>Connect from iPhone, Switch, or Mac</div>"
"<div class='prog-wrap'><span id='t-pos'>0:00</span><div class='prog'><div id='t-fill' class='prog-fill'></div></div><span id='t-dur'>0:00</span></div>"
"<div class='controls'>"
"<button class='btn' title='Previous' onclick=\"cmd('prev')\">&#9198;</button>"
"<button id='btn-play' class='btn play' title='Play / Pause' onclick=\"cmd('toggle')\">&#9654;</button>"
"<button class='btn' title='Next' onclick=\"cmd('next')\">&#9197;</button>"
"</div>"
"<div style='font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.08em'>Volume <span id='vol-lbl' style='color:var(--text);font-weight:700;margin-left:6px'>100%</span></div>"
"<div class='slider-row'><input id='vol' type='range' min='0' max='100' value='100' oninput='setVol(this.value)'/></div>"
"<div style='font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.08em'>Speaker EQ Preset</div>"
"<div class='pills' id='eq-pills'>"
"<button class='pill' data-eq='mini' onclick=\"setEq('mini')\">Mini Boost</button>"
"<button class='pill' data-eq='gaming' onclick=\"setEq('gaming')\">Gaming</button>"
"<button class='pill' data-eq='warm' onclick=\"setEq('warm')\">Warm</button>"
"<button class='pill' data-eq='basscut' onclick=\"setEq('basscut')\">Bass Cut</button>"
"<button class='pill' data-eq='vocal' onclick=\"setEq('vocal')\">Vocal</button>"
"<button class='pill' data-eq='flat' onclick=\"setEq('flat')\">Flat (Off)</button>"
"</div>"
"<div style='font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.08em;margin-top:12px'>Sync Latency Target</div>"
"<div class='pills' id='lat-pills'>"
"<button class='pill' data-lat='25' onclick='setLat(25)'>25 ms Gaming</button>"
"<button class='pill' data-lat='38' onclick='setLat(38)'>38 ms Switch</button>"
"<button class='pill' data-lat='80' onclick='setLat(80)'>80 ms Smooth AAC</button>"
"</div></div></div>"
"<div class='stats'>"
"<div class='stat'><div class='k'>Bitrate / Codec</div><div id='s-br' class='v'>0 kbps</div><div id='s-pkts' class='s'>0 RTP pkts</div></div>"
"<div class='stat'><div class='k'>CoreAudio Buffer</div><div id='s-buf' class='v'>0.0 ms</div><div id='s-hw' class='s'>HW 11.4 ms</div></div>"
"<div class='stat'><div class='k'>PLL Clock Lock</div><div id='s-pll' class='v'>1.00000x</div><div id='s-ur' class='s'>0 underruns</div></div>"
"<div class='stat'><div class='k'>Left UDP Peer</div><div id='s-udp' class='v'>0 pkts</div><div id='s-peer' class='s'>--</div></div>"
"</div></div>"
"<script>"
"const specC=document.getElementById('spec'),specX=specC.getContext('2d');"
"const waveC=document.getElementById('wave'),waveX=waveC.getContext('2d');"
"let volDrag=false;document.getElementById('vol').addEventListener('pointerdown',()=>volDrag=true);"
"window.addEventListener('pointerup',()=>volDrag=false);"
"function fmt(ms){if(!ms||ms<0)return'0:00';const s=Math.floor(ms/1000);return Math.floor(s/60)+':'+String(s%60).padStart(2,'0')}"
"function toDb(v){if(v<1e-4)return'-\\u221e dB';return(20*Math.log10(v)).toFixed(1)+' dB'}"
"function cmd(c){fetch('/api/media/'+c,{method:'POST'})}"
"function setEq(p){fetch('/api/eq?preset='+p,{method:'POST'})}"
"function setVol(v){document.getElementById('vol-lbl').textContent=v+'%';fetch('/api/volume?pct='+v,{method:'POST'})}"
"function setLat(ms){fetch('/api/latency?ms='+ms,{method:'POST'})}"
"function drawSpec(bands){"
"  const w=specC.width,h=specC.height;specX.clearRect(0,0,w,h);"
"  const n=bands.length,gap=6,bw=(w-gap*(n+1))/n;"
"  for(let i=0;i<n;i++){"
"    const val=Math.max(0.02,bands[i]||0),bh=val*(h-22),x=gap+i*(bw+gap),y=h-10-bh;"
"    const g=specX.createLinearGradient(0,h,0,0);"
"    g.addColorStop(0,'#38bdf8');g.addColorStop(0.65,'#818cf8');g.addColorStop(1,'#c084fc');"
"    specX.fillStyle=g;specX.beginPath();specX.roundRect(x,y,bw,bh,4);specX.fill();"
"  }"
"}"
"function drawWave(wave){"
"  const w=waveC.width,h=waveC.height;waveX.clearRect(0,0,w,h);"
"  waveX.strokeStyle='rgba(148,163,184,.16)';waveX.beginPath();waveX.moveTo(0,h/2);waveX.lineTo(w,h/2);waveX.stroke();"
"  waveX.strokeStyle='#38bdf8';waveX.lineWidth=2;waveX.beginPath();"
"  for(let i=0;i<wave.length;i++){"
"    const x=(i/(wave.length-1))*w,y=h/2-(wave[i]||0)*(h*0.44);"
"    if(i===0)waveX.moveTo(x,y);else waveX.lineTo(x,y);"
"  }waveX.stroke();"
"}"
"async function tick(){"
"  try{"
"    const r=await fetch('/api/state');const d=await r.json();"
"    const dot=document.getElementById('dot');"
"    dot.className='dot'+(d.streaming?' live':(d.connected?' conn':''));"
"    const bc=document.getElementById('b-codec');"
"    const dev=d.device_name?(d.device_name+' · '):'';"
"    bc.textContent=d.streaming?(dev+d.codec+' Live'):(d.connected?(dev+'Connected'):'Waiting for BT');"
"    bc.className='badge'+(d.streaming?' ok':(d.connected?' hi':''));"
"    const bcr=document.getElementById('b-crypto');"
"    bcr.textContent=d.encrypted?'AES-256-CTR + HMAC':'UDP Unencrypted';"
"    bcr.className='badge'+(d.encrypted?' ok':'');"
"    const bp=document.getElementById('b-peer');"
"    if(d.has_peer){"
"      if(d.peer_online){bp.textContent='Left Online · '+d.peer_rtt_ms.toFixed(1)+' ms RTT';bp.className='badge ok';}"
"      else{bp.textContent='Left Offline ('+d.peer_desc+')';bp.className='badge err';}"
"    }else{bp.textContent='Single Mac Stereo';bp.className='badge';}"
"    document.getElementById('rate-lbl').textContent=(d.in_rate||48000)+' Hz \\u2192 48 kHz';"
"    document.getElementById('avrcp-lbl').textContent=d.avrcp?'AVRCP Connected':'AVRCP Idle';"
"    document.getElementById('np-title').textContent=d.title||(d.streaming?'Streaming Audio':'Waiting for Bluetooth audio...');"
"    const sub=[d.artist,d.album].filter(Boolean).join(' \\u2014 ');"
"    document.getElementById('np-sub').textContent=sub||(d.connected?'Ready to play':'Connect from iPhone, Switch, or Mac');"
"    document.getElementById('t-pos').textContent=fmt(d.track_pos_ms);"
"    document.getElementById('t-dur').textContent=fmt(d.track_dur_ms);"
"    const pct=d.track_dur_ms>0?Math.min(100,(d.track_pos_ms/d.track_dur_ms)*100):0;"
"    document.getElementById('t-fill').style.width=pct+'%';"
"    document.getElementById('btn-play').innerHTML=(d.play_status===1)?'&#9208;':'&#9654;';"
"    if(!volDrag){document.getElementById('vol').value=d.volume_pct;document.getElementById('vol-lbl').textContent=d.volume_pct+'%';}"
"    document.querySelectorAll('#eq-pills .pill').forEach(el=>el.classList.toggle('active',el.dataset.eq===d.eq_preset));"
"    document.querySelectorAll('#lat-pills .pill').forEach(el=>el.classList.toggle('active',Math.abs(Number(el.dataset.lat)-d.target_ms)<4));"
"    document.getElementById('vu-l').style.width=Math.min(100,d.vu_l*150)+'%';"
"    document.getElementById('vu-r').style.width=Math.min(100,d.vu_r*150)+'%';"
"    document.getElementById('pk-l').style.left=Math.min(99,d.peak_l*100)+'%';"
"    document.getElementById('pk-r').style.left=Math.min(99,d.peak_r*100)+'%';"
"    document.getElementById('db-l').textContent=toDb(d.peak_l);"
"    document.getElementById('db-r').textContent=toDb(d.peak_r);"
"    document.getElementById('s-br').textContent=d.bitrate_kbps.toFixed(0)+' kbps';"
"    document.getElementById('s-pkts').textContent=d.rtp_packets+' RTP pkts ('+d.codec+')';"
"    document.getElementById('s-buf').textContent=d.buf_fill_ms.toFixed(1)+' / '+d.buf_target_ms.toFixed(1)+' ms';"
"    document.getElementById('s-hw').textContent='Target '+d.target_ms.toFixed(0)+' ms (HW '+d.hw_lat_ms.toFixed(1)+' ms)';"
"    document.getElementById('s-pll').textContent=d.pll_rate.toFixed(5)+'x';"
"    document.getElementById('s-ur').textContent=d.underruns+' underruns';"
"    document.getElementById('s-udp').textContent=d.udp_pkts+' pkts';"
"    document.getElementById('s-peer').textContent=d.has_peer?(d.peer_online?(d.peer_desc+' · '+d.peer_underruns+' ur · '+d.peer_drops+' drops'):(d.peer_desc+' (offline)')):'Local only';"
"    drawSpec(d.bands||[]);drawWave(d.wave||[]);"
"  }catch(e){}"
"  setTimeout(tick,45);"
"}tick();"
"</script></body></html>";

static void web_send_response(int cfd, const char *status, const char *ctype, const char *body, size_t len) {
    char hdr[512];
    int hlen = snprintf(hdr, sizeof(hdr),
        "HTTP/1.1 %s\r\n"
        "Content-Type: %s\r\n"
        "Content-Length: %zu\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n",
        status, ctype, len);
    if (hlen > 0) send(cfd, hdr, (size_t)hlen, 0);
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(cfd, body + off, len - off, 0);
        if (n <= 0) break;
        off += (size_t)n;
    }
}

static void web_build_state_json(WebUiServer *srv, char *out, size_t cap) {
    WebUiState snap;
    pthread_mutex_lock(&srv->state.mu);
    snap = srv->state;
    pthread_mutex_unlock(&srv->state.mu);

    // Extrapolate live track position smoothly while playing
    uint32_t live_pos = snap.track_pos_ms;
    if (snap.play_status == 1 && snap.track_pos_updated_ms > 0) {
        uint64_t elapsed = web_now_ms() - snap.track_pos_updated_ms;
        if (elapsed < 30000) live_pos += (uint32_t)elapsed;
        if (snap.track_dur_ms > 0 && live_pos > snap.track_dur_ms) live_pos = snap.track_dur_ms;
    }

    char e_title[520], e_artist[520], e_album[520], e_peer[200], e_codec[64], e_eq[64], e_dev[260];
    web_json_escape(snap.title, e_title, sizeof(e_title));
    web_json_escape(snap.artist, e_artist, sizeof(e_artist));
    web_json_escape(snap.album, e_album, sizeof(e_album));
    web_json_escape(snap.peer_desc, e_peer, sizeof(e_peer));
    web_json_escape(snap.codec, e_codec, sizeof(e_codec));
    web_json_escape(snap.eq_preset, e_eq, sizeof(e_eq));
    web_json_escape(snap.device_name, e_dev, sizeof(e_dev));

    size_t p = (size_t)snprintf(out, cap,
        "{\"connected\":%s,\"streaming\":%s,\"device_name\":\"%s\",\"codec\":\"%s\",\"in_rate\":%d,"
        "\"decoded_frames\":%llu,\"rtp_packets\":%llu,\"bitrate_kbps\":%.1f,"
        "\"target_ms\":%.1f,\"hw_lat_ms\":%.2f,\"buf_fill_ms\":%.2f,\"buf_target_ms\":%.2f,"
        "\"pll_rate\":%.6f,\"underruns\":%llu,\"udp_pkts\":%llu,"
        "\"has_peer\":%s,\"peer_desc\":\"%s\",\"encrypted\":%s,"
        "\"peer_online\":%s,\"peer_rtt_ms\":%.2f,\"peer_fill_ms\":%.1f,\"peer_hw_lat_ms\":%.1f,"
        "\"peer_underruns\":%u,\"peer_drops\":%u,"
        "\"avrcp\":%s,\"play_status\":%d,\"track_pos_ms\":%u,\"track_dur_ms\":%u,"
        "\"title\":\"%s\",\"artist\":\"%s\",\"album\":\"%s\","
        "\"volume_pct\":%d,\"eq_preset\":\"%s\","
        "\"vu_l\":%.4f,\"vu_r\":%.4f,\"peak_l\":%.4f,\"peak_r\":%.4f,\"bands\":[",
        snap.connected ? "true" : "false",
        snap.streaming ? "true" : "false",
        e_dev, e_codec, snap.in_sample_rate,
        snap.decoded_frames, snap.rtp_packets, snap.bitrate_kbps,
        snap.target_ms, snap.hw_lat_ms, snap.buf_fill_ms, snap.buf_target_ms,
        snap.pll_rate, snap.underruns, snap.udp_pkts,
        snap.has_peer ? "true" : "false", e_peer,
        snap.encrypted ? "true" : "false",
        snap.peer_online ? "true" : "false",
        snap.peer_rtt_ms, snap.peer_fill_ms, snap.peer_hw_lat_ms,
        snap.peer_underruns, snap.peer_drops,
        snap.avrcp_connected ? "true" : "false",
        snap.play_status, live_pos, snap.track_dur_ms,
        e_title, e_artist, e_album,
        snap.volume_pct, e_eq,
        snap.vu_l, snap.vu_r, snap.peak_l, snap.peak_r);

    for (int i = 0; i < VIZ_BANDS && p + 16 < cap; i++) {
        p += (size_t)snprintf(out + p, cap - p, "%s%.3f", i ? "," : "", snap.bands[i]);
    }
    if (p + 16 < cap) p += (size_t)snprintf(out + p, cap - p, "],\"wave\":[");
    for (int i = 0; i < VIZ_WAVE_N && p + 16 < cap; i++) {
        p += (size_t)snprintf(out + p, cap - p, "%s%.3f", i ? "," : "", snap.wave[i]);
    }
    if (p + 4 < cap) p += (size_t)snprintf(out + p, cap - p, "]}");
}

static void *web_ui_thread_main(void *arg) {
    WebUiServer *srv = (WebUiServer *)arg;
    char req[2048];
    char json[8192];

    while (srv->running) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(srv->listen_fd, &rfds);
        struct timeval tv = { 0, 200000 };
        int sr = select(srv->listen_fd + 1, &rfds, NULL, NULL, &tv);
        if (sr <= 0) continue;

        struct sockaddr_in cli;
        socklen_t clen = sizeof(cli);
        int cfd = accept(srv->listen_fd, (struct sockaddr *)&cli, &clen);
        if (cfd < 0) continue;

        struct timeval rtv = { 1, 0 };
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rtv, sizeof(rtv));
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &rtv, sizeof(rtv));

        ssize_t n = recv(cfd, req, sizeof(req) - 1, 0);
        if (n > 0) {
            req[n] = '\0';
            char method[16] = {0}, path[256] = {0};
            if (sscanf(req, "%15s %255s", method, path) == 2) {
                if (strcmp(method, "GET") == 0 && (strcmp(path, "/") == 0 || strcmp(path, "/index.html") == 0)) {
                    web_send_response(cfd, "200 OK", "text/html; charset=utf-8", WEB_UI_HTML, strlen(WEB_UI_HTML));
                } else if (strcmp(method, "GET") == 0 && strcmp(path, "/api/state") == 0) {
                    web_build_state_json(srv, json, sizeof(json));
                    web_send_response(cfd, "200 OK", "application/json", json, strlen(json));
                } else if (strcmp(method, "POST") == 0 && strncmp(path, "/api/media/", 11) == 0) {
                    const char *cmd = path + 11;
                    if (srv->on_media_cmd) srv->on_media_cmd(srv->cb_ctx, cmd);
                    const char *ok = "{\"ok\":true}";
                    web_send_response(cfd, "200 OK", "application/json", ok, strlen(ok));
                } else if (strcmp(method, "POST") == 0 && strncmp(path, "/api/eq?preset=", 15) == 0) {
                    if (srv->on_eq_preset) srv->on_eq_preset(srv->cb_ctx, path + 15);
                    const char *ok = "{\"ok\":true}";
                    web_send_response(cfd, "200 OK", "application/json", ok, strlen(ok));
                } else if (strcmp(method, "POST") == 0 && strncmp(path, "/api/volume?pct=", 16) == 0) {
                    int pct = atoi(path + 16);
                    if (srv->on_volume) srv->on_volume(srv->cb_ctx, pct);
                    const char *ok = "{\"ok\":true}";
                    web_send_response(cfd, "200 OK", "application/json", ok, strlen(ok));
                } else if (strcmp(method, "POST") == 0 && strncmp(path, "/api/latency?ms=", 16) == 0) {
                    double ms = atof(path + 16);
                    if (srv->on_latency) srv->on_latency(srv->cb_ctx, ms);
                    const char *ok = "{\"ok\":true}";
                    web_send_response(cfd, "200 OK", "application/json", ok, strlen(ok));
                } else {
                    const char *nf = "{\"error\":\"not found\"}";
                    web_send_response(cfd, "404 Not Found", "application/json", nf, strlen(nf));
                }
            }
        }
        close(cfd);
    }
    return NULL;
}

static inline int web_ui_start(WebUiServer *srv, const char *bind_ip, int port,
                               void *cb_ctx, WebMediaCmdFn on_media, WebEqPresetFn on_eq,
                               WebVolumeFn on_vol, WebLatencyFn on_lat) {
    memset(srv, 0, sizeof(*srv));
    pthread_mutex_init(&srv->state.mu, NULL);
    strncpy(srv->state.codec, "Idle", sizeof(srv->state.codec) - 1);
    strncpy(srv->state.eq_preset, "mini", sizeof(srv->state.eq_preset) - 1);
    srv->state.volume_pct = 100;
    srv->state.pll_rate = 1.0;
    srv->listen_fd = -1;
    strncpy(srv->bind_ip, (bind_ip && bind_ip[0]) ? bind_ip : "127.0.0.1", sizeof(srv->bind_ip) - 1);
    srv->port = port;
    srv->cb_ctx = cb_ctx;
    srv->on_media_cmd = on_media;
    srv->on_eq_preset = on_eq;
    srv->on_volume = on_vol;
    srv->on_latency = on_lat;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, srv->bind_ip, &addr.sin_addr) != 1) {
        close(fd);
        return -2;
    }
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -3;
    }
    if (listen(fd, 16) != 0) {
        close(fd);
        return -4;
    }
    srv->listen_fd = fd;
    srv->running = 1;
    pthread_create(&srv->thread, NULL, web_ui_thread_main, srv);
    return 0;
}

static inline void web_ui_stop(WebUiServer *srv) {
    if (!srv) return;
    if (srv->running) {
        srv->running = 0;
        pthread_join(srv->thread, NULL);
    }
    if (srv->listen_fd >= 0) {
        close(srv->listen_fd);
        srv->listen_fd = -1;
    }
    pthread_mutex_destroy(&srv->state.mu);
}

#endif // WEB_UI_H
