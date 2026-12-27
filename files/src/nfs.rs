use anyhow::{Context, Result};
use nfs3_client::{MountClient, Nfs3Client, tokio::TokioIo};
use nfs3_types::mount::dirpath;
use nfs3_types::nfs3::{fattr3, entryplus3, READDIRPLUS3args, READ3args, LOOKUP3args, GETATTR3args, CREATE3args, WRITE3args, SETATTR3args, REMOVE3args, MKDIR3args, RMDIR3args, RENAME3args, FSSTAT3args, COMMIT3args, createhow3, sattr3, set_atime, set_mtime, nfstime3, stable_how, cookie3, cookieverf3, nfs_fh3, diropargs3, Nfs3Result, Nfs3Option};
use nfs3_types::xdr_codec::Opaque;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Instant;
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;

use crate::tls::make_client_config;
use crate::cert::NfsIdentity;

/// NFS connection to the phone (or PC when serving).
pub struct NfsConnection {
    pub mount_client: MountClient<TokioIo<TlsStream<TcpStream>>>,
    pub nfs_client: Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    pub root_fh: Vec<u8>,
}

/// Largest single NFS READ/WRITE the phone's server will accept.
///
/// The phone resets the connection on a single request near 1 MiB (measured: 512 KiB is
/// served, 1 MiB drops the link), and a dropped link costs a reconnect that can exceed 10 s
/// because the phone has to be woken over Bluetooth. FUSE can hand the filesystem a larger
/// request than this, so reads and writes are split here as the last line of defence.
pub const MAX_IO: usize = 256 * 1024;

/// Upper bound on one NFS RPC reply. A stalled reply (the phone's File Station going
/// quiet under a sustained write) must not hold the single-flight connection — and the
/// FUSE request behind it — forever: the kernel FSKit layer eventually gives up on the
/// session, leaving a phantom mount that answers ENXIO to everything ("the device
/// disappeared" in Finder) until the process is restarted. On expiry the caller drops
/// the connection (see `call_failed` in mount.rs, which treats a timeout as a dropped
/// link), so the mount stays alive and the next operation redials.
pub const RPC_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(15);

/// `COMMIT` flushes everything written UNSTABLE so far, which can take the phone a few
/// seconds on a large backlog, so it gets a longer bound than a single READ/WRITE.
pub const COMMIT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

async fn rpc<T, E, F>(bound: std::time::Duration, what: &str, fut: F) -> Result<T>
where
    E: std::error::Error + Send + Sync + 'static,
    F: std::future::Future<Output = std::result::Result<T, E>>,
{
    tokio::time::timeout(bound, fut)
        .await
        .map_err(|e| anyhow::Error::new(e).context(format!("{what} timed out after {}s", bound.as_secs())))?
        .map_err(anyhow::Error::from)
}

/// List the NFS exports the phone's File Station advertises (MOUNT `EXPORT`).
///
/// The phone exports its built-in storage (`/sdcard`) and, when one is present, the SD card as a
/// second export. Callers mount every entry so both partitions show up in Finder instead of the
/// single hard-coded `/sdcard`.
pub async fn list_exports(
    identity: NfsIdentity,
    phone_ip: &str,
    mount_port: u16,
    phone_fingerprint: String,
) -> Result<Vec<String>> {
    let (our_certs, our_key) = identity.into_rustls_parts()?;
    let config = make_client_config(our_certs, our_key, phone_fingerprint)?;
    let connector = TlsConnector::from(Arc::new(config));

    let mount_addr: SocketAddr = format!("{}:{}", phone_ip, mount_port).parse()?;
    tracing::debug!(%mount_addr, "connecting to mount port (export probe)");
    let mount_tcp = TcpStream::connect(mount_addr).await.context("connect mount port")?;
    let _ = mount_tcp.set_nodelay(true);
    let mount_tls = connector.connect("phone".try_into().unwrap(), mount_tcp).await.context("TLS handshake mount")?;

    let mut mount_client = MountClient::new(TokioIo::new(mount_tls));
    let exports = mount_client.export().await.context("MOUNT EXPORT")?;

    let mut paths: Vec<String> = exports
        .0
        .into_iter()
        .map(|node| String::from_utf8_lossy(&node.ex_dir.0.0).trim_end_matches('/').to_string())
        .filter(|p| !p.is_empty())
        .collect();
    paths.sort();
    paths.dedup();
    Ok(paths)
}

/// Establish NFSv3 connection over mutual TLS to the phone's File Station.
pub async fn connect_to_phone(
    identity: NfsIdentity,
    phone_ip: &str,
    mount_port: u16,
    nfs_port: u16,
    phone_fingerprint: String,
    export_path: &str,
) -> Result<NfsConnection> {
    let (our_certs, our_key) = identity.into_rustls_parts()?;
    let config = make_client_config(our_certs, our_key, phone_fingerprint)?;
    let connector = TlsConnector::from(Arc::new(config));

    // Connect to mount port first
    let mount_addr: SocketAddr = format!("{}:{}", phone_ip, mount_port).parse()?;
    tracing::debug!(%mount_addr, "connecting to mount port");
    let mount_tcp = TcpStream::connect(mount_addr).await.context("connect mount port")?;
    let _ = mount_tcp.set_nodelay(true);
    let mount_tls = connector.connect("phone".try_into().unwrap(), mount_tcp).await.context("TLS handshake mount")?;
    let mount_io = TokioIo::new(mount_tls);

    let mut mount_client = MountClient::new(mount_io);

    // MNT the requested export.
    let dirpath_val = dirpath(Opaque::owned(export_path.as_bytes().to_vec()));
    let root_fh_result = mount_client
        .mnt(dirpath_val)
        .await
        .with_context(|| format!("MOUNT {export_path}"))?;

    // Connect to NFS port
    let nfs_addr: SocketAddr = format!("{}:{}", phone_ip, nfs_port).parse()?;
    tracing::debug!(%nfs_addr, "connecting to NFS port");
    let nfs_tcp = TcpStream::connect(nfs_addr).await.context("connect NFS port")?;
    let _ = nfs_tcp.set_nodelay(true);
    let nfs_tls = connector.connect("phone".try_into().unwrap(), nfs_tcp).await.context("TLS handshake NFS")?;
    let nfs_io = TokioIo::new(nfs_tls);

    let nfs_client = Nfs3Client::new(nfs_io);

    Ok(NfsConnection {
        mount_client,
        nfs_client,
        root_fh: root_fh_result.fhandle.0.into_owned(),
    })
}

/// List directory entries using READDIRPLUS.
pub async fn list_dir(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    dir_fh: &[u8],
) -> Result<Vec<entryplus3<'static>>> {
    let mut entries = Vec::new();
    let mut cookie: cookie3 = 0;
    let mut cookie_verf = cookieverf3([0u8; 8]);

    loop {
        let args = READDIRPLUS3args {
            dir: nfs_fh3 { data: Opaque::owned(dir_fh.to_vec()) },
            cookie,
            cookieverf: cookie_verf,
            // Ask for a large batch. A listing is one round trip per reply, and each
            // carries a ~70 ms RTT to the phone, so a small batch makes a big folder
            // crawl. The server caps these at its own max and returns what fits, so
            // overshooting is safe and only reduces the number of round trips.
            dircount: 8192,
            maxcount: 32768,
        };

        let res = rpc(RPC_TIMEOUT, "READDIRPLUS", nfs_client.readdirplus(&args))
            .await
            .context("READDIRPLUS")?;

        match res {
            Nfs3Result::Ok(ok) => {
                // List is a wrapper around Vec, access the inner vec
                let entry_vec = ok.reply.entries.0;
                for entry in entry_vec {
                    entries.push(entry);
                }
                cookie_verf = ok.cookieverf;

                if ok.reply.eof {
                    break;
                }
                // Resume from the server's own opaque cookie; the file id is not a
                // valid cookie and makes the server re-scan from the wrong place.
                if let Some(last) = entries.last() {
                    cookie = last.cookie;
                } else {
                    break;
                }
            }
            Nfs3Result::Err(err) => {
                return Err(anyhow::anyhow!("READDIRPLUS failed: {:?}", err));
            }
        }
    }

    Ok(entries)
}

/// Read file data, in chunks of at most [`MAX_IO`] so no single READ can exceed what the
/// phone serves. Returns fewer than `count` bytes only at end of file.
pub async fn read_file(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    file_fh: &[u8],
    offset: u64,
    count: u32,
) -> Result<Vec<u8>> {
    let mut out: Vec<u8> = Vec::with_capacity(count as usize);
    while (out.len() as u32) < count {
        let want = (count - out.len() as u32).min(MAX_IO as u32);
        let args = READ3args {
            file: nfs_fh3 { data: Opaque::owned(file_fh.to_vec()) },
            offset: offset + out.len() as u64,
            count: want,
        };

        match rpc(RPC_TIMEOUT, "READ", nfs_client.read(&args)).await.context("READ")? {
            Nfs3Result::Ok(ok) => {
                let n = ok.data.0.len();
                out.extend_from_slice(&ok.data.0);
                if n < want as usize {
                    break; // short read: the file ended
                }
            }
            Nfs3Result::Err(err) => return Err(anyhow::anyhow!("READ failed: {err:?}")),
        }
    }
    Ok(out)
}

/// Get file attributes.
pub async fn get_attr(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    fh: &[u8],
) -> Result<fattr3> {
    let args = GETATTR3args {
        object: nfs_fh3 { data: Opaque::owned(fh.to_vec()) },
    };

    let res = rpc(RPC_TIMEOUT, "GETATTR", nfs_client.getattr(&args))
        .await
        .context("GETATTR")?;

    match res {
        Nfs3Result::Ok(ok) => Ok(ok.obj_attributes),
        Nfs3Result::Err(err) => Err(anyhow::anyhow!("GETATTR failed: {:?}", err)),
    }
}

/// Look up a path component from a directory file handle.
pub async fn lookup(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    dir_fh: &[u8],
    name: &str,
) -> Result<Vec<u8>> {
    let args = LOOKUP3args {
        what: diropargs3 {
            dir: nfs_fh3 { data: Opaque::owned(dir_fh.to_vec()) },
            name: name.as_bytes().to_vec().into(),
        },
    };

    let res = rpc(RPC_TIMEOUT, "LOOKUP", nfs_client.lookup(&args))
        .await
        .context("LOOKUP")?;

    match res {
        Nfs3Result::Ok(ok) => Ok(ok.object.data.0.to_vec()),
        Nfs3Result::Err(err) => Err(anyhow::anyhow!("LOOKUP failed: {:?}", err)),
    }
}

/// Probe whether the phone's NFS export is writable, and report how the server answers each step.
///
/// Walks from the export root to `rel_dir`, then runs CREATE → WRITE → SETATTR(size) → READ-back,
/// and (unless `keep`) REMOVE. This is a cheap, decisive test: the File Station export may be
/// read-only, and a single `NFS3ERR_ROFS`/`NFS3ERR_ACCES` on CREATE or WRITE settles that without
/// building a full write path. The returned report is meant to be printed verbatim.
pub async fn probe_write(
    identity: NfsIdentity,
    phone_ip: &str,
    mount_port: u16,
    nfs_port: u16,
    phone_fingerprint: String,
    export_path: &str,
    rel_dir: &str,
    keep: bool,
) -> Result<String> {
    let t_conn = Instant::now();
    let mut conn = connect_to_phone(identity, phone_ip, mount_port, nfs_port, phone_fingerprint, export_path)
        .await
        .context("connect to phone")?;

    let mut out = String::new();
    out.push_str(&format!("export       : {export_path}\n"));
    out.push_str(&format!("root fh      : {} bytes\n", conn.root_fh.len()));
    out.push_str(&format!("connect      : {} ms\n", t_conn.elapsed().as_millis()));

    // Walk to the target directory, one LOOKUP per path component.
    let mut dir_fh = conn.root_fh.clone();
    let mut walked = String::new();
    for comp in rel_dir.split('/').filter(|c| !c.is_empty()) {
        match lookup(&mut conn.nfs_client, &dir_fh, comp).await {
            Ok(fh) => {
                dir_fh = fh;
                walked.push('/');
                walked.push_str(comp);
            }
            Err(e) => {
                out.push_str(&format!("LOOKUP       : {comp:?} in {:?} failed: {e:#}\n", if walked.is_empty() { "/" } else { walked.as_str() }));
                return Ok(out);
            }
        }
    }
    let where_ = if walked.is_empty() { "/".to_string() } else { walked };
    out.push_str(&format!("target dir   : {where_} (fh {} bytes)\n", dir_fh.len()));

    let name = "smartconnect-write-probe.txt";
    let payload = b"smart-connect-mac: NFS write probe\n";
    out.push_str(&format!("probe file   : {where_}/{name} ({} bytes)\n", payload.len()));

    // CREATE — UNCHECKED creates the file, or truncates an existing one at this name.
    let create_args = CREATE3args {
        where_: diropargs3 {
            dir: nfs_fh3 { data: Opaque::owned(dir_fh.clone()) },
            name: name.as_bytes().to_vec().into(),
        },
        how: createhow3::UNCHECKED(sattr3::default()),
    };
    let t_create = Instant::now();
    let file_fh = match conn.nfs_client.create(&create_args).await.context("CREATE")? {
        Nfs3Result::Ok(ok) => {
            out.push_str(&format!("CREATE       : OK ({} ms)\n", t_create.elapsed().as_millis()));
            match ok.obj {
                Nfs3Option::Some(fh) => fh.data.0.into_owned(),
                Nfs3Option::None => {
                    out.push_str("               (no file handle in reply; re-LOOKUP)\n");
                    match lookup(&mut conn.nfs_client, &dir_fh, name).await {
                        Ok(fh) => fh,
                        Err(e) => {
                            out.push_str(&format!("LOOKUP       : {e:#}\n"));
                            return Ok(out);
                        }
                    }
                }
            }
        }
        Nfs3Result::Err(err) => {
            out.push_str(&format!("CREATE       : REFUSED: {err:?}\n"));
            out.push_str("\nverdict: the phone refuses to create files (read-only or denied)\n");
            return Ok(out);
        }
    };

    // WRITE the whole payload in one FILE_SYNC call.
    let write_args = WRITE3args {
        file: nfs_fh3 { data: Opaque::owned(file_fh.clone()) },
        offset: 0,
        count: payload.len() as u32,
        stable: stable_how::FILE_SYNC,
        data: Opaque::owned(payload.to_vec()),
    };
    let mut wrote_full = false;
    let t_write = Instant::now();
    match conn.nfs_client.write(&write_args).await.context("WRITE")? {
        Nfs3Result::Ok(ok) => {
            wrote_full = ok.count as usize == payload.len();
            out.push_str(&format!("WRITE        : OK, {} of {} bytes (committed {}) ({} ms)\n", ok.count, payload.len(), ok.committed, t_write.elapsed().as_millis()));
        }
        Nfs3Result::Err(err) => out.push_str(&format!("WRITE        : REFUSED: {err:?}\n")),
    }

    // SETATTR size — some servers need the size set explicitly after a WRITE.
    let setattr_args = SETATTR3args {
        object: nfs_fh3 { data: Opaque::owned(file_fh.clone()) },
        new_attributes: sattr3 { size: Nfs3Option::Some(payload.len() as u64), ..Default::default() },
        guard: Nfs3Option::None,
    };
    let t_setattr = Instant::now();
    match conn.nfs_client.setattr(&setattr_args).await.context("SETATTR")? {
        Nfs3Result::Ok(_) => out.push_str(&format!("SETATTR size : OK ({} ms)\n", t_setattr.elapsed().as_millis())),
        Nfs3Result::Err(err) => out.push_str(&format!("SETATTR size : REFUSED: {err:?}\n")),
    }

    // READ back to confirm the bytes really landed.
    let t_read = Instant::now();
    let readback_ok = match read_file(&mut conn.nfs_client, &file_fh, 0, payload.len() as u32).await {
        Ok(data) if data == payload => {
            out.push_str(&format!("READ back    : OK (bytes match) ({} ms)\n", t_read.elapsed().as_millis()));
            true
        }
        Ok(data) => {
            out.push_str(&format!("READ back    : mismatch ({} bytes)\n", data.len()));
            false
        }
        Err(e) => {
            out.push_str(&format!("READ back    : failed: {e:#}\n"));
            false
        }
    };

    // Per-WRITE cap and latency: one WRITE of increasing size, each reporting how
    // many bytes the server accepted in that single call. A short count means the
    // server caps WRITEs there, which forces the FUSE layer into one round trip per
    // chunk and is what makes large copies slow.
    //
    // A timed-out request leaves a reply pending on this single-flight connection, so
    // once a step times out or errors the rest are skipped: they would read that stale
    // reply as their own.
    let mut desynced = false;
    for size in [4096usize, 16384, 65536, 131072] {
        let chunk = vec![0x5a; size];
        let t = Instant::now();
        let r = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            conn.nfs_client.write(&WRITE3args {
                file: nfs_fh3 { data: Opaque::owned(file_fh.clone()) },
                offset: 0,
                count: chunk.len() as u32,
                stable: stable_how::UNSTABLE,
                data: Opaque::owned(chunk),
            }),
        )
        .await;
        let ms = t.elapsed().as_millis().max(1);
        match r {
            Ok(Ok(Nfs3Result::Ok(ok))) => out.push_str(&format!(
                "WRITE {size:>8} B -> accepted {:>8} B in {ms:>5} ms ({} KB/s)\n",
                ok.count,
                1024 * ok.count as u128 / ms
            )),
            Ok(Ok(Nfs3Result::Err(e))) => {
                out.push_str(&format!("WRITE {size:>8} B -> REFUSED: {e:?}\n"))
            }
            Ok(Err(e)) => {
                out.push_str(&format!("WRITE {size:>8} B -> connection error, stopping: {e:#}\n"));
                desynced = true;
                break;
            }
            Err(_) => {
                out.push_str(&format!(
                    "WRITE {size:>8} B -> NO REPLY within 5 s (server hung), stopping\n"
                ));
                desynced = true;
                break;
            }
        }
    }

    // Read sizes the server can serve in one call, and their latency.
    if desynced {
        out.push_str("READ sweep   : skipped (connection already desynced)\n");
    } else {
        for size in [65536usize, 262144, 393216, 524288] {
            // A single raw READ, not read_file(): the point is to find the size at which the
            // phone stops answering, and read_file would chop the request into safe chunks.
            let t = Instant::now();
            match tokio::time::timeout(
                std::time::Duration::from_secs(5),
                conn.nfs_client.read(&READ3args {
                    file: nfs_fh3 { data: Opaque::owned(file_fh.clone()) },
                    offset: 0,
                    count: size as u32,
                }),
            )
            .await
            {
                Ok(Ok(Nfs3Result::Ok(ok))) => {
                    let ms = t.elapsed().as_millis().max(1);
                    out.push_str(&format!(
                        "READ  {size:>8} B -> got {:>8} B in {ms:>5} ms ({} KB/s)\n",
                        ok.data.0.len(),
                        1024 * ok.data.0.len() as u128 / ms
                    ));
                }
                Ok(Ok(Nfs3Result::Err(e))) => {
                    out.push_str(&format!("READ  {size:>8} B -> REFUSED: {e:?}\n"));
                }
                Ok(Err(e)) => {
                    out.push_str(&format!("READ  {size:>8} B -> error, stopping: {e:#}\n"));
                    break;
                }
                Err(_) => {
                    out.push_str(&format!(
                        "READ  {size:>8} B -> NO REPLY within 5 s (server hung), stopping\n"
                    ));
                    break;
                }
            }
        }
    }

    // Clean up, or keep the file so it is visible on the phone. A failure here is
    // reported but not fatal, so the results above are still returned.
    if keep {
        out.push_str("KEPT         : probe file left on the phone\n");
    } else if wrote_full {
        let remove_args = REMOVE3args {
            object: diropargs3 {
                dir: nfs_fh3 { data: Opaque::owned(dir_fh.clone()) },
                name: name.as_bytes().to_vec().into(),
            },
        };
        match tokio::time::timeout(
            std::time::Duration::from_secs(5),
            conn.nfs_client.remove(&remove_args),
        )
        .await
        {
            Ok(Ok(Nfs3Result::Ok(_))) => out.push_str("REMOVE       : OK\n"),
            Ok(Ok(Nfs3Result::Err(err))) => {
                out.push_str(&format!("REMOVE       : REFUSED: {err:?}\n"))
            }
            Ok(Err(e)) => out.push_str(&format!("REMOVE       : failed (connection lost): {e:#}\n")),
            Err(_) => out.push_str("REMOVE       : not answered (connection lost)\n"),
        }
    }

    out.push_str(if readback_ok {
        "\nverdict: the phone accepts NFS writes — a write path is worth building\n"
    } else {
        "\nverdict: writes did not round-trip — see the per-step results above\n"
    });
    Ok(out)
}

/// Query filesystem statistics for `fsroot` (`FSSTAT`). Returns
/// `(total_bytes, free_bytes, avail_bytes, total_files, free_files)`.
pub async fn fsstat(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    fsroot_fh: &[u8],
) -> Result<(u64, u64, u64, u64, u64)> {
    let args = FSSTAT3args {
        fsroot: nfs_fh3 { data: Opaque::owned(fsroot_fh.to_vec()) },
    };
    // Shorter bound: statfs sits on Finder's browsing path, and a stall here must
    // fall back to the cached/fallback figures quickly instead of spinning a FUSE
    // thread in TLS poll_read until the FSKit layer tears the session down.
    match rpc(std::time::Duration::from_secs(5), "FSSTAT", nfs_client.fsstat(&args))
        .await
        .context("FSSTAT")?
    {
        Nfs3Result::Ok(ok) => Ok((ok.tbytes, ok.fbytes, ok.abytes, ok.tfiles, ok.ffiles)),
        Nfs3Result::Err(err) => Err(anyhow::anyhow!("FSSTAT failed: {err:?}")),
    }
}

/// Create a regular file inside `dir_fh` (or truncate an existing one at that name) and return
/// its file handle and attributes. This is `CREATE` with `UNCHECKED`, the "create or replace"
/// behaviour the kernel asks for via `O_CREAT`.
pub async fn create_file(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    dir_fh: &[u8],
    name: &str,
    mode: u32,
) -> Result<(Vec<u8>, fattr3)> {
    let mut attributes = sattr3::default();
    attributes.mode = Nfs3Option::Some(mode & 0o7777);
    let args = CREATE3args {
        where_: diropargs3 {
            dir: nfs_fh3 { data: Opaque::owned(dir_fh.to_vec()) },
            name: name.as_bytes().to_vec().into(),
        },
        how: createhow3::UNCHECKED(attributes),
    };
    let ok = match rpc(RPC_TIMEOUT, "CREATE", nfs_client.create(&args)).await.context("CREATE")? {
        Nfs3Result::Ok(ok) => ok,
        Nfs3Result::Err(err) => return Err(anyhow::anyhow!("CREATE failed: {err:?}")),
    };
    // The reply may omit the file handle; re-LOOKUP recovers it in that case.
    let fh = match ok.obj {
        Nfs3Option::Some(fh) => fh.data.0.into_owned(),
        Nfs3Option::None => lookup(nfs_client, dir_fh, name).await?,
    };
    let attr = match ok.obj_attributes {
        Nfs3Option::Some(a) => a,
        Nfs3Option::None => get_attr(nfs_client, &fh).await?,
    };
    Ok((fh, attr))
}

/// Create a directory inside `dir_fh` and return its file handle and attributes (`MKDIR`).
pub async fn make_dir(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    dir_fh: &[u8],
    name: &str,
    mode: u32,
) -> Result<(Vec<u8>, fattr3)> {
    let mut attributes = sattr3::default();
    attributes.mode = Nfs3Option::Some(mode & 0o7777);
    let args = MKDIR3args {
        where_: diropargs3 {
            dir: nfs_fh3 { data: Opaque::owned(dir_fh.to_vec()) },
            name: name.as_bytes().to_vec().into(),
        },
        attributes,
    };
    let ok = match rpc(RPC_TIMEOUT, "MKDIR", nfs_client.mkdir(&args)).await.context("MKDIR")? {
        Nfs3Result::Ok(ok) => ok,
        Nfs3Result::Err(err) => return Err(anyhow::anyhow!("MKDIR failed: {err:?}")),
    };
    let fh = match ok.obj {
        Nfs3Option::Some(fh) => fh.data.0.into_owned(),
        Nfs3Option::None => lookup(nfs_client, dir_fh, name).await?,
    };
    let attr = match ok.obj_attributes {
        Nfs3Option::Some(a) => a,
        Nfs3Option::None => get_attr(nfs_client, &fh).await?,
    };
    Ok((fh, attr))
}

/// Write `data` at `offset` into `file_fh` (`WRITE`), split into chunks of at most [`MAX_IO`]
/// so no single WRITE can exceed what the phone serves. Each chunk is sent `UNSTABLE`, so the
/// phone may buffer it and reply immediately; call [`commit_file`] on close/fsync to flush it
/// to stable storage. Returns the total byte count the phone acknowledged.
pub async fn write_file(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    file_fh: &[u8],
    offset: u64,
    data: &[u8],
) -> Result<u32> {
    let mut written = 0usize;
    while written < data.len() {
        let end = (written + MAX_IO).min(data.len());
        let chunk = &data[written..end];
        let args = WRITE3args {
            file: nfs_fh3 { data: Opaque::owned(file_fh.to_vec()) },
            offset: offset + written as u64,
            count: chunk.len() as u32,
            stable: stable_how::UNSTABLE,
            data: Opaque::owned(chunk.to_vec()),
        };
        match rpc(RPC_TIMEOUT, "WRITE", nfs_client.write(&args)).await.context("WRITE")? {
            Nfs3Result::Ok(ok) => {
                if ok.count == 0 {
                    break; // no progress: stop instead of spinning
                }
                written += ok.count as usize;
            }
            Nfs3Result::Err(err) => return Err(anyhow::anyhow!("WRITE failed: {err:?}")),
        }
    }
    Ok(written as u32)
}

/// Commit everything written `UNSTABLE` so far for `file_fh` to stable storage (`COMMIT`).
/// An offset/count of zero means "all bytes written so far", matching what a close needs.
pub async fn commit_file(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    file_fh: &[u8],
) -> Result<()> {
    let args = COMMIT3args {
        file: nfs_fh3 { data: Opaque::owned(file_fh.to_vec()) },
        offset: 0,
        count: 0,
    };
    match rpc(COMMIT_TIMEOUT, "COMMIT", nfs_client.commit(&args)).await.context("COMMIT")? {
        Nfs3Result::Ok(_) => Ok(()),
        Nfs3Result::Err(err) => Err(anyhow::anyhow!("COMMIT failed: {err:?}")),
    }
}

/// Apply attribute changes (`SETATTR`). Each `Some` field is sent; `None` is left unchanged.
/// `SET_TO_CLIENT_TIME` carries the caller's timestamps through to the phone.
pub async fn setattr_file(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    fh: &[u8],
    mode: Option<u32>,
    uid: Option<u32>,
    gid: Option<u32>,
    size: Option<u64>,
    atime: Option<std::time::SystemTime>,
    mtime: Option<std::time::SystemTime>,
) -> Result<()> {
    let mut attributes = sattr3::default();
    if let Some(v) = mode {
        attributes.mode = Nfs3Option::Some(v & 0o7777);
    }
    if let Some(v) = uid {
        attributes.uid = Nfs3Option::Some(v);
    }
    if let Some(v) = gid {
        attributes.gid = Nfs3Option::Some(v);
    }
    if let Some(v) = size {
        attributes.size = Nfs3Option::Some(v);
    }
    if let Some(t) = atime {
        attributes.atime = set_atime::SET_TO_CLIENT_TIME(nfstime3::try_from(t)?);
    }
    if let Some(t) = mtime {
        attributes.mtime = set_mtime::SET_TO_CLIENT_TIME(nfstime3::try_from(t)?);
    }
    let args = SETATTR3args {
        object: nfs_fh3 { data: Opaque::owned(fh.to_vec()) },
        new_attributes: attributes,
        guard: Nfs3Option::None,
    };
    match rpc(RPC_TIMEOUT, "SETATTR", nfs_client.setattr(&args)).await.context("SETATTR")? {
        Nfs3Result::Ok(_) => Ok(()),
        Nfs3Result::Err(err) => Err(anyhow::anyhow!("SETATTR failed: {err:?}")),
    }
}

/// Remove a file (`REMOVE`).
pub async fn remove_file(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    dir_fh: &[u8],
    name: &str,
) -> Result<()> {
    let args = REMOVE3args {
        object: diropargs3 {
            dir: nfs_fh3 { data: Opaque::owned(dir_fh.to_vec()) },
            name: name.as_bytes().to_vec().into(),
        },
    };
    match rpc(RPC_TIMEOUT, "REMOVE", nfs_client.remove(&args)).await.context("REMOVE")? {
        Nfs3Result::Ok(_) => Ok(()),
        Nfs3Result::Err(err) => Err(anyhow::anyhow!("REMOVE failed: {err:?}")),
    }
}

/// Remove a directory (`RMDIR`).
pub async fn remove_dir(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    dir_fh: &[u8],
    name: &str,
) -> Result<()> {
    let args = RMDIR3args {
        object: diropargs3 {
            dir: nfs_fh3 { data: Opaque::owned(dir_fh.to_vec()) },
            name: name.as_bytes().to_vec().into(),
        },
    };
    match rpc(RPC_TIMEOUT, "RMDIR", nfs_client.rmdir(&args)).await.context("RMDIR")? {
        Nfs3Result::Ok(_) => Ok(()),
        Nfs3Result::Err(err) => Err(anyhow::anyhow!("RMDIR failed: {err:?}")),
    }
}

/// Rename/move an entry between (possibly the same) directories (`RENAME`).
pub async fn rename_entry(
    nfs_client: &mut Nfs3Client<TokioIo<TlsStream<TcpStream>>>,
    from_dir_fh: &[u8],
    from_name: &str,
    to_dir_fh: &[u8],
    to_name: &str,
) -> Result<()> {
    let args = RENAME3args {
        from: diropargs3 {
            dir: nfs_fh3 { data: Opaque::owned(from_dir_fh.to_vec()) },
            name: from_name.as_bytes().to_vec().into(),
        },
        to: diropargs3 {
            dir: nfs_fh3 { data: Opaque::owned(to_dir_fh.to_vec()) },
            name: to_name.as_bytes().to_vec().into(),
        },
    };
    match rpc(RPC_TIMEOUT, "RENAME", nfs_client.rename(&args)).await.context("RENAME")? {
        Nfs3Result::Ok(_) => Ok(()),
        Nfs3Result::Err(err) => Err(anyhow::anyhow!("RENAME failed: {err:?}")),
    }
}