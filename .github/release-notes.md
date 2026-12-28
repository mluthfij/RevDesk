## Unduh

| File | Untuk |
|---|---|
| `RevDesk-macOS-*.zip` | Mac Apple Silicon (M1 ke atas), macOS 14 ke atas: aplikasi menu bar `RevDesk.app` |
| `RevDesk-Android-*.apk` | Tablet Android 6.0 ke atas (dibuat untuk Samsung SM-T285) |
| `revdesk-inputd` | Opsional, tablet ber-root: keyboard/mouse Bluetooth ke seluruh tablet (lihat README) |
| `SHA256SUMS.txt` | Checksum untuk memeriksa unduhan |

**Mac:** ekstrak zip, pindahkan `RevDesk.app` ke Applications. Aplikasi ini belum dinotarisasi Apple, jadi
saat pertama dibuka macOS menolaknya: buka System Settings → Privacy & Security, lalu klik **Open Anyway**.
Izin Screen Recording dan Accessibility perlu diberikan lagi setiap kali memasang versi baru.

**Tablet:** pasang APK (`adb install -r RevDesk-Android-*.apk` atau buka file APK di tablet). Rilis
ditandatangani dengan kunci rilis RevDesk; kalau sebelumnya memasang APK hasil build sendiri, hapus
aplikasi lama dulu.

## Perubahan
