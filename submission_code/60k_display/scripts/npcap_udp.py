"""Targeted Ethernet/UDP transport through an installed Windows Npcap driver.

Does not change IP addresses, routes, or adapter configuration. Packet capture
is restricted to the selected adapter and the board's ARP replies.
"""
import ctypes as c
import ipaddress
import os
import socket
import struct
import time


def checksum(data):
    if len(data) & 1:
        data += b"\0"
    total = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    while total >> 16:
        total = (total & 65535) + (total >> 16)
    return (~total) & 65535


def mac_bytes(value):
    result = bytes.fromhex(value.replace(":", "").replace("-", ""))
    if len(result) != 6:
        raise ValueError("MAC address requires six bytes")
    return result


class Device(c.Structure):
    pass
Device._fields_ = [("next", c.POINTER(Device)), ("name", c.c_char_p),
                   ("description", c.c_char_p), ("addresses", c.c_void_p), ("flags", c.c_uint)]


class Header(c.Structure):
    _fields_ = [("seconds", c.c_long), ("microseconds", c.c_long),
                ("caplen", c.c_uint), ("length", c.c_uint)]


def library():
    if os.name != "nt":
        raise OSError("Npcap transport requires Windows")
    directory = os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32", "Npcap")
    directory_handle = os.add_dll_directory(directory)
    dll = c.CDLL(os.path.join(directory, "wpcap.dll"))
    dll._directory_handle = directory_handle
    dll.pcap_findalldevs.argtypes = [c.POINTER(c.POINTER(Device)), c.c_char_p]
    dll.pcap_freealldevs.argtypes = [c.POINTER(Device)]
    dll.pcap_open_live.argtypes = [c.c_char_p, c.c_int, c.c_int, c.c_int, c.c_char_p]
    dll.pcap_open_live.restype = c.c_void_p
    dll.pcap_setnonblock.argtypes = [c.c_void_p, c.c_int, c.c_char_p]
    dll.pcap_sendpacket.argtypes = [c.c_void_p, c.c_void_p, c.c_int]
    dll.pcap_next_ex.argtypes = [c.c_void_p, c.POINTER(c.POINTER(Header)), c.POINTER(c.POINTER(c.c_ubyte))]
    dll.pcap_geterr.argtypes = [c.c_void_p]
    dll.pcap_geterr.restype = c.c_char_p
    dll.pcap_close.argtypes = [c.c_void_p]
    dll.pcap_datalink.argtypes = [c.c_void_p]
    return dll


def devices(dll=None):
    dll = dll or library()
    head = c.POINTER(Device)()
    err = c.create_string_buffer(256)
    if dll.pcap_findalldevs(c.byref(head), err):
        raise OSError(err.value.decode(errors="replace"))
    result = []
    try:
        current = head
        while current:
            d = current.contents
            result.append((d.name.decode(), (d.description or b"").decode(errors="replace")))
            current = d.next
    finally:
        dll.pcap_freealldevs(head)
    return result


def udp_frame(payload, source_mac, target_mac, source_ip, target_ip, port=5004, sequence=0):
    sip = ipaddress.IPv4Address(source_ip).packed
    dip = ipaddress.IPv4Address(target_ip).packed
    udp = struct.pack("!HHHH", 49152, port, len(payload) + 8, 0)
    ucs = checksum(sip + dip + struct.pack("!BBH", 0, 17, len(udp) + len(payload)) + udp + payload)
    udp = udp[:6] + struct.pack("!H", ucs or 65535) + payload
    iph = struct.pack("!BBHHHBBH4s4s", 0x45, 0, len(udp) + 20, sequence & 65535, 0x4000, 64, 17, 0, sip, dip)
    iph = iph[:10] + struct.pack("!H", checksum(iph)) + iph[12:]
    frame = target_mac + source_mac + b"\x08\x00" + iph + udp
    return frame.ljust(60, b"\0")


class NpcapUDP:
    def __init__(self, selector, source_mac, source_ip, target_ip="192.168.1.60", target_mac="02:00:00:00:00:60", port=5004):
        self.dll = library()
        matches = [(name, desc) for name, desc in devices(self.dll)
                   if selector.lower() in name.lower() or selector.lower() in desc.lower()]
        if len(matches) != 1:
            raise ValueError("Adapter selection must match exactly one device: %r" % matches)
        self.device, self.description = matches[0]
        self.source_mac = mac_bytes(source_mac)
        self.target_mac = mac_bytes(target_mac)
        self.source_ip = str(ipaddress.IPv4Address(source_ip))
        self.target_ip = str(ipaddress.IPv4Address(target_ip))
        if not 1 <= port <= 65535:
            raise ValueError("UDP port out of range")
        self.port = port
        self.sequence = 0
        err = c.create_string_buffer(256)
        self.handle = self.dll.pcap_open_live(self.device.encode(), 2048, 0, 10, err)
        if not self.handle:
            raise OSError(err.value.decode(errors="replace"))
        if self.dll.pcap_datalink(self.handle) != 1:
            self.close()
            raise OSError("Selected adapter does not expose Ethernet frames")
        if self.dll.pcap_setnonblock(self.handle, 1, err):
            self.close()
            raise OSError(err.value.decode(errors="replace"))

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()

    def close(self):
        if self.handle:
            self.dll.pcap_close(self.handle)
            self.handle = None

    def send_frame(self, frame):
        if self.dll.pcap_sendpacket(self.handle, frame, len(frame)):
            raise OSError(self.dll.pcap_geterr(self.handle).decode(errors="replace"))

    def send(self, payload):
        self.send_frame(udp_frame(payload, self.source_mac, self.target_mac,
                                  self.source_ip, self.target_ip, self.port, self.sequence))
        self.sequence += 1
        return len(payload)

    def receive(self, timeout=0.0):
        """Return one captured Ethernet frame, or None when timeout expires."""
        record = self.receive_with_timestamp(timeout)
        return record[0] if record is not None else None

    def receive_with_timestamp(self, timeout=0.0):
        """Return (frame, driver Unix timestamp), retaining Npcap capture time."""
        if timeout < 0:
            raise ValueError("timeout must be non-negative")
        end = time.perf_counter() + timeout
        while True:
            head = c.POINTER(Header)()
            data = c.POINTER(c.c_ubyte)()
            status = self.dll.pcap_next_ex(self.handle, c.byref(head), c.byref(data))
            if status == -1:
                raise OSError(self.dll.pcap_geterr(self.handle).decode(errors="replace"))
            if status == 1:
                header = head.contents
                return (c.string_at(data, header.caplen),
                        header.seconds + header.microseconds / 1_000_000.0)
            if time.perf_counter() >= end:
                return None
            time.sleep(min(0.001, max(0.0, end - time.perf_counter())))

    def arp_probe(self, timeout=3.0):
        sip = ipaddress.IPv4Address(self.source_ip).packed
        dip = ipaddress.IPv4Address(self.target_ip).packed
        request = (b"\xff" * 6 + self.source_mac + b"\x08\x06" +
                   struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1) +
                   self.source_mac + sip + b"\0" * 6 + dip).ljust(60, b"\0")
        end = time.perf_counter() + timeout
        next_send = 0.0
        queries = 0
        while time.perf_counter() < end:
            now = time.perf_counter()
            if now >= next_send:
                self.send_frame(request)
                queries += 1
                next_send = now + 0.3
            head = c.POINTER(Header)()
            data = c.POINTER(c.c_ubyte)()
            status = self.dll.pcap_next_ex(self.handle, c.byref(head), c.byref(data))
            if status == -1:
                raise OSError(self.dll.pcap_geterr(self.handle).decode(errors="replace"))
            if status == 1:
                frame = c.string_at(data, head.contents.caplen)
                if (len(frame) >= 42 and frame[12:14] == b"\x08\x06" and
                    frame[20:22] == b"\0\x02" and frame[28:32] == dip and
                    frame[38:42] == sip and frame[32:38] == self.source_mac and
                    frame[22:28] == self.target_mac and frame[:6] == self.source_mac):
                    return {"arp_reply_hex": frame.hex(), "queries": queries,
                            "board_mac": frame[22:28].hex(":"), "board_ip": self.target_ip}
            else:
                time.sleep(0.001)
        return {"arp_reply_hex": None, "queries": queries, "board_mac": None, "board_ip": self.target_ip}


if __name__ == "__main__":
    import argparse, datetime, json
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--adapter", default="ASIX")
    p.add_argument("--source-mac", required=True)
    p.add_argument("--source-ip", required=True)
    p.add_argument("--ip", default="192.168.1.60")
    p.add_argument("--timeout", type=float, default=3)
    p.add_argument("--report")
    a = p.parse_args()
    with NpcapUDP(a.adapter, a.source_mac, a.source_ip, a.ip) as nic:
        result = nic.arp_probe(a.timeout)
        result.update(time=datetime.datetime.now().isoformat(), device=nic.device,
                      description=nic.description, source_mac=a.source_mac, source_ip=a.source_ip,
                      scope="Actual Ethernet ARP request/reply; does not prove HDMI or UDP acceptance")
    text = json.dumps(result, indent=2)
    print(text)
    if a.report:
        from pathlib import Path
        Path(a.report).write_text(text + "\n", encoding="utf-8")
    raise SystemExit(0 if result["arp_reply_hex"] else 1)
