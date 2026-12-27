//! FUSE mount implementation for phone storage (uses fuser crate, works on Linux and macOS with macFUSE).

use anyhow::{Context, Result};
use fuser::{
    BsdFileFlags, Config, Errno, FileAttr, FileHandle, FileType, Filesystem, Generation, INodeNo,
    KernelConfig, LockOwner, MountOption, OpenFlags, Owner, RenameFlags, ReplyAttr, ReplyCreate,
    ReplyData, ReplyDirectory, ReplyEmpty, ReplyEntry, ReplyOpen, ReplyWrite, ReplyXattr, Request,
    SessionACL,
    TimeOrNow, WriteFlags,
};
use nfs3_client::{Nfs3Client, RpcError, tokio::TokioIo};
use nfs3_types::nfs3::{fattr3, ftype3, Nfs3Option};
use std::collections::HashMap;
use std::ffi::OsStr;
use std::future::Future;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::net::TcpStream;
use tokio::runtime::Handle;
use tokio::sync::Mutex;

use crate::cert::NfsIdentity;
use crate::handshake::do_handshake;
use crate::nfs::{
    MAX_IO, commit_file, connect_to_phone, create_file, get_attr, list_dir, lookup, make_dir,
    read_file, remove_dir, remove_file, rename_entry, setattr_file, write_file,
};

/// Inode number for the root directory.
const ROOT_INODE: u64 = 1;
/// TTL for attribute cache. Kept long: a FUSE round trip to the phone is ~70ms,
/// so short TTLs make the kernel re-validate every entry while browsing.
const ATTR_TTL: Duration = Duration::from_secs(30);
/// TTL for entry cache.
const ENTRY_TTL: Duration = Duration::from_secs(30);
/// TTL for cached directory listings.
const DIR_TTL: Duration = Duration::from_secs(30);
/// TTL for negative lookups (names proven absent). Finder probes "._<name>"
/// (AppleDouble sidecars) for every entry it lists; caching the miss keeps each
/// probe from becoming a failed NFS round trip.
const NEG_TTL: Duration = Duration::from_secs(30);
/// How long to wait before redialing after the phone's link dropped, so its File
/// Station has a moment to accept the new session.
const RECONNECT_DELAY: Duration = Duration::from_millis(250);
/// Upper bound on one reconnect attempt (the fresh-ports handshake included), so a
/// phone that has gone to sleep cannot hold a FUSE thread open indefinitely. 20 s:
/// a fresh handshake alone can take ~16 s (two 15 s-capped response reads when the
/// phone answers slowly while its File Station restarts), and cutting it at 10 s
/// made every reconnect after a mid-copy drop fail, aborting the copy.
const RECONNECT_GRACE: Duration = Duration::from_secs(20);

/// The phone's File Station endpoint. Kept behind a lock because a reconnect may
/// replace it: the phone hands out new ports each time its session restarts.
#[derive(Clone)]
struct PhoneEndpoint {
    ip: String,
    mount_port: u16,
    nfs_port: u16,
    fingerprint: String,
}

/// Whether a call failed at the RPC level (so a fresh connection is worth a try), rather than
/// being a genuine NFS status answer (NOENT/ACCES/…) that a retry cannot change.
///
/// Covers a dropped transport *and* a reply the client could not fully consume. The phone's File
/// Station occasionally sends a reply the decoder rejects with `RpcError::NotFullyParsed`, which
/// the library still reports as "connection reusable". Treating only transport drops as failures
/// left the helper redialing nothing: every later operation then failed with EIO and the volume
/// looked mounted but unreadable until the whole helper was restarted — the "needs a second
/// mount" symptom. A genuine status error is a plain `anyhow` message with no `RpcError` in its
/// chain, so it is never retried here.
fn call_failed(e: &anyhow::Error) -> bool {
    // A timed-out RPC leaves its reply pending on the single-flight connection, so the
    // stream is desynced exactly like a dropped link: the client must be thrown away and
    // redialed rather than reused (the next caller would read the stale reply as its own).
    if e.chain().any(|cause| cause.downcast_ref::<tokio::time::error::Elapsed>().is_some()) {
        return true;
    }
    // "no NFS client": another FUSE thread dropped the client for a reconnect between
    // this op's ensure_connected and its lock. Transient by definition — the reconnect
    // in progress (or the retry's own) restores the client, so retrying is correct and
    // aborting here would fail e.g. a Finder copy over a race it cannot see.
    if e.to_string() == "no NFS client" {
        return true;
    }
    e.chain()
        .filter_map(|cause| cause.downcast_ref::<RpcError>())
        .any(|rpc| match rpc {
            // The server answered and said no; a new connection changes nothing.
            RpcError::Auth(_)
            | RpcError::RpcMismatch { .. }
            | RpcError::ProgUnavail
            | RpcError::ProgMismatch { .. }
            | RpcError::ProcUnavail
            | RpcError::GarbageArgs => false,
            // I/O drop, XDR/parse problems, mismatched XID, fragmented reply, …: redial.
            _ => true,
        })
}

/// The TLS stream that carries NFS to the phone.
type PhoneTlsStream = tokio_rustls::client::TlsStream<TcpStream>;

/// One entry of a directory listing captured from a READDIRPLUS reply, kept so
/// repeated kernel readdir calls do not re-fetch the whole directory.
#[derive(Clone)]
struct DirEntryData {
    ino: u64,
    kind: FileType,
    name: Vec<u8>,
}

/// Phone FUSE filesystem.
///
/// fuser calls into this from its own plain "fuser-*" threads, so every callback
/// drives the async NFS work through a single `Handle::block_on`. The helpers below
/// are `async` and use `.await` internally - never `block_on` - because a nested
/// `block_on` on the same runtime panics ("Cannot start a runtime from within a
/// runtime"); it runs while a runtime context is already entered.
/// Atomic inode <-> file-handle table so parallel FUSE threads never assign two inodes to the
/// same file handle.
struct InodeTable {
    inodes: HashMap<u64, Vec<u8>>,
    fh_to_ino: HashMap<Vec<u8>, u64>,
    next_inode: u64,
}

impl Default for InodeTable {
    fn default() -> Self {
        Self {
            inodes: HashMap::new(),
            fh_to_ino: HashMap::new(),
            next_inode: ROOT_INODE + 1,
        }
    }
}

pub struct PhoneFs {
    identity: NfsIdentity,
    // The phone's address and File Station ports, refilled on reconnect.
    endpoint: Mutex<PhoneEndpoint>,
    export_path: String,
    // NFS connection (reconnected on demand)
    nfs_client: Mutex<Option<Nfs3Client<TokioIo<PhoneTlsStream>>>>,
    // Incremented on each successful reconnect so concurrent FUSE worker threads
    // hitting the same dropped socket reuse the fresh connection instead of
    // each tearing it down and firing another svc 168 cmd 1001 handshake.
    conn_gen: Mutex<u64>,
    reconnect_lock: Mutex<()>,
    root_fh: Mutex<Option<Vec<u8>>>,
    // Inode -> file handle mapping and reverse map guarded by one lock.
    inode_table: Mutex<InodeTable>,
    // Caches populated from READDIRPLUS so browsing does not cost a round trip
    // per entry: attribute cache, (parent, name) -> inode, and directory listings.
    attr_cache: Mutex<HashMap<u64, (FileAttr, Instant)>>,
    name_cache: Mutex<HashMap<(u64, Vec<u8>), u64>>,
    dir_cache: Mutex<HashMap<u64, (Vec<DirEntryData>, Instant)>>,
    // (parent, name) -> expiry for names recently found to be absent.
    neg_cache: Mutex<HashMap<(u64, Vec<u8>), Instant>>,
    // Bytes written UNSTABLE per inode since the last COMMIT. The phone buffers
    // UNSTABLE writes in volatile memory, so a long copy is flushed every 64 MiB
    // (see `write_impl`) instead of accumulating the whole file before close COMMITs it.
    uncommitted: Mutex<HashMap<u64, u64>>,
    // Extended attributes, kept in memory for this mount session: NFSv3 has no xattr
    // protocol, and Finder's copy (`copyfile`) aborts the whole copy if setting
    // `com.apple.FinderInfo` fails (error -50 before the first byte is written).
    // Session-only storage is enough — the phone ignores these attributes anyway.
    xattrs: Mutex<HashMap<(u64, Vec<u8>), Vec<u8>>>,
    // Runtime that drives the async NFS calls from the blocking FUSE callbacks.
    runtime: Handle,
}

impl PhoneFs {
    pub fn new(
        identity: NfsIdentity,
        phone_ip: String,
        mount_port: u16,
        nfs_port: u16,
        phone_fingerprint: String,
        export_path: String,
        runtime: Handle,
    ) -> Self {
        Self {
            identity,
            endpoint: Mutex::new(PhoneEndpoint {
                ip: phone_ip,
                mount_port,
                nfs_port,
                fingerprint: phone_fingerprint,
            }),
            export_path,
            nfs_client: Mutex::new(None),
            conn_gen: Mutex::new(0),
            reconnect_lock: Mutex::new(()),
            root_fh: Mutex::new(None),
            inode_table: Mutex::new(InodeTable::default()),
            attr_cache: Mutex::new(HashMap::new()),
            name_cache: Mutex::new(HashMap::new()),
            dir_cache: Mutex::new(HashMap::new()),
            neg_cache: Mutex::new(HashMap::new()),
            uncommitted: Mutex::new(HashMap::new()),
            xattrs: Mutex::new(HashMap::new()),
            runtime,
        }
    }

    /// Ensure NFS connection is established.
    async fn ensure_connected(&self) -> Result<()> {
        let mut client_guard = self.nfs_client.lock().await;
        if client_guard.is_some() {
            return Ok(());
        }

        let (ip, mount_port, nfs_port, fingerprint) = {
            let endpoint = self.endpoint.lock().await;
            (
                endpoint.ip.clone(),
                endpoint.mount_port,
                endpoint.nfs_port,
                endpoint.fingerprint.clone(),
            )
        };

        let conn = tokio::time::timeout(
            RECONNECT_GRACE,
            connect_to_phone(
                self.identity.clone(),
                &ip,
                mount_port,
                nfs_port,
                fingerprint,
                &self.export_path,
            ),
        )
        .await
        .context("connect to phone timed out")??;

        *self.root_fh.lock().await = Some(conn.root_fh.clone());
        *client_guard = Some(conn.nfs_client);
        *self.conn_gen.lock().await += 1;
        Ok(())
    }

    /// Run an operation, redialing when the first attempt failed at the RPC level.
    /// Without this a dropped link — or a reply the client could not parse — makes every later
    /// request fail with EIO until the whole helper process is restarted, leaving the volume
    /// unreadable in the app and the Finder sidebar. The retry is idempotent, so it is safe for
    /// reads (getattr/lookup/read/readdir) and for writes (same bytes at the same offset).
    async fn reconnecting<T, F, Fut>(&self, mut op: F) -> Result<T>
    where
        F: FnMut() -> Fut,
        Fut: Future<Output = Result<T>>,
    {
        let gen_before = *self.conn_gen.lock().await;
        match op().await {
            Err(e) if call_failed(&e) => {
                tracing::warn!("files: phone NFS call failed ({e:#}); reconnecting");
                self.reconnect(gen_before).await?;
                let gen_mid = *self.conn_gen.lock().await;
                match op().await {
                    Err(e2) if call_failed(&e2) => {
                        // Still failing on a fresh connection: the File Station session most
                        // likely restarted and handed out new ports, so the cached endpoint is
                        // stale. Ask the daemon for a fresh handshake before the final attempt.
                        tracing::warn!("files: still failing after reconnect ({e2:#}); redialing with fresh ports");
                        self.reconnect_fresh(gen_mid).await?;
                        op().await
                    }
                    other => other,
                }
            }
            other => other,
        }
    }

    /// Invalidate the connection when a call failed at the RPC level, without retrying the
    /// operation itself. Used for mutations (create/remove/rename), which must not be replayed
    /// blindly; the next call redials on its own.
    async fn note_link_loss(&self, e: &anyhow::Error) {
        if call_failed(e) {
            *self.nfs_client.lock().await = None;
        }
    }

    /// Redial the phone after its link dropped. The known ports are tried first — the
    /// common case is a blipped TCP connection with File Station still up — and only if
    /// that fails do we ask the daemon for fresh ports, which the phone hands out when its
    /// session restarted. Serialized via `reconnect_lock` so parallel FUSE workers reuse
    /// one fresh connection instead of storming the phone.
    async fn reconnect(&self, seen_gen: u64) -> Result<()> {
        let _guard = self.reconnect_lock.lock().await;
        if *self.conn_gen.lock().await != seen_gen && self.nfs_client.lock().await.is_some() {
            return Ok(());
        }
        // Drop the dead client so `ensure_connected` dials again.
        *self.nfs_client.lock().await = None;
        if self.try_connect().await {
            return Ok(());
        }

        if let Ok(Ok((ip, mount_port, nfs_port, fingerprint, _path))) = tokio::time::timeout(
            RECONNECT_GRACE,
            do_handshake(&self.identity, 0, 24, Path::new("")),
        )
        .await
        {
            let mut endpoint = self.endpoint.lock().await;
            endpoint.ip = ip;
            endpoint.mount_port = mount_port;
            endpoint.nfs_port = nfs_port;
            endpoint.fingerprint = fingerprint;
        }

        self.ensure_connected().await
    }

    /// Redial after a plain reconnect still failed: skip the cached ports (they are stale) and
    /// ask the daemon for a fresh handshake, which the phone answers with new File Station
    /// ports once its session has restarted. This is the second, deeper retry in `reconnecting`.
    async fn reconnect_fresh(&self, seen_gen: u64) -> Result<()> {
        let _guard = self.reconnect_lock.lock().await;
        if *self.conn_gen.lock().await != seen_gen && self.nfs_client.lock().await.is_some() {
            return Ok(());
        }
        *self.nfs_client.lock().await = None;

        if let Ok(Ok((ip, mount_port, nfs_port, fingerprint, _path))) = tokio::time::timeout(
            RECONNECT_GRACE,
            do_handshake(&self.identity, 0, 24, Path::new("")),
        )
        .await
        {
            let mut endpoint = self.endpoint.lock().await;
            endpoint.ip = ip;
            endpoint.mount_port = mount_port;
            endpoint.nfs_port = nfs_port;
            endpoint.fingerprint = fingerprint;
        }

        self.ensure_connected().await
    }

    /// One bounded attempt at establishing the connection, after a short pause so the
    /// phone can accept the new session. Reports whether it worked.
    async fn try_connect(&self) -> bool {
        tokio::time::sleep(RECONNECT_DELAY).await;
        matches!(
            tokio::time::timeout(RECONNECT_GRACE, self.ensure_connected()).await,
            Ok(Ok(()))
        )
    }

    /// Get or assign an inode for a file handle under a single lock so concurrent FUSE
    /// worker threads always agree on inode numbers.
    async fn get_inode(&self, fh: &[u8]) -> u64 {
        let mut table = self.inode_table.lock().await;
        if let Some(ino) = table.fh_to_ino.get(fh).copied() {
            return ino;
        }
        let ino = table.next_inode;
        table.next_inode += 1;
        table.inodes.insert(ino, fh.to_vec());
        table.fh_to_ino.insert(fh.to_vec(), ino);
        ino
    }

    /// Resolve the file handle for an inode.
    async fn file_handle(&self, ino: u64) -> Result<Vec<u8>> {
        if ino == ROOT_INODE {
            self.root_fh.lock().await.clone().context("no root fh")
        } else {
            self.inode_table
                .lock()
                .await
                .inodes
                .get(&ino)
                .cloned()
                .context("inode not found")
        }
    }

    /// Store a freshly observed attribute so later getattr calls can skip NFS.
    async fn cache_attr(&self, ino: u64, attr: FileAttr) {
        self.attr_cache
            .lock()
            .await
            .insert(ino, (attr, Instant::now() + ATTR_TTL));
    }

    /// Return a cached attribute when it is still fresh.
    async fn cached_attr(&self, ino: u64) -> Option<FileAttr> {
        let cache = self.attr_cache.lock().await;
        cache
            .get(&ino)
            .filter(|(_, expires)| *expires > Instant::now())
            .map(|(attr, _)| *attr)
    }

    /// Convert NFS fattr3 to FUSE FileAttr.
    fn fattr_to_fileattr(&self, fattr: &fattr3, ino: u64) -> FileAttr {
        // The file type comes from fattr3.type_, not from the mode bits: some NFS
        // servers (e.g. the phone's File Station) report mode without S_IFMT set.
        let kind = fattr_kind(fattr.type_);

        let perm = (fattr.mode & 0o7777) as u16;
        let now = SystemTime::now();

        FileAttr {
            ino: INodeNo(ino),
            size: fattr.size as u64,
            blocks: (fattr.size + 511) / 512,
            atime: UNIX_EPOCH + Duration::from_secs(fattr.atime.seconds as u64),
            mtime: UNIX_EPOCH + Duration::from_secs(fattr.mtime.seconds as u64),
            ctime: UNIX_EPOCH + Duration::from_secs(fattr.ctime.seconds as u64),
            crtime: now,
            kind,
            perm,
            nlink: fattr.nlink as u32,
            uid: fattr.uid as u32,
            gid: fattr.gid as u32,
            rdev: 0,
            flags: 0,
            blksize: 4096,
        }
    }

    // Helper methods (not part of the Filesystem trait). These are async and never
    // call block_on, so they can be awaited from a single outer block_on.
    async fn get_attr_impl(&self, ino: u64) -> Result<FileAttr> {
        if let Some(attr) = self.cached_attr(ino).await {
            return Ok(attr);
        }

        self.ensure_connected().await?;

        let fh = self.file_handle(ino).await?;

        let fattr = {
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            get_attr(client, &fh).await?
        };

        let attr = self.fattr_to_fileattr(&fattr, ino);
        self.cache_attr(ino, attr).await;
        Ok(attr)
    }

    async fn lookup_impl(&self, parent: u64, name: &OsStr) -> Result<(FileAttr, u64)> {
        let name_bytes = name.as_bytes();

        // Names proven absent stay absent for a while, so Finder's "._<name>"
        // probes do not each cost a failed NFS round trip.
        if let Some(expires) = self.neg_cache.lock().await.get(&(parent, name_bytes.to_vec())) {
            if *expires > Instant::now() {
                anyhow::bail!("not found (cached)");
            }
        }

        // A previous readdir on this directory already resolved the name.
        let known = self
            .name_cache
            .lock()
            .await
            .get(&(parent, name_bytes.to_vec()))
            .copied();
        if let Some(ino) = known {
            if let Some(attr) = self.cached_attr(ino).await {
                return Ok((attr, ino));
            }
        }

        self.ensure_connected().await?;

        let parent_fh = self.file_handle(parent).await?;
        let name_str = name.to_str().context("invalid UTF-8 in filename")?;

        let fetched = {
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            match lookup(client, &parent_fh, name_str).await {
                Ok(fh) => get_attr(client, &fh).await.map(|fattr| (fh, fattr)),
                Err(e) => Err(e),
            }
        };

        let (fh, fattr) = match fetched {
            Ok(v) => v,
            Err(e) => {
                // Only remember genuine "no such entry" misses (Finder's
                // "._<name>" probes). A transport error must not be cached as
                // absent, or a dropped connection would look like deleted files.
                if format!("{e:?}").contains("NFS3ERR_NOENT") {
                    self.neg_cache
                        .lock()
                        .await
                        .insert((parent, name_bytes.to_vec()), Instant::now() + NEG_TTL);
                }
                return Err(e);
            }
        };

        let ino = self.get_inode(&fh).await;
        let attr = self.fattr_to_fileattr(&fattr, ino);
        self.cache_attr(ino, attr).await;
        self.name_cache
            .lock()
            .await
            .insert((parent, name_bytes.to_vec()), ino);
        Ok((attr, ino))
    }

    async fn read_impl(&self, ino: u64, offset: u64, size: u32) -> Result<Vec<u8>> {
        self.ensure_connected().await?;

        let fh = self.file_handle(ino).await?;

        let mut client = self.nfs_client.lock().await;
        let client = client.as_mut().context("no NFS client")?;
        let data = read_file(client, &fh, offset, size).await?;
        Ok(data)
    }

    async fn readdir_impl(&self, ino: u64) -> Result<Vec<DirEntryData>> {
        self.dir_entries(ino).await
    }

    /// Return a directory listing, fetching it from the phone at most once per
    /// TTL. The READDIRPLUS reply already carries each entry's attributes and file
    /// handle, so the same pass also fills the attribute and name caches; the
    /// kernel's follow-up lookups/getattrs then never touch the network.
    async fn dir_entries(&self, ino: u64) -> Result<Vec<DirEntryData>> {
        if let Some((entries, expires)) = self.dir_cache.lock().await.get(&ino) {
            if *expires > Instant::now() {
                return Ok(entries.clone());
            }
        }

        self.ensure_connected().await?;

        let fh = self.file_handle(ino).await?;
        let raw = {
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            list_dir(client, &fh).await?
        };

        let mut entries = Vec::with_capacity(raw.len());
        for entry in &raw {
            let name = entry.name.as_ref().to_vec();
            let kind = match &entry.name_attributes {
                Nfs3Option::Some(attr) => fattr_kind(attr.type_),
                Nfs3Option::None => FileType::RegularFile,
            };

            let entry_ino = match &entry.name_handle {
                Nfs3Option::Some(handle) => {
                    let entry_ino = self.get_inode(&handle.data.0).await;
                    if let Nfs3Option::Some(attr) = &entry.name_attributes {
                        let file_attr = self.fattr_to_fileattr(attr, entry_ino);
                        self.cache_attr(entry_ino, file_attr).await;
                    }
                    self.name_cache
                        .lock()
                        .await
                        .insert((ino, name.clone()), entry_ino);
                    entry_ino
                }
                // No handle in the reply: derive a per-entry key so handleless entries
                // do not all collapse onto the same inode.
                Nfs3Option::None => {
                    let mut synthetic = Vec::with_capacity(8 + name.len());
                    synthetic.extend_from_slice(&ino.to_le_bytes());
                    synthetic.extend_from_slice(&name);
                    self.get_inode(&synthetic).await
                }
            };

            entries.push(DirEntryData { ino: entry_ino, kind, name });
        }

        self.dir_cache
            .lock()
            .await
            .insert(ino, (entries.clone(), Instant::now() + DIR_TTL));
        Ok(entries)
    }

    /// Drop the cached listing for a directory so the next readdir refetches it.
    /// Called after anything changes what the directory contains.
    async fn invalidate_dir(&self, ino: u64) {
        self.dir_cache.lock().await.remove(&ino);
    }

    /// Drop the cached (parent, name) mapping and any negative entry for it.
    async fn invalidate_name(&self, parent: u64, name: &[u8]) {
        self.name_cache.lock().await.remove(&(parent, name.to_vec()));
        self.neg_cache.lock().await.remove(&(parent, name.to_vec()));
    }

    /// Create a file (or, with `is_dir`, a directory) in `parent` and register it.
    async fn create_impl(&self, parent: u64, name: &OsStr, mode: u32, is_dir: bool) -> Result<(FileAttr, u64)> {
        self.ensure_connected().await?;

        let parent_fh = self.file_handle(parent).await?;
        let name_str = name.to_str().context("invalid UTF-8 in filename")?;

        let (fh, fattr) = {
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            if is_dir {
                make_dir(client, &parent_fh, name_str, mode).await?
            } else {
                create_file(client, &parent_fh, name_str, mode).await?
            }
        };

        // It exists now: the negative cache entry Finder may have created for this
        // name must go, and the new entry is worth remembering.
        self.neg_cache.lock().await.remove(&(parent, name.as_bytes().to_vec()));
        let ino = self.get_inode(&fh).await;
        let attr = self.fattr_to_fileattr(&fattr, ino);
        self.cache_attr(ino, attr).await;
        self.name_cache
            .lock()
            .await
            .insert((parent, name.as_bytes().to_vec()), ino);
        self.invalidate_dir(parent).await;
        Ok((attr, ino))
    }

    /// Write `data` at `offset` into a file, then invalidate its cached size.
    async fn write_impl(&self, ino: u64, offset: u64, data: &[u8]) -> Result<u32> {
        self.ensure_connected().await?;

        let started = Instant::now();
        let fh = self.file_handle(ino).await?;
        let written = {
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            write_file(client, &fh, offset, data).await?
        };
        tracing::debug!(%ino, offset, bytes = data.len(), ms = started.elapsed().as_millis(), "write");

        // The size in the attribute cache is now stale.
        self.attr_cache.lock().await.remove(&ino);

        // Every ~64 MiB of UNSTABLE writes, COMMIT so the phone flushes its volatile
        // buffer to storage now instead of at close. A multi-hundred-MB copy otherwise
        // grows that buffer without bound; under sustained writes the phone's File
        // Station goes quiet (or dies), the blocked RPCs stall past the FSKit layer's
        // patience, and the whole session is torn down mid-copy ("the device
        // disappeared" in Finder, ENXIO phantom mount afterwards).
        const COMMIT_EVERY: u64 = 64 * 1024 * 1024;
        let due = {
            let mut pending = self.uncommitted.lock().await;
            let total = pending.entry(ino).or_insert(0);
            *total += written as u64;
            if *total >= COMMIT_EVERY {
                *total = 0;
                true
            } else {
                false
            }
        };
        if due {
            tracing::info!(%ino, "files: periodic COMMIT during write (64 MiB uncommitted reached)");
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            commit_file(client, &fh).await?;
        }
        Ok(written)
    }

    /// Flush a file's buffered writes to the phone (`COMMIT`). Called on close and fsync.
    async fn commit_impl(&self, ino: u64) -> Result<()> {
        self.ensure_connected().await?;
        let fh = self.file_handle(ino).await?;
        let mut client = self.nfs_client.lock().await;
        let client = client.as_mut().context("no NFS client")?;
        commit_file(client, &fh).await?;
        self.uncommitted.lock().await.remove(&ino);
        Ok(())
    }

    /// Apply attribute changes (truncate, chmod, chown, utimes) and return the fresh attributes.
    #[allow(clippy::too_many_arguments)]
    async fn setattr_impl(
        &self,
        ino: u64,
        mode: Option<u32>,
        uid: Option<u32>,
        gid: Option<u32>,
        size: Option<u64>,
        atime: Option<SystemTime>,
        mtime: Option<SystemTime>,
    ) -> Result<FileAttr> {
        self.ensure_connected().await?;

        let fh = self.file_handle(ino).await?;
        {
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            setattr_file(client, &fh, mode, uid, gid, size, atime, mtime).await?;
        }

        // Attributes changed: drop the cache and refetch so the kernel sees the new values.
        self.attr_cache.lock().await.remove(&ino);
        self.get_attr_impl(ino).await
    }

    /// Remove a file (or, with `is_dir`, a directory) from `parent`.
    async fn remove_impl(&self, parent: u64, name: &OsStr, is_dir: bool) -> Result<()> {
        self.ensure_connected().await?;

        let parent_fh = self.file_handle(parent).await?;
        let name_str = name.to_str().context("invalid UTF-8 in filename")?;
        {
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            if is_dir {
                remove_dir(client, &parent_fh, name_str).await?;
            } else {
                remove_file(client, &parent_fh, name_str).await?;
            }
        }

        self.invalidate_name(parent, name.as_bytes()).await;
        self.invalidate_dir(parent).await;
        Ok(())
    }

    /// Rename/move an entry, invalidating the affected directory caches.
    async fn rename_impl(&self, parent: u64, name: &OsStr, newparent: u64, newname: &OsStr) -> Result<()> {
        self.ensure_connected().await?;

        let from_fh = self.file_handle(parent).await?;
        let to_fh = self.file_handle(newparent).await?;
        let from_name = name.to_str().context("invalid UTF-8 in filename")?;
        let to_name = newname.to_str().context("invalid UTF-8 in filename")?;
        {
            let mut client = self.nfs_client.lock().await;
            let client = client.as_mut().context("no NFS client")?;
            rename_entry(client, &from_fh, from_name, &to_fh, to_name).await?;
        }

        self.invalidate_name(parent, name.as_bytes()).await;
        self.invalidate_name(newparent, newname.as_bytes()).await;
        self.invalidate_dir(parent).await;
        self.invalidate_dir(newparent).await;
        Ok(())
    }

    /// statfs figures as `(blocks, bfree, bavail, files, ffree, bsize)`.
    ///
    /// Finder refuses to copy when the volume reports zero free space, so when the
    /// phone does not answer `FSSTAT` (or reports nothing) we report a plausible
    /// non-zero figure instead. A genuinely full volume still fails at write time.
    async fn statfs_impl(&self) -> (u64, u64, u64, u64, u64, u32) {
        const BSIZE: u64 = 4096;
        const FALLBACK_TOTAL: u64 = 128 * 1024 * 1024 * 1024;
        const FALLBACK_FREE: u64 = 64 * 1024 * 1024 * 1024;

        let mut total = FALLBACK_TOTAL;
        let mut free = FALLBACK_FREE;
        let mut tfiles = 0u64;
        let mut ffiles = 0u64;

        if let Ok(root_fh) = self.file_handle(ROOT_INODE).await {
            let stats = {
                let mut client = self.nfs_client.lock().await;
                match client.as_mut() {
                    Some(c) => match crate::nfs::fsstat(c, &root_fh).await {
                        Ok(s) => Some(s),
                        Err(_) => {
                            // Timed out or desynced: a late FSSTAT reply would be read
                            // as the next caller's own, so drop the client and let the
                            // next operation redial (statfs itself still answers with
                            // the fallback figures below).
                            *client = None;
                            None
                        }
                    },
                    None => None,
                }
            };
            if let Some((t, f, a, tf, ff)) = stats {
                if t > 0 {
                    total = t;
                }
                // Some Android servers leave abytes/fbytes at zero.
                let avail = if a > 0 { a } else { f };
                if avail > 0 {
                    free = avail;
                }
                (tfiles, ffiles) = (tf, ff);
            }
        }

        let blocks = total / BSIZE;
        let bfree = free / BSIZE;
        (blocks, bfree, bfree, tfiles, ffiles, BSIZE as u32)
    }
}

impl Filesystem for PhoneFs {
    fn init(&mut self, _req: &Request, config: &mut KernelConfig) -> std::io::Result<()> {
        // Keep the kernel from building requests larger than the phone will accept.
        // `iosize` already caps macFUSE; these cap the negotiated FUSE sizes too, so a
        // write, or a read (including readahead), never arrives larger than MAX_IO. The
        // NFS layer chunks as well, so an oversized request here is belt and braces.
        let _ = config.set_max_write(MAX_IO as u32);
        let _ = config.set_max_readahead(MAX_IO as u32);

        // Best-effort connect. Aborting here on a transient failure (the phone's File Station
        // momentarily unreachable right after the handshake, e.g. "No route to host" while its
        // NFS service wakes) made `fuser::mount` return an error, so the helper exited and the
        // supervisor respawned it every couple of seconds — the volume only became readable after
        // several of those restarts ("needs a second mount"). Keeping the session up instead lets
        // the first real operation heal the connection through `reconnecting` (which redoes the
        // handshake with fresh ports), so one mount end state is readable.
        if let Err(e) = self.runtime.block_on(self.ensure_connected()) {
            tracing::warn!("files: initial NFS connect failed ({e:#}); connecting on first use");
        }
        Ok(())
    }

    fn destroy(&self) {
        // The NFS connection will be dropped when the filesystem is dropped
    }

    fn getattr(&self, _req: &Request, ino: INodeNo, _fh: Option<FileHandle>, reply: ReplyAttr) {
        match self
            .runtime
            .block_on(self.reconnecting(|| self.get_attr_impl(ino.into())))
        {
            Ok(attr) => reply.attr(&ATTR_TTL, &attr),
            Err(e) => {
                tracing::error!(%ino, %e, "getattr failed");
                reply.error(Errno::EIO);
            }
        }
    }

    fn lookup(&self, _req: &Request, parent: INodeNo, name: &OsStr, reply: ReplyEntry) {
        match self
            .runtime
            .block_on(self.reconnecting(|| self.lookup_impl(parent.into(), name)))
        {
            Ok((attr, _ino)) => reply.entry(&ENTRY_TTL, &attr, Generation(0)),
            Err(e) => {
                // A miss is normal: Finder probes "._<name>" sidecars that do not
                // exist on the phone. Keep it out of the error log.
                tracing::debug!(%parent, name = ?name, %e, "lookup miss");
                reply.error(Errno::ENOENT);
            }
        }
    }

    fn open(&self, _req: &Request, ino: INodeNo, flags: OpenFlags, _create: bool, reply: ReplyOpen) {
        // An open with O_TRUNC (an overwrite) must empty the file first, otherwise
        // writing fewer bytes than before would leave the old trailing data behind.
        if flags.0 & libc::O_TRUNC != 0 {
            if let Err(e) = self.runtime.block_on(
                self.reconnecting(|| self.setattr_impl(ino.into(), None, None, None, Some(0), None, None)),
            ) {
                tracing::error!(%ino, %e, "truncate on open failed");
                reply.error(errno_from(&e));
                return;
            }
        }
        reply.opened(FileHandle(0), fuser::FopenFlags::empty());
    }

    fn read(
        &self,
        _req: &Request,
        ino: INodeNo,
        _fh: FileHandle,
        offset: u64,
        size: u32,
        _flags: OpenFlags,
        _lock_owner: Option<LockOwner>,
        reply: ReplyData,
    ) {
        match self
            .runtime
            .block_on(self.reconnecting(|| self.read_impl(ino.into(), offset, size)))
        {
            Ok(data) => reply.data(&data),
            Err(e) => {
                tracing::error!(%ino, e = tracing::field::display(format_args!("{e:#}")), "read failed");
                reply.error(Errno::EIO);
            }
        }
    }

    fn readdir(
        &self,
        _req: &Request,
        ino: INodeNo,
        _fh: FileHandle,
        offset: u64,
        mut reply: ReplyDirectory,
    ) {
        // Fetch the listing (the only network step) through the reconnect helper; the
        // reply is then filled outside it because a `reply` borrow cannot escape the
        // retry closure.
        let outcome = self
            .runtime
            .block_on(self.reconnecting(|| self.readdir_impl(ino.into())));
        match outcome {
            Ok(entries) => {
                for (i, entry) in entries.iter().enumerate().skip(offset as usize) {
                    // fuser's ReplyDirectory::add returns bool (true = buffer full).
                    let name = OsStr::from_bytes(&entry.name);
                    if reply.add(INodeNo(entry.ino), i as u64 + 1, entry.kind, name) {
                        break; // buffer full
                    }
                }
                reply.ok();
            }
            Err(e) => {
                tracing::error!(%ino, %e, "readdir failed");
                reply.error(Errno::EIO);
            }
        }
    }

    fn readlink(&self, _req: &Request, _ino: INodeNo, reply: fuser::ReplyData) {
        // Not implemented - readlink not needed for basic browsing
        reply.error(Errno::EINVAL);
    }

    fn write(
        &self,
        _req: &Request,
        ino: INodeNo,
        _fh: FileHandle,
        offset: u64,
        data: &[u8],
        _write_flags: WriteFlags,
        _flags: OpenFlags,
        _lock_owner: Option<LockOwner>,
        reply: ReplyWrite,
    ) {
        // Retry through the reconnect helper like reads: a WRITE that timed out or
        // whose reply was lost may or may not have landed, but rewriting the same
        // bytes at the same offset is idempotent (NFS WRITE is positional), so
        // redialing and resending this chunk is safe. Without the retry the first
        // chunk on a fresh-but-stale connection eats a 15 s RPC timeout and Finder
        // aborts the whole copy with EIO (error -50, zero-byte file left behind);
        // `dd` only survived because the kernel requeues failed writes.
        match self.runtime.block_on(self.reconnecting(|| self.write_impl(ino.into(), offset, data))) {
            Ok(n) => reply.written(n),
            Err(e) => {
                self.runtime.block_on(self.note_link_loss(&e));
                tracing::error!(%ino, offset, e = tracing::field::display(format_args!("{e:#}")), "write failed");
                reply.error(errno_from(&e));
            }
        }
    }

    fn flush(&self, _req: &Request, ino: INodeNo, _fh: FileHandle, _lock_owner: LockOwner, reply: ReplyEmpty) {
        // Called on every close(). Flush the file's buffered (UNSTABLE) writes to the phone.
        // A failure must not fail the close itself, so it is only logged.
        if let Err(e) = self.runtime.block_on(self.commit_impl(ino.into())) {
            self.runtime.block_on(self.note_link_loss(&e));
            tracing::warn!(%ino, %e, "commit on close failed");
        }
        reply.ok();
    }

    fn fsync(&self, _req: &Request, ino: INodeNo, _fh: FileHandle, _datasync: bool, reply: ReplyEmpty) {
        match self.runtime.block_on(self.commit_impl(ino.into())) {
            Ok(()) => reply.ok(),
            Err(e) => {
                self.runtime.block_on(self.note_link_loss(&e));
                tracing::warn!(%ino, %e, "commit on fsync failed");
                reply.error(errno_from(&e));
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn setattr(
        &self,
        _req: &Request,
        ino: INodeNo,
        mode: Option<u32>,
        uid: Option<u32>,
        gid: Option<u32>,
        size: Option<u64>,
        atime: Option<TimeOrNow>,
        mtime: Option<TimeOrNow>,
        _ctime: Option<SystemTime>,
        _fh: Option<FileHandle>,
        _crtime: Option<SystemTime>,
        _chgtime: Option<SystemTime>,
        _bkuptime: Option<SystemTime>,
        _flags: Option<BsdFileFlags>,
        _kill_suid_gid: bool,
        reply: ReplyAttr,
    ) {
        // "Now" becomes the client's current time; the phone has no better idea of it.
        let resolve = |t: Option<TimeOrNow>| match t {
            Some(TimeOrNow::SpecificTime(t)) => Some(t),
            Some(TimeOrNow::Now) => Some(SystemTime::now()),
            None => None,
        };
        let (atime, mtime) = (resolve(atime), resolve(mtime));
        match self
            .runtime
            .block_on(self.setattr_impl(ino.into(), mode, uid, gid, size, atime, mtime))
        {
            Ok(attr) => reply.attr(&ATTR_TTL, &attr),
            Err(e) => {
                self.runtime.block_on(self.note_link_loss(&e));
                tracing::error!(%ino, %e, "setattr failed");
                reply.error(errno_from(&e));
            }
        }
    }

    // Extended attributes live in a session-local store (see the `xattrs` field):
    // Finder copies `com.apple.FinderInfo` onto the destination before writing any
    // data and aborts the whole copy (error -50) when setxattr fails, which the
    // fuser default answered with ENOSYS.
    fn setxattr(
        &self,
        _req: &Request,
        ino: INodeNo,
        name: &OsStr,
        value: &[u8],
        flags: i32,
        _position: u32,
        reply: ReplyEmpty,
    ) {
        use std::os::unix::ffi::OsStrExt;
        let key = (ino.into(), name.as_bytes().to_vec());
        let mut store = self.xattrs.blocking_lock();
        // XATTR_CREATE (0x1): fail if the attribute already exists.
        if flags & 0x1 != 0 && store.contains_key(&key) {
            reply.error(Errno::EEXIST);
            return;
        }
        store.insert(key, value.to_vec());
        reply.ok();
    }

    fn getxattr(&self, _req: &Request, ino: INodeNo, name: &OsStr, size: u32, reply: ReplyXattr) {
        use std::os::unix::ffi::OsStrExt;
        // macOS calls it ENOATTR, Linux ENODATA (same errno semantics).
        #[cfg(target_os = "macos")]
        const NO_XATTR: Errno = Errno::ENOATTR;
        #[cfg(not(target_os = "macos"))]
        const NO_XATTR: Errno = Errno::ENODATA;
        let store = self.xattrs.blocking_lock();
        match store.get(&(ino.into(), name.as_bytes().to_vec())) {
            Some(value) if size == 0 => reply.size(value.len() as u32),
            Some(value) if (value.len() as u32) <= size => reply.data(value),
            Some(_) => reply.error(Errno::ERANGE),
            None => reply.error(NO_XATTR),
        }
    }

    fn listxattr(&self, _req: &Request, ino: INodeNo, size: u32, reply: ReplyXattr) {
        let ino: u64 = ino.into();
        let store = self.xattrs.blocking_lock();
        let mut names: Vec<u8> = Vec::new();
        for (key, _) in store.iter() {
            if key.0 == ino {
                names.extend_from_slice(&key.1);
                names.push(0);
            }
        }
        if size == 0 {
            reply.size(names.len() as u32);
        } else if (names.len() as u32) <= size {
            reply.data(&names);
        } else {
            reply.error(Errno::ERANGE);
        }
    }

    fn removexattr(&self, _req: &Request, ino: INodeNo, name: &OsStr, reply: ReplyEmpty) {
        use std::os::unix::ffi::OsStrExt;
        #[cfg(target_os = "macos")]
        const NO_XATTR: Errno = Errno::ENOATTR;
        #[cfg(not(target_os = "macos"))]
        const NO_XATTR: Errno = Errno::ENODATA;
        let mut store = self.xattrs.blocking_lock();
        if store.remove(&(ino.into(), name.as_bytes().to_vec())).is_some() {
            reply.ok();
        } else {
            reply.error(NO_XATTR);
        }
    }

    fn create(
        &self,
        _req: &Request,
        parent: INodeNo,
        name: &OsStr,
        mode: u32,
        _umask: u32,
        _flags: i32,
        _kill_suid_gid: bool,
        _owner: Owner,
        reply: ReplyCreate,
    ) {
        match self.runtime.block_on(self.create_impl(parent.into(), name, mode, false)) {
            Ok((attr, ino)) => {
                reply.created(&ATTR_TTL, &attr, Generation(0), FileHandle(ino), fuser::FopenFlags::empty())
            }
            Err(e) => {
                self.runtime.block_on(self.note_link_loss(&e));
                tracing::error!(%parent, name = ?name, %e, "create failed");
                reply.error(errno_from(&e));
            }
        }
    }

    fn mkdir(
        &self,
        _req: &Request,
        parent: INodeNo,
        name: &OsStr,
        mode: u32,
        _umask: u32,
        _owner: Owner,
        reply: ReplyEntry,
    ) {
        match self.runtime.block_on(self.create_impl(parent.into(), name, mode, true)) {
            Ok((attr, _ino)) => reply.entry(&ENTRY_TTL, &attr, Generation(0)),
            Err(e) => {
                self.runtime.block_on(self.note_link_loss(&e));
                tracing::error!(%parent, name = ?name, %e, "mkdir failed");
                reply.error(errno_from(&e));
            }
        }
    }

    fn unlink(&self, _req: &Request, parent: INodeNo, name: &OsStr, reply: ReplyEmpty) {
        match self.runtime.block_on(self.remove_impl(parent.into(), name, false)) {
            Ok(()) => reply.ok(),
            Err(e) => {
                self.runtime.block_on(self.note_link_loss(&e));
                tracing::error!(%parent, name = ?name, %e, "unlink failed");
                reply.error(errno_from(&e));
            }
        }
    }

    fn rmdir(&self, _req: &Request, parent: INodeNo, name: &OsStr, reply: ReplyEmpty) {
        match self.runtime.block_on(self.remove_impl(parent.into(), name, true)) {
            Ok(()) => reply.ok(),
            Err(e) => {
                self.runtime.block_on(self.note_link_loss(&e));
                tracing::error!(%parent, name = ?name, %e, "rmdir failed");
                reply.error(errno_from(&e));
            }
        }
    }

    fn rename(
        &self,
        _req: &Request,
        parent: INodeNo,
        name: &OsStr,
        newparent: INodeNo,
        newname: &OsStr,
        _flags: RenameFlags,
        _owner: Option<Owner>,
        reply: ReplyEmpty,
    ) {
        match self
            .runtime
            .block_on(self.rename_impl(parent.into(), name, newparent.into(), newname))
        {
            Ok(()) => reply.ok(),
            Err(e) => {
                self.runtime.block_on(self.note_link_loss(&e));
                tracing::error!(%parent, name = ?name, %e, "rename failed");
                reply.error(errno_from(&e));
            }
        }
    }

    fn statfs(&self, _req: &Request, _ino: INodeNo, reply: fuser::ReplyStatfs) {
        // Report the phone's real free space; a zero figure makes Finder refuse to
        // copy with "there isn't enough free space".
        let (blocks, bfree, bavail, files, ffree, bsize) = self.runtime.block_on(self.statfs_impl());
        reply.statfs(blocks, bfree, bavail, files, ffree, bsize, 255, bsize);
    }
}


/// Mount the phone's storage at `/Volumes/<volname>`.
///
/// Mounting under `/Volumes` (rather than an arbitrary path) is what makes the
/// volume appear in Finder's sidebar: Finder lists the volumes the system
/// exposes there. The setuid `mount_macfuse` helper creates and removes that
/// directory itself, so we must not try to create it (the user cannot write to
/// `/Volumes`).
pub async fn mount_phone(
    identity: NfsIdentity,
    phone_ip: String,
    mount_port: u16,
    nfs_port: u16,
    phone_fingerprint: String,
    export_path: String,
    volname: &str,
) -> Result<()> {
    let mountpoint = PathBuf::from("/Volumes").join(volname);

    // volname sets the display name Finder shows; `local` keeps it in the
    // sidebar. nobrowse is intentionally not set so the volume stays browsable.
    // Not mounted read-only: the write callbacks below push changes to the phone,
    // so Finder can paste/create/delete on the volume.
    let mut config = Config::default();
    config.mount_options = vec![
        #[cfg(not(target_os = "macos"))]
        MountOption::AutoUnmount,
        MountOption::FSName(volname.to_owned()),
        MountOption::CUSTOM(format!("volname={volname}")),
        MountOption::CUSTOM("local".to_string()),
        // macFUSE sizes FUSE read/write requests by this value. The phone resets the
        // connection on a single request near 1 MiB (measured: 512 KiB is served, 1 MiB
        // drops the link); a dropped link costs a reconnect that can exceed 10 s, so a
        // 1 MiB I/O size made even tiny copies stall. 256 KiB stays inside what the phone
        // serves while still moving far more than a page per round trip.
        MountOption::CUSTOM(format!("iosize={MAX_IO}")),
    ];
    config.acl = SessionACL::All;
    // Several event-loop threads so the kernel's parallel metadata requests are
    // not serialised behind one another (fuser defaults to a single thread).
    config.n_threads = Some(4);

    // Run the FUSE session on a dedicated OS thread with its own tokio runtime.
    //
    // fuser answers the kernel's FUSE_INIT handshake and runs every filesystem
    // callback on threads it spawns itself. Those threads must not sit inside a
    // tokio runtime context, otherwise the callbacks' `Handle::block_on` panics
    // with "Cannot start a runtime from within a runtime". A plain thread plus a
    // runtime owned here keeps that guarantee, and `fuser::mount` blocks on it
    // until the volume is unmounted.
    let (tx, rx) = tokio::sync::oneshot::channel();
    let mountpoint_for_mount = mountpoint.clone();
    std::thread::Builder::new()
        .name("fuser-mount".to_string())
        .spawn(move || {
            let rt = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
                Ok(rt) => rt,
                Err(e) => {
                    let _ = tx.send(Err(anyhow::Error::from(e).context("build filesystem runtime")));
                    return;
                }
            };
            let fs = PhoneFs::new(
                identity,
                phone_ip,
                mount_port,
                nfs_port,
                phone_fingerprint,
                export_path,
                rt.handle().clone(),
            );
            let result = fuser::mount(fs, &mountpoint_for_mount, &config).context("fuser mount");
            tracing::debug!("mount thread: fuser::mount returned: {result:?}");
            let _ = tx.send(result);
            // Keep the runtime alive for as long as the session was running.
            drop(rt);
        })
        .context("spawn mount thread")?;

    rx.await.context("mount thread ended unexpectedly")?
}

/// Map an NFS file type to the FUSE file type.
fn fattr_kind(type_: ftype3) -> FileType {
    match type_ {
        ftype3::NF3DIR => FileType::Directory,
        ftype3::NF3LNK => FileType::Symlink,
        _ => FileType::RegularFile,
    }
}

/// Pick an errno for a failed NFS call so Finder shows a meaningful reason (e.g.
/// "no space" for NFS3ERR_NOSPC) instead of a generic I/O error. The NFS status
/// is carried in the error's debug text produced by the `nfs` helpers.
fn errno_from(e: &anyhow::Error) -> Errno {
    let debug = format!("{e:?}");
    if debug.contains("NFS3ERR_NOENT") {
        Errno::ENOENT
    } else if debug.contains("NFS3ERR_ACCES") {
        Errno::EACCES
    } else if debug.contains("NFS3ERR_PERM") {
        Errno::EPERM
    } else if debug.contains("NFS3ERR_EXIST") {
        Errno::EEXIST
    } else if debug.contains("NFS3ERR_NOTDIR") {
        Errno::ENOTDIR
    } else if debug.contains("NFS3ERR_ISDIR") {
        Errno::EISDIR
    } else if debug.contains("NFS3ERR_NOTEMPTY") {
        Errno::ENOTEMPTY
    } else if debug.contains("NFS3ERR_ROFS") {
        Errno::EROFS
    } else if debug.contains("NFS3ERR_NOSPC") {
        Errno::ENOSPC
    } else if debug.contains("NFS3ERR_INVAL") {
        Errno::EINVAL
    } else {
        Errno::EIO
    }
}
