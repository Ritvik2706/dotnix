# Arch → Fedora 45 (with Fortnite)

Fedora goes into a new btrfs subvolume beside Arch. Your home (`@home`) is
mounted as it is: dotnix, projects, Steam, browser profiles, ssh keys and
`~/.config` carry over untouched. Arch's `@` subvolume stays put (bootable with
Secure Boot off, or restorable from its snapshot). Windows isn't touched.

| Script | Where | What |
|---|---|---|
| `fedora/prep-arch.sh` | Arch | saves what Fedora needs into `~/arch-migration`, makes the `/boot` partition and `@fedora`, snapshots Arch |
| `fedora/setup.sh` | Fedora | everything else, in resumable steps (`--list`, `--redo STEP`) |
| `fedora/eac.sh` | Fedora | the Fortnite part: signed kernel + NVIDIA, Secure Boot keys, daily updates |

Your dotnix scripts now run on both distros (`system/distro.sh` holds the
differences), so Arch keeps working exactly as before.

---

## 1. On Arch, in a terminal

1. Commit and push what matters. `fedora/prep-arch.sh --check` lists every
   repo under `~/github` with uncommitted or unpushed work. Most important:
   dotnix, `projects/lumen`, `projects/niri` (branch `dotnix-patches` has no
   upstream: push it somewhere, or copy the repo off this disk).
2. Run `fedora/prep-arch.sh`. It asks for sudo, and asks before creating the
   partition (partition 6, ext4 `FEDORA_BOOT`, in the 781 MiB of free space after
   the btrfs partition; nothing existing moves).
3. Run it **again right before you install**, so the snapshots and the saved
   Wi-Fi/Bluetooth/face-model copies are current.

## 2. The USB stick (4 GB+, gets wiped)

1. Download **Fedora Workstation 45, x86_64, Live ISO** from
   fedoraproject.org/workstation/download, and its `CHECKSUM` file. Check it:
   `sha256sum -c *CHECKSUM --ignore-missing`.
2. Plug the stick in, find it with `lsblk` (by size, *not* `nvme0n1`), then
   `sudo dd if=Fedora-Workstation-Live-*.iso of=/dev/sdX bs=4M oflag=direct status=progress`.

## 3. Install

1. Reboot, press **F12** at the Razer logo, pick the USB stick. Secure Boot can
   stay off for now.
2. In the live session: connect Wi-Fi (top right), then **Install Fedora**.
3. Language, keyboard (US).
4. **Disk: this is the step that matters.** Pick `nvme0n1`, then the mode that lets
   you assign mount points yourself. In the new installer that's "Mount point
   assignment"; the fallback is "Advanced: Blivet-GUI". **Never** pick
   "Use entire disk", "Reclaim space" or "Share disk".

   | Mount point | Device | Format? |
   |---|---|---|
   | `/boot/efi` | `nvme0n1p1` (200 MiB, vfat) | **No** (Windows and Arch boot from it) |
   | `/boot` | `nvme0n1p6` (`FEDORA_BOOT`, ext4) | Yes (it's empty) |
   | `/` | btrfs subvolume **`@fedora`** on `nvme0n1p5` | Yes only if it insists: that recreates just this empty subvolume |
   | `/home` | btrfs subvolume **`@home`** on `nvme0n1p5` | **No** |

   Leave everything else alone: `nvme0n1p3`/`p4` (Windows), and the `@`, `@log`,
   `@pkg`, `@.snapshots`, `@arch-pre-fedora`, `@home-pre-fedora` subvolumes.
   **If it wants to reformat the whole btrfs partition (`nvme0n1p5`), stop and
   back out.** That would erase Arch and your home. (There's still the backup
   from step 1, but don't test it.)
5. User: **`ritvik`**, tick "administrator". Same password as now is fine. It gets
   UID 1000, the same as on Arch, so your files stay yours.
6. Install, reboot, pull the stick out.

## 4. First boot

1. Log in to GNOME. **If the login keeps coming back to the login screen**, that's
   SELinux and your old home files. Reboot; at the boot menu press `e`; add
   ` enforcing=0` at the end of the line starting `linux`; then Ctrl+X. setup.sh
   fixes this for good.
2. Connect Wi-Fi (top right).
3. Open a terminal and run:

   ```sh
   ~/github/config/dotnix/fedora/setup.sh
   ```

   It takes 30-60 minutes, mostly downloads and Rust builds. It asks for your
   password once. If a step fails, it says why; fix that and run it again, and
   it picks up at the failed step. `setup.sh --list` shows progress.
   Warnings it collected go to `~/.local/state/dotnix-fedora/warnings`.

   Near the end the network switches from NetworkManager to iwd (the island's
   Wi-Fi page needs it). If none of your saved networks connects, it stays on
   NetworkManager and tells you.

## 5. Reboot into your setup

SDDM logs you straight into lumen-session (niri + the island), with hyprlock
on top, as on Arch. Check:

- [ ] both monitors (island, glass, borders) — `verify-look` skill
- [ ] Wi-Fi page on the island, Bluetooth, sound
- [ ] mic: `system/mic-check.sh -v`
- [ ] face unlock: `fedora/howdy.sh status` and `system/lock-setup.sh --check` (not installed? `fedora/howdy.sh`)
- [ ] USB stick: plug one in; it mounts, the pill widens (`systemctl --user status udiskie`)
- [ ] wallpaper (Mod+P) re-themes everything
- [ ] Zen opens your profile (same `/opt/zen-browser-bin` path, so same profile)
- [ ] `fedora/eac.sh status`: kernel and NVIDIA lines ✓; Secure Boot ones ✗ for now

The boot menu now always shows for 3 s: Fedora (signed kernel), Fedora (stock
kernel, the fallback), Windows, and Arch. **Arch only boots with Secure Boot
off**, because its bootloader isn't signed.

## 6. Fortnite

1. `fedora/eac.sh key`: choose a short one-time password.
2. Reboot. A blue **"Perform MOK management"** screen appears; it waits about
   10 s. Pick **Enroll MOK → Continue → Yes**, type the password, then **Reboot**.
   If you miss it, run `eac.sh key` again.
3. BIOS (F2 or Del at the Razer logo): **Secure Boot → Enabled**. Keep the
   factory keys: don't "clear" keys or switch to custom/setup mode. Save and exit.
4. `fedora/eac.sh arm`, then reboot.
5. `fedora/eac.sh status`: everything should be ✓.
6. Install Epic's Games Launcher for Linux (from Epic's site; Fortnite is a
   beta there), sign in, and install Fortnite. If you downloaded it on Arch
   into your home, point the launcher at that folder.

The game renders on the RTX 3070 Ti either way. On the TV it's NVIDIA end to
end. If it ever picks Intel, start the launcher with `prime-run`.

## Living with it

- `sudo dnf upgrade` as usual. The kernel and NVIDIA driver are locked so it
  can't break them. A daily timer installs each new signed kernel + NVIDIA set
  from Universal Blue and sends you a notification; reboot when convenient.
  The previous set stays in the boot menu.
- Something wrong after an update? `fedora/eac.sh rollback`, or pick the older
  entry in the boot menu.
- Patched niri: same as Arch. A dnf hook rebuilds and re-applies the patches
  when Fedora ships a new niri.
- Not updated by anything: the AUR apps carried as files (Brave Origin, Claude
  desktop, the fonts and icons). Zen updates itself. Replace the others with
  upstream packages whenever you like (`/var/lib/dotnix-carry/` lists their
  files).

## Undo / clean up

- **Back to Arch for a moment:** Secure Boot off, pick Arch in the boot menu.
- **Arch is broken too:** the read-only snapshot `@arch-pre-fedora` is Arch as of
  step 1. Mount the btrfs top level (`subvolid=5`), then
  `btrfs subvolume snapshot @arch-pre-fedora @`, after moving the broken `@` aside.
- **Settled on Fedora (after a few weeks):** delete `@arch-pre-fedora`,
  `@home-pre-fedora`, `@`, `@log`, `@pkg`, and `~/arch-migration`
  (`sudo rm -rf`; it holds Wi-Fi passwords).
