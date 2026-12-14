#!/usr/bin/env python3
"""Minimal SIP-over-TCP/TLS server used by tests/tcp_test.sh.

Handles REGISTER (with a digest challenge), OPTIONS, INVITE/ACK/BYE and
MESSAGE, and streams a G.711 tone to the caller's RTP port.
"""

import base64
import ctypes
import hashlib
import hmac
import math
import os
import socket
import ssl
import struct
import sys
import threading
import time

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 25060
TLS = os.environ.get("TLS", "0") == "1"
CERT = os.environ.get("CERT", "/tmp/voipdialer-cert.pem")
KEY = os.environ.get("KEY", "/tmp/voipdialer-key.pem")
MEDIA_PORT = int(os.environ.get("MEDIA_PORT", "26000"))
LOG_PATH = os.environ.get("LOG", "/tmp/fake_sip_tcp.log")
CODEC = os.environ.get("CODEC", "pcmu").lower()  # pcmu | opus
SRTP = os.environ.get("SRTP", "0") == "1"
DROP_AFTER = float(os.environ.get("DROP_AFTER", "0"))
DROP_ONCE = os.environ.get("DROP_ONCE") == "1"
# Seconds after the call connects before the server sends an in-dialog
# re-INVITE that puts the caller on hold.
REINVITE_AFTER = float(os.environ.get("REINVITE_AFTER", "0"))
# Seconds after that re-INVITE is answered before the server offers a codec
# the call never settled on; the client has to refuse it with 488.
REINVITE_BAD_CODEC_AFTER = float(os.environ.get("REINVITE_BAD_CODEC_AFTER", "0"))
# Cross the caller's first re-INVITE with one of our own (glare).
GLARE = os.environ.get("GLARE", "0") == "1"
# Answer with a short RFC 4028 interval, so the caller's session refresh lands
# inside the test; the value is echoed on every 200 so the timer re-arms.
SESSION_TIMER = os.environ.get("SESSION_TIMER")
# Withhold the caller's first re-INVITE and cross it with our own offer, then
# answer it once ours has been refused: the caller's refresh is in flight.
REFRESH_GLARE = os.environ.get("REFRESH_GLARE") == "1"
# Refuse the caller's session refresh this many times with 491, as a far end
# whose own offer is in flight does; the client has to wait and try again.
REFRESH_491 = int(os.environ.get("REFRESH_491", "0"))
# Answer the caller's in-dialog re-INVITE with this status (0 = accept it).
REJECT_REINVITE = int(os.environ.get("REJECT_REINVITE", "0"))
# Swallow the caller's in-dialog re-INVITE without answering it at all, so the
# transaction runs into its own timeout.
IGNORE_REINVITE = os.environ.get("IGNORE_REINVITE") == "1"
# Refuse the initial INVITE with this status, the way a busy PBX does (0 = ring
# and answer). The caller has to ACK the refusal inside its transaction.
REJECT_CALL = int(os.environ.get("REJECT_CALL", "0"))
SRTP_LOCAL_INLINE = None

_log = open(LOG_PATH, "w", buffering=1)


def log(*args):
    print(*args, file=_log, flush=True)


def header(msg, name):
    for line in msg.split(b"\r\n")[1:]:
        if b":" in line:
            k, v = line.split(b":", 1)
            if k.strip().lower() == name.lower().encode():
                return v.strip().decode(errors="replace")
    return None


def response(req, code, reason, body=b"", extra=()):
    lines = [f"SIP/2.0 {code} {reason}"]
    for h in ("Via", "From", "To", "Call-ID", "CSeq"):
        v = header(req, h)
        if v:
            if h == "To" and "tag=" not in v:
                v += ";tag=srv1"
            lines.append(f"{h}: {v}")
    for e in extra:
        lines.append(e)
    if body:
        lines.append("Content-Type: application/sdp")
    lines.append(f"Content-Length: {len(body)}")
    return ("\r\n".join(lines) + "\r\n\r\n").encode() + body


_SRTP_SUITE = "AES_CM_128_HMAC_SHA1_80"
_crypto = None


class _AesKey(ctypes.Structure):
    _fields_ = [("rd_key", ctypes.c_uint * 60), ("rounds", ctypes.c_int)]


def _libcrypto():
    """Load libcrypto on first use, so the non-SRTP cases run without it.

    Linux names it libcrypto.so.3; a Windows Python has no such library, and
    the SRTP case is skipped there rather than failing the whole server.
    """
    global _crypto
    if _crypto is None:
        for name in ("libcrypto.so.3", "libcrypto-3-x64.dll", "libcrypto-3.dll"):
            try:
                _crypto = ctypes.CDLL(name)
                break
            except OSError:
                continue
        if _crypto is None:
            raise RuntimeError("libcrypto is required for SRTP")
    return _crypto


def _aes_block(key, block):
    """One AES-128 block, straight from libcrypto."""
    ks = _AesKey()
    crypto = _libcrypto()
    if crypto.AES_set_encrypt_key(key, 128, ctypes.byref(ks)) != 0:
        raise RuntimeError("AES_set_encrypt_key failed")
    out = ctypes.create_string_buffer(16)
    crypto.AES_encrypt(block, out, ctypes.byref(ks))
    return out.raw


class SrtpContext:
    """Minimal SRTP (AES_CM_128_HMAC_SHA1_80) for the test peer."""

    def __init__(self, keymat):
        if len(keymat) != 30:
            raise ValueError("key material must be 30 bytes")
        master, salt = keymat[:16], keymat[16:]
        self.key = self._prf(master, salt, 0x00, 16)
        self.auth = self._prf(master, salt, 0x01, 20)
        self.salt = self._prf(master, salt, 0x02, 14)
        self.roc = 0
        self.last_seq = None

    @staticmethod
    def _prf(master, salt, label, size):
        x = bytearray(salt)
        x[7] ^= label
        block = int.from_bytes(bytes(x) + b"\x00\x00", "big")
        out = b""
        while len(out) < size:
            out += _aes_block(master, (block % (1 << 128)).to_bytes(16, "big"))
            block += 1
        return out[:size]

    def _crypt(self, ssrc, index, payload):
        iv = (int.from_bytes(self.salt, "big") << 16) ^ (ssrc << 64) ^ (index << 16)
        out = bytearray(payload)
        for off in range(0, len(out), 16):
            ks = _aes_block(self.key, (iv % (1 << 128)).to_bytes(16, "big"))
            for i in range(min(16, len(out) - off)):
                out[off + i] ^= ks[i]
            iv += 1
        return bytes(out)

    def protect(self, pkt):
        seq = int.from_bytes(pkt[2:4], "big")
        if self.last_seq is not None and seq < self.last_seq and self.last_seq - seq > 0x8000:
            self.roc += 1
        self.last_seq = seq
        body = pkt[:12] + self._crypt(int.from_bytes(pkt[8:12], "big"), (self.roc << 16) | seq, pkt[12:])
        tag = hmac.new(self.auth, body + self.roc.to_bytes(4, "big"), hashlib.sha1).digest()[:10]
        return body + tag

    def unprotect(self, pkt):
        if len(pkt) < 22:
            return None
        body, tag = pkt[:-10], pkt[-10:]
        index = int.from_bytes(body[2:4], "big")  # no rollover in these short calls
        want = hmac.new(self.auth, body + (index >> 16).to_bytes(4, "big"), hashlib.sha1).digest()[:10]
        if not hmac.compare_digest(want, tag):
            return None
        return body[:12] + self._crypt(int.from_bytes(body[8:12], "big"), index, body[12:])


def parse_crypto(msg):
    """Return (suite, base64 key) from the offer's a=crypto line."""
    for line in msg.split(b"\r\n"):
        if line.lower().startswith(b"a=crypto:"):
            parts = line.decode(errors="replace").split()
            suite = parts[1] if len(parts) > 1 else ""
            for part in parts[1:]:
                if part.startswith("inline:"):
                    return suite, part[len("inline:"):].split("|")[0]
    return None, None


def client_media(msg):
    ip, port = None, 0
    for line in msg.split(b"\r\n"):
        if line.startswith(b"c=IN IP4 "):
            ip = line.split()[-1].decode()
        if line.startswith(b"m=audio "):
            port = int(line.split()[1].split(b"/")[0])
    return ip or "127.0.0.1", port


def answer_sdp():
    proto = "RTP/SAVP" if SRTP_LOCAL_INLINE else "RTP/AVP"
    crypto = (
        f"a=crypto:1 {_SRTP_SUITE} inline:{SRTP_LOCAL_INLINE}\r\n" if SRTP_LOCAL_INLINE else ""
    )
    if CODEC == "opus":
        media = (
            f"m=audio {MEDIA_PORT} {proto} 111 101\r\n"
            "a=rtpmap:111 opus/48000/2\r\n"
            "a=fmtp:111 stereo=0;sprop-stereo=0;useinbandfec=1\r\n"
            "a=rtpmap:101 telephone-event/8000\r\n" + crypto +
            "a=sendrecv\r\n"
        )
    else:
        media = (
            f"m=audio {MEDIA_PORT} {proto} 0 101\r\n"
            "a=rtpmap:0 PCMU/8000\r\n"
            "a=rtpmap:101 telephone-event/8000\r\n" + crypto +
            "a=sendrecv\r\n"
        )
    return (
        "v=0\r\n"
        "o=- 1 1 IN IP4 127.0.0.1\r\n"
        "s=fake\r\n"
        "c=IN IP4 127.0.0.1\r\n"
        "t=0 0\r\n" + media
    ).encode()


def opus_tone():
    """Encode one 20 ms 440 Hz frame with libopus (48 kHz mono)."""
    lib = None
    for name in ("libopus.so.0", "opus.dll"):
        try:
            lib = ctypes.CDLL(name)
            break
        except OSError:
            continue
    if lib is None:
        raise RuntimeError("libopus is required for the opus case")
    lib.opus_encoder_create.restype = ctypes.c_void_p
    lib.opus_encoder_create.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
    lib.opus_encode.restype = ctypes.c_int32
    lib.opus_encode.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int16), ctypes.c_int,
                                ctypes.POINTER(ctypes.c_ubyte), ctypes.c_int32]

    err = ctypes.c_int(0)
    enc = lib.opus_encoder_create(48000, 1, 2048, ctypes.byref(err))
    if not enc or err.value != 0:
        raise RuntimeError(f"opus_encoder_create failed: {err.value}")
    pcm = (ctypes.c_int16 * 960)()
    for i in range(960):
        pcm[i] = int(9000 * math.sin(2 * math.pi * 440 * i / 48000))
    out = (ctypes.c_ubyte * 4000)()
    n = lib.opus_encode(enc, pcm, 960, out, 4000)
    if n < 0:
        raise RuntimeError(f"opus_encode failed: {n}")
    return bytes(out[:n])


def lin2ulaw(sample):
    BIAS, CLIP = 0x84, 32635
    sign = 0x80 if sample < 0 else 0
    s = min(abs(sample), CLIP) + BIAS
    exp = 7
    mask = 0x4000
    while exp > 0 and not (s & mask):
        exp -= 1
        mask >>= 1
    mant = (s >> (exp + 3)) & 0x0F
    return (~(sign | (exp << 4) | mant)) & 0xFF


TONE = bytes(
    lin2ulaw(int(9000 * math.sin(2 * 3.14159265 * 440 * i / 8000)))
    for i in range(160)
)
try:
    OPUS_TONE = opus_tone() if CODEC == "opus" else b""
except RuntimeError as exc:
    print(f"fake sip tcp: {exc}", file=sys.stderr)
    raise SystemExit(1)


class Media:
    def __init__(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", MEDIA_PORT))
        self.sock.settimeout(0.2)
        self.target = None
        self.seq = 0
        self.ts = 0
        self.recv_count = 0
        self.energy = 0
        self.streaming = False
        self.srtp_tx = None
        self.srtp_rx = None
        self.running = True
        threading.Thread(target=self._rx, daemon=True).start()
        threading.Thread(target=self._tx, daemon=True).start()

    def _rx(self):
        while self.running:
            try:
                data, _ = self.sock.recvfrom(2048)
            except socket.timeout:
                continue
            except OSError:
                return
            if self.srtp_rx is not None:
                data = self.srtp_rx.unprotect(data)
                if data is None:
                    log("srtp: dropped an unauthenticated packet")
                    continue
            if len(data) > 12:
                self.recv_count += 1
                if self.recv_count == 1:
                    log(f"first rtp pt {data[1] & 0x7f} len {len(data) - 12}")
                payload = data[12:]
                self.energy += sum(abs(b - 128) for b in payload)

    def _tx(self):
        payload = OPUS_TONE if CODEC == "opus" else TONE
        pt = 111 if CODEC == "opus" else 0
        step = 960 if CODEC == "opus" else 160
        while self.running:
            if self.streaming and self.target:
                hdr = struct.pack("!BBHII", 0x80, pt, self.seq & 0xFFFF, self.ts & 0xFFFFFFFF, 0x1234)
                data = hdr + payload
                if self.srtp_tx is not None:
                    data = self.srtp_tx.protect(data)
                try:
                    self.sock.sendto(data, self.target)
                except OSError:
                    pass
                self.seq += 1
                self.ts += step
            time.sleep(0.02)

    def stop(self):
        self.running = False
        self.sock.close()


MEDIA = None


def session_timer_extra():
    """Echo our short session timer, which is what re-arms the caller's."""
    return [f"Session-Expires: {SESSION_TIMER};refresher=uac"] if SESSION_TIMER else []


def cseq_of(msg):
    """The CSeq number of a request or response, as a string."""
    value = header(msg, "CSeq") or ""
    return value.split()[0] if value else "?"


def caller_direction(msg):
    """The SDP direction on a request: sendonly/inactive mean a held call."""
    body = msg.split(b"\r\n\r\n", 1)[-1]
    if b"a=sendonly" in body:
        return "sendonly"
    if b"a=inactive" in body:
        return "inactive"
    return "sendrecv"


def hold_invite(dialog, cseq, branch):
    """An in-dialog re-INVITE from the far end that holds the caller."""
    body = answer_sdp().replace(b"a=sendrecv", b"a=sendonly")
    lines = [
        f"INVITE {dialog['contact']} SIP/2.0",
        f"Via: SIP/2.0/TCP 127.0.0.1:{PORT};branch={branch}",
        f"From: {dialog['to']};tag=srv1",
        f"To: {dialog['from']}",
        f"Call-ID: {dialog['call_id']}",
        f"CSeq: {cseq} INVITE",
        f"Contact: <sip:1002@127.0.0.1:{PORT}>",
        "Content-Type: application/sdp",
        f"Content-Length: {len(body)}",
    ]
    return ("\r\n".join(lines) + "\r\n\r\n").encode() + body


def send_reinvite(send, dialog):
    """An in-dialog re-INVITE that holds the caller, after a delay."""
    time.sleep(REINVITE_AFTER)
    log("sending re-INVITE (hold)")
    send(hold_invite(dialog, 2, "z9hG4bK-reinv1"))


def send_hold_retry(send, state, dialog):
    """Our own offer again, after the caller refused the overlapping one."""
    time.sleep(1.5)
    state["retry_invite"] = True
    log("sending re-INVITE (hold retry)")
    send(hold_invite(dialog, 3, "z9hG4bK-glare2"))


def send_bad_codec_reinvite(send, state, dialog):
    """A re-INVITE that drops the call's codec: it has to be refused."""
    time.sleep(REINVITE_BAD_CODEC_AFTER)
    body = (
        "v=0\r\n"
        "o=- 5 5 IN IP4 127.0.0.1\r\n"
        "s=fake\r\n"
        "c=IN IP4 127.0.0.1\r\n"
        "t=0 0\r\n"
        f"m=audio {MEDIA_PORT} RTP/AVP 111\r\n"
        "a=rtpmap:111 opus/48000/2\r\n"
        "a=sendrecv\r\n"
    ).encode()
    lines = [
        f"INVITE {dialog['contact']} SIP/2.0",
        f"Via: SIP/2.0/TCP 127.0.0.1:{PORT};branch=z9hG4bK-reinv2",
        f"From: {dialog['to']};tag=srv1",
        f"To: {dialog['from']}",
        f"Call-ID: {dialog['call_id']}",
        "CSeq: 3 INVITE",
        f"Contact: <sip:1002@127.0.0.1:{PORT}>",
        "Content-Type: application/sdp",
        f"Content-Length: {len(body)}",
    ]
    state["badcodec"] = True
    log("sending re-INVITE (bad codec)")
    send(("\r\n".join(lines) + "\r\n\r\n").encode() + body)


def glare_invite(dialog):
    """Our own re-INVITE, sent while the caller's is still unanswered."""
    body = answer_sdp()
    lines = [
        f"INVITE {dialog['contact']} SIP/2.0",
        f"Via: SIP/2.0/TCP 127.0.0.1:{PORT};branch=z9hG4bK-glare",
        f"From: {dialog['to']};tag=srv1",
        f"To: {dialog['from']}",
        f"Call-ID: {dialog['call_id']}",
        "CSeq: 2 INVITE",
        f"Contact: <sip:1002@127.0.0.1:{PORT}>",
        "Content-Type: application/sdp",
        f"Content-Length: {len(body)}",
    ]
    return ("\r\n".join(lines) + "\r\n\r\n").encode() + body


def handle(msg, send, state):
    first = msg.split(b"\r\n")[0].decode(errors="replace")
    log("<-", first)

    if first.startswith("SIP/2.0"):
        cseq = header(msg, "CSeq") or ""
        if state.get("badcodec") and cseq.endswith("INVITE"):
            log(f"codec re-INVITE answered {first.split()[1]}")
            state.pop("badcodec")
            return
        if state.get("glare_invite") and cseq.endswith("INVITE"):
            code = first.split()[1]
            log(f"our glare re-INVITE answered {code}")
            state.pop("glare_invite")
            pending = state.pop("pending_refresh", None)
            if pending is not None:
                send(
                    response(
                        pending, 200, "OK", body=answer_sdp(), extra=session_timer_extra()
                    )
                )
                log("caller's refresh answered after our offer backed out")
                threading.Thread(
                    target=send_hold_retry,
                    args=(send, state, state["glare_dialog"]),
                    daemon=True,
                ).start()
            return
        if state.get("retry_invite") and cseq.endswith("INVITE"):
            code = first.split()[1]
            log(f"hold retry answered {code}")
            state.pop("retry_invite")
            if code == "200":
                ack = [
                    f"ACK {state['glare_dialog']['contact']} SIP/2.0",
                    f"Via: SIP/2.0/TCP 127.0.0.1:{PORT};branch=z9hG4bK-glare2ack",
                    f"From: {header(msg, 'From')}",
                    f"To: {header(msg, 'To')}",
                    f"Call-ID: {header(msg, 'Call-ID')}",
                    "CSeq: 3 ACK",
                    "Content-Length: 0",
                ]
                send(("\r\n".join(ack) + "\r\n\r\n").encode())
                log("ACK sent for the hold retry")
            return
        if state.get("reinvite") and cseq.endswith("INVITE"):
            code = first.split()[1]
            log(f"re-INVITE answered {code}")
            if code == "200":
                dialog = state.pop("reinvite")
                ack = [
                    f"ACK {dialog['contact']} SIP/2.0",
                    f"Via: SIP/2.0/TCP 127.0.0.1:{PORT};branch=z9hG4bK-reinv1ack",
                    f"From: {header(msg, 'From')}",
                    f"To: {header(msg, 'To')}",
                    f"Call-ID: {header(msg, 'Call-ID')}",
                    "CSeq: 2 ACK",
                    "Content-Length: 0",
                ]
                send(("\r\n".join(ack) + "\r\n\r\n").encode())
                log("ACK sent for re-INVITE")
                if REINVITE_BAD_CODEC_AFTER > 0:
                    threading.Thread(
                        target=send_bad_codec_reinvite, args=(send, state, dialog), daemon=True
                    ).start()
        return

    method = first.split()[0]

    if method == "REGISTER":
        if header(msg, "Authorization") or header(msg, "Proxy-Authorization"):
            log("digest accepted")
            send(response(msg, 200, "OK"))
        else:
            send(
                response(
                    msg,
                    401,
                    "Unauthorized",
                    extra=['WWW-Authenticate: Digest realm="test", nonce="abc123", qop="auth"'],
                )
            )
    elif method == "OPTIONS":
        send(response(msg, 200, "OK"))
    elif method == "INVITE":
        global SRTP_LOCAL_INLINE
        if ";tag=" in (header(msg, "To") or ""):
            # In-dialog: the caller re-anchoring or holding. Take the new
            # media address and answer in place.
            if GLARE and not state.get("glared"):
                state["glared"] = True
                state["glare_invite"] = True
                dialog = {
                    "contact": header(msg, "Contact") or "sip:1001@127.0.0.1",
                    "from": header(msg, "From") or "",
                    "to": (header(msg, "To") or "").split(";tag=")[0],
                    "call_id": header(msg, "Call-ID") or "",
                }
                log("glare: crossing the caller's re-INVITE with our own")
                send(glare_invite(dialog))
                send(response(msg, 491, "Request Pending"))
                log("answered the caller's re-INVITE 491")
                state["expect_ack"] = cseq_of(msg)
                return
            if IGNORE_REINVITE:
                log("ignoring the caller's re-INVITE: no answer")
                return
            if REJECT_REINVITE:
                send(response(msg, REJECT_REINVITE, "Request Terminated"))
                log(f"caller's re-INVITE answered {REJECT_REINVITE}")
                state["expect_ack"] = cseq_of(msg)
                return
            direction = caller_direction(msg)
            cseq_num = cseq_of(msg)
            log(f"caller's re-INVITE ({direction}) cseq {cseq_num}")
            if REFRESH_491 > state.get("refresh_491s", 0):
                state["refresh_491s"] = state.get("refresh_491s", 0) + 1
                send(response(msg, 491, "Request Pending"))
                log(f"answered the caller's refresh 491 (cseq {cseq_num})")
                state["expect_ack"] = cseq_num
                return
            if REFRESH_GLARE and not state.get("refresh_glared"):
                # Hold the caller's offer unanswered and cross it with our own:
                # the caller has a session refresh in flight, so its answer to
                # ours has to be 491 and the two cannot be applied at once.
                state["refresh_glared"] = True
                state["glare_invite"] = True
                state["pending_refresh"] = msg
                state["glare_dialog"] = {
                    "contact": header(msg, "Contact") or "sip:1001@127.0.0.1",
                    "from": header(msg, "From") or "",
                    "to": (header(msg, "To") or "").split(";tag=")[0],
                    "call_id": header(msg, "Call-ID") or "",
                }
                log("refresh glare: crossing it with our own offer")
                send(hold_invite(state["glare_dialog"], 2, "z9hG4bK-glare"))
                return
            ip, port = client_media(msg)
            if port:
                MEDIA.target = (ip, port)
            send(response(msg, 200, "OK", body=answer_sdp(), extra=session_timer_extra()))
            log(f"re-INVITE accepted (cseq {cseq_num})")
            return
        if REJECT_CALL:
            # A refused call is ACKed by the caller's transaction, not by the
            # ACK that follows a 2xx: without it a UDP far end keeps sending
            # the refusal until its timer F fires.
            reason = "Busy Here" if REJECT_CALL == 486 else "Rejected"
            send(response(msg, REJECT_CALL, reason))
            log(f"call refused {REJECT_CALL} {reason}")
            state["expect_ack"] = cseq_of(msg)
            return
        SRTP_LOCAL_INLINE = None
        if SRTP:
            suite, remote_key = parse_crypto(msg)
            if remote_key:
                try:
                    our = os.urandom(16) + os.urandom(14)
                    SRTP_LOCAL_INLINE = base64.b64encode(our).decode()
                    MEDIA.srtp_rx = SrtpContext(our)  # decrypt what the caller sends
                    MEDIA.srtp_tx = SrtpContext(base64.b64decode(remote_key))  # encrypt to the caller
                    log(f"srtp negotiated {suite}")
                except Exception as exc:
                    log("srtp error:", exc)
                    SRTP_LOCAL_INLINE = None
            else:
                log("srtp: invite had no inline key")
        send(response(msg, 100, "Trying"))
        send(response(msg, 180, "Ringing"))
        ip, port = client_media(msg)
        MEDIA.target = (ip, port)
        MEDIA.streaming = True
        log(f"media target {ip}:{port}")
        send(response(msg, 200, "OK", body=answer_sdp(), extra=session_timer_extra()))
        state["in_call"] = True
        if REINVITE_AFTER > 0 and "reinvite" not in state:
            dialog = {
                "contact": header(msg, "Contact") or "sip:1001@127.0.0.1",
                "from": header(msg, "From") or "",
                "to": header(msg, "To") or "",
                "call_id": header(msg, "Call-ID") or "",
            }
            state["reinvite"] = dialog
            threading.Thread(target=send_reinvite, args=(send, dialog), daemon=True).start()
    elif method == "ACK":
        log("ACK received")
        want = state.get("expect_ack")
        if want and cseq_of(msg) == want:
            state.pop("expect_ack", None)
            log(f"ACK for the refused INVITE (cseq {want})")
    elif method == "BYE":
        MEDIA.streaming = False
        send(response(msg, 200, "OK"))
        state["in_call"] = False
    elif method == "MESSAGE":
        body = msg.split(b"\r\n\r\n", 1)[-1]
        log("MESSAGE", body.decode(errors="replace"))
        send(response(msg, 200, "OK"))
    elif method == "CANCEL":
        send(response(msg, 200, "OK"))
    else:
        send(response(msg, 200, "OK"))


def serve(conn, state):
    buf = b""
    lock = threading.Lock()

    def send(data):
        with lock:
            conn.sendall(data)

    while True:
        try:
            chunk = conn.recv(4096)
        except (ConnectionResetError, OSError):
            return
        if not chunk:
            return
        buf += chunk
        while True:
            end = buf.find(b"\r\n\r\n")
            if end < 0:
                break
            head = buf[: end + 4]
            length = 0
            for line in head.split(b"\r\n"):
                if line.lower().startswith(b"content-length:"):
                    try:
                        length = int(line.split(b":", 1)[1].strip() or 0)
                    except ValueError:
                        length = 0
            total = end + 4 + length
            if len(buf) < total:
                break
            msg, buf = buf[:total], buf[total:]
            if msg.strip(b"\r\n"):
                try:
                    handle(msg, send, state)
                except Exception as exc:  # keep the server alive
                    log("error:", exc)


def main():
    global MEDIA
    MEDIA = Media()

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", PORT))
    srv.listen(4)

    if TLS:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(CERT, KEY)
        srv = ctx.wrap_socket(srv, server_side=True)

    log(f"listening on {PORT} tls={TLS}")
    dropped = False
    while True:
        try:
            conn, _ = srv.accept()
        except OSError:
            break
        log("TLS handshake ok" if TLS else "TCP connected", "rtp so far:", MEDIA.recv_count)
        if DROP_AFTER > 0 and not (DROP_ONCE and dropped):
            dropped = True

            def dropper(c=conn, delay=DROP_AFTER):
                time.sleep(delay)
                log(f"dropping connection after {delay}s")
                try:
                    c.shutdown(socket.SHUT_RDWR)
                except Exception:
                    pass
                try:
                    c.close()
                except Exception:
                    pass
            threading.Thread(target=dropper, daemon=True).start()
        try:
            serve(conn, {})
        finally:
            try:
                conn.close()
            except OSError:
                pass
        log("connection closed", "rtp received:", MEDIA.recv_count)


if __name__ == "__main__":
    main()
