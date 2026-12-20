# Roadmap — libvirt capability coverage

How the app's feature set maps onto what libvirt offers for **remote** management
(libvirt 12.4 client; qemu+ssh, qemu+tls or qemu+tcp transports). ✅ done · 🔨 planned (phase) · ⬜ not planned.

| Area | libvirt capability | Status |
|---|---|---|
| Connections (qemu+ssh / +tls / +tcp, system or session, test driver) | `virConnectOpen` | ✅ |
| Local `qemu:///`, Xen/LXC/bhyve, libssh transports | — | ⬜ N/A on macOS (no local hypervisor; remote-only client build) |
| VM list + live state | `virConnectListAllDomains`, `virDomainGetState` | ✅ (event-driven list) |
| VM search / filter | client-side filter | ✅ |
| Lifecycle (start/shutdown/reboot/destroy/pause) | `virDomain*` | ✅ |
| Managed save (hibernate to disk) | `virDomainManagedSave*` | ✅ |
| Create VM (wizard, per-OS tuning) | `virDomainDefineXML`, domain capabilities | ✅ |
| Hardware editing, add/remove with rules (staged) | `virDomainDefineXML` | ✅ |
| CD-ROM media change (live) | `virDomainUpdateDeviceFlags` | ✅ |
| Delete VM + storage cleanup | `virDomainUndefineFlags`, `virStorageVolDelete` | ✅ |
| Autostart, boot order, firmware info | `virDomainSet/GetAutostart` | ✅ |
| Graphical console (SPICE + VNC over SSH tunnel) | `<graphics>` + external clients | ✅ |
| Console detach + fullscreen window | AppKit window reparenting | ✅ |
| SPICE clipboard (UTF-8 text) | spice-gtk main channel | ✅ |
| Live performance stats (CPU %, memory) | `virConnectGetAllDomainStats` | ✅ (5 s poll) |
| Guest IP addresses | `virDomainInterfaceAddresses` (agent/lease) | ✅ |
| Guest agent info (hostname, OS, mounts) | `virDomainGetGuestInfo` | ✅ |
| Snapshots (create/revert/delete) | `virDomainSnapshot*` | ✅ |
| Clone VM | XML transform + `virStorageVolCreateXMLFrom` | ✅ |
| ISO upload from the client | `virStorageVolUpload` + streams | ✅ |
| Serial console (headless VMs) | `virDomainOpenConsole` + streams | ✅ |
| Live hotplug (disk/NIC/USB attach-detach) | `virDomainAttach/DetachDeviceFlags` | ✅ |
| Live CPU/memory resize | `virDomainSetVcpusFlags/SetMemoryFlags` | ✅ |
| Event-driven domain refresh | `virConnectDomainEventRegister` | ✅ |
| Storage pool manager (start/stop/rescan, vol create/delete) | `virStoragePool*` | ✅ |
| Storage pool event refresh | `virConnectStoragePoolEventRegisterAny` | ✅ |
| Virtual network manager (define/start/stop, XML editor) | `virNetwork*` | ✅ |
| Host dashboard (node info, VM counts, libvirt version) | `virNodeGetInfo`, `virConnectGetLibVersion` | ✅ |
| Host memory live stats | `virNodeGetMemoryStats` | ✅ |
| Keyboard shortcuts + Virtual Machine menu (lifecycle) | SwiftUI `Commands` | ✅ |
| Send Key (Ctrl+Alt+Del, Ctrl+Alt+Fn, SysRq, …) | `virDomainSendKey` | ✅ |
| Guest-reported memory (balloon stats) | `virDomainSetMemoryStatsPeriod` + `balloon.usable` | ✅ |
| CI (swift test + app build) | — | ✅ |
| Volume resize / wipe | `virStorageVolResize`, `virStorageVolWipe` | ✅ |
| VM screenshot | `virDomainScreenshot` | ✅ (Overview tab) |
| App preferences (clipboard, default tab) | — | ✅ |
| VNC clipboard redirection | RoyalVNCKit | ✅ |
| SPICE audio playback | spice-gtk playback channel → CoreAudio `AudioQueue` | ✅ |
| SPICE microphone (record channel) | spice-gtk record channel | ⬜ needs mic entitlement + consent prompt |
| Block / disk I/O stats (Overview) | `virConnectGetAllDomainStats` | ✅ |
| Network I/O stats (Overview) | `virConnectGetAllDomainStats` | ✅ |
| Per-device disk & NIC I/O (Overview) | `VIR_DOMAIN_STATS_BLOCK` / `INTERFACE` | ✅ |
| Historical CPU/mem/IO graphs (Overview) | buffered domain stats + Swift Charts | ✅ |
| Guest port forwarding + SSH/browser quick-connect | reuse SSH `-L` tunnel to guest IP | ✅ |
| Tabbed host detail (Info / Storage / Networks) | sidebar host selection + `TabView` | ✅ |
| Config drift detection (live vs saved XML) | `virDomainGetXMLDesc` flags | ✅ |
| Config drift revert + power-off warnings | live attach/detach, vCPU/memory | ✅ |
| SPICE multi-monitor (display picker) | spice-gtk display channels | ✅ |
| virtio-gpu GL scanout (EGL/DMA-BUF) | spice-gtk `gl-draw` | ⬜ N/A on macOS remote |
| virtio-gpu GL fallback (disable `<gl enable='yes'/>`) | standard SPICE framebuffer | ✅ |
| Migration between hosts | `virDomainMigrate*` | ⬜ — single-host focus |
| Checkpoints / incremental backup | `virDomainCheckpoint*` | ⬜ niche |
| Secrets management (ceph/iscsi auth) | `virSecret*` | ⬜ niche |
| Developer ID signing + notarization | — | ⬜ distribution |