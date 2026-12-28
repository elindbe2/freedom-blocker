"""Temporary: which small network changes make Firefox forget the addresses it remembers?"""
import ctypes, struct, time
from selenium import webdriver
from common import *

o = webdriver.FirefoxOptions()
o.add_argument("-remote-allow-system-access")
d = webdriver.Firefox(options=o, service=webdriver.FirefoxService(os.environ["GECKOWEBDRIVER"] + r"\geckodriver.exe"))
d.set_page_load_timeout(25)
d.set_script_timeout(8)
d.get("https://www.youtube.com/")
d.set_context("chrome")
info("prefs", d.execute_script("""
return ['network.notify.','network.dnsCache','network.dns.get','network.dns.max','network.http.network-changed','network.manage']
 .flatMap(p=>Services.prefs.getBranch(p).getChildList('').map(n=>{const k=p+n,t=Services.prefs.getPrefType(k);
 return k+'='+(t==128?Services.prefs.getBoolPref(k):t==64?Services.prefs.getIntPref(k):Services.prefs.getStringPref(k))}))"""))
d.execute_script("""window.fbEv=[];window.fbObs={observe(s,t,x){window.fbEv.push(t.replace('network:','')+':'+x)}};
for(const t of ['network:link-status-changed','network:link-type-changed','network:networkid-changed','network:offline-status-changed'])
 Services.obs.addObserver(window.fbObs,t)""")
STATE = """const done=arguments[arguments.length-1],ev=window.fbEv.splice(0);
Cc['@mozilla.org/network/dashboard;1'].getService(Ci.nsIDashboard).requestDNSInfo(r=>done(
 [ev.join(', ')||'no events', r.entries.length+' remembered',
  r.entries.filter(e=>e.hostname=='www.youtube.com').map(e=>JSON.stringify(e).slice(0,260)).join(' ')]))"""
rows = [l.split() for l in run("netsh", "interface", "ipv4", "show", "interfaces")[1].splitlines() if " connected" in l and "Loopback" not in l]
idx = int(rows[0][0])
info("adapters", rows)
n = lambda *a: run("netsh", "interface", *a)
A6 = "fe80::fb10:c4ed"


def v4(add):
    """192.0.2.67/32 on the real adapter, through the API, which leaves DHCP alone."""
    row = ctypes.create_string_buffer(80)
    api = ctypes.windll.iphlpapi
    api.InitializeUnicastIpAddressEntry(row)
    struct.pack_into("<HH4B", row, 0, 2, 0, 192, 0, 2, 67)
    struct.pack_into("<I", row, 40, idx)
    struct.pack_into("<BB", row, 60, 32, 1)
    return (api.CreateUnicastIpAddressEntry if add else api.DeleteUnicastIpAddressEntry)(row)


poke = lambda i, ms: n("ipv4", "set", "interface", str(i), f"retransmittime={ms}", "store=active")
steps = [
    ("nothing", lambda: ""),
    ("v4 on loopback", lambda: n("ipv4", "add", "address", "name=1", "address=192.0.2.66", "mask=255.255.255.255", "store=active", "skipassource=true")),
    ("remove it", lambda: n("ipv4", "delete", "address", "name=1", "address=192.0.2.66", "store=active")),
    ("v6 on the adapter", lambda: n("ipv6", "add", "address", f"interface={idx}", f"address={A6}", "store=active")),
    ("poke loopback", lambda: poke(1, 1001)),
    ("poke the adapter", lambda: poke(idx, 1001)),
    ("remove v6", lambda: n("ipv6", "delete", "address", f"interface={idx}", f"address={A6}", "store=active")),
    ("poke both back", lambda: (poke(1, 1000), poke(idx, 1000))),
    ("v4 on the adapter", lambda: v4(True)),
    ("remove v4", lambda: v4(False)),
]
for name, act in steps:
    r = act()
    time.sleep(3.5)
    print(f"STEP  {name}   {r}   {d.execute_async_script(STATE)}", flush=True)
info("still DHCP", [l.strip() for l in run("ipconfig", "/all")[1].splitlines() if "DHCP Enabled" in l])
d.quit()
