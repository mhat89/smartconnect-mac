//! smartconnect-display: this Mac's screen on the phone (Smart Connect service 202,
//! "R4SS" — the Windows companion's Display and Control / 2nd-display feature).
//!
//! The phone is the WebRTC offerer (receive-only audio+video plus the
//! `touchDataChannel`); we answer and send H.264 of the Mac screen it captures
//! (AVFoundation via GStreamer `avfvideosrc`). Signalling rides the daemon control
//! socket (`watch` service 202 in, `send` per frame out), like the other helpers.
//! Protocol: `docs/protocol/phone-as-display.md` (OBSERVED there).
//!
//! Modes: `--mode mirror` captures a physical display (default: the main one,
//! `--display-index 0`); `--mode extend` creates a `CGVirtualDisplay`
//! (`virtual_display.rs`) at the phone panel size so macOS extends the desktop
//! onto this session like an HDMI dummy plug (falling back to a second physical
//! display, then the main one). Touch packets from the phone are
//! translated and injected into this Mac as synthetic events (CGEvent; needs
//! Accessibility permission for the app). Extend streams at the phone panel's
//! landscape size (stretched to fill, no letterbox bars) and follows resolution
//! picks (`cmd 70`) / landscape rotation by resizing in place; portrait rotation
//! and audio are not followed.
//!
//! Single instance via the lock file in the runtime dir (same convention as the
//! webcam helper). Started by the daemon (phone `cmd 50`, or the app's Display
//! button via the `display_start` control command) or by hand; SIGTERM/Ctrl-C
//! sends `cmd 26` (stop) and exits.

use std::fs::OpenOptions;
use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail};
use clap::Parser;
use gst::prelude::*;
use serde_json::{Value, json};
use smartconnect_files::platform;

mod input;
mod virtual_display;
use input::InputState;
use virtual_display::VirtualDisplay;

const SERVICE_DISPLAY: i64 = 202;
const CMD_START: i64 = 0;
const CMD_ANSWER: i64 = 1;
const CMD_CANDIDATE: i64 = 2;
const CMD_OFFER: i64 = 5;
const CMD_ORIENTATION: i64 = 7;
const CMD_ICE_FAILURE: i64 = 12;
const CMD_ERROR: i64 = 13;
const CMD_RECONNECT: i64 = 16;
const CMD_STOP: i64 = 26;
const CMD_AUDIO: i64 = 27;
const CMD_AUDIO_TOGGLED: i64 = 54;
const CMD_OSK: i64 = 62;
const CMD_PHONE_STOPPED: i64 = 52;
const CMD_UNAVAILABLE: i64 = 66;
const CMD_DECLINED: i64 = 68;
const CMD_RESOLUTION_PICK: i64 = 70;
const CMD_RECHECK: i64 = 72;
const PC_SS_VERSION: &str = "pc_ss_ver_2Dot5";

static STOPPED: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_: libc::c_int) {
    STOPPED.store(true, Ordering::SeqCst);
}

/// How long after ICE connects/disconnects we tolerate a bad state before giving up.
const ICE_BAD_LIMIT: Duration = Duration::from_secs(10);

#[derive(Parser, Debug)]
#[command(name = "smartconnect-display", version, about = "Show this Mac's screen on the phone as a second display (Smart Connect svc 202)")]
struct Cli {
    /// mirror = capture a physical display; extend = capture the second display
    #[arg(long, default_value = "mirror")]
    mode: String,
    /// Which capture screen to use: 0 = main display, 1 = second display (extend).
    #[arg(long, default_value_t = 0)]
    display_index: u32,
    /// Stream width cap (the phone's requested size is honoured up to this).
    #[arg(long, default_value_t = 1920)]
    max_width: u32,
    /// Stream height cap.
    #[arg(long, default_value_t = 1080)]
    max_height: u32,
    /// Enable debug logging
    #[arg(long, global = true)]
    debug: bool,
}

// ---------------------------------------------------------------------------------------------
// Control-socket signalling (watch service 202 in, one fresh connection per send out)

struct Signalling {
    socket: PathBuf,
}

impl Signalling {
    fn connect_watch(&self) -> Result<(BufReader<UnixStream>, mpsc::Sender<Value>)> {
        let stream = UnixStream::connect(&self.socket)
            .with_context(|| format!("connecting to the daemon at {}", self.socket.display()))?;
        let mut reader = BufReader::new(stream);
        // The watch subscription streams phone frames on this connection. The
        // daemon's watch handler never reads further commands from it, so sends
        // must NOT use this connection (that is how cmd 26 worked but cmd 0 was
        // silently dropped): `send` below opens a fresh one-shot connection per
        // frame instead. The returned channel is kept only for call-site shape.
        reader.get_mut().write_all(b"{\"cmd\":\"watch\",\"services\":[202]}\n")?;
        let (tx, _rx) = mpsc::channel::<Value>();
        Ok((reader, tx))
    }

    fn send(&self, _tx: &mpsc::Sender<Value>, frame: Value) {
        send_frame_fresh(self, frame);
    }
}

/// One parsed phone frame: command id plus its inner `data` payload (object form;
/// a bare JSON string payload, e.g. "iceFailure", becomes a String value).
struct PhoneFrame {
    cmd: i64,
    inner: Value,
    session_id: i64,
}

fn parse_frame(line: &str) -> Option<PhoneFrame> {
    let v: Value = serde_json::from_str(line).ok()?;
    if v.get("service").and_then(Value::as_i64) != Some(SERVICE_DISPLAY) {
        return None;
    }
    let data = v.get("data")?;
    let cmd = data.get("cmd").and_then(Value::as_i64)?;
    let inner = match data.get("data") {
        Some(Value::String(s)) => serde_json::from_str(s).unwrap_or_else(|_| Value::String(s.clone())),
        Some(other) => other.clone(),
        None => Value::Null,
    };
    let session_id = data.get("sessionId").and_then(Value::as_i64).unwrap_or(0);
    Some(PhoneFrame { cmd, inner, session_id })
}

fn frame(cmd: i64, inner: Value, session_id: i64) -> Value {
    json!({ "ver": "1", "cmd": cmd, "data": inner, "sessionId": session_id })
}

// ---------------------------------------------------------------------------------------------
// Single-instance lock (pid file in the runtime dir, flock-held like the webcam's)

struct LockFile {
    // Held open for the process lifetime: the flock on it is the single-instance lock.
    _file: std::fs::File,
    path: PathBuf,
}

impl LockFile {
    fn acquire() -> Result<Self> {
        let path = platform::runtime_dir().join("smartconnect-display.lock");
        if let Ok(f) = OpenOptions::new().read(true).open(&path) {
            // Held by a live holder? Try a shared flock: it fails while the owner holds LOCK_EX.
            let free = unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) } == 0;
            if !free {
                bail!("another smartconnect-display is already running ({})", path.display());
            }
            // Stale file: take it over below.
            drop(f);
        }
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&path)
            .with_context(|| format!("opening the display lock {}", path.display()))?;
        // SAFETY: flock on an fd we own.
        let locked = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0;
        if !locked {
            bail!("another smartconnect-display is already running ({})", path.display());
        }
        let _ = writeln!(file, "{}", std::process::id());
        let _ = file.flush();
        Ok(Self { _file: file, path })
    }
}

impl Drop for LockFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

// ---------------------------------------------------------------------------------------------
// One display session: pipeline + webrtcbin, phone packets counted (injection later)

#[derive(Default)]
struct IceState {
    answered: bool,
    pending_local: Vec<(u32, String)>,
    ice_bad_since: Option<Instant>,
}

/// The offer's best H.264 payload type: constrained-baseline (profile-level-id
/// 42e0xx/42c0xx) with packetization-mode=1 preferred, then any packetized
/// H.264, then any H.264. Returns (payload type, profile-level-id).
fn pick_h264(sdp: &str) -> Option<(u32, String)> {
    let mut cands: Vec<(u32, String, bool)> = Vec::new();
    for l in sdp.lines() {
        if let Some(r) = l.strip_prefix("a=rtpmap:")
            && r.contains(" H264/90000")
            && let Some(pt) = r.split(' ').next().and_then(|p| p.parse().ok())
        {
            cands.push((pt, String::new(), false));
        }
    }
    for l in sdp.lines() {
        if let Some(r) = l.strip_prefix("a=fmtp:") {
            let (pt, params) = r.split_once(' ').unwrap_or((r, ""));
            if let Some(c) = cands.iter_mut().find(|c| c.0.to_string() == pt) {
                c.2 = params.contains("packetization-mode=1");
                c.1 = params
                    .split(';')
                    .find_map(|p| p.trim().strip_prefix("profile-level-id="))
                    .unwrap_or("")
                    .to_owned();
            }
        }
    }
    let cb = |c: &&(u32, String, bool)| c.2 && (c.1.starts_with("42e0") || c.1.starts_with("42c0"));
    cands
        .iter()
        .find(cb)
        .or_else(|| cands.iter().find(|c| c.2))
        .or_else(|| cands.first())
        .map(|c| (c.0, c.1.clone()))
}

/// Keeps only payload type `keep` in the video section (the phone offers
/// VP8/VP9/H265/AV1 + RTX too) and drops the video-orientation extmap.
fn video_only_pt(sdp: &str, keep: u32) -> String {
    let keep_s = keep.to_string();
    let pt_of = |l: &str| -> Option<String> {
        ["a=rtpmap:", "a=fmtp:", "a=rtcp-fb:"]
            .iter()
            .find_map(|p| l.strip_prefix(p))
            .and_then(|r| r.split(' ').next())
            .map(str::to_owned)
    };
    let mut out = Vec::new();
    let mut in_video = false;
    for l in sdp.split("\r\n").flat_map(|l| l.split('\n')) {
        if l.starts_with("m=") {
            in_video = l.starts_with("m=video");
            if in_video {
                let parts: Vec<&str> = l.split(' ').collect();
                if parts.len() >= 3 {
                    out.push(format!("{} {}", parts[..3].join(" "), keep_s));
                    continue;
                }
            }
        } else if in_video {
            if l.starts_with("a=extmap:") && l.contains("video-orientation") {
                continue;
            }
            if pt_of(l).is_some_and(|pt| pt != keep_s) {
                continue;
            }
        }
        out.push(l.to_owned());
    }
    out.join("\r\n")
}

struct Session {
    pipeline: gst::Pipeline,
    webrtc: gst::Element,
    session_id: i64,
    st: Mutex<IceState>,
    input: Arc<Mutex<InputState>>,
    /// The raw-video capsfilter before the encoder; resizing rewrites its caps
    /// (the phone refits its view to the new frame size without renegotiation).
    size_filter: gst::Element,
    fps: u32,
}

/// Feeds every SCTP message that webrtcbin's `sctpdec` receives (one src pad
/// per stream) to the input handler, skipping the DCEP DATA_CHANNEL_OPEN.
fn tap_sctp(webrtc: &gst::Element, input: Arc<Mutex<InputState>>, tapped: Arc<AtomicBool>) {
    let Some(bin) = webrtc.downcast_ref::<gst::Bin>() else { return };
    bin.connect_element_added(move |_, el| {
        if el.factory().is_none_or(|f| f.name() != "sctpdec") {
            return;
        }
        let input = input.clone();
        let tapped = tapped.clone();
        el.connect_pad_added(move |_, pad| {
            if pad.direction() != gst::PadDirection::Src {
                return;
            }
            tapped.store(true, Ordering::SeqCst);
            let input = input.clone();
            pad.add_probe(gst::PadProbeType::BUFFER, move |_, info| {
                if let Some(map) = info.buffer().and_then(|b| b.map_readable().ok()) {
                    let b = map.as_slice();
                    let dcep_open = b.first() == Some(&3) && b.windows(16).any(|w| w == b"touchDataChannel");
                    if !dcep_open {
                        input.lock().unwrap().handle(b);
                    }
                }
                gst::PadProbeReturn::Ok
            });
        });
    });
}

impl Session {
    fn build(
        sig: &Signalling,
        _tx: &mpsc::Sender<Value>,
        mode: &str,
        display_index: u32,
        width: u32,
        height: u32,
        fps: u32,
        session_id: i64,
        offer_sdp: &str,
    ) -> Result<Arc<Self>> {
        let (pt, plid) = pick_h264(offer_sdp).context("the phone's offer has no H.264")?;
        let profile = if plid.starts_with("42") { "constrained-baseline" } else { "main" };
        println!("display: sending H.264 pt {pt} (profile-level-id {plid:?}) {profile}");
        let width = width & !1;
        let height = height & !1;
        let pipeline = gst::Pipeline::with_name("smartconnect-display");
        let src = gst::ElementFactory::make("avfvideosrc").build()?;
        // Screen capture is a mode of avfvideosrc, not a monitor device:
        // capture-screen=true with device-index selecting the
        // 0th/1st display (a DeviceMonitor search for "Capture screen N"
        // finds nothing here).
        src.set_property("capture-screen", true);
        src.set_property("capture-screen-cursor", true);
        src.set_property("device-index", display_index as i32);
        let conv = gst::ElementFactory::make("videoconvert").build()?;
        let scale = gst::ElementFactory::make("videoscale").build()?;
        // Mirror keeps the captured aspect (borders when it differs). Extend
        // streams at the phone panel's own aspect and stretches to fill it:
        // padding there is what produced the big black bars on the phone.
        scale.set_property("add-borders", mode != "extend");
        let rate = gst::ElementFactory::make("videorate").build()?;
        let caps = gst::Caps::builder("video/x-raw")
            .field("format", "I420")
            .field("width", width as i32)
            .field("height", height as i32)
            .field("framerate", gst::Fraction::new(fps as i32, 1))
            .build();
        let capsfilter = gst::ElementFactory::make("capsfilter").build()?;
        capsfilter.set_property("caps", caps);
        let enc = gst::ElementFactory::make("x264enc").build()?;
        // tune/speed-preset are enums: set_property with a &str panics in the
        // bindings, so go through the string parser.
        enc.set_property_from_str("tune", "zerolatency");
        enc.set_property_from_str("speed-preset", "veryfast");
        enc.set_property("key-int-max", 30u32);
        enc.set_property("bitrate", 4000u32);
        let profilefilter = gst::ElementFactory::make("capsfilter").build()?;
        profilefilter.set_property(
            "caps",
            gst::Caps::builder("video/x-h264").field("profile", profile).build(),
        );
        let parse = gst::ElementFactory::make("h264parse").build()?;
        parse.set_property_from_str("config-interval", "-1");
        // webrtcbin wants RTP, not elementary H.264: rtph264pay with the exact
        // payload type from the phone's offer (pitfall 3 in the protocol doc).
        let pay = gst::ElementFactory::make("rtph264pay").build()?;
        pay.set_property("pt", pt);
        pay.set_property_from_str("config-interval", "-1");
        pay.set_property_from_str("aggregate-mode", "zero-latency");
        let rtpcaps = gst::Caps::builder("application/x-rtp")
            .field("media", "video")
            .field("encoding-name", "H264")
            .field("clock-rate", 90000i32)
            .field("payload", pt as i32)
            .build();
        let rtpcapsfilter = gst::ElementFactory::make("capsfilter").build()?;
        rtpcapsfilter.set_property("caps", rtpcaps.clone());
        let webrtc = gst::ElementFactory::make("webrtcbin").property_from_str("bundle-policy", "max-bundle").build()?;
        for e in [&src, &conv, &scale, &rate, &capsfilter, &enc, &profilefilter, &parse, &pay, &rtpcapsfilter, &webrtc] {
            pipeline.add(e)?;
        }
        src.link(&conv)?;
        conv.link(&scale)?;
        scale.link(&rate)?;
        rate.link(&capsfilter)?;
        capsfilter.link(&enc)?;
        enc.link(&profilefilter)?;
        profilefilter.link(&parse)?;
        parse.link(&pay)?;
        pay.link(&rtpcapsfilter)?;
        // Request the send pad WITH RTP caps and pin its transceiver to
        // sendonly with those codec preferences: a bare pad can race the
        // offer and get answered `a=inactive` (phone-as-display.md pitfall 1).
        // No explicit pad name: "sink_0" binds the transceiver to m-line 0,
        // which is the phone's audio section ("locked to video, but SDP has
        // audio media"). Let webrtcbin name it.
        let sinkpad = match webrtc.pad_template("sink_%u") {
            Some(tmpl) => webrtc
                .request_pad(&tmpl, None, Some(&rtpcaps))
                .context("webrtcbin refused a sink pad with H.264 RTP caps")?,
            None => webrtc.request_pad_simple("sink_0").context("webrtcbin has no sink_0 pad")?,
        };
        println!("display: webrtcbin send pad {:?}", sinkpad.name());
        {
            let trans = sinkpad.property::<gst_webrtc::WebRTCRTPTransceiver>("transceiver");
            trans.set_property("direction", gst_webrtc::WebRTCRTPTransceiverDirection::Sendonly);
            trans.set_property("codec-preferences", rtpcaps);
        }
        rtpcapsfilter.static_pad("src").context("rtpcapsfilter has no src pad")?.link(&sinkpad)?;

        let input = Arc::new(Mutex::new(InputState::new(display_index)));
        {
            let t = input.lock().unwrap().target();
            println!(
                "display: phone input -> injecting into display rect ({:.0},{:.0} {:.0}x{:.0}); Accessibility trusted={}",
                t.x, t.y, t.w, t.h,
                input::trusted()
            );
        }
        let session = Arc::new(Session {
            pipeline: pipeline.clone(),
            webrtc: webrtc.clone(),
            session_id,
            st: Mutex::new(IceState::default()),
            input,
            size_filter: capsfilter.clone(),
            fps,
        });

        // ICE candidates trickle out once the answer is sent; before that, queue them.
        {
            let me = Arc::downgrade(&session);
            let sig = Signalling { socket: sig.socket.clone() };
            webrtc.connect("on-ice-candidate", false, move |args| {
                let (mline, cand) = (args[1].get::<u32>().ok()?, args[2].get::<String>().ok()?);
                if !cand.contains(" typ host") {
                    return None; // LAN direct only; relay/srflx candidates just add timeouts
                }
                let Some(me) = me.upgrade() else { return None };
                me.queue_or_send_candidate(&sig, mline, &cand);
                None
            });
        }
        // Phone input: the packets arrive as data-channel STRING messages, which
        // webrtcbin truncates at the first NUL (a touch packet starts with a zero
        // u32, so the application would see empty strings). Tap the raw SCTP
        // payloads off sctpdec's source pads instead; the data-channel callback
        // below is only a fallback for when no tap pad was seen.
        let tapped = Arc::new(AtomicBool::new(false));
        tap_sctp(&webrtc, session.input.clone(), tapped.clone());
        {
            let me = Arc::downgrade(&session);
            let tapped = tapped.clone();
            webrtc.connect("on-data-channel", false, move |args| {
                let Some(me) = me.upgrade() else { return None };
                let Ok(dc) = args[1].get::<gst_webrtc::WebRTCDataChannel>() else { return None };
                let input = me.input.clone();
                let dc_tapped = tapped.clone();
                dc.connect_on_message_data(move |_, data| {
                    if dc_tapped.load(Ordering::SeqCst) {
                        return;
                    }
                    if let Some(bytes) = data {
                        let b: Vec<u8> = bytes.iter().copied().collect();
                        input.lock().unwrap().handle(&b);
                    }
                });
                println!(
                    "phone data channel open (touch input injected into this Mac; raw SCTP tap: {})",
                    tapped.load(Ordering::SeqCst)
                );
                None
            });
        }
        webrtc.connect_notify(Some("ice-connection-state"), {
            let me = Arc::downgrade(&session);
            move |wb, _| {
                use gst_webrtc::WebRTCICEConnectionState as S;
                let state: S = wb.property("ice-connection-state");
                if let Some(me) = me.upgrade() {
                    let bad = matches!(state, S::Failed | S::Disconnected | S::Closed);
                    let mut st = me.st.lock().unwrap();
                    st.ice_bad_since = if bad { st.ice_bad_since.or_else(|| Some(Instant::now())) } else { None };
                }
            }
        });
        let _ = mode;
        // READY (not PLAYING) before the offer is applied: in NULL webrtcbin
        // rejects set-remote-description as "closed", and in PLAYING the
        // encoder caps could race the offer (pitfall 1). The caller sets
        // PLAYING only after the answer is out.
        session.pipeline.set_state(gst::State::Ready)?;
        Ok(session)
    }

    fn queue_or_send_candidate(&self, sig: &Signalling, mline: u32, cand: &str) {
        // Until the answer is out the phone ignores candidates; queue them like
        // the webcam answerer does, then flush on answer().
        if !self.st.lock().unwrap().answered {
            self.st.lock().unwrap().pending_local.push((mline, cand.to_owned()));
            return;
        }
        self.send_candidate_now(sig, mline, cand);
    }

    fn send_candidate_now(&self, sig: &Signalling, mline: u32, cand: &str) {
        let nested = json!({ "id": mline.to_string(), "label": mline, "candidate": cand }).to_string();
        send_frame_fresh(sig, frame(CMD_CANDIDATE, json!({ "candidate": nested, "messageType": "candidate" }), self.session_id));
    }

    fn answer(&self, sig: &Signalling, offer_sdp: &str) -> Result<()> {
        // Trim the offer to the single H.264 payload type we send (pitfall 3).
        let (pt, _) = pick_h264(offer_sdp).context("the phone's offer has no H.264")?;
        let trimmed = video_only_pt(offer_sdp, pt);
        let sdp = gst_sdp::SDPMessage::parse_buffer(trimmed.as_bytes()).map_err(|_| anyhow!("bad offer SDP"))?;
        let offer = gst_webrtc::WebRTCSessionDescription::new(gst_webrtc::WebRTCSDPType::Offer, sdp);
        let p = gst::Promise::new();
        self.webrtc.emit_by_name::<()>("set-remote-description", &[&offer, &p]);
        let remote_result = p.wait();
        if let Some(rep) = p.get_reply()
            && let Ok(ev) = rep.value("error")
            && let Ok(err) = ev.get::<gst::glib::Error>()
        {
            eprintln!("display: set-remote-description {remote_result:?} failed: {}", err.message());
        }
        let p = gst::Promise::new();
        self.webrtc.emit_by_name::<()>("create-answer", &[&None::<gst::Structure>, &p]);
        let create_result = p.wait();
        let reply = p.get_reply().context("webrtcbin gave no answer")?;
        let answer = match reply.value("answer") {
            Ok(v) => v.get::<gst_webrtc::WebRTCSessionDescription>()?,
            Err(e) => {
                let msg = reply
                    .value("error")
                    .ok()
                    .and_then(|v| v.get::<gst::glib::Error>().ok())
                    .map(|err| err.message().to_string())
                    .unwrap_or_default();
                bail!("create-answer {create_result:?} failed ({e}): {msg}");
            }
        };
        self.webrtc.emit_by_name::<()>("set-local-description", &[&answer, &None::<gst::Promise>]);
        let text = answer.sdp().as_text()?;
        if !text.contains("H264") {
            bail!("the answer has no H.264 (did the phone offer it?)");
        }
        // The phone expects `answer` to be a JSON string holding {type,sdp}
        // (docs/protocol/phone-as-display.md), not the raw SDP.
        let nested = json!({ "type": "answer", "sdp": text }).to_string();
        send_frame_fresh(sig, frame(CMD_ANSWER, json!({ "answer": nested, "messageType": "answer" }), self.session_id));
        println!("answer sent ({} bytes SDP)", text.len());
        let pending = {
            let mut st = self.st.lock().unwrap();
            st.answered = true;
            std::mem::take(&mut st.pending_local)
        };
        for (mline, cand) in pending {
            self.send_candidate_now(sig, mline, &cand);
        }
        Ok(())
    }

    fn add_remote_candidate(&self, label: u32, candidate: &str) {
        self.webrtc.emit_by_name::<()>("add-ice-candidate", &[&label, &candidate]);
    }

    /// Resize the encoded stream in place (phone `cmd 70` pick, or back to the
    /// panel-native size on landscape rotation in extend mode).
    fn resize(&self, width: u32, height: u32) {
        let (width, height) = (width & !1, height & !1);
        if width < 16 || height < 16 {
            return;
        }
        let caps = gst::Caps::builder("video/x-raw")
            .field("format", "I420")
            .field("width", width as i32)
            .field("height", height as i32)
            .field("framerate", gst::Fraction::new(self.fps as i32, 1))
            .build();
        self.size_filter.set_property("caps", caps);
        println!("display: stream resized to {width}x{height}");
    }

    fn close(&self) {
        let _ = self.pipeline.set_state(gst::State::Null);
    }

    fn bus_error(&self) -> Option<String> {
        let bus = self.pipeline.bus()?;
        while let Some(msg) = bus.pop_filtered(&[gst::MessageType::Error]) {
            if let gst::MessageView::Error(e) = msg.view() {
                return Some(format!("{} ({:?})", e.error(), e.debug()));
            }
        }
        None
    }
}

/// Sends one svc 202 frame on a fresh control connection (reply path used by
/// callbacks that run off the signalling thread).
fn send_frame_fresh(sig: &Signalling, frame: Value) {
    let line = format!("{{\"cmd\":\"send\",\"service\":{SERVICE_DISPLAY},\"data\":{frame}}}\n");
    if let Ok(mut s) = UnixStream::connect(&sig.socket) {
        let _ = s.write_all(line.as_bytes());
    }
}

// ---------------------------------------------------------------------------------------------
// Main loop

struct OfferSize {
    width: u32,
    height: u32,
    fps: u32,
}

/// The offer's `resolution` object (`width`/`height` are the phone panel in
/// portrait; `widthReq`/`heightReq` its recommended landscape stream).
fn offer_resolution(inner: &Value) -> Value {
    inner
        .get("resolution")
        .and_then(Value::as_str)
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or(Value::Null)
}

/// Phone panel size in landscape (the longer side as width), even dimensions.
fn panel_landscape(inner: &Value) -> Option<(u32, u32)> {
    let res = offer_resolution(inner);
    let w = res.get("width").and_then(Value::as_u64)? as u32;
    let h = res.get("height").and_then(Value::as_u64)? as u32;
    if w == 0 || h == 0 {
        return None;
    }
    Some(((w.max(h)) & !1, (w.min(h)) & !1))
}

fn offer_size(inner: &Value, mode: &str, max_w: u32, max_h: u32) -> OfferSize {
    let res = offer_resolution(inner);
    let pick = |key: &str, fallback: u32| res.get(key).and_then(Value::as_u64).map_or(fallback, |v| v as u32);
    let fps = pick("fps", 30).min(60).max(10);
    // Extend streams at the phone panel's own landscape size so it fills the
    // phone screen (the 1920x1080 request pillarboxes on a wider panel).
    if mode == "extend"
        && let Some((w, h)) = panel_landscape(inner)
    {
        return OfferSize { width: w, height: h, fps };
    }
    OfferSize {
        width: pick("widthReq", 1920).min(max_w).max(16),
        height: pick("heightReq", 1080).min(max_h).max(16),
        fps,
    }
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let _ = cli.debug; // logging is println-based like the webcam helper

    if cli.mode != "mirror" && cli.mode != "extend" {
        bail!("--mode must be mirror or extend, got {:?}", cli.mode);
    }
    // Extend defaults to the second display; an explicit --display-index wins.
    // At offer time an extend session first tries to create its own virtual
    // display at the panel size (see virtual_display.rs); this fallback index
    // (existing second display, else main) is used when that is not possible.
    let requested_index = if cli.mode == "extend" && cli.display_index == 0 { 1 } else { cli.display_index };
    let fallback_index = if requested_index > 0 && input::display_count() <= requested_index {
        eprintln!(
            "display: no display at index {requested_index} ({} active) — extend will try a virtual display, else capture the main display",
            input::display_count()
        );
        0
    } else {
        requested_index
    };
    // SAFETY: signal handlers only flip an atomic flag.
    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as usize as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_signal as *const () as usize as libc::sighandler_t);
    }
    let _lock = LockFile::acquire()?;
    gst::init()?;

    let sig = Signalling { socket: platform::control_socket() };
    let (mut reader, tx) = sig.connect_watch()?;
    let session_id: i64 = (std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| (d.as_millis() % 1_000_000_000) as i64)
        .unwrap_or(7))
        | 1;
    let start_payload = json!({
        "shareType": cli.mode,
        "setAudio": false,
        "setScale": 100,
        "key_pc_ss_version": PC_SS_VERSION,
        "sessionId": session_id,
        "logLevel": 2,
        "collectStats": false,
    });
    sig.send(&tx, frame(CMD_START, start_payload.clone(), session_id));
    println!("display: sent cmd 0 (shareType={}) session {session_id}; waiting for the phone's offer…", cli.mode);

    // Frames arrive on their own thread (the gst bus poll below must not block
    // on the socket); the mpsc channel also carries our own sends' watch echo.
    let (lines_tx, lines_rx) = mpsc::channel::<String>();
    std::thread::spawn(move || {
        let mut line = String::new();
        loop {
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    if lines_tx.send(line.clone()).is_err() {
                        break;
                    }
                }
            }
        }
    });

    let mut session: Option<Arc<Session>> = None;
    let mut remote_candidates: Vec<(u32, String)> = Vec::new();
    let mut answered_at: Option<Instant> = None;
    let mut panel_size: Option<(u32, u32)> = None;
    // The virtual display created for this extend session (released on exit).
    let mut _virtual_display: Option<VirtualDisplay> = None;
    // NOTE: cmd 0 is sent exactly once (plus on a phone reconnect request). A
    // periodic resend was tried and the phone answered the second one with
    // cmd 66 "pc ss is already started" while the first was still connecting,
    // so it must not be repeated blindly.

    while !STOPPED.load(Ordering::SeqCst) {
        // Drain available frames without blocking long.
        let mut frame_line: Option<String> = None;
        match lines_rx.recv_timeout(Duration::from_millis(200)) {
            Ok(line) => frame_line = Some(line),
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                eprintln!("display: daemon control connection closed");
                break;
            }
        }
        if let Some(line) = frame_line {
            let Some(f) = parse_frame(&line) else { continue };
            match f.cmd {
                CMD_OFFER => {
                    let Some(offer_sdp) = f.inner.get("sdpOffer").and_then(Value::as_str) else {
                        eprintln!("display: offer without sdpOffer");
                        continue;
                    };
                    panel_size = panel_landscape(&f.inner);
                    let size = offer_size(&f.inner, &cli.mode, cli.max_width, cli.max_height);
                    println!("display: phone offer {}x{}@{} — building capture pipeline", size.width, size.height, size.fps);
                    // Extend: create our own virtual display at the panel size so
                    // macOS extends the desktop onto the phone like an HDMI dummy
                    // plug. Capture that display (found by its CG display ID).
                    let mut effective_index = fallback_index;
                    if cli.mode == "extend" {
                        match VirtualDisplay::create(size.width, size.height, size.fps) {
                            Some(vd) => {
                                let id = vd.display_id();
                                // A fresh virtual display reports 1x1 bounds until
                                // its mode settles; capturing/aiming touch at it in
                                // that state yields a blank stream. Wait for the
                                // requested bounds (and a stable index) first.
                                let mut idx = None;
                                for _ in 0..50 {
                                    let settled = input::display_bounds_for_id(id)
                                        .is_some_and(|r| r.w == size.width as f64 && r.h == size.height as f64);
                                    if settled {
                                        idx = input::display_index_for_id(id);
                                        break;
                                    }
                                    std::thread::sleep(Duration::from_millis(100));
                                }
                                if idx.is_none() {
                                    eprintln!(
                                        "display: virtual display id={id} bounds not settled (last {:?}); using whatever index it has",
                                        input::display_bounds_for_id(id)
                                    );
                                    idx = input::display_index_for_id(id);
                                }
                                println!("display: virtual display id={id} capture index={idx:?} ({}x{})", size.width, size.height);
                                effective_index = idx.unwrap_or(fallback_index);
                                _virtual_display = Some(vd);
                            }
                            None => {
                                eprintln!("display: virtual display creation failed — capturing display {fallback_index}");
                            }
                        }
                    }
                    match Session::build(&sig, &tx, &cli.mode, effective_index, size.width, size.height, size.fps, session_id, offer_sdp) {
                        Ok(s) => {
                            if let Err(e) = s.answer(&sig, offer_sdp) {
                                eprintln!("display: answer failed: {e:#}");
                                s.close();
                                send_frame_fresh(&sig, frame(CMD_STOP, json!({}), session_id));
                                continue;
                            }
                            for (label, cand) in remote_candidates.drain(..) {
                                s.add_remote_candidate(label, &cand);
                            }
                            if let Err(e) = s.pipeline.set_state(gst::State::Playing) {
                                eprintln!("display: pipeline failed to play: {e:#}");
                            }
                            answered_at = Some(Instant::now());
                            session = Some(s);
                        }
                        Err(e) => {
                            eprintln!("display: capture setup failed: {e:#}");
                            send_frame_fresh(&sig, frame(CMD_STOP, json!({}), session_id));
                        }
                    }
                }
                CMD_CANDIDATE => {
                    let label = f.inner.get("label").and_then(Value::as_u64).unwrap_or(0) as u32;
                    let cand = f.inner.get("candidate").and_then(Value::as_str).unwrap_or_default().to_owned();
                    match &session {
                        Some(s) if answered_at.is_some() => s.add_remote_candidate(label, &cand),
                        _ => remote_candidates.push((label, cand)),
                    }
                }
                CMD_ORIENTATION => {
                    let o = f.inner.get("setOrientation").and_then(Value::as_i64).unwrap_or(0);
                    println!("display: phone orientation {o} (1=landscape, 2=portrait)");
                    // Extend follows the phone in landscape: back to the panel-native
                    // size (the captured desktop is stretched to fill, no borders).
                    // Portrait keeps the landscape stream (letterboxed by the phone);
                    // rotating the physical display's contents is not done here.
                    if cli.mode == "extend"
                        && o == 1
                        && let (Some(s), Some((w, h))) = (&session, panel_size)
                    {
                        s.resize(w, h);
                    }
                }
                CMD_AUDIO_TOGGLED => {
                    println!("display: phone audio switch {:?} — this build sends no audio; answering setAudio=false", f.inner.get("setAudio"));
                    send_frame_fresh(&sig, frame(CMD_AUDIO, json!({ "setAudio": false }), session_id));
                }
                CMD_OSK => println!("display: phone keyboard button {:?}", f.inner.get("setOSK")),
                CMD_RESOLUTION_PICK => {
                    let w = f.inner.get("setWidth").and_then(Value::as_u64).unwrap_or(0) as u32;
                    let h = f.inner.get("setHeight").and_then(Value::as_u64).unwrap_or(0) as u32;
                    println!("display: phone picked resolution {w}x{h}");
                    if w > 0 && h > 0
                        && let Some(s) = &session
                    {
                        s.resize(w, h);
                    }
                }
                CMD_PHONE_STOPPED => {
                    println!("display: phone stopped the session {:?}", f.inner.get("stopFrom"));
                    break;
                }
                CMD_UNAVAILABLE | CMD_DECLINED | CMD_ERROR => {
                    println!("display: phone ended the start: cmd {} {:?}", f.cmd, f.inner);
                    break;
                }
                CMD_ICE_FAILURE => {
                    eprintln!("display: phone reports ICE failure");
                    break;
                }
                CMD_RECONNECT | CMD_RECHECK => {
                    println!("display: phone asks to reconnect (cmd {}) — restarting the session", f.cmd);
                    if let Some(s) = session.take() {
                        s.close();
                    }
                    remote_candidates.clear();
                    send_frame_fresh(&sig, frame(CMD_STOP, json!({}), session_id));
                    // Caller (daemon supervisor / user) restarts us for a clean session.
                    return Ok(());
                }
                other => {
                    println!("display: phone svc202 cmd {other} session {} {:?}", f.session_id, f.inner);
                }
            }
        }
        if let Some(s) = &session {
            if let Some(err) = s.bus_error() {
                eprintln!("display: pipeline error: {err}");
                break;
            }
            let bad_since = s.st.lock().unwrap().ice_bad_since;
            if let Some(since) = bad_since {
                if since.elapsed() >= ICE_BAD_LIMIT && answered_at.is_some() {
                    eprintln!("display: ICE stayed bad for {ICE_BAD_LIMIT:?} — stopping");
                    break;
                }
            }
        }
    }

    if let Some(s) = &session {
        let (touch, other, injected) = s.input.lock().unwrap().counters();
        if touch + other > 0 {
            println!("display: received {touch} touch and {other} other input packets ({injected} actions injected into this Mac)");
        }
        s.close();
    }
    send_frame_fresh(&sig, frame(CMD_STOP, json!({}), session_id));
    println!("display: stopped");
    Ok(())
}
