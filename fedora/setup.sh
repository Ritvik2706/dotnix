#!/usr/bin/env bash
# setup.sh — turn a fresh Fedora 45 Workstation into this setup. Run it as
# yourself in a terminal (it asks for sudo once), from the dotnix checkout in
# your carried-over home. Every step is idempotent and remembered: if one
# fails, fix the cause and run setup.sh again — it picks up where it stopped.
#
#   fedora/setup.sh               run every step not done yet
#   fedora/setup.sh --list        the steps, and which are done
#   fedora/setup.sh --redo STEP   run one step again (e.g. --redo build)
#   fedora/setup.sh --only STEP   run just that step
#
# Steps, in order:
#   preflight   Fedora 45? sudo, network, ~/arch-migration from prep-arch.sh
#   selinux     permissive (Arch had none; your services run from ~/github)
#   dnf         parallel downloads, yes-by-default
#   repos       RPM Fusion (NVIDIA excluded), COPRs, Cloudflare, Flathub
#   upgrade     dnf upgrade --refresh
#   packages    fedora/packages.txt
#   media       full ffmpeg + Intel VA-API driver from RPM Fusion
#   power       power-profiles-daemon instead of tuned-ppd (razer-fan.py uses it)
#   carry       the AUR fonts/icons/cursor/apps packed by prep-arch.sh
#   tools       claude, opencode, codex, sesh, ollama, IR emitter, prime-run
#   flatpaks    fedora/flatpaks.txt
#   restore     Wi-Fi, Bluetooth, face models, keyd, networkd, hostname, …
#   dotfiles    install.sh --symlinks-only, zsh as your shell
#   build       lumen, patched niri, the island's Go helpers; stale binaries
#   system      dotnix's system/*.sh, SDDM + autologin, services, snapper,
#               boot menu (Windows + Arch entries), firewall
#   nvidia      fedora/eac.sh install: Universal Blue's signed kernel + NVIDIA
#   network     iwd + systemd-networkd like Arch (the island's Wi-Fi uses iwd);
#               falls back to NetworkManager if no saved network connects
set -uo pipefail

DOTNIX=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)
. "$DOTNIX/system/distro.sh"
MIG=$HOME/arch-migration
M=$MIG/root            # root-only copy of Arch's /etc and /var/lib bits
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/dotnix-fedora
LOG=$STATE_DIR/setup.log
FEDORA=$(rpm -E %fedora 2>/dev/null || echo 0)

STEPS=(preflight selinux dnf repos upgrade packages media power carry tools
       flatpaks restore dotfiles build system nvidia network)

B=$'\033[1m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' D=$'\033[2m' N=$'\033[0m'
say()  { printf '\n%s▶ %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; echo "$CUR: $*" >>"$STATE_DIR/warnings"; }
fail() { printf '  %s✗ %s%s\n' "$R" "$*" "$N"; return 1; }
info() { printf '  %s%s%s\n' "$D" "$*" "$N"; }
CUR=setup

have()  { command -v "$1" >/dev/null 2>&1; }
inst()  { rpm -q "$1" >/dev/null 2>&1; }
dnfi()  { sudo dnf install -y "$@"; }
mtest() { sudo test -e "$M$1"; }       # is $1 in Arch's saved files?

# ── preflight ───────────────────────────────────────────────────────────────
step_preflight() {
	[[ $DISTRO == fedora ]] || fail "this is for Fedora (found: $DISTRO)" || return 1
	[[ $FEDORA == 45 ]] && ok "Fedora $FEDORA" || warn "Fedora $FEDORA — written for 45; package names may differ"
	[[ $DOTNIX == "$HOME/github/config/dotnix" ]] \
		|| warn "dotnix is at $DOTNIX; scripts expect ~/github/config/dotnix"
	curl -fsI --max-time 10 https://fedoraproject.org >/dev/null \
		&& ok "online" || fail "no internet — connect (top-right menu in GNOME) and run again" || return 1
	if [[ -d $MIG ]]; then ok "found $MIG ($(sed -n 1p "$MIG/README.txt" 2>/dev/null))"
	else warn "no $MIG — Wi-Fi, face models, AUR fonts etc. won't be restored (run prep-arch.sh on Arch first if you still can)"; fi
	[[ $(id -u) == 1000 ]] && ok "UID 1000" || warn "UID $(id -u), not 1000 — your old files may belong to someone else: sudo chown -R $USER: ~"
	local bad; bad=$(find "$HOME" -maxdepth 2 -not -user "$USER" 2>/dev/null | grep -v arch-migration | head -3)
	[[ -z $bad ]] || warn "files in ~ not owned by you (e.g. $bad) — sudo chown -R $USER: ~ if that's wrong"
}

# ── selinux ─────────────────────────────────────────────────────────────────
step_selinux() {
	# Arch runs without SELinux. Here, enforcing would block what this setup
	# does by design: SDDM starting lumen-session from ~/github, system
	# services running dotnix scripts, binaries in ~/.local/bin. Permissive
	# keeps it logging (so it can be tightened later) without blocking.
	if [[ $(getenforce 2>/dev/null) == Enforcing ]]; then sudo setenforce 0; fi
	sudo sed -i -E 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
	ok "SELinux permissive (now and after reboots) — same protection level as Arch had"
}

# ── dnf ─────────────────────────────────────────────────────────────────────
step_dnf() {
	local f=/etc/dnf/dnf.conf
	grep -q '^max_parallel_downloads' "$f" || echo 'max_parallel_downloads=10' | sudo tee -a "$f" >/dev/null
	grep -q '^defaultyes' "$f" || echo 'defaultyes=True' | sudo tee -a "$f" >/dev/null
	inst dnf5-plugins || dnfi dnf5-plugins
	ok "dnf: 10 parallel downloads, Enter means yes"
}

# ── repos ───────────────────────────────────────────────────────────────────
step_repos() {
	if ! inst rpmfusion-free-release || ! inst rpmfusion-nonfree-release; then
		dnfi "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$FEDORA.noarch.rpm" \
		     "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-$FEDORA.noarch.rpm" || return 1
	fi
	# RPM Fusion's NVIDIA driver is signed with a key made on this machine,
	# which Fortnite's anti-cheat refuses. The driver comes from fedora/eac.sh;
	# make sure dnf can never pull RPM Fusion's in.
	local r
	for r in rpmfusion-nonfree rpmfusion-nonfree-updates rpmfusion-nonfree-updates-testing; do
		sudo dnf config-manager setopt "$r.excludepkgs=akmod-nvidia*,kmod-nvidia*,xorg-x11-drv-nvidia*,nvidia-*" >/dev/null 2>&1
	done
	ok "RPM Fusion free + nonfree (its NVIDIA packages excluded)"
	local c
	for c in lionheartp/Hyprland scottames/ghostty alternateved/keyd lihaohong/yazi starfish/howdy-beta; do
		sudo dnf copr enable -y "$c" >/dev/null 2>&1 && ok "COPR $c" || warn "COPR $c failed to enable"
	done
	[[ -f /etc/yum.repos.d/cloudflared.repo ]] \
		|| sudo dnf config-manager addrepo --from-repofile=https://pkg.cloudflare.com/cloudflared.repo >/dev/null 2>&1 \
		|| warn "Cloudflare repo failed (cloudflared will be skipped)"
	sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
	sudo flatpak remote-modify --enable flathub 2>/dev/null
	ok "Flathub"
}

step_upgrade() { sudo dnf upgrade -y --refresh; }

# ── packages ────────────────────────────────────────────────────────────────
step_packages() {
	local pkgs=() missing=() p
	mapfile -t pkgs < <(sed 's/#.*//' "$DOTNIX/fedora/packages.txt" | tr -s ' \t' '\n' | sed '/^$/d')
	say "installing ${#pkgs[@]} packages (a few minutes)"
	sudo dnf install -y --skip-unavailable "${pkgs[@]}" || return 1
	for p in "${pkgs[@]}"; do rpm -q --whatprovides "$p" >/dev/null 2>&1 || missing+=("$p"); done
	((${#missing[@]})) && warn "not available, skipped: ${missing[*]}" || ok "all ${#pkgs[@]} installed"
	# howdy (COPR starfish/howdy-beta, howdy + its Python deps incl. dlib) on its
	# own: if the COPR ever lags Fedora's Python, the rest still installs.
	inst howdy || sudo dnf install -y howdy >/dev/null 2>&1 && ok "howdy (face unlock)" \
		|| warn "howdy won't install from COPR starfish/howdy-beta on Fedora $FEDORA — face unlock off; see fedora/howdy.sh status"
	return 0
}

step_media() {
	inst ffmpeg || sudo dnf swap -y ffmpeg-free ffmpeg --allowerasing || warn "ffmpeg swap failed (Fedora's ffmpeg-free stays)"
	inst intel-media-driver || sudo dnf swap -y libva-intel-media-driver intel-media-driver --allowerasing \
		|| warn "intel-media-driver swap failed"
	ok "full ffmpeg + Intel VA-API (hardware video for wf-recorder/mpv)"
}

step_power() {
	if inst tuned-ppd; then sudo dnf swap -y tuned-ppd power-profiles-daemon --allowerasing || return 1; fi
	inst power-profiles-daemon || dnfi power-profiles-daemon || return 1
	sudo systemctl disable --now tuned.service >/dev/null 2>&1
	sudo systemctl enable --now power-profiles-daemon.service
	ok "power-profiles-daemon (what razer-fan.py and the island talk to, as on Arch)"
}

# ── carry ───────────────────────────────────────────────────────────────────
step_carry() {
	local t pkg n=0
	[[ -d $MIG/carry ]] || { warn "no $MIG/carry — AUR fonts/icons/apps not restored"; return 0; }
	sudo mkdir -p /var/lib/dotnix-carry
	for t in "$MIG"/carry/*.tar.zst; do
		[[ -e $t ]] || continue
		pkg=$(basename "$t" .tar.zst)
		# --skip-old-files: never overwrite something a Fedora package put there.
		sudo tar --zstd -xpf "$t" -C / --skip-old-files && n=$((n + 1)) || warn "$pkg: unpack failed"
		sudo cp -f "$MIG/carry/$pkg.files" "/var/lib/dotnix-carry/$pkg.files" 2>/dev/null
	done
	ok "$n AUR packages' files restored (list per package: /var/lib/dotnix-carry/)"
	# Zen: Arch's links point at Arch paths; Fedora keeps 64-bit libs in lib64.
	local z=/opt/zen-browser-bin
	if [[ -d $z ]]; then
		[[ -e /usr/lib64/libnssckbi.so ]] && sudo ln -sfn /usr/lib64/libnssckbi.so "$z/libnssckbi.so"
		# The AUR package turned Zen's updater off (pacman updated it). Nothing
		# does now, so let Zen update itself: updater on, folder yours.
		if [[ -f $z/distribution/policies.json ]]; then
			sudo python3 - "$z/distribution/policies.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d.get("policies", {}).pop("DisableAppUpdate", None)
json.dump(d, open(p, "w"), indent=2)
PY
		fi
		sudo chown -R "$USER:" "$z"
		ok "Zen at $z (same path, so same profile), self-updating"
	fi
	fc-cache -f >/dev/null 2>&1
	local d; for d in /usr/share/icons/*/; do [[ -f $d/index.theme ]] && sudo gtk-update-icon-cache -qf "$d" 2>/dev/null; done
	ok "font and icon caches refreshed"
}

# ── tools ───────────────────────────────────────────────────────────────────
step_tools() {
	export PATH=$HOME/.local/bin:$PATH
	if ! have claude; then
		curl -fsSL https://claude.ai/install.sh | bash && ok "Claude Code" || warn "Claude Code installer failed"
	else ok "Claude Code already there"; fi
	# opencode + codex: Arch had them as packages; npm puts them in ~/.local/bin.
	info "npm: opencode, codex (quiet for a minute or two)…"
	npm install -g --prefix "$HOME/.local" opencode-ai @openai/codex >/dev/null 2>&1 \
		&& ok "opencode, codex (~/.local/bin)" || warn "npm install of opencode/codex failed"
	info "go: sesh (quiet while it builds)…"
	GOBIN=$HOME/.local/bin go install github.com/joshmedeski/sesh/v2@latest 2>/dev/null \
		&& ok "sesh (~/.local/bin)" || warn "sesh install failed"
	if ! have ollama; then
		# ollama.com's build has CUDA (Fedora's package doesn't). Its system
		# service is turned off: dotnix runs ollama as a user service with the
		# models in ~/.ollama (system/systemd/ollama.service).
		curl -fsSL https://ollama.com/install.sh | sh || true   # exits non-zero over small things
		have ollama && ok "ollama (models stay in ~/.ollama)" || warn "ollama install failed"
	else ok "ollama already there"; fi
	# The installer's system service runs as user `ollama` with its own empty
	# model store, on the user service's port: always off, even after a failed run.
	if systemctl is-enabled --quiet ollama.service 2>/dev/null || systemctl is-active --quiet ollama.service; then
		sudo systemctl disable --now ollama.service && ok "ollama's system service off (the user service has your models)"
	fi
	if ! have linux-enable-ir-emitter; then
		local v=6.1.2 t
		t=$(mktemp -d)
		# 6.1.2 = what Arch had, so its saved config still applies (7.x changed the format).
		if curl -fsSL "https://github.com/EmixamPP/linux-enable-ir-emitter/releases/download/$v/linux-enable-ir-emitter-$v-release.systemd.x86-64.tar.gz" -o "$t/ir.tgz"; then
			tar -tzf "$t/ir.tgz" | grep -vE '^(\./)?((usr|etc|lib|lib64|var)/|$)' >/dev/null \
				&& warn "IR emitter tarball has unexpected paths — not installed (see $t/ir.tgz)" \
				|| { sudo tar -C / --no-same-owner -xzf "$t/ir.tgz" && ok "linux-enable-ir-emitter $v"; }
		else warn "IR emitter download failed (face unlock may need it: the IR LEDs stay off)"; fi
	fi
	# DRI_PRIME=1: Mesa's device-select layer otherwise lists the Intel GPU first
	# in Vulkan, and native Vulkan games take the first one. Rewritten when it
	# differs, so a fix here reaches machines set up before it.
	local pr
	pr=$(cat <<'EOF'
#!/bin/sh
# Run a program on the NVIDIA GPU (Arch's nvidia-prime had this; DRI_PRIME=1
# puts NVIDIA first in Vulkan too, as Fedora's "Launch using Discrete GPU" does).
export __NV_PRIME_RENDER_OFFLOAD=1 __VK_LAYER_NV_optimus=NVIDIA_only __GLX_VENDOR_LIBRARY_NAME=nvidia DRI_PRIME=1
exec "$@"
EOF
)
	if [[ $(cat /usr/local/bin/prime-run 2>/dev/null) != "$pr" ]]; then
		printf '%s\n' "$pr" | sudo tee /usr/local/bin/prime-run >/dev/null
		sudo chmod 755 /usr/local/bin/prime-run && ok "prime-run"
	fi
}

# ── flatpaks ────────────────────────────────────────────────────────────────
step_flatpaks() {
	local id cfg
	while read -r id cfg _; do
		[[ -z $id || $id == \#* ]] && continue
		sudo flatpak install -y --noninteractive flathub "$id" >/dev/null 2>&1 \
			&& ok "$id" || { warn "$id failed"; continue; }
		# Keep using the Arch-era settings: the flatpak's config dir → ~/.config/NAME
		if [[ -n $cfg && -e $HOME/.config/$cfg ]]; then
			local dst=$HOME/.var/app/$id/config/$cfg
			mkdir -p "${dst%/*}"
			if [[ ! -e $dst ]]; then ln -s "$HOME/.config/$cfg" "$dst" && info "$dst → ~/.config/$cfg"
			elif [[ ! -L $dst ]]; then warn "$dst already exists; your ~/.config/$cfg isn't linked into it"; fi
		fi
	done <"$DOTNIX/fedora/flatpaks.txt"
}

# ── restore ─────────────────────────────────────────────────────────────────
step_restore() {
	local S=$MIG/state
	if [[ -d $MIG ]] && sudo test -d "$M"; then
		# Wi-Fi passwords and Bluetooth pairings (same hardware, so they still match)
		mtest /var/lib/iwd && sudo mkdir -p /var/lib/iwd && sudo cp -a "$M/var/lib/iwd/." /var/lib/iwd/ \
			&& ok "Wi-Fi networks: $(sudo find /var/lib/iwd -maxdepth 1 -name '*.psk' | wc -l)"
		if mtest /var/lib/bluetooth; then
			sudo cp -a "$M/var/lib/bluetooth/." /var/lib/bluetooth/ && ok "Bluetooth pairings"
		fi
		# networkd: Arch's three .network files (DHCP + route metrics)
		mtest /etc/systemd/network && sudo cp -a "$M/etc/systemd/network/." /etc/systemd/network/ && ok "systemd-networkd config"
		# howdy: the face models and the camera; lock-setup.sh tunes the rest
		howdy_paths
		if [[ -n $HOWDY_COMPARE ]] && sudo test -d "$M/etc/howdy/models"; then
			sudo mkdir -p "$HOWDY_MODELS" && sudo cp -a "$M/etc/howdy/models/." "$HOWDY_MODELS/" \
				&& ok "face models → $HOWDY_MODELS"
			local dev
			dev=$(sudo sed -nE 's/^[[:space:]]*device_path[[:space:]]*=[[:space:]]*(.*)/\1/p' "$M/etc/howdy/config.ini" | head -1)
			[[ -n $dev && -f $HOWDY_CONF ]] && sudo sed -i -E "s|^[[:space:]]*#?[[:space:]]*device_path[[:space:]]*=.*|device_path = $dev|" "$HOWDY_CONF" \
				&& ok "howdy camera: $dev"
		elif [[ -z $HOWDY_COMPARE ]]; then warn "howdy isn't installed — face unlock off (password still works)"; fi
		# the IR emitter's per-camera config (what makes the IR LEDs light up)
		if mtest /etc/linux-enable-ir-emitter; then
			sudo cp -a "$M/etc/linux-enable-ir-emitter" /etc/ && ok "IR emitter config"
		fi
		mtest /etc/udev/rules.d/99-usb-lan-nopower.rules && sudo cp -a "$M/etc/udev/rules.d/99-usb-lan-nopower.rules" /etc/udev/rules.d/
		mtest /etc/sysctl.d/99-rp-filter-loose.conf && sudo cp -a "$M/etc/sysctl.d/99-rp-filter-loose.conf" /etc/sysctl.d/
		ok "USB LAN power rule, loose rp_filter (tethering)"
		[[ -s $S/hostname ]] && sudo hostnamectl set-hostname "$(<"$S/hostname")" && ok "hostname $(<"$S/hostname")"
		[[ -s $S/timezone ]] && sudo timedatectl set-timezone "$(<"$S/timezone")" && ok "timezone $(<"$S/timezone")"
		local g
		for g in $(<"$S/groups"); do
			[[ $g == "$USER" ]] && continue
			getent group "$g" >/dev/null && ! id -nG | grep -w "$g" >/dev/null && sudo usermod -aG "$g" "$USER" && info "added to group $g"
		done
	else
		warn "no saved Arch files — skipping Wi-Fi, Bluetooth, face models, IR emitter, hostname"
	fi
	# From dotnix itself (no Arch copy needed)
	sudo mkdir -p /etc/keyd && sudo ln -sfn "$DOTNIX/keyd/default.conf" /etc/keyd/default.conf && ok "keyd → dotnix/keyd/default.conf"
	sudo install -Dm644 "$DOTNIX/system/nvidia/50-niri-vram.json" /etc/nvidia/nvidia-application-profiles-rc.d/50-niri-vram.json
	sudo install -Dm644 "$DOTNIX/system/udev/70-razer-fan.rules" /etc/udev/rules.d/70-razer-fan.rules
	sudo install -Dm644 "$DOTNIX/system/systemd/tether-dedupe.service" /etc/systemd/system/tether-dedupe.service
	ok "niri VRAM profile, razer-fan udev rule, tether-dedupe.service"
	sudo udevadm control --reload
	# btrfs mounts: Arch's options (noatime, zstd) on the carried @home too.
	if ! grep -E '\sbtrfs\s' /etc/fstab | grep -qv compress=; then :; else
		sudo cp -n /etc/fstab /etc/fstab.dotnix-bak
		sudo sed -i -E '/\sbtrfs\s/{/compress=/!s/(subvol=[^[:space:],]+)/\1,noatime,compress=zstd:1/}' /etc/fstab
		sudo findmnt --verify --tab-file /etc/fstab >/dev/null 2>&1 \
			&& ok "fstab: btrfs mounts get noatime,compress=zstd:1 (backup /etc/fstab.dotnix-bak)" \
			|| { sudo cp /etc/fstab.dotnix-bak /etc/fstab; warn "fstab edit didn't verify — restored"; }
	fi
	local rest; rest=$(wc -l <"$MIG/state/etc-unowned.txt" 2>/dev/null || echo 0)
	info "Arch's other hand-made /etc files are listed in $MIG/state/etc-unowned.txt ($rest) — copies in $M (sudo)"
}

# ── dotfiles ────────────────────────────────────────────────────────────────
step_dotfiles() {
	"$DOTNIX/install.sh" --symlinks-only || return 1
	local zsh; zsh=$(command -v zsh)
	[[ $(getent passwd "$USER" | cut -d: -f7) == "$zsh" ]] || sudo usermod -s "$zsh" "$USER"
	ok "login shell: $zsh"
}

# ── build ───────────────────────────────────────────────────────────────────
step_build() {
	export PATH=$HOME/.local/bin:$PATH
	local lumen=$HOME/github/projects/lumen
	if [[ -d $lumen ]]; then
		say "building lumen (release; a few minutes)"
		(cd "$lumen" && nice cargo build --release) >"$STATE_DIR/lumen-build.log" 2>&1 \
			&& ln -sfn "$lumen/target/release/lumen" "$HOME/.local/bin/lumen" && ok "lumen" \
			|| fail "lumen build failed — $STATE_DIR/lumen-build.log" || return 1
	else warn "no $lumen — clone it and run: setup.sh --redo build"; fi
	if [[ -d $HOME/github/projects/niri ]]; then
		say "building the patched niri"
		"$DOTNIX/niri/scripts/niri-patched.sh" build && ok "patched niri (~/.local/bin/niri; stock niri is the fallback)" \
			|| warn "patched niri build failed — niri-launch.sh falls back to Fedora's niri; see ~/.local/state/niri-patched/build.log"
	else warn "no ~/github/projects/niri — stock niri only"; fi
	local h
	for h in whatsapp:lumen-wa instagram:lumen-ig; do
		local src=$DOTNIX/lumen/shells/island/scripts/${h%%:*} out=$HOME/.local/share/lumen/${h%%:*}/${h#*:}
		[[ -d $src ]] || continue
		mkdir -p "${out%/*}"
		(cd "$src" && go build -o "$out" .) >>"$STATE_DIR/go-build.log" 2>&1 && ok "island helper ${h#*:}" \
			|| warn "island helper ${h#*:} failed — $STATE_DIR/go-build.log"
	done
	# Anything else compiled on Arch that no longer loads here.
	local f stale=()
	for f in "$HOME"/.local/bin/* "$HOME"/.cargo/bin/*; do
		[[ -f $f && ! -L $f ]] || continue
		file -b "$f" 2>/dev/null | grep '^ELF' >/dev/null || continue
		ldd "$f" 2>&1 | grep -E 'not found|version .GLIBC' >/dev/null && stale+=("${f/#$HOME/\~}")
	done
	((${#stale[@]})) && warn "built on Arch, won't run here (rebuild or reinstall): ${stale[*]}" || ok "no stale binaries in ~/.local/bin, ~/.cargo/bin"
}

# ── system ──────────────────────────────────────────────────────────────────
step_system() {
	cd "$DOTNIX/system" || return 1
	./mic-setup.sh || warn "mic-setup.sh failed"
	./power-setup.sh || warn "power-setup.sh failed"
	sudo ./gaming-setup.sh || warn "gaming-setup.sh failed"
	./niri-patched-setup.sh || warn "niri-patched-setup.sh failed"
	./usb-setup.sh || warn "usb-setup.sh failed"
	"$DOTNIX/sddm/apply.sh" || warn "sddm/apply.sh failed"
	./lock-setup.sh || warn "lock-setup.sh failed — re-run it: system/lock-setup.sh"
	cd - >/dev/null || true

	# The login: SDDM autologin into lumen-session, as on Arch (GDM stays
	# installed with GNOME, as a fallback session).
	sudo systemctl disable gdm.service >/dev/null 2>&1
	sudo systemctl enable --force sddm.service >/dev/null 2>&1 && ok "SDDM is the login manager (autologin → lumen-session)"

	local s
	for s in keyd bluetooth cups linux-enable-ir-emitter tether-dedupe; do
		systemctl cat "$s.service" >/dev/null 2>&1 || continue
		sudo systemctl enable "$s.service" >/dev/null 2>&1 && info "enabled $s"
	done
	sudo systemctl enable --now keyd.service >/dev/null 2>&1
	ok "keyd, bluetooth, cups, IR emitter, tether-dedupe"

	# Snapshots of / like Arch had (snapper's timeline, with Arch's limits).
	if ! sudo test -f /etc/snapper/configs/root; then
		sudo snapper -c root create-config / && ok "snapper config for /"
		if mtest /etc/snapper/configs/root; then
			local k v
			while IFS='=' read -r k v; do
				[[ $k =~ ^(NUMBER_LIMIT|NUMBER_LIMIT_IMPORTANT|TIMELINE_CREATE|TIMELINE_CLEANUP|TIMELINE_LIMIT_[A-Z]+)$ ]] || continue
				sudo snapper -c root set-config "$k=${v//\"/}" 2>/dev/null
			done < <(sudo cat "$M/etc/snapper/configs/root")
		fi
	fi
	sudo systemctl enable --now snapper-timeline.timer snapper-cleanup.timer >/dev/null 2>&1

	# /boot is small (the free space at the end of the disk): no rescue kernel.
	if inst dracut-config-rescue; then
		sudo dnf remove -y dracut-config-rescue >/dev/null 2>&1
		sudo rm -f /boot/loader/entries/*rescue*.conf /boot/vmlinuz-0-rescue-* /boot/initramfs-0-rescue-*
		ok "no rescue kernel (saves ~150 MB of /boot)"
	fi

	# Boot menu: always shown (3 s), with Windows and Arch entries.
	sudo grub2-editenv - unset menu_auto_hide 2>/dev/null
	sudo sed -i -E 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=3/' /etc/default/grub
	grub_entries && sudo grub2-mkconfig -o /boot/grub2/grub.cfg >/dev/null 2>&1 \
		&& ok "boot menu: Fedora, Windows, Arch (Arch only with Secure Boot off)" || warn "grub2-mkconfig failed"

	# LocalSend (Fedora Workstation's firewall already allows high ports + ssh)
	sudo firewall-cmd --permanent --add-port=53317/tcp --add-port=53317/udp >/dev/null 2>&1 && sudo firewall-cmd --reload >/dev/null 2>&1
	systemctl --user daemon-reload
}

# Windows and Arch, chainloaded from the EFI partition (found by looking, not assumed).
grub_entries() {
	local uuid arch_efi f=/etc/grub.d/41_dotnix
	uuid=$(findmnt -no UUID /boot/efi)
	[[ -n $uuid ]] || return 1
	arch_efi=$(sudo find /boot/efi/EFI -maxdepth 2 -iname grubx64.efi 2>/dev/null \
		| grep -viE '/EFI/(fedora|BOOT|Microsoft)/' | head -1 | sed 's|^/boot/efi||')
	{
		echo '#!/bin/sh'
		echo '# Written by dotnix/fedora/setup.sh: Windows and the old Arch install.'
		echo 'exec tail -n +4 "$0"'
		if sudo test -f /boot/efi/EFI/Microsoft/Boot/bootmgfw.efi; then cat <<EOF
menuentry "Windows" --class windows {
	insmod part_gpt
	insmod fat
	search --no-floppy --fs-uuid --set=root $uuid
	chainloader /EFI/Microsoft/Boot/bootmgfw.efi
}
EOF
		fi
		if [[ -n $arch_efi ]]; then cat <<EOF
menuentry "Arch Linux (only with Secure Boot off)" --class arch {
	insmod part_gpt
	insmod fat
	search --no-floppy --fs-uuid --set=root $uuid
	chainloader $arch_efi
}
EOF
		fi
	} | sudo tee "$f" >/dev/null
	sudo chmod 755 "$f"
	# Our own Windows entry instead of os-prober's guesses.
	grep -q '^GRUB_DISABLE_OS_PROBER' /etc/default/grub \
		&& sudo sed -i -E 's/^GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=true/' /etc/default/grub \
		|| echo 'GRUB_DISABLE_OS_PROBER=true' | sudo tee -a /etc/default/grub >/dev/null
}

# ── nvidia ──────────────────────────────────────────────────────────────────
step_nvidia() {
	"$DOTNIX/fedora/eac.sh" install || return 1
	"$DOTNIX/fedora/eac.sh" timer on
	# nvidia-settings' autostart loads X11 settings: under niri it only fails.
	mkdir -p "$HOME/.config/autostart"
	printf '%s\n' '[Desktop Entry]' 'Type=Application' 'Name=NVIDIA X Server Settings' 'Hidden=true' \
		>"$HOME/.config/autostart/nvidia-settings-load.desktop"
}

# ── network ─────────────────────────────────────────────────────────────────
step_network() {
	# The island's Wi-Fi page talks to iwd directly, as on Arch. iwd and
	# NetworkManager can't both drive the card, so NM is switched off — after
	# checking a saved network actually connects; if none does, NM comes back.
	sudo tee /etc/dbus-1/system.d/dotnix-iwd.conf >/dev/null <<'EOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<!-- dotnix/fedora/setup.sh: let wheel (you) drive iwd, as Arch's iwd allows -->
<busconfig>
  <policy group="wheel">
    <allow send_destination="net.connman.iwd"/>
  </policy>
</busconfig>
EOF
	sudo systemctl reload dbus.service 2>/dev/null
	# Online = any one link (Wi-Fi or the iPhone tether). By default it waits for
	# every link, and tether-dedupe.sh blocks Wi-Fi while tethered: a failed unit
	# and a 2-minute stall at every boot.
	sudo mkdir -p /etc/systemd/system/systemd-networkd-wait-online.service.d
	printf '%s\n' '[Service]' 'ExecStart=' 'ExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=30' \
		| sudo tee /etc/systemd/system/systemd-networkd-wait-online.service.d/any.conf >/dev/null
	sudo systemctl daemon-reload
	if systemctl is-active --quiet iwd && ! systemctl is-active --quiet NetworkManager; then
		ok "already on iwd + systemd-networkd"; return 0
	fi
	sudo find /var/lib/iwd -maxdepth 1 -name '*.psk' 2>/dev/null | grep . >/dev/null \
		|| { warn "no saved Wi-Fi networks for iwd — staying on NetworkManager (setup.sh --redo network after copying /var/lib/iwd)"; return 0; }
	say "switching to iwd + systemd-networkd (network drops for a few seconds)"
	sudo systemctl stop NetworkManager.service wpa_supplicant.service 2>/dev/null
	sudo systemctl enable --now iwd.service systemd-networkd.service systemd-resolved.service >/dev/null 2>&1
	local i
	for i in $(seq 1 30); do
		curl -fsI --max-time 3 https://fedoraproject.org >/dev/null 2>&1 && break
		sleep 1
	done
	if curl -fsI --max-time 5 https://fedoraproject.org >/dev/null 2>&1; then
		sudo systemctl disable NetworkManager.service NetworkManager-wait-online.service >/dev/null 2>&1
		sudo systemctl mask wpa_supplicant.service >/dev/null 2>&1
		ok "online through iwd ($(iwctl station list 2>/dev/null | awk '/connected/{print $1; exit}'))"
	else
		sudo systemctl disable --now iwd.service systemd-networkd.service >/dev/null 2>&1
		sudo systemctl start NetworkManager.service
		warn "no saved network connected through iwd — back on NetworkManager. Later: iwctl station wlan0 connect NAME, then setup.sh --redo network"
	fi
}

# ── runner ──────────────────────────────────────────────────────────────────
done_f() { echo "$STATE_DIR/$1.done"; }

finish() {
	say "where things stand"
	local s n=0
	for s in "${STEPS[@]}"; do [[ -e $(done_f "$s") ]] && n=$((n + 1)); done
	printf '  %d/%d steps done\n' "$n" "${#STEPS[@]}"
	[[ -s $STATE_DIR/warnings ]] && { echo "  warnings so far (all in $STATE_DIR/warnings):"; sed 's/^/    /' "$STATE_DIR/warnings" | tail -15; }
	if ((n == ${#STEPS[@]})); then cat <<EOF

  ${B}Next${N} (fedora/README.md, step 6):
    1. reboot — SDDM logs you straight into niri + the island
    2. check both screens, Wi-Fi, sound, mic (system/mic-check.sh -v), face unlock
    3. Fortnite: fedora/eac.sh key → reboot (blue screen: Enroll MOK) →
       BIOS: Secure Boot on → fedora/eac.sh arm → reboot → fedora/eac.sh status
EOF
	fi
}

main() {
	mkdir -p "$STATE_DIR"
	local only='' redo=''
	case ${1:-} in
		--list) for s in "${STEPS[@]}"; do printf '  %-10s %s\n' "$s" "$([[ -e $(done_f "$s") ]] && echo done || echo -)"; done; return ;;
		--redo) redo=${2:?--redo STEP}; rm -f "$(done_f "$redo")"; only=$redo ;;
		--only) only=${2:?--only STEP} ;;
		-h|--help) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; return ;;
		'') ;;
		*) echo "unknown option $1 (--help)"; return 2 ;;
	esac
	[[ $EUID -ne 0 ]] || { echo "run as yourself, not root — it uses sudo"; return 1; }
	[[ -z $only ]] || printf '%s\n' "${STEPS[@]}" | grep -x "$only" >/dev/null || { echo "no step '$only' (--list)"; return 2; }
	sudo -v || return 1
	( while kill -0 $$ 2>/dev/null; do sudo -n true; sleep 50; done ) 2>/dev/null &
	echo "== $(date -Is) setup.sh ${*:-}" >>"$LOG"
	local s
	for s in "${STEPS[@]}"; do
		[[ -n $only && $s != "$only" ]] && continue
		[[ -z $only && -e $(done_f "$s") ]] && continue
		CUR=$s
		say "$s"
		if "step_$s"; then
			date -Is >"$(done_f "$s")"
		else
			printf '\n%s✗ step "%s" failed.%s Fix what it says, then run fedora/setup.sh again (it resumes here).\n' "$R" "$s" "$N"
			finish
			return 1
		fi
	done
	finish
}

main "$@" 2>&1 | tee -a "$LOG"
exit "${PIPESTATUS[0]}"
