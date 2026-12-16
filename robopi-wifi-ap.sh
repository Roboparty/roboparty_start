#!/bin/bash
# SPDX-License-Identifier: GPL-3.0
# Start a WPA2 AP with hostapd on a dedicated interface, with NetworkManager
# not managing it. Optionally NAT the AP subnet to an uplink interface.
# Usage: robopi-wifi-ap start|stop|restart

set -euo pipefail

if [ -r /etc/default/robopi-wifi-ap ]; then
	# shellcheck disable=SC1091
	. /etc/default/robopi-wifi-ap
fi

IFACE=${WIFI_AP_IFACE:-wlan1}
UPLINK=${WIFI_AP_UPLINK:-wlan0}
NAT=${WIFI_AP_NAT:-yes}
SSID=${WIFI_AP_SSID:-auto}
PASSWORD=${WIFI_AP_PASSWORD:-roboos123}
ADDR=${WIFI_AP_ADDR:-192.168.60.1/24}
HW_MODE=${WIFI_AP_HW_MODE:-auto}
CHANNEL=${WIFI_AP_CHANNEL:-auto}
COUNTRY=${WIFI_AP_COUNTRY:-CN}

RUNDIR=/run/robopi-wifi-ap
HOSTAPD_CONF="${RUNDIR}/hostapd.conf"
DNSMASQ_CONF="${RUNDIR}/dnsmasq.conf"
HOSTAPD_PID="${RUNDIR}/hostapd.pid"
DNSMASQ_PID="${RUNDIR}/dnsmasq.pid"
HOSTAPD=/usr/sbin/hostapd
DNSMASQ=/usr/sbin/dnsmasq
IPTABLES=/usr/sbin/iptables

resolve_ssid() {
	# SSID "auto" follows the device-tree model (spaces become '-').
	if [ -z "${SSID}" ] || [ "${SSID}" = "auto" ]; then
		local model
		model=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)
		[ -n "${model}" ] || model="RoboPi"
		SSID=$(printf '%s' "${model}" | sed -e 's/[[:space:]]\+/-/g' -e 's/[^A-Za-z0-9._-]//g')
		[ -n "${SSID}" ] || SSID="RoboPi"
		SSID=${SSID:0:32}
	fi
}

phy_info() {
	local iface=$1 phy
	phy=$(iw dev "${iface}" info 2>/dev/null |
		sed -n 's/^[[:space:]]*wiphy \([0-9][0-9]*\).*/phy\1/p' | head -n 1 || true)
	if [ -n "${phy}" ]; then
		iw phy "${phy}" info 2>/dev/null && return 0
	fi
	iw list 2>/dev/null || true
}

channel_line() {
	local iface=$1 channel=$2 info
	info=$(phy_info "${iface}")
	printf '%s\n' "${info}" |
		grep -E "^[[:space:]]*\* [0-9]+ MHz \[${channel}\]" | head -n 1 || true
}

channel_usable() {
	local line=$1
	[ -n "${line}" ] || return 1
	if printf '%s\n' "${line}" | grep -Eq '\(disabled\)|\(no IR\)|\(radar detection\)'; then
		return 1
	fi
	return 0
}

hw_mode_from_line() {
	local line=$1 freq
	freq=$(printf '%s\n' "${line}" |
		sed -n 's/.*\* \([0-9][0-9]*\) MHz \[.*/\1/p' | head -n 1 || true)
	[ -n "${freq}" ] || return 1
	if [ "${freq}" -ge 5000 ]; then echo a; else echo g; fi
}

hw_mode_from_channel() {
	local channel=$1
	if [ "${channel}" -ge 1 ] && [ "${channel}" -le 14 ]; then
		echo g
	elif [ "${channel}" -ge 36 ] && [ "${channel}" -le 177 ]; then
		echo a
	else
		return 1
	fi
}

resolve_channel() {
	local source_iface line="" uplink_channel
	source_iface=${UPLINK}
	iw dev "${UPLINK}" info >/dev/null 2>&1 || source_iface=${IFACE}

	if [ -z "${CHANNEL}" ] || [ "${CHANNEL}" = "auto" ]; then
		# Same-channel concurrency: follow the uplink station channel only
		# while it is associated and the channel is enabled for this phy/regdb.
		# An unassociated interface still reports a stale channel (34 on
		# RoboPi2), which hostapd rejects as disabled and mislabels as 2.4 GHz.
		uplink_channel=""
		if iw dev "${UPLINK}" link 2>/dev/null | grep -q 'Connected to'; then
			uplink_channel=$(iw dev "${UPLINK}" info 2>/dev/null |
				sed -n 's/.*channel \([0-9][0-9]*\).*/\1/p' | head -n 1 || true)
		fi
		if [ -n "${uplink_channel}" ]; then
			line=$(channel_line "${UPLINK}" "${uplink_channel}")
			if channel_usable "${line}"; then
				CHANNEL=${uplink_channel}
			else
				echo "robopi-wifi-ap: uplink ${UPLINK} channel ${uplink_channel} is disabled/unusable; falling back to 6" >&2
				CHANNEL=6
				line=""
			fi
		else
			echo "robopi-wifi-ap: uplink ${UPLINK} is not connected; using fallback channel 6" >&2
			CHANNEL=6
			line=""
		fi
		if [ -z "${line}" ]; then
			line=$(channel_line "${source_iface}" "${CHANNEL}")
			if [ -n "${line}" ] && ! channel_usable "${line}"; then
				echo "robopi-wifi-ap: fallback channel ${CHANNEL} is unavailable: ${line}" >&2
				exit 1
			fi
		fi
	else
		[[ "${CHANNEL}" =~ ^[0-9]+$ ]] ||
			{ echo "robopi-wifi-ap: invalid WIFI_AP_CHANNEL=${CHANNEL}" >&2; exit 1; }
		line=$(channel_line "${source_iface}" "${CHANNEL}")
		if [ -n "${line}" ] && ! channel_usable "${line}"; then
			echo "robopi-wifi-ap: channel ${CHANNEL} is disabled/unusable: ${line}" >&2
			exit 1
		fi
	fi

	if [ -z "${HW_MODE}" ] || [ "${HW_MODE}" = "auto" ]; then
		HW_MODE=""
		[ -n "${line}" ] && HW_MODE=$(hw_mode_from_line "${line}" || true)
		if [ -z "${HW_MODE}" ]; then
			HW_MODE=$(hw_mode_from_channel "${CHANNEL}") ||
				{ echo "robopi-wifi-ap: cannot derive hw_mode for channel ${CHANNEL}" >&2; exit 1; }
		fi
	fi
}

nat_up() {
	[ "${NAT}" = "yes" ] || return 0
	sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
	"${IPTABLES}" -t nat -C POSTROUTING -o "${UPLINK}" -j MASQUERADE 2>/dev/null ||
		"${IPTABLES}" -t nat -A POSTROUTING -o "${UPLINK}" -j MASQUERADE
	"${IPTABLES}" -C FORWARD -i "${IFACE}" -o "${UPLINK}" -j ACCEPT 2>/dev/null ||
		"${IPTABLES}" -A FORWARD -i "${IFACE}" -o "${UPLINK}" -j ACCEPT
	"${IPTABLES}" -C FORWARD -i "${UPLINK}" -o "${IFACE}" \
		-m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null ||
		"${IPTABLES}" -A FORWARD -i "${UPLINK}" -o "${IFACE}" \
			-m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
}

nat_down() {
	[ "${NAT}" = "yes" ] || return 0
	"${IPTABLES}" -t nat -D POSTROUTING -o "${UPLINK}" -j MASQUERADE 2>/dev/null || true
	"${IPTABLES}" -D FORWARD -i "${IFACE}" -o "${UPLINK}" -j ACCEPT 2>/dev/null || true
	"${IPTABLES}" -D FORWARD -i "${UPLINK}" -o "${IFACE}" \
		-m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
}

start() {
	mkdir -p "${RUNDIR}"
	resolve_ssid
	# Apply the configured regulatory domain before reading the phy channel
	# table: disabled flags (e.g. channel 34 under CN) depend on it.
	rfkill unblock wifi 2>/dev/null || true
	iw reg set "${COUNTRY}" 2>/dev/null || true
	resolve_channel

	if [ ${#PASSWORD} -lt 8 ] || [ ${#PASSWORD} -gt 63 ]; then
		echo "robopi-wifi-ap: WPA2-PSK needs 8-63 chars, got ${#PASSWORD}" >&2
		exit 1
	fi
	[ -x "${HOSTAPD}" ] || { echo "robopi-wifi-ap: ${HOSTAPD} missing (install hostapd)" >&2; exit 1; }
	[ -x "${DNSMASQ}" ] || { echo "robopi-wifi-ap: ${DNSMASQ} missing (install dnsmasq-base)" >&2; exit 1; }

	# NetworkManager must not touch the AP interface while hostapd owns it.
	if command -v nmcli >/dev/null 2>&1; then
		nmcli device set "${IFACE}" managed no 2>/dev/null || true
	fi
	# A static AP interface starts in managed mode. hostapd needs AP mode.
	if ! iw dev "${IFACE}" info 2>/dev/null | grep -q "type AP"; then
		ip link set "${IFACE}" down 2>/dev/null || true
		iw dev "${IFACE}" set type __ap 2>/dev/null || true
	fi

	ip addr flush dev "${IFACE}" 2>/dev/null || true
	ip link set "${IFACE}" up
	ip addr add "${ADDR}" dev "${IFACE}"

	cat > "${HOSTAPD_CONF}" <<- EOF
		interface=${IFACE}
		driver=nl80211
		ssid=${SSID}
		hw_mode=${HW_MODE}
		channel=${CHANNEL}
		country_code=${COUNTRY}
		ieee80211d=1
		auth_algs=1
		wmm_enabled=1
		wpa=2
		wpa_passphrase=${PASSWORD}
		wpa_key_mgmt=WPA-PSK
		rsn_pairwise=CCMP
	EOF

	local ip prefix base gw start end
	ip=${ADDR%%/*}
	prefix=${ADDR##*/}
	base=${ip%.*}
	gw=${ip}
	start="${base}.10"
	end="${base}.100"
	[ "${prefix}" = "24" ] || echo "robopi-wifi-ap: DHCP range assumes /24 (got ${ADDR})" >&2

	cat > "${DNSMASQ_CONF}" <<- EOF
		interface=${IFACE}
		bind-interfaces
		dhcp-range=${start},${end},12h
		dhcp-option=3,${gw}
		dhcp-option=6,${gw}
	EOF

	"${HOSTAPD}" -B -P "${HOSTAPD_PID}" "${HOSTAPD_CONF}"
	[ -f "${HOSTAPD_PID}" ] || { echo "robopi-wifi-ap: hostapd failed to start; check channel/regdb" >&2; exit 1; }
	"${DNSMASQ}" --conf-file="${DNSMASQ_CONF}" --pid-file="${DNSMASQ_PID}"
	[ -f "${DNSMASQ_PID}" ] || { echo "robopi-wifi-ap: dnsmasq failed to start" >&2; exit 1; }
	nat_up
	echo "robopi-wifi-ap: ${SSID} up on ${IFACE} (${ADDR}, ${HW_MODE} ch${CHANNEL}, uplink ${UPLINK}, nat ${NAT})"
}

stop() {
	nat_down
	if [ -f "${DNSMASQ_PID}" ]; then
		kill "$(cat "${DNSMASQ_PID}")" 2>/dev/null || true
		rm -f "${DNSMASQ_PID}"
	fi
	if [ -f "${HOSTAPD_PID}" ]; then
		kill "$(cat "${HOSTAPD_PID}")" 2>/dev/null || true
		rm -f "${HOSTAPD_PID}"
	fi
	ip addr flush dev "${IFACE}" 2>/dev/null || true
	ip link set "${IFACE}" down 2>/dev/null || true
	if command -v nmcli >/dev/null 2>&1; then
		nmcli device set "${IFACE}" managed no 2>/dev/null || true
	fi
}

case "${1:-start}" in
	start) start ;;
	stop) stop ;;
	restart) stop; start ;;
	*) echo "usage: $0 start|stop|restart" >&2; exit 2 ;;
esac
