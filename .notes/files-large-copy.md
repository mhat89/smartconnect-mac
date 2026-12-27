# Large copies through the Finder mount (macOS)

**What:** copying a file over ~100 MB through the macFUSE mount failed mid-copy — Finder
reported *"The operation can't be completed because the device disappeared"*, and afterwards
the volume stayed in the mount table answering ENXIO (*Device not configured*) to every
operation. Small files copied fine.

**How (observed on the user's Mac, 2026-12-27):** the mount process stayed alive throughout
(the daemon supervisor logged no restart), yet `ls` on the volume returned ENXIO — the FSKit
channel between kernel and process was dead. The chain: writes go out UNSTABLE, so the phone
buffers them in volatile memory until the close COMMIT; under a sustained write its File
Station goes quiet, one NFS reply stalls with no bound on it, every other operation queues
behind the single-connection mutex, and the FSKit layer gives up on the session. A second
contributor: the supervisor's readability probe could itself stall >5 s behind a heavy copy
and, after the 65 s startup grace, force-kill a healthy mount — and its SIGKILL-first force
path wedged the FSKit registration, so even respawned mounts phantomed (and spun) the same way.

**Fix:** bound every NFS RPC in `files/src/nfs.rs` (15 s READ/WRITE, 30 s COMMIT; expiry has
`tokio::time::error::Elapsed` in the chain, which `call_failed` in `mount.rs` now treats as a
dropped link — client dropped, next op redials, mount survives). `write_impl` COMMITs every
64 MiB of UNSTABLE writes per file (`uncommitted` counter, reset by `commit_impl`) so the
phone's volatile buffer stays bounded. The supervisor (`src/files_mount.rs`) requires 3
consecutive failed probes before a stuck-restart, and `stop_child` on macOS always tries the
graceful launchd-remove (SIGTERM handler unmounts cleanly) before SIGKILL + `diskutil force`.

**Why not STABLE writes:** marking every WRITE stable would sync per 256 KiB chunk — correct
but slow over Wi-Fi TLS to a phone. Periodic COMMIT keeps the speed and bounds the risk to
64 MiB of volatile data.

**Verification:** unit tests pass; mount verified readable after reinstall (ls rc=0). Follow-up
diagnosis with fuller error chains showed the first WRITE on a fresh mount connection timing
out repeatedly (kernel retries masked it for `dd`, Finder aborted with EIO/error -50), so the
write callback now also goes through `reconnecting()` — rewriting the same bytes at the same
offset after a redial is idempotent. Controlled `dd` writes through the mount after that:
20 MiB in 24 s and 100 MiB in 41 s, full byte counts, no write errors replied, periodic COMMIT
observed at 64 MiB.

**Finder-specific blockers found with `--debug` mount logging** (`SMARTCONNECT_FILES_DEBUG=1`
on the daemon makes the supervisor pass `--debug` to the mount helper):

- Finder's copy sets `com.apple.FinderInfo` on the destination *before* the first write and
  aborts the whole copy (error -50, zero-byte file) when setxattr fails; fuser's default
  replies ENOSYS. xattrs are now served from a session-local in-memory store
  (set/get/list/remove; ENODATA-or-ENOATTR on miss) — NFSv3 has no xattr protocol and the
  phone ignores them.
- Browsing hung forever in STATFS: only READ/WRITE/COMMIT had RPC timeouts, so a stalled
  LOOKUP/FSSTAT spun a FUSE thread in TLS `poll_read` indefinitely until FSKit tore the
  session down. Every NFS RPC is now bounded (15 s, FSSTAT 5 s with fallback figures and the
  client dropped on error so a late reply cannot desync the next caller).
- After the phone dropped the connection at ~1.3 GB, a retry race surfaced as
  `no NFS client` (another thread mid-reconnect) — now treated as a link failure and retried.
  `RECONNECT_GRACE` went 10 s → 20 s so a fresh-ports handshake is not cut off mid-flight.

With those, a Finder copy of the 1.5 GB DMG completed end-to-end — the destination file on
the phone measured exactly the source size (1,529,636,825 bytes). It is slow (~2.7 MB/s:
1 MiB FUSE writes split into 256 KiB NFS chunks at phone RTT, COMMIT every 64 MiB) but
nothing dropped or restarted during the transfer.
