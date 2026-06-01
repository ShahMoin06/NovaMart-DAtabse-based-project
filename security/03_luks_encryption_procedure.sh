#!/usr/bin/env bash
# 03_luks_encryption_procedure.sh
# ─────────────────────────────────────────────────────────────────
# NovaMart Data-at-Rest Encryption — LUKS Procedure
#
# Forensic report ne confirm kiya: attacker ne /var/lib/postgresql
# ke files directly read kiye bina database layer se guzre.
# PostgreSQL ke role permissions ka koi faida nahi jab raw files
# readable hon.
#
# Yeh script LUKS2 encryption setup karta hai PostgreSQL data
# directory ke liye. LUKS (Linux Unified Key Setup) kernel-level
# dm-crypt use karta hai — PostgreSQL ko kuch change nahi karna.
#
# IMPORTANT: Yeh procedure offline maintenance window mein karo.
#            Production pe seedha mat chalaao bina backup ke.
#            Estimated downtime: 2-4 hours depending on data size.
#
# Security reference: NIST SP 800-38G Rev.1 (2019) — AES-256-XTS
#                     recommended block cipher mode for disk encryption
#
# Usage (as root):
#   bash security/03_luks_encryption_procedure.sh [--dry-run]
# ─────────────────────────────────────────────────────────────────

set -euo pipefail

# ─────────────────────────────────
# Configuration — environment se override karo
# ─────────────────────────────────
PG_DATA_DIR="${PG_DATA_DIR:-/var/lib/postgresql/16/main}"
PG_VERSION="${PG_VERSION:-16}"
PG_USER="${PG_USER:-postgres}"
BACKUP_DIR="${BACKUP_DIR:-/mnt/backup/pg_data_pre_luks}"
LUKS_DEVICE="${LUKS_DEVICE:-/dev/sdb1}"        # Dedicated disk partition
LUKS_MAPPER_NAME="novamart_pgdata"
LUKS_KEY_FILE="${LUKS_KEY_FILE:-/etc/postgresql/luks_keyfile}"
MOUNT_POINT="/var/lib/postgresql_encrypted"

DRY_RUN="${1:-}"

# ─────────────────────────────────
# Helper functions
# ─────────────────────────────────
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO]  $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN]  $*" >&2; }
err()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $*" >&2; exit 1; }
step() { echo; echo "═══════════════════════════════════════"; echo "  STEP: $*"; echo "═══════════════════════════════════════"; }

run() {
    if [[ "$DRY_RUN" == "--dry-run" ]]; then
        echo "  [DRY-RUN] $*"
    else
        eval "$*"
    fi
}

# ─────────────────────────────────
# Pre-flight checks
# ─────────────────────────────────
step "Pre-flight checks"

[[ $EUID -eq 0 ]] || err "Root permissions chahiye. sudo se chalaao."

command -v cryptsetup >/dev/null 2>&1 || err "cryptsetup install nahi. Karo: apt-get install cryptsetup"
command -v pg_dumpall  >/dev/null 2>&1 || warn "pg_dumpall nahi mila — backup script skip hoga"

log "PostgreSQL data directory: $PG_DATA_DIR"
log "Target LUKS device: $LUKS_DEVICE"
log "Dry run: ${DRY_RUN:-no}"

[[ -b "$LUKS_DEVICE" ]] || err "Block device $LUKS_DEVICE nahi mila. LUKS_DEVICE variable check karo."
[[ -d "$PG_DATA_DIR" ]] || err "PostgreSQL data directory $PG_DATA_DIR nahi mili."

# Check: kya LUKS already configured hai?
if cryptsetup isLuks "$LUKS_DEVICE" 2>/dev/null; then
    warn "$LUKS_DEVICE pe LUKS already configured hai. Re-running will open existing."
    ALREADY_CONFIGURED=true
else
    ALREADY_CONFIGURED=false
fi

# ─────────────────────────────────
# STEP 1: Backup lao — ZAROOR
# ─────────────────────────────────
step "Step 1: Pre-migration backup"

log "BACKUP KI ZAROORAT HAI — encryption ke baad agar kuch gaya toh recovery nahi"

if [[ "$ALREADY_CONFIGURED" == "false" ]]; then
    log "Backup location: $BACKUP_DIR"
    run "mkdir -p '$BACKUP_DIR'"

    # Base backup
    log "pg_basebackup chala raha hoon..."
    run "sudo -u $PG_USER pg_basebackup \
        -D '$BACKUP_DIR/basebackup_$(date +%Y%m%d_%H%M%S)' \
        -Ft -z -P -Xs \
        --checkpoint=fast"

    log "Backup complete. Verify karo ke backup readable hai:"
    run "du -sh '$BACKUP_DIR'"
else
    log "LUKS already configured — backup step skip (already encrypted)"
fi

# ─────────────────────────────────
# STEP 2: PostgreSQL band karo
# ─────────────────────────────────
step "Step 2: Stop PostgreSQL (maintenance window)"

log "PostgreSQL service band karo..."
run "systemctl stop postgresql@${PG_VERSION}-main || pg_ctlcluster $PG_VERSION main stop"

# Wait for all connections to close
log "Connections close hone ka wait..."
run "sleep 5"

# Verify PostgreSQL stopped
if systemctl is-active "postgresql@${PG_VERSION}-main" 2>/dev/null | grep -q "active"; then
    err "PostgreSQL abhi bhi chal raha hai! Manually band karo phir retry karo."
fi
log "PostgreSQL band ho gaya."

# ─────────────────────────────────
# STEP 3: LUKS key generate karo
# ─────────────────────────────────
step "Step 3: LUKS key file generate karo"

if [[ ! -f "$LUKS_KEY_FILE" ]]; then
    log "Key file generate kar raha hoon: $LUKS_KEY_FILE"
    run "dd if=/dev/urandom bs=512 count=4 of='$LUKS_KEY_FILE' 2>/dev/null"
    run "chmod 400 '$LUKS_KEY_FILE'"
    run "chown root:root '$LUKS_KEY_FILE'"
    log "Key file banaya. IMPORTANT: Is key file ka backup ALAG JAGAH rakho!"
    log "  Recommended: encrypted USB drive, locked in server room"
    log "  Key loss = data loss. Koi recovery nahi."
else
    log "Key file already exist karti hai: $LUKS_KEY_FILE"
fi

# Key management documentation generate karo
run "cat > /etc/postgresql/luks_key_management.md << 'KEYDOC'
# NovaMart LUKS Key Management

## Key Location
- Primary key: $LUKS_KEY_FILE (root-only, 400 permissions)
- Backup key: REQUIRED — store encrypted copy offline

## Key Rotation Procedure
1. Generate new key: dd if=/dev/urandom bs=512 count=4 of=/tmp/new_key
2. Add to LUKS: cryptsetup luksAddKey $LUKS_DEVICE /tmp/new_key
3. Remove old key: cryptsetup luksRemoveKey $LUKS_DEVICE $LUKS_KEY_FILE  
4. Move new key: mv /tmp/new_key $LUKS_KEY_FILE
5. Update backups

## Recovery Without Key
NOT POSSIBLE. AES-256-XTS encryption — without the key, data is unrecoverable.
This is the point. Attacker with filesystem access cannot read data.

## NCSA Compliance
Data at rest encrypted per PECA 2016 Section 9 (unauthorized access prevention).
NIST SP 800-38G Rev.1 compliant: AES-256-XTS mode.
KEYDOC"

# ─────────────────────────────────
# STEP 4: LUKS format — agar fresh setup
# ─────────────────────────────────
step "Step 4: LUKS2 format karo (first time only)"

if [[ "$ALREADY_CONFIGURED" == "false" ]]; then
    log "LUKS2 format — AES-256-XTS (NIST SP 800-38G recommended)"
    log "WARNING: YEH DEVICE FORMAT KARTA HAI. Sab data mita deta hai."
    log "Device: $LUKS_DEVICE"

    run "cryptsetup luksFormat \
        --type luks2 \
        --cipher aes-xts-plain64 \
        --key-size 512 \
        --hash sha512 \
        --iter-time 5000 \
        --label novamart_pgdata \
        '$LUKS_DEVICE' \
        '$LUKS_KEY_FILE'"

    log "LUKS format complete."
fi

# ─────────────────────────────────
# STEP 5: LUKS device open karo
# ─────────────────────────────────
step "Step 5: Encrypted device open karo"

if [[ ! -e "/dev/mapper/$LUKS_MAPPER_NAME" ]]; then
    log "Encrypted device open kar raha hoon..."
    run "cryptsetup open \
        --type luks2 \
        '$LUKS_DEVICE' \
        '$LUKS_MAPPER_NAME' \
        --key-file '$LUKS_KEY_FILE'"
fi

log "Encrypted device ready: /dev/mapper/$LUKS_MAPPER_NAME"

# ─────────────────────────────────
# STEP 6: Filesystem create + mount (fresh setup)
# ─────────────────────────────────
step "Step 6: Filesystem aur mount"

if [[ "$ALREADY_CONFIGURED" == "false" ]]; then
    log "ext4 filesystem create kar raha hoon..."
    run "mkfs.ext4 -L pg_data_encrypted /dev/mapper/$LUKS_MAPPER_NAME"
fi

run "mkdir -p '$MOUNT_POINT'"
run "mount /dev/mapper/$LUKS_MAPPER_NAME '$MOUNT_POINT'"
run "chown -R $PG_USER:$PG_USER '$MOUNT_POINT'"
run "chmod 700 '$MOUNT_POINT'"

log "Mounted at: $MOUNT_POINT"

# ─────────────────────────────────
# STEP 7: Data copy (fresh setup only)
# ─────────────────────────────────
step "Step 7: PostgreSQL data copy to encrypted volume"

if [[ "$ALREADY_CONFIGURED" == "false" ]]; then
    log "Data copy kar raha hoon — yeh time le sakta hai..."
    run "rsync -avz --progress \
        '$PG_DATA_DIR/' \
        '$MOUNT_POINT/' \
        --exclude='postmaster.pid'"

    log "Copy complete. Verify karo:"
    run "du -sh '$PG_DATA_DIR' '$MOUNT_POINT'"

    # Purana directory rename karo (delete mat karo abhi)
    log "Purana data directory rename kar raha hoon (backup ke taur pe)..."
    run "mv '$PG_DATA_DIR' '${PG_DATA_DIR}_pre_luks_backup'"
fi

# Symlink banao — PostgreSQL ko pata nahi chale ga ke data directory badli
run "ln -sfn '$MOUNT_POINT' '$PG_DATA_DIR'"
log "Symlink created: $PG_DATA_DIR -> $MOUNT_POINT"

# ─────────────────────────────────
# STEP 8: /etc/crypttab — auto-mount on boot
# ─────────────────────────────────
step "Step 8: /etc/crypttab configure karo (boot pe auto-open)"

CRYPTTAB_ENTRY="$LUKS_MAPPER_NAME  $LUKS_DEVICE  $LUKS_KEY_FILE  luks,noearly"

if ! grep -q "$LUKS_MAPPER_NAME" /etc/crypttab 2>/dev/null; then
    run "echo '$CRYPTTAB_ENTRY' >> /etc/crypttab"
    log "crypttab entry add ki."
else
    log "crypttab entry already hai."
fi

# /etc/fstab — mount point
FSTAB_ENTRY="/dev/mapper/$LUKS_MAPPER_NAME  $MOUNT_POINT  ext4  defaults,nofail  0  2"
if ! grep -q "$LUKS_MAPPER_NAME" /etc/fstab 2>/dev/null; then
    run "echo '$FSTAB_ENTRY' >> /etc/fstab"
    log "fstab entry add ki."
fi

# ─────────────────────────────────
# STEP 9: PostgreSQL start karo
# ─────────────────────────────────
step "Step 9: PostgreSQL start karo"

run "systemctl start postgresql@${PG_VERSION}-main || pg_ctlcluster $PG_VERSION main start"
run "sleep 3"

if systemctl is-active "postgresql@${PG_VERSION}-main" 2>/dev/null | grep -q "active"; then
    log "PostgreSQL successfully started on encrypted volume!"
else
    err "PostgreSQL start nahi hua! Logs check karo: journalctl -u postgresql@${PG_VERSION}-main"
fi

# ─────────────────────────────────
# STEP 10: Verification
# ─────────────────────────────────
step "Step 10: Encryption verify karo"

log "LUKS status:"
run "cryptsetup status $LUKS_MAPPER_NAME"

log "Mount check:"
run "mount | grep '$LUKS_MAPPER_NAME'"

log "PostgreSQL connection test:"
run "sudo -u $PG_USER psql -c 'SELECT version();'"

# Security verification: bina key ke data unreadable hai
log "Security check: raw device pe grep karo (attacker ke perspective se)"
log "  Agar encryption kaam kar raha hai, koi plain text nahi milega:"
if [[ "$DRY_RUN" != "--dry-run" ]]; then
    FOUND=$(strings "$LUKS_DEVICE" 2>/dev/null | grep -c "customer_id" || true)
    if [[ "$FOUND" -gt 0 ]]; then
        warn "WARNING: $FOUND 'customer_id' strings raw device pe mili — check karo!"
    else
        log "✓ Raw device pe koi readable data nahi — encryption working"
    fi
fi

# ─────────────────────────────────
# Summary
# ─────────────────────────────────
step "LUKS Encryption Setup Complete"

cat << SUMMARY
  Data directory:     $PG_DATA_DIR (symlink -> $MOUNT_POINT)
  LUKS device:        $LUKS_DEVICE
  Mapper name:        /dev/mapper/$LUKS_MAPPER_NAME
  Cipher:             AES-256-XTS (NIST SP 800-38G compliant)
  Key file:           $LUKS_KEY_FILE (root-only, 400 permissions)

  KEY MANAGEMENT CHECKLIST:
  □ Key file ka encrypted backup banaya?
  □ Backup offline storage (USB, safe) mein rakha?
  □ Key recovery procedure documented?
  □ Boot-time unlock tested (reboot karo)?

  NCSA COMPLIANCE:
  ✓ Data at rest encrypted — filesystem-level raw read nahi hoga
  ✓ PECA 2016 Section 9 unauthorized access prevention
  ✓ AES-256-XTS — NIST SP 800-38G Rev.1 recommended mode

  MONITORING:
  □ Add to monitoring: dm-crypt device health
  □ /proc/crypto check: cat /proc/crypto | grep aes
SUMMARY
