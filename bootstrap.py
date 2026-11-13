#!/usr/bin/env python3
"""Step 0 of a new clinic's setup: the page that downloads the app (13 Nov 2026).

install.sh puts this up at the clinic's own address, behind Caddy and its HTTPS
certificate, before the app exists on the server. The app is a private image, and
downloading it needs a token that is pasted here, in a browser, rather than typed into
a terminal — along with the Google account that will own the app. Then it:

    logs Docker in to ghcr.io with the token   (kept only in /root/.docker/config.json,
                                                because the updater needs it)
    writes .env                                 (the address, the owner)
    downloads the app and starts it
    hands the app the same one-time code       (python -m app.setup code --stdin)
    points Caddy at the app, and stops

and the browser tab, reloading the same link, is on the app's own /setup page with the
same code. To whoever is installing it is one wizard.

Python's standard library only, run by the Ubuntu host's own python3 as root (it has
to drive Docker): nothing here may need the private image it is there to download.
Listens on 127.0.0.1 only; Caddy is the way in.

    python3 bootstrap.py new-code    what install.sh runs: a new code, printed once
    python3 bootstrap.py serve       the page, as the corneateam-bootstrap service
"""

from __future__ import annotations

import hmac
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DIR = Path(os.environ.get("CORNEATEAM_DIR", "/opt/corneateam"))
STATE = DIR / "bootstrap.json"          # the code and the ping, 0600; gone when done
INSTALLED = DIR / ".installed"          # written last; install.sh and update.sh read it
PORT = 8099

IMAGE = os.environ.get("CORNEATEAM_IMAGE", "ghcr.io/dvali/corneateamapp:stable")
LOCAL = "corneateam-app:current"        # what compose.yml runs; update.sh moves it
REGISTRY = "ghcr.io"

# The same alphabet and length as the app's own codes (web/backend/app/setup.py),
# because this code becomes that one.
ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
LENGTH = 16
EMAIL = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")


# ── the code ─────────────────────────────────────────────────────────────────

def normalise(code: str) -> str:
    return "".join(ch for ch in (code or "").upper() if ch.isalnum())


def _read_state() -> dict:
    try:
        return json.loads(STATE.read_text())
    except (OSError, ValueError):
        return {}


def new_code() -> str:
    raw = "".join(secrets.choice(ALPHABET) for _ in range(LENGTH))
    DIR.mkdir(parents=True, exist_ok=True)
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps({"code": raw, "ping": secrets.token_hex(8)}))
    os.chmod(tmp, 0o600)
    os.replace(tmp, STATE)
    return "-".join(raw[i:i + 4] for i in range(0, LENGTH, 4))


def code_ok(code: str) -> bool:
    want = _read_state().get("code", "")
    return bool(want) and hmac.compare_digest(normalise(code), want)


# ── the work ─────────────────────────────────────────────────────────────────

class Failed(Exception):
    """A step that went wrong, said as the person at the page should read it."""


STEPS = [("token", "Checking the download token with GitHub"),
         ("login", "Signing this server in to the download"),
         ("pull", "Downloading the app (about 700 MB — a few minutes)"),
         ("start", "Starting the app"),
         ("handover", "Handing over to the app's own setup")]

_lock = threading.Lock()
_progress: dict = {"state": "waiting", "step": "", "error": ""}


def _set(**kw) -> None:
    with _lock:
        _progress.update(kw)


def run(argv: list[str], *, input: str | None = None, timeout: int = 900) -> str:
    """A command in the install directory. Its output is for the journal, not the page:
    it can carry anything Docker says, and the token goes in on stdin, never argv."""
    p = subprocess.run(argv, cwd=DIR, input=input, capture_output=True, text=True,
                       timeout=timeout)
    if p.returncode != 0:
        print(f"bootstrap: {' '.join(argv[:3])}… failed: {p.stderr.strip()[-2000:]}",
              file=sys.stderr, flush=True)
        raise subprocess.CalledProcessError(p.returncode, argv, p.stdout, p.stderr)
    return p.stdout


def github_login(token: str) -> str:
    """The GitHub account the token belongs to — Docker wants a user name with it —
    or Failed saying what is wrong with it."""
    if token.startswith("github_pat_"):
        raise Failed("This is a fine-grained token, and the download only accepts a "
                     "classic one. Ask for a classic token with read:packages.")
    req = urllib.request.Request("https://api.github.com/user", headers={
        "Authorization": f"token {token}", "User-Agent": "corneateam-install",
        "Accept": "application/vnd.github+json"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            scopes = {s.strip() for s in (r.headers.get("x-oauth-scopes") or "").split(",")}
            login = json.loads(r.read() or b"{}").get("login", "")
    except urllib.error.HTTPError as e:
        if e.code == 401:
            raise Failed("GitHub does not accept this token. Check it was copied whole "
                         "— it starts with ghp_ — and that it has not been deleted.")
        raise Failed(f"GitHub answered {e.code}. Try again in a minute.")
    except (urllib.error.URLError, TimeoutError, OSError):
        raise Failed("This server could not reach GitHub. Try again in a minute.")
    if not scopes & {"read:packages", "write:packages", "delete:packages"}:
        raise Failed("This token cannot download packages. It needs the "
                     "read:packages permission.")
    return login or "token"


def write_env(owner: str) -> None:
    """The settings only the installer sets: the address and the owner. Everything
    else is the app's setup page."""
    env = DIR / ".env"
    lines = env.read_text().splitlines() if env.exists() else []
    domain = next((l.split("=", 1)[1] for l in lines if l.startswith("DOMAIN=")), "")
    if not domain:
        raise Failed("The install is incomplete: run the install line again.")
    want = {"DOMAIN": domain,
            "CORNEATEAMAPP_BASE_URL": f"https://{domain}",
            "CORNEATEAMAPP_OWNER_EMAIL": owner,
            "LITREVIEW_CONTACT_EMAIL": owner}
    kept = [l for l in lines if l.split("=", 1)[0] not in want]
    tmp = env.with_suffix(".tmp")
    tmp.write_text("\n".join(kept + [f"{k}={v}" for k, v in want.items()]) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, env)


def app_answers(timeout: int) -> bool:
    end = time.time() + timeout
    while time.time() < end:
        try:
            with urllib.request.urlopen("http://127.0.0.1:8000/api/setup", timeout=5) as r:
                if "active" in json.loads(r.read() or b"{}"):
                    return True
        except (urllib.error.URLError, OSError, ValueError):
            pass
        time.sleep(3)
    return False


def install(token: str, owner: str) -> None:
    """The whole of it, in a thread; progress for the page in `_progress`."""
    try:
        _set(state="working", step="token", error="")
        login = github_login(token)

        _set(step="login")
        try:
            run(["docker", "login", REGISTRY, "-u", login, "--password-stdin"],
                input=token, timeout=60)
        except subprocess.CalledProcessError:
            raise Failed("The download refused this token. Ask for a new one.")

        _set(step="pull")
        write_env(owner)
        try:
            run(["docker", "pull", "-q", IMAGE], timeout=3600)
        except subprocess.CalledProcessError as e:
            if "denied" in (e.stderr or "") or "unauthorized" in (e.stderr or ""):
                raise Failed("The token works, but it is not allowed to download this "
                             "app. Ask for a token from the account that publishes it.")
            raise Failed("The download did not finish. Press Install to try again.")
        run(["docker", "tag", IMAGE, LOCAL])

        _set(step="start")
        run(["docker", "compose", "up", "-d", "app"], timeout=600)
        if not app_answers(300):
            raise Failed("The app was downloaded but did not start. Whoever installed "
                         "the server can look at it with: docker compose logs app")

        _set(step="handover")
        code = _read_state().get("code", "")
        run(["docker", "compose", "exec", "-T", "app", "python", "-m", "app.setup",
             "code", "--stdin"], input=code + "\n", timeout=60)
        shutil.copyfile(DIR / "Caddyfile.app", DIR / "caddy" / "Caddyfile")
        INSTALLED.write_text(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()) + "\n")
        _set(state="done", step="")
        finish()
    except Failed as e:
        _set(state="failed", error=str(e))
    except Exception as e:                       # noqa: BLE001 — said on the page
        print(f"bootstrap: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
        _set(state="failed", error="Something went wrong on the server. Press Install "
                                   "to try again; if it fails again, ask for help.")


def finish() -> None:
    """Hand the address to the app and stop: nothing is left for this to answer."""
    # A moment for the page's next poll to see "done" before the switch.
    time.sleep(4)
    run(["docker", "compose", "exec", "-T", "caddy", "caddy", "reload",
         "--config", "/etc/caddy/Caddyfile"], timeout=60)
    STATE.unlink(missing_ok=True)
    subprocess.run(["systemctl", "disable", "corneateam-bootstrap"], capture_output=True)
    os._exit(0)


# ── the page ─────────────────────────────────────────────────────────────────

class Handler(BaseHTTPRequestHandler):
    server_version = "corneateam-install"

    def log_message(self, fmt, *args):        # no query strings (the code) in the journal
        print(f"bootstrap: {self.command} {self.path.split('?')[0]}", file=sys.stderr)

    def _send(self, status: int, body: bytes, kind: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _json(self, status: int, data: dict) -> None:
        self._send(status, json.dumps(data).encode(), "application/json")

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/bootstrap/ping":
            return self._send(200, _read_state().get("ping", "").encode(), "text/plain")
        if path == "/bootstrap/status":
            with _lock:
                p = dict(_progress)
            return self._json(200, {"bootstrap": True, **p,
                                    "steps": [{"key": k, "label": l} for k, l in STEPS]})
        if path.startswith("/api/"):
            # The app's setup page may already be open in another tab, asking.
            return self._json(503, {"detail": "The app is still being installed."})
        self._send(200, PAGE.encode(), "text/html; charset=utf-8")

    def do_POST(self):
        if self.path.split("?")[0] != "/bootstrap/start":
            return self._json(404, {"detail": "Not found"})
        if not code_ok(self.headers.get("X-Setup-Code", "")):
            return self._json(403, {"detail": "This setup link is not right or has been "
                                              "replaced. Run the install line again for "
                                              "a new one."})
        try:
            n = min(int(self.headers.get("Content-Length") or 0), 10_000)
            body = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return self._json(400, {"detail": "Bad request."})
        token = str(body.get("token", "")).strip()
        owner = str(body.get("owner", "")).strip().lower()
        if not re.fullmatch(r"(ghp|github_pat)_[A-Za-z0-9_]{20,255}", token):
            return self._json(400, {"detail": "That does not look like a GitHub token: "
                                              "it starts with ghp_."})
        if not EMAIL.match(owner):
            return self._json(400, {"detail": "Type the owner's Google email address."})
        with _lock:
            if _progress["state"] in ("working", "done"):
                return self._json(409, {"detail": "Already installing."})
            _progress.update(state="working", step="token", error="")
        threading.Thread(target=install, args=(token, owner), daemon=True).start()
        self._json(202, {"ok": True})


PAGE = """<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<title>Install the app</title>
<style>
:root{--bg:#f4f5f7;--card:#fff;--ink:#1c1f24;--soft:#5b6370;--line:#d9dde3;--accent:#1f6feb;--bad:#c62828;--ok:#2e7d32}
@media (prefers-color-scheme:dark){:root{--bg:#121417;--card:#1b1e23;--ink:#e8eaed;--soft:#9aa3ae;--line:#30353d;--accent:#5b9cff;--bad:#ef6b6b;--ok:#62c26a}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}
main{max-width:560px;margin:0 auto;padding:32px 16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:24px}
h1{font-size:22px;margin:0 0 4px}.sub{color:var(--soft);margin:0 0 20px}
label{display:block;font-weight:600;margin:16px 0 4px}
.hint{color:var(--soft);font-size:14px;margin:4px 0 0}
input{width:100%;font:inherit;padding:10px 12px;border:1px solid var(--line);border-radius:8px;background:var(--bg);color:var(--ink)}
button{margin-top:20px;font:inherit;font-weight:600;padding:11px 20px;border:0;border-radius:8px;background:var(--accent);color:#fff;cursor:pointer}
button:disabled{opacity:.5;cursor:default}
.err{color:var(--bad);margin-top:12px}
ol{padding-left:0;list-style:none;margin:20px 0 0}
li{padding:6px 0;color:var(--soft)}li.now{color:var(--ink);font-weight:600}li.done{color:var(--ok)}
li::before{content:"\\25CB  "}li.now::before{content:"\\25D4  "}li.done::before{content:"\\2713  "}
</style></head><body><main><div class="card">
<h1>Install the app</h1>
<p class="sub">Step 0 of the setup. After this, the same page carries on with the clinic's name and its Google account.</p>
<div id="bad" class="err" hidden></div>
<form id="f" hidden>
  <label for="token">Download token</label>
  <input id="token" type="password" autocomplete="off" spellcheck="false" placeholder="ghp_…">
  <p class="hint">The private token you were sent to download the app. It stays on this server.</p>
  <label for="owner">The owner's Google account</label>
  <input id="owner" type="email" autocomplete="email" placeholder="clinic.account@gmail.com">
  <p class="hint">The account that will run the app's Admin and connect its Drive and Calendar. It cannot be changed later from the app.</p>
  <button id="go" type="submit">Install</button>
  <div id="err" class="err" hidden></div>
</form>
<ol id="steps" hidden></ol>
</div></main>
<script>
const q = new URLSearchParams(location.search);
const code = q.get("code") || "";
const $ = (id) => document.getElementById(id);
function bad(text) { $("bad").textContent = text; $("bad").hidden = false; }
if (!code) bad("This page needs the link the install line printed, with its code. Run the install line again to see it.");
else $("f").hidden = false;

let timer = 0;
function render(s) {
  const list = $("steps");
  list.hidden = s.state === "waiting";
  const at = s.steps.findIndex((x) => x.key === s.step);
  list.innerHTML = "";
  s.steps.forEach((x, i) => {
    const li = document.createElement("li");
    li.textContent = x.label;
    if (s.state === "done" || (at >= 0 && i < at)) li.className = "done";
    else if (i === at && s.state === "working") li.className = "now";
    list.appendChild(li);
  });
  const busy = s.state === "working" || s.state === "done";
  $("go").disabled = busy;
  $("token").disabled = $("owner").disabled = busy;
  $("err").hidden = s.state !== "failed";
  $("err").textContent = s.error || "";
}
async function poll() {
  clearTimeout(timer);
  try {
    const r = await fetch("/bootstrap/status", { cache: "no-store" });
    const s = r.headers.get("content-type")?.includes("json") ? await r.json() : null;
    if (!s || !s.bootstrap) {
      // The app answers this address now: the same link is its setup page.
      const a = await fetch("/api/setup", { cache: "no-store" });
      if (a.ok) { location.replace("/setup?code=" + encodeURIComponent(code)); return; }
    } else render(s);
  } catch (e) { /* the switch-over, a moment of nothing; ask again */ }
  timer = setTimeout(poll, 2000);
}
$("f").addEventListener("submit", async (e) => {
  e.preventDefault();
  $("err").hidden = true;
  $("go").disabled = true;
  try {
    const r = await fetch("/bootstrap/start", { method: "POST",
      headers: { "Content-Type": "application/json", "X-Setup-Code": code },
      body: JSON.stringify({ token: $("token").value, owner: $("owner").value }) });
    if (!r.ok) {
      const d = await r.json().catch(() => ({}));
      $("err").textContent = d.detail || "That did not work.";
      $("err").hidden = false;
      $("go").disabled = false;
      return;
    }
    $("token").value = "";
  } catch (e) {
    $("err").textContent = "The server did not answer. Try again.";
    $("err").hidden = false;
    $("go").disabled = false;
    return;
  }
  poll();
});
if (code) poll();
</script></body></html>
"""


def serve() -> None:
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"bootstrap: listening on 127.0.0.1:{PORT}", file=sys.stderr, flush=True)
    srv.serve_forever()


def main(argv: list[str]) -> int:
    if argv[1:] == ["new-code"]:
        print(new_code())
        return 0
    if argv[1:] == ["serve"]:
        serve()
        return 0
    print("usage: bootstrap.py new-code | serve", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
