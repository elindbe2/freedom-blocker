"""Shared helpers for the tests that run on a real Windows machine (GitHub Actions)."""
import base64, ctypes, io, json, os, socket, subprocess, sys, time, urllib.error, urllib.request

EXE = os.path.abspath("dist/FreedomBlocker.exe")
HOSTS = r"C:\Windows\System32\drivers\etc\hosts"
DATA = r"C:\ProgramData\FreedomBlocker"
PROGRAM = r"C:\Program Files\FreedomBlocker\FreedomBlocker.exe"
URL = "http://localhost:7373"
SINK = "192.0.2.66"
failures = []


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + (f"   [{detail}]" if detail != "" else ""), flush=True)
    if not ok:
        failures.append(name)
    return ok


def info(name, detail):
    print(f"INFO  {name}   [{detail}]", flush=True)


def finish():
    print(f"\n{len(failures)} failed: {failures}" if failures else "\nALL PASSED", flush=True)
    sys.exit(bool(failures))


def run(*args, timeout=60):
    p = subprocess.run(args, capture_output=True, text=True, timeout=timeout, errors="replace")
    return p.returncode, (p.stdout + p.stderr).strip()


def ps(script, timeout=60):
    return run("pwsh", "-NoProfile", "-Command", script, timeout=timeout)[1]


def api(name, body=None):
    req = urllib.request.Request(f"http://127.0.0.1:7373/api/{name}",
                                 None if body is None else json.dumps(body).encode(), {"X-Freedom-Blocker": "1"})
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return json.load(e)


def wait(what, seconds=15, every=0.25):
    """Seconds until what() is true, or None."""
    t = time.time()
    while time.time() - t < seconds:
        try:
            if what():
                return round(time.time() - t, 1)
        except Exception:
            pass
        time.sleep(every)
    return None


def hosts():
    with open(HOSTS, "rb") as f:
        return f.read()


def resolves(name):
    try:
        return sorted({a[4][0] for a in socket.getaddrinfo(name, 443)})
    except OSError as e:
        return str(e)


def picture(name, png=None, width=1000):
    """Print a small screenshot into the log, since that is the one thing that can always be read back."""
    from PIL import Image, ImageGrab
    img = Image.open(io.BytesIO(png)) if png else ImageGrab.grab()
    img = img.convert("RGB")
    if img.width > width:
        img = img.resize((width, img.height * width // img.width), Image.LANCZOS)
    out = io.BytesIO()
    img.save(out, "JPEG", quality=62, optimize=True)
    data = base64.b64encode(out.getvalue()).decode()
    print(f"@@IMG {name} BEGIN")
    for i in range(0, len(data), 4000):
        print("@@" + data[i:i + 4000])
    print(f"@@IMG {name} END", flush=True)
