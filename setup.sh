#!/usr/bin/env bash
# BillTrack installer / updater for Ubuntu 22.04/24.04.  Run:  sudo bash setup.sh   (or sudo ./setup.sh)
#
# Everything is asked interactively; nothing is passed on the command line. Answers are saved to
# /etc/billtrack/install.conf, so updates (git pull && sudo ./setup.sh) just ask "keep these settings?".
# Safe to re-run:
#   - code in /opt/billtrack is replaced from THIS checkout (git is the source of truth)
#   - env file, database key, database and certificate authority are NEVER overwritten
#   - a v1.0 plaintext database is encrypted automatically (plaintext copy kept as .plain.bak)
#   - HTTPS on 443 via nginx with an auto-generated local CA + server certificate

# Started as `sh setup.sh`? On Ubuntu sh is dash, which lacks bash features used below: re-run under bash.
# (This line is plain POSIX sh on purpose; keep it before anything bash-specific.)
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi

set -euo pipefail

APP_DIR=/opt/billtrack
DATA_DIR=/var/lib/billtrack
CONF_DIR=/etc/billtrack
ENV_FILE=$CONF_DIR/billtrack.env
KEY_FILE=$CONF_DIR/db.key
INSTALL_CONF=$CONF_DIR/install.conf
TLS_DIR=$CONF_DIR/tls
KEYRING=$CONF_DIR/keyring.json
RUNTIME_KEY=/run/billtrack/dek
DB_FILE="$DATA_DIR/billtrack.db"
BIND=127.0.0.1            # app stays on loopback; nginx is the only thing on the network
PORT=8080
SVC_USER=billtrack
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo bash setup.sh"; exit 1; }
[[ -f "$SRC_DIR/app/main.py" ]] || { echo "Run from the repo root"; exit 1; }
[[ $# -eq 0 ]] || { echo "setup.sh takes no options - it will ask you what it needs."; exit 1; }

# ---------- prompt helpers (read from the terminal even if stdin is redirected) ----------
TTY=/dev/tty
INTERACTIVE=1; [[ -r $TTY && -w $TTY ]] || INTERACTIVE=0
ask() {   # ask "Question" "default" -> echoes answer
  local q="$1" def="${2:-}" a=""
  if [[ $INTERACTIVE == 1 ]]; then
    if [[ -n "$def" ]]; then printf '%s [%s]: ' "$q" "$def" >$TTY; else printf '%s: ' "$q" >$TTY; fi
    IFS= read -r a <$TTY || true
  fi
  echo "${a:-$def}"
}
yesno() { # yesno "Question" Y|N -> exit status 0 for yes
  local def="$2" a
  while true; do
    a=$(ask "$1 $( [[ $def == Y ]] && echo '(Y/n)' || echo '(y/N)')" "")
    a="${a:-$def}"
    case "${a,,}" in y|yes) return 0 ;; n|no) return 1 ;; esac
    echo "  Please answer y or n." >$TTY
  done
}
valid_san() {  # comma list of hostnames / IPv4 / IPv6; nothing else reaches openssl
  local x IFS=','
  for x in $1; do
    x="${x// /}"; [[ -z "$x" ]] && continue
    [[ "$x" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ || "$x" =~ ^[0-9A-Fa-f:]+$ || \
       "$x" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?)*$ ]] || return 1
  done
}

# ---------- saved answers (parsed, never sourced) ----------
PROXY=1; EXTRA_SAN=""
if [[ -f $INSTALL_CONF ]]; then
  while IFS='=' read -r k v; do
    case "$k" in
      PROXY) [[ "$v" =~ ^[01]$ ]] && PROXY=$v ;;
      EXTRA_SAN) valid_san "$v" && EXTRA_SAN=$v ;;
    esac
  done < "$INSTALL_CONF"
  FIRST_RUN=0
else
  FIRST_RUN=1
fi
REGEN_CERT=0; REGEN_CA=0
RESTORE_FILE=""
if [[ $FIRST_RUN == 1 && ! -f "$DB_FILE" && $INTERACTIVE == 1 ]]; then
  echo
  echo "BillTrack setup"
  echo "---------------"
  echo "  1) New install"
  echo "  2) Restore from a disaster-recovery backup (.btdr) - picks up exactly where it left off"
  while true; do
    CH=$(ask "Choose 1 or 2" "1")
    [[ "$CH" == 1 ]] && break
    if [[ "$CH" == 2 ]]; then
      while true; do
        RESTORE_FILE=$(ask "Path to the .btdr file on this server" "")
        [[ -f "$RESTORE_FILE" ]] && break
        echo "  Not found: $RESTORE_FILE" >$TTY
      done
      RESTORE_FILE=$(readlink -f "$RESTORE_FILE")
      break
    fi
  done
fi

echo
if [[ -n "$RESTORE_FILE" ]]; then
  echo "Restoring from $RESTORE_FILE (HTTPS and other answers come from the backup)"
elif [[ $FIRST_RUN == 1 ]]; then
  echo "BillTrack setup"
  echo "---------------"
else
  echo "BillTrack update - current settings:"
  echo "  HTTPS on port 443 (nginx + self-signed cert): $( [[ $PROXY == 1 ]] && echo yes || echo 'no (app on 127.0.0.1:8080 only)')"
  [[ $PROXY == 1 ]] && echo "  Extra certificate names/IPs:                  ${EXTRA_SAN:-none}"
fi
if [[ -z "$RESTORE_FILE" ]] && { [[ $FIRST_RUN == 1 ]] || ! yesno "Keep these settings?" Y; }; then
  if yesno "Serve BillTrack on HTTPS port 443 with nginx and a self-signed certificate? (No = you'll use Tailscale or your own proxy)" Y; then
    PROXY=1
    echo "  The certificate automatically covers this machine's hostname, hostname.local, localhost and all its IPs."
    while true; do
      A=$(ask "  Any other hostnames or IPs to add, comma separated (blank for none, '-' to clear)" "$EXTRA_SAN")
      A="${A// /}"; [[ "$A" == "-" ]] && A=""
      if valid_san "$A"; then EXTRA_SAN=$A; break; fi
      echo "  That doesn't look like hostnames/IPs. Example: bills.lan,10.0.0.5" >$TTY
    done
    if [[ -f $TLS_DIR/ca.crt ]]; then
      if yesno "  Issue a fresh server certificate now? (devices stay trusted)" N; then REGEN_CERT=1; fi
      if yesno "  Start over with a NEW certificate authority? (every device must re-trust it)" N; then REGEN_CA=1; REGEN_CERT=1; fi
    fi
  else
    PROXY=0
  fi
fi
[[ $INTERACTIVE == 1 ]] || echo "(no terminal - using saved/default answers)"
install -d -m 750 "$CONF_DIR"
( umask 077; printf 'PROXY=%s\nEXTRA_SAN=%s\n' "$PROXY" "$EXTRA_SAN" > "$INSTALL_CONF" )
id "billtrack" &>/dev/null && chown root:billtrack "$INSTALL_CONF" && chmod 640 "$INSTALL_CONF" || true
echo

echo "==> Packages"
apt-get update -qq
apt-get install -y -qq python3 python3-venv rsync curl >/dev/null
if [[ $PROXY == 1 ]]; then apt-get install -y -qq nginx openssl certbot python3-certbot-dns-cloudflare >/dev/null; fi

echo "==> Service user"
id "$SVC_USER" &>/dev/null || useradd --system --home "$APP_DIR" --shell /usr/sbin/nologin "$SVC_USER"

echo "==> Code -> $APP_DIR"
install -d -m 755 "$APP_DIR"
rsync -a --delete --exclude '.git' --exclude '.venv' --exclude 'data' --exclude '.env' \
  --exclude '__pycache__' --exclude 'tests' "$SRC_DIR/" "$APP_DIR/src/"
chown -R root:root "$APP_DIR/src"            # service user can read, not modify, its code

echo "==> Python venv"
[[ -x "$APP_DIR/.venv/bin/python" ]] || python3 -m venv "$APP_DIR/.venv"
"$APP_DIR/.venv/bin/pip" install -q --upgrade pip
"$APP_DIR/.venv/bin/pip" install -q -r "$APP_DIR/src/requirements.txt"

echo "==> Data + config"
install -d -m 700 -o "$SVC_USER" -g "$SVC_USER" "$DATA_DIR"
install -d -m 750 -o root -g "$SVC_USER" "$(dirname "$ENV_FILE")"
if [[ ! -f "$ENV_FILE" ]]; then
  install -m 640 -o root -g "$SVC_USER" "$SRC_DIR/.env.example" "$ENV_FILE"
  TOKEN=$("$APP_DIR/.venv/bin/python" -c 'import secrets;print(secrets.token_urlsafe(32))')
  sed -i "s|^BT_ICS_TOKEN=.*|BT_ICS_TOKEN=$TOKEN|" "$ENV_FILE"
  echo "    Created $ENV_FILE  (edit it for timezone, week start, email, push)"
else
  echo "    Keeping existing $ENV_FILE"
  # 3.5.1: the old default (300 requests/min) was too low for fast clicking; raise it unless you chose your own
  sed -i 's/^BT_RATE_LIMIT_PER_MIN=300$/BT_RATE_LIMIT_PER_MIN=1200/' "$ENV_FILE"
  sed -i 's/^BT_PLAID_SYNC_HOURS=6$/BT_PLAID_SYNC_HOURS=2/' "$ENV_FILE"     # 3.8: bank sync every 2 hours
fi

echo "==> Database encryption key"
NEW_KEY=0
if [[ ! -f "$KEY_FILE" ]]; then
  ( umask 027; "$APP_DIR/.venv/bin/python" -c 'import secrets;print(secrets.token_hex(32))' > "$KEY_FILE" )
  chown root:"$SVC_USER" "$KEY_FILE"; chmod 440 "$KEY_FILE"
  NEW_KEY=1
  echo "    Created $KEY_FILE"
else
  echo "    Keeping existing $KEY_FILE"
fi

BT_ENV=(BT_DB_PATH="$DB_FILE" BT_DB_KEY_FILE="$KEY_FILE" BT_KEYRING="$KEYRING" BT_RUNTIME_KEY="$RUNTIME_KEY"
        BT_ENV_FILE="$ENV_FILE" BT_INSTALL_CONF="$INSTALL_CONF" BT_TLS_DIR="$TLS_DIR" PYTHONPATH="$APP_DIR/src")
manage() {  # run the admin CLI as the service user with the right env
  sudo -u "$SVC_USER" env "${BT_ENV[@]}" "$APP_DIR/.venv/bin/python" -m app.manage "$@"
}
manage_root() {  # key and DR commands: need to read/write /etc/billtrack and /run/billtrack
  env "${BT_ENV[@]}" "$APP_DIR/.venv/bin/python" -m app.manage "$@"
}
manage_py() {  # run a python snippet against the app as the service user
  sudo -u "$SVC_USER" env "${BT_ENV[@]}" "$APP_DIR/.venv/bin/python" -c "$1"
}

# /run/billtrack holds the unlocked data key in RAM only; recreated empty at every boot
cat > /etc/tmpfiles.d/billtrack.conf <<TMPF
d /run/billtrack 0700 $SVC_USER $SVC_USER -
TMPF
install -d -m 700 -o "$SVC_USER" -g "$SVC_USER" /run/billtrack

cat > /usr/local/bin/billtrack-manage <<WRAP
#!/usr/bin/env bash
# key / DR commands run as root (they manage /etc/billtrack and /run/billtrack); everything else as $SVC_USER
ENVV=(BT_DB_PATH=$DB_FILE BT_DB_KEY_FILE=$KEY_FILE BT_KEYRING=$KEYRING BT_RUNTIME_KEY=$RUNTIME_KEY \\
      BT_ENV_FILE=$ENV_FILE BT_INSTALL_CONF=$INSTALL_CONF BT_TLS_DIR=$TLS_DIR PYTHONPATH=$APP_DIR/src)
case "\$1" in
  set-passphrase|unlock|lock|change-passphrase|dr-export|dr-import)
    [[ \$EUID -eq 0 ]] || { echo "Run with sudo: sudo billtrack-manage \$*"; exit 1; }
    exec env "\${ENVV[@]}" $APP_DIR/.venv/bin/python -m app.manage "\$@" ;;
  *) exec sudo -u $SVC_USER env "\${ENVV[@]}" $APP_DIR/.venv/bin/python -m app.manage "\$@" ;;
esac
WRAP
chmod 755 /usr/local/bin/billtrack-manage

fix_keyring_perms() { [[ -f "$KEYRING" ]] && chown root:"$SVC_USER" "$KEYRING" && chmod 640 "$KEYRING"; true; }

need_tty() { [[ $INTERACTIVE == 1 ]] || { echo "!! $1 needs the passphrase: run sudo ./setup.sh in a terminal."; exit 1; }; }

# Unlock first if the passphrase is set but the key isn't in memory (e.g. after a reboot) - backups need it
if [[ -z "$RESTORE_FILE" && -f "$KEYRING" && ! -f "$RUNTIME_KEY" ]]; then
  echo "==> BillTrack is locked (rebooted?). Unlock to continue."
  need_tty "Unlocking"
  manage_root unlock </dev/tty
fi

if [[ -f "$DB_FILE" ]] && head -c 16 "$DB_FILE" | grep -q "SQLite format 3"; then
  echo "==> Encrypting existing plaintext database"
  systemctl stop billtrack 2>/dev/null || true
  manage encrypt-db
fi

# ---------------------------------------------------------------------------------------------------------
# Pre-upgrade maintenance: verified backup (newest 7 kept) + compaction. Runs before the new code touches the DB.
# ---------------------------------------------------------------------------------------------------------
BACKUP_DIR="$DATA_DIR/backups"
KEEP_BACKUPS=7
if [[ -f "$DB_FILE" ]] && ! head -c 16 "$DB_FILE" | grep -q "SQLite format 3"; then
  echo "==> Backup + compact before upgrade (keeping the newest $KEEP_BACKUPS backups)"
  NEWVER=$(sed -n 's/^__version__ = "\(.*\)"/\1/p' "$SRC_DIR/app/__init__.py")
  DB_KB=$(du -k "$DB_FILE" | cut -f1)
  [[ -f "$DB_FILE-wal" ]] && DB_KB=$(( DB_KB + $(du -k "$DB_FILE-wal" | cut -f1) ))
  FREE_KB=$(df -Pk "$DATA_DIR" | awk 'NR==2{print $4}')
  DO_BACKUP=1
  if (( FREE_KB < DB_KB * 3 + 10240 )); then
    echo "    Only $(( FREE_KB / 1024 )) MB free on $DATA_DIR; a backup and compaction need about $(( DB_KB * 3 / 1024 + 10 )) MB."
    yesno "    Upgrade WITHOUT a backup?" N || { echo "Free up some space and run setup again."; exit 1; }
    DO_BACKUP=0
  fi
  systemctl stop billtrack 2>/dev/null || true      # nothing writes while we copy and compact
  if [[ $DO_BACKUP == 1 ]]; then
    if ! manage snapshot "$BACKUP_DIR" "$KEEP_BACKUPS" "pre-$NEWVER"; then
      echo "    !! Backup failed."
      if ! yesno "    Continue the upgrade without a backup?" N; then
        systemctl start billtrack 2>/dev/null || true
        echo "Upgrade stopped before any database changes. The service was started again."
        exit 1
      fi
    fi
  fi
  manage vacuum || echo "    (compaction skipped: $?)"
  echo "    Backups: $BACKUP_DIR  (roll back: sudo systemctl stop billtrack && sudo billtrack-manage rollback <file>)"
fi

# ---------------------------------------------------------------------------------------------------------
# Database passphrase (2.9+): restore a DR backup, or set the passphrase on a new install / older install.
# ---------------------------------------------------------------------------------------------------------
if [[ -n "$RESTORE_FILE" ]]; then
  echo "==> Restoring disaster-recovery backup"
  echo "    You need BOTH the backup password and the database passphrase."
  systemctl stop billtrack 2>/dev/null || true
  manage_root dr-import "$RESTORE_FILE" </dev/tty
  fix_keyring_perms
  # the backup's own install answers (HTTPS, extra names) now apply
  if [[ -f $INSTALL_CONF ]]; then
    while IFS='=' read -r k v; do
      case "$k" in
        PROXY) [[ "$v" =~ ^[01]$ ]] && PROXY=$v ;;
        EXTRA_SAN) valid_san "$v" && EXTRA_SAN=$v ;;
      esac
    done < "$INSTALL_CONF"
  fi
elif [[ ! -f "$KEYRING" ]]; then
  echo "==> Database passphrase"
  if [[ -f "$DB_FILE" ]]; then
    echo "    This version adds a passphrase to the database encryption. After this, opening the data needs"
    echo "    the passphrase AND this server's key file; neither works alone. You'll type it after each reboot"
    echo "    (sudo billtrack-manage unlock) and to restore any backup. Your data is re-encrypted now."
  fi
  need_tty "Setting the passphrase"
  systemctl stop billtrack 2>/dev/null || true
  manage_root set-passphrase </dev/tty
  fix_keyring_perms
fi

echo "==> systemd unit"
cat > /etc/systemd/system/billtrack.service <<UNIT
[Unit]
Description=BillTrack
After=network-online.target
Wants=network-online.target

[Service]
User=$SVC_USER
Group=$SVC_USER
WorkingDirectory=$APP_DIR/src
EnvironmentFile=$ENV_FILE
Environment=BT_DB_PATH=$DB_FILE
Environment=BT_DB_KEY_FILE=$KEY_FILE
Environment=BT_KEYRING=$KEYRING
Environment=BT_RUNTIME_KEY=$RUNTIME_KEY
Environment=BT_ENV_FILE=$ENV_FILE
Environment=BT_INSTALL_CONF=$INSTALL_CONF
Environment=BT_TLS_DIR=$TLS_DIR
Environment=BT_TLS_SPOOL=$DATA_DIR/tls
ExecStart=$APP_DIR/.venv/bin/uvicorn app.main:app --host $BIND --port $PORT --proxy-headers --forwarded-allow-ips=127.0.0.1 --no-server-header --timeout-graceful-shutdown 10
Restart=on-failure
TimeoutStopSec=20
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ReadWritePaths=$DATA_DIR
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictSUIDSGID=true
LockPersonality=true
MemoryDenyWriteExecute=true
CapabilityBoundingSet=
SystemCallArchitectures=native
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now billtrack
systemctl restart billtrack

USERS=$(manage_py "from app import db;db.init();c=db.connect();print(c.execute('select count(*) from users').fetchone()[0])")
ADMINS=$(manage_py "from app import db;c=db.connect();print(c.execute(\"select count(*) from users where role='admin'\").fetchone()[0])")
if [[ "$USERS" != "0" && "$ADMINS" == "0" ]]; then
  echo
  echo "==> Admin account needed"
  echo "    From 3.0, admins only run the system (settings, users, approvals, backups) and users only do finances."
  echo "    Your existing data now belongs to your existing login, which is a regular user. Create a separate admin:"
  if [[ $INTERACTIVE == 1 ]]; then
    while true; do
      U=$(ask "New admin username (letters, numbers, . _ -)" "admin")
      [[ "$U" =~ ^[A-Za-z0-9_.-]{3,32}$ ]] && break
      echo "  3-32 characters: letters, numbers, . _ -"
    done
    manage adduser "$U" admin </dev/tty
  else
    echo "  No terminal: run  sudo billtrack-manage adduser <name> admin"
  fi
fi
if [[ "$USERS" == "0" ]]; then
  echo
  echo "==> First-time settings (all changeable later in Admin > Settings)"
  DEF_TZ=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo America/Chicago)
  while true; do
    TZ_ANS=$(ask "Time zone" "${DEF_TZ:-America/Chicago}")
    [[ "$TZ_ANS" =~ ^[A-Za-z0-9_+/-]+$ ]] && manage_py "from app import settings; settings.update({'timezone': '$TZ_ANS'})" 2>/dev/null && break
    echo "  Unknown time zone. Examples: America/Chicago, America/New_York, Europe/London"
  done
  while true; do
    WD=$(ask "Default pay-week start for new users (each user can change theirs) (Mon/Tue/Wed/Thu/Fri/Sat/Sun)" "Mon")
    case "${WD,,}" in mon*) N=0;; tue*) N=1;; wed*) N=2;; thu*) N=3;; fri*) N=4;; sat*) N=5;; sun*) N=6;; *) N=;; esac
    [[ -n "$N" ]] && { manage_py "from app import settings; settings.update({'week_start': $N, 'digest_weekday': $N})"; break; }
    echo "  Type a day, e.g. Fri"
  done
  if [[ $INTERACTIVE == 1 ]]; then
    while true; do
      U=$(ask "Admin username - admins run the system; people sign up for their own accounts later" "admin")
      [[ "$U" =~ ^[A-Za-z0-9_.-]{3,32}$ ]] && break
      echo "  3-32 characters: letters, numbers, . _ -"
    done
    manage adduser "$U" admin </dev/tty
  else
    echo "  No terminal: create the admin later with  sudo billtrack-manage adduser <name> admin"
  fi
  systemctl restart billtrack   # pick up the new settings
fi

# ---------------------------------------------------------------------------------------------------------
# HTTPS proxy (nginx) + self-signed local CA
# ---------------------------------------------------------------------------------------------------------
URL="http://$BIND:$PORT"
if [[ $PROXY == 1 ]]; then
  echo "==> TLS certificate"
  install -d -m 700 -o root -g root "$TLS_DIR"
  HOST_S=$(hostname -s); HOST_F=$(hostname -f 2>/dev/null || hostname -s)
  mapfile -t IPS < <(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' || true)
  NAMES=("$HOST_S" "$HOST_F" "$HOST_S.local" "localhost")
  ADDRS=("127.0.0.1" "${IPS[@]}")
  IFS=',' read -ra EXTRA <<< "$EXTRA_SAN"
  for x in "${EXTRA[@]}"; do
    x="${x// /}"; [[ -z "$x" ]] && continue
    if [[ "$x" =~ ^[0-9]+(\.[0-9]+){3}$ || "$x" == *:* ]]; then ADDRS+=("$x"); else NAMES+=("$x"); fi
  done
  SAN=$( { printf 'DNS:%s\n' "${NAMES[@]}"; printf 'IP:%s\n' "${ADDRS[@]}"; } | awk '!seen[$0]++' | paste -sd, -)

  if [[ $REGEN_CA == 1 || ! -f "$TLS_DIR/ca.key" || ! -f "$TLS_DIR/ca.crt" ]]; then
    openssl ecparam -name prime256v1 -genkey -noout -out "$TLS_DIR/ca.key"
    chmod 600 "$TLS_DIR/ca.key"
    openssl req -x509 -new -key "$TLS_DIR/ca.key" -sha256 -days 3650 -out "$TLS_DIR/ca.crt" \
      -subj "/CN=BillTrack Local CA ($HOST_S)/O=BillTrack" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -addext "subjectKeyIdentifier=hash" 2>/dev/null
    REGEN_CERT=1
    echo "    New local CA created ($TLS_DIR/ca.crt). Devices must trust it once (see below)."
  fi

  NEED=$REGEN_CERT
  [[ -f "$TLS_DIR/server.crt" && -f "$TLS_DIR/server.key" ]] || NEED=1
  [[ "$(cat "$TLS_DIR/server.san" 2>/dev/null)" == "$SAN" ]] || NEED=1
  if [[ $NEED == 0 ]] && ! openssl x509 -checkend $((30*86400)) -noout -in "$TLS_DIR/server.crt" >/dev/null; then NEED=1; fi
  if [[ $NEED == 1 ]]; then
    openssl ecparam -name prime256v1 -genkey -noout -out "$TLS_DIR/server.key"
    chmod 600 "$TLS_DIR/server.key"
    EXT=$(mktemp)
    printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' "$SAN" > "$EXT"
    openssl req -new -key "$TLS_DIR/server.key" -subj "/CN=$HOST_S" -out "$TLS_DIR/server.csr" 2>/dev/null
    # 397 days: inside the limit Apple/Chrome enforce for TLS server certificates
    openssl x509 -req -in "$TLS_DIR/server.csr" -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" -CAcreateserial \
      -days 397 -sha256 -extfile "$EXT" -out "$TLS_DIR/server.crt" 2>/dev/null
    rm -f "$EXT" "$TLS_DIR/server.csr"
    cat "$TLS_DIR/server.crt" "$TLS_DIR/ca.crt" > "$TLS_DIR/fullchain.crt"
    echo "$SAN" > "$TLS_DIR/server.san"
    echo "    Server certificate issued for: $SAN"
  else
    echo "    Keeping existing certificate ($SAN)"
  fi
  install -d -m 755 /var/www/billtrack
  install -m 644 "$TLS_DIR/ca.crt" /var/www/billtrack/billtrack-ca.crt

  # Active certificate = what nginx serves. Self-signed unless an admin installed Let's Encrypt or their own
  # (Admin > HTTPS certificate); re-running setup never replaces those.
  TLS_MODE=$(cat "$TLS_DIR/mode" 2>/dev/null || echo self)
  if [[ "$TLS_MODE" == "self" || ! -f "$TLS_DIR/active/fullchain.pem" ]]; then
    install -d -m 700 "$TLS_DIR/active"
    install -m 644 "$TLS_DIR/fullchain.crt" "$TLS_DIR/active/fullchain.pem"
    install -m 600 "$TLS_DIR/server.key" "$TLS_DIR/active/privkey.pem"
    echo self > "$TLS_DIR/mode"; TLS_MODE=self
  fi
  echo "    Serving the $TLS_MODE certificate"
  install -d -m 755 /var/www/billtrack-acme/.well-known/acme-challenge

  echo "==> nginx (443 -> 127.0.0.1:$PORT)"
  # HTTP/2 syntax changed in nginx 1.25.1: "listen ... http2" (older) vs a separate "http2 on;" (newer)
  NGV=$(nginx -v 2>&1 | sed -n 's#.*nginx/\([0-9.]*\).*#\1#p')
  if [[ -n "$NGV" && "$(printf '%s\n%s\n' 1.25.1 "$NGV" | sort -V | head -1)" == "1.25.1" ]]; then
    H2_LISTEN=""; H2_ON="http2 on;"
  else
    H2_LISTEN=" http2"; H2_ON="# http2 enabled on the listen lines (nginx ${NGV:-unknown})"
  fi
  # Only listen on IPv6 if the kernel has it (nginx refuses to start otherwise)
  if [[ -s /proc/net/if_inet6 ]]; then
    L6_80="listen [::]:80 default_server;"; L6_443="listen [::]:443 ssl${H2_LISTEN} default_server;"
  else
    L6_80="# IPv6 not available on this host"; L6_443="$L6_80"
  fi
  cat > /etc/nginx/sites-available/billtrack <<NGINX
# Managed by BillTrack setup.sh - re-running setup overwrites this file.
server {
    listen 80 default_server;
    $L6_80
    server_name _;
    server_tokens off;
    # The CA certificate is public; served over HTTP only so a new device can fetch it before trusting HTTPS.
    location = /billtrack-ca.crt {
        root /var/www/billtrack;
        default_type application/x-x509-ca-cert;
        add_header Content-Disposition 'attachment; filename="billtrack-ca.crt"';
    }
    # Let's Encrypt HTTP check (only used when an admin requests a Let's Encrypt certificate)
    location ^~ /.well-known/acme-challenge/ { root /var/www/billtrack-acme; default_type text/plain; }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 443 ssl${H2_LISTEN} default_server;
    $L6_443
    $H2_ON
    server_name _;
    server_tokens off;

    ssl_certificate     $TLS_DIR/active/fullchain.pem;
    ssl_certificate_key $TLS_DIR/active/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    ssl_session_timeout 1d;
    ssl_session_cache shared:BillTrackTLS:10m;
    ssl_session_tickets off;

    client_max_body_size 1m;
    client_body_timeout 15s;
    client_header_timeout 15s;

    location = /billtrack-ca.crt {
        root /var/www/billtrack;
        default_type application/x-x509-ca-cert;
    }
    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;   # overwrite, never append client-supplied values
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host "";
        proxy_read_timeout 60s;
        proxy_buffering on;
    }
}
NGINX
  ln -sf /etc/nginx/sites-available/billtrack /etc/nginx/sites-enabled/billtrack
  if [[ -L /etc/nginx/sites-enabled/default ]]; then
    rm /etc/nginx/sites-enabled/default
    echo "    Disabled nginx's default site (it also listens on port 80)"
  fi
  # Certificate helper: the app (unprivileged) queues jobs; this root service applies them and reloads nginx
  install -d -m 750 -o "$SVC_USER" -g "$SVC_USER" "$DATA_DIR/tls"
  install -d -m 700 -o "$SVC_USER" -g "$SVC_USER" "$DATA_DIR/tls/requests"
  TLS_ENV="BT_TLS_DIR=$TLS_DIR BT_TLS_SPOOL=$DATA_DIR/tls PYTHONPATH=$APP_DIR/src"
  cat > /usr/local/sbin/billtrack-tls-hook <<HOOK
#!/bin/sh
# certbot renewal hook: install the renewed certificate for nginx
exec env $TLS_ENV $APP_DIR/.venv/bin/python -m app.tlsagent deploy-hook
HOOK
  chmod 755 /usr/local/sbin/billtrack-tls-hook
  cat > /etc/systemd/system/billtrack-tls.service <<UNIT
[Unit]
Description=BillTrack certificate helper (applies Admin > HTTPS certificate requests)
[Service]
Type=oneshot
Environment=$TLS_ENV
ExecStart=$APP_DIR/.venv/bin/python -m app.tlsagent process
UNIT
  cat > /etc/systemd/system/billtrack-tls.path <<UNIT
[Unit]
Description=Watch for BillTrack certificate requests
[Path]
PathExistsGlob=$DATA_DIR/tls/requests/*.json
Unit=billtrack-tls.service
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable -q --now billtrack-tls.path
  systemctl enable -q --now certbot.timer 2>/dev/null || true
  env BT_TLS_DIR="$TLS_DIR" BT_TLS_SPOOL="$DATA_DIR/tls" PYTHONPATH="$APP_DIR/src" "$APP_DIR/.venv/bin/python" -m app.tlsagent status >/dev/null || true

  nginx -t -q
  systemctl enable -q nginx
  systemctl reload nginx 2>/dev/null || systemctl restart nginx

  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
    echo "    ufw: opened 80/tcp (redirect + CA download) and 443/tcp"
  fi

  MAIN_IP="${IPS[0]:-127.0.0.1}"
  URL="https://$MAIN_IP"
  # Fill in Admin > Settings > Public URL on first install so email links work
  manage_py "from app import settings
if not settings.get('base_url'):
    settings.update({'base_url': '$URL'}); print('    Public URL set to $URL (change in Admin > Settings)')"

  systemctl restart billtrack; sleep 2   # pick up Public URL
  CURL_TLS=(--cacert "$TLS_DIR/ca.crt"); [[ "$(cat "$TLS_DIR/mode" 2>/dev/null)" == "self" ]] || CURL_TLS=(-k)
  if curl -s "${CURL_TLS[@]}" --resolve "$HOST_S:443:127.0.0.1" "https://$HOST_S/healthz" | grep -q ok; then
    echo "    HTTPS check: OK"
  else
    echo "    HTTPS check FAILED - see: sudo journalctl -u billtrack -n 50 ; sudo nginx -t"
  fi
fi

if [[ $NEW_KEY == 1 ]]; then
  echo
  echo "!!  BACK UP $KEY_FILE somewhere safe (password manager). Without it the database cannot be opened."
fi
echo
echo "==> Done. BillTrack is at: $URL"
echo
echo "    After every reboot BillTrack starts LOCKED. Unlock it with:  sudo billtrack-manage unlock"
echo "    Disaster-recovery backup:  sudo billtrack-manage dr-export /root/billtrack-\$(date +%F).btdr"
echo "    (or Admin > Backup & system). Restore on a fresh server: run setup.sh and choose 'Restore'."
if [[ $PROXY == 1 ]]; then
  FP=$(openssl x509 -in "$TLS_DIR/ca.crt" -noout -fingerprint -sha256 | cut -d= -f2)
  cat <<MSG

    Trust the BillTrack CA once on each device to get rid of the browser warning:
      1. On the device, open  http://$MAIN_IP/billtrack-ca.crt
      2. Check its SHA-256 fingerprint matches:
         $FP
      3. Install it:
         - iPhone/iPad: Settings > Profile Downloaded > Install, then
                        Settings > General > About > Certificate Trust Settings > enable "BillTrack Local CA"
         - Android:     Settings > Security > Encryption & credentials > Install a certificate > CA certificate
         - Windows:     double-click > Install Certificate > Local Machine > Trusted Root Certification Authorities
         - macOS:       open in Keychain Access (System) > double-click > Trust: Always Trust
         - Linux/Firefox: Firefox has its own store: Settings > Certificates > View > Authorities > Import
    Names on the certificate: $SAN
    New IP or hostname later? Re-run sudo ./setup.sh, answer "n" to keep settings, and add it.
MSG
fi
systemctl --no-pager --lines=0 status billtrack || true
