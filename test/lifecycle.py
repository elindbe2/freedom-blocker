"""Install the way a person does, attack a locked block, then uninstall and look for leftovers."""
import winreg
import shutil
from common import *

EXE = shutil.copy(EXE, "dist/FreedomBlocker-Setup.exe")  # the name people download it under
EXE = os.path.abspath(EXE)

OLD_BEGIN, OLD_END = "# >>> FreedomBlocker BEGIN", "# <<< FreedomBlocker END"
user32 = ctypes.windll.user32
user32.FindWindowW.restype = ctypes.c_void_p
user32.PostMessageW.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_size_t, ctypes.c_ssize_t]
box = lambda: user32.FindWindowW("#32770", "Freedom Blocker")


def key(path):
    try:
        winreg.CloseKey(winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, path))
        return True
    except OSError:
        return False


def service():
    out = run("sc", "query", "FreedomBlocker")[1]
    return "RUNNING" if "RUNNING" in out else "absent" if "1060" in out else out.replace("\n", " ")[:160]


def certs():
    return ps("@(Get-ChildItem Cert:/LocalMachine/Root | Where-Object Subject -like '*Freedom Blocker*').Count")


def policy():
    """Sites Firefox keeps out of its Secure DNS."""
    try:
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, POLICY + r"\Firefox\DNSOverHTTPS\ExcludedDomains") as k:
            return sorted(winreg.EnumValue(k, i)[1] for i in range(winreg.QueryInfoKey(k)[1]))
    except OSError:
        return []


POLICY = r"SOFTWARE\Policies\Mozilla"
SHORTCUTS = [r"C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Freedom Blocker.url", r"C:\Users\Public\Desktop\Freedom Blocker.url"]
blocked = lambda: resolves("www.youtube.com") == [SINK]

# Leftovers of the old PowerShell version.
before = hosts()
os.makedirs(DATA, exist_ok=True)
for f in ("config.json", "FreedomBlocker.ps1", "sessions.json"):
    open(os.path.join(DATA, f), "w").write("{}")
run("schtasks", "/Create", "/TN", "FreedomBlockerEnforcer", "/SC", "ONSTART", "/TR", "cmd /c exit", "/F")
run("reg", "add", r"HKLM\SOFTWARE\Classes\freedomblocker\shell\open\command", "/ve", "/d", "x", "/f")
with open(HOSTS, "ab") as f:
    f.write(f"{OLD_BEGIN}\r\n0.0.0.0 youtube.com\r\n{OLD_END}\r\n".encode())

had_policy = key(POLICY)
run("reg", "add", "HKLM\\" + POLICY + r"\Firefox\DNSOverHTTPS\ExcludedDomains", "/v", "1", "/d", "intranet.example", "/f")

# Double-click, read the box, press OK.
p = subprocess.Popen([EXE])
check("asks before installing", wait(box) is not None)
time.sleep(0.7)
picture("consent-box")
check("nothing changed before OK", service() == "absent")
user32.PostMessageW(box(), 0x0111, 1, 0)
took = wait(lambda: service() == "RUNNING" and api("state")["version"], 40)
check("installs and runs", took is not None, f"{took}s, exit {p.poll()}")
check("the installer finishes cleanly", wait(lambda: p.poll() == 0, 20) is not None, p.poll())
time.sleep(5)
picture("after-install")

check("old scheduled task gone", run("schtasks", "/Query", "/TN", "FreedomBlockerEnforcer")[0] != 0)
check("old link handler gone", not key(r"SOFTWARE\Classes\freedomblocker"))
check("old hosts section gone, rest untouched", hosts() == before)
check("old files gone", not any(os.path.exists(os.path.join(DATA, f)) for f in ("config.json", "FreedomBlocker.ps1", "sessions.json")))
check("shortcuts added", all(map(os.path.exists, SHORTCUTS)))
check("in Windows' list of apps", key(r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\FreedomBlocker"))
check("starts with Windows", "AUTO_START" in run("sc", "qc", "FreedomBlocker")[1])
check("one certificate of ours", certs() == "1", certs())
acl = run("icacls", os.path.join(DATA, "page-key.pem"))[1]
check("ordinary users can't read the page's key", "Users" not in acl and "Everyone" not in acl, " ".join(acl.split())[:200])
check("Firefox's Secure DNS skips the listed sites, and an entry that was there stays",
      {"intranet.example", "youtube.com", "youtu.be"} <= set(policy()), policy()[:6])
s = api("state")
check("starts with a list of things to do", len(s["things"]) >= 8, len(s["things"]))
check("YouTube is on to start with", [x["name"] for x in s["sites"] if x["on"]] == ["YouTube"])

# A locked block, and the obvious ways to get round it.
s = api("start", {"minutes": 60, "locked": True})
check("locked block starts", s.get("locked") is True, s.get("error", ""))
check("blocked at once, IPv4 and IPv6", wait(blocked, 5) is not None, resolves("www.youtube.com"))
def plain_http():
    req = urllib.request.Request("http://www.youtube.com/", headers={"Accept": "text/html"})
    with urllib.request.urlopen(req, timeout=5) as r:
        return "Things to do besides YouTube" in r.read().decode()


check("the list also answers at plain http addresses", wait(plain_http, 5) is not None)
check("Google sign-in is left alone", SINK not in str(resolves("accounts.youtube.com")))
check("stop button refused", "locked" in api("stop", {}).get("error", ""))
time.sleep(1)
code, out = run("sc", "stop", "FreedomBlocker")
check("stopping the service refused", code != 0, " ".join(out.split())[:120])
code, out = run(EXE, "uninstall", "--yes")
check("uninstall refused", code != 0 and "locked" in out, out)
code, out = run(EXE, "install", "--yes")
check("update refused", code != 0 and "locked" in out, out)
run("taskkill", "/F", "/IM", "FreedomBlocker.exe")
check("still blocked with the service killed", blocked())
back = wait(lambda: api("state")["locked"], 20)
check("killed service comes back, still locked", back is not None, f"{back}s")
with open(HOSTS, "wb") as f:
    f.write(before)
back = wait(lambda: b" www.youtube.com\r\n" in hosts(), 8)
check("hosts file is put back", back is not None, f"{back}s")
left = api("state")["leftMs"]
ps("Set-Date (Get-Date).AddDays(2) | Out-Null")
time.sleep(3)
s = api("state")
ps("Set-Date (Get-Date).AddDays(-2) | Out-Null")
check("moving the clock doesn't end it", s["active"] and left - s["leftMs"] < 30000, f"{left} -> {s.get('leftMs')}")
print(open(os.path.join(DATA, "log.txt")).read())

# Emergency removal, then a clean reinstall without restarting first.
# This is the README's command, typed into the Run box, with its two message boxes answered.
api("stop", {})
check("still locked just before", api("state")["locked"] is True)
ps("""(New-Object -ComObject WScript.Shell).Run('"C:\\Program Files\\FreedomBlocker\\FreedomBlocker.exe" uninstall --force')""")
check("asks before removing", wait(box) is not None)
picture("remove-box")
first = box()
user32.PostMessageW(first, 0x0111, 1, 0)
done = wait(lambda: box() not in (None, first) and service() == "absent", 40)
check("forced uninstall works during a locked block", done is not None, f"{done}s, {service()}")
picture("removed-box")
user32.PostMessageW(box(), 0x0010, 0, 0)  # WM_CLOSE: in a box with only OK, that button isn't number 1
check("and its program finishes", wait(lambda: "FreedomBlocker.exe" not in run("tasklist")[1], 15) is not None)


def clean(label):
    check(label + ": service gone", service() == "absent", service())
    check(label + ": hosts file exactly as before", hosts() == before)
    check(label + ": certificate gone", certs() == "0", certs())
    check(label + ": settings, shortcuts and registry gone",
          not os.path.exists(DATA) and not any(map(os.path.exists, SHORTCUTS)) and not key(r"SOFTWARE\FreedomBlocker")
          and not key(r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\FreedomBlocker"))
    check(label + ": no firewall rules or address left", "Freedom Blocker" not in
          run("netsh", "advfirewall", "firewall", "show", "rule", "name=all", "dir=out")[1]
          and SINK not in run("ipconfig", "/all")[1] + run("netsh", "interface", "ipv4", "show", "addresses")[1])
    check(label + ": YouTube resolves normally", not blocked() and "2" in str(resolves("www.youtube.com")), resolves("www.youtube.com")[:2])


clean("forced")
check("forced: someone else's Firefox entry is kept", policy() == ["intranet.example"], policy())
run("reg", "delete", "HKLM\\" + POLICY + r"\Firefox\DNSOverHTTPS", "/f")
if not had_policy:
    run("reg", "delete", "HKLM\\" + POLICY, "/f")
code, out = run(EXE, "install", "--yes")
check("reinstalls straight away", code == 0, out)
api("start", {"minutes": 30})
code, out = run(PROGRAM, "uninstall", "--yes")  # what Windows Settings runs
check("uninstalls from the installed copy, ending an unlocked block", code == 0, out)
clean("normal")
check("normal: Firefox's policy is gone", not policy() and key(POLICY) == had_policy, had_policy)
info("left in Program Files until restart", os.listdir(os.path.dirname(PROGRAM)) if os.path.exists(os.path.dirname(PROGRAM)) else "nothing")
finish()
