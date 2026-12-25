#!/usr/bin/env bash
# Installs tabmon-inputd on the tablet so a Bluetooth mouse and keyboard can control the whole Mac
# ("Kontrol penuh Mac"). Needs root over adb once: Settings → Developer options → Root access →
# "ADB only". Afterwards root may be switched off again; init starts the daemon at every boot.
#
#   bash android-app/tools/install-inputd.sh             build, install, start
#   bash android-app/tools/install-inputd.sh --uninstall stop and remove
#
# Also (re)installs the /dev/uhid fix this ROM needs for any Bluetooth mouse or keyboard to connect.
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
  "$ADB" shell "stop tabmon-inputd 2>/dev/null; pkill -x tabmon-inputd 2>/dev/null; true"
  remount_rw
  "$ADB" shell "rm -f /system/bin/tabmon-inputd /system/etc/init/tabmon-inputd.rc"
  remount_ro
  echo "tabmon-inputd dihapus (perbaikan /dev/uhid tetap terpasang)."
  exit 0
fi

bash inputd/build.sh
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/tabmon-inputd.rc" <<'RC'
# TabMon: lets a Bluetooth mouse / keyboard on the tablet control the whole Mac while streaming.
# The daemon only grabs devices while the TabMon app asks it to; see android-app/inputd/inputd.c.
service tabmon-inputd /system/bin/tabmon-inputd
    class late_start
    user system
    group input
    seclabel u:r:su:s0
RC
cat > "$TMP/tabmon-uhid.rc" <<'RC'
# TabMon: this ROM gives /dev/uhid to net_bt_stack, a group the Bluetooth stack does not have,
# so no Bluetooth mouse or keyboard can connect. Hand it to the bluetooth group instead.
on boot
    chown system bluetooth /dev/uhid
    chmod 0660 /dev/uhid

on property:sys.boot_completed=1
    chown system bluetooth /dev/uhid
    chmod 0660 /dev/uhid
RC

remount_rw
"$ADB" push build/inputd/tabmon-inputd /system/bin/tabmon-inputd >/dev/null
"$ADB" push "$TMP/tabmon-inputd.rc" /system/etc/init/tabmon-inputd.rc >/dev/null
"$ADB" push "$TMP/tabmon-uhid.rc" /system/etc/init/tabmon-uhid.rc >/dev/null
"$ADB" shell "chown root:shell /system/bin/tabmon-inputd && chmod 0755 /system/bin/tabmon-inputd \
  && chmod 0644 /system/etc/init/tabmon-inputd.rc /system/etc/init/tabmon-uhid.rc \
  && chcon u:object_r:system_file:s0 /system/bin/tabmon-inputd"
remount_ro
"$ADB" shell "chown system:bluetooth /dev/uhid; chmod 0660 /dev/uhid"

# init only reads new .rc files at boot: until then, run it now (it drops root to system:input).
"$ADB" shell "pkill -x tabmon-inputd 2>/dev/null; setsid /system/bin/tabmon-inputd </dev/null >/dev/null 2>&1 &"
sleep 1
if "$ADB" shell "pgrep -x tabmon-inputd" >/dev/null; then
  echo "tabmon-inputd berjalan. Log: adb logcat -s TabMonInputd"
else
  echo "tabmon-inputd tidak berjalan; lihat adb logcat -s TabMonInputd" >&2
  exit 1
fi
