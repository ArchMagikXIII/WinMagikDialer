#!/usr/bin/env python3
"""A tiny fake SIP server used to exercise voipdialer end to end.

It speaks just enough SIP to verify a real client:
  * REGISTER with MD5 digest authentication (challenge, then verify)
  * OPTIONS
  * INVITE/ACK/BYE with an SDP answer, plus a 440 Hz RTP audio stream
  * MESSAGE in both directions

Everything it does is logged to stdout.
"""
import base64
import hashlib
import math
import os
import re
import socket
import struct
import sys
import threading
import time

LISTEN = ("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 25060)
REALM = "voipdialer-test"
USER = os.environ.get("SIP_USER", "1001")
PASSWORD = os.environ.get("SIP_PASSWORD", "secret")
NONCE = "abcdef1234567890"
SERVER_TAG = "srvtag42"

lock = threading.Lock()
contacts = []
call_state = {"rtp": None, "stop": threading.Event()}
INVITE_AFTER_REGISTER = os.environ.get("INVITE_AFTER_REGISTER") == "1"
# A second INVITE while the first call is up: call waiting.
SECOND_INCOMING = os.environ.get("SECOND_INCOMING") == "1"
VIDEO = os.environ.get("VIDEO") == "1"
# Path to an Annex-B H.264 file to stream to the client's video port, so the
# dialer's receive path is exercised by a real peer, not only its sender.
VIDEO_SEND = os.environ.get("VIDEO_SEND", "")
RETRANSMIT = os.environ.get("RETRANSMIT") == "1"
# Count the RTP the client sends, so a hold can be shown to stop it. Only the
# case that asks for it pays for the extra reader on the media socket.
COUNT_CLIENT_RTP = os.environ.get("COUNT_CLIENT_RTP") == "1"
# Answer with a short RFC 4028 interval (the client offers 1800 s), so a
# session refresh happens inside a test call. The value is echoed on every
# in-dialog re-INVITE too, which is what re-arms the timer.
SESSION_TIMER = os.environ.get("SESSION_TIMER")
# Refuse the call with this status, the way a busy PBX does (0 = answer). The
# refusal is retransmitted like a UDP transaction does until its ACK arrives.
REJECT_CALL = int(os.environ.get("REJECT_CALL", "0"))
# Refuse the caller's in-dialog re-INVITE this many times with 491 (glare).
REFRESH_491 = int(os.environ.get("REFRESH_491", "0"))
# How long a refused INVITE waits before its first retransmission (T1, 500 ms
# by RFC 3261). A loaded machine can leave a process unscheduled for longer
# than that, which would make "the ACK beat the retransmission" a coin toss;
# a test that only wants to show the ACK ends the transaction can stretch it.
REFUSAL_T1 = float(os.environ.get("REFUSAL_T1", "0.5"))
# Ring without answering while this file exists, so a caller has something to
# withdraw. It is a file rather than an env var because the panel suite turns
# it on and off inside one run of one server.
NO_ANSWER_FLAG = os.environ.get("NO_ANSWER_FLAG")
# Take a MESSAGE with 202 and say nothing about delivery while this file
# exists. A PBX that cannot route a text answers exactly that, so the caller
# has no way to tell a delivered text from a dropped one.
ACCEPT_ONLY_FLAG = os.environ.get("ACCEPT_ONLY_FLAG")
# The INVITE left ringing, waiting for the CANCEL that ends it.
pending_invite = {"req": None, "addr": None}
client_rtp = {"count": 0, "last_ms": None}
client_rtp_lock = threading.Lock()
# The non-2xx we last sent to an INVITE, and what happened after it: RFC 3261
# 17.1.2.2 has the server retransmit that response until the ACK terminates
# the transaction.
refusal = {"cseq": None, "acked": threading.Event(), "retransmits": 0}
# The 200 OK an outbound INVITE was answered with, so a retransmitted INVITE
# gets the same bytes back instead of opening a second media stream.
invite_answer = {"key": None, "raw": None}
refresh_491s = {"n": 0}
incoming_started = {"value": False}
waiting_started = {"value": False}
video_count = {"packets": 0}


def log(*args):
    print("[server]", *args, flush=True)


# --- SIP plumbing ----------------------------------------------------------

class Request:
    def __init__(self, data):
        self.raw = data
        head, _, self.body = data.partition(b"\r\n\r\n")
        lines = head.decode("utf-8", "replace").split("\r\n")
        self.start = lines[0]
        parts = self.start.split(" ")
        self.method = parts[0]
        self.uri = parts[1] if len(parts) > 1 else ""
        self.headers = {}
        self.vias = []
        for line in lines[1:]:
            if ":" not in line:
                continue
            name, value = line.split(":", 1)
            name = name.strip().lower()
            value = value.strip()
            if name == "via":
                self.vias.append(value)
            if name in self.headers:
                self.headers[name] += "," + value
            else:
                self.headers[name] = value

    def header(self, name, default=""):
        return self.headers.get(name.lower(), default)


def build_response(req, code, reason, extra=None, body=b"", content_type=None):
    lines = [f"SIP/2.0 {code} {reason}"]
    for via in req.vias:
        lines.append(f"Via: {via}")
    lines.append(f"From: {req.header('from')}")
    to = req.header("to")
    if "tag=" not in to:
        to += f";tag={SERVER_TAG}"
    lines.append(f"To: {to}")
    lines.append(f"Call-ID: {req.header('call-id')}")
    lines.append(f"CSeq: {req.header('cseq')}")
    lines.append("Server: fake-sip")
    if extra:
        lines.extend(extra)
    if content_type:
        lines.append(f"Content-Type: {content_type}")
    lines.append(f"Content-Length: {len(body)}")
    return ("\r\n".join(lines) + "\r\n\r\n").encode() + body


def send(sock, data, addr):
    try:
        sock.sendto(data, addr)
    except OSError as exc:
        # A peer that just went away can make Windows report the previous ICMP
        # "port unreachable" here; it is not a reason to stop the server.
        log("send failed:", exc)


def ignore_udp_resets(sock):
    """Stop Windows turning an ICMP port-unreachable into a fatal socket error.

    The server sends replies to clients that may already have exited; the next
    recvfrom then raises ConnectionResetError (WSAECONNRESET 10054) and kills
    the single-threaded loop, taking every later scenario with it. The ioctl
    exists only on Windows, where Python exposes it as SIO_UDP_CONNRESET.
    """
    ioctl = getattr(socket, "SIO_UDP_CONNRESET", None)
    if ioctl is None:
        return
    try:
        sock.ioctl(ioctl, False)
    except OSError:
        pass


def parse_auth(value):
    params = {}
    for key, quoted, bare in re.findall(r'(\w+)=(?:"([^"]*)"|([^,\s]+))', value):
        params[key] = quoted if quoted else bare
    return params


def check_digest(req):
    auth = req.header("authorization")
    if not auth:
        return False
    p = parse_auth(auth)
    if p.get("username") != USER or p.get("nonce") != NONCE:
        return False
    method = req.method
    uri = p.get("uri", "")
    ha1 = hashlib.md5(f"{USER}:{REALM}:{PASSWORD}".encode()).hexdigest()
    ha2 = hashlib.md5(f"{method}:{uri}".encode()).hexdigest()
    if p.get("qop") == "auth":
        expected = hashlib.md5(
            f"{ha1}:{NONCE}:{p.get('nc')}:{p.get('cnonce')}:auth:{ha2}".encode()
        ).hexdigest()
    else:
        expected = hashlib.md5(f"{ha1}:{NONCE}:{ha2}".encode()).hexdigest()
    ok = expected == p.get("response")
    log(f"digest check: {'ok' if ok else 'MISMATCH'}")
    return ok


# --- audio ------------------------------------------------------------------

def linear_to_ulaw(sample):
    BIAS, CLIP = 0x84, 32635
    sign = 0
    if sample < 0:
        sample = -sample
        sign = 0x80
    sample = min(sample, CLIP) + BIAS
    exponent = 7
    mask = 0x4000
    while exponent > 0 and (sample & mask) == 0:
        exponent -= 1
        mask >>= 1
    mantissa = (sample >> (exponent + 3)) & 0x0F
    return (~(sign | (exponent << 4) | mantissa)) & 0xFF


def tone_payload(index):
    samples = []
    for i in range(160):
        n = index * 160 + i
        samples.append(int(12000 * math.sin(2 * math.pi * 440 * n / 8000)))
    return bytes(linear_to_ulaw(s) for s in samples)


def rtcp_report(pkt):
    """Return (kind, sender_ssrc, lsr_mid) for the first report in a compound."""
    at = 0
    while at + 4 <= len(pkt):
        if (pkt[at] >> 6) != 2:
            return None
        pt = pkt[at + 1]
        total = (struct.unpack("!H", pkt[at + 2:at + 4])[0] + 1) * 4
        if total < 4 or at + total > len(pkt):
            return None
        body = pkt[at + 4:at + total]
        if pt == 200 and len(body) >= 24:
            ssrc, ntp_sec, ntp_frac = struct.unpack("!III", body[0:12])
            return ("SR", ssrc, ((ntp_sec & 0xFFFF) << 16) | (ntp_frac >> 16))
        if pt == 201 and len(body) >= 4:
            return ("RR", struct.unpack("!I", body[0:4])[0], None)
        at += total
    return None


def srtcp_index(pkt):
    """The SRTCP index of a protected report, or None when it is plaintext.

    The crypto itself is not checked here; only the envelope matters, since the
    dialer's own unit tests cover the keystream and the tag. Only the first
    eight octets of a protected packet stay readable, but that is enough: a
    plaintext compound packet ends on a four-byte boundary, so leaving the
    fourteen octets of the E/index word and the tag makes the tail land off
    that boundary.
    """
    if len(pkt) < 22 or (pkt[0] >> 6) != 2:
        return None
    first = (struct.unpack("!H", pkt[2:4])[0] + 1) * 4
    rest = len(pkt) - first - 14
    if first < 8 or rest < 4 or rest % 4 != 0:
        return None
    word = struct.unpack("!I", pkt[len(pkt) - 14:len(pkt) - 10])[0]
    if word & 0x80000000 == 0:
        return None
    return word & 0x7FFFFFFF


def build_rr(reporter, about, lsr):
    """A receiver report with one block, which is all a two-party call needs."""
    block = struct.pack("!IIIIII", about, 0, 0, 0, lsr, 0)
    return struct.pack("!BBH", 0x81, 201, 7) + struct.pack("!I", reporter) + block


def build_sr(ssrc, packets, octets):
    now = time.time() + 2208988800
    secs = int(now)
    frac = int((now - secs) * (1 << 32))
    body = struct.pack("!IIIIII", ssrc, secs, frac, 0, packets, octets)
    return struct.pack("!BBH", 0x80, 200, 6) + body


def open_media():
    """Bind an RTP socket and its RTCP companion (RTP port + 1).

    The ports are advertised in SDP, so the client sends its reports where we
    listen instead of having to follow our source address.
    """
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ignore_udp_resets(sock)
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]

    rtcp = None
    try:
        rtcp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        ignore_udp_resets(rtcp)
        rtcp.bind(("127.0.0.1", port + 1))
        rtcp.settimeout(0.02)
    except OSError as e:
        log(f"RTCP receiver failed: {e}")
        if rtcp is not None:
            rtcp.close()
        rtcp = None
    return sock, port, rtcp


def count_client_rtp(sock, stop):
    """Drain the client's RTP off the media socket and count it.

    The media socket is otherwise only written to, so these packets used to sit
    unread in the kernel buffer. A timeout keeps the loop pollable when the
    client has stopped sending (as it should while held).
    """
    sock.settimeout(0.05)
    while not stop.is_set():
        try:
            sock.recvfrom(2048)
        except socket.timeout:
            continue
        except OSError:
            break
        with client_rtp_lock:
            client_rtp["count"] += 1
            client_rtp["last_ms"] = time.monotonic()


def client_rtp_count():
    with client_rtp_lock:
        return client_rtp["count"]


def client_rtp_idle_ms():
    """How long no RTP has arrived from the client, in milliseconds.

    A count alone cannot show where in the hold the frames were sent: a paced
    microphone still has frames in flight when its offer arrives. The gap can.
    """
    with client_rtp_lock:
        last = client_rtp["last_ms"]
    return int((time.monotonic() - last) * 1000) if last is not None else 0


def stream_rtp(target, stop, media=None):
    seq = 1
    ts = 160
    frames = 0
    if media is None:
        sock, src_port, rtcp = open_media()
    else:
        sock, rtcp = media
        src_port = sock.getsockname()[1]
    target_rtcp = (target[0], target[1] + 1)

    log(f"RTP -> {target} (reports from port {src_port}, RTCP {src_port + 1} -> {target_rtcp})")
    while not stop.is_set() and frames < 500:
        header = struct.pack("!BBHII", 0x80, 0, seq & 0xFFFF, ts & 0xFFFFFFFF, 0x12345678)
        # One frame never goes out, so the client's report has a loss to show.
        if frames != 20:
            sock.sendto(header + tone_payload(frames), target)
        frames += 1
        seq += 1
        ts += 160

        if rtcp is not None:
            try:
                data, addr = rtcp.recvfrom(1500)
            except socket.timeout:
                data = None
            except OSError:
                data = None
            if data:
                index = srtcp_index(data)
                if index is not None:
                    log(f"SRTCP report from client (index {index}, {len(data)} bytes)")
                report = None if index is not None else rtcp_report(data)
                if report:
                    kind, ssrc, lsr = report
                    log(f"RTCP {kind} from client ({len(data)} bytes)")
                    if kind == "SR":
                        # Echo the SR so the client can measure the round trip.
                        rtcp.sendto(build_rr(0x12345678, ssrc, lsr), addr)
            if frames == 50:
                # Our own report, so the client's block has an LSR/DLSR.
                rtcp.sendto(build_sr(0x12345678, frames, frames * 160), target_rtcp)

        time.sleep(0.02)

    sock.close()
    if rtcp is not None:
        rtcp.close()
    log(f"RTP finished ({frames} frames)")


# --- handlers ---------------------------------------------------------------

def handle_register(req, addr):
    if not check_digest(req):
        challenge = (
            f'WWW-Authenticate: Digest realm="{REALM}", nonce="{NONCE}", '
            'qop="auth", algorithm=MD5'
        )
        send(SOCK, build_response(req, 401, "Unauthorized", extra=[challenge]), addr)
        return
    contact = req.header("contact")
    if contact:
        with lock:
            contacts.append(contact)
    extras = [f"Expires: {req.header('expires', '300')}"]
    if contact:
        extras.append(f"Contact: {contact};expires=300")
    send(SOCK, build_response(req, 200, "OK", extra=extras), addr)
    log("registered", contact)

    if INVITE_AFTER_REGISTER and not incoming_started["value"]:
        incoming_started["value"] = True
        threading.Thread(target=place_incoming_call, daemon=True).start()


def parse_contact_uri(contact):
    m = re.search(r"sip:([^@>]+)@([^:>;]+):?(\d+)?", contact)
    if not m:
        return None
    return (m.group(2), int(m.group(3) or 5060))


def client_sdp_target(data):
    """Extract (ip, port) from an SDP body inside a SIP response."""
    _, _, body = data.partition(b"\r\n\r\n")
    text = body.decode("utf-8", "replace")
    ip = re.search(r"c=IN IP4 ([\d.]+)", text)
    port = re.search(r"m=audio (\d+)", text)
    if not ip or not port:
        return None
    return (ip.group(1), int(port.group(1)))


def video_receiver(stop):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("127.0.0.1", 24002))
    sock.settimeout(0.2)
    while not stop.is_set():
        try:
            sock.recvfrom(4096)
            video_count["packets"] += 1
        except socket.timeout:
            continue
    sock.close()
    log("video packets:", video_count["packets"])


def parse_video_target(body):
    """(ip, port, payload type) the client offered for its video stream."""
    text = body.decode("utf-8", "replace")
    ip = re.search(r"c=IN IP4 ([\d.]+)", text)
    port = re.search(r"m=video (\d+) RTP/AVP (\d+)", text)
    if not ip or not port:
        return None
    return (ip.group(1), int(port.group(1)), int(port.group(2)))


def rtp_packet(seq, timestamp, ssrc, payload_type, payload, marker):
    header = struct.pack(
        "!BBHII",
        0x80,
        (0x80 if marker else 0) | payload_type,
        seq & 0xFFFF,
        timestamp & 0xFFFFFFFF,
        ssrc,
    )
    return header + payload


def send_video(target, stop):
    """Stream the H.264 file to the client's video port until the call ends."""
    try:
        with open(VIDEO_SEND, "rb") as handle:
            data = handle.read()
    except OSError as exc:
        log("video send skipped:", exc)
        return
    nals = [nal for nal in re.split(b"\x00\x00\x00\x01|\x00\x00\x01", data) if nal]
    if not nals:
        log("video send skipped: no NAL units in", VIDEO_SEND)
        return

    ip, port, payload_type = target
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ssrc = 0x51500001
    seq = 0
    timestamp = 0
    sent = 0
    # Give the client's receive loop a moment to start after its 200 OK.
    time.sleep(0.3)

    # One pass over the file takes about 40 ms, so a single burst is over
    # before a loaded machine has bound its receive socket and the client sees
    # no video at all. Repeating the file until the call ends makes a slow
    # start still receive a stream, which is what a real camera would do.
    def repeating():
        while not stop.is_set():
            for nal in nals:
                yield nal
            time.sleep(0.2)

    for nal in repeating():
        if stop.is_set():
            break
        packets = []
        if len(nal) <= 1200:
            packets.append((nal, True))
        else:
            # FU-A fragmentation, the same shape the dialer sends.
            indicator = (nal[0] & 0xE0) | 28
            kind = nal[0] & 0x1F
            offset = 1
            while offset < len(nal):
                chunk = nal[offset : offset + 1198]
                end = offset + len(chunk) >= len(nal)
                fu = kind | (0x80 if offset == 1 else 0) | (0x40 if end else 0)
                packets.append((bytes([indicator, fu]) + chunk, end))
                offset += len(chunk)
        for payload, marker in packets:
            send(sock, rtp_packet(seq, timestamp, ssrc, payload_type, payload, marker), (ip, port))
            seq = (seq + 1) & 0xFFFF
            sent += 1
            time.sleep(0.004)
        if nal[0] & 0x1F in (1, 5):
            timestamp = (timestamp + 900) & 0xFFFFFFFF  # 10 fps at 90 kHz
        time.sleep(0.03)
    sock.close()
    log("video sent:", sent, "packets to", (ip, port))


def place_incoming_call():
    time.sleep(0.8)
    with lock:
        target = contacts[-1] if contacts else None
    if not target:
        log("cannot place incoming call: no contact")
        return
    parsed = parse_contact_uri(target)
    if not parsed:
        return

    call_id = "srv-in-call-1"
    sdp = (
        "v=0\r\n"
        "o=- 2 2 IN IP4 127.0.0.1\r\n"
        "s=fake\r\n"
        "c=IN IP4 127.0.0.1\r\n"
        "t=0 0\r\n"
        "m=audio 24100 RTP/AVP 0\r\n"
        "a=rtpmap:0 PCMU/8000\r\n"
        "a=sendrecv\r\n"
    )
    invite = (
        "INVITE sip:1001@127.0.0.1 SIP/2.0\r\n"
        f"Via: SIP/2.0/UDP 127.0.0.1:{LISTEN[1]};branch=z9hG4bKsrv-in\r\n"
        "From: \"Front Desk\" <sip:1003@127.0.0.1>;tag=srvinv\r\n"
        "To: <sip:1001@127.0.0.1>\r\n"
        f"Call-ID: {call_id}\r\n"
        "CSeq: 1 INVITE\r\n"
        f"Contact: <sip:1003@127.0.0.1:{LISTEN[1]}>\r\n"
        "Content-Type: application/sdp\r\n"
        f"Content-Length: {len(sdp)}\r\n\r\n{sdp}"
    )
    send(SOCK, invite.encode(), (parsed[0], parsed[1]))
    log("sent incoming INVITE to", parsed)

    if RETRANSMIT:
        # A retransmitted INVITE must be answered with 180 again, and a CANCEL
        # must terminate the pending invite with 487.
        time.sleep(0.4)
        send(SOCK, invite.encode(), (parsed[0], parsed[1]))
        log("sent duplicate INVITE")
        time.sleep(0.3)
        cancel = (
            "CANCEL sip:1001@127.0.0.1 SIP/2.0\r\n"
            f"Via: SIP/2.0/UDP 127.0.0.1:{LISTEN[1]};branch=z9hG4bKsrv-in\r\n"
            "From: \"Front Desk\" <sip:1003@127.0.0.1>;tag=srvinv\r\n"
            "To: <sip:1001@127.0.0.1>\r\n"
            f"Call-ID: {call_id}\r\n"
            "CSeq: 1 CANCEL\r\n"
            "Content-Length: 0\r\n\r\n"
        )
        send(SOCK, cancel.encode(), (parsed[0], parsed[1]))
        log("sent CANCEL")
        time.sleep(1.5)
        return

    # Give the client time to answer, then end the call from our side.
    time.sleep(5)
    bye = (
        "BYE sip:1001@127.0.0.1 SIP/2.0\r\n"
        f"Via: SIP/2.0/UDP 127.0.0.1:{LISTEN[1]};branch=z9hG4bKbyesrv\r\n"
        "From: \"Front Desk\" <sip:1003@127.0.0.1>;tag=srvinv\r\n"
        "To: <sip:1001@127.0.0.1>;tag=clienttag\r\n"
        f"Call-ID: {call_id}\r\n"
        "CSeq: 2 BYE\r\n"
        "Content-Length: 0\r\n\r\n"
    )
    send(SOCK, bye.encode(), (parsed[0], parsed[1]))
    log("sent BYE to client")


def place_waiting_call():
    """A second INVITE while the client is in a call (call waiting)."""
    time.sleep(1.5)
    with lock:
        target = contacts[-1] if contacts else None
    parsed = parse_contact_uri(target) if target else None
    if not parsed:
        log("cannot place the waiting call: no contact")
        return

    sdp = (
        "v=0\r\n"
        "o=- 3 3 IN IP4 127.0.0.1\r\n"
        "s=fake\r\n"
        "c=IN IP4 127.0.0.1\r\n"
        "t=0 0\r\n"
        "m=audio 24120 RTP/AVP 0\r\n"
        "a=rtpmap:0 PCMU/8000\r\n"
        "a=sendrecv\r\n"
    )
    invite = (
        "INVITE sip:1001@127.0.0.1 SIP/2.0\r\n"
        f"Via: SIP/2.0/UDP 127.0.0.1:{LISTEN[1]};branch=z9hG4bKsrv-wait;rport\r\n"
        "From: \"Reception\" <sip:1004@127.0.0.1>;tag=srvwait\r\n"
        "To: <sip:1001@127.0.0.1>\r\n"
        "Call-ID: srv-waiting-1\r\n"
        "CSeq: 1 INVITE\r\n"
        f"Contact: <sip:1004@127.0.0.1:{LISTEN[1]}>\r\n"
        "Content-Type: application/sdp\r\n"
        f"Content-Length: {len(sdp)}\r\n\r\n{sdp}"
    )
    send(SOCK, invite.encode(), parsed)
    log("sent second INVITE (call waiting)")


def place_parked_reinvite():
    """A re-INVITE inside the call that call waiting just put on hold."""
    time.sleep(0.6)
    dialog = call_state.get("dialog")
    if not dialog:
        log("cannot place the parked re-INVITE: no dialog")
        return
    parsed = parse_contact_uri(dialog["contact"])
    if not parsed:
        log("cannot place the parked re-INVITE: no client contact")
        return

    sdp = (
        "v=0\r\n"
        "o=- 4 4 IN IP4 127.0.0.1\r\n"
        "s=fake\r\n"
        "c=IN IP4 127.0.0.1\r\n"
        "t=0 0\r\n"
        "m=audio 24140 RTP/AVP 0\r\n"
        "a=rtpmap:0 PCMU/8000\r\n"
        "a=sendonly\r\n"
    )
    invite = (
        f"INVITE sip:1001@127.0.0.1:{parsed[1]} SIP/2.0\r\n"
        f"Via: SIP/2.0/UDP 127.0.0.1:{LISTEN[1]};branch=z9hG4bKsrv-parked;rport\r\n"
        "From: <sip:1002@127.0.0.1>;tag=srvcalls\r\n"
        f"To: {dialog['from']}\r\n"
        f"Call-ID: {dialog['call_id']}\r\n"
        "CSeq: 2 INVITE\r\n"
        f"Contact: <sip:1002@127.0.0.1:{LISTEN[1]}>\r\n"
        "Content-Type: application/sdp\r\n"
        f"Content-Length: {len(sdp)}\r\n\r\n{sdp}"
    )
    call_state["parked_reinvite"] = True
    send(SOCK, invite.encode(), parsed)
    log("sent parked re-INVITE (hold)")


def retransmit_refusal(data, addr, t1=REFUSAL_T1, tries=4):
    """Resend a non-2xx final response until its ACK arrives."""
    for attempt in range(1, tries + 1):
        if refusal["acked"].wait(t1):
            log(f"stopped retransmitting: ACKed before attempt {attempt}")
            return
        send(SOCK, data, addr)
        refusal["retransmits"] += 1
        log(f"retransmitted the refusal (attempt {attempt})")
    log("gave up retransmitting the refusal")


def refuse(req, addr, code, reason):
    """Send a refusal and retransmit it until ACKed, like a UDP UAS does."""
    resp = build_response(req, code, reason)
    cseq = req.header("cseq").split(" ")[0] if req.header("cseq") else "?"
    refusal["cseq"] = cseq
    refusal["acked"].clear()
    refusal["retransmits"] = 0
    send(SOCK, resp, addr)
    threading.Thread(target=retransmit_refusal, args=(resp, addr), daemon=True).start()
    return cseq


def handle_invite(req, addr):
    if "tag=" in req.header("to"):
        # In-dialog re-INVITE: hold, resume or a session refresh. The client
        # only reads the status and Contact, so a 200 with media is enough.
        body = req.body.decode("utf-8", "replace")
        direction = re.search(r"a=(sendonly|sendrecv|recvonly|inactive)", body)
        cseq = req.header("cseq").split(" ")[0] if req.header("cseq") else "?"
        log("re-INVITE in dialog, direction", direction.group(1) if direction else "?", "cseq", cseq)
        if REFRESH_491 > refresh_491s["n"]:
            refresh_491s["n"] += 1
            refused_cseq = refuse(req, addr, 491, "Request Pending")
            log(f"refresh answered 491 (cseq {refused_cseq})")
            return
        if COUNT_CLIENT_RTP and direction:
            # The client stops sending only after its hold succeeds, so "before
            # hold" is counted when the offer arrives and "during hold" when
            # the resume does.
            if direction.group(1) == "sendonly":
                log(f"client RTP before hold: {client_rtp_count()}")
            elif direction.group(1) == "sendrecv":
                log(f"client RTP during hold: {client_rtp_count()}; idle {client_rtp_idle_ms()}ms")
        port = call_state.get("media_port") or 24000
        sdp = (
            "v=0\r\n"
            "o=- 1 1 IN IP4 127.0.0.1\r\n"
            "s=fake\r\n"
            "c=IN IP4 127.0.0.1\r\n"
            "t=0 0\r\n"
            "m=audio %d RTP/AVP 0\r\n"
            "a=rtpmap:0 PCMU/8000\r\n"
            "a=sendrecv\r\n" % port
        )
        extras = []
        if SESSION_TIMER:
            extras.append(f"Session-Expires: {SESSION_TIMER};refresher=uac")
            log(f"re-INVITE timer: {SESSION_TIMER}s")
        send(
            SOCK,
            build_response(req, 200, "OK", extra=extras, body=sdp.encode(), content_type="application/sdp"),
            addr,
        )
        log(f"re-INVITE accepted (cseq {cseq})")
        return

    answer_key = f"{req.header('call-id')}|{req.header('cseq')}"
    if invite_answer["key"] == answer_key and invite_answer["raw"] is not None:
        # RFC 3261 17.2.1: a retransmitted request gets the same response, and
        # replaying it keeps one media stream instead of one per retransmit.
        send(SOCK, invite_answer["raw"], addr)
        log("retransmitted INVITE answered with the cached 200")
        return

    body = req.body.decode("utf-8", "replace")
    port = re.search(r"m=audio (\d+)", body)
    ip = re.search(r"c=IN IP4 ([\d.]+)", body)
    log("INVITE", req.header("to"), "client media", ip.group(1) if ip else "?",
        port.group(1) if port else "?")
    if REJECT_CALL:
        reason = "Busy Here" if REJECT_CALL == 486 else "Rejected"
        refused_cseq = refuse(req, addr, REJECT_CALL, reason)
        log(f"call refused {REJECT_CALL} {reason} (cseq {refused_cseq})")
        return

    send(SOCK, build_response(req, 100, "Trying"), addr)
    send(SOCK, build_response(req, 180, "Ringing"), addr)

    # Leave the transaction open instead of answering. The dispatch loop is
    # single-threaded, so blocking here would hide the CANCEL that ends it.
    if NO_ANSWER_FLAG and os.path.exists(NO_ANSWER_FLAG):
        pending_invite["req"] = req
        pending_invite["addr"] = addr
        log("ringing, no answer")
        return

    media_sock, media_port, media_rtcp = open_media()

    # An SAVP offer gets an SDES key back, so the client turns SRTP on and
    # sends its reports as SRTCP.
    srtp = re.search(r"m=audio \d+ RTP/SAVP", body) is not None
    sdp_text = (
        "v=0\r\n"
        "o=- 1 1 IN IP4 127.0.0.1\r\n"
        "s=fake\r\n"
        "c=IN IP4 127.0.0.1\r\n"
        "t=0 0\r\n"
        "m=audio %d %s 0\r\n"
        "a=rtpmap:0 PCMU/8000\r\n"
        % (media_port, "RTP/SAVP" if srtp else "RTP/AVP")
    )
    if srtp:
        # Our own key; the client encrypts what it sends with it.
        inline = base64.b64encode(os.urandom(30)).decode()
        sdp_text += "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:%s\r\n" % inline
        log("SRTP enabled for this call")
    sdp_text += "a=sendrecv\r\n"
    if VIDEO:
        sdp_text += (
            "m=video 24002 RTP/AVP 96\r\n"
            "a=rtpmap:96 H264/90000\r\n"
            "a=fmtp:96 packetization-mode=1;profile-level-id=42E01E\r\n"
            "a=sendrecv\r\n"
        )
    sdp = sdp_text.encode()
    time.sleep(0.2)
    extras = []
    expires = req.header("session-expires")
    if expires:
        # Echo the client's session timer so it arms one on its side, or answer
        # with SESSION_TIMER when a test wants the refresh inside the call.
        agreed = f"{SESSION_TIMER};refresher=uac" if SESSION_TIMER else expires
        extras.append(f"Session-Expires: {agreed}")
        extras.append("Supported: timer")
        log("session timer:", agreed)
    answer = build_response(req, 200, "OK", extra=extras, body=sdp, content_type="application/sdp")
    invite_answer["key"] = answer_key
    invite_answer["raw"] = answer
    send(SOCK, answer, addr)
    call_state["media_port"] = media_port
    call_state["dialog"] = {
        "call_id": req.header("call-id"),
        "from": req.header("from"),
        "contact": req.header("contact"),
    }
    log("INVITE answered (200 OK with SDP)")

    if SECOND_INCOMING and not waiting_started["value"]:
        waiting_started["value"] = True
        threading.Thread(target=place_waiting_call, daemon=True).start()

    if ip and port:
        call_state["stop"] = threading.Event()
        threading.Thread(
            target=stream_rtp,
            args=((ip.group(1), int(port.group(1))), call_state["stop"], (media_sock, media_rtcp)),
            daemon=True,
        ).start()
        if COUNT_CLIENT_RTP:
            threading.Thread(
                target=count_client_rtp, args=(media_sock, call_state["stop"]), daemon=True
            ).start()
        if VIDEO:
            threading.Thread(
                target=video_receiver, args=(call_state["stop"],), daemon=True
            ).start()
        video_target = parse_video_target(req.body)
        if video_target and VIDEO_SEND:
            threading.Thread(
                target=send_video, args=(video_target, call_state["stop"]), daemon=True
            ).start()

    # Send a text message mid-call to prove inbound MESSAGE handling.
    def late_sms():
        time.sleep(1.0)
        with lock:
            target = contacts[-1] if contacts else None
        if not target:
            return
        parsed = parse_contact_uri(target)
        if not parsed:
            return
        msg = (
            "MESSAGE sip:1001@127.0.0.1 SIP/2.0\r\n"
            "Via: SIP/2.0/UDP 127.0.0.1:%d;branch=z9hG4bKsrv1;rport\r\n"
            "From: \"Support\" <sip:1002@127.0.0.1>;tag=srvmsg\r\n"
            "To: <sip:1001@127.0.0.1>\r\n"
            "Call-ID: srv-msg-1\r\n"
            "CSeq: 1 MESSAGE\r\n"
            "Content-Type: text/plain;charset=utf-8\r\n"
            "Content-Length: 17\r\n"
            "\r\n"
            "hello from server"
        ).encode()
        send(SOCK, msg, (parsed[0], parsed[1]))
        log("sent inbound MESSAGE")

    threading.Thread(target=late_sms, daemon=True).start()


def handle_bye(req, addr):
    send(SOCK, build_response(req, 200, "OK"), addr)
    if COUNT_CLIENT_RTP:
        log(f"client RTP total: {client_rtp_count()}")
    call_state["stop"].set()
    log("BYE")
    if VIDEO:
        time.sleep(0.4)
        log("video packets:", video_count["packets"])


def handle_message(req, addr):
    if ACCEPT_ONLY_FLAG and os.path.exists(ACCEPT_ONLY_FLAG):
        send(SOCK, build_response(req, 202, "Accepted"), addr)
        log("MESSAGE accepted but not delivered:", req.body.decode("utf-8", "replace"))
        return
    send(SOCK, build_response(req, 200, "OK"), addr)
    log("MESSAGE received:", req.body.decode("utf-8", "replace"))


def handle_refer(req, addr):
    """Blind transfer: accept it with 202 (RFC 3515 allows 202)."""
    send(SOCK, build_response(req, 202, "Accepted"), addr)
    log("REFER to", req.header("refer-to"))
    log("refer-sub:", req.header("refer-sub", "(absent)"))
    log("referred-by:", req.header("referred-by", "(absent)"))


def main():
    global SOCK
    SOCK = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ignore_udp_resets(SOCK)
    SOCK.bind(LISTEN)
    log("listening on", LISTEN)
    while True:
        try:
            data, addr = SOCK.recvfrom(65535)
        except ConnectionResetError:
            # Windows reports the previous send's ICMP error here; the socket
            # is fine and the next packet still arrives.
            log("ignored a UDP connection reset from a departed peer")
            continue
        except OSError as exc:
            log("recvfrom failed:", exc)
            continue

        if data.startswith(b"SIP/2.0"):
            status = data.split(b" ")[1].decode()
            log("<- response", status)
            if status == "200" and call_state.get("parked_reinvite") and b"m=audio" in data:
                call_state["parked_reinvite"] = False
                log("parked re-INVITE answered 200")
                continue
            if status == "200" and b"Call-ID: srv-waiting-1" in data:
                threading.Thread(target=place_parked_reinvite, daemon=True).start()
            if status == "200" and b"m=audio" in data:
                target = client_sdp_target(data)
                if target:
                    log("client answered incoming call, media", target)
                    stop = threading.Event()
                    threading.Thread(target=stream_rtp, args=(target, stop), daemon=True).start()
            continue

        try:
            req = Request(data)
        except Exception as exc:  # noqa: BLE001
            log("bad packet", exc)
            continue
        log("<-", req.method, req.uri)
        # The identity a call or text presents is what a PBX turns into the
        # caller ID, so the integration suite reads it back from here.
        if req.method in ("INVITE", "MESSAGE"):
            log("  From:", req.header("from"))
            if req.header("contact"):
                log("  Contact:", req.header("contact"))
            if req.header("p-asserted-identity"):
                log("  P-Asserted-Identity:", req.header("p-asserted-identity"))
        if req.method == "REGISTER":
            log("  From:", req.header("from"))
            handle_register(req, addr)
        elif req.method == "INVITE":
            handle_invite(req, addr)
        elif req.method == "ACK":
            cseq = req.header("cseq").split(" ")[0] if req.header("cseq") else ""
            if refusal["cseq"] and cseq == refusal["cseq"]:
                refusal["acked"].set()
                log(f"ACK for the refused INVITE (cseq {cseq}); retransmissions: {refusal['retransmits']}")
                refusal["cseq"] = None
            else:
                log("ACK")
        elif req.method == "BYE":
            handle_bye(req, addr)
        elif req.method == "REFER":
            handle_refer(req, addr)
        elif req.method == "MESSAGE":
            handle_message(req, addr)
        elif req.method == "OPTIONS":
            send(SOCK, build_response(req, 200, "OK"), addr)
        elif req.method == "CANCEL":
            send(SOCK, build_response(req, 200, "OK"), addr)
            if pending_invite["req"] is not None:
                send(
                    SOCK,
                    build_response(pending_invite["req"], 487, "Request Terminated"),
                    pending_invite["addr"],
                )
                pending_invite["req"] = None
                pending_invite["addr"] = None
                log("INVITE answered 487 after CANCEL")
        else:
            send(SOCK, build_response(req, 501, "Not Implemented"), addr)


if __name__ == "__main__":
    main()
