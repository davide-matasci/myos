//! `wifi`: the Wi-Fi daemon and its command (issue #495, `docs/wifi.md`).
//!
//! - `wifi daemon [NIC]` drives the radio: an Intel AX201 or AX200 when
//!   `/dev/pci` has one and no NIC is named, else a MediaTek MT7601U or
//!   MT7612U when `/dev/usb` has one, else a Broadcom CYW43455 or CYW43438
//!   (the Raspberry Pi's) when `/dev/sdio` has one (their firmware from
//!   `wifi-firmware fetch`), else the simulated one on NIC (default
//!   `/dev/net1`, the test boots' second NIC, `src/wifi_sim.rs`).
//!   It listens on the unix socket `wifid` for the commands below, one per
//!   connection: a line in, the answer out, then the connection ends.
//! - `wifi scan`: a scan of the radio's channels (2.4 GHz, and 5 GHz on a
//!   dual-band one); prints what answered.
//! - `wifi list`: what the last scan found.
//! - `wifi connect SSID [PASSPHRASE]`: join the network SSID (the
//!   strongest the last scan heard, after a scan when it heard none): an
//!   open one, or a WPA2-PSK one with its passphrase (or the PSK as 64 hex
//!   digits).
//! - `wifi status`: `associated BSSID CHANNEL SSID aid N`, or
//!   `disconnected`.
//! - `wifi stats`: the link's frame counts (docs/wifi.md), where its
//!   frames stop when netd gets no answer.
//! - `wifi disconnect`: leave the network.
//! - `wifi monitor [SECONDS]`: capture on one's own network (`airodump`'s
//!   way), refused while associated: the radio's filter relaxed
//!   (`Radio::monitor`), the channels hopped, the networks and the
//!   stations heard printed. A SoftMAC radio only.
//! - `wifi inject deauth BSSID [STATION] [COUNT]`: send COUNT (default 1)
//!   deauthentication frames as access point BSSID to STATION (default
//!   broadcast). For one's own network: deauthentication is disruptive
//!   and transmission is regulated.
//! - `wifi capture BSSID [SECONDS]`: monitor the channels and print a
//!   WPA2 4-way handshake heard for BSSID (a client joining it, which
//!   `inject deauth` can force), for `crack` to read. A SoftMAC radio.
//! - `wifi crack CAPTURE WORDLIST [rules]`: try each passphrase in
//!   WORDLIST against a handshake `capture` wrote, to tell whether a
//!   network's passphrase is a weak, guessable one; `rules` also tries
//!   common manglings of each word (capitalization, leet, an appended
//!   number). Offline, no radio; for one's own network (`docs/wifi.md`,
//!   "Monitor and injection").
//!
//! While associated, the link is a virtual NIC of `/dev/tap` for netd
//! (`tapN` in `/net/ifaddrs`, its address from the network's DHCP): the
//! daemon carries its Ethernet frames as 802.11 data frames, encrypted
//! with CCMP on a WPA2 network; a FullMAC radio (Broadcom's) does that
//! itself and takes the Ethernet frames.
//!
//! A network is one line: `BSSID CHANNEL RSSI SECURITY SSID`, the strongest
//! first (`02:00:5e:00:01:01 1 -40 open myos-open`); bytes of the SSID
//! outside printable ASCII are written `\xHH`.

#![no_std]
#![deny(unsafe_op_in_unsafe_fn)]
#![no_main]

extern crate alloc;

mod broadcom;
mod devs;
mod frame;
mod intel;
mod mediatek;
mod mlme;
mod pci;
mod radio;
mod rsn;
mod sdio;
mod tap;
mod unix;
mod usb;

use alloc::boxed::Box;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use frame::{Bss, Security};
use mlme::{Link, Refused};
use myos_user::{exit_code, heap_init, monotonic_ns, poll, write, Heap, PollFd, POLLIN};
use radio::{FullMac, Radio, Seen, Sim};
use tap::Tap;
use unix::Conv;

#[global_allocator]
static GLOBAL: Heap = Heap;

myos_user::x86_start!(main);

#[cfg(any(target_arch = "aarch64", target_arch = "riscv64"))]
#[unsafe(no_mangle)]
pub extern "C" fn _start(argc: usize, argv: *const usize) -> ! {
    unsafe { myos_user::args::init_from_regs(argc, argv) };
    main()
}

/// How long a scan listens on each channel after its probe request, in
/// ms: beacons come every 100 TU (102.4 ms), so one is heard too.
const DWELL_MS: u64 = 120;
/// How often a FullMAC radio without an interrupt line is looked at, ms.
const LOOK_MS: i32 = 20;

/// Whether 5 GHz channel `ch` is one where radar has precedence (DFS,
/// UNII-2A and -2C): a station only listens there until it hears an
/// access point.
fn radar(ch: u8) -> bool {
    (52..=144).contains(&ch)
}

fn usage() -> ! {
    write(b"usage: wifi daemon [NIC] | wifi scan | list | connect SSID [PASSPHRASE] | status | stats | disconnect\n");
    write(b"       wifi monitor [SECONDS] | wifi inject deauth BSSID [STATION] [COUNT]\n");
    write(b"       wifi capture BSSID [SECONDS] | wifi crack CAPTURE WORDLIST [rules]\n");
    exit_code(2);
}

fn main() -> ! {
    heap_init();
    match myos_user::args::arg(1) {
        Some(b"daemon") => daemon(myos_user::args::arg(2)),
        // `crack` is offline: it needs no radio, so it runs here, not in
        // the daemon (where it would block the loop for a long wordlist).
        Some(b"crack") => crack(),
        Some(
            b"scan" | b"list" | b"connect" | b"status" | b"stats" | b"disconnect" | b"monitor" | b"inject"
            | b"capture",
        ) => client(),
        _ => usage(),
    }
}

/// The radio found: one the daemon scans and joins with, or one whose
/// firmware does.
enum Found {
    Soft(Box<dyn Radio>),
    Full(Box<dyn FullMac>),
}

/// The radio: NIC's simulated one when named, else an Intel one when
/// there is one, else a MediaTek one, else a Broadcom one, else the
/// simulated one on `/dev/net1`.
fn open_radio(nic: Option<&[u8]>) -> Option<Found> {
    if nic.is_none()
        && let Some((dir, chip)) = intel::find()
    {
        return match intel::Intel::open(&dir, chip) {
            Ok(r) => Some(Found::Soft(Box::new(r))),
            Err(f) => {
                write(&intel::why(chip, &f));
                None
            }
        };
    }
    if nic.is_none()
        && let Some((dir, chip)) = mediatek::find()
    {
        return match mediatek::Mediatek::open(&dir, chip) {
            Ok(r) => Some(Found::Soft(Box::new(r))),
            Err(f) => {
                write(&mediatek::why(chip, &f));
                None
            }
        };
    }
    if nic.is_none()
        && let Some((dir, chip)) = broadcom::find_radio()
    {
        return match broadcom::Broadcom::open(&dir, chip) {
            Ok(r) => Some(Found::Full(Box::new(r))),
            Err(f) => {
                write(&broadcom::why(chip, &f));
                None
            }
        };
    }
    Some(Found::Soft(Box::new(Sim::open(nic.unwrap_or(b"/dev/net1"))?)))
}

fn daemon(nic: Option<&[u8]>) -> ! {
    let Some(owner) = unix::current_uid() else {
        write(b"wifi: no security context\n");
        exit_code(1);
    };
    // SIGTERM (a power off's, a reboot's) waits for the loop, which stops
    // the radio before the daemon ends (Radio::stop).
    let term = myos_user::signal_fd(&[myos_user::SIGTERM]);
    let Some(radio) = open_radio(nic) else {
        write(b"wifi: no radio\n");
        exit_code(1);
    };
    let mut cmd = Vec::from(b"announce " as &[u8]);
    cmd.extend_from_slice(unix::NAME);
    let Some(listener) = Conv::new(&cmd) else {
        write(b"wifi: the socket wifid is taken\n");
        exit_code(1);
    };
    match radio {
        Found::Soft(mut r) => daemon_softmac(&mut *r, listener, term, owner),
        Found::Full(mut r) => daemon_fullmac(&mut *r, listener, term, owner),
    }
}

/// A command's line and `connect`'s passphrase line, read from `conn`.
fn command(conn: &Conv) -> (Vec<u8>, Vec<u8>, Vec<u8>) {
    let mut buf = [0u8; 192];
    let n = conn.read(&mut buf, 2000);
    let (line, passphrase) = match buf[..n].iter().position(|&c| c == b'\n') {
        Some(i) => (buf[..i].trim_ascii(), buf[i + 1..n].strip_suffix(b"\n").unwrap_or(&buf[i + 1..n])),
        None => (buf[..n].trim_ascii(), &[][..]),
    };
    let (cmd, arg) = match line.iter().position(|&c| c == b' ') {
        Some(i) => (&line[..i], line[i + 1..].trim_ascii()),
        None => (line, &[][..]),
    };
    (cmd.to_vec(), arg.to_vec(), passphrase.to_vec())
}

/// Commands that operate the radio or change the shared link. Read-only
/// state remains available to every user with access to `/net`.
fn needs_owner(cmd: &[u8]) -> bool {
    matches!(
        cmd,
        b"scan" | b"connect" | b"disconnect" | b"monitor" | b"inject" | b"capture"
    )
}

/// The link's NIC follows the link: opened when a link comes, closed
/// when it goes.
fn keep_tap(tap: &mut Option<Tap>, linked: bool, mac: [u8; 6]) {
    match (linked, tap.is_some()) {
        (true, false) => {
            *tap = Tap::open(mac);
            if tap.is_none() {
                write(b"wifi: no virtual NIC for the link (/dev/tap)\n");
            }
        }
        (false, true) => tap.take().unwrap().close(),
        _ => {}
    }
}

/// Whether `term`, the daemon's SIGTERM fd, polled readable: the
/// signal taken.
fn terminated(term: Option<usize>, fds: &[PollFd]) -> bool {
    let Some(t) = term else {
        return false;
    };
    if !fds.iter().any(|p| p.fd == t as i32 && p.revents & POLLIN != 0) {
        return false;
    }
    let mut info = [0u8; 16];
    myos_user::read(t, &mut info);
    true
}

/// The poll entry of the daemon's SIGTERM fd, when it has one.
fn term_poll(term: Option<usize>, fds: &mut Vec<PollFd>) {
    if let Some(t) = term {
        fds.push(PollFd { fd: t as i32, events: POLLIN, revents: 0 });
    }
}

/// The daemon on a radio it scans and joins with.
fn daemon_softmac(radio: &mut dyn Radio, listener: Conv, term: Option<usize>, owner: u32) -> ! {
    let mut seen: Vec<Seen> = Vec::new();
    let mut link: Option<Link> = None;
    // The link's NIC, there while `link` is.
    let mut tap: Option<Tap> = None;
    let mut frame = [0u8; 2048];
    let mut tick = monotonic_ns();
    loop {
        let mut fds = Vec::from([
            PollFd { fd: listener.data as i32, events: POLLIN, revents: 0 },
            PollFd { fd: radio.fd() as i32, events: POLLIN, revents: 0 },
        ]);
        if let Some(t) = &tap {
            fds.push(PollFd { fd: t.fd() as i32, events: POLLIN, revents: 0 });
        }
        term_poll(term, &mut fds);
        // A link wakes the loop every second for the radio's tick.
        let wait = if radio.pending() {
            0
        } else if link.is_some() {
            1000
        } else {
            -1
        };
        poll(&mut fds, wait);
        if terminated(term, &fds) {
            if let Some(l) = link.take() {
                mlme::leave(radio, &l);
            }
            radio.stop();
            exit_code(0);
        }
        if link.is_some() && monotonic_ns() >= tick + 1_000_000_000 {
            tick = monotonic_ns();
            radio.tick();
        }
        // What the radio hears between commands: data for the link's NIC
        // (decrypted first on a WPA2 network, where the access point may
        // also start a group key handshake); the access point letting the
        // station go ends the link.
        while let Some(rx) = radio.recv(&mut frame) {
            let Some(l) = link.as_mut() else {
                continue;
            };
            let f = &frame[..rx.len];
            l.counts.heard += 1;
            if mlme::ends(radio, l, f) {
                link = None;
                radio.left();
                continue;
            }
            let (me, bssid) = (radio.mac(), l.bss.bssid);
            // A block ack session the access point offers: declined.
            if let Some((frame::ACTION, body)) = frame::from_ap(f, me, bssid) {
                if let Some(answer) = frame::addba_declined(me, bssid, body) {
                    radio.send(&answer);
                }
                continue;
            }
            let c = &mut l.counts;
            if !frame::sent_by(f, bssid) {
                continue;
            }
            c.from_ap += 1;
            if !frame::carries_data(f) {
                continue;
            }
            c.data += 1;
            let clear;
            let f = match l.rsn.as_mut() {
                Some(r) => match r.open(f) {
                    Some(c) => {
                        clear = c;
                        &clear[..]
                    }
                    None => {
                        l.counts.undecrypted += 1;
                        continue;
                    }
                },
                None => f,
            };
            if let (Some(r), Some(pdu)) = (l.rsn.as_mut(), rsn::eapol_of(f, me, bssid)) {
                r.eapol(radio, bssid, &pdu);
            } else if let Some(eth) = frame::data_from_ds(f, me, bssid) {
                if let Some(t) = &tap {
                    t.send(&eth);
                    l.counts.delivered += 1;
                }
            } else {
                l.counts.unwanted += 1;
            }
        }
        // What netd sends on the link.
        if let (Some(t), Some(l)) = (&tap, &mut link) {
            while let Some(n) = t.recv(&mut frame) {
                let Some(f) = frame::data_to_ds(radio.mac(), l.bss.bssid, &frame[..n], l.qos) else {
                    continue;
                };
                let f = match l.rsn.as_mut() {
                    Some(r) => r.seal(&f),
                    None => Some(f),
                };
                if f.is_some_and(|f| radio.send(&f)) {
                    l.counts.sent += 1;
                } else {
                    l.counts.refused += 1;
                }
            }
        }
        while let Some(conn) = listener.accept() {
            let peer = conn.peer_uid();
            let (cmd, arg, passphrase) = command(&conn);
            if needs_owner(&cmd) && peer != Some(owner) {
                conn.write(&error(b"permission denied"));
                conn.close();
                continue;
            }
            // Another network, or none: netd lets go of the old link's
            // NIC (and its lease) first.
            if matches!(&cmd[..], b"connect" | b"disconnect") {
                if let Some(t) = tap.take() {
                    t.close();
                }
            }
            let reply = match &cmd[..] {
                b"scan" => {
                    seen = scan(radio);
                    listing(&seen)
                }
                b"list" => listing(&seen),
                b"connect" => connect(radio, &mut seen, &mut link, &arg, &passphrase),
                b"monitor" => monitor(radio, link.is_some(), &arg),
                b"inject" => inject(radio, &arg),
                b"capture" => capture(radio, link.is_some(), &arg),
                b"status" => status(link.as_ref().map(|l| (&l.bss, l.aid))),
                b"stats" => stats(link.as_ref(), radio.unacked()),
                b"disconnect" => {
                    if let Some(l) = link.take() {
                        mlme::leave(radio, &l);
                    }
                    status(None)
                }
                _ => Vec::from(b"error: unknown command\n" as &[u8]),
            };
            conn.write(&reply);
            conn.close();
            // A scan leaves the radio on the last channel.
            if let Some(l) = &link {
                radio.set_channel(l.bss.channel);
            }
        }
        keep_tap(&mut tap, link.is_some(), radio.mac());
    }
}

/// The daemon on a radio whose firmware scans, joins and encrypts: the
/// link's Ethernet frames go between it and the NIC as they are.
fn daemon_fullmac(radio: &mut dyn FullMac, listener: Conv, term: Option<usize>, owner: u32) -> ! {
    let mut seen: Vec<Seen> = Vec::new();
    let mut link: Option<Bss> = None;
    let mut tap: Option<Tap> = None;
    let mut frame = [0u8; 2048];
    loop {
        let mut fds = Vec::from([PollFd { fd: listener.data as i32, events: POLLIN, revents: 0 }]);
        if let Some(fd) = radio.fd() {
            fds.push(PollFd { fd: fd as i32, events: POLLIN, revents: 0 });
        }
        if let Some(t) = &tap {
            fds.push(PollFd { fd: t.fd() as i32, events: POLLIN, revents: 0 });
        }
        term_poll(term, &mut fds);
        poll(&mut fds, if radio.pending() { 0 } else if radio.fd().is_some() { -1 } else { LOOK_MS });
        if terminated(term, &fds) {
            if link.take().is_some() {
                radio.leave();
            }
            radio.stop();
            exit_code(0);
        }
        radio.service();
        // The access point letting the station go ends the link.
        if link.is_some() && !radio.up() {
            link = None;
        }
        while let Some(eth) = radio.recv() {
            if let (Some(_), Some(t)) = (&link, &tap) {
                t.send(&eth);
            }
        }
        if let (Some(t), Some(_)) = (&tap, &link) {
            while let Some(n) = t.recv(&mut frame) {
                radio.send(&frame[..n]);
            }
        }
        while let Some(conn) = listener.accept() {
            let peer = conn.peer_uid();
            let (cmd, arg, passphrase) = command(&conn);
            if needs_owner(&cmd) && peer != Some(owner) {
                conn.write(&error(b"permission denied"));
                conn.close();
                continue;
            }
            if matches!(&cmd[..], b"connect" | b"disconnect") {
                if let Some(t) = tap.take() {
                    t.close();
                }
            }
            let reply = match &cmd[..] {
                b"scan" => match radio.scan() {
                    Ok(s) => {
                        seen = s;
                        listing(&seen)
                    }
                    Err(why) => error(why.as_bytes()),
                },
                b"list" => listing(&seen),
                b"connect" => connect_fullmac(radio, &mut seen, &mut link, &arg, &passphrase),
                // Monitor, injection and capture want a radio the daemon
                // drives frame by frame; a FullMAC radio's firmware does not.
                b"monitor" | b"inject" | b"capture" => {
                    error(b"a radio whose firmware keeps the link does not do monitor mode, injection or capture")
                }
                // The firmware keeps the association: no aid to show.
                b"status" => status(link.as_ref().map(|b| (b, 0))),
                b"stats" => error(b"the radio's firmware carries the frames: no counts"),
                b"disconnect" => {
                    if link.take().is_some() {
                        radio.leave();
                    }
                    status(None)
                }
                _ => Vec::from(b"error: unknown command\n" as &[u8]),
            };
            conn.write(&reply);
            conn.close();
        }
        keep_tap(&mut tap, link.is_some(), radio.mac());
    }
}

/// An `error: WHY` line.
fn error(why: &[u8]) -> Vec<u8> {
    let mut e = Vec::from(b"error: " as &[u8]);
    e.extend_from_slice(why);
    e.push(b'\n');
    e
}

/// The strongest network `ssid` in `seen` (the strongest first), or the
/// error that there is none.
fn pick(seen: &[Seen], ssid: &[u8]) -> Result<Bss, Vec<u8>> {
    seen.iter().find(|s| s.bss.ssid == ssid).map(|s| s.bss.clone()).ok_or_else(|| {
        let mut e = Vec::from(b"no network " as &[u8]);
        ssid_text(&mut e, ssid);
        error(&e)
    })
}

/// The pairwise master key for `bss` from `passphrase`: none on an open
/// network; the error when the network needs one the user did not give,
/// gave wrongly formed, or is secured another way.
fn pmk_for(bss: &Bss, passphrase: &[u8]) -> Result<Option<[u8; 32]>, Vec<u8>> {
    let mut e = Vec::new();
    match bss.security {
        Security::Open => Ok(None),
        Security::Wpa2Psk if passphrase.is_empty() => {
            ssid_text(&mut e, &bss.ssid);
            e.extend_from_slice(b" is wpa2-psk: connect SSID PASSPHRASE");
            Err(error(&e))
        }
        Security::Wpa2Psk => match wpa::psk(passphrase, &bss.ssid) {
            Some(pmk) => Ok(Some(pmk)),
            None => Err(error(b"a passphrase is 8 to 63 printable ASCII characters, or 64 hex digits")),
        },
        _ => {
            ssid_text(&mut e, &bss.ssid);
            e.extend_from_slice(b" is ");
            e.extend_from_slice(bss.security.name());
            e.extend_from_slice(b": only open and wpa2-psk networks so far");
            Err(error(&e))
        }
    }
}

/// `connect SSID [PASSPHRASE]`: leave the current network, then join the
/// strongest SSID heard (scanning first when the last scan did not hear
/// it); a WPA2-PSK one with its passphrase.
fn connect(
    radio: &mut dyn Radio,
    seen: &mut Vec<Seen>,
    link: &mut Option<Link>,
    ssid: &[u8],
    passphrase: &[u8],
) -> Vec<u8> {
    if ssid.is_empty() {
        return error(b"connect SSID");
    }
    if let Some(l) = link.take() {
        mlme::leave(radio, &l);
    }
    if !seen.iter().any(|s| s.bss.ssid == ssid) {
        *seen = scan(radio);
    }
    let bss = match pick(seen, ssid) {
        Ok(bss) => bss,
        Err(e) => return e,
    };
    let pmk = match pmk_for(&bss, passphrase) {
        Ok(pmk) => pmk,
        Err(e) => return e,
    };
    let rsn = if pmk.is_some() { &wpa::RSN_PSK_CCMP[..] } else { &[][..] };
    let joined = mlme::join(radio, bss, rsn).and_then(|mut l| {
        if let Some(pmk) = pmk {
            match rsn::handshake(radio, &l.bss, pmk) {
                Ok(r) => l.rsn = Some(r),
                Err(why) => {
                    mlme::leave(radio, &l);
                    return Err(why);
                }
            }
        }
        Ok(l)
    });
    let mut e = Vec::from(b"error: " as &[u8]);
    match joined {
        Ok(l) => {
            *link = Some(l);
            return status(link.as_ref().map(|l| (&l.bss, l.aid)));
        }
        Err(Refused::Silent(step)) => {
            e.extend_from_slice(b"no answer to the ");
            e.extend_from_slice(step);
            e.extend_from_slice(b" request\n");
        }
        Err(Refused::Status(step, code)) => {
            e.extend_from_slice(step);
            e.extend_from_slice(b" refused, status ");
            dec(&mut e, i64::from(code));
            e.push(b'\n');
        }
        Err(Refused::Handshake(why)) => {
            e.extend_from_slice(b"4-way handshake: ");
            e.extend_from_slice(why);
            e.push(b'\n');
        }
        Err(Refused::Radio(step)) => {
            e.extend_from_slice(b"the radio failed to set up the ");
            e.extend_from_slice(step);
            e.push(b'\n');
        }
    }
    e
}

/// `connect` on a FullMAC radio: the firmware joins (and, given the
/// pairwise master key, runs the 4-way handshake).
fn connect_fullmac(
    radio: &mut dyn FullMac,
    seen: &mut Vec<Seen>,
    link: &mut Option<Bss>,
    ssid: &[u8],
    passphrase: &[u8],
) -> Vec<u8> {
    if ssid.is_empty() {
        return error(b"connect SSID");
    }
    if link.take().is_some() {
        radio.leave();
    }
    if !seen.iter().any(|s| s.bss.ssid == ssid) {
        match radio.scan() {
            Ok(s) => *seen = s,
            Err(why) => return error(why.as_bytes()),
        }
    }
    let bss = match pick(seen, ssid) {
        Ok(bss) => bss,
        Err(e) => return e,
    };
    let pmk = match pmk_for(&bss, passphrase) {
        Ok(pmk) => pmk,
        Err(e) => return e,
    };
    match radio.join(&bss, pmk.as_ref()) {
        Ok(()) => {
            *link = Some(bss);
            status(link.as_ref().map(|b| (b, 0)))
        }
        Err(why) => error(why.as_bytes()),
    }
}

/// The link's frame counts (`wifi stats`, docs/wifi.md): two lines,
/// what netd sent and what the radio heard; `disconnected` without a
/// link. `unacked` is `-` on a radio that does not count it.
fn stats(link: Option<&Link>, unacked: Option<u32>) -> Vec<u8> {
    let Some(l) = link else {
        return Vec::from(b"disconnected\n" as &[u8]);
    };
    let c = &l.counts;
    let unacked = unacked.map_or(String::from("-"), |u| format!("{}", u.wrapping_sub(c.unacked_from)));
    format!(
        "sent {} refused {} unacked {unacked}\nheard {} from-ap {} data {} delivered {} undecrypted {} unwanted {}\n",
        c.sent, c.refused, c.heard, c.from_ap, c.data, c.delivered, c.undecrypted, c.unwanted
    )
    .into_bytes()
}

/// `associated BSSID CHANNEL SSID aid N`, or `disconnected`.
fn status(link: Option<(&Bss, u16)>) -> Vec<u8> {
    let Some((bss, aid)) = link else {
        return Vec::from(b"disconnected\n" as &[u8]);
    };
    let mut out = Vec::from(b"associated " as &[u8]);
    mac_text(&mut out, bss.bssid);
    out.push(b' ');
    dec(&mut out, i64::from(bss.channel));
    out.push(b' ');
    ssid_text(&mut out, &bss.ssid);
    out.extend_from_slice(b" aid ");
    dec(&mut out, i64::from(aid));
    out.push(b'\n');
    out
}

/// Visit every channel of the radio: a wildcard probe request (none on a
/// radar channel), then whatever beacons and probe responses are heard
/// for [`DWELL_MS`]; or the radio's own scan.
fn scan(radio: &mut dyn Radio) -> Vec<Seen> {
    let mut seen: Vec<Seen> = Vec::new();
    if let Some(heard) = radio.scan() {
        for h in heard {
            if let Some(bss) = frame::parse_bss(&h.frame, h.channel) {
                hear(&mut seen, bss, h.rssi);
            }
        }
        seen.sort_by(|a, b| b.rssi.cmp(&a.rssi));
        return seen;
    }
    let mut buf = [0u8; 2048];
    for ch in radio.channels() {
        radio.set_channel(ch);
        if !radar(ch) {
            radio.send(&frame::probe_request(radio.mac(), ch));
        }
        let end = monotonic_ns() + DWELL_MS * 1_000_000;
        loop {
            while let Some(rx) = radio.recv(&mut buf) {
                if let Some(bss) = frame::parse_bss(&buf[..rx.len], rx.channel) {
                    hear(&mut seen, bss, rx.rssi);
                }
            }
            let left = end.saturating_sub(monotonic_ns());
            if left == 0 {
                break;
            }
            let mut fds = [PollFd { fd: radio.fd() as i32, events: POLLIN, revents: 0 }];
            poll(&mut fds, (left / 1_000_000).max(1) as i32);
        }
    }
    seen.sort_by(|a, b| b.rssi.cmp(&a.rssi));
    seen
}

/// A network heard, at its strongest.
fn hear(seen: &mut Vec<Seen>, bss: Bss, rssi: i8) {
    match seen.iter_mut().find(|s| s.bss.bssid == bss.bssid) {
        Some(s) => s.rssi = s.rssi.max(rssi),
        None => seen.push(Seen { bss, rssi }),
    }
}

/// How long `monitor` dwells on each channel, ms.
const MONITOR_DWELL_MS: u64 = 250;
/// The longest a `monitor` capture runs, s: the client waits 30 s for the
/// answer, so a longer one would never come back.
const MONITOR_MAX_S: u32 = 25;

/// A station a monitor heard, and the access point it talked to.
struct Station {
    sta: [u8; 6],
    bssid: [u8; 6],
    channel: u8,
}

/// `monitor [SECONDS]`: refused while associated (it hops channels and
/// relaxes the receive filter, which would break the link); else the
/// radio's filter relaxed ([`Radio::monitor`]), the channels hopped for
/// SECONDS (one pass when none is given), and the networks heard listed
/// as `scan`'s are, then a `station STATION BSSID CHANNEL` line each.
fn monitor(radio: &mut dyn Radio, associated: bool, arg: &[u8]) -> Vec<u8> {
    if associated {
        return error(b"monitor while associated: disconnect first");
    }
    let seconds = match arg.trim_ascii() {
        b"" => None,
        s => match parse_u32(s) {
            Some(s) => Some(s),
            None => return error(b"monitor [SECONDS]"),
        },
    };
    if !radio.monitor(true) {
        return error(b"the radio does not do monitor mode");
    }
    let channels = radio.channels();
    let total_ns = match seconds {
        Some(s) if s > 0 => u64::from(s.min(MONITOR_MAX_S)) * 1_000_000_000,
        _ => channels.len() as u64 * MONITOR_DWELL_MS * 1_000_000,
    };
    let end = monotonic_ns() + total_ns;
    let mut aps: Vec<Seen> = Vec::new();
    let mut stations: Vec<Station> = Vec::new();
    let mut buf = [0u8; 2048];
    let mut i = 0usize;
    while monotonic_ns() < end {
        let ch = channels[i % channels.len()];
        i += 1;
        radio.set_channel(ch);
        // A wildcard probe (none on a radar channel) draws out the probe
        // responses; beacons and other stations' frames come on their own.
        if !radar(ch) {
            radio.send(&frame::probe_request(radio.mac(), ch));
        }
        let dwell_end = (monotonic_ns() + MONITOR_DWELL_MS * 1_000_000).min(end);
        loop {
            while let Some(rx) = radio.recv(&mut buf) {
                let f = &buf[..rx.len];
                if let Some(bss) = frame::parse_bss(f, rx.channel) {
                    hear(&mut aps, bss, rx.rssi);
                } else if let Some((sta, bssid)) = frame::station(f) {
                    if !stations.iter().any(|s| s.sta == sta && s.bssid == bssid) {
                        stations.push(Station { sta, bssid, channel: rx.channel });
                    }
                }
            }
            let left = dwell_end.saturating_sub(monotonic_ns());
            if left == 0 {
                break;
            }
            let mut fds = [PollFd { fd: radio.fd() as i32, events: POLLIN, revents: 0 }];
            poll(&mut fds, (left / 1_000_000).max(1) as i32);
        }
    }
    radio.monitor(false);
    aps.sort_by(|a, b| b.rssi.cmp(&a.rssi));
    let mut out = listing(&aps);
    for s in &stations {
        out.extend_from_slice(b"station ");
        mac_text(&mut out, s.sta);
        out.push(b' ');
        mac_text(&mut out, s.bssid);
        out.push(b' ');
        dec(&mut out, i64::from(s.channel));
        out.push(b'\n');
    }
    out
}

/// `inject deauth BSSID [STATION] [COUNT]`: COUNT (default 1)
/// deauthentication frames as access point BSSID to STATION (default
/// broadcast), on the tuned channel. Only `deauth` for now.
fn inject(radio: &mut dyn Radio, arg: &[u8]) -> Vec<u8> {
    let usage = b"inject deauth BSSID [STATION] [COUNT]" as &[u8];
    let mut it = arg.split(|&c| c == b' ').filter(|t| !t.is_empty());
    if it.next() != Some(b"deauth") {
        return error(usage);
    }
    let Some(bssid) = it.next().and_then(parse_mac) else {
        return error(usage);
    };
    // STATION (a MAC) and COUNT (a number) are optional and told apart by
    // shape.
    let (mut station, mut count) = (frame::BROADCAST, 1u32);
    for tok in it {
        if let Some(m) = parse_mac(tok) {
            station = m;
        } else if let Some(n) = parse_u32(tok) {
            count = n;
        } else {
            return error(usage);
        }
    }
    let f = frame::deauth_from_ap(station, bssid, frame::REASON_NOT_ASSOCIATED);
    let mut sent = 0u32;
    for _ in 0..count {
        if radio.send(&f) {
            sent += 1;
        }
    }
    let mut out = Vec::from(b"injected " as &[u8]);
    dec(&mut out, i64::from(sent));
    out.extend_from_slice(b" deauth\n");
    out
}

/// The longest a `capture` listens, s (the client waits 30 s).
const CAPTURE_MAX_S: u32 = 25;

/// A WPA2 4-way handshake being gathered for one station: the ANonce from
/// message 1, and message 2 whole (its SNonce and MIC), which together
/// crack to the passphrase.
struct Handshake {
    sta: [u8; 6],
    anonce: Option<[u8; 32]>,
    m2: Option<Vec<u8>>,
}

/// `capture BSSID [SECONDS]`: refused while associated (it hops channels);
/// else monitor mode on, the channels hopped until a WPA2 4-way handshake
/// for BSSID is heard (message 1's ANonce and message 2) or SECONDS pass
/// (default a channel pass, at most 25 s), then the handshake printed for
/// [`crack`] to read. A client joining the network makes the handshake;
/// `inject deauth` can force one by knocking a client off.
fn capture(radio: &mut dyn Radio, associated: bool, arg: &[u8]) -> Vec<u8> {
    if associated {
        return error(b"capture while associated: disconnect first");
    }
    let mut it = arg.split(|&c| c == b' ').filter(|t| !t.is_empty());
    let Some(bssid) = it.next().and_then(parse_mac) else {
        return error(b"capture BSSID [SECONDS]");
    };
    let seconds = match it.next() {
        None => None,
        Some(s) => match parse_u32(s) {
            Some(s) => Some(s),
            None => return error(b"capture BSSID [SECONDS]"),
        },
    };
    if !radio.monitor(true) {
        return error(b"the radio does not do monitor mode");
    }
    let channels = radio.channels();
    let total_ns = match seconds {
        Some(s) if s > 0 => u64::from(s.min(CAPTURE_MAX_S)) * 1_000_000_000,
        _ => channels.len() as u64 * MONITOR_DWELL_MS * 1_000_000,
    };
    let end = monotonic_ns() + total_ns;
    let mut shakes: Vec<Handshake> = Vec::new();
    let mut ssid: Option<Vec<u8>> = None;
    let mut done: Option<usize> = None;
    let mut buf = [0u8; 2048];
    let mut i = 0usize;
    'hop: while done.is_none() && monotonic_ns() < end {
        let ch = channels[i % channels.len()];
        i += 1;
        radio.set_channel(ch);
        if !radar(ch) {
            radio.send(&frame::probe_request(radio.mac(), ch));
        }
        let dwell_end = (monotonic_ns() + MONITOR_DWELL_MS * 1_000_000).min(end);
        loop {
            while let Some(rx) = radio.recv(&mut buf) {
                let f = &buf[..rx.len];
                if ssid.is_none()
                    && let Some(bss) = frame::parse_bss(f, rx.channel)
                    && bss.bssid == bssid
                {
                    ssid = Some(bss.ssid);
                }
                if let Some((from_ap, b, sta, eapol)) = frame::eapol_capture(f)
                    && b == bssid
                    && let Some(key) = wpa::eapol::parse(eapol)
                {
                    note_handshake(&mut shakes, from_ap, sta, eapol, &key);
                    if let Some(n) = shakes.iter().position(|h| h.anonce.is_some() && h.m2.is_some()) {
                        done = Some(n);
                        break 'hop;
                    }
                }
            }
            let left = dwell_end.saturating_sub(monotonic_ns());
            if left == 0 {
                break;
            }
            let mut fds = [PollFd { fd: radio.fd() as i32, events: POLLIN, revents: 0 }];
            poll(&mut fds, (left / 1_000_000).max(1) as i32);
        }
    }
    radio.monitor(false);
    let Some(h) = done.map(|n| &shakes[n]) else {
        return Vec::from(b"no handshake\n" as &[u8]);
    };
    let (Some(anonce), Some(m2)) = (&h.anonce, &h.m2) else {
        return Vec::from(b"no handshake\n" as &[u8]);
    };
    // A capture `crack` reads: the SSID (the PBKDF2 salt), the two MAC
    // addresses, the ANonce and message 2 whole (its SNonce and MIC).
    // Binary fields are hex; the SSID may hold any bytes.
    let mut out = Vec::new();
    out.extend_from_slice(b"ssid ");
    hexs(&mut out, ssid.as_deref().unwrap_or(&[]));
    out.extend_from_slice(b"\nap ");
    mac_text(&mut out, bssid);
    out.extend_from_slice(b"\nsta ");
    mac_text(&mut out, h.sta);
    out.extend_from_slice(b"\nanonce ");
    hexs(&mut out, anonce);
    out.extend_from_slice(b"\neapol2 ");
    hexs(&mut out, m2);
    out.push(b'\n');
    out
}

/// Record message 1 (from the access point: its ANonce) or message 2
/// (from the station: its SNonce and MIC) of station `sta`'s handshake.
fn note_handshake(shakes: &mut Vec<Handshake>, from_ap: bool, sta: [u8; 6], eapol: &[u8], key: &wpa::eapol::Key<'_>) {
    use wpa::eapol::{INFO_ACK, INFO_INSTALL, INFO_MIC, INFO_PAIRWISE, INFO_SECURE};
    // Message 1: pairwise, the access point asks (ACK), no MIC. Message 2:
    // pairwise, the station answers with a MIC, not yet installing or secure.
    let is_m1 = from_ap && key.info & (INFO_PAIRWISE | INFO_ACK | INFO_MIC) == INFO_PAIRWISE | INFO_ACK;
    let is_m2 = !from_ap && key.info & (INFO_PAIRWISE | INFO_MIC | INFO_INSTALL | INFO_SECURE) == INFO_PAIRWISE | INFO_MIC;
    if !is_m1 && !is_m2 {
        return;
    }
    if shakes.iter().all(|h| h.sta != sta) {
        if shakes.len() >= 16 {
            return;
        }
        shakes.push(Handshake { sta, anonce: None, m2: None });
    }
    let h = shakes.iter_mut().find(|h| h.sta == sta).unwrap();
    if is_m1 {
        h.anonce = Some(*key.nonce);
    } else {
        h.m2 = Some(eapol.to_vec());
    }
}

/// `crack CAPTURE WORDLIST`: PBKDF2 each passphrase in WORDLIST against the
/// handshake [`capture`] wrote to the file CAPTURE, printing the one whose
/// MIC matches (the network's passphrase), or that none did. Offline.
fn crack() -> ! {
    let (Some(cap_path), Some(words_path)) = (myos_user::args::arg(2), myos_user::args::arg(3)) else {
        write(b"usage: wifi crack CAPTURE WORDLIST [rules]\n");
        exit_code(2);
    };
    // `rules`: also try common manglings of each word (what a cracker's
    // rules do), so a self-test catches "letmein" -> "Letmein1".
    let rules = match myos_user::args::arg(4) {
        None | Some(b"rules") => myos_user::args::arg(4).is_some(),
        Some(_) => {
            write(b"usage: wifi crack CAPTURE WORDLIST [rules]\n");
            exit_code(2);
        }
    };
    let Some(cap) = read_file(cap_path) else {
        write(b"wifi: cannot read the capture file\n");
        exit_code(1);
    };
    let Some((ssid, aa, spa, anonce, m2)) = parse_capture(&cap) else {
        write(b"wifi: the capture file is not a handshake (wifi capture BSSID)\n");
        exit_code(1);
    };
    let Some(snonce) = wpa::eapol::parse(&m2).map(|k| *k.nonce) else {
        write(b"wifi: the capture's message 2 is malformed\n");
        exit_code(1);
    };
    let Some(wfd) = myos_user::open_flags(words_path, myos_user::O_RDONLY) else {
        write(b"wifi: cannot read the wordlist\n");
        exit_code(1);
    };
    let mut tried = 0u64;
    let mut found: Option<Vec<u8>> = None;
    // A candidate's MIC against the handshake; records the first match.
    let mut try_one = |cand: &[u8], tried: &mut u64, found: &mut Option<Vec<u8>>| {
        if found.is_some() || cand.is_empty() {
            return;
        }
        *tried += 1;
        if let Some(pmk) = wpa::psk(cand, &ssid) {
            let ptk = wpa::Ptk::derive(&pmk, aa, spa, &anonce, &snonce);
            if wpa::eapol::mic_ok(&ptk.kck, &m2) {
                *found = Some(cand.to_vec());
            }
        }
    };
    for word in Words::new(wfd) {
        if rules {
            mangled(&word, &mut |cand| try_one(cand, &mut tried, &mut found));
        } else {
            try_one(&word, &mut tried, &mut found);
        }
        if found.is_some() {
            break;
        }
    }
    myos_user::close(wfd);
    let mut out = Vec::new();
    match &found {
        Some(w) => {
            out.extend_from_slice(b"found ");
            out.extend_from_slice(w);
            out.push(b'\n');
        }
        None => {
            out.extend_from_slice(b"not found (");
            dec(&mut out, tried as i64);
            out.extend_from_slice(b" tried)\n");
        }
    }
    write(&out);
    exit_code(if found.is_some() { 0 } else { 1 });
}

/// Call `each` with a few common manglings of `word` — the word, its
/// capitalization and a leet spelling, each with a common suffix appended
/// — the way a password cracker's rules do, so `crack rules` catches a
/// passphrase that is a dictionary word dressed up ("letmein" ->
/// "Letmein1"). Deliberately a small, fixed set: a software PBKDF2 cannot
/// afford a real rule engine's millions of variants.
fn mangled(word: &[u8], each: &mut impl FnMut(&[u8])) {
    const SUFFIXES: &[&[u8]] =
        &[b"", b"1", b"2", b"123", b"1234", b"!", b"1!", b"123!", b"2024", b"2025", b"2026", b"007", b"69", b"01"];
    let forms = [word.to_vec(), capitalized(word), leet(word)];
    let mut buf = Vec::new();
    // Suffix outer, form inner: the bare word and its plainest manglings
    // come first, so the common cases cost the fewest PBKDF2 rounds.
    for suffix in SUFFIXES {
        for form in &forms {
            buf.clear();
            buf.extend_from_slice(form);
            buf.extend_from_slice(suffix);
            each(&buf);
        }
    }
}

/// `word` with its first letter in upper case.
fn capitalized(word: &[u8]) -> Vec<u8> {
    let mut out = word.to_vec();
    if let Some(c) = out.first_mut() {
        c.make_ascii_uppercase();
    }
    out
}

/// `word` with the common leet substitutions (a->@, e->3, i->1, o->0,
/// s->$, t->7), on either case.
fn leet(word: &[u8]) -> Vec<u8> {
    word.iter()
        .map(|&c| match c.to_ascii_lowercase() {
            b'a' => b'@',
            b'e' => b'3',
            b'i' => b'1',
            b'o' => b'0',
            b's' => b'$',
            b't' => b'7',
            _ => c,
        })
        .collect()
}

/// The fields `crack` needs from a capture file: SSID, the access point
/// and station addresses, the ANonce and message 2 whole.
fn parse_capture(cap: &[u8]) -> Option<(Vec<u8>, [u8; 6], [u8; 6], [u8; 32], Vec<u8>)> {
    let (mut ssid, mut ap, mut sta, mut anonce, mut m2) = (None, None, None, None, None);
    for line in cap.split(|&c| c == b'\n') {
        let line = line.trim_ascii();
        let Some(sp) = line.iter().position(|&c| c == b' ') else {
            continue;
        };
        let (key, val) = (&line[..sp], line[sp + 1..].trim_ascii());
        match key {
            b"ssid" => ssid = unhex(val),
            b"ap" => ap = parse_mac(val),
            b"sta" => sta = parse_mac(val),
            b"anonce" => anonce = unhex(val).and_then(|v| v.try_into().ok()),
            b"eapol2" => m2 = unhex(val),
            _ => {}
        }
    }
    Some((ssid?, ap?, sta?, anonce?, m2?))
}

/// The whole of file `path`, up to a sane limit (a capture is small).
fn read_file(path: &[u8]) -> Option<Vec<u8>> {
    let fd = myos_user::open_flags(path, myos_user::O_RDONLY)?;
    let mut out = Vec::new();
    let mut buf = [0u8; 4096];
    loop {
        let n = myos_user::read(fd, &mut buf);
        if n == 0 || n == usize::MAX || out.len() >= 1 << 20 {
            break;
        }
        out.extend_from_slice(&buf[..n]);
    }
    myos_user::close(fd);
    (!out.is_empty()).then_some(out)
}

/// The passphrases of a wordlist file, one per line, read as the fd is
/// walked so a large list is not all held at once.
struct Words {
    fd: usize,
    buf: Vec<u8>,
    chunk: [u8; 4096],
    eof: bool,
}

impl Words {
    fn new(fd: usize) -> Self {
        Words { fd, buf: Vec::new(), chunk: [0; 4096], eof: false }
    }
}

impl Iterator for Words {
    type Item = Vec<u8>;

    fn next(&mut self) -> Option<Vec<u8>> {
        loop {
            if let Some(nl) = self.buf.iter().position(|&c| c == b'\n') {
                let line = self.buf[..nl].to_vec();
                self.buf.drain(..nl + 1);
                return Some(trim_cr(line));
            }
            if self.eof {
                if self.buf.is_empty() {
                    return None;
                }
                let line = core::mem::take(&mut self.buf);
                return Some(trim_cr(line));
            }
            let n = myos_user::read(self.fd, &mut self.chunk);
            if n == 0 || n == usize::MAX {
                self.eof = true;
            } else {
                self.buf.extend_from_slice(&self.chunk[..n]);
            }
        }
    }
}

fn trim_cr(mut line: Vec<u8>) -> Vec<u8> {
    if line.last() == Some(&b'\r') {
        line.pop();
    }
    line
}

/// `s` as bytes, two hex digits each; `None` on an odd length or a
/// non-hex digit.
fn unhex(s: &[u8]) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    for pair in s.chunks(2) {
        out.push(u8::from_str_radix(core::str::from_utf8(pair).ok()?, 16).ok()?);
    }
    Some(out)
}

/// The bytes of `data` as hex digits.
fn hexs(out: &mut Vec<u8>, data: &[u8]) {
    for &b in data {
        hex(out, b);
    }
}

/// A `aa:bb:cc:dd:ee:ff` address.
fn parse_mac(s: &[u8]) -> Option<[u8; 6]> {
    let mut mac = [0u8; 6];
    let mut parts = s.split(|&c| c == b':');
    for b in &mut mac {
        let hex = parts.next()?;
        if hex.len() != 2 {
            return None;
        }
        *b = u8::from_str_radix(core::str::from_utf8(hex).ok()?, 16).ok()?;
    }
    parts.next().is_none().then_some(mac)
}

/// A non-negative decimal.
fn parse_u32(s: &[u8]) -> Option<u32> {
    if s.is_empty() || !s.iter().all(u8::is_ascii_digit) {
        return None;
    }
    core::str::from_utf8(s).ok()?.parse().ok()
}

fn listing(seen: &[Seen]) -> Vec<u8> {
    let mut out = Vec::new();
    for s in seen {
        mac_text(&mut out, s.bss.bssid);
        out.push(b' ');
        dec(&mut out, i64::from(s.bss.channel));
        out.push(b' ');
        dec(&mut out, i64::from(s.rssi));
        out.push(b' ');
        out.extend_from_slice(s.bss.security.name());
        out.push(b' ');
        ssid_text(&mut out, &s.bss.ssid);
        out.push(b'\n');
    }
    out
}

fn mac_text(out: &mut Vec<u8>, mac: [u8; 6]) {
    for (i, b) in mac.iter().enumerate() {
        if i != 0 {
            out.push(b':');
        }
        hex(out, *b);
    }
}

/// An SSID's bytes, those outside printable ASCII as `\\xHH`.
fn ssid_text(out: &mut Vec<u8>, ssid: &[u8]) {
    for &c in ssid {
        if (0x21..0x7f).contains(&c) && c != b'\\' {
            out.push(c);
        } else {
            out.extend_from_slice(b"\\x");
            hex(out, c);
        }
    }
}

fn hex(out: &mut Vec<u8>, b: u8) {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    out.push(DIGITS[(b >> 4) as usize]);
    out.push(DIGITS[(b & 15) as usize]);
}

fn dec(out: &mut Vec<u8>, v: i64) {
    if v < 0 {
        out.push(b'-');
    }
    let mut d = [0u8; 20];
    let mut i = d.len();
    let mut v = v.unsigned_abs();
    loop {
        i -= 1;
        d[i] = b'0' + (v % 10) as u8;
        v /= 10;
        if v == 0 {
            break;
        }
    }
    out.extend_from_slice(&d[i..]);
}

/// Ask the daemon: the command and its arguments out as a line, its answer
/// to stdout until it ends the connection.
fn client() -> ! {
    let mut connect = Vec::from(b"connect " as &[u8]);
    connect.extend_from_slice(unix::NAME);
    let Some(conn) = Conv::new(&connect) else {
        write(b"wifi: no daemon (wifi daemon)\n");
        exit_code(1);
    };
    // The command and its arguments, one line; `connect`'s SSID and
    // passphrase are a line each (either may hold spaces), the other
    // commands' arguments (MACs, numbers) a space-joined line.
    let arg = |i| myos_user::args::arg(i).unwrap_or(b"");
    let argc = myos_user::args::argc();
    let mut line = Vec::new();
    if arg(1) == b"connect" {
        line.extend_from_slice(b"connect");
        if argc > 2 {
            line.push(b' ');
            line.extend_from_slice(arg(2));
        }
        line.push(b'\n');
        if argc > 3 {
            line.extend_from_slice(arg(3));
            line.push(b'\n');
        }
    } else {
        for i in 1..argc {
            if i > 1 {
                line.push(b' ');
            }
            line.extend_from_slice(arg(i));
        }
        line.push(b'\n');
    }
    if !conn.write(&line) {
        exit_code(1);
    }
    let mut buf = [0u8; 1024];
    let mut error = false;
    loop {
        // A scan takes the radio's channels × DWELL_MS (38 channels on a
        // dual-band radio: under 5 s), well within the wait.
        let n = conn.read(&mut buf, 30_000);
        if n == 0 {
            break;
        }
        error |= buf[..n].starts_with(b"error:");
        write(&buf[..n]);
    }
    conn.close();
    exit_code(if error { 1 } else { 0 });
}

#[panic_handler]
fn panic(info: &core::panic::PanicInfo) -> ! {
    myos_user::panic_die(info);
}
