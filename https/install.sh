#!/bin/bash
# Richtet Caddy als HTTPS-Zugang mit gemeinsamem Login für alle Webdienste auf diesem Server ein.
# Die Dienste selbst bleiben unverändert und sind weiter auch über HTTP erreichbar,
# ohne Login, bis `nur-https.sh an` das abschaltet. Kann beliebig oft ausgeführt werden.
#
#   sudo ./install.sh [weitere Namen ...]      z. B. sudo ./install.sh mein-server-home
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "Bitte mit sudo starten."; exit 1; }
cd "$(dirname "$0")"

ZIEL=/etc/caddy/Caddyfile
CA=/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt

# Namen und Adressen, unter denen der Server im Browser geöffnet wird
rechner=$(hostname -s)
ips=$(ip -4 -o addr show scope global | awk '$2 !~ /^(docker|br-|veth)/ {sub("/.*", "", $4); print $4}')
namen=""
for n in "$rechner.local" "$rechner" localhost 127.0.0.1 $ips "$@"; do
    [[ $n =~ ^[A-Za-z0-9.-]+$ ]] || { echo "Ungültiger Name: $n"; exit 1; }
    case ", $namen, " in *", https://$n, "*) ;; *) namen="${namen:+$namen, }https://$n" ;; esac
done

if ! command -v caddy >/dev/null; then
    # Ein anderer Webserver auf 80/443 würde Caddy am Start hindern
    if ss -Hltn '( sport = :80 or sport = :443 )' | grep -q .; then
        echo "Port 80 oder 443 ist schon belegt:"
        ss -ltnp '( sport = :80 or sport = :443 )'
        exit 1
    fi
    command -v apt-get >/dev/null || { echo "Caddy fehlt und apt gibt es hier nicht. Bitte von Hand installieren."; exit 1; }
    apt-get update
    apt-get install -y caddy
fi

neu=$(mktemp)
trap 'rm -f "$neu"' EXIT
sed "s|@NAMEN@|$namen|" Caddyfile.vorlage > "$neu"
caddy validate --config "$neu" --adapter caddyfile >/dev/null 2>&1 || {
    caddy validate --config "$neu" --adapter caddyfile
    exit 1
}

# --- Login-Dienst ---
LOGIN=/etc/makerspace-login
getent passwd makerspace-login >/dev/null ||
    useradd --system --user-group --no-create-home --shell /usr/sbin/nologin makerspace-login
install -d -o root -g makerspace-login -m 750 "$LOGIN"
if [ ! -s "$LOGIN/geheimnis" ]; then
    (umask 077; head -c 32 /dev/urandom > "$LOGIN/geheimnis")
fi
chown root:makerspace-login "$LOGIN/geheimnis"
chmod 640 "$LOGIN/geheimnis"
if [ -z "$(python3 login.py benutzer liste)" ]; then
    read -rp "Erster Benutzer für den Login: " benutzer
    python3 login.py benutzer setzen "$benutzer"
fi
install -D -m 644 login.py /usr/local/lib/makerspace-login/login.py
install -m 644 makerspace-login.service /etc/systemd/system/makerspace-login.service
systemctl daemon-reload
systemctl enable makerspace-login
systemctl restart makerspace-login

# --- Caddy ---
# Eine Caddyfile, die nicht von hier stammt, einmalig sichern
if [ -f "$ZIEL" ] && ! grep -q "install.sh ersetzt" "$ZIEL"; then
    cp -p "$ZIEL" "$ZIEL.vorher.$(date +%Y%m%d-%H%M%S)"
    echo "Bisherige Caddyfile gesichert unter $ZIEL.vorher.*"
fi
install -m 644 "$neu" "$ZIEL"
systemctl enable caddy
systemctl restart caddy

for _ in $(seq 20); do [ -f "$CA" ] && break; sleep 0.5; done
[ -f "$CA" ] || { echo "Caddy hat keine CA angelegt, siehe: journalctl -u caddy -n 50"; exit 1; }

if curl -ks -m 3 -o /dev/null https://127.0.0.1:5000/; then
    echo
    echo "Achtung: Die Lagerverwaltung spricht auf Port 5000 noch selbst HTTPS (alte Version)."
    echo "Port 15000 geht erst, wenn dort der neue Stand läuft: git pull in inventory, dann den Dienst neu starten."
fi

echo
echo "Fertig. Namen im Zertifikat: ${namen//https:\/\//}"
echo "Dashboard:                   https://$rechner.local"
echo "CA-Zertifikat für Geräte:    http://$rechner.local/ca.crt"
echo "Fingerabdruck der CA:"
openssl x509 -in "$CA" -noout -fingerprint -sha256
