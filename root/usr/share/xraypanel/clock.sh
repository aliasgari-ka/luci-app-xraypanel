#!/bin/sh
# Keeps the router clock usable where NTP (UDP 123) gets no answer. VMess and REALITY servers
# refuse clients whose clock is off by about 2 minutes, and this router has no clock battery.
#   sync   sets the clock from a plain HTTP Date header (sent directly, not through Xray)
#          when it is 30 s or more off, so working NTP keeps control
#   save   stores the time in /etc; after a power cut sysfixtime starts the clock from the
#          newest file there, so it starts close to the right time

. /usr/share/xraypanel/common.sh

STAMP=/etc/xraypanel.time

case "$1" in
	sync)
		mkdir -p "$XP_RUN"
		exec 8>"$XP_RUN/clock.lock"
		flock -n 8 || exit 0
		for u in http://1.1.1.1/ http://8.8.8.8/; do
			d=$(curl -sI -m 5 "$u" 2>/dev/null | sed -n 's/^[Dd]ate: [A-Za-z]*, *//p' | tr -d '\r')
			[ -n "$d" ] && break
		done
		[ -n "$d" ] || exit 0
		t=$(date -u -D '%d %b %Y %H:%M:%S' -d "${d% GMT}" +%s 2>/dev/null) || exit 0
		gap=$((t - $(date +%s)))
		[ "${gap#-}" -ge 30 ] || exit 0
		date -u -s "@$t" >/dev/null 2>&1 || exit 0
		logger -t xraypanel "router clock was ${gap}s off (no NTP answer); set from HTTP time"
		"$0" save
		;;
	save)
		# Only forward: a clock that is still behind must not pull the next boot back further.
		[ -f "$STAMP" ] && [ "$(date +%s)" -le "$(date -r "$STAMP" +%s)" ] && exit 0
		touch "$STAMP"
		;;
esac
exit 0
