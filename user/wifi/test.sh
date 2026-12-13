# Wi-Fi over the test boots' simulated radio (src/wifi_sim.rs): a scan
# of the 2.4 GHz channels finds the launcher's three access points, each
# on its channel with its signal and security, the strongest first, and
# `wifi list` gives the same afterwards (docs/wifi.md). The daemon is
# started with no NIC: with no AX201 in /dev/pci it takes /dev/net1's.
wifi_scan() {
	/bin/custom/wifi daemon &
	wifi_pid=$!
	wifi_rc=1
	# The daemon's socket is there once it announced it.
	for i in 1 2 3 4 5 6 7 8 9 10; do
		/bin/custom/wifi list > /tmp/wifi.list 2>&1 && break
		sleep 1
	done
	if /bin/custom/wifi scan > /tmp/wifi.scan 2>&1; then
		cat /tmp/wifi.scan
		printf '%s\n' \
			'02:00:5e:00:01:01 1 -40 open myos-open' \
			'02:00:5e:00:01:06 6 -55 wpa2-psk myos-wpa2' \
			'02:00:5e:00:01:0b 11 -82 wpa2-psk myos-far' > /tmp/wifi.want
		/bin/custom/wifi list > /tmp/wifi.list 2>&1
		cmp /tmp/wifi.want /tmp/wifi.scan && cmp /tmp/wifi.want /tmp/wifi.list && wifi_rc=0
	fi
	kill $wifi_pid
	return $wifi_rc
}
t -t wifi wifi_scan wifi_scan

# Joining the open network: open-system authentication and association
# with its access point, `status` naming it; the WPA2 network refused
# without a passphrase (after the open one was left) and with a wrong one
# (message 2's MIC: the access point lets the station go); joining again
# takes the next association id (the access point let the station go);
# the WPA2 network joined with its passphrase (src/wifi_sim.rs), then
# `disconnect` leaves it.
wifi_connect() {
	/bin/custom/wifi daemon /dev/net1 &
	wifi_pid=$!
	wifi_rc=1
	for i in 1 2 3 4 5 6 7 8 9 10; do
		/bin/custom/wifi status > /dev/null 2>&1 && break
		sleep 1
	done
	want='associated 02:00:5e:00:01:01 1 myos-open aid 1'
	if [ "$(/bin/custom/wifi connect myos-open)" = "$want" ] &&
		[ "$(/bin/custom/wifi status)" = "$want" ] &&
		! /bin/custom/wifi connect myos-wpa2 > /tmp/wifi.err 2>&1 &&
		grep -q 'myos-wpa2 is wpa2-psk: connect SSID PASSPHRASE' /tmp/wifi.err &&
		[ "$(/bin/custom/wifi status)" = disconnected ] &&
		! /bin/custom/wifi connect myos-wpa2 not-the-passphrase > /tmp/wifi.err 2>&1 &&
		grep -q 'wrong passphrase' /tmp/wifi.err &&
		[ "$(/bin/custom/wifi status)" = disconnected ] &&
		[ "$(/bin/custom/wifi connect myos-open)" = "${want%1}3" ] &&
		[ "$(/bin/custom/wifi connect myos-wpa2 myos-passphrase)" = 'associated 02:00:5e:00:01:06 6 myos-wpa2 aid 4' ] &&
		[ "$(/bin/custom/wifi disconnect)" = disconnected ] &&
		[ "$(/bin/custom/wifi status)" = disconnected ]; then
		wifi_rc=0
	else
		cat /tmp/wifi.err 2>/dev/null
		/bin/custom/wifi status
	fi
	kill $wifi_pid
	return $wifi_rc
}
t -t wifi wifi_connect wifi_connect

# The daemon's radio belongs to the user that started it. A second user with
# the shell domain's ordinary network rights may read status, but cannot scan,
# join or leave a network, enter monitor mode, inject a frame or capture a
# handshake. The daemon owner's controls still work.
wifi_denied() {
	if /bin/etc/sec as alice -p alice-pw /bin/custom/wifi "$@" > /tmp/wifi.auth.err 2>&1; then
		return 1
	fi
	grep -qx 'error: permission denied' /tmp/wifi.auth.err
}
wifi_authority() {
	wifi_auth_policy=/tmp/wifi-authority.policy
	cat /etc/policy > "$wifi_auth_policy" || return 1
	wifi_auth_hash=$(printf '%s' 'saltalice-pw' | /bin/sbase/sha256sum | cut -d' ' -f1)
	printf '%s\n' "user alice domains: shell password: sha256:salt:$wifi_auth_hash" >> "$wifi_auth_policy"
	if ! /bin/etc/sec load "$wifi_auth_policy"; then
		rm -f "$wifi_auth_policy"
		return 1
	fi
	/bin/custom/wifi daemon /dev/net1 &
	wifi_auth_pid=$!
	wifi_auth_ready=0
	for i in 1 2 3 4 5 6 7 8 9 10; do
		if /bin/etc/sec as alice -p alice-pw /bin/custom/wifi status > /tmp/wifi.auth.status 2>&1; then
			wifi_auth_ready=1
			break
		fi
		sleep 1
	done
	wifi_auth_rc=1
	if [ "$wifi_auth_ready" = 1 ] && [ "$(cat /tmp/wifi.auth.status)" = disconnected ] &&
		wifi_denied connect myos-open && [ "$(/bin/custom/wifi status)" = disconnected ] &&
		/bin/custom/wifi connect myos-open > /tmp/wifi.auth.owner 2>&1 &&
		/bin/etc/sec as alice -p alice-pw /bin/custom/wifi status > /tmp/wifi.auth.status 2>&1 &&
		grep -q '^associated ' /tmp/wifi.auth.status &&
		wifi_denied scan && wifi_denied disconnect && wifi_denied monitor 1 &&
		wifi_denied inject deauth 02:00:5e:00:01:01 &&
		wifi_denied capture 02:00:5e:00:01:06 1 &&
		grep -q '^associated ' /tmp/wifi.auth.owner &&
		grep -q '^associated ' /tmp/wifi.auth.status &&
		/bin/custom/wifi status > /tmp/wifi.auth.after 2>&1 &&
		grep -q '^associated ' /tmp/wifi.auth.after &&
		[ "$(/bin/custom/wifi disconnect)" = disconnected ]; then
		wifi_auth_rc=0
	else
		cat /tmp/wifi.auth.err /tmp/wifi.auth.owner /tmp/wifi.auth.status /tmp/wifi.auth.after 2>/dev/null
	fi
	kill "$wifi_auth_pid" 2>/dev/null
	wait "$wifi_auth_pid" 2>/dev/null || :
	/bin/etc/sec load /etc/policy || wifi_auth_rc=1
	rm -f "$wifi_auth_policy"
	return "$wifi_auth_rc"
}
t -t wifi,sec,netfs wifi_authority wifi_authority

# Monitor mode (wifi monitor): the daemon, not associated, hops the 2.4
# GHz channels with the receive filter relaxed (Radio::monitor) and lists
# the launcher's three access points, as `scan` does (docs/wifi.md); the
# simulated radio hears the whole channel already, so it sees the same
# networks. Monitor is refused while associated.
wifi_monitor() {
	/bin/custom/wifi daemon /dev/net1 &
	wifi_pid=$!
	wifi_rc=1
	for i in 1 2 3 4 5 6 7 8 9 10; do
		/bin/custom/wifi status > /dev/null 2>&1 && break
		sleep 1
	done
	if /bin/custom/wifi monitor 5 > /tmp/wifi.mon 2>&1 &&
		grep -q '^02:00:5e:00:01:01 1 -[0-9]* open myos-open$' /tmp/wifi.mon &&
		grep -q '^02:00:5e:00:01:06 6 -[0-9]* wpa2-psk myos-wpa2$' /tmp/wifi.mon &&
		grep -q '^02:00:5e:00:01:0b 11 -[0-9]* wpa2-psk myos-far$' /tmp/wifi.mon; then
		# Refused while associated (a non-zero exit, so not chained above).
		/bin/custom/wifi connect myos-open > /dev/null 2>&1
		/bin/custom/wifi monitor > /tmp/wifi.mon2 2>&1
		grep -q 'monitor while associated' /tmp/wifi.mon2 && wifi_rc=0
	fi
	[ $wifi_rc = 0 ] || cat /tmp/wifi.mon /tmp/wifi.mon2 2>/dev/null
	/bin/custom/wifi disconnect > /dev/null 2>&1
	kill $wifi_pid
	return $wifi_rc
}
t -t wifi wifi_monitor wifi_monitor

# Frame injection (wifi inject deauth): associated to the open network,
# inject a deauthentication as its access point to the broadcast address;
# the launcher (src/wifi_sim.rs) lets the station go and sends it the
# deauthentication, so the daemon's link ends and `status` turns
# disconnected (for one's own network, docs/wifi.md).
wifi_inject() {
	/bin/custom/wifi daemon /dev/net1 &
	wifi_pid=$!
	wifi_rc=1
	for i in 1 2 3 4 5 6 7 8 9 10; do
		/bin/custom/wifi status > /dev/null 2>&1 && break
		sleep 1
	done
	if /bin/custom/wifi connect myos-open > /tmp/wifi.inj 2>&1 &&
		grep -q '^associated 02:00:5e:00:01:01 1 myos-open aid ' /tmp/wifi.inj; then
		/bin/custom/wifi inject deauth 02:00:5e:00:01:01 > /tmp/wifi.inj2 2>&1
		cat /tmp/wifi.inj2
		if grep -q '^injected [1-9][0-9]* deauth$' /tmp/wifi.inj2; then
			for i in 1 2 3 4 5 6 7 8 9 10; do
				[ "$(/bin/custom/wifi status)" = disconnected ] && wifi_rc=0 && break
				sleep 1
			done
		fi
	fi
	[ $wifi_rc = 0 ] || { cat /tmp/wifi.inj; /bin/custom/wifi status; }
	kill $wifi_pid
	return $wifi_rc
}
t -t wifi wifi_inject wifi_inject

# Handshake capture and the offline dictionary attack (wifi capture / wifi
# crack): the launcher puts a WPA2 client's 4-way handshake on the air for
# the myos-wpa2 network (src/wifi_sim.rs); `capture` hears it on channel 6,
# and `crack` recovers the passphrase from a wordlist that holds it and
# reports when a list does not. For one's own network (docs/wifi.md).
wifi_crack() {
	/bin/custom/wifi daemon /dev/net1 &
	wifi_pid=$!
	wifi_rc=1
	for i in 1 2 3 4 5 6 7 8 9 10; do
		/bin/custom/wifi status > /dev/null 2>&1 && break
		sleep 1
	done
	/bin/custom/wifi capture 02:00:5e:00:01:06 12 > /tmp/wifi.hs 2>&1
	printf 'password\nmyos-passphrase\nletmein12\n' > /tmp/wifi.words
	printf 'password\nwrongpass1\nguessguess\n' > /tmp/wifi.words.no
	if grep -q '^eapol2 ' /tmp/wifi.hs &&
		[ "$(/bin/custom/wifi crack /tmp/wifi.hs /tmp/wifi.words)" = 'found myos-passphrase' ] &&
		! /bin/custom/wifi crack /tmp/wifi.hs /tmp/wifi.words.no > /tmp/wifi.no 2>&1 &&
		grep -q '^not found' /tmp/wifi.no; then
		wifi_rc=0
	fi
	[ $wifi_rc = 0 ] || cat /tmp/wifi.hs /tmp/wifi.no 2>/dev/null
	kill $wifi_pid
	return $wifi_rc
}
t -t wifi wifi_crack wifi_crack

# The dictionary attack's rule manglings (wifi crack ... rules): the
# launcher's myos-far handshake cracks to "Letmein1" (src/wifi_sim.rs), a
# dressed-up dictionary word; a plain run of the wordlist ["letmein"]
# misses it (too short to even be a passphrase), and `rules` finds it by
# capitalizing and appending a digit (docs/wifi.md).
wifi_crack_rules() {
	/bin/custom/wifi daemon /dev/net1 &
	wifi_pid=$!
	wifi_rc=1
	for i in 1 2 3 4 5 6 7 8 9 10; do
		/bin/custom/wifi status > /dev/null 2>&1 && break
		sleep 1
	done
	/bin/custom/wifi capture 02:00:5e:00:01:0b 15 > /tmp/wifi.hsr 2>&1
	printf 'letmein\n' > /tmp/wifi.base
	if grep -q '^eapol2 ' /tmp/wifi.hsr &&
		! /bin/custom/wifi crack /tmp/wifi.hsr /tmp/wifi.base > /tmp/wifi.plain 2>&1 &&
		grep -q '^not found' /tmp/wifi.plain &&
		[ "$(/bin/custom/wifi crack /tmp/wifi.hsr /tmp/wifi.base rules)" = 'found Letmein1' ]; then
		wifi_rc=0
	fi
	[ $wifi_rc = 0 ] || cat /tmp/wifi.hsr /tmp/wifi.plain 2>/dev/null
	kill $wifi_pid
	return $wifi_rc
}
t -t wifi wifi_crack_rules wifi_crack_rules

# A power off's SIGTERM: the daemon, associated, takes it in its loop,
# leaves the network and stops the radio (an Intel one's firmware halted,
# docs/wifi.md), then exits by itself with status 0, within the power
# off's 2 seconds; dying of the signal (status 143) leaves the radio
# running.
wifi_term() {
	/bin/custom/wifi daemon /dev/net1 &
	wifi_pid=$!
	for i in 1 2 3 4 5 6 7 8 9 10; do
		/bin/custom/wifi status > /dev/null 2>&1 && break
		sleep 1
	done
	/bin/custom/wifi connect myos-open > /tmp/wifi.term 2>&1
	start=$(date +%s)
	kill -TERM $wifi_pid
	wait $wifi_pid
	wifi_rc=$?
	took=$(($(date +%s) - start))
	echo "connect: $(cat /tmp/wifi.term); exit status $wifi_rc after ${took} s"
	[ $wifi_rc -eq 0 ] && [ $took -le 2 ] && grep -q '^associated ' /tmp/wifi.term
}
t -t wifi wifi_term wifi_term

# The link's data path: associated to SSID (with PASSPHRASE on a WPA2
# network), the daemon holds a virtual NIC (/dev/tap) that netd takes,
# leasing 10.0.8.x from the access point's router (src/wifi_net.rs); a
# ping to the router crosses the link as 802.11 data frames, net0 keeps
# the default route, and the NIC goes with the link at `disconnect`. On
# the WPA2 network every data frame is CCMP's, the router's broadcast
# DHCP answers under the group key, and the access point rekeys the group
# at the station's first frame (a group key handshake). `wifi stats`
# counts the frames that crossed.
wifi_data() {
	/bin/custom/wifi daemon /dev/net1 &
	wifi_pid=$!
	wifi_rc=1
	for i in 1 2 3 4 5 6 7 8 9 10; do
		/bin/custom/wifi status > /dev/null 2>&1 && break
		sleep 1
	done
	leased=0
	if /bin/custom/wifi connect "$@" > /tmp/wifi.err 2>&1; then
		for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
			grep -q '^tap[0-3] 10\.0\.8\.[0-9]* 255\.255\.255\.0 ' /net/ifaddrs && leased=1 && break
			sleep 1
		done
	fi
	pinged=0
	if [ $leased = 1 ]; then
		for i in 1 2 3; do
			/bin/custom/ping 10.0.8.1 > /tmp/wifi.ping 2>&1 && pinged=1 && break
		done
	fi
	# `stats` counts the frames that crossed: netd's frames sent, the
	# access point's data frames heard and delivered. `unacked` is `-`
	# (the simulated radio does not count acknowledgements). `refused`
	# and the rx drops are present but not pinned: a frame netd hands
	# over while the NIC pipe is briefly full is refused (netd resends,
	# so the lease and ping still succeed), and group frames heard before
	# the rekey are undecrypted; both depend on timing.
	/bin/custom/wifi stats > /tmp/wifi.stats 2>&1
	counted=0
	grep -q '^sent [1-9][0-9]* refused [0-9][0-9]* unacked -$' /tmp/wifi.stats &&
		grep -q '^heard [1-9][0-9]* from-ap [1-9][0-9]* data [1-9][0-9]* delivered [1-9][0-9]* undecrypted [0-9][0-9]* unwanted [0-9][0-9]*$' /tmp/wifi.stats &&
		counted=1
	if [ $pinged = 1 ] && [ $counted = 1 ] && ! grep -q 'ip=10\.0\.8\.' /net/ndb &&
		[ "$(/bin/custom/wifi disconnect)" = disconnected ]; then
		for i in 1 2 3 4 5; do
			grep -q '^tap' /net/ifaddrs || { wifi_rc=0; break; }
			sleep 1
		done
	fi
	if [ $wifi_rc != 0 ]; then
		echo "leased $leased pinged $pinged counted $counted"
		cat /tmp/wifi.err /tmp/wifi.ping /tmp/wifi.stats /net/ifaddrs /net/ndb 2>/dev/null
		for c in /dev/tap/*/ctl; do echo "$c:"; cat "$c"; done 2>/dev/null
		ps 2>/dev/null | grep -e netd -e wifi
		/bin/custom/wifi status
	fi
	kill $wifi_pid
	return $wifi_rc
}
t -t wifi,tap wifi_data wifi_data myos-open
t -t wifi,tap wifi_wpa2_data wifi_data myos-wpa2 myos-passphrase

# The radios' firmware files, as wifi-firmware pins them: the AX201's, the
# AX200's, the MT7601U's, the MT7612U's two, the CYW43455's and the
# CYW43438's (firmware, CLM, the Raspberry Pi boards' NVRAM).
WIFI_FIRMWARE='iwlwifi-QuZ-a0-hr-b0-77.ucode iwlwifi-cc-a0-77.ucode mt7601u.bin
mt7662.bin mt7662_rom_patch.bin
cyfmac43455-sdio.bin cyfmac43455-sdio.clm_blob
brcmfmac43455-sdio.raspberrypi,3-model-b-plus.txt brcmfmac43455-sdio.raspberrypi,4-model-b.txt
cyfmac43430-sdio.bin cyfmac43430-sdio.clm_blob brcmfmac43430-sdio.raspberrypi,3-model-b.txt'

# wifi-firmware: a file whose SHA-256 is not the pinned one is refused and
# not kept (a mirror directory with the wrong bytes); `list` says each
# radio's is missing.
wifi_firmware_check() {
	fw=/tmp/fw-check
	rm -rf $fw $fw.mirror
	mkdir -p $fw.mirror/intel/iwlwifi
	echo "not firmware" > $fw.mirror/intel/iwlwifi/iwlwifi-QuZ-a0-hr-b0-77.ucode
	if MYOS_FIRMWARE=$fw WIFI_FIRMWARE_MIRROR=$fw.mirror /bin/custom/wifi-firmware fetch > $fw.out 2>&1; then
		cat $fw.out
		return 1
	fi
	grep -q 'wrong SHA-256' $fw.out && [ -z "$(ls -A $fw)" ] &&
		[ "$(MYOS_FIRMWARE=$fw /bin/custom/wifi-firmware list)" = "$(printf '%s missing\n' $WIFI_FIRMWARE)" ] ||
		{ cat $fw.out; ls -la $fw; return 1; }
}
t -t wifi wifi_firmware_check wifi_firmware_check

# wifi-firmware fetch: the pinned firmware of each radio from
# linux-firmware, its SHA-256 checked; a second fetch keeps them. Then
# once more with kernel.org down (a curl in its place that fails every
# kernel.org URL and serves GitLab's from the files just fetched): every
# file arrives, and kernel.org is asked for the first alone.
wifi_firmware_fetch() {
	fw=/tmp/fw-fetch
	rm -rf $fw $fw.2 $fw.bin
	MYOS_FIRMWARE=$fw /bin/custom/wifi-firmware fetch > $fw.out 2>&1 &&
		[ "$(cat $fw.out)" = "$(printf 'fetched %s\n' $WIFI_FIRMWARE)" ] &&
		[ "$(MYOS_FIRMWARE=$fw /bin/custom/wifi-firmware fetch)" = "$(printf 'have %s\n' $WIFI_FIRMWARE)" ] &&
		[ "$(MYOS_FIRMWARE=$fw /bin/custom/wifi-firmware list)" = "$(printf '%s ok\n' $WIFI_FIRMWARE)" ] ||
		{ cat $fw.out; return 1; }
	mkdir -p $fw.bin
	cat > $fw.bin/curl <<-EOF
	#!/bin/sh
	# curl ... -o OUT URL
	for a; do url=\$a; done
	while [ "\$1" != -o ]; do shift; done
	case \$url in
	*kernel.org*) echo "\$url" >> $fw.asked; exit 28 ;;
	*) cp "$fw/\${url##*/}" "\$2" ;;
	esac
	EOF
	chmod +x $fw.bin/curl
	rm -f $fw.asked
	PATH=$fw.bin:$PATH MYOS_FIRMWARE=$fw.2 /bin/custom/wifi-firmware fetch > $fw.out 2>&1 &&
		[ "$(cat $fw.out)" = "$(printf 'fetched %s\n' $WIFI_FIRMWARE)" ] &&
		[ "$(wc -l < $fw.asked)" -eq 1 ] ||
		{ cat $fw.out $fw.asked; return 1; }
	rm -rf $fw $fw.2 $fw.bin $fw.asked
}
t -t wifi,net wifi_firmware_fetch wifi_firmware_fetch
