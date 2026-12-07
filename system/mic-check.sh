#!/usr/bin/env bash
# mic-check.sh — at login, warn if the built-in mic fix stopped applying.
# The mic needs the SOF driver in IPC4 mode (system/modprobe/sof-ipc4.conf);
# a kernel or sof-firmware update, or a lost /etc file, can quietly undo it.
#   system/mic-check.sh          check, notify on a problem (the login service)
#   system/mic-check.sh -v       check and print the result
set -uo pipefail
verbose=${1:-}
problems=()

[[ -f /etc/modprobe.d/sof-ipc4.conf ]] \
	|| problems+=("/etc/modprobe.d/sof-ipc4.conf is missing")
grep -qsE '^\s*options\s+snd-intel-dspcfg\s+.*dsp_driver=1' /etc/modprobe.d/*.conf \
	&& problems+=("a modprobe file forces dsp_driver=1 (old driver, no built-in mic)")
if [[ -r /sys/module/snd_sof/parameters/ipc_type ]]; then
	[[ $(</sys/module/snd_sof/parameters/ipc_type) == 1 ]] \
		|| problems+=("the audio driver is not in IPC4 mode this boot")
else
	problems+=("the SOF audio driver is not loaded")
fi

# The mic itself: PipeWire may still be starting at login, so give it a moment.
for _ in 1 2 3 4 5 6; do
	wpctl status 2>/dev/null | grep -q 'Digital Microphone' && { mic=1; break; }
	sleep 5
done
[[ ${mic:-} ]] || problems+=("no 'Digital Microphone' input in PipeWire")

if ((${#problems[@]} == 0)); then
	[[ $verbose ]] && echo "mic ok: IPC4, Digital Microphone present"
	exit 0
fi
msg=$(printf '• %s\n' "${problems[@]}")
msg+=$'\nFix: run system/mic-setup.sh in dotnix, then reboot.'
[[ $verbose ]] && echo "$msg"
notify-send -a "Microphone" -u critical "Built-in mic may be broken" "$msg" 2>/dev/null
exit 1
