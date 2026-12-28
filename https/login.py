#!/usr/bin/env python3
"""Gemeinsamer Login für die Webdienste hinter Caddy. Nur Python-Standardbibliothek.

Caddy fragt vor jeder Anfrage bei /pruefen nach (forward_auth). Wer angemeldet ist, hat ein
signiertes Cookie. Cookies gelten für alle Ports eines Rechnernamens, deshalb reicht eine
Anmeldung für alle Dienste.

  login.py server                               Dienst starten (macht systemd)
  login.py benutzer liste
  login.py benutzer setzen NAME [--nur a,b]     anlegen oder ändern, fragt nach dem Passwort
  login.py benutzer loeschen NAME
"""

import argparse
import base64
import getpass
import hashlib
import hmac
import html
import json
import os
import re
import secrets
import sys
import tempfile
import threading
import time
from http.cookies import CookieError, SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, urlsplit

ORDNER = Path(os.getenv("LOGIN_ORDNER", "/etc/makerspace-login"))
PORT = int(os.getenv("LOGIN_PORT", "8049"))
COOKIE = "makerspace_login"
GUELTIG = 30 * 24 * 3600        # Sekunden bis zur nächsten Anmeldung
MIN_PASSWORT = 10
VERSUCHE, FENSTER = 8, 15 * 60  # Fehlversuche je Adresse und Zeitraum in Sekunden

# Kürzel aus der Caddyfile (login <kürzel>), für --nur
DIENSTE = ["dashboard", "inventory", "repair-cafe", "vault-makerspace", "vault-repair-cafe",
           "webmail", "heimnetz", "openscad", "labelwerk", "metriken"]


# --- Benutzer ---

def lade_benutzer():
    try:
        return json.loads((ORDNER / "benutzer.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}


def speichere_benutzer(benutzer):
    """Ersetzt die Datei in einem Schritt und behält Besitzer und Rechte."""
    ziel = ORDNER / "benutzer.json"
    fd, tmp = tempfile.mkstemp(dir=ORDNER)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(benutzer, f, indent=2, ensure_ascii=False)
        os.chown(tmp, -1, ORDNER.stat().st_gid)
        os.chmod(tmp, 0o640)
        os.replace(tmp, ziel)
    except BaseException:
        os.unlink(tmp)
        raise


def hash_passwort(passwort, salz=None):
    salz = salz or secrets.token_bytes(16)
    h = hashlib.scrypt(passwort.encode(), salt=salz, n=2**14, r=8, p=1)
    return salz.hex() + ":" + h.hex()


def passwort_stimmt(passwort, gespeichert):
    salz = bytes.fromhex(gespeichert.split(":")[0])
    return hmac.compare_digest(hash_passwort(passwort, salz), gespeichert)


# Wird bei unbekannten Namen geprüft, damit die Antwortzeit nichts verrät
DUMMY = hash_passwort(secrets.token_hex(16))


# --- Cookie ---

def geheimnis():
    return (ORDNER / "geheimnis").read_bytes()


def signatur(name, ablauf, eintrag):
    # Der Passwort-Hash geht mit ein: ein neues Passwort meldet alle Geräte ab.
    text = f"{name}|{ablauf}|{eintrag['passwort']}".encode()
    return hmac.new(geheimnis(), text, hashlib.sha256).hexdigest()


def cookie_wert(name, eintrag):
    ablauf = int(time.time()) + GUELTIG
    kopf = base64.urlsafe_b64encode(name.encode()).decode().rstrip("=")
    return f"{kopf}.{ablauf}.{signatur(name, ablauf, eintrag)}"


def angemeldet(cookie_header):
    """(Name, Eintrag) zum Cookie oder None"""
    try:
        wert = SimpleCookie(cookie_header or "")[COOKIE].value
        kopf, ablauf, sig = wert.split(".")
        name = base64.urlsafe_b64decode(kopf + "=" * (-len(kopf) % 4)).decode()
        if int(ablauf) < time.time():
            return None
        eintrag = lade_benutzer()[name]
        if hmac.compare_digest(sig.encode(), signatur(name, int(ablauf), eintrag).encode()):
            return name, eintrag
    except (KeyError, ValueError, CookieError):
        pass
    return None


def darf(eintrag, dienst):
    nur = eintrag.get("nur")
    return nur is None or dienst in nur


# --- Fehlversuche ---

fehler = {}
fehler_lock = threading.Lock()
hash_lock = threading.Lock()    # scrypt braucht 16 MB je Prüfung, deshalb nacheinander


def gesperrt(adresse):
    with fehler_lock:
        jetzt = time.time()
        for a in [a for a, z in fehler.items() if z[-1] < jetzt - FENSTER]:
            del fehler[a]
        return len([z for z in fehler.get(adresse, []) if z > jetzt - FENSTER]) >= VERSUCHE


def fehlversuch(adresse):
    with fehler_lock:
        fehler[adresse] = (fehler.get(adresse, []) + [time.time()])[-VERSUCHE:]


# --- Webserver ---

SEITE = """<!doctype html>
<html lang="de"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Anmelden</title>
<style>
  :root {{ color-scheme: light dark; }}
  body {{ font: 16px/1.5 system-ui, sans-serif; max-width: 20rem; margin: 15vh auto; padding: 0 1rem; }}
  label {{ display: block; margin: 1rem 0 .25rem; }}
  input, button {{ font: inherit; width: 100%; box-sizing: border-box; padding: .6rem; }}
  button {{ margin-top: 1.5rem; cursor: pointer; }}
  .fehler {{ color: #d33; }}
</style></head><body>{inhalt}</body></html>"""


def rechnername(host):
    """Host-Header ohne Port, None bei unbrauchbarem Wert"""
    try:
        name = urlsplit("//" + (host or "")).hostname
    except ValueError:
        return None
    if not name or not re.fullmatch(r"[A-Za-z0-9.:-]+", name):
        return None
    return f"[{name}]" if ":" in name else name


def sicheres_ziel(ziel, host):
    """Nur Adressen auf demselben Rechner, sonst das Dashboard (kein offener Redirect)"""
    try:
        teile = urlsplit(ziel)
        gleich = teile.scheme == "https" and teile.username is None and \
            rechnername(teile.netloc) == rechnername(host)
        if gleich and re.fullmatch(r"[!-\[\]-~]+", ziel):   # druckbares ASCII ohne Backslash
            return ziel
    except ValueError:
        pass
    return "/"


class Handler(BaseHTTPRequestHandler):
    server_version = "makerspace-login"
    sys_version = ""
    timeout = 20

    def log_message(self, *args):
        pass    # Adressen und Ziele nicht mitschreiben, Fehlversuche meldet do_POST

    def antwort(self, code, inhalt="", **kopf):
        daten = SEITE.format(inhalt=inhalt).encode() if inhalt else b""
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(daten)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'")
        for name, wert in kopf.items():
            self.send_header(name.replace("_", "-"), wert)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(daten)

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/pruefen":
            return self.pruefen(parse_qs(url.query).get("dienst", [""])[0])
        if url.path == "/login":
            wer = angemeldet(self.headers.get("Cookie"))
            if wer:
                return self.antwort(200, f"<h1>Angemeldet</h1><p>Du bist als <b>{html.escape(wer[0])}</b> "
                                         "angemeldet.</p><p><a href='/'>Zum Dashboard</a></p>"
                                         "<form method='post' action='/logout'><button>Abmelden</button></form>")
            return self.formular(200, parse_qs(url.query).get("weiter", ["/"])[0])
        self.antwort(404, "<h1>Nicht gefunden</h1>")

    do_HEAD = do_GET

    def pruefen(self, dienst):
        wer = angemeldet(self.headers.get("Cookie"))
        if wer and darf(wer[1], dienst):
            return self.antwort(200)
        host = self.headers.get("X-Forwarded-Host", "")
        name = rechnername(host)
        if wer:
            return self.antwort(403, "<h1>Kein Zugriff</h1><p>Dein Benutzer darf diesen Dienst nicht öffnen.</p>"
                                     f"<p><a href='https://{html.escape(name or '')}/login'>Benutzer wechseln</a></p>")
        # Seitenaufrufe zum Login schicken, Skripte und fetch() bekommen einen klaren Fehler
        seite = self.headers.get("X-Forwarded-Method") in ("GET", "HEAD") and \
            "text/html" in self.headers.get("Accept", "")
        if not seite or not name:
            return self.antwort(401, "<h1>Anmeldung nötig</h1>")
        weiter = f"https://{host}{self.headers.get('X-Forwarded-Uri', '/')}"
        self.antwort(302, Location=f"https://{name}/login?weiter={quote(weiter, safe='')}")

    def formular(self, code, weiter, meldung=""):
        fehlertext = f"<p class='fehler' role='alert'>{html.escape(meldung)}</p>" if meldung else ""
        self.antwort(code, f"""<h1>Anmelden</h1>{fehlertext}
<form method="post" action="/login">
<input type="hidden" name="weiter" value="{html.escape(weiter, quote=True)}">
<label for="n">Benutzer</label>
<input id="n" name="name" autocomplete="username" autocapitalize="none" required autofocus>
<label for="p">Passwort</label>
<input id="p" name="passwort" type="password" autocomplete="current-password" required>
<button>Anmelden</button></form>""")

    def do_POST(self):
        pfad = urlsplit(self.path).path
        try:
            laenge = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            laenge = -1
        if not 0 <= laenge <= 10000:
            self.close_connection = True
            return self.antwort(413, "<h1>Anfrage zu groß</h1>")
        felder = parse_qs(self.rfile.read(laenge).decode("utf-8", "replace"))
        if pfad == "/logout":
            return self.antwort(303, Location="/login",
                                Set_Cookie=f"{COOKIE}=; Path=/; Max-Age=0; Secure; HttpOnly; SameSite=Lax")
        if pfad != "/login":
            return self.antwort(404, "<h1>Nicht gefunden</h1>")

        name = felder.get("name", [""])[0].strip()
        passwort = felder.get("passwort", [""])[0]
        weiter = felder.get("weiter", ["/"])[0]
        # Caddy ist der einzige Client und setzt den Header selbst
        adresse = self.headers.get("X-Forwarded-For", self.client_address[0])
        with hash_lock:
            if gesperrt(adresse):
                return self.formular(429, weiter, "Zu viele Fehlversuche. Bitte in 15 Minuten noch einmal.")
            eintrag = lade_benutzer().get(name)
            ok = passwort_stimmt(passwort, eintrag["passwort"] if eintrag else DUMMY) and eintrag
            if not ok:
                fehlversuch(adresse)
        if not ok:
            print(f"Fehlgeschlagene Anmeldung von {adresse!r}", flush=True)
            return self.formular(401, weiter, "Benutzer oder Passwort stimmt nicht.")
        self.antwort(303, Location=sicheres_ziel(weiter, self.headers.get("Host")),
                     Set_Cookie=f"{COOKIE}={cookie_wert(name, eintrag)}; Path=/; Max-Age={GUELTIG}; "
                                "Secure; HttpOnly; SameSite=Lax")


# --- Kommandozeile ---

def lies_passwort():
    if not sys.stdin.isatty():
        passwort = sys.stdin.readline().rstrip("\n")
    else:
        passwort = getpass.getpass("Passwort: ")
        if getpass.getpass("Passwort wiederholen: ") != passwort:
            sys.exit("Die Passwörter sind verschieden.")
    if len(passwort) < MIN_PASSWORT:
        sys.exit(f"Das Passwort braucht mindestens {MIN_PASSWORT} Zeichen.")
    return passwort


def main():
    p = argparse.ArgumentParser(description="Gemeinsamer Login für die Webdienste")
    befehle = p.add_subparsers(dest="befehl", required=True)
    befehle.add_parser("server")
    b = befehle.add_parser("benutzer").add_subparsers(dest="aktion", required=True)
    b.add_parser("liste")
    setzen = b.add_parser("setzen")
    setzen.add_argument("name")
    setzen.add_argument("--nur", help="nur diese Dienste, durch Komma getrennt: " + ", ".join(DIENSTE))
    b.add_parser("loeschen").add_argument("name")
    args = p.parse_args()

    if args.befehl == "server":
        geheimnis()     # fehlt die Datei, soll der Dienst gleich scheitern
        ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
        return

    benutzer = lade_benutzer()
    if args.aktion == "liste":
        for name, eintrag in benutzer.items():
            print(name, "(alle Dienste)" if eintrag.get("nur") is None else "(nur " + ", ".join(eintrag["nur"]) + ")")
        return
    if args.aktion == "setzen":
        nur = None
        if args.nur is not None:
            nur = [d.strip() for d in args.nur.split(",") if d.strip()]
            falsch = [d for d in nur if d not in DIENSTE]
            if falsch or not nur:
                sys.exit(f"Unbekannter Dienst: {', '.join(falsch) or '(leer)'}. Möglich: {', '.join(DIENSTE)}")
        benutzer[args.name] = {"passwort": hash_passwort(lies_passwort()), "nur": nur}
    elif benutzer.pop(args.name, None) is None:
        sys.exit(f"Benutzer {args.name} gibt es nicht.")
    speichere_benutzer(benutzer)
    print("Gespeichert.")


if __name__ == "__main__":
    main()
