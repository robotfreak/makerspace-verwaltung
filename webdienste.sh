#!/bin/bash
# Startet, stoppt und prüft alle Webdienste auf dem Server gemeinsam.
#
#   ./webdienste.sh start   [kürzel ...]    ohne Kürzel: alle außer Webmail
#   ./webdienste.sh stop    [kürzel ...]    ohne Kürzel: alle
#   ./webdienste.sh restart [kürzel ...]    ohne Kürzel: alle, Webmail nur wenn es läuft
#   ./webdienste.sh status  [kürzel ...]    zeigt auch die Kürzel
#
# Ohne sudo aufrufen, das Skript fragt selbst nach. Es benutzt die systemd-Dienste und
# Container, die auf dem Server eingerichtet sind, und richtet selbst nichts ein.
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
LOKAL="$(dirname "$(readlink -f "$0")")/webdienste.local"

WARTEN=${WARTEN:-30}    # Sekunden, bis ein gestarteter Dienst auf seinem Port antworten muss

hilfe() { sed -n '2,10s/^# \{0,1\}//p' "$0"; }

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

# --- Aufruf ---

befehl=${1:-}
case $befehl in
    start|stop|restart|status) shift ;;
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
esac

if [ ${#OFFEN[@]} -gt 0 ]; then
    echo
    echo "Nicht eingerichtet: ${OFFEN[*]}"
    echo "Läuft einer davon unter anderem Dienstnamen, in $LOKAL eintragen: kürzel=dienstname"
    [ "$genannt" = 0 ] || FEHLER=1
fi
exit $FEHLER
