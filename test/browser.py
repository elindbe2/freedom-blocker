"""Blocks YouTube in one real browser: python test/browser.py chrome|edge|firefox"""
import time
from selenium import webdriver
from selenium.webdriver.common.by import By
from common import *

which = sys.argv[1]
DOH = "https://dns.google/dns-query"


def browser(secure_dns=False):
    if which == "firefox":
        o = webdriver.FirefoxOptions()
        if secure_dns:
            o.set_preference("network.trr.mode", 3)
            o.set_preference("network.trr.uri", DOH)
        d = webdriver.Firefox(options=o, service=webdriver.FirefoxService(os.environ["GECKOWEBDRIVER"] + r"\geckodriver.exe"))
    else:
        o = webdriver.ChromeOptions() if which == "chrome" else webdriver.EdgeOptions()
        if secure_dns:
            o.add_experimental_option("localState", {"dns_over_https.mode": "secure", "dns_over_https.templates": DOH})
        d = (webdriver.Chrome(options=o, service=webdriver.ChromeService(os.environ["CHROMEWEBDRIVER"] + r"\chromedriver.exe"))
             if which == "chrome" else
             webdriver.Edge(options=o, service=webdriver.EdgeService(os.environ["EDGEWEBDRIVER"] + r"\msedgedriver.exe")))
    d.set_page_load_timeout(25)
    d.set_script_timeout(12)
    d.set_window_size(1240, 900)
    return d


def visit(d, url):
    try:
        d.get(url)
        return d.title
    except Exception as e:
        return "ERROR " + str(e).split("\n")[0][:140]


LIST = "Things to do besides YouTube"
MINUTES = 2 if which == "firefox" else 1  # Firefox takes longer to start new tabs here


def listed(d, url, seconds):
    """Seconds until the list shows, reloading the way a person would."""
    def shows():
        if d.title != LIST:
            try:
                d.refresh()
            except Exception:
                pass
        return d.title == LIST
    return 0 if visit(d, url) == LIST else wait(shows, seconds, .5)


def returns(d, seconds):
    """Seconds until real YouTube is back. Our own page is left alone, since it retries by itself."""
    def real():
        if d.title == LIST or visit(d, "https://www.youtube.com/") == LIST:
            return False
        return "YouTube" in d.title and d.execute_script("return !!document.querySelector('ytd-app')")
    visit(d, "https://www.youtube.com/")
    return wait(real, seconds, 1)


code, out = run(EXE, "install", "--yes", timeout=90)
check("installs", code == 0, out)
d = browser()
check("YouTube works before", "YouTube" in visit(d, "https://www.youtube.com/"), d.title)
old_tab = d.current_window_handle

d.switch_to.new_window("tab")
visit(d, URL + f"/?minutes={MINUTES}")
check("dashboard opens with the length picked", wait(lambda: d.find_element(By.ID, "own").get_attribute("value") == str(MINUTES)
                                                           and d.find_element(By.ID, "start").is_displayed()) is not None)
picture(which + "-dashboard", d.get_screenshot_as_png())
d.find_element(By.ID, "start").click()
check("countdown shows", wait(lambda: d.find_element(By.ID, "left").is_displayed()) is not None, d.find_element(By.ID, "left").text)
began = time.time()

d.switch_to.new_window("tab")
took = listed(d, "https://www.youtube.com/watch?v=jNQXAC9IVRw", 60)
title = d.title
check("the list shows in place of YouTube, with no warning", title == LIST, f"{title}, {took}s, {time.time() - began:.1f}s after starting")
picture(which + "-blocked", d.get_screenshot_as_png())
if title == LIST:
    d.find_element(By.ID, "pick").click()
    check("pick one for me", len(d.find_elements(By.CSS_SELECTOR, "li.it")) == 1, d.find_element(By.CSS_SELECTOR, "li.it").text)
for url in ["https://youtu.be/jNQXAC9IVRw", "http://youtube.com/", "https://music.youtube.com/"]:
    t = visit(d, url)
    check("list also shows at " + url, t == LIST, t)
t = visit(d, "https://www.google.com/")
check("Google still works", "Google" in t, t)

# A YouTube tab that was already open.
d.switch_to.window(old_tab)
probe = """const f=arguments[arguments.length-1];
fetch('/robots.txt?'+Math.random(),{cache:'no-store'}).then(r=>f(r.status),()=>f('failed'))"""
seen = []
for _ in range(6):
    try:
        seen.append(d.execute_async_script(probe))
    except Exception as e:
        seen.append(type(e).__name__)
    time.sleep(1)
check("a tab that was already open is cut off", 200 not in seen, seen)
t = visit(d, "https://www.youtube.com/feed/trending")
check("reloading that tab shows the list", t == LIST, t)

# An embedded video on someone else's page.
visit(d, "https://example.com/")
d.execute_script("""const f=document.createElement('iframe');f.src='https://www.youtube.com/embed/jNQXAC9IVRw';
f.width=560;f.height=315;document.body.append(f)""")
time.sleep(3)
try:
    d.switch_to.frame(0)
    embed = d.execute_script("return document.title+' | '+document.body.innerText.slice(0,120)")
except Exception as e:
    embed = str(e)[:120]
d.switch_to.default_content()
info("embedded video", embed)
check("embedded video is replaced by a short note, and nothing asks for permission", "YouTube is blocked" in embed, embed)
picture(which + "-embed-desktop")

time.sleep(max(0, MINUTES * 60 + 1 - (time.time() - began)))
back = returns(d, 100)
check("YouTube comes back by itself when the time is up", back is not None, f"{back}s after; {d.title}")
d.quit()

# The browser's own encrypted DNS must not be a way round it.
d = browser(secure_dns=True)
check("YouTube open with Secure DNS on", "YouTube" in visit(d, "https://www.youtube.com/"), d.title)
check("second block starts", api("start", {"minutes": 30}).get("active") is True)
took = listed(d, "https://www.youtube.com/", 60)
check("blocked with Secure DNS on, in a browser that was already open", took is not None, f"{took}s; {d.title}")
fresh = browser(secure_dns=True)
t = visit(fresh, "https://www.youtube.com/")
check("and in one opened during the block", t == LIST, t)
fresh.quit()
api("stop", {})
back = returns(d, 100)
check("stopping early brings it back", back is not None, f"{back}s; {d.title}")

# With the list switched off there is no certificate and sites simply fail to load.
api("showlist", {"on": False})
api("start", {"minutes": 30})
def cut_off():
    """The tab title isn't proof: YouTube keeps an offline page in the browser. Ask for something new."""
    if visit(d, "https://www.youtube.com/").startswith("ERROR"):
        return True
    return d.execute_async_script(probe) != 200


gone = wait(cut_off, 20, .5)
try:
    seen = d.execute_script("return document.title+' | '+document.body.innerText.slice(0,200).replace(/\\s+/g,' ')"
                            "+' | service worker: '+!!(navigator.serviceWorker&&navigator.serviceWorker.controller)")
except Exception as e:
    seen = str(e)[:120]
check("blocked with the list switched off", gone is not None, f"{gone}s; {seen}")
info("live requests a few seconds later", [cut_off() or 200 for _ in range(3)])
picture(which + "-list-off", d.get_screenshot_as_png())
certs = ps("(Get-ChildItem Cert:/LocalMachine/Root | Where-Object Subject -like '*Freedom Blocker*').Count")
check("and its certificate is gone", certs in ("", "0"), certs)
d.quit()
print(ps(r"Get-Content C:\ProgramData\FreedomBlocker\log.txt"))
rules = lambda: [l.split(":", 1)[1].strip() for l in run("netsh", "advfirewall", "firewall", "show", "rule", "name=all", "dir=out")[1].splitlines()
                 if "Freedom Blocker" in l]
info("firewall rules during a block", rules())
api("stop", {})
check("no firewall rules left after it", not rules(), rules())
finish()
