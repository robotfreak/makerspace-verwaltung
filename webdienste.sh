#!/bin/bash
# Startet, stoppt, prüft und installiert alle Webdienste auf dem Server gemeinsam.
#
#   ./webdienste.sh start     [kürzel ...]    ohne Kürzel: alle außer Webmail
#   ./webdienste.sh stop      [kürzel ...]    ohne Kürzel: alle
#   ./webdienste.sh restart   [kürzel ...]    ohne Kürzel: alle, Webmail nur wenn es läuft
#   ./webdienste.sh status    [kürzel ...]    zeigt auch die Kürzel
#   ./webdienste.sh install   [kürzel ...]    richtet ein, was fehlt; ohne Kürzel: fragt vorher
#   ./webdienste.sh deinstall [kürzel ...]    entfernt, was install eingerichtet hat; Daten bleiben
#
# Ohne sudo aufrufen, das Skript fragt selbst nach. start, stop und restart benutzen nur
# systemd-Dienste und Container, die auf dem Server schon eingerichtet sind.
set -uo pipefail

# Kürzel | Port (- = keiner) | Name | mögliche systemd-Dienste oder docker:Container,Container
# Die Reihenfolge ist die Startreihenfolge, gestoppt wird rückwärts.
DIENSTE="
inventory         | 5000 | Lagerverwaltung            | inventory inventory-hermes
logger            | 8080 | Makerspace-Logger          | makerspace-logger
usb-bridge        | -    | USB-Bridge des Loggers     | usb-serial-bridge
repair-cafe       | 5002 | Repair-Café                | repair-cafe
vault-makerspace  | 8053 | Vault-Renderer Makerspace  | vault-renderer-makerspace makerspace-vault-renderer vault-makerspace
vault-repair-cafe | 8054 | Vault-Renderer Repair-Café | vault-renderer vault-renderer-repair-cafe
openscad          | 8765 | OpenSCAD-Web-UI            | openscad-webui docker:openscad-redis,openscad-worker,openscad-web
labelwerk         | 8766 | Labelwerk                  | labelwerk
heimnetz          | 8088 | Heimnetz                   | heimnetz
metriken          | 9100 | Node-Exporter              | prometheus-node-exporter node_exporter node-exporter
webmail           | 8055 | Himalaya-Webmail           | himalaya-webmail
dashboard         | 8050 | Web-Dashboard              | web-dashboard ki-os-dashboard makerspace-dashboard
login             | 8049 | Gemeinsamer Login          | makerspace-login
caddy             | 443  | Caddy (HTTPS)              | caddy
"

# Diese Dienste starten nur, wenn man sie nennt. Das Webmail hat keinen eigenen Login.
NUR_EINZELN="webmail"

# Heißt ein Dienst auf dem Server anders: Zeilen "kürzel=dienstname" in diese Datei (nicht in Git).
BASIS=$(dirname "$(readlink -f "$0")")
LOKAL=$BASIS/webdienste.local

WARTEN=${WARTEN:-30}    # Sekunden, bis ein gestarteter Dienst auf seinem Port antworten muss

hilfe() { sed -n '2,12s/^# \{0,1\}//p' "$0"; }

# --- Tabelle ---

declare -A PORT NAME KANDIDATEN ZIEL
ALLE=()

lies_tabelle() {
    local k p n u
    while IFS='|' read -r k p n u; do
        read -r k <<< "$k"; read -r p <<< "$p"; read -r n <<< "$n"
        [ -n "$k" ] || continue
        ALLE+=("$k"); PORT[$k]=$p; NAME[$k]=$n; KANDIDATEN[$k]=$u
    done <<< "$DIENSTE"
    [ -f "$LOKAL" ] || return 0
    while IFS='=' read -r k u; do
        read -r k <<< "$k"
        [[ -z $k || $k == \#* ]] && continue
        [ -n "${NAME[$k]:-}" ] || { echo "Unbekanntes Kürzel in $LOKAL: $k" >&2; exit 2; }
        KANDIDATEN[$k]=$u
    done < "$LOKAL"
}

# --- systemd und Docker ---
# Ein Ziel ist system:NAME, user:NAME oder docker:CONTAINER,CONTAINER

sysctl_() {     # sysctl_ system|user argumente ...
    local art=$1; shift
    if [ "$art" = user ]; then systemctl --user "$@"; else systemctl "$@"; fi
}

docker_() {
    if docker info >/dev/null 2>&1; then docker "$@"; else sudo docker "$@"; fi
}

vorhanden() {
    local art=${1%%:*} name=${1#*:}
    case $art in
        docker) command -v docker >/dev/null && docker_ container inspect "${name##*,}" >/dev/null 2>&1 ;;
        *) [ "$(sysctl_ "$art" show -p LoadState --value "$name" 2>/dev/null)" = loaded ] ;;
    esac
}

aktiv() {
    local art=${1%%:*} name=${1#*:}
    case $art in
        docker) [ "$(docker_ container inspect -f '{{.State.Running}}' "${name##*,}" 2>/dev/null)" = true ] ;;
        *) sysctl_ "$art" is-active --quiet "$name" ;;
    esac
}

# systemd versucht es immer wieder oder hat aufgegeben
gescheitert() {
    local art=${1%%:*} name=${1#*:}
    [ "$art" != docker ] && [[ $(sysctl_ "$art" show -p ActiveState --value "$name") =~ ^(activating|failed)$ ]]
}

autostart() {
    local art=${1%%:*} name=${1#*:}
    case $art in
        docker) [[ $(docker_ container inspect -f '{{.HostConfig.RestartPolicy.Name}}' "${name##*,}") =~ ^(always|unless-stopped)$ ]] ;;
        *) sysctl_ "$art" is-enabled --quiet "$name" 2>/dev/null ;;
    esac
}

schalte() {     # schalte start|stop|restart ziel
    local art=${2%%:*} name=${2#*:}
    case $art in
        docker) docker_ "$1" ${name//,/ } >/dev/null ;;
        user) systemctl --user "$1" "$name" ;;
        system) sudo systemctl "$1" "$name" ;;
    esac
}

logbefehl() {
    local art=${1%%:*} name=${1#*:}
    case $art in
        docker) echo "docker logs --tail 50 ${name##*,}" ;;
        user) echo "journalctl --user -u $name -n 50" ;;
        system) echo "sudo journalctl -u $name -n 50" ;;
    esac
}

# Setzt ZIEL[kürzel]. Sind mehrere Kandidaten eingerichtet, gewinnt der laufende, dann der mit Autostart.
finde_ziel() {
    local k=$1 u z erster="" mit_autostart=""
    for u in ${KANDIDATEN[$k]}; do
        for z in $([[ $u == docker:* ]] && echo "$u" || echo "system:$u user:$u"); do
            vorhanden "$z" || continue
            if aktiv "$z"; then ZIEL[$k]=$z; return; fi
            erster=${erster:-$z}
            [ -n "$mit_autostart" ] || { autostart "$z" && mit_autostart=$z; }
        done
    done
    ZIEL[$k]=${mit_autostart:-$erster}
}

# --- Ports ---

lauscht() { [ -n "$(ss -Hltn "( sport = :$1 )")" ]; }

# Wer hält den Port? systemd-Dienst oder Prozess, leer wenn nicht erkennbar
port_inhaber() {
    local zeile pid dienst
    zeile=$(ss -Hltnp "( sport = :$1 )" | head -n 1)
    [[ $zeile =~ \"([^\"]+)\",pid=([0-9]+) ]] || return 0
    pid=${BASH_REMATCH[2]}
    dienst=$(grep -oE '[^/]+\.service$' "/proc/$pid/cgroup" 2>/dev/null | head -n 1)
    if [ -n "$dienst" ]; then echo "$dienst"; else echo "${BASH_REMATCH[1]}, Prozess $pid"; fi
}

bereit() { [ "${PORT[$1]}" = - ] || lauscht "${PORT[$1]}"; }

# --- Befehle ---

zeile() { printf '%s %-18s %s\n' "$1" "$2" "$3"; }

FEHLER=0
OFFEN=()        # nicht eingerichtet
GESTARTET=()

starte() {      # starte start|restart kürzel ...
    local befehl=$1 k p; shift
    for k in "$@"; do
        p=${PORT[$k]}
        if [ -z "${ZIEL[$k]}" ] || ! aktiv "${ZIEL[$k]}"; then
            # Läuft der Dienst schon auf anderem Weg, darf kein zweiter dazukommen
            if [ "$p" != - ] && lauscht "$p"; then
                local wer; wer=$(port_inhaber "$p")
                zeile "!" "$k" "Port $p ist schon belegt (${wer:-Inhaber nicht erkennbar}), nichts geändert"
                continue
            fi
            if [ -z "${ZIEL[$k]}" ]; then OFFEN+=("$k"); continue; fi
        elif [ "$befehl" = start ] && bereit "$k"; then
            zeile "✓" "$k" "läuft schon"
            continue
        fi
        if [ "$k" = webmail ] && ! systemctl is-active --quiet makerspace-nur-https; then
            zeile "!" "$k" "Port $p ist ohne Login im Netz offen, solange https/nur-https.sh nicht an ist"
        fi
        if schalte "$befehl" "${ZIEL[$k]}"; then
            GESTARTET+=("$k")
        else
            zeile "✗" "$k" "Start fehlgeschlagen: $(logbefehl "${ZIEL[$k]}")"
            FEHLER=1
        fi
    done
    warte_auf_start
}

warte_auf_start() {
    local ende=$((SECONDS + WARTEN)) k rest
    [ ${#GESTARTET[@]} -gt 0 ] || return 0
    sleep 1     # ein Dienst, der sofort abstürzt, soll nicht als gestartet gelten
    while :; do
        rest=()
        for k in "${GESTARTET[@]}"; do
            if aktiv "${ZIEL[$k]}" && bereit "$k"; then
                zeile "✓" "$k" "gestartet (${ZIEL[$k]#*:})"
            else
                rest+=("$k")
            fi
        done
        GESTARTET=(${rest[@]+"${rest[@]}"})
        [ ${#GESTARTET[@]} -gt 0 ] && [ $SECONDS -lt $ende ] || break
        sleep 1
    done
    for k in ${GESTARTET[@]+"${GESTARTET[@]}"}; do
        zeile "✗" "$k" "antwortet nach $WARTEN s nicht: $(logbefehl "${ZIEL[$k]}")"
        FEHLER=1
    done
}

stoppe() {
    local i k p wer
    for ((i = $#; i > 0; i--)); do
        k=${!i}; p=${PORT[$k]}
        if [ -n "${ZIEL[$k]}" ] && { aktiv "${ZIEL[$k]}" || gescheitert "${ZIEL[$k]}"; }; then
            if schalte stop "${ZIEL[$k]}"; then zeile "✓" "$k" "gestoppt"
            else zeile "✗" "$k" "Stoppen fehlgeschlagen"; FEHLER=1; fi
        elif [ "$p" != - ] && lauscht "$p"; then
            wer=$(port_inhaber "$p")
            zeile "!" "$k" "Port $p gehört ${wer:-einem unbekannten Prozess}, nicht angefasst"
        elif [ -z "${ZIEL[$k]}" ]; then
            OFFEN+=("$k")
        else
            zeile "✓" "$k" "war schon aus"
        fi
    done
}

zeige_status() {
    local k p z text wer
    for k in "$@"; do
        p=${PORT[$k]}; z=${ZIEL[$k]}
        text="${NAME[$k]}"; [ "$p" = - ] || text+=", Port $p"
        if [ -n "$z" ] && aktiv "$z"; then
            text+=", ${z#*:}"
            autostart "$z" || text+=", startet nicht beim Booten"
            if bereit "$k"; then zeile "✓" "$k" "$text"
            else zeile "✗" "$k" "$text: läuft, antwortet aber nicht auf dem Port"; FEHLER=1; fi
        elif [ "$p" != - ] && lauscht "$p"; then
            wer=$(port_inhaber "$p")
            zeile "!" "$k" "$text: läuft als ${wer:-unbekannter Prozess}"
        elif [ -n "$z" ] && gescheitert "$z"; then
            zeile "✗" "$k" "$text, ${z#*:}: startet nicht, siehe $(logbefehl "$z")"
            FEHLER=1
        elif [ -n "$z" ]; then
            zeile "○" "$k" "$text, ${z#*:}: aus"
        else
            zeile "-" "$k" "$text: nicht eingerichtet"
        fi
    done
}

# --- Einrichten ---

UNITS=/etc/systemd/system
MARKE="# Eingerichtet von webdienste.sh"    # nur Units mit dieser Zeile entfernt deinstall wieder
VENV_MARKE=.webdienste

# Ohne Nennung nicht dabei: Webmail (kein Login) und USB-Bridge (braucht ein angeschlossenes Terminal)
INSTALL_EINZELN="webmail usb-bridge"

# Gehören nicht zu diesem Repo, install nennt nur den Weg dorthin
declare -A FREMD=(
    [repair-cafe]="eigenes Repo, siehe https://github.com/robotfreak/repair-cafe"
    [heimnetz]="eigenes Repo, siehe https://github.com/robotfreak/heimnetz"
    [metriken]="Paket: sudo apt install prometheus-node-exporter"
)

declare -A UNIT=(
    [inventory]=inventory
    [logger]=makerspace-logger
    [usb-bridge]=usb-serial-bridge
    [vault-makerspace]=vault-renderer-makerspace
    [vault-repair-cafe]=vault-renderer-repair-cafe
    [labelwerk]=labelwerk
    [webmail]=himalaya-webmail
    [dashboard]=web-dashboard
)

# Was deinstall liegen lässt
declare -A DATEN=(
    [inventory]="inventory.db, databases/, static/uploads/, .env und wled_config.json in inventory/"
    [logger]="Datenbank und .env in makerspace-logger/"
    [openscad]="designs/, output/ und presets.db in openscad-webui/"
    [dashboard]="web-dashboard/config.yaml"
    [caddy]="Benutzer in /etc/makerspace-login, CA in /var/lib/caddy, Paket caddy"
)

frage() {
    local antwort
    read -rp "$1 [j/N] " antwort || { echo; return 1; }
    [[ $antwort == [jJ]* ]]
}

meldung() { echo "    $*"; }

ZUGAENGE=()     # neu angelegte Zugänge, install zeigt sie am Ende

zufall() { python3 -c 'import secrets; print(secrets.token_hex(32))'; }

enthaelt() { [[ " $1 " == *" $2 "* ]]; }

# hole ordner datei: Submodul holen, falls es noch leer ist. datei muss danach da sein.
hole() {
    if [ -z "$(ls -A "$BASIS/$1" 2>/dev/null)" ]; then
        meldung "hole Submodul $1"
        git -C "$BASIS" submodule --quiet update --init -- "$1" || return 1
    fi
    [ -e "$BASIS/$1/$2" ] || { meldung "$1/$2 fehlt"; return 1; }
}

# python_umgebung ordner paket ...    (Pakete oder -r datei)
python_umgebung() {
    local venv=$1/venv; shift
    if [ ! -e "$venv" ]; then
        if ! python3 -c 'import ensurepip, venv' 2>/dev/null; then
            command -v apt-get >/dev/null || { meldung "Das Python-Modul venv fehlt"; return 1; }
            sudo apt-get install -y python3-venv || return 1
        fi
        meldung "lege Python-Umgebung an"
        if ! python3 -m venv "$venv"; then rm -rf "${venv:?}"; return 1; fi
        touch "$venv/$VENV_MARKE"
    fi
    "$venv/bin/python" -m pip install -q --disable-pip-version-check "$@" || {
        meldung "Python-Pakete in $venv ließen sich nicht installieren"; return 1; }
}

# Unit von stdin. Eine vorhandene Datei wird nie überschrieben.
schreibe_unit() {
    local datei=$UNITS/$1.service
    [ ! -e "$datei" ] || { meldung "$datei gibt es schon"; return 1; }
    { echo "$MARKE"; cat; } | sudo tee "$datei" >/dev/null && sudo systemctl daemon-reload
}

# vorlage_aktuell datei
vorlage_aktuell() {
    grep -q '^WorkingDirectory=@DIR@' "$1" && return 0
    meldung "$1 ist noch der alte Stand. Erst aktualisieren: git submodule update --init"
    return 1
}

# Vorlage von stdin ausfüllen: ordner
fuelle_vorlage() { sed "/^#/d; s|@USER@|$(id -un)|g; s|@HOME@|$HOME|g; s|@DIR@|$1|g"; }

richte_ein_inventory() {
    local d=$BASIS/inventory
    hole inventory deploy/inventory.service && vorlage_aktuell "$d/deploy/inventory.service" &&
        python_umgebung "$d" -r "$d/requirements.txt" || return 1
    if ! grep -qs '^SECRET_KEY=' "$d/.env"; then
        (umask 077; echo "SECRET_KEY=$(zufall)" >> "$d/.env") || return 1
    fi
    # schema.sql löscht vorhandene Tabellen, deshalb nur in eine neue Datei
    if [ ! -e "$d/inventory.db" ] && ! grep -q '^INVENTORY_DB=' "$d/.env"; then
        python3 - "$d" <<'PY' || return 1
import os, sqlite3, sys
os.chdir(sys.argv[1])
with open("schema.sql", encoding="utf-8") as f:
    schema = f.read()
os.close(os.open("inventory.db", os.O_CREAT | os.O_EXCL, 0o644))
db = sqlite3.connect("inventory.db")
db.executescript(schema)
db.close()
PY
        meldung "leere Datenbank angelegt: inventory/inventory.db"
    fi
    fuelle_vorlage "$d" < "$d/deploy/inventory.service" | schreibe_unit "${UNIT[inventory]}"
}

richte_ein_logger() {
    local d=$BASIS/makerspace-logger db
    hole makerspace-logger server/run_flask_8080.py || return 1
    if grep -q "'/home/" "$d/server/run_flask_8080.py"; then
        meldung "makerspace-logger ist noch der alte Stand. Erst aktualisieren: git submodule update --init"
        return 1
    fi
    python_umgebung "$d/server" -r "$d/server/requirements.txt" || return 1
    if [ ! -e "$d/.env" ]; then
        (umask 077; sed "s|^FLASK_SECRET_KEY=.*|FLASK_SECRET_KEY=$(zufall)|
            s|^ADMIN_PASSWORD=.*|ADMIN_PASSWORD=$(zufall | cut -c1-16)|
            s|^\(TELEGRAM_[A-Z_]*\)=.*|\1=|" "$d/.env.example" > "$d/.env") || return 1
        ZUGAENGE+=("${NAME[logger]}: Benutzer admin, Passwort anzeigen mit: grep ADMIN_PASSWORD $d/.env")
    fi
    # start.sh legt die Datenbank in data/ an, der Dienst sonst in server/data/
    db=$d/server/data/makerspace.db
    [ -e "$db" ] || [ ! -e "$d/data/makerspace.db" ] || db=$d/data/makerspace.db
    schreibe_unit "${UNIT[logger]}" <<UNIT
[Unit]
Description=Makerspace-Logger
After=network-online.target
Wants=network-online.target

[Service]
User=$(id -un)
WorkingDirectory=$d/server
Environment=DATABASE_PATH=$db
ExecStart=$d/server/venv/bin/python run_flask_8080.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
}

richte_ein_usb-bridge() {
    local d=$BASIS/makerspace-logger
    hole makerspace-logger server/usb_serial_bridge.py &&
        python_umgebung "$d/server" pyserial requests || return 1
    # Gruppe dialout: Zugriff auf /dev/ttyUSB*. Die .env enthält den TERMINAL_TOKEN.
    schreibe_unit "${UNIT[usb-bridge]}" <<UNIT
[Unit]
Description=USB-Bridge zwischen Terminal und Makerspace-Logger
After=${UNIT[logger]}.service

[Service]
User=$(id -un)
SupplementaryGroups=dialout
WorkingDirectory=$d/server
EnvironmentFile=-$d/.env
ExecStart=$d/server/venv/bin/python -u usb_serial_bridge.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
}

# richte_ein_vault kürzel ordner titel. Beide Instanzen teilen sich Code und Python-Umgebung.
richte_ein_vault() {
    local d=$BASIS/vault-renderer werte
    hole vault-renderer vault-renderer.service && vorlage_aktuell "$d/vault-renderer.service" &&
        hole vault "$2" && python_umgebung "$d" -r "$d/requirements.txt" || return 1
    # Umgebungsvariablen der Unit gehen einer .env im Ordner vor
    werte="Environment=\"VAULT_PATH=$BASIS/vault/$2\" \"VAULT_TITLE=$3\" PORT=${PORT[$1]}"
    fuelle_vorlage "$d" < "$d/vault-renderer.service" |
        sed "/^WorkingDirectory=/a $werte" | schreibe_unit "${UNIT[$1]}"
}
richte_ein_vault-makerspace() { richte_ein_vault vault-makerspace 20-Bereiche/Makerspace "Makerspace"; }
richte_ein_vault-repair-cafe() { richte_ein_vault vault-repair-cafe 20-Bereiche/Repair-Cafe "Repair-Café"; }

richte_ein_webmail() {
    local d=$BASIS/himalaya-web
    PATH="$HOME/.local/bin:$PATH" command -v himalaya >/dev/null || {
        meldung "Das Programm himalaya fehlt, siehe https://github.com/pimalaya/himalaya"; return 1; }
    vorlage_aktuell "$d/himalaya-webmail.service" && python_umgebung "$d" -r "$d/requirements.txt" || return 1
    fuelle_vorlage "$d" < "$d/himalaya-webmail.service" | schreibe_unit "${UNIT[webmail]}"
}

richte_ein_dashboard() {
    local d=$BASIS/web-dashboard
    hole web-dashboard web-dashboard.service && vorlage_aktuell "$d/web-dashboard.service" &&
        python_umgebung "$d" -r "$d/requirements.txt" || return 1
    if [ ! -e "$d/config.yaml" ]; then
        cp "$d/config.yaml.example" "$d/config.yaml" || return 1
        meldung "web-dashboard/config.yaml aus dem Beispiel angelegt, bitte anpassen"
    fi
    fuelle_vorlage "$d" < "$d/web-dashboard.service" | schreibe_unit "${UNIT[dashboard]}"
}

compose_openscad() {
    docker_ compose -f "$BASIS/openscad-webui/docker-compose.yml" -f "$BASIS/openscad.compose.yml" "$@"
}

richte_ein_openscad() {
    local d=$BASIS/openscad-webui
    if ! command -v docker >/dev/null || ! docker_ compose version >/dev/null 2>&1; then
        meldung "Docker mit Compose fehlt, siehe https://docs.docker.com/engine/install/"
        return 1
    fi
    hole openscad-webui docker-compose.yml || return 1
    # Fehlt die Datei, legt Docker an ihrer Stelle einen Ordner an
    [ -e "$d/presets.db" ] || touch "$d/presets.db" || return 1
    meldung "baue die Container, das kann einige Minuten dauern"
    compose_openscad up -d --build
}

richte_ein_labelwerk() {
    local d=$BASIS/labelwerk
    hole labelwerk print_server.py || return 1
    # Lagerverwaltung und Logger laufen auf demselben Server, deshalb ohne Umweg über Caddy
    schreibe_unit "${UNIT[labelwerk]}" <<UNIT || return 1
[Unit]
Description=Labelwerk (Etikettendruck)
After=network.target cups.service bluetooth.service

[Service]
User=$(id -un)
WorkingDirectory=$d
Environment=PYTHONUNBUFFERED=1
Environment=LABELWERK_INVENTORY=http://127.0.0.1:${PORT[inventory]}
Environment=LABELWERK_LOGGER=http://127.0.0.1:${PORT[logger]}
ExecStart=$(command -v python3) print_server.py --port ${PORT[labelwerk]}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
    if ! command -v lpstat >/dev/null; then
        meldung "CUPS fehlt, ohne geht nur der Druck über Bluetooth: sudo apt install cups"
    elif [ -z "$(lpstat -e 2>/dev/null)" ]; then
        meldung "CUPS kennt noch keinen Drucker, siehe labelwerk/README.md"
    fi
    meldung "Gedruckt wird auf dem Drucker, der an diesem Rechner hängt oder mit ihm gekoppelt ist"
    if caddy_von_hier && ! grep -q "https://:1${PORT[labelwerk]}" /etc/caddy/Caddyfile; then
        meldung "Caddy kennt Labelwerk noch nicht, bitte noch einmal ausführen: sudo $BASIS/https/install.sh"
    fi
}

richte_ein_caddy() { sudo "$BASIS/https/install.sh"; }

caddy_von_hier() { grep -qs "install.sh ersetzt" /etc/caddy/Caddyfile; }

# Schon da oder Port von etwas anderem belegt? Dann den Grund nennen.
schon_da() {
    local k=$1 p=${PORT[$1]} wer
    if [ "$k" = caddy ] && caddy_von_hier && [ -e "$UNITS/makerspace-login.service" ]; then
        echo "schon eingerichtet"
    elif [ "$k" = caddy ] && ! caddy_von_hier && [ -e /etc/caddy/Caddyfile ]; then
        echo "Caddy ist schon da. sudo https/install.sh sichert und ersetzt seine Konfiguration"
    elif [ "$k" = caddy ] && ! aktiv system:caddy && ! lauscht "$p"; then
        return      # nur das Paket ist da, oder eine frühere Einrichtung ist unvollständig
    elif [ -n "${ZIEL[$k]}" ]; then
        echo "schon eingerichtet (${ZIEL[$k]#*:})"
    elif [ "$p" != - ] && lauscht "$p"; then
        wer=$(port_inhaber "$p")
        echo "Port $p ist schon belegt (${wer:-Inhaber nicht erkennbar})"
    fi
}

# Setzt AUSWAHL. Der Login gehört fest zu Caddy, beide richtet https/install.sh ein.
ohne_login() {
    local k; AUSWAHL=()
    for k in "$@"; do
        if [ "$k" = login ]; then
            enthaelt "$*" caddy && continue
            k=caddy
            finde_ziel caddy
        fi
        AUSWAHL+=("$k")
    done
}

installiere() {
    local k grund plan=() neu=()
    if [[ "$BASIS$HOME" =~ [[:space:]\&\|\\%\"] ]]; then
        echo "Leer- und Sonderzeichen im Pfad gehen nicht: $BASIS" >&2
        exit 2
    fi
    ohne_login "$@"
    for k in "${AUSWAHL[@]}"; do
        grund=$(schon_da "$k")
        if [ -n "$grund" ]; then
            zeile "-" "$k" "$grund, nichts geändert"
        elif [ -n "${FREMD[$k]:-}" ]; then
            zeile "-" "$k" "${FREMD[$k]}"
            [ "$genannt" = 0 ] || FEHLER=1
        elif [ "$genannt" = 0 ] && enthaelt "$INSTALL_EINZELN" "$k"; then
            zeile "-" "$k" "übersprungen, einzeln einrichten mit: $0 install $k"
        else
            plan+=("$k")
        fi
    done
    [ ${#plan[@]} -gt 0 ] || return 0
    if [ "$genannt" = 0 ]; then
        echo
        echo "Neu eingerichtet werden: ${plan[*]}"
        echo "Gibt es einen davon hier schon unter anderem Dienstnamen, erst in $LOKAL eintragen."
        frage "Fortfahren?" || { echo "Abgebrochen, nichts geändert."; return 0; }
    fi
    for k in "${plan[@]}"; do
        echo
        echo "${NAME[$k]}"
        if ! "richte_ein_$k"; then
            zeile "✗" "$k" "nicht eingerichtet"
            FEHLER=1
            continue
        fi
        finde_ziel "$k"
        if [ "$k" = webmail ]; then
            zeile "✓" "$k" "eingerichtet, aber nicht gestartet. Starten mit: $0 start webmail"
            continue
        fi
        [ -z "${UNIT[$k]:-}" ] || sudo systemctl --quiet enable "${UNIT[$k]}" || FEHLER=1
        neu+=("$k")
    done
    [ ${#neu[@]} -eq 0 ] || { echo; starte start "${neu[@]}"; }
    if [ ${#ZUGAENGE[@]} -gt 0 ]; then
        echo
        echo "Neu angelegte Zugänge (Passwort ändern: in der Datei, dann den Dienst neu starten):"
        printf '  %s\n' "${ZUGAENGE[@]}"
    fi
    [ ${#neu[@]} -gt 0 ] || return 0
    if ! systemctl is-active --quiet makerspace-nur-https; then
        echo
        echo "Die direkten Ports sind ohne gemeinsamen Login im Netz offen, bis Caddy läuft und"
        echo "sudo $BASIS/https/nur-https.sh an sie sperrt."
    fi
}

# --- Entfernen ---

OPENSCAD_COMPOSE=""     # Compose-Dateien, aus denen der vorhandene Container stammt

von_hier() {
    case $1 in
        caddy) caddy_von_hier ;;
        openscad) [[ $OPENSCAD_COMPOSE == *"$BASIS/openscad.compose.yml"* ]] ;;
        *) [ -n "${UNIT[$1]:-}" ] && head -n 1 "$UNITS/${UNIT[$1]}.service" 2>/dev/null | grep -qxF "$MARKE" ;;
    esac
}

entferne_unit() {
    sudo systemctl --quiet disable --now "$1" && sudo rm "${UNITS:?}/${1:?}.service" &&
        sudo systemctl daemon-reload || return 1
    sudo systemctl reset-failed "$1" 2>/dev/null
    return 0
}

# Nur Umgebungen, die install angelegt hat und die kein anderer Dienst mehr benutzt
entferne_venv() {
    [ -e "$1/$VENV_MARKE" ] || return 0
    ! grep -rqsF "$1/" "$UNITS" || return 0
    rm -rf "${1:?}"
}

entferne() {
    local venv
    case $1 in
        openscad) compose_openscad down --rmi local ;;
        caddy)
            sudo systemctl --quiet disable --now caddy && entferne_unit makerspace-login &&
                sudo rm /etc/caddy/Caddyfile /usr/local/lib/makerspace-login/login.py || return 1
            ! systemctl is-active --quiet makerspace-nur-https ||
                meldung "Die Portsperre bleibt an, von außen ist nur noch der Logger (8080) erreichbar. Aufheben: sudo https/nur-https.sh aus" ;;
        *)
            venv=$(sed -n 's|^ExecStart=\(.*/venv\)/bin/.*|\1|p' "$UNITS/${UNIT[$1]}.service")
            entferne_unit "${UNIT[$1]}" || return 1
            [ -z "$venv" ] || entferne_venv "$venv" ;;
    esac
}

deinstalliere() {
    local k i plan=()
    ohne_login "$@"
    if enthaelt "${AUSWAHL[*]}" openscad && [ -n "${ZIEL[openscad]}" ]; then
        OPENSCAD_COMPOSE=$(docker_ container inspect \
            -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' openscad-web 2>/dev/null)
    fi
    # Rückwärts wie bei stop: erst Caddy, dann die Dienste dahinter
    for ((i = ${#AUSWAHL[@]} - 1; i >= 0; i--)); do
        k=${AUSWAHL[i]}
        if von_hier "$k"; then
            plan+=("$k")
        elif [ -n "${ZIEL[$k]}" ]; then
            zeile "-" "$k" "${ZIEL[$k]#*:} stammt nicht von install, nicht angefasst"
            [ "$genannt" = 0 ] || FEHLER=1
        elif [ "$genannt" != 0 ]; then
            zeile "-" "$k" "ist nicht eingerichtet"
        fi
    done
    if [ ${#plan[@]} = 0 ]; then
        [ "$genannt" != 0 ] || echo "Es gibt nichts zu entfernen."
        return 0
    fi
    if [ "$genannt" = 0 ]; then
        echo
        echo "Entfernt werden: ${plan[*]}"
        frage "Fortfahren? Daten bleiben erhalten." || { echo "Abgebrochen, nichts geändert."; return 0; }
    fi
    for k in "${plan[@]}"; do
        if entferne "$k"; then
            zeile "✓" "$k" "entfernt${DATEN[$k]:+. Geblieben: ${DATEN[$k]}}"
        else
            zeile "✗" "$k" "nicht vollständig entfernt"
            FEHLER=1
        fi
    done
}

# --- Aufruf ---

befehl=${1:-}
case $befehl in
    start|stop|restart|status|install|deinstall) shift ;;
    ""|-h|--help|hilfe) hilfe; exit 0 ;;
    *) echo "Unbekannter Befehl: $befehl" >&2; hilfe >&2; exit 2 ;;
esac
[ "$(id -u)" != 0 ] || { echo "Bitte ohne sudo starten, das Skript fragt selbst danach." >&2; exit 2; }

lies_tabelle
genannt=$#
auswahl=()
if [ "$genannt" -gt 0 ]; then
    # Eigene Reihenfolge der Tabelle behalten, egal wie die Kürzel genannt werden
    for k in "$@"; do
        [ -n "${NAME[$k]:-}" ] || { echo "Unbekanntes Kürzel: $k. Es gibt: ${ALLE[*]}" >&2; exit 2; }
    done
    for k in "${ALLE[@]}"; do [[ " $* " == *" $k "* ]] && auswahl+=("$k"); done
else
    auswahl=("${ALLE[@]}")
fi
for k in "${auswahl[@]}"; do finde_ziel "$k"; done

if [ "$genannt" = 0 ] && [[ $befehl == start || $befehl == restart ]]; then
    gefiltert=()
    for k in "${auswahl[@]}"; do
        if [[ " $NUR_EINZELN " == *" $k "* && -n ${ZIEL[$k]} ]]; then
            if ! aktiv "${ZIEL[$k]}"; then
                zeile "-" "$k" "übersprungen, einzeln starten mit: $0 start $k"
                continue
            fi
        fi
        gefiltert+=("$k")
    done
    auswahl=("${gefiltert[@]}")
fi

case $befehl in
    start|restart) starte "$befehl" "${auswahl[@]}" ;;
    stop) stoppe "${auswahl[@]}" ;;
    status) zeige_status "${auswahl[@]}" ;;
    install) installiere "${auswahl[@]}" ;;
    deinstall) deinstalliere "${auswahl[@]}" ;;
esac

if [ ${#OFFEN[@]} -gt 0 ]; then
    echo
    echo "Nicht eingerichtet: ${OFFEN[*]}"
    echo "Einrichten mit: $0 install"
    echo "Läuft einer davon unter anderem Dienstnamen, in $LOKAL eintragen: kürzel=dienstname"
    [ "$genannt" = 0 ] || FEHLER=1
fi
exit $FEHLER
