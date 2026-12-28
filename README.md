# Makerspace-Verwaltung

Die Webdienste auf dem Raspi, größtenteils als Submodule. HTTPS und Login: [https/README.md](https/README.md).

## Alle Webdienste starten

```bash
./webdienste.sh start              # alle, außer Webmail
./webdienste.sh status             # was läuft, was fehlt
./webdienste.sh restart logger     # nur einen Dienst
./webdienste.sh stop               # alle
```

Ohne `sudo` aufrufen, das Skript fragt selbst nach dem Passwort. Die Kürzel zeigt `status`.

- Das Skript startet die systemd-Dienste und Container, die auf dem Raspi **schon eingerichtet** sind. Es richtet keine
  neuen ein. Dienste ohne Einrichtung meldet es als „nicht eingerichtet“.
- Ist der Port eines Dienstes schon belegt, startet es keinen zweiten.
- Nach dem Start wartet es bis zu 30 Sekunden, ob jeder Dienst auf seinem Port antwortet. Sonst nennt es den Befehl
  für das Log.
- **Webmail** startet nur mit `./webdienste.sh start webmail`. Es hat keinen eigenen Login und ist über Port 8055 offen, bis
  `https/nur-https.sh an` die direkten Ports sperrt.
- Steht bei einem Dienst „startet nicht beim Booten“, hilft `sudo systemctl enable <dienstname>`.

Heißt ein Dienst auf dem Raspi anders als erwartet, zeigt `status` bei laufendem Dienst den echten Namen. Den dann in
`webdienste.local` neben dem Skript eintragen (nicht in Git), eine Zeile je Dienst:

```
vault-makerspace=mein-dienstname
```
