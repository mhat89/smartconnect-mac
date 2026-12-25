# Phone-storage mount via launchd (macOS)

## What

`smartconnectd` now starts the `smartconnect-files mount` process through launchd
(`launchctl submit -l app.smartconnect.mac.files-mount`) instead of spawning it directly,
and supervises it by label (`launchctl list` / `launchctl remove`) on macOS. Linux keeps
the direct-child spawn.

## Why

Mounting from the app failed with:

```
MFMount(): File system extension not enabled
```

even though macFUSE (local) was enabled in System Settings and its FSKit module was
running. The same binary mounted fine from a terminal under an identical environment
(cwd, stdin, env). The difference is the responsible process: a child of the bundled,
ad-hoc-signed daemon inherits SmartConnect.app as responsible process, and macFUSE's
FSKit launch service rejects mounts from such a bundled client with the generic
"not enabled" error. A launchd-submitted job has launchd as responsible process and
mounts normally (verified: `mount` shows `(macfuse, local, fskit, mounted by …)` and
the volume lists the phone's folders).

## How

- `src/files_mount.rs`: on macOS, `spawn_mount` runs
  `launchctl submit -l app.smartconnect.mac.files-mount -o/-e <files log> -- <bin> mount --volname <name>`
  after removing any stale job record; `launchd_pid()` parses `launchctl list`;
  `launchctl_was_running` tracks exits between polls (the launchd analogue of the
  `Child` slot); `stop_child`/`unmount` remove the job (SIGTERM → the files process
  unmounts cleanly), falling back to SIGKILL + `diskutil unmount force` as before.
- Backoff, `volume_live()` probing, manifest handling, and status reporting are
  unchanged and work off the same state.

## Verification

- Release daemon rebuilt warning-free, installed into the bundle, re-signed.
- On a real phone (macOS 15.8.5, macFUSE 5.5.0): the app's auto-mount established a
  readable `/Volumes/<phone>` volume via the launchd job. A first attempt whose NFS
  connection was momentarily unreachable (`No route to host`) came up as a phantom
  mount; the supervisor's existing not-readable restart recovered it.
