# s3-rustfs

Interactive auto-detect mode (automatically finds the new unformatted disk, primary IPv4, and FQDN, and prompts once before formatting):
curl -fsSL https://raw.githubusercontent.com/bari19/s3-rustfs/main/install-rustfs.sh | sudo bash




Fully unattended mode with explicit parameters:
curl -fsSL https://raw.githubusercontent.com/bari19/s3-rustfs/main/install-rustfs.sh | tr -d '\r' | sudo bash -s -- \
  --disk /dev/sdb \
  --fqdn qmsrmds3bucket.qcloud.internal \
  --ip 10.21.0.181 \
  --yes




Summary of Incorporated Fixes & Safeguards
Safe LVM + XFS Initialization: Validates that the target disk has no existing partitions, filesystems, or root mount before creating vg_s3/lv_s3, formatting as XFS, and persisting the UUID in /etc/fstab.

Directory Traversal Fix: Sets chmod 755 on /s3 so the non-root rustfs user can traverse into /s3/data (0750, rustfs:rustfs).

IPv4 Explicit Binding & Binary Argument: Configures 0.0.0.0:9000 and 0.0.0.0:9001 in /etc/default/rustfs (avoiding IPv6-disabled kernel failures) and passes $RUSTFS_VOLUMES to ExecStart=/usr/local/bin/rustfs $RUSTFS_VOLUMES.

Accessible Certificate Export: Places the generated SAN certificate at /usr/local/share/ca-certificates/rustfs-local.crt (0644) so standard SSH admin accounts can scp it directly to the Windows Veeam server without permission errors.
