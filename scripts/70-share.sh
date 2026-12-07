#!/usr/bin/env bash
# Exchange folder for macOS and iOS: an SMB share that ETS also sees as a
# drive letter inside the Wine prefix.
# Usage: 70-share.sh up|down|drive
#   drive  only the Wine drive letter, no Samba (no sudo)
#   up     drive letter plus Samba share on SHARE_BIND_ADDRESS
#   down   remove the share configuration and the drive letter
. "$(dirname "$0")/lib.sh"
load_env

action=${1:-up}
SHARE_DIR=${SHARE_DIR:-$HOME/ETS-Austausch}
SHARE_NAME=${SHARE_NAME:-ETS}
SHARE_DRIVE=$(printf '%s' "${SHARE_DRIVE:-x}" | tr 'A-Z' 'a-z')
SHARE_BIND_ADDRESS=${SHARE_BIND_ADDRESS:-}

SMB_CONF=/etc/samba/smb.conf
GLOBAL_CONF=/etc/samba/ets-linux-global.conf
SHARE_CONF=/etc/samba/ets-linux-share.conf
MARK='# ets-linux'

[[ $SHARE_DRIVE =~ ^[d-y]$ ]] || die "SHARE_DRIVE must be one letter from d to y"
[[ $SHARE_NAME =~ ^[A-Za-z0-9_-]+$ ]] || die "SHARE_NAME may contain only letters, digits, _ and -"
case "$SHARE_DIR" in
  /*) ;;
  *) die "SHARE_DIR must be an absolute path" ;;
esac

drive_link=$WINEPREFIX/dosdevices/${SHARE_DRIVE}:

wine_drive_up() {
  mkdir -p "$SHARE_DIR"
  [ -d "$WINEPREFIX/dosdevices" ] || die "no Wine prefix at $WINEPREFIX (run make prefix)"
  if [ -L "$drive_link" ] || [ -e "$drive_link" ]; then
    if [ "$(readlink "$drive_link")" = "$SHARE_DIR" ]; then
      printf 'ok  %s: is %s\n' "${SHARE_DRIVE^^}" "$SHARE_DIR"
      return 0
    fi
    die "drive ${SHARE_DRIVE^^}: already points at $(readlink "$drive_link"); set SHARE_DRIVE to a free letter"
  fi
  refuse_if_ets_running
  ln -s "$SHARE_DIR" "$drive_link"
  printf 'ok  %s: is %s\n' "${SHARE_DRIVE^^}" "$SHARE_DIR"
}

wine_drive_down() {
  if [ -L "$drive_link" ] && [ "$(readlink "$drive_link")" = "$SHARE_DIR" ]; then
    refuse_if_ets_running
    rm -f "$drive_link"
    printf 'removed drive %s:\n' "${SHARE_DRIVE^^}"
  fi
}

check_bind_address() {
  [ -n "$SHARE_BIND_ADDRESS" ] || die "set SHARE_BIND_ADDRESS in .env to this machine's LAN address"
  case "$SHARE_BIND_ADDRESS" in
    0.0.0.0|::|'*') die "SHARE_BIND_ADDRESS must be one LAN address, not $SHARE_BIND_ADDRESS" ;;
  esac
  ip -o addr show | awk '{split($4, a, "/"); print a[1]}' | grep -qxF "$SHARE_BIND_ADDRESS" \
    || die "$SHARE_BIND_ADDRESS is not an address of this machine (see: ip -br addr)"
}

# Ubuntu's smb.conf ships interfaces/bind interfaces only commented out.
# If someone set them, this script would silently change who can reach
# their other shares, so it stops instead.
check_existing_samba() {
  [ -f "$SMB_CONF" ] || return 0
  if grep -vF "$MARK" "$SMB_CONF" | grep -Eq '^[[:space:]]*(interfaces|bind interfaces only)[[:space:]]*='; then
    die "$SMB_CONF already sets interfaces; add the share from $SHARE_CONF by hand"
  fi
  if grep -vF "$MARK" "$SMB_CONF" | grep -Eqi "^[[:space:]]*\[$SHARE_NAME\]"; then
    die "$SMB_CONF already has a share named [$SHARE_NAME]; set SHARE_NAME"
  fi
}

samba_up() {
  check_bind_address
  check_existing_samba
  wine_drive_up

  as_root apt-get install -y samba avahi-daemon

  as_root tee "$GLOBAL_CONF" >/dev/null <<EOF
$MARK: written by scripts/70-share.sh, removed by make share-down
   interfaces = lo $SHARE_BIND_ADDRESS
   bind interfaces only = yes
   server min protocol = SMB2_10
   # macOS and iOS: Apple SMB extensions, needed for fast Finder listings
   # and for the Files app to write without ._ sidecar files.
   fruit:aapl = yes
   fruit:model = MacSamba
EOF

  as_root tee "$SHARE_CONF" >/dev/null <<EOF
$MARK: written by scripts/70-share.sh, removed by make share-down
[$SHARE_NAME]
   comment = ETS exchange folder
   path = $SHARE_DIR
   valid users = $USER
   force user = $USER
   read only = no
   browseable = yes
   create mask = 0644
   directory mask = 0755
   vfs objects = catia fruit streams_xattr
   fruit:metadata = stream
   fruit:posix_rename = yes
   fruit:veto_appledouble = no
   fruit:nfs_aces = no
   fruit:wipe_intentionally_left_blank_rfork = yes
   fruit:delete_empty_adfiles = yes
   veto files = /.DS_Store/
   delete veto files = yes
EOF

  # The global include has to sit inside [global]; the share include at the end.
  if ! grep -qF "include = $GLOBAL_CONF" "$SMB_CONF"; then
    # Samba has no inline comments, so the marker is a line of its own.
    as_root sed -i "0,/^\[global\]/s||[global]\n$MARK\n   include = $GLOBAL_CONF|" "$SMB_CONF"
    grep -qF "include = $GLOBAL_CONF" "$SMB_CONF" || die "no [global] section in $SMB_CONF"
  fi
  if ! grep -qF "include = $SHARE_CONF" "$SMB_CONF"; then
    printf '\n%s\n[global]\n   include = %s\n' "$MARK" "$SHARE_CONF" | as_root tee -a "$SMB_CONF" >/dev/null
  fi

  as_root testparm -s "$SMB_CONF" >/dev/null || die "testparm rejected $SMB_CONF"

  # The Samba password is separate from the login password and is typed
  # here, never stored by this repository.
  if ! as_root pdbedit -L 2>/dev/null | cut -d: -f1 | grep -qxF "$USER"; then
    printf 'Samba password for %s (used on the Mac / iPhone):\n' "$USER"
    as_root smbpasswd -a "$USER"
  fi

  as_root systemctl enable --now smbd
  as_root systemctl restart smbd

  if command -v ufw >/dev/null 2>&1 && as_root ufw status 2>/dev/null | grep -q '^Status: active'; then
    as_root ufw allow in to "$SHARE_BIND_ADDRESS" port 445 proto tcp comment 'ets-linux share'
  fi

  printf '\nShare is up.\n'
  printf '  macOS:  Finder > Go > Connect to Server  smb://%s/%s\n' "$SHARE_BIND_ADDRESS" "$SHARE_NAME"
  printf '  iOS:    Files > ... > Connect to Server  smb://%s/%s\n' "$SHARE_BIND_ADDRESS" "$SHARE_NAME"
  printf '  User:   %s (Samba password)\n' "$USER"
  printf '  ETS:    drive %s:\\  =  %s\n' "${SHARE_DRIVE^^}" "$SHARE_DIR"
}

samba_down() {
  if [ -f "$SMB_CONF" ] && grep -qF "$MARK" "$SMB_CONF"; then
    # Remove exactly what samba_up added: the marker line, the include
    # after it, and for the appended block also its [global] header and
    # the blank line before it.
    as_root python3 -I - "$SMB_CONF" "$MARK" "$GLOBAL_CONF" "$SHARE_CONF" <<'PY'
import sys
path, mark, global_conf, share_conf = sys.argv[1:]
lines = open(path).read().split('\n')
out, i = [], 0
while i < len(lines):
    if lines[i].strip() == mark:
        rest = [l.strip() for l in lines[i + 1:i + 3]]
        if rest[:1] == ['include = ' + global_conf]:
            i += 2
            continue
        if rest == ['[global]', 'include = ' + share_conf]:
            if out and out[-1] == '':
                out.pop()
            i += 3
            continue
    out.append(lines[i])
    i += 1
open(path, 'w').write('\n'.join(out))
PY
  fi
  as_root rm -f "$GLOBAL_CONF" "$SHARE_CONF"
  if systemctl is-active --quiet smbd 2>/dev/null; then
    as_root systemctl restart smbd
  fi
  wine_drive_down
  printf 'share configuration removed; %s and the Samba user are kept\n' "$SHARE_DIR"
}

case "$action" in
  drive) wine_drive_up ;;
  up) samba_up ;;
  down) samba_down ;;
  *) die "usage: $0 up|down|drive" ;;
esac
