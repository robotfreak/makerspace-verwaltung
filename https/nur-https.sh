#!/bin/bash
# Sperrt die direkten Ports der Dienste für andere Geräte. Übrig bleibt nur der Weg über Caddy,
# also HTTPS mit Login. Auf dem Server selbst bleiben sie
# offen, denn Caddy und die Health Checks brauchen sie. Port 8080 des Loggers bleibt für die
# ESP32-Terminals auch von außen offen.
#
#   sudo ./nur-https.sh an       sperren, auch nach einem Neustart
#   sudo ./nur-https.sh aus      Sperre aufheben
#   sudo ./nur-https.sh status
set -euo pipefail

# 5000 (Lagerverwaltung) lauscht ohnehin nur lokal, steht hier aber für ältere Versionen.
# 8080 (Makerspace-Logger) fehlt mit Absicht: Die ESP32-Terminals sprechen dort HTTP, der Logger hat einen eigenen Login.
PORTS="5000, 5002, 8050, 8053, 8054, 8055, 8088, 8765, 9100"

TABELLE="inet makerspace_https"
REGELN=/etc/makerspace-https.nft
UNIT=/etc/systemd/system/makerspace-nur-https.service

[ "$(id -u)" = 0 ] || { echo "Bitte mit sudo starten."; exit 1; }

case "${1:-}" in
an)
    if ! command -v nft >/dev/null; then
        command -v apt-get >/dev/null || { echo "nftables fehlt und apt gibt es hier nicht. Bitte von Hand installieren."; exit 1; }
        apt-get install -y nftables
    fi
    # Priorität -300 liegt vor Docker, damit auch Container-Ports gesperrt sind.
    # Die ersten beiden Zeilen ersetzen eine vorhandene Tabelle.
    cat > "$REGELN" <<EOF
table $TABELLE
delete table $TABELLE
table $TABELLE {
	chain eingang {
		type filter hook prerouting priority -300; policy accept;
		iifname != "lo" fib daddr type local tcp dport { $PORTS } reject with tcp reset
	}
}
EOF
    cat > "$UNIT" <<EOF
[Unit]
Description=Webdienste von außen nur über HTTPS
After=nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$(command -v nft) -f $REGELN
ExecStop=$(command -v nft) delete table $TABELLE

[Install]
WantedBy=multi-user.target
EOF
    nft -c -f "$REGELN"
    systemctl daemon-reload
    systemctl enable makerspace-nur-https
    systemctl restart makerspace-nur-https
    echo "Von außen gesperrt: $PORTS"
    echo "Offen bleibt 8080 (Makerspace-Logger) für die ESP32-Terminals."
    ;;
aus)
    systemctl disable --now makerspace-nur-https 2>/dev/null || true
    rm -f "$UNIT" "$REGELN"
    systemctl daemon-reload
    echo "Sperre aufgehoben. Die Dienste sind wieder direkt und ohne Login erreichbar."
    ;;
status)
    if nft list table $TABELLE 2>/dev/null; then echo "Sperre ist an."; else echo "Sperre ist aus."; fi
    ;;
*)
    sed -n '2,9p' "$0"
    exit 1
    ;;
esac
