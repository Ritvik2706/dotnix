#!/usr/bin/env bash
# eac.sh — Fortnite's anti-cheat (Easy Anti-Cheat Linux v2) on Fedora + NVIDIA.
#
# EAC v2 wants: Secure Boot on, a kernel and modules signed by a key Epic
# recognises, lockdown, kexec off, the bpf LSM, TPM 2.0 and a translated IOMMU.
# Fedora's own kernel is fine, but RPM Fusion's NVIDIA driver is signed with a
# key made on this machine, which Epic doesn't know. Universal Blue (Bazzite's
# people) publish a Fedora kernel ("OGC") + NVIDIA driver signed with THEIR key,
# which Epic does recognise. This installs that set and keeps it current.
# (Method: christitus.com/play-fortnite-on-fedora-linux-with-eac-v2, made
# laptop-safe: NVIDIA is NOT forced into the initramfs — the Intel GPU drives
# the panel; and the whole set comes from ONE image, so kernel, kmod and
# userspace driver always match.)
#
#   eac.sh status            every requirement, ✓/✗, and what fixes each ✗
#   eac.sh install           signed kernel + NVIDIA set, boot args, version locks
#   eac.sh update [--auto]   move to a newer signed set if there is one
#                            (the daily timer runs --auto and notifies you)
#   eac.sh key               enroll Universal Blue's key (confirm at next boot)
#   eac.sh arm               once Secure Boot is on: lockdown + the final check
#   eac.sh rollback          make the previous signed set the default again
#   eac.sh timer on|off      the daily automatic update
#   eac.sh flatpak           Flatpak's NVIDIA extension for the loaded driver (Bottles)
#
# Order: install → reboot → key → reboot (blue MOK screen) → turn Secure Boot
# on in the BIOS → arm → reboot → status. fedora/README.md walks through it.
set -uo pipefail

DOTNIX=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)
SELF=$DOTNIX/fedora/eac.sh
IMAGE=ghcr.io/ublue-os/akmods-nvidia-open
FEDORA=$(rpm -E %fedora 2>/dev/null || echo 0)
TAG=${EAC_TAG:-ogc-$FEDORA}
CERT=$DOTNIX/fedora/certs/ublue-kernel.der
CERT_URL=https://raw.githubusercontent.com/ublue-os/akmods/main/certs/public_key.der
# SHA-256 of Universal Blue's kernel signing certificate (CN=ublue kernel),
# checked 2026-12-07 against upstream and the Chris Titus guide.
CERT_FPR=4E:5C:68:47:4C:B1:33:FD:89:84:D9:59:97:62:CE:CE:91:00:C3:E6:CD:8A:97:09:AE:AA:BD:85:DD:9E:70:D1
SIGNER="ublue kernel"
# Boot arguments for the signed kernel. lockdown is added by `arm`, once
# Secure Boot is on (before that it would only get in the way of fixing things).
ARGS="iommu.passthrough=0 intel_iommu=on sysctl.kernel.kexec_load_disabled=1 nvidia-drm.modeset=1"
ARMED_ARGS="lockdown=integrity"
STATE=/var/lib/dotnix-eac
NEGATIVO_REPO=/etc/yum.repos.d/eac-fedora-nvidia.repo

B=$'\033[1m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' N=$'\033[0m'
say()  { printf '\n%s▶ %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; WARN=$((WARN + 1)); }
bad()  { printf '  %s✗%s %s\n' "$R" "$N" "$*"; BAD=$((BAD + 1)); }
die()  { printf '%s✗ %s%s\n' "$R" "$*" "$N" >&2; notify critical "Fortnite kernel: failed" "$*"; exit 1; }
WARN=0 BAD=0 AUTO=0

as_root() { [[ $EUID == 0 ]] || exec sudo --preserve-env=EAC_TAG "$SELF" "$@"; }

# A desktop notification to the logged-in user, from root or user context.
notify() { # notify URGENCY TITLE BODY
	((AUTO)) || return 0
	local u=${SUDO_USER:-$(loginctl list-users --no-legend 2>/dev/null | awk '$1>=1000{print $2; exit}')}
	[[ -n $u ]] || return 0
	systemd-run --machine="$u@" --user --quiet --collect \
		notify-send -a "Fortnite kernel" -u "$1" "$2" "$3" >/dev/null 2>&1 || true
}

TMPD=''
cleanup() { [[ -n $TMPD ]] && rm -rf "$TMPD"; return 0; }
trap cleanup EXIT
cert_pem() { # the cert as PEM (sbverify wants it), in a temp file
	[[ -n $TMPD ]] || TMPD=$(mktemp -d /var/tmp/eac.XXXXXX)
	openssl x509 -inform DER -in "$CERT" -out "$TMPD/ublue-kernel.pem" 2>/dev/null
	echo "$TMPD/ublue-kernel.pem"
}

check_cert() {
	local f
	f=$(openssl x509 -inform DER -in "$CERT" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)
	[[ $f == "$CERT_FPR" ]] || die "$CERT fingerprint is $f, expected $CERT_FPR — not using it"
	# Upstream still the same key? (a rotation would be news worth stopping for)
	local up; up=$(mktemp)
	if curl -fsSL --max-time 20 "$CERT_URL" -o "$up" 2>/dev/null; then
		cmp -s "$up" "$CERT" || warn "Universal Blue's published key differs from the pinned one — check $CERT_URL before trusting a new one"
	fi
	rm -f "$up"
}

# The image's newest signed set: prints "DIGEST KERNEL_RELEASE NVIDIA_EVR".
resolve() {
	local j
	j=$(skopeo inspect --no-tags "docker://$IMAGE:$TAG" 2>/dev/null) || return 1
	python3 -c '
import json, sys
d = json.loads(sys.argv[1]); L = d.get("Labels") or {}
k = L.get("ostree.linux", "")
fi = L.get("io.github.ublue-os.akmods.fingerprint-inputs", "{}")
try: nv = json.loads(fi).get("nvidia_akmod_evr", "?")
except Exception: nv = "?"
print(d["Digest"], k, nv)' "$j"
}

ogc_installed() { rpm -q kernel-core --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | grep ogc | sort -V; }
# mokutil --test-key exits 1 even when it says "already enrolled", so under
# pipefail a plain `mokutil … | grep` always fails. Match the text instead.
key_enrolled() { [[ $(mokutil --test-key "$CERT" 2>&1) == *"already enrolled"* ]]; }
# grubby run as a user can't read grubenv yet exits 0 printing "/boot": only a
# /boot/vmlinuz-* answer counts.
default_kver() {
	local d
	d=$(grubby --default-kernel 2>/dev/null)
	[[ $d == /boot/vmlinuz-* ]] || d=$(sudo -n grubby --default-kernel 2>/dev/null)
	[[ $d == /boot/vmlinuz-* ]] || return 1
	echo "${d#/boot/vmlinuz-}"
}

# ── status ──────────────────────────────────────────────────────────────────
cmd_status() {
	local k sb lsm lock tainted
	k=$(uname -r)
	say "Secure Boot and keys"
	sb=$(mokutil --sb-state 2>&1)
	[[ $sb == *"SecureBoot enabled"* ]] && ok "Secure Boot on" \
		|| bad "Secure Boot off — turn it on in the BIOS (after \`eac.sh key\` and its reboot)"
	if key_enrolled; then ok "Universal Blue key enrolled"
	elif mokutil --list-new 2>/dev/null | grep "$SIGNER" >/dev/null; then warn "Universal Blue key waiting — reboot and confirm it on the blue MOK screen"
	else bad "Universal Blue key not enrolled — run: eac.sh key"; fi
	local others
	# Fedora's shim lists its own built-in key (Fedora Secure Boot CA, CN=fedoraca)
	# with the enrolled ones: every Fedora shows it, it signs Fedora's own kernels,
	# and mokutil --delete can't remove it (it isn't in the MOK list). Not "other".
	others=$(mokutil --list-enrolled 2>/dev/null | grep -E '^\s+Subject:' | grep -v "CN=$SIGNER" | grep -v 'CN=fedoraca' | sed 's/^\s*Subject: //')
	[[ -z $others ]] && ok "no other enrolled MOK keys (Epic wants every one recognised)" \
		|| bad "other MOK keys enrolled (Epic may refuse): $others — remove with mokutil --delete"

	say "kernel and driver"
	[[ $k == *ogc* ]] && ok "running the signed kernel ($k)" \
		|| bad "running $k, not the signed one — reboot into $(default_kver) (eac.sh install sets it as default)"
	if [[ -r /boot/vmlinuz-$k ]] && command -v sbverify >/dev/null; then
		sbverify --cert "$(cert_pem 2>/dev/null || true)" "/boot/vmlinuz-$k" >/dev/null 2>&1 \
			&& ok "kernel image signed by $SIGNER" || { [[ $k == *ogc* ]] && bad "kernel image NOT signed by $SIGNER"; }
	fi
	if lsmod | grep '^nvidia ' >/dev/null; then
		[[ $(modinfo -F signer nvidia 2>/dev/null) == "$SIGNER" ]] && ok "NVIDIA driver loaded, signed by $SIGNER" \
			|| bad "NVIDIA driver loaded but signed by '$(modinfo -F signer nvidia 2>/dev/null)'"
	else
		warn "NVIDIA driver not loaded (fine on the stock Fedora kernel; expected on the signed one)"
	fi
	if command -v flatpak >/dev/null && [[ -r /sys/module/nvidia/version ]]; then
		local fv; fv=$(tr . - </sys/module/nvidia/version)
		flatpak info --system "org.freedesktop.Platform.GL.nvidia-$fv" >/dev/null 2>&1 \
			&& ok "Flatpak NVIDIA extension for the loaded driver" \
			|| warn "no Flatpak NVIDIA extension for $(cat /sys/module/nvidia/version) — Flatpak games (Bottles) run on Intel: eac.sh flatpak"
	fi
		lsmod | grep '^nouveau ' >/dev/null && bad "nouveau is loaded (it should be blacklisted by nvidia-kmod-common)"
	tainted=$(cat /proc/sys/kernel/tainted)
	local unsigned
	unsigned=$(grep -l E /sys/module/*/taint 2>/dev/null | cut -d/ -f4 | tr '\n' ' ')
	if (( tainted & 8192 )); then
		# The kernel trusts Universal Blue's signature only once its key is enrolled.
		if key_enrolled; then
			bad "an unsigned module is loaded (taint E): $unsigned"
		else
			warn "modules the kernel can't verify yet (taint E): ${unsigned}— expected until the Universal Blue key is enrolled (eac.sh key)"
		fi
	else ok "no unsigned modules"; fi
	[[ -n $(dnf versionlock list 2>/dev/null | grep -i kernel) ]] && ok "kernel/driver versions locked (dnf won't break the set)" \
		|| warn "no version locks — a plain dnf upgrade could replace the signed kernel"

	say "kernel features EAC checks"
	lock=$(cat /sys/kernel/security/lockdown 2>/dev/null)
	[[ $lock == *"[integrity]"* || $lock == *"[confidentiality]"* ]] && ok "lockdown: $lock" \
		|| bad "lockdown off ($lock) — Secure Boot on + \`eac.sh arm\`"
	[[ $(sysctl -n kernel.kexec_load_disabled 2>/dev/null) == 1 ]] && ok "kexec disabled" || bad "kexec not disabled"
	lsm=$(cat /sys/kernel/security/lsm 2>/dev/null)
	[[ ,$lsm, == *,bpf,* ]] && ok "bpf LSM active" || bad "bpf not in the LSM list ($lsm)"
	[[ $(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null) == 2 ]] && ok "TPM 2.0" || bad "no TPM 2.0 (BIOS: enable Intel PTT)"
	local dom
	dom=$(journalctl -b -k --no-pager 2>/dev/null | grep -oE 'Default domain type: [A-Za-z]+' | tail -1)
	[[ $dom == *Translated* ]] && ok "IOMMU translated" \
		|| { [[ -z $dom ]] && warn "can't read the kernel log to check the IOMMU (try with sudo)" || bad "IOMMU: $dom"; }
	journalctl -b -k --no-pager 2>/dev/null | grep 'Enabled IRQ remapping' >/dev/null && ok "interrupt remapping on"

	say "updates"
	local cur new
	cur=$(default_kver) || cur=$k   # unreadable as a user: the running kernel
	if new=$(resolve); then
		read -r _ nk nv <<<"$new"
		[[ $nk == "$cur" ]] && ok "the default kernel ($cur) is the newest signed set" \
			|| warn "newer signed set: $nk (NVIDIA $nv) — eac.sh update (the timer does it daily)"
	else
		warn "couldn't reach $IMAGE (offline?)"
	fi
	systemctl is-enabled --quiet dotnix-eac-update.timer 2>/dev/null && ok "daily update timer on" \
		|| warn "daily update timer off — eac.sh timer on"
	printf '\n%d problem(s), %d warning(s)\n' "$BAD" "$WARN"
	((BAD == 0))
}

# ── install / update ────────────────────────────────────────────────────────
fetch() { # fetch DIGEST DIR — the image's files, digest-verified by skopeo
	local d=$1 dir=$2 l
	skopeo copy -q "docker://$IMAGE@$d" "dir:$dir/img" || return 1
	mkdir -p "$dir/root"
	for l in $(python3 -c 'import json,sys;[print(x["digest"].split(":")[1]) for x in json.load(open(sys.argv[1]))["layers"]]' "$dir/img/manifest.json"); do
		tar -xzf "$dir/img/$l" -C "$dir/root" || return 1
	done
}

install_set() { # install_set DIGEST KVER NVIDIA_EVR
	local digest=$1 kver=$2 nv=$3 tmp rpms=() pkgs=()
	[[ -n $TMPD ]] || TMPD=$(mktemp -d /var/tmp/eac.XXXXXX)
	tmp=$TMPD
	say "downloading the signed set: kernel $kver, NVIDIA $nv"
	fetch "$digest" "$tmp" || die "download of $IMAGE@$digest failed"
	local R=$tmp/root
	rpms+=("$R"/kernel-rpms/kernel-core-*.rpm "$R"/kernel-rpms/kernel-modules-[0-9]*.rpm "$R"/kernel-rpms/kernel-[0-9]*.rpm)
	rpms+=("$R"/rpms/kmods/kmod-nvidia-*.rpm "$R"/rpms/nvidia/*.rpm)
	local f; for f in "${rpms[@]}"; do [[ -f $f ]] || die "the image is missing ${f##*/} — layout changed? not installing a partial set"; done
	[[ ${rpms[0]} == *"$kver"* ]] || die "image kernel ${rpms[0]##*/} doesn't match its label $kver"

	# RPM Fusion's NVIDIA packages would fight this set.
	if rpm -q akmod-nvidia xorg-x11-drv-nvidia >/dev/null 2>&1; then
		say "removing RPM Fusion's NVIDIA driver (signed with a local key Epic doesn't know)"
		dnf remove -y akmod-nvidia xorg-x11-drv-nvidia xorg-x11-drv-nvidia-kmodsrc 2>/dev/null
	fi

	# The old locks pin the old set; lift them, install, lock the new set.
	dnf versionlock clear >/dev/null 2>&1 || true
	say "installing"
	if ! dnf install -y --allowerasing --setopt=installonly_limit=0 "${rpms[@]}"; then
		# A dependency Fedora lacks: negativo17 packages the same driver (repo
		# kept disabled, used only to resolve this one install).
		if [[ ! -f $NEGATIVO_REPO ]]; then
			curl -fsSL https://negativo17.org/repos/fedora-nvidia.repo \
				| sed 's/^enabled=1/enabled=0/; s/^\[fedora-nvidia\]/[eac-fedora-nvidia]/' >"$NEGATIVO_REPO" || true
		fi
		dnf install -y --allowerasing --setopt=installonly_limit=0 --enable-repo=eac-fedora-nvidia "${rpms[@]}" \
			|| die "dnf couldn't install the signed set (nothing default changed)"
	fi
	for f in "${rpms[@]}"; do pkgs+=("$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}' "$f" 2>/dev/null)"); done
	dnf versionlock add "${pkgs[@]}" >/dev/null || warn "couldn't add version locks"

	say "verifying"
	sbverify --cert "$(cert_pem)" "/boot/vmlinuz-$kver" >/dev/null 2>&1 \
		|| die "/boot/vmlinuz-$kver is not signed by $SIGNER — not making it the default"
	ok "kernel signed by $SIGNER"
	[[ $(modinfo -k "$kver" -F signer nvidia 2>/dev/null) == "$SIGNER" ]] \
		|| die "nvidia.ko for $kver is not signed by $SIGNER — not making it the default"
	ok "nvidia.ko signed by $SIGNER"

	# Rebuilt so the nouveau blacklist from nvidia-kmod-common is in it. NVIDIA
	# itself stays out of the initramfs: the Intel GPU drives the panel. So
	# does nouveau: it drags ~100 MB of GSP firmware into every image, and
	# three ~175 MB images overflow a 752 MB /boot. The other kernels'
	# images are slimmed first, so there's room to write this one.
	printf '%s\n' '# eac.sh: nouveau never drives the panel here; keeps /boot from filling' \
		'omit_drivers+=" nouveau "' >/etc/dracut.conf.d/90-dotnix-no-nouveau.conf
	# This kernel isn't the default yet, so its old image can go first.
	rm -f "/boot/initramfs-$kver.img"
	local k
	for k in $(ls /lib/modules); do
		[[ $k != "$kver" && -e /boot/initramfs-$k.img && -d /lib/modules/$k/kernel ]] || continue
		dracut -q -f --kver "$k" || warn "dracut failed for $k (its old initramfs stays)"
	done
	dracut -q -f --kver "$kver" || die "dracut failed for $kver — /boot: $(df -h --output=avail /boot | tail -1) free"
	local args=$ARGS
	[[ -e $STATE/armed ]] && args+=" $ARMED_ARGS"
	grubby --update-kernel="/boot/vmlinuz-$kver" --args="$args"
	grubby --set-default "/boot/vmlinuz-$kver" >/dev/null
	ok "default boot: $kver ($args)"
	echo "$kver $digest $(date -Is)" >>"$STATE/sets"
	prune "$kver"
	flatpak_nvidia "$nv"
}

# Flatpak apps (Bottles) reach the NVIDIA GPU only through the GL extension
# built for this exact driver version; without it they render on the Intel
# GPU. Fetched with each new set (it is used from the next boot).
flatpak_nvidia() { # flatpak_nvidia NVIDIA_EVR (3:620.85.02-2.fc45 or 620.85.02)
	local v=${1#*:} e
	v=${v%%-*}
	command -v flatpak >/dev/null && [[ -n $v ]] || return 0
	e=${v//./-}
	local out=/dev/null
	# in a terminal, show the download (a few hundred MB); quiet from the timer
	[[ -t 1 ]] && { out=/dev/stdout; say "Flatpak NVIDIA $v extension (download, a few hundred MB)"; }
	if flatpak install -y --noninteractive --system flathub \
		"org.freedesktop.Platform.GL.nvidia-$e" "org.freedesktop.Platform.GL32.nvidia-$e" >"$out" 2>&1; then
		ok "Flatpak NVIDIA $v (Bottles and other Flatpak games can use the RTX)"
	else
		warn "Flatpak NVIDIA $v extension didn't install — Flatpak apps stay on Intel: flatpak install flathub org.freedesktop.Platform.GL.nvidia-$e"
	fi
}

# Keep the new set and the one before it; drop older signed sets.
prune() {
	local keep_new=$1 prev all k
	mapfile -t all < <(ogc_installed)
	prev=$(grep -v "^$keep_new " "$STATE/sets" 2>/dev/null | tail -1 | cut -d' ' -f1)
	for k in "${all[@]}"; do
		[[ $k == "$keep_new" || $k == "$prev" || $k == "$(uname -r)" ]] && continue
		say "removing an old signed set: $k"
		dnf versionlock delete "kernel-core-${k%.*}" "kernel-modules-${k%.*}" "kernel-${k%.*}" >/dev/null 2>&1
		dnf remove -y "kernel-core-${k%.*}" "kernel-modules-${k%.*}" "kernel-${k%.*}" "kmod-nvidia-$k" >/dev/null 2>&1 \
			&& ok "removed $k" || warn "couldn't remove $k (harmless; remove later)"
	done
}

cmd_install() {
	as_root install "$@"
	mkdir -p "$STATE"
	[[ $FEDORA != 0 ]] || die "not Fedora"
	command -v skopeo >/dev/null && command -v sbverify >/dev/null || dnf install -y skopeo sbsigntools grubby mokutil openssl
	check_cert
	local digest kver nv
	read -r digest kver nv < <(resolve) || die "can't read $IMAGE:$TAG (offline? Fedora $FEDORA not built yet?)"
	[[ -n $kver ]] || die "image $IMAGE:$TAG has no kernel label"
	if [[ $(default_kver) == "$kver" ]] && rpm -q "kmod-nvidia-$kver" >/dev/null 2>&1; then
		ok "already on the newest signed set ($kver)"; return 0
	fi
	install_set "$digest" "$kver" "$nv"
	# The kexec switch also as a sysctl, for the fallback kernel.
	echo 'kernel.kexec_load_disabled = 1' >/etc/sysctl.d/90-eac.conf
	systemctl enable nvidia-suspend.service nvidia-resume.service nvidia-hibernate.service >/dev/null 2>&1 || true
	systemctl enable nvidia-powerd.service >/dev/null 2>&1 || true
	say "done — reboot into $kver"
	key_enrolled \
		|| echo "  then: eac.sh key (enroll the key), reboot, confirm it, turn Secure Boot on, eac.sh arm"
	notify normal "Signed kernel $kver installed" "Fortnite-ready kernel and NVIDIA driver are in. Reboot when convenient."
}

cmd_update() {
	[[ ${1:-} == --auto ]] && AUTO=1
	as_root update "$@"
	mkdir -p "$STATE"
	local digest kver nv cur
	read -r digest kver nv < <(resolve) || { ((AUTO)) && exit 0; die "can't reach $IMAGE"; }
	cur=$(default_kver)
	if [[ $kver == "$cur" ]]; then ((AUTO)) || ok "already on the newest signed set ($kver)"; return 0; fi
	if [[ -n $cur && $(printf '%s\n%s\n' "$cur" "$kver" | sort -V | tail -1) == "$cur" ]]; then
		((AUTO)) || ok "default $cur is not older than the image's $kver"; return 0
	fi
	check_cert
	install_set "$digest" "$kver" "$nv"
	notify normal "Fortnite kernel updated to $kver" "A new signed kernel + NVIDIA driver is installed. Reboot when convenient; the old one stays in the boot menu."
}

cmd_key() {
	as_root key
	mkdir -p "$STATE"
	check_cert
	if key_enrolled; then ok "already enrolled"; return 0; fi
	if mokutil --list-new 2>/dev/null | grep "$SIGNER" >/dev/null; then
		ok "already queued — reboot and confirm it on the blue screen"; return 0
	fi
	mokutil --export >/dev/null 2>&1 && mkdir -p "$STATE/mok-before" && mv -f MOK-*.der "$STATE/mok-before/" 2>/dev/null
	cat <<EOF

  mokutil now asks for a one-time password (twice). Pick something short —
  you type it ONCE on the next boot, on a US keyboard layout, then never again.
EOF
	mokutil --import "$CERT" || die "mokutil --import failed"
	cat <<EOF

  ${B}Next boot — the blue "Perform MOK management" screen (it waits ~10 s):${N}
    Enroll MOK → Continue → Yes → type the password → Reboot
  (Miss it and nothing happens: run eac.sh key again.)
EOF
}

cmd_arm() {
	as_root arm
	mkdir -p "$STATE"
	mokutil --sb-state 2>&1 | grep 'SecureBoot enabled' >/dev/null || die "Secure Boot is off — turn it on in the BIOS first"
	key_enrolled || die "the key isn't enrolled — eac.sh key, reboot, confirm"
	local k
	for k in $(ogc_installed); do
		grubby --update-kernel="/boot/vmlinuz-$k" --args="$ARGS $ARMED_ARGS"
	done
	: >"$STATE/armed"
	ok "lockdown on for the signed kernels — reboot, then: eac.sh status"
}

cmd_rollback() {
	as_root rollback
	local prev
	prev=$(ogc_installed | grep -vx "$(default_kver)" | tail -1)
	[[ -n $prev ]] || die "no other signed set installed"
	grubby --set-default "/boot/vmlinuz-$prev" >/dev/null && ok "default boot is now $prev — reboot"
}

cmd_timer() {
	as_root timer "$@"
	case ${1:-} in
		on)
			cat >/etc/systemd/system/dotnix-eac-update.service <<EOF
[Unit]
Description=Fortnite kernel: install a newer signed kernel + NVIDIA set (dotnix fedora/eac.sh)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Nice=10
IOSchedulingClass=idle
ExecStart=$SELF update --auto
EOF
			cat >/etc/systemd/system/dotnix-eac-update.timer <<'EOF'
[Unit]
Description=Daily check for a newer signed kernel + NVIDIA set

[Timer]
OnBootSec=15min
OnUnitActiveSec=1d
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
			systemctl daemon-reload
			systemctl enable --now dotnix-eac-update.timer && ok "daily update timer on" ;;
		off)
			systemctl disable --now dotnix-eac-update.timer 2>/dev/null
			rm -f /etc/systemd/system/dotnix-eac-update.{service,timer}
			systemctl daemon-reload; ok "timer off" ;;
		*) echo "eac.sh timer on|off"; exit 2 ;;
	esac
}

case ${1:-status} in
	status)   cmd_status ;;
	install)  shift; cmd_install "$@" ;;
	update)   shift; cmd_update "$@" ;;
	key)      cmd_key ;;
	arm)      cmd_arm ;;
	rollback) cmd_rollback ;;
	timer)    shift; cmd_timer "$@" ;;
	flatpak)  as_root flatpak; flatpak_nvidia "$(cat /sys/module/nvidia/version 2>/dev/null)" ;;
	-h|--help|help) sed -n '2,27p' "$SELF" | sed 's/^# \{0,1\}//' ;;
	*) echo "unknown command: $1 (eac.sh help)"; exit 2 ;;
esac
