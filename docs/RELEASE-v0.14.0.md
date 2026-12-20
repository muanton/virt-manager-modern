# v0.14.0 — Mac-native pass: consoles, audio, menus, safer editing

Native macOS app for managing remote QEMU/KVM hosts over libvirt.

This release reviews the whole app with one rule: keep only what can work from a
Mac client, and make that work properly.

## New

- **SPICE audio that actually plays.** Guest sound now goes from the playback
  channel to CoreAudio (`AudioQueue`, with a small jitter buffer and guest
  volume/mute). Previously audio relied on GStreamer plugins that were never
  bundled, so it was silent. The Settings toggle takes effect immediately.
- **Virtual Machine menu** in the menu bar with shortcuts for Start/Resume (⌘↩),
  Pause (⇧⌘P), Shut Down (⇧⌘D), Reboot (⇧⌘R), Force Off (⇧⌘.), Save State,
  Clone and Delete. ⌘1–⌘4 switch tabs, and File gains New Virtual Machine (⇧⌘N)
  and Add Connection.
- **Send Key** (menu bar and console toolbar): Ctrl+Alt+Delete,
  Ctrl+Alt+Backspace, Ctrl+Alt+F1…F12, Print Screen and Super. These are combos
  macOS intercepts itself, sent via `virDomainSendKey`.
- **TLS and TCP connections** in addition to SSH, for system or user session.
  Raw `qemu+ssh://user@host:port/system` URIs now get console tunnels too.
- **Guest-reported memory.** With a virtio balloon, memory shows what the guest
  actually uses instead of the host RSS it holds (Settings → Monitoring).
- **Connection errors explain themselves**: unknown host key, key passphrase
  not in the agent, refused, unresolvable, and so on. For SSH hosts, an **Open in
  Terminal** button lets you accept the host key or unlock the key.

## Console fixes

- Retina: the guest drew at half size and clicks landed in the wrong place in
  large windows. It is now 1 point per guest pixel, scaled down only to fit.
- SPICE keyboard: arrows, Home/End, Insert/Delete, right-hand Ctrl/Alt and ⌘
  were sent as the wrong keys. ISO §/` keys are swapped correctly, and JIS, F13,
  F14 and keypad = are mapped.
- Modifiers no longer stick after ⌘-Tab (SPICE and VNC), and keys pressed
  with ⌘ held are released.
- Trackpad scrolling is smoothed (it used to fling the guest by hundreds of
  lines). Mouse back/forward buttons map to side/extra buttons.
- Pasting non-ASCII text (accents, emoji) into SPICE guests works, and the
  guest is always answered.
- Fixed use-after-free crashes when a serial console closes or a SPICE console
  is torn down, and races when switching VMs while a tunnel was still opening.
- SSH tunnels are stopped on quit. They run with BatchMode, never ride a
  ControlMaster, support IPv6 targets, and report ssh's actual error.
- The detached window follows VNC resolution changes. Closing a fullscreen
  detached window no longer leaves an empty black Space.
- A closed VNC/SPICE connection shows Retry instead of "Starting…" forever.
- TLS/TCP connections connect to the host's address instead of the Mac's own
  127.0.0.1.

## Correctness of edits (domain XML)

- Console passwords (`passwd`) are no longer stripped by every edit.
- **Delete VM** only pre-selects storage this VM owns alone. Disks shared with
  other VMs (such as a clone's shared disk), read-only or shareable disks are
  flagged and left unchecked. Fixed a crash with duplicate volume paths.
- **Clone** remaps block and pool-volume disks, keeps SMBIOS UUIDs consistent,
  and "Skip" does what it says.
- vCPU edits keep `current` and `<topology>` consistent. Bus changes pick a
  valid target and drop stale addresses. Disk format follows the chosen volume.
  Controller models reset on type change. virtiofs adds the required shared
  memory backing.
- Revert-to-saved handles CD-ROM media and online vCPUs. "Save running config"
  stores the migratable XML without runtime-only state.
- The firmware warning appears only when you actually change firmware.
- New VMs: one socket with N cores, `discard='unmap'`, balloon stats period, and
  the SPICE agent channel only for SPICE displays.

## Removed (can't work from a Mac client)

- Local `qemu:///system` connections, Xen/LXC/bhyve drivers and the libssh
  transports. There is no local hypervisor on macOS, and the bundled libvirt is
  a remote-only client.
- The SPICE microphone (record channel), which would need a mic entitlement and
  consent prompt.
- Hardware options that have no meaning for a remote Mac console or the
  platform: SPICE GL "on", smartcard, WebDAV and spiceport channels, diag288 and
  tpm-spapr. IDE is hidden on Q35.
- Terminal launching no longer uses AppleScript (no Automation prompt; works
  under the hardened runtime).

## Build from source

```sh
git clone https://github.com/muanton/virt-manager-modern.git
cd virt-manager-modern
git checkout v0.14.0
make && make run
```

See [BUILDING.md](BUILDING.md). Local builds are ad-hoc signed; maintainers can
produce a notarized zip with `make release`.

## Known limitations

- **virtio-gpu GL scanout** (`<gl enable='yes'>`) is not rendered in-app
- **Config drift revert** covers hot-pluggable changes only
- **No microphone input** for guests; audio is playback-only
- **arm64 / Apple Silicon only**
- **No live migration** between hosts

## Changelog

### v0.14.0

- Native CoreAudio SPICE playback; Virtual Machine menu + Send Key; TLS/TCP
  connections; guest-reported memory; Retina-correct consoles; keyboard,
  modifier, scroll and clipboard fixes; console/serial crash fixes; safer
  Delete/Clone and XML edits; removed options that can't work on a Mac

### v0.13.0

- Tabbed host detail (Info / Storage / Networks) replacing the host modals
- Guest port forwarding with SSH / open-in-browser quick-connect

## Source (GPL-2.0)

Tag **`v0.14.0`**: https://github.com/muanton/virt-manager-modern/tree/v0.14.0
