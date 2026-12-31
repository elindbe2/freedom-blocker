"""Ends a locked block from outside: python test/unblock.py old|new|upgrade"""
from common import *

which = sys.argv[1]
OLD = os.path.join(os.environ["RUNNER_TEMP"], "old version", "windows", "FreedomBlocker.ps1")
blocked = lambda: "0.0.0.0" in str(resolves("www.youtube.com")) or SINK in str(resolves("www.youtube.com")) or "2" not in str(resolves("www.youtube.com"))
listed = lambda: b"youtube" in hosts()
task = lambda: run("schtasks", "/Query", "/TN", "FreedomBlockerEnforcer")[0] == 0
before = hosts()

if which == "new":
    check("installs", run(EXE, "install", "--yes", timeout=90)[0] == 0)
    check("locked block starts", api("start", {"minutes": 60, "locked": True}).get("locked") is True)
else:
    # The real older version, with a locked block, started the way its .bat file does.
    os.makedirs(DATA, exist_ok=True)
    now = int(time.time())
    with open(os.path.join(DATA, "sessions.json"), "w") as f:
        json.dump({"Sessions": [{"Id": "a", "Name": "Video", "Sites": ["youtube.com"], "StartUnix": now, "EndUnix": now + 7200, "Locked": True}]}, f)
    old = subprocess.Popen(["powershell.exe", "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", OLD])
    check("the older version blocks", wait(lambda: listed() and task(), 40) is not None)
    info("its state", {"task": task(), "in hosts": listed(), "exit": old.poll()})
    picture("older-version")
    for f in os.listdir(DATA):
        if f.endswith((".log", ".json")):
            info(f, open(os.path.join(DATA, f), errors="replace").read()[-900:])
    if which == "old":
        with open(HOSTS, "wb") as f:
            f.write(before)
        back = wait(listed, 75)
        check("and puts the block back by itself, as reported", back is not None, f"{back}s")
    else:
        old.kill()  # its window closed, its hidden task still going
check("YouTube is blocked", listed() and blocked(), resolves("www.youtube.com"))

if which == "upgrade":
    code, out = run(EXE, "install", "--yes", timeout=90)
    check("the new version installs over it", code == 0, out)
    check("and is ready, with nothing blocked", api("state")["active"] is False)
else:
    p = subprocess.run(["cmd", "/c", os.path.abspath("Unblock.bat")], input="\n", capture_output=True, text=True, timeout=100, errors="replace")
    print(p.stdout + p.stderr)
    check("says it's done", "DONE. The block is off." in p.stdout and "  ! " not in p.stdout)
    check("nothing left running", not task() and "1060" in run("sc", "query", "FreedomBlocker")[1])
check("YouTube works at once", not listed() and not blocked(), resolves("www.youtube.com"))
time.sleep(70)
check("and still does after the older version would have blocked it again", not listed() and not blocked() and not task(), resolves("www.youtube.com"))
check("the rest of the hosts file is as it was", hosts().split() == before.split())
if which == "old":
    p = subprocess.run(["cmd", "/c", os.path.abspath("Unblock.bat")], input="\n", capture_output=True, text=True, timeout=100, errors="replace")
    print(p.stdout + p.stderr)
    check("a second run finds nothing and says so", "Nothing from Freedom Blocker was found" in p.stdout and "  ! " not in p.stdout)
finish()
