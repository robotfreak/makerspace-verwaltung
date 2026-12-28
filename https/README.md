# HTTPS für alle Webdienste auf dem Raspi

Ein [Caddy](https://caddyserver.com/) auf dem Raspi nimmt HTTPS an und reicht an die Dienste weiter.
Die Dienste selbst bleiben, wie sie sind. Zertifikate stellt Caddy mit einer eigenen kleinen CA aus und
erneuert sie selbst. Jedes Gerät muss dieser CA einmal vertrauen, danach gibt es keine Warnungen mehr.

| Dienst | Bisher | HTTPS |
|---|---|---|
| Web-Dashboard | `http://raspi500.local:8050` | `https://raspi500.local` |
| Lagerverwaltung | `https://raspi500.local:5000` | `https://raspi500.local:15000` |
| Repair-Café | `:5002` | `:15002` |
| Vault-Renderer Makerspace | `:8053` | `:18053` |
| Vault-Renderer Repair-Café | `:8054` | `:18054` |
| Himalaya-Webmail | `:8055` | `:18055` |
| Makerspace-Logger | `:8080` | `:18080` |
| Heimnetz | `:8088` | `:18088` |
| OpenSCAD-Web-UI | `:8765` | `:18765` |
| Node-Exporter | `:9100` | `:19100` |

Regel: HTTPS-Port = bisheriger Port + 10000. Läuft ein Dienst nicht, antwortet sein HTTPS-Port mit 502.

Labelwerk fehlt in der Liste, weil es nur auf dem eigenen Rechner unter `http://localhost:8765` lauscht.
Dort geht nichts übers Netz, und Browser behandeln `localhost` wie eine HTTPS-Seite.

## 1. Caddy einrichten

```bash
cd ~/work/makerspace-verwaltung/https
sudo ./install.sh
```

Das Skript trägt Rechnername, `.local`-Name und die aktuellen IPv4-Adressen ins Zertifikat ein. Weitere
Namen einfach anhängen, z. B. `sudo ./install.sh raspi500-home`. Ändert sich die IP-Adresse oder die
`Caddyfile.vorlage`, das Skript noch einmal ausführen. HTTP bleibt in diesem Schritt überall offen.

## 2. Geräten die CA beibringen

Auf jedem Gerät `http://raspi500.local/ca.crt` öffnen und installieren:

- **Android:** Einstellungen → Sicherheit → Verschlüsselung und Anmeldedaten → Zertifikat installieren → CA-Zertifikat
- **iOS/iPadOS:** Profil unter Einstellungen → Allgemein → VPN und Geräteverwaltung installieren, danach unter
  Allgemein → Info → Zertifikatsvertrauenseinstellungen einschalten
- **Debian/Ubuntu:** nach `/usr/local/share/ca-certificates/raspi500.crt` kopieren und `sudo update-ca-certificates`.
  Firefox und Chrome haben eigene Listen: dort in den Zertifikatseinstellungen als Zertifizierungsstelle importieren.

Die Datei kommt über HTTP. Wer sichergehen will, vergleicht den SHA-256-Fingerabdruck mit der Ausgabe von
`install.sh`. Der private Schlüssel der CA liegt unter `/var/lib/caddy` und darf den Raspi nie verlassen: Wer ihn
hat, kann für alle diese Geräte beliebige Seiten fälschen.

## 3. Links umstellen

- **Dashboard:** in `config.yaml` die Adressen aus `config.yaml.example` übernehmen (`https://{host}:18080` usw.) und
  `sudo systemctl restart web-dashboard`.
- **Labelwerk:** `print_server.py` mit `--ca ca.crt --inventory https://raspi500.local:15000 --logger https://raspi500.local:18080` starten.

## 4. HTTP abschalten

Erst wenn alle Geräte über HTTPS funktionieren:

```bash
sudo ./nur-https.sh an       # rückgängig mit: aus
```

Danach sind die alten HTTP-Ports von anderen Geräten aus gesperrt. Auf dem Raspi selbst bleiben sie offen, die
USB-Bridge des Loggers und die Health Checks laufen also weiter. Port 5000 bleibt offen, er spricht schon HTTPS.

Vorher beachten:

- **ESP32-Terminal über WLAN** (`USE_USB_SERIAL 0`): braucht HTTP auf 8080. Dann `8080` aus `PORTS` in
  `nur-https.sh` streichen. Über USB ist nichts zu tun.
- **Repair-Café:** Der Link „Vault-Doku“ zeigt fest auf `http://raspi500-home:8054/` und muss vorher auf
  `https://…:18054/` geändert werden. Tablets brauchen die CA und die neue Adresse.
- **Prometheus** o. Ä. auf einem anderen Rechner muss den Node-Exporter über `:19100` abfragen.
