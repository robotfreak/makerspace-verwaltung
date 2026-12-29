# HTTPS und Login für alle Webdienste auf dem Server

Ein [Caddy](https://caddyserver.com/) auf dem Server nimmt HTTPS an und reicht an die Dienste weiter.
Die Dienste selbst bleiben, wie sie sind. Zertifikate stellt Caddy mit einer eigenen kleinen CA aus und
erneuert sie selbst. Vor den Diensten steht ein gemeinsamer Login (`login.py`): einmal anmelden, dann gehen alle
Dienste 30 Tage lang. Jedes Gerät muss dieser CA einmal vertrauen, danach gibt es keine Warnungen mehr.

| Dienst | Bisher | HTTPS |
|---|---|---|
| Web-Dashboard | `http://mein-server.local:8050` | `https://mein-server.local` |
| Lagerverwaltung | `:5000`, nur noch auf dem Server selbst | `https://mein-server.local:15000` |
| Repair-Café | `:5002` | `:15002` |
| Vault-Renderer Makerspace | `:8053` | `:18053` |
| Vault-Renderer Repair-Café | `:8054` | `:18054` |
| Himalaya-Webmail | `:8055` | `:18055` |
| Makerspace-Logger | `:8080` | `:18080` |
| Heimnetz | `:8088` | `:18088` |
| OpenSCAD-Web-UI | `:8765` | `:18765` |
| Labelwerk | `:8766`, nur auf dem Server selbst | `:18766` |
| Node-Exporter | `:9100` | `:19100` |

Regel: HTTPS-Port = bisheriger Port + 10000. Läuft ein Dienst nicht, antwortet sein HTTPS-Port mit 502.

Labelwerk druckt auf dem Drucker, der am Server hängt oder mit ihm gekoppelt ist. Hängt der Drucker an einem anderen
Rechner, startet man es dort wie bisher von Hand unter `http://localhost:8765`, ganz ohne Caddy.

## 1. Caddy einrichten

```bash
cd makerspace-verwaltung/https
sudo ./install.sh
```

Das Skript trägt Rechnername, `.local`-Name und die aktuellen IPv4-Adressen ins Zertifikat ein. Weitere
Namen einfach anhängen, z. B. `sudo ./install.sh mein-server-home`. Ändert sich die IP-Adresse oder die
`Caddyfile.vorlage`, das Skript noch einmal ausführen. Beim ersten Mal fragt es nach Benutzer und Passwort
für den Login.

**Wichtig:** Die alten Ports bleiben in diesem Schritt offen und gehen am Login vorbei. Geschützt sind die
Dienste erst nach Schritt 4.

### Benutzer verwalten

```bash
sudo ./login.py benutzer liste
sudo ./login.py benutzer setzen anna --nur dashboard,inventory   # nur diese Dienste
sudo ./login.py benutzer setzen peter                              # alle Dienste, auch für ein neues Passwort
sudo ./login.py benutzer loeschen anna
```

Änderungen gelten sofort. Ein neues Passwort meldet den Benutzer überall ab. Abmelden geht auf
`https://mein-server.local/login`. Nach acht Fehlversuchen ist die Adresse 15 Minuten gesperrt.

### Was ohne gemeinsamen Login erreichbar ist

- **Makerspace-Logger:** hat einen eigenen Login (`admin`, `ADMIN_PASSWORD` in der `.env`). Offen sind dort wie bisher
  die Filamentliste für Labelwerk und die Terminal-Endpunkte, solange `TERMINAL_TOKEN` leer ist.
- **Ortsliste der Lagerverwaltung:** `GET /api/locations` für Labelwerk, nur lesend.
- **CA-Zertifikat:** `http://mein-server.local/ca.crt`.
- **Aufrufe vom Server selbst** über `localhost`, damit die Health Checks laufen.

### Lagerverwaltung ohne eigenes Zertifikat

Die Lagerverwaltung spricht nur noch HTTP und nur auf `127.0.0.1:5000`. Ihr altes `cert.pem` braucht niemand mehr.
Beim Umstieg müssen beide Seiten zusammen wechseln, sonst antwortet `:15000` mit einem Fehler:

1. Neuen Stand von `inventory` holen und den Dienst neu starten.
2. Direkt danach `sudo ./install.sh` ausführen. Es warnt, wenn die Lagerverwaltung noch die alte Version ist.

`https://mein-server.local:5000` geht danach nicht mehr. Lesezeichen und Labelwerk brauchen `:15000`.

## 2. Geräten die CA beibringen

Auf jedem Gerät `http://mein-server.local/ca.crt` öffnen und installieren:

- **Android:** Einstellungen → Sicherheit → Verschlüsselung und Anmeldedaten → Zertifikat installieren → CA-Zertifikat
- **iOS/iPadOS:** Profil unter Einstellungen → Allgemein → VPN und Geräteverwaltung installieren, danach unter
  Allgemein → Info → Zertifikatsvertrauenseinstellungen einschalten
- **Debian/Ubuntu:** nach `/usr/local/share/ca-certificates/mein-server.crt` kopieren und `sudo update-ca-certificates`.
  Firefox und Chrome haben eigene Listen: dort in den Zertifikatseinstellungen als Zertifizierungsstelle importieren.

Die Datei kommt über HTTP. Wer sichergehen will, vergleicht den SHA-256-Fingerabdruck mit der Ausgabe von
`install.sh`. Der private Schlüssel der CA liegt unter `/var/lib/caddy` und darf den Server nie verlassen: Wer ihn
hat, kann für alle diese Geräte beliebige Seiten fälschen.

## 3. Links umstellen

- **Dashboard:** in `config.yaml` die Adressen aus `config.yaml.example` übernehmen (`https://{host}:18080` usw.) und
  `sudo systemctl restart web-dashboard`.
- **Labelwerk auf dem Server:** Damit die Label-Knöpfe in Lagerverwaltung und Logger dorthin führen, in beide `.env`
  `LABELWERK_URL=https://mein-server.local:18766` eintragen und die zwei Dienste neu starten.
- **Labelwerk auf einem anderen Rechner:** `print_server.py` mit `--ca ca.crt --inventory https://mein-server.local:15000 --logger https://mein-server.local:18080` starten.

## 4. Direkte Ports sperren

Erst wenn alle Geräte über HTTPS funktionieren:

```bash
sudo ./nur-https.sh an       # rückgängig mit: aus
```

Danach kommen andere Geräte nur noch über HTTPS und Login an die Dienste. Die alten Ports sind für sie gesperrt. Auf dem Server selbst bleiben sie offen, die
Health Checks laufen also weiter.

Ausnahme ist der **Makerspace-Logger**: Port 8080 bleibt offen, weil die ESP32-Terminals über WLAN dort HTTP sprechen.
Im Browser trotzdem immer `https://mein-server.local:18080` benutzen, über 8080 geht das Admin-Passwort unverschlüsselt
durchs Netz.

Vorher beachten:

- **Repair-Café:** Der Link „Vault-Doku“ zeigt fest auf `http://<server>:8054/` und muss vorher auf
  `https://…:18054/` geändert werden. Tablets brauchen die CA und die neue Adresse.
- **Labelwerk auf einem anderen Rechner** muss die Lagerverwaltung über `:15000` abfragen, nicht mehr über `:5000`.
- **Prometheus** o. Ä. auf einem anderen Rechner kommt nicht mehr an den Node-Exporter. Dann `9100` aus `PORTS` streichen.
