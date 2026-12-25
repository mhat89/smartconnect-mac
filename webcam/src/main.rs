//! smartconnect-webcam: the phone's camera as a Linux webcam (the Smart Connect "Webcam" tile,
//! service 3). Protocol write-up: `evidence-2026-10-20/webcam-spec.md`.
//!
//! smartconnectd relays the svc 3 signalling over its control socket (`watch` / `send`). The media
//! never touches the daemon: the phone opens a WebRTC session straight to this process
//! (H.264 over DTLS-SRTP/UDP), which decodes it with GStreamer and writes the frames to a
//! v4l2loopback device, or offers them as a PipeWire camera node when no loopback device exists.
//!
//!   tile on the phone:  phone cmd 0 {isReply:0} → (daemon spawns `--answer`) → PC cmd 0 {isReply:1, port}
//!   start from the PC:  PC cmd 0 (no isReply) → phone cmd 0 {isReply:1} → PC cmd 1 {port}
//!   then:               phone cmd 1 {webRTCData: offer} → PC cmd 17 answer; cmd 18 ICE both ways;
//!                       PC cmd 13 heartbeat every 10 s (the phone gives up after 30 s of silence);
//!                       cmd 2 = stop (either side).

mod output;
mod proto;

use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, Write};
use std::net::Ipv4Addr;
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail};
use gst::prelude::*;
use serde_json::{Value, json};

use output::Output;
use proto::Phone;

const USAGE: &str = "usage: smartconnect-webcam [--start | --stop | --check | --test-pattern [SECONDS]
                           | --switch-camera | --torch | --zoom N | --cameras]
                           [--output auto|v4l2|pipewire|none] [--device /dev/videoN] [--size WxH]
                           [--quality low|medium|high|max]
  --start (default)  ask the phone to start its camera and serve it as a webcam until stopped
                     (Ctrl+C, --stop, or Stop on the phone)
  --answer           answer the phone's own request (its Webcam tile); smartconnectd runs this
  --stop             stop the running webcam session
  --check            show where frames would go and how to set up v4l2loopback
  --test-pattern [S] feed a test pattern to the output for S seconds (default 10), no phone needed
  --switch-camera    front <-> back camera        --torch     toggle the phone's light
  --zoom N           zoom level (0 = none)        --cameras   ask the phone for its camera state
  --output           auto (default): v4l2loopback when present, else PipeWire; preview = in-app
                     live preview socket; camera = OBS Virtual Camera; window = native window; none
  --preview          also stream live JPEG frames to the app preview socket (tee alongside output)
  --quality          encoder bitrate the phone may use: low 1.5, medium 4, high 8 (default),
                     max 15 Mbit/s. The phone always sends 1280x720 at 30 fps in this mode.
                     Default from ~/.config/smartconnect-linux/webcam.json {\"quality\": \"high\"}
env: SMARTCONNECT_WEBCAM_OUTPUT, SMARTCONNECT_WEBCAM_DEVICE, SMARTCONNECT_WEBCAM_DECODER,
     SMARTCONNECT_WEBCAM_FORMAT (default YUY2)";

/// The phone gives up after 60 s from the trigger to the stream; so do we.
const START_TIMEOUT: Duration = Duration::from_secs(60);
/// The phone tears the session down after 30 s without a heartbeat.
const HEARTBEAT_EVERY: Duration = Duration::from_secs(10);
const ICE_GRACE: Duration = Duration::from_secs(15);
const STATS_EVERY: Duration = Duration::from_secs(5);

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_: libc::c_int) {
    STOP.store(true, Ordering::SeqCst);
}

#[cfg(target_os = "macos")]
fn state_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir)
        .join("Library/Application Support/SmartConnect")
}

// Same locations as smartconnectd's `platform` module.
#[cfg(target_os = "macos")]
fn runtime_dir() -> PathBuf {
    let dir = std::env::var_os("TMPDIR").map(PathBuf::from).unwrap_or_else(std::env::temp_dir).join("smartconnect");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

#[cfg(not(target_os = "macos"))]
fn runtime_dir() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).unwrap_or_else(std::env::temp_dir)
}

#[cfg(target_os = "macos")]
fn daemon_socket() -> PathBuf {
    state_dir().join("control.sock")
}

#[cfg(not(target_os = "macos"))]
fn daemon_socket() -> PathBuf {
    runtime_dir().join("smartconnectd.sock")
}

// ---------------------------------------------------------------------------------------------
// smartconnectd control socket

struct Daemon {
    cmd: Mutex<UnixStream>,
}

impl Daemon {
    fn connect() -> Result<Arc<Self>> {
        let cmd = UnixStream::connect(daemon_socket()).context("is smartconnectd running?")?;
        let drain = cmd.try_clone()?;
        std::thread::spawn(move || {
            for line in BufReader::new(drain).lines().map_while(Result::ok) {
                if line.contains("\"ok\":false") {
                    eprintln!("daemon: {line}");
                }
            }
        });
        Ok(Arc::new(Daemon { cmd: Mutex::new(cmd) }))
    }

    fn send(&self, data: Value) {
        let cmd = data.get("cmd").and_then(Value::as_i64).unwrap_or(-1);
        let line = json!({ "cmd": "send", "service": proto::SERVICE, "data": data }).to_string() + "\n";
        match self.cmd.lock().unwrap().write_all(line.as_bytes()) {
            Ok(()) if cmd != proto::CMD_HEARTBEAT => println!("-> svc 3 cmd {cmd}"),
            Ok(()) => {}
            Err(e) => eprintln!("daemon write failed: {e}"),
        }
    }
}

/// One `send` through the daemon, returning its reply line.
fn send_once(data: Value) -> Result<Value> {
    let mut s = UnixStream::connect(daemon_socket()).context("is smartconnectd running?")?;
    s.write_all(format!("{}\n", json!({ "cmd": "send", "service": proto::SERVICE, "data": data })).as_bytes())?;
    let mut line = String::new();
    BufReader::new(s).read_line(&mut line)?;
    Ok(serde_json::from_str(&line)?)
}

enum Ev {
    Phone(Value),
    DaemonGone,
}

/// Streams the phone's svc 3 payloads into `tx`.
fn watch(tx: mpsc::Sender<Ev>) -> Result<()> {
    let watch = UnixStream::connect(daemon_socket()).context("is smartconnectd running?")?;
    (&watch).write_all(format!("{}\n", json!({ "cmd": "watch", "services": [proto::SERVICE] })).as_bytes())?;
    let mut reader = BufReader::new(watch);
    let mut first = String::new();
    reader.read_line(&mut first)?; // {"ok":true,"message":"watching"}: from here on nothing is missed
    if !first.contains("\"ok\":true") {
        bail!("daemon refused watch: {}", first.trim());
    }
    std::thread::spawn(move || {
        for line in reader.lines().map_while(Result::ok) {
            if let Ok(v) = serde_json::from_str::<Value>(&line)
                && v.get("service").and_then(Value::as_i64) == Some(proto::SERVICE)
            {
                let _ = tx.send(Ev::Phone(v["data"].clone()));
            }
        }
        let _ = tx.send(Ev::DaemonGone);
    });
    Ok(())
}

// ---------------------------------------------------------------------------------------------
// Single-instance lock ($XDG_RUNTIME_DIR/smartconnect-webcam.lock holds the pid; smartconnectd
// checks it before spawning an answerer).

fn lock_path() -> PathBuf {
    runtime_dir().join("smartconnect-webcam.lock")
}

fn preview_socket_path() -> PathBuf {
    runtime_dir().join("webcam-preview.sock")
}

fn state_path() -> PathBuf {
    runtime_dir().join("webcam-state.json")
}

// ---------------------------------------------------------------------------------------------
// Live preview server ($TMPDIR/smartconnect/webcam-preview.sock) + state snapshot

/// Broadcasts length-prefixed JPEG frames (`[u32 be len][jpeg bytes]`) to connected UI clients
/// (SmartConnect.app Home widget, full pane, and pop-out window). Uses a bounded channel so the
/// GStreamer streaming thread never blocks on a slow reader.
struct PreviewServer {
    tx: mpsc::SyncSender<Vec<u8>>,
    latest: Arc<Mutex<Option<Vec<u8>>>>,
    stop: Arc<AtomicBool>,
    #[allow(dead_code)]
    frames_sent: Arc<AtomicU64>,
}

impl PreviewServer {
    fn start() -> Result<Arc<Self>> {
        let path = preview_socket_path();
        let _ = std::fs::remove_file(&path);
        let listener = UnixListener::bind(&path).with_context(|| format!("bind {}", path.display()))?;
        let _ = listener.set_nonblocking(true);
        let clients: Arc<Mutex<Vec<UnixStream>>> = Arc::new(Mutex::new(Vec::new()));
        let latest: Arc<Mutex<Option<Vec<u8>>>> = Arc::new(Mutex::new(None));
        let stop = Arc::new(AtomicBool::new(false));
        let frames_sent = Arc::new(AtomicU64::new(0));
        let (tx, rx) = mpsc::sync_channel::<Vec<u8>>(8);

        eprintln!("webcam: preview server listening on {}", path.display());

        // Accept thread.
        {
            let clients = clients.clone();
            let latest = latest.clone();
            let stop = stop.clone();
            let frames_sent = frames_sent.clone();
            std::thread::Builder::new().name("webcam-preview-accept".into()).spawn(move || {
                while !stop.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            // The accepted socket inherits O_NONBLOCK from the non-blocking
                            // listener on macOS/BSD. A ~200 KB JPEG then fails part-way with
                            // WouldBlock in write_frame, the client is dropped, and the app
                            // sees EOF after its 4-byte length prefix (frames=0 loop).
                            // Force blocking mode; the write timeout bounds a stuck client.
                            let _ = stream.set_nonblocking(false);
                            let _ = stream.set_write_timeout(Some(Duration::from_millis(500)));
                            if let Some(frame) = latest.lock().unwrap().clone() {
                                let _ = write_frame(&mut stream, &frame);
                            }
                            let n = frames_sent.fetch_add(0, Ordering::Relaxed);
                            eprintln!("webcam: preview client connected (frames_sent={n})");
                            clients.lock().unwrap().push(stream);
                        }
                        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                            std::thread::sleep(Duration::from_millis(40));
                        }
                        Err(_) => {
                            std::thread::sleep(Duration::from_millis(100));
                        }
                    }
                }
                let _ = std::fs::remove_file(preview_socket_path());
            })?;
        }

        // Broadcaster thread.
        {
            let clients = clients.clone();
            let latest = latest.clone();
            let frames_sent = frames_sent.clone();
            std::thread::Builder::new().name("webcam-preview-send".into()).spawn(move || {
                while let Ok(frame) = rx.recv() {
                    *latest.lock().unwrap() = Some(frame.clone());
                    let n = frames_sent.fetch_add(1, Ordering::Relaxed) + 1;
                    if n % 30 == 0 {
                        eprintln!("webcam: preview frames_sent={n}");
                    }
                    let mut list = clients.lock().unwrap();
                    list.retain_mut(|stream| write_frame(stream, &frame).is_ok());
                }
            })?;
        }

        Ok(Arc::new(Self { tx, latest, stop, frames_sent }))
    }

    fn send(&self, jpeg: Vec<u8>) {
        if jpeg.is_empty() {
            return;
        }
        // Drop when busy so the decoder never stalls.
        if self.tx.try_send(jpeg).is_err() {
            eprintln!("webcam: preview channel full, dropping frame");
        }
    }

    fn shutdown(&self) {
        self.stop.store(true, Ordering::Relaxed);
        *self.latest.lock().unwrap() = None;
        let _ = std::fs::remove_file(preview_socket_path());
    }
}

fn write_frame(stream: &mut UnixStream, bytes: &[u8]) -> std::io::Result<()> {
    let len = u32::try_from(bytes.len()).map_err(|_| std::io::Error::from(std::io::ErrorKind::InvalidData))?;
    stream.write_all(&len.to_be_bytes())?;
    stream.write_all(bytes)?;
    Ok(())
}

/// Live webcam session state written atomically to `$TMPDIR/smartconnect/webcam-state.json`
/// so the macOS app can reflect front/back camera, torch, zoom, fps, and errors in real time.
#[derive(Clone)]
struct LiveState {
    running: bool,
    phase: String,
    camera_id: i64,
    torch_on: bool,
    zoom: i64,
    zoom_max: i64,
    quality: String,
    output: String,
    preview_enabled: bool,
    size: String,
    fps: f64,
    error: Option<String>,
}

impl LiveState {
    fn new(out: &Output, quality: proto::Quality, preview_enabled: bool) -> Self {
        Self {
            running: true,
            phase: "starting".into(),
            camera_id: 0,
            torch_on: false,
            zoom: 0,
            zoom_max: 8,
            quality: quality.as_str().into(),
            output: out.kind_name().into(),
            preview_enabled,
            size: String::new(),
            fps: 0.0,
            error: None,
        }
    }

    fn write(&self) {
        let facing = if self.camera_id == 1 { "back" } else { "front" };
        let val = json!({
            "running": self.running,
            "phase": self.phase,
            "cameraId": self.camera_id,
            "facing": facing,
            "torchOn": self.torch_on,
            "zoom": self.zoom,
            "zoomMax": self.zoom_max,
            "quality": self.quality,
            "output": self.output,
            "previewEnabled": self.preview_enabled,
            "size": self.size,
            "fps": (self.fps * 10.0).round() / 10.0,
            "error": self.error,
        });
        let path = state_path();
        let tmp = path.with_extension("json.tmp");
        if std::fs::write(&tmp, val.to_string()).is_ok() {
            let _ = std::fs::rename(&tmp, &path);
        }
    }
}

fn try_lock() -> Result<Option<File>> {
    let mut f = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).open(lock_path())?;
    // SAFETY: flock on an fd we own.
    if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Ok(None);
    }
    f.set_len(0)?;
    f.rewind()?;
    write!(f, "{}", std::process::id())?;
    Ok(Some(f))
}

/// Pid of the running instance, if one holds the lock.
fn running_pid() -> Option<i32> {
    let mut f = File::open(lock_path()).ok()?;
    // SAFETY: flock on an fd we own; a shared lock fails while an instance holds its exclusive one.
    if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) } == 0 {
        return None;
    }
    let mut s = String::new();
    f.read_to_string(&mut s).ok()?;
    s.trim().parse().ok()
}

// ---------------------------------------------------------------------------------------------
// GStreamer output chain (shared by the phone stream and the test pattern)

fn pick_decoder() -> String {
    if let Ok(d) = std::env::var("SMARTCONNECT_WEBCAM_DECODER") {
        return d;
    }
    // VideoToolbox on macOS, VA-API on Linux, else libav in software.
    ["vtdec_hw", "vtdec", "vah264dec"]
        .into_iter()
        .find(|d| gst::ElementFactory::find(d).is_some())
        .unwrap_or("avdec_h264")
        .into()
}

/// The window sink for `Output::Window`: osxvideosink where it exists, else glimagesink.
fn window_sink() -> &'static str {
    if gst::ElementFactory::find("osxvideosink").is_some() { "osxvideosink" } else { "glimagesink" }
}

/// The OBS Virtual Camera's only format: 1920x1080 BGRA (its extension advertises nothing else).
const CAMERA_SIZE: (i32, i32) = (1920, 1080);

/// The `smartconnect-mac-helper camera-feed` child of `Output::Camera`; it lives as long as this
/// process (one session), and the pipeline writes frames to its stdin.
static CAMERA_FEED: Mutex<Option<std::process::Child>> = Mutex::new(None);

/// `$SMARTCONNECT_MAC_HELPER_BIN`, else `smartconnect-mac-helper` next to this binary (the app
/// bundle's `Contents/MacOS`), else `$PATH`.
fn mac_helper_binary() -> PathBuf {
    const NAME: &str = "smartconnect-mac-helper";
    if let Some(p) = std::env::var_os("SMARTCONNECT_MAC_HELPER_BIN").filter(|p| !p.is_empty()) {
        return PathBuf::from(p);
    }
    std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join(NAME)))
        .filter(|p| p.is_file())
        .unwrap_or_else(|| PathBuf::from(NAME))
}

/// Starts the camera feeder (once) and returns the fd of its stdin for `fdsink`.
fn camera_feed_fd((w, h): (i32, i32)) -> Result<i32> {
    use std::process::{Command, Stdio};
    let mut feed = CAMERA_FEED.lock().unwrap();
    if feed.is_none() {
        let mut cmd = Command::new(mac_helper_binary());
        cmd.args(["camera-feed", "--width", &w.to_string(), "--height", &h.to_string()]);
        if let Ok(uid) = std::env::var("SMARTCONNECT_CAMERA_UID") {
            cmd.args(["--device-uid", &uid]);
        }
        let child = cmd.stdin(Stdio::piped()).spawn().context("starting smartconnect-mac-helper camera-feed")?;
        *feed = Some(child);
    }
    let stdin = feed.as_ref().and_then(|c| c.stdin.as_ref()).context("camera feed has no stdin")?;
    Ok(stdin.as_raw_fd())
}

fn stop_camera_feed() {
    if let Some(mut child) = CAMERA_FEED.lock().unwrap().take() {
        drop(child.stdin.take()); // EOF: the feeder stops its sink stream and exits
        let _ = child.wait();
    }
}

/// Builds the GStreamer preview branch (I420 → JPEG → fakesink handoff into `PreviewServer`).
fn preview_branch_desc((w, h): (i32, i32)) -> String {
    // Cap preview size at 1920x1080 (the phone sends 1280x720, so this is a ceiling only).
    let (pw, ph) = if w > 1920 || h > 1080 { (1920, 1080) } else { (w, h) };
    format!(
        "queue leaky=downstream max-size-buffers=1 max-size-bytes=0 max-size-time=0 ! \
         videoconvert ! videoscale add-borders=true ! videorate ! \
         video/x-raw,format=I420,width={pw},height={ph},framerate=24/1,pixel-aspect-ratio=1/1 ! \
         jpegenc quality=90 ! \
         queue leaky=downstream max-size-buffers=1 max-size-bytes=0 max-size-time=0 ! \
         fakesink name=preview_sink sync=false signal-handoffs=true enable-last-sample=false"
    )
}

/// Raw video → fixed size/format/rate (the phone may rotate or change size; a v4l2loopback device
/// can't change format mid-stream) → leaky queue (a stalled consumer never blocks decoding) → sink.
fn output_chain(out: &Output, size: (i32, i32), with_preview: bool) -> Result<String> {
    if *out == Output::Preview {
        return Ok(preview_branch_desc(size));
    }
    let (w, h) = if *out == Output::Camera { CAMERA_SIZE } else { size };
    // osxvideosink only takes UYVY (macOS's native '2vuy' camera format); the camera feed takes BGRA.
    let default_format = match out {
        Output::Camera => "BGRA",
        Output::Window if window_sink() == "osxvideosink" => "UYVY",
        _ => "YUY2",
    };
    let format = std::env::var("SMARTCONNECT_WEBCAM_FORMAT").unwrap_or_else(|_| default_format.into());
    let sink = match out {
        Output::V4l2 { device, .. } => format!("v4l2sink name=sink device={} sync=false", device.display()),
        // No buffer pool: PipeWire's pool only recycles buffers while some app reads the camera,
        // and an exhausted pool would stall the whole pipeline until then.
        Output::PipeWire => "pipewiresink name=sink mode=provide use-bufferpool=false sync=false client-name=smartconnect-webcam".into(),
        Output::Camera => format!("fdsink name=sink fd={} sync=false", camera_feed_fd((w, h))?),
        Output::Preview => unreachable!(),
        Output::Window => format!("{} name=sink sync=false", window_sink()),
        Output::Discard => "fakesink name=sink sync=false".into(),
    };
    let main_branch = format!(
        "queue leaky=downstream max-size-buffers=2 max-size-bytes=0 max-size-time=0 ! \
         videoconvert ! videoscale add-borders=true ! videorate ! \
         video/x-raw,format={format},width={w},height={h},framerate=30/1,pixel-aspect-ratio=1/1 ! {sink}"
    );
    if with_preview {
        Ok(format!(
            "tee name=t \
             t. ! {main_branch} \
             t. ! {}",
            preview_branch_desc(size)
        ))
    } else {
        Ok(main_branch)
    }
}

fn attach_preview_sink(bin: &gst::Bin, preview: Option<&Arc<PreviewServer>>) {
    let Some(preview) = preview else { return };
    let Some(sink) = bin.by_name("preview_sink") else {
        eprintln!("webcam: preview_sink not found in pipeline — in-app preview will not receive frames");
        return;
    };
    eprintln!("webcam: preview_sink found, connecting handoff signal");
    let p = Arc::clone(preview);
    let first = Arc::new(AtomicBool::new(true));
    sink.connect("handoff", false, move |args| {
        let buffer = match args[1].get::<gst::Buffer>() {
            Ok(b) => b,
            Err(e) => {
                eprintln!("webcam: handoff buffer get failed: {e}");
                return None;
            }
        };
        let Ok(map) = buffer.map_readable() else {
            eprintln!("webcam: handoff buffer map_readable failed");
            return None;
        };
        if first.swap(false, Ordering::Relaxed) {
            eprintln!("webcam: first preview handoff, {} bytes", map.len());
        }
        p.send(map.as_slice().to_vec());
        None
    });
}

fn configure_sink(bin: &gst::Bin, out: &Output) {
    if *out == Output::PipeWire
        && let Some(sink) = bin.by_name("sink")
    {
        let props = gst::Structure::builder("props")
            .field("media.class", "Video/Source")
            .field("media.role", "Camera")
            .field("node.name", "smartconnect-webcam")
            .field("node.description", output::PIPEWIRE_DESCRIPTION)
            .build();
        sink.set_property("stream-properties", &props);
    }
}

/// Counts decoded frames on `pad` and remembers the latest size.
#[derive(Default)]
struct Stats {
    frames: AtomicU64,
    size: Mutex<Option<(i32, i32)>>,
    printed_frames: AtomicU64,
}

impl Stats {
    fn watch(self: &Arc<Self>, pad: &gst::Pad) {
        let s = self.clone();
        pad.add_probe(gst::PadProbeType::BUFFER | gst::PadProbeType::EVENT_DOWNSTREAM, move |_, info| {
            match &info.data {
                Some(gst::PadProbeData::Buffer(_)) => {
                    if s.frames.fetch_add(1, Ordering::Relaxed) == 0 {
                        println!("first decoded frame");
                    }
                }
                Some(gst::PadProbeData::Event(ev)) => {
                    if let gst::EventView::Caps(c) = ev.view()
                        && let Some(st) = c.caps().structure(0)
                        && let (Ok(w), Ok(h)) = (st.get::<i32>("width"), st.get::<i32>("height"))
                    {
                        *s.size.lock().unwrap() = Some((w, h));
                    }
                }
                _ => {}
            }
            gst::PadProbeReturn::Ok
        });
    }

    fn metrics(&self, secs: f64) -> (u64, f64, String) {
        let total = self.frames.load(Ordering::Relaxed);
        let new = total - self.printed_frames.swap(total, Ordering::Relaxed);
        let size = self.size.lock().unwrap().map_or("?".into(), |(w, h)| format!("{w}x{h}"));
        let fps = new as f64 / secs.max(0.001);
        (total, fps, size)
    }

    fn line(&self, secs: f64) -> String {
        let (total, fps, size) = self.metrics(secs);
        format!("frames: {total} total, {fps:.1} fps, decoded size {size}")
    }
}

// ---------------------------------------------------------------------------------------------
// One WebRTC session (webrtcbin answerer for the phone's H.264 track)

#[derive(Default)]
struct RtcState {
    mids: Vec<String>,
    answered: bool,
    pending_local: Vec<(u32, String)>,
    phone_ip: Option<Ipv4Addr>,
    session_id: i64,
    ice_bad_since: Option<Instant>,
}

struct Rtc {
    d: Arc<Daemon>,
    quality: proto::Quality,
    pipeline: gst::Pipeline,
    webrtc: gst::Element,
    st: Mutex<RtcState>,
    out: Output,
    size: (i32, i32),
    preview: Option<Arc<PreviewServer>>,
    stats: Arc<Stats>,
}

impl Rtc {
    fn new(
        d: Arc<Daemon>,
        out: Output,
        size: (i32, i32),
        phone_ip: Option<Ipv4Addr>,
        quality: proto::Quality,
        preview: Option<Arc<PreviewServer>>,
    ) -> Result<Arc<Self>> {
        let pipeline = gst::Pipeline::with_name("smartconnect-webcam");
        let webrtc = gst::ElementFactory::make("webrtcbin").property_from_str("bundle-policy", "max-bundle").build()?;
        pipeline.add(&webrtc)?;
        let rtc = Arc::new(Rtc {
            d,
            quality,
            pipeline: pipeline.clone(),
            webrtc: webrtc.clone(),
            st: Mutex::new(RtcState { phone_ip, ..Default::default() }),
            out,
            size,
            preview,
            stats: Arc::default(),
        });
        let w = Arc::downgrade(&rtc);
        webrtc.connect("on-ice-candidate", false, move |args| {
            let (mline, cand) = (args[1].get::<u32>().ok()?, args[2].get::<String>().ok()?);
            let rtc = w.upgrade()?;
            let mut st = rtc.st.lock().unwrap();
            if !proto::keep_local_candidate(&cand, st.phone_ip) {
                return None;
            }
            if st.answered {
                drop(st);
                rtc.send_candidate(mline, &cand);
            } else {
                st.pending_local.push((mline, cand));
            }
            None
        });
        let w = Arc::downgrade(&rtc);
        webrtc.connect_notify(Some("ice-connection-state"), move |wb, _| {
            use gst_webrtc::WebRTCICEConnectionState as S;
            let state: S = wb.property("ice-connection-state");
            println!("ICE: {state:?}");
            if let Some(rtc) = w.upgrade() {
                let bad = matches!(state, S::Failed | S::Disconnected | S::Closed);
                let mut st = rtc.st.lock().unwrap();
                st.ice_bad_since = if bad { st.ice_bad_since.or_else(|| Some(Instant::now())) } else { None };
            }
        });
        let w = Arc::downgrade(&rtc);
        webrtc.connect_pad_added(move |_, pad| {
            if pad.direction() != gst::PadDirection::Src {
                return;
            }
            // Runs on a streaming thread: never panic here.
            if let Some(rtc) = w.upgrade()
                && let Err(e) = rtc.attach(pad)
            {
                eprintln!("could not attach the decoder: {e:#}");
            }
        });
        pipeline.set_state(gst::State::Playing)?;
        Ok(rtc)
    }

    fn attach(&self, pad: &gst::Pad) -> Result<()> {
        let caps = pad.current_caps().map(|c| c.to_string()).unwrap_or_default();
        if !caps.contains("video") {
            println!("ignoring non-video stream: {caps}");
            return Ok(());
        }
        println!("video arriving: {caps}");
        let desc = format!(
            "queue ! rtph264depay ! h264parse ! {} name=dec ! {}",
            pick_decoder(),
            output_chain(&self.out, self.size, self.preview.is_some())?
        );
        let bin = gst::parse::bin_from_description(&desc, true)?;
        configure_sink(&bin, &self.out);
        attach_preview_sink(&bin, self.preview.as_ref());
        let dec = bin.by_name("dec").context("no decoder")?;
        self.stats.watch(&dec.static_pad("src").context("decoder has no src pad")?);
        self.pipeline.add(&bin)?;
        pad.link(&bin.static_pad("sink").context("decoder bin has no sink pad")?)?;
        bin.sync_state_with_parent()?;
        println!("writing frames to {}", self.out.describe());
        Ok(())
    }

    fn send_candidate(&self, mline: u32, candidate: &str) {
        let (mid, sid) = {
            let st = self.st.lock().unwrap();
            (st.mids.get(mline as usize).cloned().unwrap_or_else(|| mline.to_string()), st.session_id)
        };
        self.d.send(proto::candidate(sid, &mid, mline, candidate));
    }

    fn add_remote_candidate(&self, mline: u32, candidate: &str) {
        self.webrtc.emit_by_name::<()>("add-ice-candidate", &[&mline, &candidate]);
    }

    fn answer(&self, offer_sdp: &str) -> Result<()> {
        let offer_sdp = proto::h264_only(offer_sdp);
        self.st.lock().unwrap().mids = proto::mids(&offer_sdp);
        let sdp = gst_sdp::SDPMessage::parse_buffer(offer_sdp.as_bytes()).map_err(|_| anyhow!("bad offer SDP"))?;
        let offer = gst_webrtc::WebRTCSessionDescription::new(gst_webrtc::WebRTCSDPType::Offer, sdp);
        let p = gst::Promise::new();
        self.webrtc.emit_by_name::<()>("set-remote-description", &[&offer, &p]);
        p.wait();
        let p = gst::Promise::new();
        self.webrtc.emit_by_name::<()>("create-answer", &[&None::<gst::Structure>, &p]);
        p.wait();
        let reply = p.get_reply().context("webrtcbin gave no answer")?;
        let answer = reply.value("answer")?.get::<gst_webrtc::WebRTCSessionDescription>()?;
        let text = answer.sdp().as_text()?;
        if !text.contains("H264") {
            bail!("the answer has no H.264 (did the phone offer it?)");
        }
        self.webrtc.emit_by_name::<()>("set-local-description", &[&answer, &None::<gst::Promise>]);
        let sid = self.st.lock().unwrap().session_id;
        let (_, _, max) = self.quality.kbps();
        println!("answer: {} bytes, H.264, quality {:?} (up to {max} kbit/s)", text.len(), self.quality);
        self.d.send(proto::answer(sid, &proto::with_bitrate(&text, self.quality)));
        let pending = {
            let mut st = self.st.lock().unwrap();
            st.answered = true;
            std::mem::take(&mut st.pending_local)
        };
        for (m, c) in pending {
            self.send_candidate(m, &c);
        }
        Ok(())
    }

    /// An error from the pipeline, if one was posted.
    fn bus_error(&self) -> Option<String> {
        let bus = self.pipeline.bus()?;
        while let Some(msg) = bus.pop_filtered(&[gst::MessageType::Error, gst::MessageType::Warning]) {
            match msg.view() {
                gst::MessageView::Error(e) => {
                    return Some(format!("{} ({:?})", e.error(), e.debug()));
                }
                gst::MessageView::Warning(w) => eprintln!("warning: {} ({:?})", w.error(), w.debug()),
                _ => {}
            }
        }
        None
    }

    fn ice_down_for(&self) -> Option<Duration> {
        self.st.lock().unwrap().ice_bad_since.map(|t| t.elapsed())
    }

    fn close(&self) {
        let _ = self.pipeline.set_state(gst::State::Null);
        stop_camera_feed();
    }
}

// ---------------------------------------------------------------------------------------------
// Session state machine

#[derive(Debug, PartialEq, Clone, Copy)]
enum Phase {
    /// We asked the phone (PC-initiated); waiting for its cmd 0 {isReply:1}.
    Requested,
    /// The phone was told to start; waiting for its cmd 1 with the WebRTC offer.
    Starting,
    Streaming,
}

enum Flow {
    Continue,
    Done(i32),
}

struct Session {
    d: Arc<Daemon>,
    out: Output,
    size: (i32, i32),
    phase: Phase,
    since: Instant,
    last_heartbeat: Instant,
    last_stats: Instant,
    rtc: Option<Arc<Rtc>>,
    early_remote: Vec<(u32, String)>,
    /// `o=` session id and version of the offer the current `rtc` answered.
    offer_origin: Option<(String, u64)>,
    quality: proto::Quality,
    preview: Option<Arc<PreviewServer>>,
    live: LiveState,
}

impl Session {
    fn new(
        d: Arc<Daemon>,
        out: Output,
        size: (i32, i32),
        phase: Phase,
        quality: proto::Quality,
        preview: Option<Arc<PreviewServer>>,
    ) -> Self {
        let now = Instant::now();
        let mut live = LiveState::new(&out, quality, preview.is_some());
        live.phase = match phase {
            Phase::Requested => "requested",
            Phase::Starting => "starting",
            Phase::Streaming => "streaming",
        }
        .into();
        live.write();
        Session {
            d,
            out,
            size,
            phase,
            since: now,
            last_heartbeat: now,
            last_stats: now,
            rtc: None,
            early_remote: Vec::new(),
            offer_origin: None,
            quality,
            preview,
            live,
        }
    }

    fn enter(&mut self, phase: Phase) {
        println!("phase: {phase:?}");
        self.phase = phase;
        self.since = Instant::now();
        self.live.phase = match phase {
            Phase::Requested => "requested",
            Phase::Starting => "starting",
            Phase::Streaming => "streaming",
        }
        .into();
        self.live.write();
    }

    fn on_phone(&mut self, msg: Phone) -> Flow {
        match msg {
            Phone::Handshake { is_reply: Some(1) } if self.phase == Phase::Requested => {
                println!("the phone accepted; asking it to start");
                self.d.send(proto::start());
                self.enter(Phase::Starting);
            }
            Phone::Handshake { is_reply: Some(0) } if self.phase == Phase::Requested => {
                // Both sides asked at once: treat it as the phone's own request.
                self.d.send(proto::handshake_reply());
                self.enter(Phase::Starting);
            }
            Phone::Handshake { is_reply } => println!("phone handshake (isReply {is_reply:?}) in {:?}; ignored", self.phase),
            Phone::Start { offer_sdp: Some(sdp), phone_ip } => {
                let ip = phone_ip.as_deref().and_then(|s| s.parse().ok());
                let origin = proto::sdp_origin(&sdp);
                let kind = match &self.rtc {
                    Some(_) => proto::classify_offer(self.offer_origin.as_ref(), origin.as_ref()),
                    None => proto::OfferKind::NewSession,
                };
                match kind {
                    // Answering the same offer twice makes the phone's peer connection fail (its
                    // signalling state is already stable) and it stops the webcam.
                    proto::OfferKind::Repeat => {
                        println!("the phone re-sent its offer (camera switch?); keeping the session");
                        return Flow::Continue;
                    }
                    proto::OfferKind::Renegotiation => {
                        println!("the phone renegotiated; answering on the same connection");
                        if let Some(rtc) = self.rtc.clone()
                            && let Err(e) = rtc.answer(&sdp)
                        {
                            eprintln!("renegotiation failed: {e:#}");
                            return self.finish("WebRTC renegotiation failed", true, 1);
                        }
                        self.offer_origin = origin;
                        return Flow::Continue;
                    }
                    proto::OfferKind::NewSession => {}
                }
                if let Some(old) = self.rtc.take() {
                    println!("the phone started a new WebRTC session");
                    old.close();
                }
                match Rtc::new(
                    self.d.clone(),
                    self.out.clone(),
                    self.size,
                    ip,
                    self.quality,
                    self.preview.clone(),
                )
                .and_then(|rtc| {
                    rtc.answer(&sdp)?;
                    Ok(rtc)
                }) {
                    Ok(rtc) => {
                        for (m, c) in self.early_remote.drain(..) {
                            rtc.add_remote_candidate(m, &c);
                        }
                        self.rtc = Some(rtc);
                        self.offer_origin = origin;
                        self.enter(Phase::Streaming);
                    }
                    Err(e) => {
                        eprintln!("WebRTC setup failed: {e:#}");
                        return self.finish("WebRTC setup failed", true, 1);
                    }
                }
            }
            Phone::Start { offer_sdp: None, .. } => {
                eprintln!("the phone started without a WebRTC offer (legacy SRTP mode is not supported)");
                return self.finish("no WebRTC offer", true, 1);
            }
            Phone::Candidate { session_id, mline, candidate, .. } => {
                match &self.rtc {
                    Some(rtc) => {
                        if let Some(sid) = session_id {
                            rtc.st.lock().unwrap().session_id = sid;
                        }
                        rtc.add_remote_candidate(mline, &candidate);
                    }
                    None => self.early_remote.push((mline, candidate)),
                }
            }
            Phone::Heartbeat => {}
            Phone::CameraState(v) => {
                println!("{}", proto::describe_camera_state(&v));
                if let Some(info) = proto::parse_camera_state(&v) {
                    self.live.camera_id = info.camera_id;
                    self.live.torch_on = info.torch_on;
                    self.live.zoom = info.zoom;
                    self.live.zoom_max = info.zoom_max;
                    self.live.write();
                }
            }
            Phone::Stop => return self.finish("the phone stopped the webcam", false, 0),
            Phone::Error { code, about_cmd } => {
                let text = proto::error_text(code);
                eprintln!("phone error {code} (about cmd {about_cmd}): {text}");
                self.live.error = Some(text.to_owned());
                return self.finish("phone refused", false, 1);
            }
            Phone::Other(cmd) => println!("phone svc 3 cmd {cmd} (unhandled)"),
        }
        Flow::Continue
    }

    fn tick(&mut self) -> Flow {
        if self.phase != Phase::Requested && self.last_heartbeat.elapsed() >= HEARTBEAT_EVERY {
            self.last_heartbeat = Instant::now();
            self.d.send(proto::heartbeat());
        }
        match self.phase {
            Phase::Requested if self.since.elapsed() > START_TIMEOUT => {
                eprintln!("the phone did not accept within 60 s (if its screen is locked, it asks for confirmation there)");
                return self.finish("no answer", true, 1);
            }
            Phase::Starting if self.since.elapsed() > START_TIMEOUT => {
                eprintln!("the phone did not start streaming within 60 s");
                return self.finish("no stream", true, 1);
            }
            _ => {}
        }
        if let Some(rtc) = self.rtc.clone() {
            if let Some(err) = rtc.bus_error() {
                // Video sinks report the user closing their window as an error; it is a stop.
                if err.contains("window was closed") {
                    return self.finish("the window was closed", true, 0);
                }
                eprintln!("pipeline error: {err}");
                return self.finish("pipeline error", true, 1);
            }
            if rtc.ice_down_for().is_some_and(|d| d > ICE_GRACE) {
                return self.finish("the WebRTC connection dropped", true, 1);
            }
            if self.last_stats.elapsed() >= STATS_EVERY {
                let elapsed = self.last_stats.elapsed().as_secs_f64();
                let (total, fps, size) = rtc.stats.metrics(elapsed);
                println!("frames: {total} total, {fps:.1} fps, decoded size {size}");
                self.live.fps = fps;
                self.live.size = size;
                self.live.write();
                self.last_stats = Instant::now();
            }
        }
        Flow::Continue
    }

    fn finish(&mut self, why: &str, tell_phone: bool, code: i32) -> Flow {
        println!("stopping: {why}");
        if tell_phone {
            self.d.send(proto::stop());
        }
        if let Some(rtc) = self.rtc.take() {
            println!("{}", rtc.stats.line(self.last_stats.elapsed().as_secs_f64().max(0.001)));
            rtc.close();
        }
        self.live.running = false;
        self.live.phase = "stopped".into();
        self.live.fps = 0.0;
        if code != 0 && self.live.error.is_none() {
            self.live.error = Some(why.to_owned());
        }
        self.live.write();
        if let Some(preview) = self.preview.take() {
            preview.shutdown();
        }
        Flow::Done(code)
    }
}

fn run_session(answer_phone: bool, out: Output, size: (i32, i32), quality: proto::Quality, want_preview: bool) -> Result<i32> {
    let Some(_lock) = try_lock()? else {
        if answer_phone {
            println!("a webcam session is already running; it answers the phone");
            return Ok(0);
        }
        bail!("a webcam session is already running (pid {:?}); stop it with --stop", running_pid());
    };
    gst::init()?;
    let preview = if want_preview || out == Output::Preview {
        Some(PreviewServer::start()?)
    } else {
        None
    };
    for e in ["webrtcbin", "rtph264depay", "h264parse", "videoconvert", "videoscale", "videorate"] {
        if gst::ElementFactory::find(e).is_none() {
            if answer_phone && let Ok(d) = Daemon::connect() {
                d.send(proto::error(proto::ERR_NO_DRIVER));
            }
            if let Some(p) = &preview {
                p.shutdown();
            }
            bail!("GStreamer element {e} is missing (install gst-plugins-good/bad)");
        }
    }
    if preview.is_some() && gst::ElementFactory::find("jpegenc").is_none() {
        if let Some(p) = &preview {
            p.shutdown();
        }
        bail!("GStreamer element jpegenc is missing (install gst-plugins-good)");
    }
    let d = Daemon::connect()?;
    let (tx, rx) = mpsc::channel();
    watch(tx)?;
    // SAFETY: the handler only stores to an atomic.
    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_signal as *const () as libc::sighandler_t);
    }
    println!("output: {}{}", out.describe(), if preview.is_some() && out != Output::Preview { " + in-app preview" } else { "" });
    if out == Output::PipeWire {
        println!("(no v4l2loopback device; run with --check for the setup commands)");
    }
    let mut s = if answer_phone {
        println!("answering the phone's webcam request");
        d.send(proto::handshake_reply());
        Session::new(d, out, size, Phase::Starting, quality, preview)
    } else {
        println!("asking the phone to start its camera");
        d.send(proto::pc_request());
        Session::new(d, out, size, Phase::Requested, quality, preview)
    };
    loop {
        let flow = if STOP.load(Ordering::SeqCst) {
            s.finish("interrupted", true, 0)
        } else {
            Flow::Continue
        };
        if let Flow::Done(code) = flow {
            std::thread::sleep(Duration::from_millis(200));
            return Ok(code);
        }
        let flow = match rx.recv_timeout(Duration::from_millis(200)) {
            Ok(Ev::Phone(data)) => match proto::parse(&data) {
                Some(m) => s.on_phone(m),
                None => Flow::Continue,
            },
            Ok(Ev::DaemonGone) => s.finish("smartconnectd closed the connection", false, 1),
            Err(mpsc::RecvTimeoutError::Timeout) => Flow::Continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => s.finish("watch ended", false, 1),
        };
        if let Flow::Done(code) = flow {
            // Let the daemon forward a final cmd 2 before the socket closes.
            std::thread::sleep(Duration::from_millis(200));
            return Ok(code);
        }
        if let Flow::Done(code) = s.tick() {
            std::thread::sleep(Duration::from_millis(200));
            return Ok(code);
        }
    }
}

fn test_pattern(out: Output, size: (i32, i32), secs: u64, want_preview: bool) -> Result<i32> {
    gst::init()?;
    let preview = if want_preview || out == Output::Preview {
        Some(PreviewServer::start()?)
    } else {
        None
    };
    println!("test pattern → {} for {secs} s", out.describe());
    let desc = format!(
        "videotestsrc is-live=true pattern=smpte ! video/x-raw,width=1280,height=720,framerate=30/1 ! identity name=dec ! {}",
        output_chain(&out, size, preview.is_some())?
    );
    let pipeline = gst::parse::launch(&desc)?.downcast::<gst::Pipeline>().map_err(|_| anyhow!("not a pipeline"))?;
    configure_sink(pipeline.upcast_ref(), &out);
    attach_preview_sink(pipeline.upcast_ref(), preview.as_ref());
    let stats = Arc::new(Stats::default());
    stats.watch(&pipeline.by_name("dec").context("no identity")?.static_pad("src").context("no pad")?);
    pipeline.set_state(gst::State::Playing)?;
    let bus = pipeline.bus().context("no bus")?;
    let start = Instant::now();
    let mut last = Instant::now();
    let mut code = 0;
    while start.elapsed() < Duration::from_secs(secs) {
        if let Some(msg) = bus.timed_pop_filtered(gst::ClockTime::from_mseconds(200), &[gst::MessageType::Error])
            && let gst::MessageView::Error(e) = msg.view()
        {
            eprintln!("pipeline error: {} ({:?})", e.error(), e.debug());
            code = 1;
            break;
        }
        if last.elapsed() >= STATS_EVERY {
            println!("{}", stats.line(last.elapsed().as_secs_f64()));
            last = Instant::now();
        }
    }
    println!("{}", stats.line(last.elapsed().as_secs_f64().max(0.001)));
    pipeline.set_state(gst::State::Null)?;
    stop_camera_feed();
    if let Some(p) = preview {
        p.shutdown();
    }
    Ok(code)
}

fn check(out: &Output) -> i32 {
    println!("frames would go to: {}", out.describe());
    let devices = output::loopback_devices();
    if cfg!(target_os = "macos") {
        let helper = mac_helper_binary();
        let found = helper.is_file() || helper.components().count() == 1;
        println!("  camera feed: {} ({})", helper.display(), if found { "ok" } else { "MISSING" });
        println!("  the camera is the OBS Virtual Camera: OBS must be installed (not running) and its");
        println!("  virtual camera started once so macOS enabled the extension");
    } else if devices.is_empty() {
        println!("\n{}", output::SETUP_HINT);
    } else {
        for (dev, label) in devices {
            println!("  v4l2loopback device: {} \"{label}\"", dev.display());
        }
    }
    if gst::init().is_ok() {
        let decoder = pick_decoder();
        let sinks: &[&str] = if cfg!(target_os = "macos") { &[window_sink()] } else { &["v4l2sink", "pipewiresink"] };
        let common = ["webrtcbin", "nicesrc", "rtph264depay", "h264parse", decoder.as_str()];
        for e in common.iter().chain(sinks) {
            println!("  {e:<14} {}", if gst::ElementFactory::find(e).is_some() { "ok" } else { "MISSING" });
        }
    }
    match running_pid() {
        Some(pid) => println!("a session is running (pid {pid})"),
        None => println!("no session running"),
    }
    0
}

fn stop_running() -> Result<i32> {
    let Some(pid) = running_pid() else {
        // Nothing local is running; still tell the phone, in case it kept streaming.
        let reply = send_once(proto::stop())?;
        println!("no webcam session running here; sent stop to the phone: {reply}");
        return Ok(0);
    };
    // SAFETY: kill(2) on the pid recorded by the running instance.
    unsafe { libc::kill(pid, libc::SIGTERM) };
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if running_pid().is_none() {
            println!("stopped (pid {pid})");
            return Ok(0);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    bail!("pid {pid} did not stop within 5 s")
}

/// `quality` from `$XDG_CONFIG_HOME/smartconnect-linux/webcam.json` (shared with the GUI and the
/// Noctalia plugin), so sessions the daemon starts from the phone's tile use it too.
/// On macOS the file is `~/Library/Application Support/SmartConnect/webcam.json`.
fn configured_quality() -> Option<proto::Quality> {
    #[cfg(target_os = "macos")]
    let path = state_dir().join("webcam.json");
    #[cfg(not(target_os = "macos"))]
    let path = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))?
        .join("smartconnect-linux")
        .join("webcam.json");
    let text = std::fs::read_to_string(path).ok()?;
    let v: Value = serde_json::from_str(&text).ok()?;
    proto::Quality::parse(v.get("quality")?.as_str()?)
}

fn parse_size(s: &str) -> Result<(i32, i32)> {
    let (w, h) = s.split_once('x').context("--size needs WxH")?;
    Ok((w.parse()?, h.parse()?))
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    /// GStreamer ≥ 1.22: runs `main_func` on a secondary thread while the main thread runs the
    /// Cocoa event loop, which macOS video sinks need to open their window.
    fn gst_macos_main(
        main_func: extern "C" fn(libc::c_int, *mut *mut libc::c_char, *mut libc::c_void) -> libc::c_int,
        argc: libc::c_int,
        argv: *mut *mut libc::c_char,
        user_data: *mut libc::c_void,
    ) -> libc::c_int;
}

#[cfg(target_os = "macos")]
extern "C" fn macos_main(_: libc::c_int, _: *mut *mut libc::c_char, _: *mut libc::c_void) -> libc::c_int {
    match run() {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("Error: {e:?}");
            1
        }
    }
}

#[cfg(target_os = "macos")]
fn main() {
    // SAFETY: argv is unused by `macos_main`; GStreamer only forwards it.
    let code = unsafe { gst_macos_main(macos_main, 0, std::ptr::null_mut(), std::ptr::null_mut()) };
    std::process::exit(code);
}

#[cfg(not(target_os = "macos"))]
fn main() -> Result<()> {
    run()
}

fn run() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut mode = "--start".to_owned();
    let mut kind = std::env::var("SMARTCONNECT_WEBCAM_OUTPUT").unwrap_or_else(|_| "auto".into());
    let mut device = std::env::var_os("SMARTCONNECT_WEBCAM_DEVICE").map(PathBuf::from);
    let mut size = (1280, 720);
    let mut number: Option<i64> = None;
    let mut quality = configured_quality().unwrap_or(proto::Quality::Max);
    let mut preview = false;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--output" => kind = it.next().context("--output needs a value")?.clone(),
            "--preview" => preview = true,
            "--device" => device = Some(PathBuf::from(it.next().context("--device needs a path")?)),
            "--size" => size = parse_size(it.next().context("--size needs WxH")?)?,
            "--quality" => {
                let q = it.next().context("--quality needs low|medium|high|max")?;
                quality = proto::Quality::parse(q).with_context(|| format!("unknown quality {q:?}: use low|medium|high|max"))?;
            }
            "-h" | "--help" => {
                println!("{USAGE}");
                return Ok(());
            }
            m if m.starts_with("--") => mode = m.to_owned(),
            n => number = Some(n.parse().with_context(|| format!("unexpected argument {n:?}\n{USAGE}"))?),
        }
    }
    let code = match mode.as_str() {
        "--start" | "--answer" => {
            let mut out = output::choose(&kind, device.as_deref())?;
            if mode == "--answer" && kind == "auto" && cfg!(target_os = "macos") {
                // Default to in-app preview on macOS when answering the phone's tile so it works
                // even without OBS Virtual Camera installed.
                out = Output::Preview;
                preview = true;
            }
            run_session(mode == "--answer", out, size, quality, preview)?
        }
        "--stop" => stop_running()?,
        "--check" => check(&output::choose(&kind, device.as_deref())?),
        "--test-pattern" => test_pattern(output::choose(&kind, device.as_deref())?, size, number.unwrap_or(10).max(1) as u64, preview)?,
        "--switch-camera" | "--torch" | "--cameras" | "--zoom" => {
            let msg = match mode.as_str() {
                "--switch-camera" => proto::camera_command(proto::CMD_SWITCH_CAMERA, None),
                "--torch" => proto::camera_command(proto::CMD_TOGGLE_TORCH, None),
                "--cameras" => proto::camera_command(proto::CMD_QUERY_CAMERAS, None),
                _ => proto::camera_command(proto::CMD_ZOOM, Some(json!({ "state": number.context("--zoom needs a level")? }))),
            };
            println!("{}", send_once(msg)?);
            0
        }
        other => bail!("unknown option {other}\n{USAGE}"),
    };
    std::process::exit(code);
}
