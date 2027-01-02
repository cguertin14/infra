# Homelab Local Backup

This manually backs up every bound PVC in these namespaces:

- `immich`
- `paperless`
- `obsidianls`
- `home-assistant`

## Run

Requirements: `kubectl` pointed at the cluster, `zstd`, OpenSSL, and Python 3
on the Mac, plus the APFS-encrypted **Homelab Backups** drive mounted.

```sh
bash scripts/backups/homelab-local-backup.sh
```

The default destination is `/Volumes/Homelab Backups/backups`. The script
creates this directory and a dated `homelab-<timestamp>` subdirectory with one
`.tar.zst` archive per PVC and a `backup-info.txt` manifest.

The script detects the Mac's LAN address from the route to the Kubernetes API
endpoint; set `HOMELAB_BACKUP_LAN_IP` only if that detection fails. It starts a
short-lived TLS receiver bound only to that address. Exporter pods send data
directly to the receiver, which compresses it onto the external drive rather
than streaming bulk data through the Kubernetes API server. If macOS asks,
allow incoming Python connections on the private network. The receiver uses a
random per-run token and pinned certificate, and exits when the script ends.

The script prompts before creating temporary Kubernetes resources and checks
pod-to-Mac connectivity before taking snapshots. All selected PVCs currently
use the `ceph-block` StorageClass. Applications stay online, so snapshots are
point-in-time per PVC, not atomic across the set; writes during capture can
make related PVCs differ slightly. Archives are full copies, and media files
may not compress much.
