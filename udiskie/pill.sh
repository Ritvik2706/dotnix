#!/usr/bin/env bash
# udiskie's event hook (config.yml): the island's pill widens into the drive,
# its name and size (pages/states.plm DeviceState, glyph 5).
#   pill.sh EVENT LABEL MODEL SIZE_BYTES IS_LUKS
event=$1 label=$2 model=${3//_/ } size=${4:-0} luks=$5
lumen=$HOME/.local/bin/lumen
[[ -x $lumen ]] || exit 0

name=${label:-$model}
case ${name,,} in ""|disk|"disk 2.0"|"flash disk"|usb*) name=${label:-"USB drive"} ;; esac
if (( size >= 10**12 )); then sz="$(( size / 10**11 ))"; sz="${sz%?}.${sz: -1} TB"
elif (( size >= 10**10 )); then sz="$(( size / 10**9 )) GB"
elif (( size >= 10**9 )); then sz="$(( size / 10**8 ))"; sz="${sz%?}.${sz: -1} GB"
elif (( size > 0 )); then sz="$(( size / 10**6 )) MB"
fi
sz=${sz/.0 / }

case $event in
	device_mounted) say="$name${sz:+ · $sz}" ;;
	device_added) [[ $luks == True ]] && say="$name · locked" || exit 0 ;;
	job_failed) say="$name · can't mount" ;;
	*) exit 0 ;;
esac
exec "$lumen" --say island "text dv_name $say" "fact dv_glyph 5" "fact dv_bat -1" "emit drive_in" >/dev/null 2>&1
