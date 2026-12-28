"""Temporary: what actually cuts a live connection on Windows?"""
import ctypes, socket, ssl, struct, threading
from common import *

ip = socket.getaddrinfo("www.youtube.com", 443, socket.AF_INET)[0][4][0]


def conn():
    s = ssl.create_default_context().wrap_socket(socket.create_connection((ip, 443), 5), server_hostname="www.youtube.com")
    s.settimeout(4)
    return s


def req(s):
    t = time.time()
    try:
        s.sendall(b"GET /robots.txt HTTP/1.1\r\nHost: www.youtube.com\r\nConnection: keep-alive\r\n\r\n")
        d = s.recv(65536)
        r = d[:15].decode(errors="replace") or "closed"
    except Exception as e:
        r = repr(e)[:90]
    return f"{r} {time.time()-t:.1f}s"


def fw(add, *extra):
    return run("netsh", "advfirewall", "firewall", "add" if add else "delete", "rule", "name=FBprobe", *extra)


info("firewall state", " ".join(run("netsh", "advfirewall", "show", "allprofiles", "state")[1].split())[:200])
a = conn(); info("tcp before rule", req(a))
info("add rule", fw(True, "dir=out", "action=block", "protocol=TCP", f"remoteip={ip}", "remoteport=443"))
info("tcp with firewall rule", req(a))
time.sleep(1); fw(False)
info("tcp after rule removed", req(a)); 
try: info("new tcp after rule removed", req(conn()))
except Exception as e: info("new tcp after rule removed", e)

u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.connect((ip, 443)); info("udp send before", u.send(b"x" * 1200))
fw(True, "dir=out", "action=block", "protocol=UDP", "remoteport=443")
for i in range(3):
    try: info("udp send with rule", u.send(b"x" * 1200))
    except Exception as e: info("udp send with rule", repr(e))
    time.sleep(.5)
fw(False)
try: info("udp send after", u.send(b"x" * 1200))
except Exception as e: info("udp send after", repr(e))

ipn = lambda x: struct.unpack("<I", socket.inet_aton(x))[0]
b = conn(); req(b); l, r = b.getsockname(), b.getpeername()
row = (ctypes.c_uint32 * 5)(12, ipn(l[0]), socket.htons(l[1]), ipn(r[0]), socket.htons(r[1]))
info("SetTcpEntry v4", ctypes.windll.iphlpapi.SetTcpEntry(row)); info("tcp after SetTcpEntry", req(b))


class MODULEID(ctypes.Structure):
    _fields_ = [("Length", ctypes.c_uint16), ("Type", ctypes.c_uint32), ("Guid", ctypes.c_ubyte * 16)]


import uuid
mod = MODULEID(24, 1, (ctypes.c_ubyte * 16)(*uuid.UUID("eb004a03-9b1a-11d4-9123-0050047759bc").bytes_le))
sa6 = lambda a: struct.pack("<H", 23) + struct.pack(">H", a[1]) + b"\0" * 4 + socket.inet_pton(socket.AF_INET6, a[0]) + struct.pack("<I", a[3])
srv = socket.create_server(("::1", 0), family=socket.AF_INET6)
c = socket.create_connection(srv.getsockname()[:2]); p, _ = srv.accept(); c.settimeout(2)
key = sa6(c.getsockname()) + sa6(c.getpeername()); state = ctypes.c_uint32(12)
info("Nsi v6", hex(ctypes.windll.nsi.NsiSetAllParameters(1, 2, ctypes.byref(mod), 16, key, 56, ctypes.byref(state), 4) & 0xffffffff))
try: c.send(b"hi"); info("v6 after Nsi", "still alive, peer got " + repr(p.recv(9)))
except Exception as e: info("v6 after Nsi", repr(e))

print(run("netsh", "interface", "ipv4", "show", "interfaces")[1])
t = time.time()
info("add address", run("netsh", "interface", "ipv4", "add", "address", "name=1", "address=192.0.2.66", "mask=255.255.255.255", "store=active", "skipassource=true"))
def tryit():
    s = socket.create_server(("192.0.2.66", 443)); c = socket.create_connection(("192.0.2.66", 443), 2); s.close(); c.close(); return True
info("listen and connect on it", f"ready after {wait(tryit, 8, .05)}s")
try: s80 = socket.create_server(("192.0.2.66", 80)); info("port 80 on it", "ok"); s80.close()
except Exception as e: info("port 80 on it", repr(e))
info("remove address", run("netsh", "interface", "ipv4", "delete", "address", "name=1", "address=192.0.2.66", "store=active"))
info("youtube still reachable", req(conn()))
