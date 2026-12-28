#!/usr/bin/env bash
# Installs revdesk-inputd on the tablet so a Bluetooth mouse and keyboard can control the whole Mac
# ("Kontrol penuh Mac"). Needs root over adb once: Settings → Developer options → Root access →
# "ADB only". Afterwards root may be switched off again; init starts the daemon at every boot.
#
#   bash android-app/tools/install-inputd.sh             build, install, start
#   bash android-app/tools/install-inputd.sh --uninstall stop and remove
#
# Also (re)installs the Bluetooth fixes this ROM needs before any mouse or keyboard stays connected:
#  - /dev/uhid and /efs/bluetooth/bt_addr belong to net_bt_stack, a group the Bluetooth stack lacks.
#    Without the address file the controller runs as 00:00:00:00:00:00: devices pair, then forget
#    the tablet, refuse to reconnect, and links drop a few seconds after connecting.
#  - The Marlin controller may sleep while it holds a link; links then die within seconds
#    (g_sys_sleep_master/slave_supported = 0; sleep while idle stays on).
set -euo pipefail
cd "$(dirname "$0")/.."
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
ADB="$SDK/platform-tools/adb"

"$ADB" root >/dev/null
"$ADB" wait-for-device
if [[ "$("$ADB" shell id -u | tr -d '\r')" != "0" ]]; then
  echo "adb root ditolak. Aktifkan: Pengaturan → Opsi pengembang → Akses root → Hanya ADB" >&2
  exit 1
fi

remount_rw() { "$ADB" shell "mount -o rw,remount /system"; }
remount_ro() { "$ADB" shell "mount -o ro,remount /system" || true; }

if [[ "${1:-}" == "--uninstall" ]]; then
  "$ADB" shell "stop revdesk-inputd 2>/dev/null; pkill -x revdesk-inputd 2>/dev/null; true"
  remount_rw
  "$ADB" shell "rm -f /system/bin/revdesk-inputd /system/etc/init/revdesk-inputd.rc"
  remount_ro
  echo "revdesk-inputd dihapus (perbaikan Bluetooth tetap terpasang)."
  exit 0
fi

bash inputd/build.sh
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/revdesk-inputd.rc" <<'RC'
# RevDesk: lets a Bluetooth mouse / keyboard on the tablet control the whole Mac while streaming.
# The daemon only grabs devices while the RevDesk app asks it to; see android-app/inputd/inputd.c.
service revdesk-inputd /system/bin/revdesk-inputd
    class late_start
    user system
    group input
    seclabel u:r:su:s0
RC
cat > "$TMP/revdesk-uhid.rc" <<'RC'
# RevDesk: this ROM gives /dev/uhid and the Bluetooth address file to net_bt_stack, a group the
# Bluetooth stack does not have. Without /dev/uhid no Bluetooth mouse or keyboard can connect;
# without /efs/bluetooth/bt_addr the controller runs with address 00:00:00:00:00:00, so devices
# forget their pairing and links drop. Hand both to the bluetooth group instead.
on boot
    chown system bluetooth /dev/uhid
    chmod 0660 /dev/uhid
    chown radio bluetooth /efs/bluetooth/bt_addr
    chmod 0640 /efs/bluetooth/bt_addr

on property:sys.boot_completed=1
    chown system bluetooth /dev/uhid
    chmod 0660 /dev/uhid
    chown radio bluetooth /efs/bluetooth/bt_addr
    chmod 0640 /efs/bluetooth/bt_addr
RC

remount_rw
"$ADB" push build/inputd/revdesk-inputd /system/bin/revdesk-inputd >/dev/null
"$ADB" push "$TMP/revdesk-inputd.rc" /system/etc/init/revdesk-inputd.rc >/dev/null
"$ADB" push "$TMP/revdesk-uhid.rc" /system/etc/init/revdesk-uhid.rc >/dev/null
"$ADB" shell "chown root:shell /system/bin/revdesk-inputd && chmod 0755 /system/bin/revdesk-inputd \
  && chmod 0644 /system/etc/init/revdesk-inputd.rc /system/etc/init/revdesk-uhid.rc \
  && chcon u:object_r:system_file:s0 /system/bin/revdesk-inputd"
# Keep the controller awake while it holds a link (original kept as *.revdesk-orig).
INI=/system/etc/connectivity_configure.ini
"$ADB" shell "[ -f $INI.revdesk-orig ] || cp $INI $INI.revdesk-orig; \
  sed -i -e 's/^g_sys_sleep_master_supported = 1/g_sys_sleep_master_supported = 0/' \
         -e 's/^g_sys_sleep_slave_supported = 1/g_sys_sleep_slave_supported = 0/' $INI; \
  chcon u:object_r:system_file:s0 $INI"
remount_ro
"$ADB" shell "chown system:bluetooth /dev/uhid; chmod 0660 /dev/uhid; \
  chown radio:bluetooth /efs/bluetooth/bt_addr; chmod 0640 /efs/bluetooth/bt_addr"

# init only reads new .rc files at boot: until then, run it now (it drops root to system:input).
"$ADB" shell "pkill -x revdesk-inputd 2>/dev/null; setsid /system/bin/revdesk-inputd </dev/null >/dev/null 2>&1 &"
sleep 1
if "$ADB" shell "pgrep -x revdesk-inputd" >/dev/null; then
  echo "revdesk-inputd berjalan. Log: adb logcat -s RevDeskInputd"
  echo "Perbaikan Bluetooth aktif setelah tablet di-restart. Lalu lupakan dan pasangkan ulang"
  echo "keyboard/mouse yang dipasangkan sebelumnya (pairing lama terikat ke alamat 00:00:00:00:00:00)."
else
  echo "revdesk-inputd tidak berjalan; lihat adb logcat -s RevDeskInputd" >&2
  exit 1
fi
