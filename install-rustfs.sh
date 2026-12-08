#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# RustFS Standalone HTTPS Setup Script for Ubuntu (Veeam Immutable Repository)
# - Auto-provisions raw disk with LVM + XFS mounted at /s3
# - Installs RustFS native binary with systemd & IPv4 bindings (0.0.0.0)
# - Generates 10-year SAN self-signed TLS cert & trusts it locally
# ==============================================================================

MOUNT_POINT="/s3"
DATA_DIR="/s3/data"
LOG_DIR="/var/log/rustfs"
CONFIG_DIR="/etc/rustfs"
TLS_DIR="/etc/rustfs/tls"
ENV_FILE="/etc/default/rustfs"
SERVICE_FILE="/etc/systemd/system/rustfs.service"
VG_NAME="vg_s3"
LV_NAME="lv_s3"

TARGET_DISK=""
FQDN=""
IP_ADDR=""
CERT_COUNTRY="AE"
CERT_ORG="QCloud Internal"
ACCESS_KEY=""
SECRET_KEY=""
AUTO_YES="false"

usage() {
  cat <<EOF
Usage: sudo bash $0 [OPTIONS]

Optional Flags (auto-detected if omitted):
  -d, --disk <device>        Raw disk to initialize with LVM + XFS (e.g., /dev/sdb)
  -f, --fqdn <fqdn>          Server FQDN for hostname, SAN cert, and RustFS domain
  -i, --ip <ipv4>            Server IPv4 address for SAN certificate
  -o, --org <name>           Certificate Organization name (default: "QCloud Internal")
  -c, --country <code>       2-letter Certificate Country code (default: "AE")
      --access-key <key>     Custom S3 Access Key (auto-generated if omitted)
      --secret-key <key>     Custom S3 Secret Key (auto-generated if omitted)
  -y, --yes                  Skip interactive confirmation prompt
  -h, --help                 Show this help message
EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--disk)       TARGET_DISK="$2"; shift 2 ;;
    -f|--fqdn)       FQDN="$2"; shift 2 ;;
    -i|--ip)         IP_ADDR="$2"; shift 2 ;;
    -o|--org)        CERT_ORG="$2"; shift 2 ;;
    -c|--country)    CERT_COUNTRY="$2"; shift 2 ;;
    --access-key)    ACCESS_KEY="$2"; shift 2 ;;
    --secret-key)    SECRET_KEY="$2"; shift 2 ;;
    -y|--yes)        AUTO_YES="true"; shift ;;
    -h|--help)       usage ;;
    *)               echo "[ERROR] Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "[ERROR] Run this script as root (e.g., via sudo)." >&2
  exit 1
fi

# ------------------------------------------------------------------------------
# 1. Auto-detect Hostname, Primary IPv4, and Unused Raw Disk
# ------------------------------------------------------------------------------
if [[ -z "$FQDN" ]]; then
  FQDN="$(hostname -f 2>/dev/null || hostname)"
else
  hostnamectl set-hostname "$FQDN"
fi
SHORT_HOST="${FQDN%%.*}"

if [[ -z "$IP_ADDR" ]]; then
  IP_ADDR="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i=="src") print $(i+1)}' | head -n1)"
  if [[ -z "$IP_ADDR" ]]; then
    IP_ADDR="$(hostname -I | awk '{print $1}')"
  fi
fi

detect_raw_disk() {
  local candidates=()
  for dev_path in /sys/block/*; do
    local dev
    dev="$(basename "$dev_path")"
    # Skip virtual, loop, optical, device-mapper, and raid devices
    [[ "$dev" =~ ^(loop|ram|sr|dm-|md|fd|zram) ]] && continue
    local full_dev="/dev/${dev}"
    [[ ! -b "$full_dev" ]] && continue
    # Must have no child partitions
    local part_count
    part_count="$(lsblk -no NAME "$full_dev" | wc -l)"
    [[ "$part_count" -gt 1 ]] && continue
    # Must have no existing filesystem or LVM signature
    if ! blkid "$full_dev" >/dev/null 2>&1; then
      candidates+=("$full_dev")
    fi
  done

  if [[ ${#candidates[@]} -eq 1 ]]; then
    echo "${candidates[0]}"
  elif [[ ${#candidates[@]} -gt 1 ]]; then
    echo "[ERROR] Multiple unused disks detected: ${candidates[*]}. Specify one with --disk /dev/sdX." >&2
    exit 1
  else
    echo ""
  fi
}

if ! mountpoint -q "$MOUNT_POINT"; then
  if [[ -z "$TARGET_DISK" ]]; then
    TARGET_DISK="$(detect_raw_disk)"
  fi
  if [[ -z "$TARGET_DISK" || ! -b "$TARGET_DISK" ]]; then
    echo "[ERROR] No uninitialized raw disk found and $MOUNT_POINT is not mounted. Pass --disk /dev/sdX." >&2
    exit 1
  fi
  # Safety check: ensure target disk does not hold the root filesystem
  ROOT_DISK="$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null | head -n1)"
  if [[ -n "$ROOT_DISK" && "$TARGET_DISK" == "/dev/${ROOT_DISK}" ]]; then
    echo "[ERROR] Refusing to format OS disk $TARGET_DISK." >&2
    exit 1
  fi
fi

echo "=================================================================="
echo " RustFS Deployment Summary"
echo "------------------------------------------------------------------"
echo " FQDN / Hostname : ${FQDN} (${SHORT_HOST})"
echo " IPv4 Address    : ${IP_ADDR}"
if mountpoint -q "$MOUNT_POINT"; then
  echo " Storage Target  : ${MOUNT_POINT} (already mounted)"
else
  echo " Storage Target  : ${TARGET_DISK} -> LVM (${VG_NAME}/${LV_NAME}) -> XFS -> ${MOUNT_POINT}"
fi
echo "=================================================================="

if [[ "$AUTO_YES" != "true" ]]; then
  if [[ -r /dev/tty ]]; then
    read -r -p "Proceed with installation? [y/N]: " CONFIRM < /dev/tty
    if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
      echo "Aborted."
      exit 0
    fi
  else
    echo "[ERROR] Non-interactive shell detected. Re-run with --yes (-y)." >&2
    exit 1
  fi
fi

# ------------------------------------------------------------------------------
# 2. Install Required Packages & Sync Time
# ------------------------------------------------------------------------------
echo "[1/8] Installing required packages and configuring NTP..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq wget unzip openssl chrony ca-certificates xfsprogs curl lvm2
systemctl enable --now chrony

# ------------------------------------------------------------------------------
# 3. Provision LVM + XFS Storage at /s3
# ------------------------------------------------------------------------------
echo "[2/8] Configuring LVM and XFS filesystem at ${MOUNT_POINT}..."
mkdir -p "$MOUNT_POINT"

if ! mountpoint -q "$MOUNT_POINT"; then
  pvcreate -ff -y "$TARGET_DISK"
  vgcreate "$VG_NAME" "$TARGET_DISK"
  lvcreate -y -l 100%FREE -n "$LV_NAME" "$VG_NAME"

  LV_PATH="/dev/${VG_NAME}/${LV_NAME}"
  mkfs.xfs -f "$LV_PATH"

  LV_UUID="$(blkid -s UUID -o value "$LV_PATH")"
  if ! grep -q "$LV_UUID" /etc/fstab; then
    echo "UUID=${LV_UUID} ${MOUNT_POINT} xfs defaults,noatime 0 2" >> /etc/fstab
  fi
  mount -a
fi

# ------------------------------------------------------------------------------
# 4. Create Service User & Directories (with 0755 traversal on /s3)
# ------------------------------------------------------------------------------
echo "[3/8] Creating rustfs user and storage directories..."
if ! id -u rustfs >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin rustfs
fi

mkdir -p "$DATA_DIR" "$LOG_DIR" "$TLS_DIR"

# /s3 must be 755 so the non-root rustfs user can traverse into /s3/data
chmod 755 "$MOUNT_POINT"
chown -R rustfs:rustfs "$DATA_DIR" "$LOG_DIR" "$CONFIG_DIR"
chmod 750 "$DATA_DIR" "$LOG_DIR" "$CONFIG_DIR"

# ------------------------------------------------------------------------------
# 5. Download & Install RustFS Binary
# ------------------------------------------------------------------------------
echo "[4/8] Downloading and installing RustFS binary..."
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)  RUSTFS_ARCH="x86_64" ;;
  aarch64) RUSTFS_ARCH="aarch64" ;;
  *)       echo "[ERROR] Unsupported CPU architecture: $ARCH" >&2; exit 1 ;;
esac

TMP_ZIP="$(mktemp /tmp/rustfs-XXXXXX.zip)"
wget -qO "$TMP_ZIP" "https://dl.rustfs.com/artifacts/rustfs/release/rustfs-linux-${RUSTFS_ARCH}-musl-latest.zip"
unzip -oq "$TMP_ZIP" -d /usr/local/bin/
chmod +x /usr/local/bin/rustfs
rm -f "$TMP_ZIP"

# ------------------------------------------------------------------------------
# 6. Generate 10-Year Self-Signed TLS Certificate with SANs
# ------------------------------------------------------------------------------
echo "[5/8] Generating self-signed TLS certificate with DNS & IP SANs..."
if [[ "$FQDN" != "$SHORT_HOST" ]]; then
  SAN_LIST="DNS:${FQDN},DNS:${SHORT_HOST},IP:${IP_ADDR}"
else
  SAN_LIST="DNS:${FQDN},IP:${IP_ADDR}"
fi

openssl req -x509 -nodes -days 3650 -newkey rsa:4096 \
  -keyout "${TLS_DIR}/rustfs_key.pem" \
  -out "${TLS_DIR}/rustfs_cert.pem" \
  -subj "/C=${CERT_COUNTRY}/O=${CERT_ORG}/CN=${FQDN}" \
  -addext "subjectAltName=${SAN_LIST}" >/dev/null 2>&1

chown -R rustfs:rustfs "$TLS_DIR"
chmod 600 "${TLS_DIR}/rustfs_key.pem"
chmod 644 "${TLS_DIR}/rustfs_cert.pem"

# Copy to system CA store (world-readable for easy scp to Windows Veeam server)
cp "${TLS_DIR}/rustfs_cert.pem" /usr/local/share/ca-certificates/rustfs-local.crt
chmod 644 /usr/local/share/ca-certificates/rustfs-local.crt
update-ca-certificates >/dev/null

# ------------------------------------------------------------------------------
# 7. Configure Credentials & Environment File (/etc/default/rustfs)
# ------------------------------------------------------------------------------
echo "[6/8] Writing ${ENV_FILE}..."
if [[ -z "$ACCESS_KEY" ]]; then
  ACCESS_KEY="$(openssl rand -hex 10 | tr 'a-f' 'A-F')"
fi
if [[ -z "$SECRET_KEY" ]]; then
  SECRET_KEY="$(openssl rand -hex 24)"
fi

if [[ -f "$ENV_FILE" ]]; then
  cp "$ENV_FILE" "${ENV_FILE}.bak.$(date +%Y%m%d%H%M%S)"
fi

cat > "$ENV_FILE" <<EOF
RUSTFS_VOLUMES="${DATA_DIR}"
RUSTFS_ADDRESS="0.0.0.0:9000"
RUSTFS_CONSOLE_ADDRESS="0.0.0.0:9001"
RUSTFS_CONSOLE_ENABLE="true"
RUSTFS_SERVER_DOMAINS="${FQDN}"
RUSTFS_TLS_PATH="${TLS_DIR}"
RUSTFS_ACCESS_KEY="${ACCESS_KEY}"
RUSTFS_SECRET_KEY="${SECRET_KEY}"
RUSTFS_OBS_LOG_DIRECTORY="${LOG_DIR}"
EOF

chown root:rustfs "$ENV_FILE"
chmod 640 "$ENV_FILE"

# ------------------------------------------------------------------------------
# 8. Configure systemd Service & Firewall
# ------------------------------------------------------------------------------
echo "[7/8] Configuring systemd service and firewall rules..."
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=RustFS S3-Compatible Object Storage Server
Documentation=https://docs.rustfs.com
After=network-online.target local-fs.target
Wants=network-online.target
RequiresMountsFor=${MOUNT_POINT}

[Service]
Type=simple
User=rustfs
Group=rustfs
EnvironmentFile=${ENV_FILE}
ExecStart=/usr/local/bin/rustfs \$RUSTFS_VOLUMES
Restart=always
RestartSec=5
LimitNOFILE=1048576
LimitNPROC=32768
TasksMax=infinity

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now rustfs

if command -v ufw >/dev/null 2>&1; then
  ufw allow 22/tcp >/dev/null 2>&1 || true
  ufw allow 9000/tcp >/dev/null 2>&1 || true
  ufw allow 9001/tcp >/dev/null 2>&1 || true
fi

# ------------------------------------------------------------------------------
# 9. Verify Service & Health Endpoint
# ------------------------------------------------------------------------------
echo "[8/8] Verifying HTTPS S3 health endpoint..."
sleep 2

if ! systemctl is-active --quiet rustfs; then
  echo "[ERROR] rustfs service failed to start. Check logs:" >&2
  tail -n 30 "${LOG_DIR}"/rustfs*.log 2>/dev/null || journalctl -u rustfs -n 30 --no-pager
  exit 1
fi

curl -fsS --resolve "${FQDN}:9000:${IP_ADDR}" "https://${FQDN}:9000/health" >/dev/null

echo ""
echo "=================================================================="
echo " RustFS Installation Complete!"
echo "=================================================================="
echo " S3 Endpoint (Veeam) : https://${FQDN}:9000"
echo " Web Console URL     : https://${FQDN}:9001"
echo " Access Key          : ${ACCESS_KEY}"
echo " Secret Key          : ${SECRET_KEY}"
echo " Public Cert Path    : /usr/local/share/ca-certificates/rustfs-local.crt"
echo "------------------------------------------------------------------"
echo " Windows Veeam Server Import Command (PowerShell Admin):"
echo "   scp <user>@${IP_ADDR}:/usr/local/share/ca-certificates/rustfs-local.crt C:\\Temp\\rustfs_cert.crt"
echo "   Import-Certificate -FilePath C:\\Temp\\rustfs_cert.crt -CertStoreLocation Cert:\\LocalMachine\\Root"
echo "------------------------------------------------------------------"
echo " Veeam Tip: Set 'Limit object storage consumption to' on the Bucket"
echo " step in Veeam to avoid free-space threshold warnings."
echo "=================================================================="