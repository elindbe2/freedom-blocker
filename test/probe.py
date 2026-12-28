"""Temporary: which small network changes make Firefox forget the addresses it remembers?"""
import glob, re, time
os_env = __import__("os").environ
os_env["MOZ_LOG"] = "timestamp,sync,nsNotifyAddr:5,nsHostResolver:5"
DIR = os_env["TEMP"] + r"\ffmoz"
__import__("os").makedirs(DIR, exist_ok=True)
os_env["MOZ_LOG_FILE"] = DIR + r"\moz"
from selenium import webdriver
from common import *

d = webdriver.Firefox(service=webdriver.FirefoxService(os.environ["GECKOWEBDRIVER"] + r"\geckodriver.exe"))
d.set_page_load_timeout(25)
d.get("https://www.youtube.com/")
info("logs", glob.glob(DIR + r"\*"))
log = [f for f in glob.glob(DIR + r"\*") if "child" not in f][0]
pos = 0


def news(pattern):
    global pos
    with open(log, "rb") as f:
        f.seek(pos)
        s = f.read().decode(errors="replace")
        pos = f.tell()
    out = [re.sub(r"^\S+ (\S+) UTC - \[[^\]]*\]: ", r"\1 ", l)[:170] for l in s.splitlines() if re.search(pattern, l)]
    return out


for l in news(r"(?i)ttl|lifetime|expir")[:12]:
    print("TTL  ", l)
eth = [l for l in run("netsh", "interface", "ipv4", "show", "interfaces")[1].splitlines() if "connected" in l and "Loopback" not in l and "disconnected" not in l]
idx = eth[0].split()[0]
info("adapter", eth)
A6 = "fe80::fb10:c4ed"
n = lambda *a: run("netsh", "interface", *a)
steps = [
    ("nothing", lambda: ""),
    ("v4 address on loopback", lambda: n("ipv4", "add", "address", "name=1", "address=192.0.2.66", "mask=255.255.255.255", "store=active", "skipassource=true")),
    ("remove it", lambda: n("ipv4", "delete", "address", "name=1", "address=192.0.2.66", "store=active")),
    ("v6 link-local on the adapter", lambda: n("ipv6", "add", "address", f"interface={idx}", f"address={A6}", "store=active")),
    ("poke loopback v4 setting", lambda: n("ipv4", "set", "interface", "1", "retransmittime=1001", "store=active")),
    ("remove v6", lambda: n("ipv6", "delete", "address", f"interface={idx}", f"address={A6}", "store=active")),
    ("poke loopback back", lambda: n("ipv4", "set", "interface", "1", "retransmittime=1000", "store=active")),
]
for name, act in steps:
    news("$^")
    r = act()
    time.sleep(4)
    print(f"STEP  {name}   {r}")
    for l in news(r"(?i)nsNotifyAddr|flush")[:9]:
        print("      ", l)
d.quit()
