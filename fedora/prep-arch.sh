#!/usr/bin/env bash
# prep-arch.sh — run on Arch, in a terminal, before installing Fedora.
# Safe to run again (it refreshes everything); nothing here touches Arch itself
# except one new, empty partition in the free space at the end of the disk.
#
#   fedora/prep-arch.sh            do it all (asks for sudo, and before the partition)
#   fedora/prep-arch.sh --check    only the read-only report: repos, disk, ESP
#
# What it does:
#   1. checks every git repo under ~/github for uncommitted / unpushed work
#   2. saves this system's state into ~/arch-migration/ (your home carries over
#      to Fedora, so setup.sh finds it there):
#        state/    package lists, services, boot/disk layout, groups, timezone
#        root/     the /etc and /var/lib files Fedora needs back (Wi-Fi
#                  passwords, Bluetooth pairings, howdy face models, the IR
#                  emitter config, networkd, keyd, …) — root-only, mode 700
#        carry/    the AUR fonts/icons/cursor/apps of fedora/carry.txt, as files
#   3. makes the Fedora /boot partition: ext4 "FEDORA_BOOT" in the ~780 MiB of
#      unallocated space after the btrfs partition (asks first)
#   4. on the btrfs volume: an empty @fedora subvolume for Fedora's /, and
#      read-only snapshots @arch-pre-fedora and @home-pre-fedora
set -uo pipefail

DOTNIX=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)
. "$DOTNIX/system/distro.sh"
OUT=$HOME/arch-migration
DISK=/dev/nvme0n1
BTRFS_PART=${DISK}p5
BOOT_LABEL=FEDORA_BOOT

B=$'\033[1m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' N=$'\033[0m'
say()  { printf '\n%s▶ %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; WARN=$((WARN + 1)); }
bad()  { printf '  %s✗%s %s\n' "$R" "$N" "$*"; BAD=$((BAD + 1)); }
WARN=0 BAD=0
CHECK_ONLY=0; [[ ${1:-} == --check ]] && CHECK_ONLY=1

[[ $DISTRO == arch ]] || { echo "this is for the Arch side (found: $DISTRO)"; exit 1; }
[[ $EUID -ne 0 ]] || { echo "run it as yourself, not root — it calls sudo itself"; exit 1; }

# ── 1. git repos ────────────────────────────────────────────────────────────
say "git repos under ~/github (snapshots don't protect against a wrong click in the installer)"
while IFS= read -r g; do
	r=${g%/.git}; name=${r#"$HOME"/}
	dirty=$(git -C "$r" status --porcelain 2>/dev/null | wc -l)
	branch=$(git -C "$r" branch --show-current 2>/dev/null)
	ahead=$(git -C "$r" rev-list --count '@{u}..HEAD' 2>/dev/null) || ahead=nou
	nobranch=$(git -C "$r" for-each-ref --format='%(refname:short) %(upstream)' refs/heads 2>/dev/null | awk '$2==""{print $1}' | tr '\n' ' ')
	msg=()
	((dirty)) && msg+=("$dirty uncommitted")
	[[ $ahead == nou ]] && msg+=("branch $branch has no upstream")
	[[ $ahead =~ ^[0-9]+$ ]] && ((ahead)) && msg+=("$ahead unpushed on $branch")
	[[ -n $nobranch && $ahead != nou ]] && msg+=("local-only branches: $nobranch")
	if ((${#msg[@]})); then warn "$name: ${msg[*]}"; else ok "$name"; fi
done < <(find "$HOME/github" -maxdepth 4 -type d -name .git 2>/dev/null | sort)
echo "  → commit + push what matters (dotnix, projects/niri dotnix-patches, projects/lumen),"
echo "    or copy it off this disk. Home is kept, but a backup elsewhere is the real safety net."

# ── disk layout ─────────────────────────────────────────────────────────────
say "disk"
read -r p5_start p5_size disk_size < <(echo "$(cat /sys/block/${DISK#/dev/}/${BTRFS_PART#/dev/}/start) $(cat /sys/block/${DISK#/dev/}/${BTRFS_PART#/dev/}/size) $(cat /sys/block/${DISK#/dev/}/size)")
p5_end=$((p5_start + p5_size))
free_sectors=$((disk_size - 34 - p5_end))
free_mib=$((free_sectors * 512 / 1048576))
boot_dev=$(blkid -L "$BOOT_LABEL" 2>/dev/null || true)
last_part=$(lsblk -nro NAME "$DISK" | tail -1)
if [[ -n $boot_dev ]]; then
	ok "Fedora /boot partition exists: $boot_dev ($BOOT_LABEL)"
elif [[ $last_part != "${BTRFS_PART#/dev/}" ]]; then
	bad "something already follows $BTRFS_PART ($last_part) — not touching the partition table; make /boot in the installer"
elif ((free_mib >= 600)); then
	ok "$free_mib MiB unallocated after $BTRFS_PART — enough for Fedora's /boot"
else
	bad "only $free_mib MiB free after $BTRFS_PART — Fedora's /boot needs ~600+ MiB"
fi
esp_free=$(df -m --output=avail /boot/efi 2>/dev/null | tail -1 | tr -d ' ')
if [[ -n $esp_free ]] && ((esp_free >= 40)); then ok "EFI partition: $esp_free MiB free (Fedora adds ~15 MiB)"
else bad "EFI partition: only ${esp_free:-?} MiB free — Fedora needs ~15-20 MiB"; fi
[[ $(id -u) == 1000 ]] && ok "your UID is 1000 (Fedora's first user gets 1000 too, so your files stay yours)" \
	|| warn "your UID is $(id -u): create the Fedora user with that UID"

if ((CHECK_ONLY)); then
	printf '\n%d problem(s), %d warning(s)\n' "$BAD" "$WARN"; exit $((BAD > 0))
fi

sudo -v || { echo "sudo is needed for /etc, the partition and the snapshots"; exit 1; }
# Keep sudo alive for the whole run.
( while kill -0 $$ 2>/dev/null; do sudo -n true; sleep 50; done ) 2>/dev/null &

# ── 2. state ────────────────────────────────────────────────────────────────
say "saving this system's state to $OUT"
mkdir -p "$OUT/state" "$OUT/carry"
S=$OUT/state
pacman -Qqe >"$S/packages-explicit.txt"
pacman -Qqm >"$S/packages-aur.txt"
pacman -Q >"$S/packages-all-versions.txt"
systemctl list-unit-files --state=enabled --no-legend >"$S/units-system-enabled.txt"
systemctl --user list-unit-files --state=enabled --no-legend >"$S/units-user-enabled.txt"
cat /proc/cmdline >"$S/cmdline.txt"
cp /etc/fstab "$S/fstab"
lsblk -f -o NAME,FSTYPE,LABEL,UUID,SIZE,MOUNTPOINTS >"$S/lsblk.txt"
sudo sfdisk -d "$DISK" >"$S/partition-table.sfdisk"
sudo efibootmgr -v >"$S/efibootmgr.txt" 2>&1
sudo find /boot/efi -maxdepth 3 >"$S/esp-files.txt" 2>&1
sudo btrfs subvolume list / >"$S/btrfs-subvolumes.txt" 2>&1
cat /etc/hostname >"$S/hostname" 2>/dev/null || hostnamectl hostname >"$S/hostname"
timedatectl show -p Timezone --value >"$S/timezone"
cp /etc/locale.conf "$S/locale.conf" 2>/dev/null
id -nG >"$S/groups"
getent passwd "$USER" | cut -d: -f7 >"$S/shell"
flatpak list --app --columns=application,installation >"$S/flatpaks.txt" 2>/dev/null
sudo pacman -Qii 2>/dev/null | awk '/^MODIFIED/{print $2}' >"$S/etc-modified-from-package.txt"
# Every /etc file no package owns: the hand-made system config, for review.
sudo find /etc -xdev -type f 2>/dev/null | sort | sudo xargs -d '\n' pacman -Qo 2>&1 >/dev/null \
	| sed -n 's/^error: No package owns //p' >"$S/etc-unowned.txt"
ok "$(wc -l <"$S/packages-explicit.txt") packages, $(wc -l <"$S/etc-unowned.txt") hand-made /etc files listed"

# ── root files ──────────────────────────────────────────────────────────────
say "copying the system files Fedora needs back (root-only: $OUT/root)"
ROOT_FILES=(
	/var/lib/iwd /var/lib/bluetooth                       # Wi-Fi passwords, BT pairings
	/etc/howdy /etc/linux-enable-ir-emitter                # face models, IR emitter config
	/etc/systemd/network /etc/iwd /etc/keyd /etc/sddm.conf.d
	/etc/modprobe.d /etc/modules-load.d /etc/sysctl.d /etc/udev/rules.d /etc/tmpfiles.d
	/etc/systemd/zram-generator.conf /etc/systemd/system
	/etc/nvidia/nvidia-application-profiles-rc.d
	/etc/sudoers.d /etc/snapper/configs /etc/pam.d
	/etc/default/grub /etc/mkinitcpio.conf /etc/tlp.conf /etc/ufw
	/etc/hostname /etc/locale.conf /etc/vconsole.conf /etc/localtime /etc/fstab
)
sudo rm -rf "$OUT/root.new"
sudo mkdir -p -m 700 "$OUT/root.new"
for p in "${ROOT_FILES[@]}"; do
	sudo test -e "$p" || sudo test -L "$p" || continue
	sudo cp -a --parents "$p" "$OUT/root.new/" 2>/dev/null || warn "couldn't copy $p"
done
while IFS= read -r f; do
	[[ -n $f ]] && sudo cp -a --parents "$f" "$OUT/root.new/" 2>/dev/null
done <"$S/etc-unowned.txt"
sudo rm -rf "$OUT/root" && sudo mv "$OUT/root.new" "$OUT/root"
sudo chown root:root "$OUT/root" && sudo chmod 700 "$OUT/root"
ok "Wi-Fi networks: $(sudo find "$OUT/root/var/lib/iwd" -maxdepth 1 -name '*.psk' -o -maxdepth 1 -name '*.8021x' 2>/dev/null | wc -l), face models: $(sudo find "$OUT/root/etc/howdy" -name '*.dat' 2>/dev/null | wc -l)"

# ── carry ───────────────────────────────────────────────────────────────────
say "packing the AUR files Fedora has no package for (fedora/carry.txt)"
while read -r pkg _; do
	[[ -z $pkg || $pkg == \#* ]] && continue
	if ! pacman -Q "$pkg" >/dev/null 2>&1; then warn "$pkg not installed — skipped"; continue; fi
	list=$OUT/carry/$pkg.files
	pacman -Qlq "$pkg" | grep -v '/$' | sed 's|^/||' >"$list"
	sudo tar --zstd -cpf "$OUT/carry/$pkg.tar.zst" -C / -T "$list" 2>/dev/null \
		&& sudo chown "$USER:" "$OUT/carry/$pkg.tar.zst" \
		&& ok "$pkg ($(du -h "$OUT/carry/$pkg.tar.zst" | cut -f1))" \
		|| warn "$pkg: couldn't pack"
done <"$DOTNIX/fedora/carry.txt"

# ── 3. /boot partition ──────────────────────────────────────────────────────
say "Fedora /boot partition"
boot_dev=$(blkid -L "$BOOT_LABEL" 2>/dev/null || true)
if [[ -n $boot_dev ]]; then
	ok "already there: $boot_dev"
elif [[ $last_part == "${BTRFS_PART#/dev/}" ]] && ((free_mib >= 600)); then
	echo "  Adds partition 6 in the $free_mib MiB of free space after $BTRFS_PART and formats"
	echo "  it ext4 ($BOOT_LABEL). Existing partitions are not moved or resized."
	echo "  Partition table backup: $S/partition-table.sfdisk"
	read -rp "  Create it? [y/N] " ans
	if [[ $ans == [yY]* ]]; then
		# --append only ever adds a partition in free space; --no-reread because
		# the disk is in use; partx then tells the kernel about just the new one.
		# Start right after the btrfs partition, rounded up to 1 MiB; to the end.
		start=$(( (p5_end + 2047) / 2048 * 2048 ))
		if echo "start=$start, type=L" | sudo sfdisk --append --no-reread --no-tell-kernel "$DISK" >"$S/sfdisk-append.log" 2>&1; then
			new=$(sudo sfdisk -d "$DISK" | awk -F: '/^\/dev/{p=$1} END{gsub(/ /,"",p); print p}')
			nr=${new##*p}
			sudo partx -a --nr "$nr" "$DISK" 2>/dev/null || sudo partx -u "$DISK" 2>/dev/null
			for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -b $new ]] && break; sleep 0.5; done
			if [[ -b $new ]] && sudo mkfs.ext4 -q -L "$BOOT_LABEL" "$new"; then
				ok "created $new ($BOOT_LABEL)"
			else
				bad "partition added but $new didn't appear/format — reboot and run this again (it will format it)"
			fi
		else
			bad "sfdisk refused (see $S/sfdisk-append.log) — nothing changed; make /boot in the installer"
		fi
	else
		warn "skipped — then in the installer, make a 600+ MiB ext4 /boot in that free space"
	fi
else
	warn "no room for it here — make /boot in the installer"
fi

# ── 4. btrfs: @fedora + snapshots ───────────────────────────────────────────
say "btrfs: an empty @fedora for Fedora's /, and read-only snapshots of Arch"
TOP=$(mktemp -d)
if sudo mount -o subvolid=5 "$BTRFS_PART" "$TOP"; then
	if sudo test -d "$TOP/@fedora"; then
		if [[ -z $(sudo ls -A "$TOP/@fedora") ]]; then ok "@fedora exists (empty)"
		else warn "@fedora exists and is NOT empty — left alone (an earlier Fedora install?)"; fi
	else
		sudo btrfs subvolume create "$TOP/@fedora" >/dev/null && ok "created @fedora"
	fi
	for pair in "@:@arch-pre-fedora" "@home:@home-pre-fedora"; do
		src=${pair%%:*} dst=${pair#*:}
		sudo test -d "$TOP/$dst" && sudo btrfs subvolume delete "$TOP/$dst" >/dev/null
		if sudo btrfs subvolume snapshot -r "$TOP/$src" "$TOP/$dst" >/dev/null; then
			ok "$dst (read-only snapshot of $src, $(date '+%F %H:%M'))"
		else
			bad "couldn't snapshot $src"
		fi
	done
	sudo umount "$TOP"
else
	bad "couldn't mount the btrfs top level"
fi
rmdir "$TOP" 2>/dev/null

# ── done ────────────────────────────────────────────────────────────────────
cat >"$OUT/README.txt" <<EOF
Saved by dotnix/fedora/prep-arch.sh on $(date '+%F %H:%M') from Arch.
fedora/setup.sh reads this folder; see dotnix/fedora/README.md.
  state/   what Arch had (packages, services, disk, boot)
  root/    system files to restore (root-only; has Wi-Fi passwords)
  carry/   AUR files to unpack on Fedora
Delete it once Fedora is settled: sudo rm -rf ~/arch-migration
EOF
say "summary"
printf '  %d problem(s), %d warning(s)\n' "$BAD" "$WARN"
echo "  Snapshots are as of now: run this again right before you install."
echo "  Next: fedora/README.md, step 2 (the USB stick)."
