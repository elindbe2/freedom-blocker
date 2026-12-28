"""Temporary: python test/probe.py doh|long|net"""
import ctypes, struct, time
from selenium import webdriver
from common import *

LIST = "Things to do besides YouTube"


def firefox(**prefs):
    o = webdriver.FirefoxOptions()
    for k, v in prefs.items():
        o.set_preference(k.replace("__", "-").replace("_", "."), v)
    d = webdriver.Firefox(options=o, service=webdriver.FirefoxService(
        os.environ["GECKOWEBDRIVER"] + r"\geckodriver.exe", service_args=["--allow-system-access"]))
    d.set_page_load_timeout(12)
    d.set_script_timeout(8)
    return d


def visit(d, url):
    try:
        d.get(url)
        return d.title
    except Exception as e:
        return "ERROR " + str(e).split("\n")[0][:110]


def chrome_js(d, js):
    d.set_context("chrome")
    try:
        return d.execute_async_script(js)
    except Exception as e:
        return repr(e)[:150]
    finally:
        d.set_context("content")


DNS = """const done=arguments[arguments.length-1];
Cc['@mozilla.org/network/dashboard;1'].getService(Ci.nsIDashboard).requestDNSInfo(r=>done(
 r.entries.filter(e=>/youtu/.test(e.hostname)&&e.family).map(e=>e.hostname+' '+e.hostaddr.slice(0,2)+' '+e.expiration+'s trr='+e.trr)))"""


def doh():
    for mode, uri in [(2, "https://mozilla.cloudflare-dns.com/dns-query"), (3, "https://mozilla.cloudflare-dns.com/dns-query"), (0, "")]:
        d = firefox(network_trr_mode=mode, network_trr_uri=uri)
        info(f"mode {mode} before", [visit(d, "https://example.com/"), visit(d, "https://www.youtube.com/"), chrome_js(d, DNS)])
        api("start", {"minutes": 30})
        time.sleep(1)
        for u in ["https://youtu.be/jNQXAC9IVRw", "https://m.youtube.com/", "https://music.youtube.com/"]:
            info(f"mode {mode} {u}", visit(d, u))
        info(f"mode {mode} remembers", chrome_js(d, DNS))
        api("stop", {})
        d.quit()


def long():
    d = firefox()
    info("before", visit(d, "https://www.youtube.com/"))
    api("start", {"minutes": 30})
    t = time.time()
    n = 0
    while time.time() - t < 420:
        n += 1
        title = visit(d, "https://www.youtube.com/")
        how = "visit"
        if title != LIST and n % 3 == 0:
            how = "hard reload"
            chrome_js(d, "gBrowser.reloadWithFlags(Ci.nsIWebNavigation.LOAD_FLAGS_BYPASS_CACHE);setTimeout(arguments[arguments.length-1],4000)")
            title = d.title
        info(f"{time.time() - t:.0f}s {how}", [title, chrome_js(d, DNS)])
        if title == LIST:
            break
        time.sleep(4)
    api("stop", {})
    t = time.time()
    while time.time() - t < 90 and d.title == LIST:
        if n == n and "ours" not in globals():
            globals()["ours"] = visit(d, "https://www.youtube.com/")
        time.sleep(.5)
    info("after stopping", [d.title, f"{time.time() - t:.1f}s"])
    d.quit()


def net():
    d = firefox(network_manage__offline__status=True)
    visit(d, "https://www.youtube.com/")
    d.set_context("chrome")
    info("pref", d.execute_script("return Services.prefs.getBoolPref('network.manage-offline-status')"))
    d.execute_script("""window.fbEv=[];window.fbObs={observe(s,t,x){window.fbEv.push(t.replace('network:','')+':'+x)}};
    for(const t of ['network:link-status-changed','network:link-type-changed','network:networkid-changed','network:offline-status-changed'])
     Services.obs.addObserver(window.fbObs,t)""")
    state = """const done=arguments[arguments.length-1],ev=window.fbEv.splice(0);
    Cc['@mozilla.org/network/dashboard;1'].getService(Ci.nsIDashboard).requestDNSInfo(r=>done([ev.join(', ')||'no events',r.entries.length+' remembered']))"""
    rows = [l.split() for l in run("netsh", "interface", "ipv4", "show", "interfaces")[1].splitlines() if " connected" in l and "Loopback" not in l]
    idx = int(rows[0][0])
    n = lambda *a: run("netsh", "interface", *a)

    def v4(add):
        row = ctypes.create_string_buffer(80)
        api_ = ctypes.windll.iphlpapi
        api_.InitializeUnicastIpAddressEntry(row)
        struct.pack_into("<HH4B", row, 0, 2, 0, 192, 0, 2, 67)
        struct.pack_into("<I", row, 40, idx)
        struct.pack_into("<BB", row, 60, 32, 1)
        return (api_.CreateUnicastIpAddressEntry if add else api_.DeleteUnicastIpAddressEntry)(row)

    a6 = "fe80::fb10:c4ed"
    for name, act in [
        ("nothing", lambda: ""),
        ("v4 on loopback", lambda: n("ipv4", "add", "address", "name=1", "address=192.0.2.66", "mask=255.255.255.255", "store=active", "skipassource=true")),
        ("remove it", lambda: n("ipv4", "delete", "address", "name=1", "address=192.0.2.66", "store=active")),
        ("v6 on the adapter", lambda: n("ipv6", "add", "address", f"interface={idx}", f"address={a6}", "store=active")),
        ("poke the adapter", lambda: n("ipv4", "set", "interface", str(idx), "retransmittime=1001", "store=active")),
        ("remove v6", lambda: n("ipv6", "delete", "address", f"interface={idx}", f"address={a6}", "store=active")),
        ("poke back", lambda: n("ipv4", "set", "interface", str(idx), "retransmittime=1000", "store=active")),
        ("v4 on the adapter", lambda: v4(True)),
        ("remove v4", lambda: v4(False)),
    ]:
        r = act()
        time.sleep(4)
        print(f"STEP  {name}   {r}   {d.execute_async_script(state)}", flush=True)
    d.quit()


if sys.argv[1] != "net":
    info("install", run(EXE, "install", "--yes", timeout=90))
{"doh": doh, "long": long, "net": net}[sys.argv[1]]()
