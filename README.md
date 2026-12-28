# Makerspace-Verwaltung

Die Webdienste für einen Makerspace, größtenteils als Submodule. HTTPS und Login: [https/README.md](https/README.md).

Alles läuft auf einem Linux-Rechner mit systemd, z. B. einem Mini-PC, einer VM oder einem Raspberry Pi. Die Skripte in
`https/` installieren Pakete mit `apt`, brauchen also Debian, Ubuntu oder Raspberry Pi OS. Ordner und Benutzer sind frei wählbar,
`mein-server` steht in den Anleitungen für den Namen des Rechners.

Die Dateien `*.service` in den Repos sind Vorlagen: `@USER@` und `@DIR@` ersetzt der `sed`-Befehl aus der jeweiligen
Anleitung.

## Alle Webdienste starten

```bash
./webdienste.sh start              # alle, außer Webmail
./webdienste.sh status             # was läuft, was fehlt
./webdienste.sh restart logger     # nur einen Dienst
./webdienste.sh stop               # alle
```

Ohne `sudo` aufrufen, das Skript fragt selbst nach dem Passwort. Die Kürzel zeigt `status`.

- `start` benutzt die systemd-Dienste und Container, die auf dem Server **schon eingerichtet** sind. Fehlende meldet es
  als „nicht eingerichtet“, einrichten geht mit `install`, siehe unten.
- Ist der Port eines Dienstes schon belegt, startet es keinen zweiten.
- Nach dem Start wartet es bis zu 30 Sekunden, ob jeder Dienst auf seinem Port antwortet. Sonst nennt es den Befehl
  für das Log.
- **Webmail** startet nur mit `./webdienste.sh start webmail`. Es hat keinen eigenen Login und ist über Port 8055 offen, bis
  `https/nur-https.sh an` die direkten Ports sperrt.
- Steht bei einem Dienst „startet nicht beim Booten“, hilft `sudo systemctl enable <dienstname>`.

Heißt ein Dienst auf dem Server anders als erwartet, zeigt `status` bei laufendem Dienst den echten Namen. Den dann in
`webdienste.local` neben dem Skript eintragen (nicht in Git), eine Zeile je Dienst:

```
vault-makerspace=mein-dienstname
```

## Einrichten und entfernen

```bash
./webdienste.sh install              # alles, was fehlt; fragt vorher
./webdienste.sh install logger       # nur einen Dienst
./webdienste.sh deinstall logger     # wieder entfernen, Daten bleiben
```

`install` holt leere Submodule, legt die Python-Umgebungen und die fehlende Konfiguration an, schreibt die systemd-Units
und startet die Dienste, auch beim Booten. Caddy und Login richtet es über `https/install.sh` ein, beide zusammen.

- **Vorhandenes bleibt, wie es ist:** Eingerichtete Dienste, belegte Ports, `.env`, `config.yaml` und Datenbanken fasst
  `install` nicht an. Läuft ein Dienst unter anderem Namen, vorher in `webdienste.local` eintragen.
- **Nur auf Nennung:** `webmail` (kein Login, wird eingerichtet, aber nicht gestartet) und `usb-bridge` (braucht ein
  angeschlossenes Terminal).
- **Nicht dabei:** Repair-Café und Heimnetz haben eigene Repos, der Node-Exporter ist ein `apt`-Paket.
- **Vault-Renderer:** zeigt `vault/20-Bereiche/Makerspace` und `vault/20-Bereiche/Repair-Cafe`. Andere Ordner mit
  `sudo systemctl edit vault-renderer-makerspace` und `Environment=VAULT_PATH=…` im Abschnitt `[Service]`.
- **Makerspace-Logger:** Benutzer `admin`, das Passwort erzeugt `install` zufällig und schreibt es als `ADMIN_PASSWORD` in
  `makerspace-logger/.env`. Zum Ändern dort eintragen und `./webdienste.sh restart logger`.
- **OpenSCAD** läuft in Docker, das muss vorher installiert sein.
- **Labelwerk** druckt auf dem Drucker, der am Server hängt oder mit ihm gekoppelt ist. Drucker einrichten:
  [labelwerk](https://github.com/robotfreak/labelwerk). Es lauscht nur auf dem Server selbst, von anderen Geräten geht es über Caddy auf
  Port 18766. Die Label-Knöpfe in Lagerverwaltung und Logger brauchen dafür `LABELWERK_URL`, siehe
  [https/README.md](https/README.md#3-links-umstellen).

`deinstall` entfernt nur, was `install` eingerichtet hat, samt Autostart und Python-Umgebung. Von Hand eingerichtete
Dienste bleiben stehen. Datenbanken, `.env`, `config.yaml`, Login-Benutzer und die CA werden nie gelöscht.
