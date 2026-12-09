#!/usr/bin/env bash
# ODS – In-Container-Setup (läuft als root im frischen Debian-LXC).
# Wird vom Host-Installer (install/ods.sh) mit TOKEN-Platzhaltern versehen,
# per "pct push" in den Container gebracht und dort ausgeführt.
# Idempotent: erneuter Lauf aktualisiert Source-Checkout auf @@ODS_REF@@ und
# lässt den ODS-Installer über die bestehende Installation laufen
# (Upstream erhält Modellwahl + Konfiguration bei Reruns).
#
# ACHTUNG: Der ODS-Installer verweigert root (Preflight Phase 01:
# "Do not run as root"). Daher legt dieses Script einen eigenen User "ods"
# mit Passwordless-Sudo an (dedizierter, unprivilegierter CT – siehe README)
# und führt den eigentlichen Installer als dieser User aus.

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# pct exec liefert ein minimales Environment — PATH/HOME explizit setzen
export HOME="${HOME:-/root}"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

MODE="@@MODE@@"              # cpu | cloud
TIER="@@TIER@@"              # leer = Auto-Erkennung, sonst 0..4
ODS_REF="@@ODS_REF@@"        # gepinnter Upstream-Commit/Ref
PORT="@@PORT@@"              # Dashboard-Port (3001)
WEBUI_PORT="@@WEBUI_PORT@@"  # Open WebUI-Port (3000)
ODS_USER="ods"
ODS_HOME="/home/${ODS_USER}"
SRC="${ODS_HOME}/src/ODS"
LOG="/var/log/ods-install.log"
MARKER_DIR="/var/lib/ods-proxmox"
UPSTREAM_GIT="https://github.com/Osmantic/ODS.git"

# Volle Fehlerkette: Log + bei Fehler Befehl/Zeile/Exit-Code + Log-Auszug
exec > >(tee -a "$LOG") 2>&1
ct_err() {
    local rc=$?
    echo
    echo "=== FEHLER: Exit-Code $rc, Zeile ${BASH_LINENO[0]:-?}: $BASH_COMMAND ==="
    echo "--- letzte 60 Zeilen von $LOG ---"
    tail -n 60 "$LOG" || true
    echo "--- Journal (letzte 30 Zeilen, falls vorhanden) ---"
    journalctl --no-pager -n 30 2>/dev/null || true
    exit "$rc"
}
trap ct_err ERR

msg() { printf '\n\033[1;36m▶ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m⚠ %s\033[0m\n' "$*"; }

http_code() {  # $1 = URL → HTTP-Status oder 000
    curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$1" 2>/dev/null || echo 000
}

msg "1/7 Basis-Pakete (curl, git, sudo, python3, jq)"
apt-get update -qq
apt-get install -y --no-install-recommends \
    curl git sudo python3 jq ca-certificates gnupg lsb-release

msg "2/7 User '${ODS_USER}' anlegen (ODS-Installer verweigert root)"
if ! id "$ODS_USER" >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash "$ODS_USER"
fi
# Passwordless-Sudo nur für diesen dedizierten CT (Installer braucht sudo
# für Docker-/Systemd-Schritte und kann sonst im Non-Interactive-Modus
# nicht arbeiten). Syntax vor dem Schreiben prüfen, falls visudo da ist.
SUDOERS_TMP="$(mktemp)"
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$ODS_USER" > "$SUDOERS_TMP"
if command -v visudo >/dev/null 2>&1; then
    visudo -cf "$SUDOERS_TMP"
fi
install -m 0440 "$SUDOERS_TMP" "/etc/sudoers.d/${ODS_USER}"
rm -f "$SUDOERS_TMP"
usermod -aG sudo "$ODS_USER" || true
runuser -u "$ODS_USER" -- sudo -n true
echo "User bereit: $(id "$ODS_USER")"

msg "3/7 ODS-Quellcode auschecken (${ODS_REF})"
mkdir -p "${ODS_HOME}/src"
chown "$ODS_USER:$ODS_USER" "${ODS_HOME}/src"   # sonst: git clone als ods → Permission denied
if [ -d "${SRC}/.git" ]; then
    runuser -u "$ODS_USER" -- git -C "$SRC" fetch --all --prune -q
else
    runuser -u "$ODS_USER" -- git clone "$UPSTREAM_GIT" "$SRC"
fi
runuser -u "$ODS_USER" -- git -C "$SRC" checkout --force "$ODS_REF"
echo "Checkout: $(runuser -u "$ODS_USER" -- git -C "$SRC" rev-parse --short HEAD)"

msg "4/7 ODS-Installer ausführen (Modus: ${MODE}${TIER:+, Tier ${TIER}})"
# Flags:
#  --non-interactive  keine Prompts (Defaults/Flags)
#  --lan              BIND_ADDRESS=0.0.0.0 (LAN-Zugriff statt nur Loopback)
#  --no-pixel --with-webui
#                     Portal/Pixel ist nur für qualifizierte Hosts gedacht;
#                     im LXC stabil: Open WebUI als Chat-UI
#  FEATURE_ARGS       vom Host-Wizard gesetzt (z. B. --voice --no-rag …);
#                     Standard schlanker Core-Stack, Rest per "ods enable"
#                     oder direkt hier zubuchbar
#  --llm-backend llama-server   vLLM ist NVIDIA-only, hier CPU
INSTALL_ARGS=(--non-interactive --lan --no-pixel --with-webui
              @@FEATURE_ARGS@@
              --llm-backend llama-server
              --summary-json "${ODS_HOME}/ods-install-summary.json")
if [ "$MODE" = "cloud" ]; then
    INSTALL_ARGS+=(--cloud)
elif [ -n "$TIER" ]; then
    INSTALL_ARGS+=(--tier "$TIER")
fi
printf 'Installer-Argumente: %s\n' "${INSTALL_ARGS[*]}"
runuser -u "$ODS_USER" -- env HOME="$ODS_HOME" PATH="$PATH:/usr/local/bin" \
    bash -lc "cd '${SRC}/ods' && ./install.sh ${INSTALL_ARGS[*]}"

msg "5/7 systemd-Unit ods.service installieren (Reboot-Sicherheit)"
mkdir -p "$MARKER_DIR"
if [ -f /root/ods.service ]; then
    install -m 0644 /root/ods.service /etc/systemd/system/ods.service
    echo "Unit aus dem Repo installiert (/root/ods.service)"
else
    # Fallback, falls nur dieses Script ohne die Unit-Datei übertragen wurde
    cat > /etc/systemd/system/ods.service <<'UNIT'
[Unit]
Description=ODS (Osmantic Deployment System) stack
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service
StartLimitIntervalSec=0

[Service]
Type=oneshot
RemainAfterExit=yes
User=ods
Environment=HOME=/home/ods
WorkingDirectory=/home/ods/ods
ExecStart=/bin/bash -lc 'if command -v ods >/dev/null 2>&1; then ods start; else ./ods-cli start; fi'
ExecStop=/bin/bash -lc 'if command -v ods >/dev/null 2>&1; then ods stop; else ./ods-cli stop; fi'
TimeoutStartSec=900
TimeoutStopSec=300

[Install]
WantedBy=multi-user.target
UNIT
    warn "Unit-Datei /root/ods.service fehlte – eingebetteter Fallback verwendet"
fi
systemctl daemon-reload
systemctl enable ods.service docker.service >/dev/null 2>&1 || systemctl enable ods.service
printf '%s\nmode=%s tier=%s\n' "$ODS_REF" "$MODE" "${TIER:-auto}" > "${MARKER_DIR}/installed-ref"

msg "6/7 Stack starten + Verifikation (Service + HTTP)"
# Container haben restart:unless-stopped; die Unit ist die dokumentierte
# Boot-Kanonik. Schlägt "ods start" unter systemd fehl, HTTP-Check unten
# ist entscheidend (Docker-Container laufen dann meist trotzdem).
if ! systemctl start ods.service; then
    warn "systemctl start ods.service ist fehlgeschlagen – Details:"
    journalctl -u ods.service --no-pager -n 40 || true
    warn "weiter zur HTTP-Verifikation (Container laufen evtl. über Docker-Restart-Policy)"
fi
systemctl is-active docker.service

dash_ok=0
webui_ok=0
for _ in $(seq 1 60); do
    code="$(http_code "http://127.0.0.1:${PORT}/")"
    case "$code" in 200|301|302|307|308) dash_ok=1; break ;; esac
    sleep 5
done
for _ in $(seq 1 24); do
    code="$(http_code "http://127.0.0.1:${WEBUI_PORT}/")"
    case "$code" in 200|301|302|307|308) webui_ok=1; break ;; esac
    sleep 5
done
if [ "$dash_ok" != "1" ]; then
    echo "Dashboard antwortet nicht auf 127.0.0.1:${PORT} (letzter Code: $code)"
    docker ps -a || true
    exit 1
fi
echo "Dashboard: HTTP auf 127.0.0.1:${PORT} OK"
if [ "$webui_ok" = "1" ]; then
    echo "Open WebUI: HTTP auf 127.0.0.1:${WEBUI_PORT} OK"
else
    warn "Open WebUI auf Port ${WEBUI_PORT} (noch) nicht antwortend – 'ods status' im CT prüfen"
fi
systemctl --no-pager --lines=0 status ods.service docker.service || true
docker ps --format '  {{.Names}}\t{{.Status}}\t{{.Ports}}' || true

msg "7/7 Install-Summary + Dashboard-Login ausgeben"
if [ -f "${ODS_HOME}/ods-install-summary.json" ]; then
    echo "--- ${ODS_HOME}/ods-install-summary.json ---"
    cat "${ODS_HOME}/ods-install-summary.json"
    echo
fi
# Erzeugt einen (kurzlebigen) Sign-in-Link für das Remote-Dashboard (:3011).
# Die Ausgabe landet im Install-Log — wie ein Passwort behandeln.
runuser -u "$ODS_USER" -- env HOME="$ODS_HOME" \
    bash -lc "cd '${ODS_HOME}/ods' && (ods dashboard-login || ./ods-cli dashboard-login)" 2>&1 \
    | tail -n 30 || warn "'ods dashboard-login' nicht verfügbar – später im CT ausführen: ods dashboard-login"

echo
echo "ODS-Setup im Container abgeschlossen: ${LOG}"
