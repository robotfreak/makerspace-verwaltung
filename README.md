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

- Das Skript startet die systemd-Dienste und Container, die auf dem Server **schon eingerichtet** sind. Es richtet keine
  neuen ein. Dienste ohne Einrichtung meldet es als „nicht eingerichtet“.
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
