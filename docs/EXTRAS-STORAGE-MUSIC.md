# Travel Cat — Library, storage, music and TV (design + research)

Design + research note · 2026-12-18 · **designed, not built; unit A not touched**
Base: `feat/open-wifi` tip `d8e2adb` (final integrated extroot + OTA-health image, 8,978,707 B).
Method: every package name, version and byte count below was read from the official **OpenWrt 25.12.6**
indexes for `mipsel_24kc` / `ramips/mt76x8` with the ImageBuilder host `apk` (apk-tools 3.0.5,
`apk adbdump`), and every dependency closure was summed against the shipped unit-A package manifest
(`images/travelcat-25.12.6-unit-A-sysupgrade.manifest`). Package configs/templates/init scripts and
key binaries were extracted from the `.apk` files themselves. Repo facts are cited by file/section.
RAM numbers are **estimates** unless marked measured — they must be confirmed on the bench (§7).

---

## 0. Verdict in one paragraph

**A simple mini-NAS + personal media library fits, if the router stays a *server* and the phone does
the playing.** Bake three small services into the image — **ksmbd** (SMB2/3 for Apple Files,
Finder, Windows, Android media apps), **lighttpd + `mod_webdav_min`** (streaming HTTP with Range
for the PWA's own player/photo views, plus WebDAV for third-party apps), and **minidlna + 
`libffmpeg-mini`** (DLNA for TVs/consoles) — total **2.66 MiB compressed / 6.72 MiB installed**
(29 packages). The image grows from 8.98 MB to ~11.8 MB of the 15.5 MiB firmware partition, still
inside the flash with ~4.3 MiB left for `rootfs_data`. **Do not run a music server on the router**:
Music Assistant needs 64-bit + ≥2 GB RAM (impossible), Snapcast has no package in any 25.12.6
feed, MPD/upmpdcli/shairport-sync need an audio output device (there is none, and the single USB
port is the stick), shairport-sync pulls 20.8 MiB installed via `libffmpeg-full`. The phone browser
plays the files directly over HTTP (Range-capable lighttpd) and routes audio to the Bluetooth
speaker the normal way; TVs and other apps read SMB/WebDAV/DLNA. **The library must live on its own
ext4 data partition (`/srv/media`), never inside the extroot overlay upper**, because the current
stick is the whole overlay (`/overlay/upper`) and yanking it or resetting the overlay puts user
photos at risk. Recommended default layout is a **data-only stick** (single ext4 partition
`travelcat-media`, hot-plug mounted at `/srv/media`, no pivot, no reboot, router unaffected when
removed); Library + Tailscale is an optional **two-partition** layout (2 GiB `travelcat-extroot` +
rest `travelcat-media`). Two verified traps change the design: **uhttpd has no HTTP Range support**
(no 206/Content-Range; media must be served by lighttpd), and **minidlna's default DB lives in
tmpfs (`/var/run/minidlna`)** and its inotify is unreliable on overlayfs (put DB on disk, scan on
demand). Time Machine over SMB is **not** available on this kernel (ksmbd Time Machine
interoperability landed in Linux 7.3; OpenWrt 25.12.6 is 6.12.112), and Samba4 does not fit
(41.9 MiB installed / 14.9 MiB apk).

---

## 1. Hardware and product bounds (what every answer must respect)

| Fact | Value | Source |
|---|---|---|
| SoC / OS | Cudy TR1200 v1, MT7628AN MIPS32r2 **soft-float** (`mipsel_24kc`, musl-sf ABI), single 580 MHz core | `docs/RESEARCH.md`, `docs/USB-MODES.md` |
| RAM | 128 MB; **~58 MB available** on unit A baseline | `docs/USB-MODES.md`, `EXTROOT-TAILSCALE.md` §1 |
| Flash | 16 MB NAND, firmware partition 0xf80000 = 15.5 MiB; current image 8,978,707 B → ~6.9 MiB left for `rootfs_data` | `docs/IMAGE-MANIFEST.md` |
| USB | **one USB 2.0 port** (480 Mbit PHY), VBUS GPIO4 on. **The current 64 GB PNY stick is already used as extroot** (`/overlay`) — there is no second port and no second stick | `docs/EXTROOT-TAILSCALE.md`, `USB-MODES.md` |
| Wired | 2× 100 Mbit (no GbE): ceiling **~11.8 MB/s** | `docs/USB-MODES.md` |
| Wi-Fi | 2.4 GHz HT20 + 5 GHz VHT80; real ~8–14 MB/s; open AP by default (Wi-Fi password optional) | `docs/DESIGN.md` §1, §2.4 |
| Crypto | No hardware AES engine; SMB3 encryption/lighttpd TLS are software (slow, fine on LAN) | MT7628 has no crypto offload [INFERENCE from SoC] |
| Audio | **No speaker, no Bluetooth, no DAC/codec**; the only USB port is occupied by the stick | hardware |
| Transcode | **None.** 580 MHz single core cannot transcode video, and `ffmpeg`/`libffmpeg-full` is 13.4 MiB installed | package table §2 |
| Existing storage engine | `tc-storage` + `storage.sh` already do extroot on a whole-disk GPT ext4 partition (`travelcat-extroot`) after admin-gated confirm; baked fstab (option a) with `delay_root 5`, `anon_mount 0` | `EXTROOT-TAILSCALE.md` §2, §8 |

Implications:

- **Storage size is never the problem** (64 GB); RAM, the single USB port, the 580 MHz core and the
  100 Mbit/Wi-Fi ceiling are.
- A USB 3.0 PNY stick runs at USB 2 speeds on this port. USB storage on this SoC is estimated
  ~20–30 MB/s raw [INFERENCE, `USB-MODES.md`]; the network always caps first.
- Everything the router serves is *file bytes* (SMB/HTTP/WebDAV/DLNA); decoding/rendering happens on
  the phone, tablet, TV or console.
- Services must be memory-frugal, stoppable, and must not fight Tailscale for RAM.

---

## 2. Research: package inventory (OpenWrt 25.12.6, verified 2026-12-18)

### 2.1 Recommended set — all baked into ROM

Exact closures over the shipped unit-A manifest (`libc`/kernel excluded as already present). Sizes:
`apk` = compressed package bytes added to the squashfs; `installed` = unpacked bytes.

| Service / package group | Version(s) | apk bytes | Installed bytes | Packages added |
|---|---:|---:|---:|---:|
| **SMB**: `ksmbd-server` + `kmod-fs-ksmbd` + `wsdd2` | 3.5.6-r1, 6.12.112-r1, 2023.12.21~b676d8ac-r2 | **364,812** (356.3 KiB) | **867,452** (0.83 MiB) | 15 |
| **WebDAV / media HTTP**: `lighttpd` + `lighttpd-mod-webdav_min` + `lighttpd-mod-auth` + `lighttpd-mod-authn_file` (the auth modules the generated conf loads; + `libpcre2`; `libmbedtls21` already in image via wpad) — and, since 2026-12-20, `lighttpd-mod-mbedtls` (18,310 B apk / 37,739 B installed, no new library): the TLS listener on :8082 through which the app on its https address loads the Library's files (DESIGN §install) | 1.4.85-r1, 10.47-r1 | **326,484** (318.8 KiB) | **701,056** (0.67 MiB) | 3 |
| **DLNA**: `minidlna` with `libffmpeg` satisfied by `libffmpeg-mini` (+ sqlite, jpeg-turbo, vorbis, flac, exif, id3tag, bz2, ogg, atomic) | 1.3.3-r1, 6.1.4-r1 | **2,101,334** (2,052.1 KiB) | **5,474,934** (5.22 MiB) | 11 |
| **Total MVP services (union)** | | **2,792,630 (2.66 MiB)** | **7,043,442 (6.72 MiB)** | **29** |

Individual key packages (for the estimate table in §5):

| Package | Version | apk bytes | Installed bytes |
|---|---:|---:|---:|
| `libffmpeg-mini` | 6.1.4-r1 | 852,252 | 2,659,626 |
| `libsqlite3-0` | 3.53.1-r1 | 553,579 | 903,970 |
| `libvorbis` | 1.3.7-r3 | 194,986 | 718,155 |
| `lighttpd` | 1.4.85-r1 | 183,775 | 351,378 |
| `libjpeg-turbo` | 3.1.1-r1 | 168,321 | 451,421 |
| `libpcre2` | 10.47-r1 | 128,264 | 324,408 |
| `kmod-fs-ksmbd` | 6.12.112-r1 | 117,253 | 263,372 |
| `minidlna` | 1.3.3-r1 | 114,198 | 206,600 |
| `ksmbd-server` | 3.5.6-r1 | 113,106 | 323,973 |
| `libflac` | 1.4.3-r1 | 81,699 | 157,245 |
| `libexif` | 0.6.25-r1 | 66,921 | 201,413 |
| `kmod-fs-netfs` (ksmbd dep) | 6.12.112-r1 | 43,550 | 92,576 |
| `libnl-core200` | 3.12.0-r1 | 35,188 | 74,916 |
| `wsdd2` | 2023.12.21~b676d8ac-r2 | 17,265 | 36,212 |
| `lighttpd-mod-webdav_min` | 1.4.85-r1 | 14,445 | 25,270 |
| `kmod-crypto-des/sha256/md5` (ksmbd deps) | 6.12.112-r1 | 18,404 | 40,106 |

**Flash budget** (verified arithmetic):

- Today: image 8,978,707 B of 16,252,928 B (0xf80000) → 7,274,221 B (6.94 MiB) left for
  `rootfs_data`.
- With all three services baked: image ≈ **11,771,337 B (11.23 MiB)** = 72.4% of the partition;
  **~4,481,591 B (4.27 MiB) left for `rootfs_data`** (jffs2 overlay: `/etc` changes, apk DB, logs).
  `docs/EXTROOT-TAILSCALE.md` records ~6.5 MiB free overlay after the extroot packages; this fits,
  but the margin is worth asserting in the manifest and simulator.
- Alternative if flash margin is disliked: bake only ksmbd + lighttpd (0.68 MiB) and install
  `minidlna` onto an extroot stick (2.05 MiB) — but then DLNA needs extroot + internet + the
  unresolved extroot apk-DB/OTA issue. Recommend **bake all three**; no package on the stick.
- No extra kernel module needed: `kmod-fs-ext4`, `kmod-usb-storage`, `block-mount`, `e2fsprogs`,
  `sfdisk` are already baked by the shipped extroot pass.

What each service actually does (verified from package files):

- **ksmbd** (`3.5.6-r1`, `kmod-fs-ksmbd 6.12.112-r1`): in-kernel SMB2/3 server + small
  `ksmbd.mountd` userspace daemon. Init generates `/var/etc/ksmbd/ksmbd.conf` from UCI
  (`/etc/config/ksmbd`); share options include `path`, `read_only`, `guest_ok`, `users`,
  `write_list`, `read_list`, `force_root`, `create_mask`, `dir_mask`, `hide_dot_files`,
  `veto_files`. It auto-tunes for low RAM: for `MemTotal < 134073 kB` (our 128 MB box) it writes
  `smb2 max read/write/trans = 128K` and `cache read/write buffers = no` (init script, verified).
  `allow_legacy_protocols` defaults 0 (SMB1 off). SMB3 encryption code is present in the module
  strings (software AES; slow on MIPS, leave signing default/auto). Module strings contain no
  `fruit`/Time Machine/streams support (see §2.3).
- **wsdd2** (`2023.12.21~b676d8ac-r2`): WS-Discovery (Windows network discovery) only; init waits 5 s
  then refuses to run unless `/etc/init.d/ksmbd running`. Adds no share functionality.
- **lighttpd** (`1.4.85-r1`): small event-driven HTTP server with **HTTP Range / 206 Partial
  Content / Content-Range** support (verified in binary strings: `http_range_rfc7233`,
  `206 Partial Content`, `Content-Range`, `Accept-Ranges`). TLS via bundled mbedtls (already in
  image). Built-in modules include `mod_alias, mod_staticfile, mod_access, mod_auth,
  mod_setenv, mod_dirlisting, mod_indexfile, mod_rewrite, mod_redirect`; stock config runs as user
  `http`/group `www-data`. `lighttpd-mod-webdav_min` adds `mod_webdav_min` (14,445 B apk): compiled
  with `with_webdav_locks=disabled`, `with_webdav_props=disabled` (OpenWrt Makefile passes enabled
  only for the full `lighttpd-mod-webdav`, which additionally needs `libsqlite3` + `libxml2`:
  full closure 1,258.2 KiB apk / 2.31 MiB installed). So `_min` does basic WebDAV
  (`GET/PUT/DELETE/MKCOL/MOVE/COPY/PROPFIND/OPTIONS`) without LOCK/PROPPATCH. If an iOS/macOS client
  turns out to require LOCK/props, swap to the full module (+~1.0 MiB apk / +1.6 MiB installed).
- **minidlna** (`1.3.3-r1`, `libffmpeg-mini 6.1.4-r1`): UPnP AV / DLNA server; serves original
  files, **no transcoding**. `libffmpeg-mini` decoder set is deliberately small (verified in
  OpenWrt `multimedia/ffmpeg/Makefile`: demuxers `avi flac matroska mov mp3 mpegps mpegts mpegvideo
  ogg`, decoders `ac3 flac jpegls mp2 mp3 mpeg1video mpeg2video mpeg4 mpegvideo opus png vorbis`;
  protocols `file` only; H.264/HEVC decoders are in the separate "patented" list, not needed for
  metadata/cover extraction). Enough to index tags/cover art for MP3/FLAC/OGG/MP4/MKV/AVI and
  JPEG/PNG; not a media player. Default UCI config: `port 8200`, `interface br-lan`,
  **`db_dir /var/run/minidlna`** — `/var` is tmpfs (`/tmp`), i.e. RAM by default — and
  `inotify 1`. `media_dir` defaults to `/mnt`; we must restrict it to `Music/Photos/Videos`.
  OpenWrt wiki explicitly warns that large libraries "may be slow or impossible due to RAM
  constraints" and that **inotify may not work on an overlayfs** path (use `inotify=0`, DB on disk,
  rescan on demand).

### 2.2 Explicitly rejected (with exact numbers / reasons)

| Candidate | Version | Closure (apk / installed) | Why rejected |
|---|---:|---:|---|
| `samba4-server` (+libs) | 4.22.7-r3 | 14.9 MB / **41.92 MiB** (27 pkgs) | Cannot fit (whole firmware partition is 15.5 MiB; installed 41.9 MiB); ksmbd is 0.83 MiB and 50× smaller |
| `rclone` | 1.75.2-r2 | 24.96 MB / **85.78 MiB** (Go binary + FUSE) | Does not fit flash or RAM; cloud sync is not the ask |
| `mpd-mini` + `mpc` | 0.23.16-r1, 0.35-r1 | 2,140.5 KiB / 5.20 MiB | A *player* needs an audio output: built with ALSA (`alsa-lib` pulls `kmod-sound-core`), plus `httpd` output (FLAC/Opus) exists in strings — but **no sound card**, no SMB/Bluetooth audio, and no web UI in feed (ARIANG is `ariang 1.3.11-r1`, 1.14 MB apk / 3.11 MiB installed, closure with nginx ~4.9 MB apk / 12.3 MiB installed). A server-side player adds CPU/RAM for no user benefit; PWA `<audio>` plays the file on the phone instead |
| `mpd-full` | 0.23.16-r1 | 6,949 KiB / 18.28 MiB | Same, plus pulseaudio/OpenSSL/ffmpeg: 18 MiB installed |
| `upmpdcli` | 1.8.11-r1 | 1,764.6 KiB / 5.38 MiB | UPnP *renderer* that drives MPD — needs MPD + an audio output; a renderer with no speaker is meaningless; 5.4 MiB installed for nothing |
| `shairport-sync-mini` / `-mbedtls` | 4.3.6-r2 | 10.3 MB / **20.8–21.8 MiB** | AirPlay *receiver*; must output to ALSA/pipe/stdout — no speaker/DAC, single USB port is storage; drags `libffmpeg-full` (13.4 MiB installed) + gnutls + dbus; 20.8 MiB installed is the second-largest package in the feed |
| `snapcast-server` / `-client` | — | **absent** | No package in any 25.12.6 `mipsel_24kc` feed (base, packages, luci, routing, telephony) or target/kmods; synchronized multi-room audio also needs audio endpoints and a source; out of scope |
| Music Assistant | — | absent (upstream Python/Docker server) | Official requirements: **64-bit OS, minimum 2 GB RAM**, Raspberry Pi 4/aarch64 or x86-64. TR1200 is 32-bit MIPS with 128 MB — categorically impossible |
| `nginx-ssl` (+util) | 1.30.7-r1 | ~2.57 MB / ~6.1 MiB | Redundant with uhttpd + lighttpd; adds OpenSSL 4.5 MiB installed |
| `nfs-kernel-server` | 2.8.4-r3 | 2,030.5 KiB / 4.02 MiB (31 pkgs) | SMB + WebDAV already cover iOS/macOS/Windows/Android; NFS is extra RAM/kernel modules for no owner-visible gain |
| `avahi-dbus-daemon` / `-nodbus` | 0.9_rc5-r1 | 0.14–0.34 MB / 0.28–0.72 MiB | Not needed: `travel.cat` resolves via dnsmasq; SMB `smb://travel.cat`, WebDAV `http://travel.cat:8081`; WS-Discovery via wsdd2; DLNA via SSDP. (`procd_add_mdns` in init scripts has no responder in the image — manifest has no `umdns`/`avahi` — so it is inert either way.) Note: if Bonjour discovery of the SMB/WebDAV server for macOS/iOS is later demanded, add `avahi-nodbus-daemon` (+~0.28 MiB installed) and reconsider. |
| `kmod-usb-audio` + `alsa-utils` | 6.12.112-r1, 1.2.11-r1 | 1,049.2 KiB / 2.77 MiB | No speaker to plug in; single USB port is the stick |
| `exfat`/`vfat` support (`kmod-fs-vfat`, `kmod-fs-exfat`, `exfat-mkfs`, `exfat-fsck`) | 6.12.112-r1 | 131.5 KiB / 0.24 MiB | Not needed for the ext4 library (one-time format); optional Phase 2 if "use stick as-is" (FAT/exFAT) is wanted |

### 2.3 Protocol findings that change the design (all verified)

1. **uhttpd cannot serve media.** OpenWrt's `uhttpd 2026.11.05~93b05e0b-r3` supports `If-Range` but
   has **no `206`/`Content-Range` handling** (checked `uhttpd/file.c` on `openwrt/uhttpd` master:
   only `uh_file_if_range`; built 25.12.6 binary strings contain `if-range`/`Content-Length` and no
   `206`/`Content-Range`). iOS Safari's AVPlayer needs byte-range support for reliable audio/video
   playback and seeking. Therefore **all media bytes (GET, Range, WebDAV PUT) go through lighttpd**;
   uhttpd keeps serving only the PWA shell and small JSON `tc-api` (also `uhttpd` default
   `max_requests 3` would otherwise let media starve state polling).
2. **CSP/cross-origin consequence.** `web/index.html` currently sends
   `default-src 'self'; img-src 'self' data:; connect-src 'self'` and PWA is `http://travel.cat`.
   Serving media/WebDAV from `http://travel.cat:8081` requires extending CSP to
   `img-src … http://travel.cat:8081; media-src 'self' http://travel.cat:8081; connect-src 'self'
   http://travel.cat:8081` plus lighttpd CORS response headers (and OPTIONS handling) for PWA
   uploads. Simpler long-term alternative (Phase 2): serve the whole PWA + `tc-api` CGI + media
   from lighttpd on port 80, retiring uhttpd for the app (uhttpd keeps the captive-portal endpoints). MVP
   can avoid CORS for writes by keeping PWA file mutations as small JSON actions through `tc-api`/
   `tc-state` and only doing cross-origin GETs (img/audio/video need no CORS) — see §4.6.
3. **minidlna defaults are RAM traps** for this box: `db_dir=/var/run/minidlna` (tmpfs/RAM) and
   `inotify=1`. Both must be overridden: `db_dir=/srv/media/.travelcat/minidlna`, `inotify=0`,
   `media_dir` limited to `A,/srv/media/Music`, `P,/srv/media/Photos`, `V,/srv/media/Videos`,
   `friendly_name` from the unit identity (e.g. "Cat-A Library"), `interface br-lan`. Rescan is
   triggered explicitly after uploads (debounced) or by a nightly cron; `notify_interval` default.
4. **SMB is the Apple Files / macOS / Windows path**; WebDAV is for apps that speak it (and PWA
   media plane); DLNA is for TVs/consoles. ksmbd init already sets `map to guest = Bad User` in
   the template and `procd_add_mdns "smb" "tcp" "445"` (inert without mDNS responder). Host is
   resolved as **`travel.cat`** by dnsmasq on the LAN (no NetBIOS/mDNS needed): `smb://travel.cat`.
   Windows discovery: `wsdd2` (needs ksmbd running; sleeps 5 s at start).
5. **Time Machine is not feasible honestly.** ksmbd needs Apple-specific SMB extensions
   (`fruit:time machine`, resource forks/streams). Linux 7.3 added ksmbd Apple Time Machine
   interoperability (Phoronix, 2026-08-26) — OpenWrt 25.12.6 runs Linux **6.12.112**, and the
   6.12 `ksmbd.ko` strings contain no fruit/time-machine support. Samba4 with `vfs_fruit` is
   41.9 MiB installed — impossible. So: no Time Machine target. Offer a **Backups** folder with
   manual/SMB copy and document photo/video backup flows instead (§4.7).
6. **AirPlay:** no server on this hardware. `shairport-sync` is a receiver needing an audio sink
   (rejected). What *does* work from the phone: iPhone Safari's native video AirPlay button to an
   Apple TV for MP4/H.264, iPhone Control Center AirPlay to an AirPlay speaker, and the normal
   phone→Bluetooth speaker route. No Plex/Jellyfin/Transcoding (no package, no 64-bit/CPU/RAM).
7. **RAM auto-tuning for ksmbd** is already in the package init (`64-128 MB`: 128 KiB SMB
   read/write/trans, no read/write cache buffers) — keep it, do not override upward.
8. **minidlna memory guidance** is explicit in the OpenWrt wiki: large libraries can be slow or
   impossible on RAM-constrained devices; build/rescan DB on disk, with `inotify` off. First scan
   of a real library must be measured on unit A.
9. **lighttpd upload temp dir is `/tmp` by default** (`server.upload-dirs = ( "/tmp" )` in stock
   `lighttpd.conf`) — `/tmp` is tmpfs. For WebDAV PUTs it must be moved to the stick
   (`/srv/media/.travelcat/tmp`) or a 1 GB video upload fills RAM. Also set
   `server.follow-symlink = "disable"`, block `/.travelcat`, and keep the media document root at
   `/srv/media`.
10. **`lighttpd` runs as `http:www-data`** in the stock init. Either chown the library
    `root:www-data` with setgid dirs and group write (preferred; ksmbd can run `force_root` with
    masks) or scope a dedicated config running as root; pick one and assert permissions in the
    simulator/bench.

---

## 3. Storage architecture

### 3.1 What ships today (extroot) and why the library must not live in the overlay upper

From `docs/EXTROOT-TAILSCALE.md` §2 and `files/usr/lib/travelcat/storage.sh`:

- Today the stick is formatted **GPT, one partition, whole disk**, ext4 label `travelcat-extroot`,
  and mounted as `/overlay` before `rootfs_data` (pivot via `fopivot`). The entire 64 GB is the
  overlay's `upper`/`work`; system config, installed packages, and everything written under `/` that
  isn't ROM end up mixed in `upper`.
- A baked `/etc/config/fstab` matches `travelcat-extroot` by label at preinit (`delay_root 5`,
  `anon_mount 0`), so first boot after OTA finds it. Hotplug explicitly skips extroot entries —
  inserting the stick needs a reboot. Yanking it while running is an overlayfs upper loss → I/O
  errors/crashes until reboot, ext4 journal recovery on next mount.

**Consequences for a media library:**

- If photos/music lived under `/overlay/upper/srv/media` (visible as `/srv/media`), then
  - pulling the stick crashes the router (vs. only pausing the library);
  - any overlay reset/wipe (`firstboot`/factory-reset helper, "format overlay") could erase user
    media — `factoryreset.c` in fstools targets the `rootfs_data` volume / `/overlay`; with extroot
    mounted the exact effect on the USB upper is **unverified** (`factoryreset.c` uses
    `volume_find("rootfs_data")`, which under extroot does not obviously point at `/dev/sda1`),
    so treat it as unsafe until proven;
  - user data and system data share one ext4 (`df /overlay` = free space; system writes can fill
    the library, user uploads can fill `/`, and `cp -a /overlay/upper` in `tc-storage` copies user
    media during setup);
  - OTA/extroot apk-DB staleness keeps coupling user storage to system upgrade risk.
- Therefore the library gets its **own ext4 data partition at `/srv/media`**, independent of the
  overlay, in every recommended layout. `/srv/media` is the single constant API/UI/service root —
  the layout behind it is an implementation detail.

### 3.2 Proposed layouts (one USB port, three cases)

| Layout | Stick partitions | `/srv/media` is | Pivot/extroot? | Pull-stick behavior | Setup cost | Tailscale/extras |
|---|---|---|---|---|---|---|
| **A. Library only — recommended default** | GPT: 1 partition, ext4 label `travelcat-media` (whole stick) | The partition, mounted by fstab label (auto-mount on hot-plug, no reboot) | **No** (router boots/runs from internal flash) | Router healthy; mount drops; services stop; reinsert → auto-remount & resume | Format only (seconds, no reboot) | Not available (needs extroot) |
| **B. Library + extras (Tailscale)** | GPT: p1 **2 GiB** ext4 label `travelcat-extroot` (overlay upper/work copy), p2 rest ext4 label `travelcat-media` | p2, mounted at `/srv/media` | Yes, on p1 (baked label fstab) | As today's extroot: p1 is the overlay upper → I/O errors/reboot needed; p2 also unmounts; library data on p2 stays intact on the stick | Format + copy upper + reboot (~existing flow) | Tailscale on p1 (RAM warning; see §5) |
| **C. Legacy extroot stick (already shipped/formatted)** | GPT: 1 partition label `travelcat-extroot` | **Not used for library.** Do not place user media in the overlay upper; offer "Re-prepare stick for Library" (erases stick; extras must be reinstalled) | Yes | Existing extroot behavior | Re-format (destructive, admin-gated) | Existing behavior unchanged |

Notes:

- **Layout A's mount is non-destructive and hot-pluggable.** A baked fstab entry
  (`config mount 'media'`, `option label 'travelcat-media'`, `option target '/srv/media'`,
  `option options 'noatime'`, `option enabled '1'`) lets `block` mount it at boot and on hot-plug
  (`auto_mount 1`, `anon_mount 0` still protects unknown sticks). No reboot, no pivot, and OTA
  keep-config does not touch the stick. Because fstab is baked in ROM (and kept), even a factory
  reset remounts a labelled media stick.
- **Layout B reuses the shipped extroot machinery** for p1 and adds p2 as a second fstab label
  mount. `block extroot` matches `travelcat-extroot` only; p2 is mounted later by fstab/hotplug.
  Services must wait for `/srv/media` (see §3.4).
- **Swap the 64 GB stick?** There is one port and one stick; changing layout **erases** a stick.
  Unit A's current stick is extroot (`docs/EXTROOT-TAILSCALE.md`) — treat it as dispose/re-format
  at the bench (or keep a separate stick for testing; owner decision, §8). No second USB device
  (audio, tether, second storage) can be plugged in at the same time as the stick.
- No exFAT/FAT support in MVP: a PC-formatted stick is not accepted silently; the flow formats it
  ext4 (with explicit warning) or does nothing. Optional Phase 2: read-only FAT/exFAT "use as-is"
  (+131.5 KiB apk for vfat+exfat+kmods).
- Minimum stick: existing engine requires ≥1 GiB and validates live sysfs (USB, removable,
  unmounted, capacity match, `confirm:'erase'`). Keep 1 GiB (Layout B needs ≥4 GiB to leave media
  room; enforce ≥4 GiB for B).

### 3.3 Directory structure on `/srv/media`

```
/srv/media/
  Photos/                 images (iPhone/Android uploads land here)
  Music/                  audio files; optional Cover.jpg/Album.jpg in album folders
  Videos/                 video files
  Files/                  documents, PDFs, misc (Apple-Files "Files" feel)
  Backups/                device/computer backup drops (manual / SMB copy)
  Shared/                 incoming upload basket ("Send to Travel Cat") — visible in UI
  .travelcat/             hidden system data; never listed, never shared, never DLNA
    library.json          index: version, generated_at, entries [{p,size,mtime,kind}], counts
    playlists.json        user playlists (names → relative paths)
    minidlna/             minidlna DB + art_cache (on disk, NOT tmpfs)
    tmp/                  lighttpd upload temp dir (same filesystem → atomic rename)
    incoming/             (only if same-origin staging is used) upload staging
```

- The root directory `/srv/media` is created at build/staging time or by `tc-media`; it exists
  (empty) even when no stick is mounted, so services/API can probe it safely.
- All user-visible paths are relative to `/srv/media`; the UI shows friendly names ("Photos",
  "Music", …), never `/srv/media`, `/overlay`, `/mnt` or an IP.
- Layout modes B/A are invisible to the user and to the PWA/API — both mount at `/srv/media`.

### 3.4 Engine changes (proposal; no code in this pass)

Keep the shipped extroot path **byte-compatible**; add a library layer.

- **`files/usr/lib/travelcat/storage.sh`** (read-only probe, one writer rules unchanged):
  - Extend `storage_probe()` to inspect `/proc/mounts` for `/srv/media` (source `/dev/sd*`, fstype
    ext4; or, if the library root is on `/overlay` legacy path, flag as legacy) and run `df -P
    /srv/media` for free/total; read `travelcat.config.storage_mode` (`none|media|extroot|combo`;
    absent = legacy extroot behavior) and `travelcat.config.library_enabled`.
  - Publish a new `storage.library` object in `state.json` (via `storage_publish_into`):
    `{mode, configured, mounted, root:"/srv/media", device, free, total, files, songs, photos,
    videos, kind:"media|extroot|combo|none", status:"none|offer|formatting|ready|missing|paused|error",
    busy, error, scan:{state,last,progress}, services:{smb,dlna,webdav,smb_addr,webdav_addr,dlna_name},
    password_set}`. Never expose secrets or filesystem internals.
  - Keep existing `storage.extroot` fields and states for existing UI/Tailscale untouched.
- **`files/usr/bin/tc-storage`**:
  - `storage.enable` (existing, extroot) unchanged for compatibility; add optional
    `layout` field? Better: new `library.enable` flow in tc-state/tc-storage:
    - `--layout media` (Layout A): validate device exactly as today (regex, sysfs USB + removable,
      unmounted, ≥1 GiB, size matches, `confirm=erase`), GPT one partition start=2048, rest minus
      1 MiB tail, `mke2fs -t ext4 -L travelcat-media -m 1 -F /dev/sdX1`, mount at `/srv/media`,
      mkdir Photos/Music/Videos/Files/Backups/Shared + `.travelcat/{minidlna,tmp}` with ownership
      policy, sync, `block mount` (or mount), set `travelcat.config.storage_mode=media`,
      `library_enabled=1`; no overlay copy, no reboot. Never auto-format.
    - `--layout combo` (Layout B): GPT p1 start=2048 size=2 GiB label `travelcat-extroot`; p2
      from end of p1 minus 1 MiB tail label `travelcat-media`; `mke2fs` both; copy
      `/overlay/upper` → p1/upper + create p1/work (reuse the shipped copy code); create p2
      dirs; write both fstab entries (by label; fstab already has extroot entry; add media entry);
      set `storage_mode=combo`, `storage_enabled=1`, `library_enabled=1`; reboot required.
    - Generalize `storage_fstab_write_enable()` (keep extroot behavior; add a media-mount writer
      that leaves the extroot config alone).
    - `library.disable` / eject: non-destructive; sync+umount `/srv/media` for Layout A (leave
      fstab/label; stick data intact); for B/legacy clears `library_enabled` only (media p2 not
      mounted; extroot untouched); PWA copy says nothing is erased.
    - `library.rescan`: trigger index rebuild + minidlna rescan; `library.password.set/clear`
      (write salted SHA-256 into `/etc/config/travelcat`; regenerate lighttpd htpasswd and ksmbd
      user via `ksmbd.adduser`, files mode 0600, never log).
  - Destructive paths do not change: `tc-api` + `tc-state` re-validate device/size/confirm, and
    `library.enable` **requires the 60 s physical admin grant** (same as `storage.enable`) —
    a guest on the open LAN can never format a stick.
- **`files/etc/config/fstab`** (baked): add the `travelcat-media` → `/srv/media` mount entry
  alongside the existing extroot entry; keep `anon_mount 0`, `anon_swap 0`, `auto_mount 1`,
  `auto_swap 1`, `delay_root 5` (bench-tune 3–5). This makes A/B/legacy coexist without
  per-device uci writes for the data partition.
- **New `/etc/init.d/tc-media` (or worker spawned by tc-state; START≈99, after tc-state):**
  - Waits briefly (e.g. up to 15 s on boot) for `/srv/media` to be mounted (p2 in combo, or
    already hot-mounted layout A).
  - If library disabled or stick missing: ensures ksmbd/minidlna/lighttpd are stopped and
    publishes `paused/missing`; no errors if absent.
  - If mounted: materializes missing default dirs, generates service configs from safe templates
    (no UCI/string injection):
    - `/etc/config/ksmbd` + share `travelcat` → path `/srv/media`, `guest_ok yes`, read-only for
      guests / `write_list` family when password set (or guest write only in explicit open mode),
      `hide_dot_files yes`, `veto_files /.travelcat/`, masks (`0664`/`2775`).
    - lighttpd dedicated config: `server.port = 8081`, bind LAN IP/br-lan only, document-root
      `/srv/media`, `server.upload-dirs = ( "/srv/media/.travelcat/tmp" )`, Range on (default),
      `server.follow-symlink = "disable"`, deny/forbid `/.travelcat` and dotfiles, WebDAV on
      `/dav` (or root) with Basic auth + CORS for `http://travel.cat`, user/group consistent with
      the ownership policy.
    - minidlna: `enabled 1` only when mounted; `interface br-lan`,
      `media_dir=A,/srv/media/Music`, `P,/srv/media/Photos`, `V,/srv/media/Videos`,
      `db_dir=/srv/media/.travelcat/minidlna`, `inotify=0`,
      `friendly_name=<unit cat name> Library`.
    - wsdd2 starts after ksmbd is running (its init already waits 5 s).
  - Starts services via their init scripts; on mount loss: stops them, publishes state; no writes
    to `/srv/media` when absent.
  - Indexing (`library.scan`): bounded walk (e.g. ≤20,000 entries default, skip `.travelcat`,
    symlinks, non-regular files; classify by extension: image/video/audio/other), write
    `.travelcat/library.json` atomically (tmp + rename); debounce rescans; run `nice -n 10`.
    Counts in state.json stay cheap (read index summary or cached counters, not a per-tick walk).
  - Debounced minidlna rescan after uploads (e.g. restart once 60 s after last change) or nightly
    cron; never scan on every boot if the index/db exists.
- **`files/usr/bin/tc-state` / `tc-api`:** new ops with the existing spool pattern and validation
  in both layers: `library.enable` (admin + device/size/confirm/layout whitelist),
  `library.disable`, `library.eject`, `library.scan`, `library.password.set/clear`,
  `library.playlist.save/delete`; publish `storage.library`; keep `storage.*`/`extras.*` intact.
  `tc-api` GET default JSON gains the library defaults (like the other objects). All POSTs remain
  tiny JSON; **no file bytes through tc-api** in the recommended path.
- **`tools/build-image.sh`:** add `ksmbd-server kmod-fs-ksmbd wsdd2 lighttpd lighttpd-mod-auth lighttpd-mod-authn_file
  lighttpd-mod-webdav_min minidlna libffmpeg-mini` to `PACKAGES` (pin `libffmpeg-mini` so the
  virtual `libffmpeg` cannot pull `libffmpeg-full`), and add the new init script/script files to
  `files/`. Manifest/simulator counts change (192 → 221 packages).
- **`tools/simulate-firstboot.sh`**: assert new packages/modules/init/baked fstab entries and that
  no library service starts/writes when `/srv/media` has no stick (no auto-format).
- **`tools/simulate-tcstate.sh`**: new scenarios (fake `TC_SIM_SYSFS`/`TC_SIM_MOUNTS`/`TC_SIM_FSTAB`
  already exist): layout media format happy path + refusals (no admin/confirm/size/mounted/<1GiB/
  non-USB); combo partition script and fstab labels; boot without stick → `none`/no writes; offer
  present; mount → ready/services; pull → missing/paused + services stopped; reinsert → resume;
  library disabled/eject non-destructive; password set/clear files/perms (no secret in state/log);
  playlist ops; rescan/index caps; never auto-mount unlabelled (anon_mount 0).
- **`tools/simulate-web.mjs`**: mock library states; tabs/grid/list/sheets, confirm/admin flow,
  upload progress/error, empty/missing/paused/full states, 320px and iOS keyboard/overlay checks
  (existing suites enforce 320×300 and a11y).
- **OTA:** `70-travelcat-migrate` gets a new schema step (idempotent) to assert any new
  defaults/firewall needs (e.g. LAN-only binding, service enablement delegated to tc-media).
  `/etc/travelcat` keep list unchanged (`/etc/config/travelcat` already kept; passwords/hashes in
  `travelcat.config`, not `/etc/travelcat`). minidlna/ksmbd configs are generated at runtime by
  tc-media (not hand-edited ROM files), so upgraded units cannot inherit stale defaults.

### 3.5 Boot, removal, errors, OTA, reset (exact behaviors to implement/test)

| Situation | Layout A (data-only) | Layout B (combo/extroot) |
|---|---|---|
| Boot, no stick | `/srv/media` empty mountpoint; services stopped; `library status none/missing`; router normal (delay_root 5 s still paid by existing baked extroot entry — tune later) | Same + extroot absent → internal flash overlay; extras off (shipped behavior) |
| Boot, stick in | fstab label mounts `/srv/media`; tc-media starts services; index loaded | preinit mounts p1 `/overlay`; p2 mounts by label; tc-media waits then starts services |
| Insert stick while running | block hotplug mounts `/srv/media` in ~2–5 s, no reboot; tc-media starts services, state flips ready | Hotplug does not mount extroot (existing rule); media p2 may mount, but p1 needs reboot — PWA shows "Restart to turn on extras"; existing copy |
| Pull stick while running | Kernel USB disconnect + ext4 errors logged; service reads fail; tc-media stops services; PWA banner "Library paused — USB stick was removed. Plug it back in."; router, Wi-Fi, PWA, OTA all healthy. Reinsert → remount/resume (no reboot); ext4 journal recovery on next mount if mid-write | p1 (overlay upper) loss → I/O errors/possible process crashes until reboot; p2 loss fails writes; copy "Keep the stick plugged in while Travel Cat is on" (as today) |
| Eject button | Settings/Library → Eject: sync + unmount `/srv/media`, services stopped; safe removal; reinsert remounts | Not available (overlay in use) — direct user to restart, then remove; or old disable flow |
| Format error / bad stick | Refuse with calm sentence; never partial-erase silently; stick untouched if pre-checks fail; errors from sfdisk/mke2fs mapped to plain text | Same |
| Disk full | Uploads refuse with "Storage full — delete something to make room." (check free space before upload; leave 256 MB reserve); writes fail cleanly; UI free bar updates | Same |
| OTA (keep-config) | No extroot → unchanged OTA path; image grows to ~11.8 MB (room check MemAvailable ≥16 MiB + image); media stick untouched; services in ROM replaced/restarted by new build; index/minidlna DB on stick persist (version field in library.json); ensure media services idle during OTA download (measure; OTA runs 03:00 quiet hour) | Extroot caveats from `EXTROOT-TAILSCALE.md`: first boot extroot via baked label, stale apk DB in USB upper (still bench-pending; now less relevant if all services baked in ROM); p2/media untouched |
| Factory reset | Internal `rootfs_data` reset does not erase the stick; baked fstab remounts the library after reset → photos/music survive (verify on bench; no automatic erase of library) | Reset with extroot stick inserted: exact effect unverified (`EXTROOT-TAILSCALE.md` caveat); media on p2 must survive; verify and add a dedicated "erase library" action separate from factory reset |

Wipe warning (mandatory copy on `library.enable`):
> **Everything on this stick will be erased.** This sets the stick up for Travel Cat's Library.
> Any files or extras already on it (including Tailscale/Extra storage) will be removed.

One-time setup requires flipping the side switch (60 s admin grant), matching the existing
"Erase & enable" pattern; **nothing is auto-formatted or auto-mounted from an unknown stick**
(`anon_mount 0` stays).

---

## 4. Product design: Travel Cat Library

### 4.1 Visual language (match the existing PWA)

- Entry: new Home row **Library** (between Wi-Fi networks and Install/Settings):
  - unset/no stick: label "Library", sub "Add a USB stick to keep photos, music & files", value "Set up" (or hidden until stick offered? keep a quiet row always in Simple tier so owners discover it);
  - ready: label "Library", sub "`64 GB · free`" (or counts when index valid: "1,284 photos · 320 songs"), value "Open";
  - paused/missing: amber chip/banner "Library paused — USB stick was removed" with "Plug it back in" copy; no modal.
- Library screen: existing cream/marmalade tokens (`--bg #FAF6EF`, `--accent #E8853D`, cards
  `--bg-card`, radius 14/18, system SF font), same header/back pattern, no new visual system.
  Inside Library: a compact top **storage card** (cat name + "63.2 GB free of 63.9 GB" + thin bar;
  when paused shows "USB stick missing"), a 4-way segmented tab bar **Photos · Music · Videos ·
  Files**, and a bottom mini-player bar when audio/video is active. Files tab contains the
  **Shared** tile ("Send me files" QR + Upload button) and folders grid (Photos, Music, Videos,
  Files, Backups). No JSON/technical strings; Addresses appear only in the collapsed "Connect
  another app or TV" help sheet (below).
- Empty states use the cat mascot (`#cat-offline`/existing SVGs) and one action; errors are one calm
  sentence + button (existing `.inline-note warn`, sheet patterns). Respect 320px and iOS keyboard
  overlay rules (`visualViewport`, no `prompt()`, existing sheet engine).

### 4.2 Information architecture

- **Photos**: responsive thumbnail grid (lazy `<img loading="lazy">`, no server-side thumbnails —
  browser downscales; full-size photos are typically 0.5–8 MB and 100 Mbit/Wi-Fi handles them),
  grouped by folder (and optional month if mtime is shown); tap → full-screen viewer (image;
  swipe/next, download/open in new tab; delete/rename from menu). HEIC photos: iOS Safari displays
  HEIC natively; Android/Windows browsers generally do not (bench check; document "open in Files
  app / download" fallback). No face recognition/albums/edit/slideshow in MVP.
- **Music**: shelves of album folders (cover from `Cover.jpg`/`Folder.jpg`/`Album.jpg` if present,
  else a cat paw placeholder) + "All songs" list; search box filtering the index (title/artist/
  filename/folder); tap to play queue; shuffle/repeat; playlists ("Add to playlist…" → saved in
  `.travelcat/playlists.json`); now-playing full sheet and a persistent bottom mini-player
  (`<audio preload="metadata">`). Metadata: MVP groups by folders/filenames + folder cover art;
  Phase 2 parses ID3v2 (MP3) in the browser via Range fetch of the first ~256 KB for title/artist/
  album/embedded APIC, and FLAC/M4A tags; no server-side tagger. Track formats depend on the
  browser codec (MP3/AAC/M4A/FLAC/Opus/OGG generally; WMA/ALAC-in-M4A varies) — unsupported files
  stay listed and downloadable.
- **Videos**: tiles with filename/size/date (no server-side duration/poster — Phase 2 could
  snapshot frames client-side if codecs allow, not MVP); tap → full-screen `<video controls
  playsinline>`; formats limited to phone codecs (MP4 H.264/AAC broadly; HEVC on Apple devices;
  MKV not in Safari). Unsupported files show a calm message with "Download" and the Files-app/VLC
  hint. No transcoding.
- **Files**: classic list (name, size, date, folder chevron), breadcrumb path, sort by name/date,
  `+` menu (Upload files / Upload photos / New folder), row menu (Rename, Move, Delete, Share /
  Copy link). Includes `Files/` (documents) and `Backups/`. Up to a few thousand entries per
  folder handled with client-side paging/virtualization.
- **Shared**: upload landing + QR (`http://travel.cat/#library/shared`, rendered client-side like
  the setup card's QR or as a small local QR lib? — no external JS; implement a tiny SVG QR
  generator vendored in `web/js` or reuse the existing QR tooling from `tools/make-cards.sh`
  pattern; verify no third-party requests under CSP) + "Send photos from this phone" button;
  plus **Connect another app or TV** collapsed help:
  - Apple Files / Mac / Windows: `smb://travel.cat` share **TravelCat** (read-only without the
    family password; family password to add/delete).
  - Apps: `http://travel.cat:8081/dav` (WebDAV; family password; no TLS on LAN — see security).
  - TVs/consoles: open the TV's media/DLNA app → **"<Cat name> Library"** (DLNA), browse
    Photos/Music/Videos.
  - No IP addresses shown; `travel.cat` is the only host string.

### 4.3 Uploads and previews from iPhone

- Photo/video picker uses `<input type="file" multiple accept="image/*,video/*">` plus an "Upload
  any file" picker; sequential uploads (1–2 at a time) with per-file progress and cancel; name
  collisions auto-suffix `name (2).ext`; reject paths >255 bytes/control chars; check free space
  via `state.storage.library.free` before starting and stop with a calm message when low; upload
  target folder = current folder (or Photos/Videos/Shared default).
- **Transport (proposed):** PWA PUTs raw bytes to the lighttpd WebDAV endpoint on `:8081` with
  Basic auth (`Authorization` header from `localStorage`, family password), CORS enabled for
  `http://travel.cat` (OPTIONS handled; `Access-Control-Allow-Headers: Authorization,
  Content-Type`, methods GET/HEAD/PUT/DELETE/MOVE/MKCOL/COPY). Lighttpd streams request bodies to
  `/srv/media/.travelcat/tmp` (on the stick, not `/tmp` RAM) and renames atomically. Alternative
  if CORS/OPTIONS proves awkward on iOS Safari (bench): same-origin `tc-api` streaming PUT to a
  disk staging dir + tc-state move, or serve the PWA from lighttpd in Phase 2. **Never** buffer
  uploads in `/tmp`/RAM or pass bytes through ash.
- Mutations (rename/move/delete/new folder): also standard WebDAV verbs via the same endpoint;
  alternate fallback for tiny ops via tc-state spool if auth model diverges. Either way, no shell
  interpolation of user names — pass via JSON and use validated NUL-delimited/exact verbs; reject
  `..`, `/` in names, dotfiles, `.travelcat`, symlinks.
- Preview: images (JPEG/PNG/HEIC on Safari/GIF/WebP), video (MP4), audio, PDF/text via browser
  native `<img>/<video>/<audio>/<iframe>`; unknown → download prompt. Previews and media GETs are
  read-only `http://travel.cat:8081/...` with Range, so playback and seeking work in Safari/Chrome.
  `CSP` additions required (§2.3 #2). Web Share API is unavailable on plain HTTP iOS (needs
  secure context) — provide "Copy link"/"Open" instead; bench `navigator.share` anyway.

### 4.4 Music playback & speakers (phone does the work)

- **Playback path:** PWA `<audio>` (and `<video>` for video) → HTTP GET with Range from lighttpd
  → phone decodes → phone audio route (Bluetooth speaker, AirPods, AirPlay speaker via Control
  Center, car, etc.). Router CPU only serves file bytes; no decoding/transcoding on the router.
- Background playback: set `navigator.mediaSession` metadata/actions (play/pause/next/prev/seek)
  best-effort; verify lock-screen/background behavior in iOS Safari standalone PWA on the bench
  (iOS may suspend web audio on lock in some versions — if so, document the honest fallback:
  play the same file from Files app/VLC over SMB/WebDAV, or keep Safari foreground). This is a
  **bench-gate**, not assumed.
- Cast/AirPlay: router is not an AirPlay receiver (impossible, §2.2). What works: iPhone's system
  AirPlay/Bluetooth routing of the phone's audio; Safari's native video AirPlay to an Apple TV for
  MP4/H.264. DLNA TVs pull audio/video directly from minidlna (independent of the phone).
- Multi-room sync (Snapcast-style) is explicitly out of scope; no server-side player/queue shared
  across phones in MVP (playlists are files on the stick; concurrent players are allowed).

### 4.5 Auth, admin gating, privacy

Look at `docs/DESIGN.md` §4: the router's AP is **open by default** (Wi-Fi password optional), the
PWA is open on LAN, and destructive/physical operations use the 60 s side-switch admin grant.
Apply the same philosophy, plus media needs its own write lock:

- **Destructive stick ops** (`library.enable`/format, re-prepare, wipe): physical side-switch
  admin grant + device/model/size match + `confirm:'erase'` + warning sheet — same as today's
  `storage.enable`. Never automatic, never from a hotplug.
- **Writes (upload/rename/delete/mkdir) from PWA/SMB/WebDAV:** recommended default is a **family
  password** set at first Library setup (the same simple passphrase for SMB/WebDAV/PWA writes;
  stored as salted SHA-256 in `/etc/config/travelcat`, synced to lighttpd htpasswd + ksmbd
  `ksmbdpwd.db`, mode 0600; never logged or shown in state). Reads on the Cat Wi-Fi stay open by
  default (the same trust model as the open PWA/setup card). Owner can also choose "Open library"
  (no password → writes open on Cat Wi-Fi, like guest SMB) or "Locked library" (reads also need
  password; note HTTP Basic over plain HTTP is cleartext — enable the AP Wi-Fi password if the
  library is locked; optional TLS on lighttpd with self-signed cert if WebDAV-over-HTTPS is
  required — bench iPhone cert trust). Owner decision §8.
- **DLNA is always unauthenticated on LAN** (SSDP/UPnP has no auth) — note in help text; owner can
  turn DLNA off in Library settings. SMB guest can be read-only; WebDAV read requires password in
  locked mode. Services bound to LAN only (ksmbd `interface lan`, minidlna `br-lan`, lighttpd
  bind br-lan/IP); WAN firewall already rejects input (`61-travelcat-net`); never expose on uplink.
- **Path safety:** fixed root `/srv/media`; reject symlinks (`server.follow-symlink = "disable"`,
  index skips symlinks, `find -xdev`), reject `.travelcat`/dotfiles from shares/WebDAV/DLNA/UI;
  validate names in tc-api/tc-state (no `/`, `..`, NUL, newline; UTF-8; ≤255 bytes); no shell
  interpolation; atomic writes via tmp+rename; no user-supplied paths outside the root.
- **Limits:** index cap (20k entries default) and scan timeout; max upload = 4 GiB (lighttpd
  `server.max-request-size`) and free-space reserve 256 MB; 2 concurrent uploads; no zip/tar
  generation; delete goes straight through (no trash in MVP? a `.travelcat/trash` is easy but
  doubles disk; owner decision, default no trash with clear confirm for folder deletes).
- **Exposed state/API** carries counts, sizes, free space, scan/service status, error sentences —
  never paths like `/srv/media` in the UI, never passwords/tokens/hashes, never host network
  internals.

### 4.6 Roles of each protocol (TV / phones / computers)

| Consumer | Protocol | How it connects | Notes |
|---|---|---|---|
| iPhone/iPad **Files** app, macOS Finder | **SMB (ksmbd)** | `smb://travel.cat`, share `TravelCat` | SMB2/3; guest read-only default, family password writes; no Time Machine |
| Windows Explorer | **SMB + WS-Discovery** | Explorer network → "Travel Cat" (`wsdd2`) or `\\travel.cat` | wsdd2 requires ksmbd running; 5 s startup delay |
| Android / third-party players (VLC, nPlayer, Infuse, Documents) | **SMB or WebDAV** | SMB `travel.cat`; WebDAV `http://travel.cat:8081/dav` | Best background/format support; codecs on the app side |
| **Travel Cat PWA** (Library tabs, player) | **HTTP via lighttpd :8081** (+ tc-api for state/actions) | Same phone, no app install | Range GET → audio/video seeking; uploads via WebDAV PUT or fallback |
| TVs / game consoles / AV receivers | **DLNA (minidlna)** | TV's Media/DLNA app finds "<Cat name> Library" | No auth; Photos/Music/Videos only; originals untouched; no transcode; MP4/H.264+MP3+JPEG safest; HEVC/MKV depend on TV |
| AirPlay | — | Phone AirPlay/Bluetooth routing (not a router AirPlay server) | Safari `<video>` AirPlay to Apple TV for MP4; no shairport-sync |

### 4.7 Backups — honest scope

- **Time Machine: no** (ksmbd on Linux 6.12 lacks Apple SMB extensions; Samba4 too big). Say so in
  the UI help so nobody configures a broken target.
- **What works:** `Backups/` folder in the library accessible via SMB/WebDAV/PWA for copying
  phone photos/videos, documents, and computer folders; a "Send to Travel Cat" upload landing
  (QR) from any phone browser; iPhone Photos can be uploaded via the Files picker or via Shortcuts
  "Save File" if the shortcut has a location the iOS Files app can reach (SMB mount in Files app
  can appear in Files; Shortcuts support for SMB locations is [UNVERIFIED]); Android backup apps
  that speak SMB/WebDAV (e.g. FolderSync) can target `http://travel.cat:8081/dav`; Mac/PC copy via
  Finder/Explorer over SMB. No automatic phone backup daemon (iOS forbids background web apps;
  no server-side agent for iOS/Android).
- Storage wear/health: single PNY stick, no RAID, no redundancy — copy important photos
  elsewhere occasionally; show a gentle reminder in the Library help ("This is one stick, not a
  backup service — keep a second copy of photos that matter").

### 4.8 Setup and error flows (non-technical, cat-themed)

1. **No stick:** Library row "Add a USB stick…". Screen explains one stick stores photos, music,
   videos, files; the stick uses Travel Cat's only USB port; "Nothing happens until you tap Erase
   & set up."
2. **Stick detected (offer):** shows exact model + size ("PNY USB 3.0 FD · 59.6 GB"). Two modes
   presented plainly (owner decision on default):
   - **"Just the Library"** (recommended): "Sets the stick up for photos, music & files. Ready in
     seconds — no restart. Your Wi-Fi stays the same."
   - **"Library + Tailscale"** (advanced/secondary; explains it uses a lot of memory and may make
     Travel Cat slow; needs a restart): two-partition layout B.
   Warning box: everything erased. Button requires side-switch admin grant (existing "One quick
   switch" sheet pattern): "Flip the switch on the side of Travel Cat to allow formatting."
3. **Formatting progress:** spinner + "Keep the stick plugged in and Travel Cat powered on." No
   auto-navigation away needed; state machine drives the sheet.
4. **Ready:** "Your Library is ready — 63.9 GB free." Tabs immediately usable; SMB/WebDAV/DLNA
   services up; show "Connect another app or TV" tip once.
5. **Pull/missing:** amber banner on Home + Library: "Library paused — USB stick was removed. Plug
   it back in." Layout A resumes automatically on reinsert; layout B prompts restart as today.
   In-flight upload/stream errors are calm sentences, not stack traces.
6. **Unreadable stick / unsupported fs / too small:** "This USB stick couldn't be read. Nothing
   was erased. Try another stick (at least 4 GB for Library)." Never loops or offers silent format.
7. **Disable/eject:** Settings → Library → Eject (safe remove) or "Stop using this stick"
   (non-destructive; files stay). Erase is a separate explicit action.

---

## 5. Package / RAM / fit estimate table

`Fits?` = fits ROM image (<= ~13.5 MB image leaving ≥2.5 MB overlay) and RAM (~58 MB available
baseline). RAM figures are **estimates [E]** to be measured on unit A (§7); installed sizes are
exact from the 25.12.6 index; apk sizes exact.

| Package / service | Version | Installed (closure) | apk (closure) | RAM idle → peak [E] | Fits? | Verdict |
|---|---:|---:|---:|---|---|---|
| **ksmbd** (`ksmbd-server`, `kmod-fs-ksmbd` + deps) | 3.5.6-r1 / 6.12.112-r1 | 0.83 MiB (with wsdd2) | 356.3 KiB | 2–4 MB → 10–15 MB (128 KiB SMB buffers, no cache) | **YES** (flash + RAM) | **MVP SMB server** |
| **wsdd2** | 2023.12.21~b676d8ac-r2 | 35 KiB | 16.9 KiB | ~1–2 MB → 2 MB | YES | **MVP** (Windows discovery) |
| **lighttpd + mod_webdav_min** (+ libpcre2) | 1.4.85-r1 | 0.67 MiB | 318.8 KiB | 2–4 MB → 6–10 MB (streaming buffers) | **YES** | **MVP media HTTP (Range) + WebDAV** |
| **minidlna** + `libffmpeg-mini` + deps | 1.3.3-r1 / 6.1.4-r1 | 5.22 MiB | 2,052.1 KiB | 5–10 MB → **15–30 MB during scan** | **YES**, scan watch | **MVP DLNA**; DB on disk, inotify off |
| **All MVP services together** | | **6.72 MiB** | **2.66 MiB** | **~10–20 MB idle → 30–45 MB peak** | Image ≈11.8 MB / 15.5 MiB; ~4.3 MiB `rootfs_data` left | **Recommended**; bench RAM, avoid scans at OTA time |
| Optional: full `lighttpd-mod-webdav` | 1.4.85-r1 | +1.6 MiB | +1.0 MiB | same | YES | Only if iOS/WebDAV needs LOCK/props |
| Optional: vfat/exfat (use-as-is sticks) | 6.12.112-r1 | +0.24 MiB | +131.5 KiB | kernel only | YES | Phase 2 |
| **Rejected:** `samba4-server` + libs | 4.22.7-r3 | 41.92 MiB | 14.9 MiB | high | **NO** | ksmbd is the answer |
| **Rejected:** `rclone` | 1.75.2-r2 | 85.78 MiB | 24.96 MiB | high | **NO** | not needed |
| **Rejected:** `mpd-mini` + `mpc` | 0.23.16-r1 | 5.20 MiB | 2,140.5 KiB | 3–8 MB | Flash yes, **no audio out** | No; phone plays files |
| **Rejected:** `mpd-full` | 0.23.16-r1 | 18.28 MiB | 6,949 KiB | 8–15 MB | Flash tight; no audio out | No |
| **Rejected:** `upmpdcli` | 1.8.11-r1 | 5.38 MiB | 1,764.6 KiB | 3–6 MB | Flash yes; needs MPD+sink | No |
| **Rejected:** `shairport-sync-mini` | 4.3.6-r2 | 20.81 MiB | 10,338 KiB | 10–20 MB | **Flash NO**; no sink | No |
| **Rejected:** `snapcast-*` | — | — | — | — | **no package** | No |
| **Rejected:** Music Assistant | — | — | — | min 2 GB RAM, 64-bit | **NO** | Not this hardware |
| **Rejected:** `nginx-ssl` (+util) | 1.30.7-r1 | ~6.1 MiB | ~2.6 MiB | 3–6 MB | flash tight | Redundant |
| **Rejected:** `nfs-kernel-server` | 2.8.4-r3 | 4.02 MiB | 2,030.5 KiB | 3–6 MB | flash tight | Redundant |
| **Rejected:** `kmod-usb-audio` + `alsa-utils` | 6.12.112-r1 | 2.77 MiB | 1,049.2 KiB | — | flash ok; no speaker/port | No |

**Memory interaction with OTA:** `tc-ota` checks `MemAvailable ≥ 16 MiB + image (~11.8 MB with the
new packages) ≈ 28 MB` before downloading into tmpfs. With media services idle (~10–20 MB on top
of baseline) roughly 38–48 MB remains — expected OK, but a running minidlna scan could push it
over. Since the room fix (docs/OTA.md §3.2) the updater calls for it: when the check refuses,
`tc-media quiesce` stops the services for the update — the stick stays mounted and no setting
moves — and `tc-media resume` starts them again when the update does not happen (the reboot does
when it does). Still to measure on the bench: MemAvailable with services up + one playback + a scan.
**Tailscale (72 MB RSS class) + media services is not expected to fit; warn in UI and do not
auto-enable both; bench if owner insists.**

---

## 6. Recommended architecture (summary)

1. **Bake** ksmbd + wsdd2 + lighttpd (+`mod_webdav_min`) + minidlna (+`libffmpeg-mini`) into the
   ROM image via `tools/build-image.sh` (+2.66 MiB apk → image ~11.77 MB of 15.5 MiB; ~4.3 MiB
   `rootfs_data` left). No packages on the stick; no internet needed at setup; OTA stays simple.
2. **Library root `/srv/media`**, always a dedicated ext4 data partition:
   - **Layout A (default):** one partition `travelcat-media`, baked fstab label mount, hot-plug,
     no pivot, no reboot, safe yank, OTA untouched, survives factory reset.
   - **Layout B (optional extras):** 2 GiB `travelcat-extroot` + remainder `travelcat-media`; reuses
     shipped extroot; documents yank caveat.
   - **Layout C:** legacy extroot sticks are not used for media; explicit re-prepare (erase).
3. **One service-lifecycle owner:** `/etc/init.d/tc-media` (or tc-state worker) starts/stops
   ksmbd/wsdd2/lighttpd/minidlna with `/srv/media` mount state, writes runtime configs (DB on disk,
   inotify off, Range on, upload tmp on stick, no symlinks, LAN-bound), keeps a bounded
   `.travelcat/library.json` index, debounces rescans.
4. **Bytes plane = lighttpd on :8081** (Range HTTP for PWA players/previews + WebDAV for
   uploads/other apps); **state/actions plane = uhttpd + tc-api** (tiny JSON spool, single writer
   tc-state, admin-gated format). PWA CSP/CORS extended accordingly (or later move the whole PWA
   onto lighttpd).
5. **PWA Library**: Photos / Music / Videos / Files segmented tabs + Shared upload/QR + collapsed
   "Connect another app or TV" sheet with `smb://travel.cat` and `travel.cat:8081/dav` and DLNA
   name; free-space card, previews, upload progress, rename/move/delete/new folder, playlists,
   now-playing bar; no OpenWrt internals, cat copy, existing tokens/sheets/a11y patterns.
6. **Security**: destructive format admin-gated (physical switch) + confirm; optional family
   password for writes (SMB/WebDAV/PWA), reads open on Cat Wi-Fi by default; DLNA open on LAN with
   a toggle; all services LAN-only; path/name validation; no secrets in state/logs.
7. **No** server-side media player/transcoder/AirPlay receiver/Time Machine/MA/Snapcast.

---

## 7. Bench / validation plan (unit A; **do not touch now**)

When unit A is free (after OTA work); use a disposable stick or the existing 64 GB stick knowing
Layout A/B **erases it**. Record numbers in this doc or a bench note.

1. **Build/flash:** add packages + files; `tools/build-image.sh all`; check manifest size/sha,
   image ≤ ~12 MB, `df /overlay` free `rootfs_data` ≥ ~3 MB; `simulate-firstboot`,
   `simulate-tcstate`, `simulate-web`, `simulate-ota` all green; flash unit A over cable (or OTA).
2. **Boot/timing:** baseline boot time with/without stick; `delay_root` 5 s wait; verify no
   library service starts when no stick; `free -m`, `cat /proc/meminfo` baseline.
3. **Layout A:** format via PWA flow (admin switch + confirm) → verify GPT/partition/label/ext4/
   fstab, dirs/permissions; hot-plug remount without reboot; upload photo via PWA (3 MB) and a
   large video (e.g. 300 MB) → watch RAM (no tmpfs spike: `df /tmp`, `/proc/meminfo`), lighttpd
   temp under `.travelcat/tmp`; pull stick during idle → state/banner/services stop; pull during
   upload → error sentence, remount/journal recovery on reinsert; reboot without stick → normal.
   Factory reset with stick inserted → verify library survives (and document).
4. **Layout B:** format with 2 partitions on a disposable stick; verify preinit extroot + p2
   mount; OTA keep-config first boot into extroot + p2 (also with p1 missing → fallback);
   stale-apk-DB check (all services baked → should be unaffected); disable extroot leaves media;
   disable library leaves extroot.
5. **Services / clients (real devices):**
   - iPhone Files app SMB (guest read, family write), macOS Finder SMB; Windows Explorer
     discovery via wsdd2 (with/without wsdd2 running); Windows direct `\\travel.cat`.
   - WebDAV from iPhone Files (or Documents/Readdle): HTTP vs HTTPS/self-signed, locking/props
     tolerance of `mod_webdav_min` (if client needs LOCK → test full `lighttpd-mod-webdav`).
   - PWA upload CORS/OPTIONS on iOS Safari, Android Chrome; upload from lock screen excluded.
   - TV/console DLNA discovery and playback (MP4/H.264, MP3, JPEG; note HEVC/MKV behavior);
     minidlna art cache/album art; friendly name.
   - iPhone Safari `<audio>`/`<video>` playback + seeking (Range verified in logs), lock-screen/
     background behavior + `navigator.mediaSession`; Bluetooth speaker routing; AirPlay video
     button; HEIC display/cross-browser; unsupported format messaging.
6. **RAM/CPU/speed measurements (exact commands):**
   - Idle and after starting each service: `ps` / `grep VmRSS /proc/<pid>/status` for
     ksmbd.mountd, wsdd2, lighttpd, minidlnad; kernel slab via `/proc/meminfo`; `free -m`.
   - First scan: create libraries of 100 / 1,000 / 5,000 files (`dd`/sparse copies or sample
     media); `time /etc/init.d/minidlna restart`; watch VmHWM, MemAvailable, CPU (`top -b -n1`);
     check DB/art_cache size on disk (must be under `/srv/media/.travelcat/minidlna`).
   - Throughput: `dd if=/dev/sda of=/dev/null bs=1M count=1024` (USB/CPU read), LAN HTTP read via
     `curl -o /dev/null -w '%{speed_download}' http://travel.cat:8081/...` on wired client and
     5 GHz phone; SMB read/write via Mac/Windows/iPhone; concurrent 2 SMB + 1 HTTP stream: CPU %,
     MemAvailable, playback glitches.
   - OTA interaction: with library ready + idle, check `tc-ota` room precheck (MemAvailable ≥
     16 MiB + ~11.8 MB); run a mock-channel OTA on unit A and verify quiet-hour pass; if short,
     add the pause hook and retest.
   - Tailscale + library (only if owner wants): install Tailscale on Layout B, measure RSS/OOM
     with media services idle and scanning; record verdict.
7. **Failure modes:** corrupt/unreadable stick, wrong fs, too-small stick, full disk (fill to free
   < 256 MB and upload), remove during write, power-loss during format (pre-checks/atomic label
   ordering), path traversal/name-injection attempts against tc-api and WebDAV, symlink in
   library, dotfile/DNA access blocked, unauthorized write when password set, guest SMB write
   refusal, admin grant expiry on format, LAN-only binding check from WAN side.
8. **OTA on the final build:** signed test channel cycle, verify keep-config keeps library mode/
   password hash/playlists (on stick), services regenerate, PWA updated, rollback path still
   healthy; `tc-ota health` unchanged.

---

## 8. Phase plan

**MVP (the market-ready slice)**

- Bake ksmbd/wsdd2/lighttpd-mod_webdav_min/minidlna with `libffmpeg-mini`; init script/tc-media;
  `library` state object, ops, validation, admin gating; baked fstab media entry.
- Layout A format/enable + detection + missing/paused/eject/reinsert; never auto-format.
- PWA Library: Home row; Photos (grid + viewer), Music (folder/album list + audio player +
  mini-player + playlists JSON + cover art from folder files), Videos (player with supported
  formats), Files (browse/upload/rename/move/delete/new folder/preview), Shared upload/QR tile,
  Connect-a-TV/app help sheet, storage free card, setup/wipe/admin/error sheets, missing-stick
  banner; CSP additions; complete a11y/320px/keyboard checks.
- Services: SMB read-only guest + optional family password writes; WebDAV HTTP (read/write);
  DLNA Photos/Music/Videos; `db_dir` on disk, `inotify=0`, rescan on upload/nightly; LAN-only.
- Tests: simulator scenarios + bench checklist above; no Tailscale+library claim until measured.

**Phase 2 (after MVP bench)**

- ID3v2/M4A/FLAC metadata + embedded art via Range in-browser; search polish; playlists
  import/export; QR share polish.
- Layout B (combo) shipping toggle (default hidden/advanced, RAM warning) + OTA/extroot bench
  closure; optional vfat/exfat read-only "use as-is"; full `lighttpd-mod-webdav` if iPhone
  WebDAV needs LOCK/props; HTTPS for WebDAV (self-signed) if required.
- Maybe move PWA + tc-api CGI to lighttpd on :80 (removes CORS/CSP cross-origin), keep uhttpd
  for the captive-portal endpoints.
- Optional trash folder, thumbnails-on-phone cache (`IndexedDB`), photo month grouping, exif
  dates, better TV compatibility checks.

**Explicitly not planned**

Music Assistant, Snapcast, MPD/upmpdcli/shairport-sync on the router, server-side transcoding,
Time Machine, Plex/Jellyfin, AirPlay server, rclone/cloud, NFS, multiple sticks, hot-yank extroot.

---

## 9. Owner decisions needed

1. **Default stick layout:** Library-only data partition (recommended: safe yank, no reboot, no
   pivot) vs Library+Tailscale two-partition combo (needs reboot, yank risk/RAM) vs keep extroot
   single-partition for everything (not recommended for media). Also: existing 64 GB extroot
   stick — may it be erased/re-prepared for the Library at the bench?
2. **Bake services into ROM (+2.66 MiB apk → image ~11.8 MB, `rootfs_data` ~4.3 MiB) vs bake only
   SMB/WebDAV and install minidlna on an extroot stick.** Recommend bake all (flash fits; simpler
   OTA; no internet at setup).
3. **Library password model:** default family password for writes (SMB/WebDAV/PWA), reads open on
   Cat Wi-Fi (recommended); or fully open (no password); or locked reads too. Note HTTP Basic is
   cleartext on an open AP → recommend enabling the existing Wi-Fi password alongside.
4. **DLNA exposure:** default folders Photos/Music/Videos only (Backups/Files hidden), DLNA on by
   default with a Library toggle? Friendly name "<cat name> Library"?
5. **SMB share name** (`TravelCat`?) and whether guest read-only should be the default (recommended)
   or password-required for everything.
6. **Music UX scope:** folder-based albums + folder cover art in MVP (recommended) vs must-have
   ID3/embedded art in MVP; background/lock-screen playback acceptance criteria (bench-gate); no
   multi-room sync — confirmed?
7. **Backups:** accept "Backups folder + SMB/WebDAV/manual copy + honest no-Time-Machine help"
   (recommended) or require a Mac/Windows/phone automatic-backup path before markets.
8. **Wipe/reset semantics:** confirm factory reset must leave Library media intact; confirm
   re-preparing a stick requires admin switch + erase sheet; wording of the wipe warning.
9. **Upload limits:** 4 GiB per file / 256 MB free reserve / 20k index cap acceptable? Delete
   permanent (no trash) vs small trash folder?
10. **Tailscale + Library coexistence:** allow with RAM warning (bench first) or make them
    mutually exclusive in the UI (recommend: allow only if bench shows stable MemAvailable ≥
    28 MB with both).

---

## 10. Verified sources and explicit unknowns

**Verified this pass (2026-12-18):**

- Package names/versions/sizes/deps: official 25.12.6 indexes
  `downloads.openwrt.org/releases/25.12.6/packages/mipsel_24kc/{base,packages,routing,telephony}/packages.adb`
  and `.../targets/ramips/mt76x8/{packages,kmods/6.12.112-1-a846a534ded0ac8aee22713ce7931f3e}/packages.adb`,
  decoded with ImageBuilder host `apk adbdump` (apk-tools 3.0.5); closures over
  `images/travelcat-25.12.6-unit-A-sysupgrade.manifest`.
- Package contents/configs/init scripts/binary capability strings extracted from the 25.12.6
  `.apk` files: `ksmbd-server-3.5.6-r1`, `kmod-fs-ksmbd-6.12.112-r1`, `wsdd2`, `lighttpd-1.4.85-r1`,
  `lighttpd-mod-webdav_min-1.4.85-r1`, `minidlna-1.3.3-r1`, `mpd-mini-0.23.16-r1`,
  `upmpdcli-1.8.11-r1`, `shairport-sync-mini-4.3.6-r2`, `uhttpd-2026.11.05~93b05e0b-r3`.
- `uhttpd` Range absence: `openwrt/uhttpd` master `file.c` has only `If-Range`/`uh_file_if_range`
  and built 25.12.6 binary has `if-range` but no `206`/`Content-Range`; lighttpd 1.4.85 binary
  has `http_range_rfc7233`/`206 Partial Content`/`Content-Range`/`Accept-Ranges`.
- `libffmpeg-mini` decoder/demuxer lists: `openwrt/packages` `openwrt-25.12/multimedia/ffmpeg/Makefile`.
- `lighttpd-mod-webdav` vs `_min` build flags (`with_webdav_locks/props` enabled only for full):
  `openwrt/packages` `openwrt-25.12/net/lighttpd/Makefile`.
- OpenWrt wiki ksmbd (UCI options, low-RAM buffer tuning) and MiniDLNA (DB on disk, inotify on
  overlayfs caveat, large-library RAM warning); Music Assistant installation requirements
  (64-bit, ≥2 GB RAM, RPi4+/x86-64); Linux 7.3 ksmbd Time Machine interoperability (Phoronix
  2026-08-26) vs OpenWrt 25.12.6 kernel 6.12.112.
- Repo files: `docs/DESIGN.md` (§1, §2.4, §4, §5, §7), `docs/EXTROOT-TAILSCALE.md`,
  `docs/USB-MODES.md`, `docs/IMAGE-MANIFEST.md`, `docs/OTA.md`, `files/usr/bin/tc-storage`,
  `files/usr/lib/travelcat/storage.sh`, `files/www/cgi-bin/tc-api`, `web/index.html`,
  `web/js/app.js`, `web/css/app.css`.

**Explicit unknowns (must be answered on unit A / real clients; no hardware touched now):**

- Actual RSS/VmHWM of ksmbd.mountd, kernel ksmbd slab, wsdd2, lighttpd, minidlnad (idle and under
  transfer/scan) on this 128 MB box; minidlna scan time/RAM for a real library; whether OTA's
  MemAvailable room check still passes with services up/scanning.
- Layout A/B real behavior: `block` fstab label mount for `/srv/media` on hotplug and at boot;
  ext4 journal recovery after yank during write; factory-reset effect on each layout (especially
  extroot + reset as flagged in `EXTROOT-TAILSCALE.md`); whether baked fstab with both label
  entries behaves as expected when only one stick is present.
- OTA keep-config with the new packages baked and both layouts (first-boot extroot; stale USB
  apk DB; tc-media regenerating configs; library index/minidlna DB persistence).
- iPhone Safari: WebDAV upload CORS/OPTIONS, HTTP vs HTTPS/self-signed cert acceptance in Files
  app, `mod_webdav_min` (no LOCK/props) compatibility with Files/Documents; SMB guest/write
  behavior on iOS 18/26; background/lock-screen audio playback + Media Session; `navigator.share`
  absence on plain HTTP; HEIC display on iOS vs Android/Windows; video codecs (HEVC/MKV) in
  Safari vs TV DLNA.
- DLNA client compatibility across TV brands/consoles with `libffmpeg-mini` (cover art/metadata
  and protected-codec files); `wsdd2` discovery on real Windows; macOS Finder SMB with ksmbd
  signing/guest.
- Lighttpd upload temp dir / WebDAV PUT behavior for multi-hundred-MB files, free-space handling,
  and CPU cost of HTTP/SMB serving at 100 Mbit on the single core alongside tc-state polling.
- ksmbd XATTR/Apple metadata limitations for macOS Finder (file forks/resource forks) — documents
  upload/copy may lose Finder tags/resource forks; acceptable for media library, note in help.
- Whether enabling Tailscale (Layout B) and media services together is stable at all on 128 MB.
- Exact admin/password UX choices listed in §9 (owner decisions).

---

## 11. MVP implementation status (2026-12-18, `feat/library-mvp`)

Owner decisions §9 all locked and implemented for the MVP slice (Layout A only; Layout B/combo
stays Phase 2). Built on `feat/open-wifi` tip `d8e2adb` in `~/Projects/travel-cat.library`; unit A
not touched.

- **Packages baked in ROM** (`tools/build-image.sh`): `ksmbd-server kmod-fs-ksmbd wsdd2 lighttpd
  lighttpd-mod-webdav_min minidlna libffmpeg-mini-any`. The `-any` virtual name pins the mini
  provider: `libffmpeg-full` also *provides* `libffmpeg-mini`, so plain `libffmpeg-mini` resolved to
  full ffmpeg (+14 MiB installed) and overflowed flash. Unit A image: **11,206,931 B (10.69 MiB) of
  15.5 MiB**, ~4.81 MiB left for `rootfs_data`. `ksmbd.ko`, all services, and configs are in the
  squashfs; the package boot links are removed by `62-travelcat-library` so procd never starts them
  with stock defaults — only `tc-media` starts/stops them with `/srv/media`.
- **Engine**: `files/usr/lib/travelcat/media.sh` (read-only `media_probe`, path/name validation,
  password helpers) + `files/usr/bin/tc-media` (format/sync/stop/eject/rescan/password/upload/file
  ops/playlists) + `files/etc/init.d/tc-media`. `tc-state` publishes `storage.library`
  (`mode`, `used/free/total`, index counts, `password_set`, `dlna`, `share`, `dlna_name`, scan,
  services, error) and drains the library ops; `tc-api` streams uploads to
  `/srv/media/.travelcat/tmp`, pre-checks 4 GiB / 256 MB free / 20k entries, serves
  `GET ?op=library.index`, and verifies the family Basic token for writes. Password material:
  salted SHA-256 + token hash in `/etc/config/travelcat`; root-only 0600
  `/etc/travelcat/library.auth` (kept across keep-config OTA) feeds the lighttpd plain userfile and
  `ksmbd.adduser`; never in state/log.
- **Services**: ksmbd share `TravelCat` (guest read-only, `write_list family`, hidden dotfiles,
  veto `.travelcat`); lighttpd :8081 bound to the LAN IP (Range static + `/dav` WebDAV + CORS +
  write-method Basic auth, upload temp on the stick, no symlinks/dotfiles); minidlna DB/art cache
  under `/srv/media/.travelcat/minidlna`, `inotify 0`, `interface br-lan`, friendly name
  `<cat> Library`, expose only Photos/Music/Videos, rescan after upload and nightly cron (02:43);
  wsdd2 starts after ksmbd. Missing/unmount stops all services; reinsert resumes without reboot.
- **PWA** (`web/`): Home Library row + missing/paused banner; Library screen storage card,
  Photos/Music/Videos/Files tabs; Photos grid + viewer (+ HEIC message); Music folder albums with
  folder cover art, search, queue, persistent mini-player, MediaSession metadata/actions, playlists
  JSON; Videos player + unsupported-format calm message; Files browse/upload progress/rename/move/
  delete/new folder/preview + Shared QR tile + `#library/shared` landing; Connect-a-TV/app + Backups
  help sheet; setup/wipe/admin/password/DLNA/error/missing sheets on the existing sheet engine;
  Tailscale RAM warning chip; CSP extended for `http://travel.cat:8081` img/media/connect.
- **Tests**: `simulate-tcstate.sh` → 23 scenarios / 560 checks GREEN (includes new `library`
  scenario: offer, admin-gated format, configs, upload limits, index cap, password rotation, DLNA,
  paused/missing/reinsert, non-destructive disable, media survival); `simulate-web.mjs` → 227
  checks GREEN (all new Library states/sheets/upload/a11y/320px; screenshots in
  `build/sim-web/screens/`); firstboot on unit A GREEN (schema 2, baked media fstab, services,
  no library writes on a stickless boot).
- **Bench/spec unknowns surfaced by implementation**: apk provider resolution for `libffmpeg`
  (needed `libffmpeg-mini-any`); BusyBox image has no `stat` applet (tc-media uses `ls`/`date -r`);
  lighttpd `mod_webdav_min` module name is `mod_webdav_min`, and write-only auth needs
  `$HTTP["request-method"]`; ksmbd `force_root` + `write_list` guest/write semantics must be
  confirmed with real iOS/macOS/Windows clients; WebDAV PUT/alias/CORS on Safari still a bench item;
  `ksmbd.adduser -p` briefly exposes the password on the command line (no stdin option documented) —
  verify on unit A; minidlna runs as `user root` in the generated config (package creates no
  `minidlna` user in the image); §7 RAM/scan/OTA interactions remain unmeasured.
