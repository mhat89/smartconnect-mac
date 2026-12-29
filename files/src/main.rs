//! `smartconnect-files` CLI: mount phone storage, list phone files, serve local folder to phone.

use smartconnect_files::{cert, handshake, mount, nfs, platform, responder, server};

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use std::path::{Path, PathBuf};
use tokio::signal;

use cert::NfsIdentity;
use handshake::do_handshake;
use mount::mount_phone;

#[derive(Parser, Debug)]
#[command(name = "smartconnect-files", version, about = "Phone storage mount and file sharing")]
struct Cli {
    #[command(subcommand)]
    command: Commands,

    /// State directory (default: the daemon's state dir)
    #[arg(long, global = true)]
    state_dir: Option<PathBuf>,

    /// Enable debug logging
    #[arg(long, global = true)]
    debug: bool,
}

#[derive(Subcommand, Debug)]
enum Commands {
    /// Mount phone storage as read-only FUSE filesystem
    Mount {
        /// Base volume name, mounted at /Volumes/<name> (default: Phone). Every export the phone
        /// advertises is mounted; the built-in storage keeps this name, an SD card gets a suffix.
        #[arg(long, default_value = "Phone")]
        volname: String,

        /// Mount this single phone-side export only (default: probe MOUNT EXPORT and mount them all)
        #[arg(long)]
        export: Option<String>,

        /// Phone IP address (skip handshake, for testing)
        #[arg(long)]
        ip: Option<String>,

        /// Phone mount port (skip handshake, for testing)
        #[arg(long)]
        mount_port: Option<u16>,

        /// Phone NFS port (skip handshake, for testing)
        #[arg(long)]
        nfs_port: Option<u16>,

        /// Phone cert fingerprint (skip handshake, for testing)
        #[arg(long)]
        fp: Option<String>,
    },

    /// List phone storage root (handshake only, no mount)
    List {
        /// Phone IP address (skip handshake, for testing)
        #[arg(long)]
        ip: Option<String>,

        /// Phone mount port (skip handshake, for testing)
        #[arg(long)]
        mount_port: Option<u16>,

        /// Phone NFS port (skip handshake, for testing)
        #[arg(long)]
        nfs_port: Option<u16>,

        /// Phone cert fingerprint (skip handshake, for testing)
        #[arg(long)]
        fp: Option<String>,
    },

    /// Probe whether the phone accepts NFS writes (CREATE + WRITE) — read-only export check
    Probe {
        /// Directory relative to the export root to place the probe file (default: Download)
        #[arg(long, default_value = "Download")]
        dir: String,

        /// Export to probe (default: the handshake's path)
        #[arg(long)]
        export: Option<String>,

        /// Keep the probe file on the phone instead of deleting it afterwards
        #[arg(long)]
        keep: bool,

        /// Phone IP address (skip handshake, for testing)
        #[arg(long)]
        ip: Option<String>,

        /// Phone mount port (skip handshake, for testing)
        #[arg(long)]
        mount_port: Option<u16>,

        /// Phone NFS port (skip handshake, for testing)
        #[arg(long)]
        nfs_port: Option<u16>,

        /// Phone cert fingerprint (skip handshake, for testing)
        #[arg(long)]
        fp: Option<String>,
    },

    /// Serve a local folder to the phone (phone mounts us)
    Serve {
        /// Directory to share (default: home directory)
        #[arg(long, default_value = "~")]
        sharedir: PathBuf,

        /// Share label (default: PhoneShare)
        #[arg(long, default_value = "PhoneShare")]
        label: String,

        /// Port to listen on (default: 2049)
        #[arg(long, default_value = "2049")]
        port: u16,

        /// Bind IP address (default: auto-detect LAN IP)
        #[arg(long)]
        ip: Option<String>,

        /// Also show hidden (dot) entries to the phone
        #[arg(long)]
        include_hidden: bool,

        /// Refuse deletes from the phone (fully read-only share)
        #[arg(long)]
        read_only: bool,
    },

    /// Print our TLS certificate fingerprint
    Fingerprint,
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();

    // Initialize logging
    let filter = if cli.debug {
        "smartconnect_files=debug,smartconnect_fex=debug,fuser=debug"
    } else {
        "smartconnect_files=info,smartconnect_fex=info"
    };
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_target(false)
        .init();

    // Resolve state directory. The default is the daemon's, so `mount` uses the same NFS identity
    // (and handshake goes through the daemon's control socket) as `smartconnectd`.
    let state_dir = cli.state_dir.unwrap_or_else(platform::state_dir);

    // Load or create our identity
    let identity = NfsIdentity::load_or_create(&state_dir)
        .context("load or create NFS identity")?;

    match cli.command {
        Commands::Mount {
            volname,
            export,
            ip,
            mount_port,
            nfs_port,
            fp,
        } => {
            let (phone_ip, mount_port, nfs_port, phone_fp, handshake_path) = if let (Some(ip), Some(mount_port), Some(nfs_port), Some(fp)) = (ip, mount_port, nfs_port, fp) {
                // Offline mode: use provided params
                (ip, mount_port, nfs_port, fp, "/sdcard".to_string())
            } else {
                // Online mode: do handshake via daemon
                do_handshake(&identity, 0, 24, &state_dir).await.context("handshake")?
            };

            // Which exports to mount: an explicit one, else every export the phone advertises
            // (built-in storage AND SD card), else the handshake path as a last resort.
            let exports: Vec<String> = match export {
                Some(path) => vec![path],
                None => match tokio::time::timeout(
                    std::time::Duration::from_secs(5),
                    nfs::list_exports(identity.clone(), &phone_ip, mount_port, phone_fp.clone()),
                )
                .await
                {
                    Ok(Ok(list)) if !list.is_empty() => {
                        println!("Phone advertises {} export(s): {}", list.len(), list.join(", "));
                        list
                    }
                    Ok(Ok(_)) => {
                        println!("Phone advertises no exports; using handshake path {handshake_path}");
                        vec![handshake_path]
                    }
                    Ok(Err(e)) => {
                        println!("MOUNT EXPORT probe failed ({e:#}); using handshake path {handshake_path}");
                        vec![handshake_path]
                    }
                    Err(_) => {
                        println!("MOUNT EXPORT probe timed out; using handshake path {handshake_path}");
                        vec![handshake_path]
                    }
                },
            };

            let names = volume_names(&volname, &exports);
            let mounts: Vec<(String, String, PathBuf)> = exports
                .into_iter()
                .zip(names)
                .map(|(exp, name)| {
                    let mountpoint = PathBuf::from("/Volumes").join(&name);
                    (exp, name, mountpoint)
                })
                .collect();

            // Clear any stale mounts left behind by a previous run.
            for (_, _, mountpoint) in &mounts {
                clear_stale_mount(mountpoint).await;
            }

            println!("Phone IP: {}  mount port: {}  NFS port: {}", phone_ip, mount_port, nfs_port);
            for (exp, name, mountpoint) in &mounts {
                println!("  {exp}  ->  {}  (volume name {name:?})", mountpoint.display());
            }

            // Let the daemon (and the app) see which volumes this run mounted.
            let manifest = manifest_path();
            let volumes: Vec<String> = mounts.iter().map(|(_, _, p)| p.display().to_string()).collect();
            let _ = std::fs::write(&manifest, serde_json::json!({ "volumes": volumes }).to_string());

            // Handle SIGINT and SIGTERM for clean unmount of every volume.
            // The daemon sends SIGTERM on unmount/shutdown, so handling only SIGINT
            // left stale FSKit mounts behind under /Volumes.
            let mountpoints: Vec<PathBuf> = mounts.iter().map(|(_, _, p)| p.clone()).collect();
            tokio::spawn(async move {
                #[cfg(unix)]
                {
                    use tokio::signal::unix::{SignalKind, signal as unix_signal};
                    let mut sigterm = unix_signal(SignalKind::terminate()).ok();
                    tokio::select! {
                        _ = signal::ctrl_c() => {}
                        _ = async {
                            if let Some(ref mut s) = sigterm {
                                s.recv().await;
                            } else {
                                std::future::pending::<()>().await;
                            }
                        } => {}
                    }
                }
                #[cfg(not(unix))]
                {
                    let _ = signal::ctrl_c().await;
                }
                println!("\nUnmounting...");
                for mountpoint in &mountpoints {
                    let _ = unmount(mountpoint).await;
                }
                let _ = std::fs::remove_file(manifest_path());
                std::process::exit(0);
            });

            // Mount every export in parallel; each blocks until its volume is unmounted.
            let mut tasks = tokio::task::JoinSet::new();
            for (export_path, name, _mountpoint) in mounts {
                let identity = identity.clone();
                let phone_ip = phone_ip.clone();
                let phone_fp = phone_fp.clone();
                tasks.spawn(async move {
                    mount_phone(identity, phone_ip, mount_port, nfs_port, phone_fp, export_path, &name).await
                });
            }
            while let Some(res) = tasks.join_next().await {
                match res {
                    Ok(Ok(())) => {}
                    Ok(Err(e)) => eprintln!("mount ended with an error: {e:#}"),
                    Err(e) => eprintln!("mount task failed: {e}"),
                }
            }
            let _ = std::fs::remove_file(manifest_path());
        }

        Commands::List {
            ip,
            mount_port,
            nfs_port,
            fp,
        } => {
            let (phone_ip, mount_port, nfs_port, phone_fp, export_path) = if let (Some(ip), Some(mount_port), Some(nfs_port), Some(fp)) = (ip, mount_port, nfs_port, fp) {
                (ip, mount_port, nfs_port, fp, "/sdcard".to_string())
            } else {
                do_handshake(&identity, 0, 24, &state_dir).await.context("handshake")?
            };

            println!("Phone storage info:");
            println!("  Phone IP: {}", phone_ip);
            println!("  Mount port: {}", mount_port);
            println!("  NFS port: {}", nfs_port);
            println!("  Handshake export path: {}", export_path);
            println!("  Phone cert fingerprint: {}", phone_fp);
            match nfs::list_exports(identity, &phone_ip, mount_port, phone_fp).await {
                Ok(list) => println!("  Exports: {}", if list.is_empty() { "(none)".to_string() } else { list.join(", ") }),
                Err(e) => println!("  Exports: probe failed ({e:#})"),
            }
        }

        Commands::Probe {
            dir,
            export,
            keep,
            ip,
            mount_port,
            nfs_port,
            fp,
        } => {
            let (phone_ip, mount_port, nfs_port, phone_fp, handshake_path) = if let (Some(ip), Some(mount_port), Some(nfs_port), Some(fp)) = (ip, mount_port, nfs_port, fp) {
                (ip, mount_port, nfs_port, fp, "/sdcard".to_string())
            } else {
                do_handshake(&identity, 0, 24, &state_dir).await.context("handshake")?
            };
            let export = export.unwrap_or(handshake_path);

            println!("Probing writable NFS access on {phone_ip} ...\n");
            let report = nfs::probe_write(identity, &phone_ip, mount_port, nfs_port, phone_fp, &export, &dir, keep)
                .await
                .context("write probe")?;
            println!("{report}");
        }

        Commands::Serve {
            sharedir,
            label,
            port,
            ip,
            include_hidden,
            read_only,
        } => {
            let sharedir = expand_tilde(&sharedir);
            std::fs::create_dir_all(&sharedir)
                .with_context(|| format!("creating the shared dir {}", sharedir.display()))?;
            let label = if label.starts_with('/') {
                label
            } else {
                format!("/{}", label.trim_start_matches('/'))
            };
            serve_files(identity, state_dir.clone(), ServeOptions {
                share: sharedir,
                label,
                port,
                ip_override: ip,
                include_hidden,
                allow_delete: !read_only,
            })
            .await?;
        }

        Commands::Fingerprint => {
            println!("{}", identity.fingerprint);
        }
    }

    Ok(())
}

/// What `serve` shares and how (from its command-line flags).
struct ServeOptions {
    share: PathBuf,
    label: String,
    port: u16,
    ip_override: Option<String>,
    include_hidden: bool,
    allow_delete: bool,
}

/// Runs the PC→phone NFS-over-TLS server plus the handshake responder until Ctrl-C/SIGTERM
/// (or a fatal error from either half). Mirrors upstream smartconnect-linux's `serve`.
async fn serve_files(id: NfsIdentity, state_dir: PathBuf, opts: ServeOptions) -> Result<()> {
    let ServeOptions { share, label, port, ip_override, include_hidden, allow_delete } = opts;
    let _ = rustls::crypto::ring::default_provider().install_default();

    let pinned = server::new_pinned();
    let (listener, actual_port) = server::bind(port).await?;
    let ip = responder::resolve_ip(ip_override).await?;
    let srv = server::NfsServer::new(&id, share, label.clone(), pinned.clone(), include_hidden, allow_delete)
        .context("building the NFS-over-TLS server")?;
    let params = responder::ReplyParams { our_fp: id.fingerprint.clone(), ip, port: actual_port, label };

    let mut serve_task = tokio::spawn(srv.serve(listener));
    let mut responder_task = tokio::spawn(async move { responder::run(params, pinned, &state_dir).await });
    responder::announce_tile(true).await;
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .context("installing the SIGTERM handler")?;

    let result = tokio::select! {
        _ = signal::ctrl_c() => {
            tracing::info!("received Ctrl-C, shutting down the file share");
            Ok(())
        }
        _ = term.recv() => {
            tracing::info!("received SIGTERM, shutting down the file share");
            Ok(())
        }
        r = &mut serve_task => r.context("the NFS server task panicked")?,
        r = &mut responder_task => r.context("the handshake responder task panicked")?,
    };
    responder::announce_tile(false).await;
    result
}

/// Where the daemon looks to see which volumes a `mount` run created (`$TMPDIR/smartconnect`).
fn manifest_path() -> PathBuf {
    platform::runtime_dir().join("files-mounts.json")
}

/// Volume names for the exports: the built-in storage keeps the base name, each extra export
/// (e.g. the SD card) gets a suffix so Finder shows them as separate volumes.
fn volume_names(base: &str, exports: &[String]) -> Vec<String> {
    let base = sanitize_volume(base);
    if exports.len() <= 1 {
        return exports.iter().map(|_| base.clone()).collect();
    }
    let primary = exports.iter().position(|e| is_primary_export(e)).unwrap_or(0);
    exports
        .iter()
        .enumerate()
        .map(|(i, e)| if i == primary { base.clone() } else { format!("{base} {}", suffix_for(e)) })
        .collect()
}

fn is_primary_export(export: &str) -> bool {
    let l = export.to_ascii_lowercase();
    l.contains("sdcard") || l.contains("emulated/0")
}

/// A short, path-safe suffix for a secondary export: its last path component, or "SD" when that
/// is empty or purely numeric (an SD card's mount point is often a UUID or a bare index).
fn suffix_for(export: &str) -> String {
    let last = export.trim_end_matches('/').rsplit('/').next().unwrap_or("");
    let sanitized = sanitize_volume(last).replace(' ', "-");
    if sanitized.is_empty() || sanitized.chars().all(|c| c.is_ascii_digit()) {
        "SD".to_string()
    } else {
        sanitized
    }
}

/// Make a string safe to use as a `/Volumes/<name>` directory name and macFUSE option value.
fn sanitize_volume(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .map(|c| if matches!(c, '/' | ':' | '\0' | ',') { '-' } else { c })
        .collect();
    let cleaned = cleaned.trim().to_string();
    if cleaned.is_empty() { "Phone".to_string() } else { cleaned }
}

fn expand_tilde(path: &Path) -> PathBuf {
    let path_str = path.to_string_lossy();
    if path_str.starts_with("~/") {
        if let Some(home) = dirs::home_dir() {
            return home.join(&path_str[2..]);
        }
    }
    path.to_path_buf()
}

async fn clear_stale_mount(mountpoint: &Path) {
    // Try diskutil first (macOS-native, works with NFS mounts), then fall back to umount.
    let diskutil = tokio::process::Command::new("diskutil")
        .args(["unmount", "force"])
        .arg(mountpoint)
        .output()
        .await;
    if diskutil.map(|o| o.status.success()).unwrap_or(false) {
        println!("Cleared stale mount at {}", mountpoint.display());
        return;
    }
    let _ = tokio::process::Command::new("umount")
        .arg("-f")
        .arg(mountpoint)
        .output()
        .await;
}

async fn unmount(mountpoint: &Path) -> Result<()> {
    // diskutil unmount is the macOS-native way; it handles NFS mounts cleanly.
    let out = tokio::process::Command::new("diskutil")
        .arg("unmount")
        .arg("force")
        .arg(mountpoint)
        .output()
        .await;
    if let Ok(o) = out {
        if o.status.success() {
            return Ok(());
        }
        tracing::debug!("diskutil unmount force: {}", String::from_utf8_lossy(&o.stderr));
    }
    // Fall back to umount -f
    let output = tokio::process::Command::new("umount")
        .args(["-f", mountpoint.to_str().unwrap_or("")])
        .output()
        .await
        .context("run umount -f")?;
    if !output.status.success() {
        anyhow::bail!("unmount failed: {}", String::from_utf8_lossy(&output.stderr));
    }
    Ok(())
}