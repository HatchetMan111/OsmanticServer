#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════
#  ODS – Proxmox VE Installer (Community-Scripts-Stil)
#
#  Installiert ODS (Osmantic Deployment System, github.com/Osmantic/ODS) –
#  privater lokaler KI-Stack (llama.cpp-Inferenz, Dashboard, Open WebUI) –
#  als LXC-Container auf Proxmox VE. Standard: lokaler CPU-Betrieb ohne GPU
#  und ohne Cloud (vollständig lokal). Für GPU-Inferenz gibt es vm/ods-vm.sh.
#
#  Einzeiler auf dem Proxmox-Host (root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OsmanticServer/main/install/ods.sh)"
#
#  Update:        Einzeiler erneut ausführen (idempotent)
#  Deinstallation: ODS_UNINSTALL=1 bash -c "$(wget -qLO - .../install/ods.sh)"
#  Debug:         ODS_DEBUG=1 vor den Einzeiler setzen (bash -x)
#  Testlauf:      ODS_DRY_RUN=1 vor den Einzeiler setzen (nichts wird ausgeführt)
#
#  Hinweise:
#  - Der ODS-Installer verweigert root; im CT läuft er als User "ods"
#    mit Passwordless-Sudo (dedizierter, unprivilegierter CT).
#  - Default-Ressourcen sind bewusst größer als der übliche 1–2-GB-Standard:
#    ODS/Core braucht RAM für llama.cpp + Dashboard/WebUI und ~15–30 GB
#    für Modell + Docker-Images. Minimales Profil: ODS_TIER=0 RAM_MB=4096 DISK_GB=20.
# ═══════════════════════════════════════════════════════════════════════════
set -euo pipefail

# ── Variablen (per Env überschreibbar) ─────────────────────────────────────
APP="ods"
APP_TITLE="ODS"
GH_REPO="HatchetMan111/OsmanticServer"
RAW_BASE="https://raw.githubusercontent.com/${GH_REPO}/main"
UPSTREAM_GIT="https://github.com/Osmantic/ODS"
# Pin des Upstream-Mains für reproduzierbare Installationen (2026-12-09);
# ODS_REF=main oder eine andere SHA/Tag-Ref überschreibt. NICHT blind
# "v3.0.0" verwenden – der historische Tag ist von GHSA-vqpg-pvjj-4cmq
# betroffen; vor jedem Ref-Wechsel die Advisories prüfen.
UPSTREAM_PIN="84dd3f169bdfd6da82ecd26f95c869af0add097e"
ODS_REF="${ODS_REF:-$UPSTREAM_PIN}"
ODS_MODE="${ODS_MODE:-cpu}"        # cpu = lokal ohne GPU | cloud = LiteLLM/API-Keys
ODS_TIER="${ODS_TIER:-}"           # leer = Auto | 0 (2B) | 1 (9B) | 2..4 (nur mit GPU sinnvoll)

CTID="${CTID:-}"                   # leer → nächste freie ID
HN="$APP"                          # Containername/Hostname: ods
PORT="${PORT:-3001}"               # ODS-Dashboard lokal im Gast (loopback – nur interne Prüfung!)
REMOTE_PORT="${REMOTE_PORT:-3011}" # ODS-Dashboard Remote/Login (LAN-erreichbar, primäre URL)
WEBUI_PORT="${WEBUI_PORT:-3000}"   # Open WebUI (Chat)
CORES="${CORES:-4}"                # vCPUs
RAM_MB="${RAM_MB:-8192}"           # RAM in MB (Modell + Services; Tier 0 ab 4096)
SWAP_MB="${SWAP_MB:-2048}"         # Swap in MB (Modell-Ladephasen)
DISK_GB="${DISK_GB:-32}"           # rootfs in GB (Tier 0 ab 20, Tier 1 ab 30)
STORAGE="${STORAGE:-}"             # leer → automatisch: local-lvm (Thin-Pool) bevorzugt
BRIDGE="${BRIDGE:-vmbr0}"          # Netzwerk-Bridge

ODS_LOCAL_CT_SCRIPT="${ODS_LOCAL_CT_SCRIPT:-}"       # lokales ct-setup.sh statt GitHub-Fetch (Test)
ODS_LOCAL_SERVICE="${ODS_LOCAL_SERVICE:-}"           # lokales ods.service statt GitHub-Fetch (Test)

DRY_RUN="${ODS_DRY_RUN:-0}"
DEBUG="${ODS_DEBUG:-0}"
UNINSTALL="${ODS_UNINSTALL:-0}"
YES="${ODS_YES:-0}"
HOST_LOG="${ODS_LOG:-/var/log/ods-install.log}"
CT_LOG="/var/log/ods-install.log"
CT_PAYLOAD="/root/ods-ct-setup.sh"
CT_SERVICE="/root/ods.service"

# ── Helpers ────────────────────────────────────────────────────────────────
C_G=$'\033[1;32m'; C_Y=$'\033[1;33m'; C_R=$'\033[1;31m'; C_B=$'\033[1;36m'; C_0=$'\033[0m'
msg()  { printf "${C_B}▶%s %s\n" "$C_0" "$*"; }
ok()   { printf "${C_G}✔%s %s\n" "$C_0" "$*"; }
warn() { printf "${C_Y}⚠%s %s\n" "$C_0" "$*"; }
die()  { printf "${C_R}✗ FEHLER:%s %s\n" "$C_0" "$*" >&2; exit 1; }

run() {  # alle verändernden Befehle durch diesen Wrapper (Dry-Run druckt nur)
    if [ "$DRY_RUN" = "1" ]; then
        printf '  [dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

err_trap() {
    local rc=$?
    printf "${C_R}✗ FEHLER:%s Exit-Code %s in Zeile %s: %s\n" "$C_0" "$rc" "${BASH_LINENO[0]:-?}" "${BASH_COMMAND:-?}" >&2
    [ -f "$HOST_LOG" ] && {
        echo "--- letzte 50 Zeilen des Installationslogs ($HOST_LOG) ---" >&2
        tail -n 50 "$HOST_LOG" >&2 || true
    }
    echo "Vollständige Fehlerkette ansehen : cat $HOST_LOG" >&2
    echo "CT-Log                         : pct exec ${CTID:-<CTID>} -- tail -n 100 $CT_LOG" >&2
    echo "Debug-Durchlauf (bash -x)       : ODS_DEBUG=1 bash -c \"\$(wget -qLO - $RAW_BASE/install/ods.sh)\"" >&2
    exit "$rc"
}
trap err_trap ERR
[ "$DEBUG" = "1" ] && set -x

# ── Dry-Run-fähige Abfragen (liefern Mock-Werte im Dry-Run) ────────────────
next_ctid() {
    if [ "$DRY_RUN" = "1" ]; then echo 999; else pvesh get /cluster/nextid; fi
}
ctid_free() {  # $1 = ID → 0 wenn frei
    local id=$1
    if [ "$DRY_RUN" = "1" ]; then return 0; fi
    if pct status "$id" >/dev/null 2>&1; then return 1; fi
    if qm status "$id" >/dev/null 2>&1; then return 1; fi
    return 0
}
pick_storage() {  # bevorzugt Thin-Pool (local-lvm) statt dir-Storages
    if [ -n "$STORAGE" ]; then echo "$STORAGE"; return; fi
    if [ "$DRY_RUN" = "1" ]; then echo "local-lvm"; return; fi
    local status
    status="$(pvesm status 2>/dev/null)" || die "pvesm status fehlgeschlagen"
    if printf '%s\n' "$status" | awk '$1=="local-lvm" && $2=="lvmthin" && $3=="active" {found=1} END {exit !found}'; then
        echo "local-lvm"; return
    fi
    if printf '%s\n' "$status" | awk '$1=="local" && $3=="active" {found=1} END {exit !found}'; then
        echo "local"; return
    fi
    echo "--- pvesm status ---" >&2
    printf '%s\n' "$status" >&2
    die "kein aktives Storage local-lvm/local gefunden – STORAGE=… vorgeben"
}
pick_template() {  # ODS qualifiziert: Debian 12 (primär), Fallback Debian 13
    if [ "$DRY_RUN" = "1" ]; then echo "debian-12-standard_12.12-1_amd64.tar.zst"; return; fi
    local tpl
    tpl="$(pveam available --section system | awk '{print $2}' | grep -E '^debian-12-standard_.*_amd64\.tar\.(zst|gz)$' | sort -V | tail -1)"
    [ -n "$tpl" ] || tpl="$(pveam available --section system | awk '{print $2}' | grep -E '^debian-13-standard_.*_amd64\.tar\.(zst|gz)$' | sort -V | tail -1)"
    [ -n "$tpl" ] || die "kein Debian-12/13-Standard-Template gefunden (pveam available --section system)"
    echo "$tpl"
}
template_downloaded() {
    if [ "$DRY_RUN" = "1" ]; then return 1; fi
    # Templates liegen (unabhängig vom rootfs-Storage) auf dem vztmpl-Storage "local"
    pveam list local 2>/dev/null | grep -q "$1"
}
find_ct_by_hostname() {  # CTID eines bestehenden $APP-Containers oder leer
    if [ "$DRY_RUN" = "1" ]; then return 1; fi
    local id
    while read -r id; do
        [ -n "$id" ] || continue
        if pct config "$id" 2>/dev/null | grep -qE "^hostname: ${HN}\$"; then echo "$id"; return 0; fi
    done < <(pct list 2>/dev/null | awk 'NR>1 {print $1}')
    return 1
}
ct_ip() {
    if [ "$DRY_RUN" = "1" ]; then echo "192.168.178.<ct-ip>"; return; fi
    pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}'
}
http_any() {  # $1 = URL → 0 wenn HTTP-Antwort (auch Redirect) kommt
    if [ "$DRY_RUN" = "1" ]; then return 0; fi
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$1" 2>/dev/null || echo 000)"
    case "$code" in 200|301|302|307|308|401|403) return 0 ;; *) return 1 ;; esac
}

# ═══════════════════════════════════════════════════════════════════════════
#  Hauptprogramm
# ═══════════════════════════════════════════════════════════════════════════

# Log (nicht im Dry-Run) — ab hier landet ALLE Ausgabe auch in $HOST_LOG
if [ "$DRY_RUN" != "1" ]; then
    touch "$HOST_LOG" 2>/dev/null || HOST_LOG=/tmp/ods-install.log
    exec > >(tee -a "$HOST_LOG") 2>&1
fi

echo "═══════════════════════════════════════════════════════════════"
echo "  $APP_TITLE – Proxmox LXC Installer (Repo: $GH_REPO)"
[ "$DRY_RUN" = "1" ] && echo "  *** DRY-RUN: es wird nichts ausgeführt ***"
echo "  Modus: $ODS_MODE${ODS_TIER:+, Tier $ODS_TIER} · Upstream: $ODS_REF"
echo "═══════════════════════════════════════════════════════════════"

# ── Deinstallations-Modus ──────────────────────────────────────────────────
if [ "$UNINSTALL" = "1" ]; then
    if [ "$EUID" -ne 0 ] && [ "$DRY_RUN" != "1" ]; then die "bitte als root ausführen"; fi
    existing_ct="$(find_ct_by_hostname || true)"
    [ -n "$existing_ct" ] || die "kein CT mit Hostname '$HN' gefunden – nichts zu deinstallieren"
    if [ "$YES" != "1" ]; then
        printf "${C_Y}CT %s (%s) stoppen und LÖSCHEN? Alle Daten (Chats, Modelle, .env) gehen verloren! [y/N] %s" "$existing_ct" "$HN" "$C_0"
        read -r answer
        [ "${answer:-n}" = "y" ] || die "Abgebrochen"
    fi
    msg "stoppe und lösche CT $existing_ct ($HN)"
    run pct stop "$existing_ct" || true
    run pct destroy "$existing_ct" --purge
    ok "$APP_TITLE deinstalliert (CT $existing_ct gelöscht)"
    exit 0
fi

# ── Preflight ──────────────────────────────────────────────────────────────
case "$ODS_MODE" in
    cpu|cloud) ;;
    *) die "ODS_MODE muss 'cpu' oder 'cloud' sein (aktuell: '$ODS_MODE')" ;;
esac
case "$ODS_TIER" in
    ""|0|1|2|3|4) ;;
    *) die "ODS_TIER muss leer (Auto) oder 0..4 sein (aktuell: '$ODS_TIER')" ;;
esac
[ "$ODS_MODE" = "cloud" ] && [ -n "$ODS_TIER" ] && die "ODS_TIER ist im Cloud-Modus wirkungslos – bitte ODS_TIER leer lassen"

if [ "$EUID" -ne 0 ]; then
    [ "$DRY_RUN" = "1" ] && warn "nicht root – Dry-Run zeigt nur die Vorschau" || die "bitte als root ausführen (Proxmox-Host)"
fi
[ "$DRY_RUN" = "1" ] || {
    command -v pct  >/dev/null 2>&1 || die "pct nicht gefunden – bitte auf dem Proxmox-Host ausführen"
    command -v pvesh >/dev/null 2>&1 || die "pvesh nicht gefunden – bitte auf dem Proxmox-Host ausführen"
    command -v pveam >/dev/null 2>&1 || die "pveam nicht gefunden – bitte auf dem Proxmox-Host ausführen"
    command -v pvesm >/dev/null 2>&1 || die "pvesm nicht gefunden"
    command -v curl  >/dev/null 2>&1 || die "curl nicht gefunden"
    curl -sfI --max-time 15 https://github.com >/dev/null 2>&1 \
        || die "kein Internetzugriff – Installation benötigt Download von github.com (ODS, Docker-Images, Modell)"
}

msg "1/7 CT-ID ermitteln"
if [ -n "$CTID" ]; then
    ctid_free "$CTID" || die "CT-ID $CTID ist bereits belegt (CT oder VM)"
    ok "gewählte CT-ID: $CTID"
else
    CTID="$(next_ctid)"
    ok "nächste freie CT-ID: $CTID"
fi
STORAGE="$(pick_storage)"
ok "Storage: $STORAGE (automatisch gewählt, wenn nicht vorgegeben)"

msg "2/7 Debian-Template"
run pveam update
TEMPLATE="$(pick_template)"
if template_downloaded "$TEMPLATE"; then
    ok "Template vorhanden: $TEMPLATE"
else
    msg "lade Template: $TEMPLATE"
    run pveam download local "$TEMPLATE"
fi

msg "3/7 Container anlegen"
existing_ct="$(find_ct_by_hostname || true)"
if [ -n "$existing_ct" ]; then
    CTID="$existing_ct"
    ok "bestehender CT gefunden: $CTID ($HN) – Update-Modus"
    # Selbstheilung: Ressourcen/Features anheben, wenn der CT zu klein ist
    # oder Docker-Nesting fehlt (z. B. aus einer älteren Installation).
    cur_cores="$(pct config "$CTID" | awk '/^cores:/ {print $2}')"
    cur_mem="$(pct config "$CTID" | awk '/^memory:/ {print $2}')"
    cur_swap="$(pct config "$CTID" | awk '/^swap:/ {print $2}')"
    need_reboot=0
    if [ "${cur_cores:-0}" -lt "$CORES" ] || [ "${cur_mem:-0}" -lt "$RAM_MB" ] || [ "${cur_swap:-0}" -lt "$SWAP_MB" ]; then
        msg "hebe Ressourcen an: Cores ${cur_cores:-?}→${CORES}, RAM ${cur_mem:-?}→${RAM_MB} MB, Swap ${cur_swap:-?}→${SWAP_MB} MB"
        run pct set "$CTID" --cores "$CORES" --memory "$RAM_MB" --swap "$SWAP_MB"
        need_reboot=1
    fi
    if ! pct config "$CTID" 2>/dev/null | grep -qE '^features:.*nesting=1'; then
        msg "aktiviere Docker-Nesting (nesting=1,keyctl=1) am bestehenden CT"
        run pct set "$CTID" --features nesting=1,keyctl=1
        need_reboot=1
    fi
    [ "$need_reboot" = "1" ] && run pct reboot "$CTID"
else
    msg "erstelle CT $CTID ('$HN'): ${CORES} vCPU / ${RAM_MB} MB RAM / ${DISK_GB} GB @ $STORAGE"
    # nesting/keyctl: Docker-in-LXC. Bewusst UNPRIVILEGIERT (kein --privileged-
    # Äquivalent); schlägt Docker im unprivilegierten CT fehl, steht im README
    # der Ausweg über einen privilegierten CT bzw. die VM-Variante.
    run pct create "$CTID" "local:vztmpl/$TEMPLATE" \
        --hostname "$HN" \
        --description "$APP_TITLE (Osmantic Deployment System) – privater lokaler KI-Stack, Modus: $ODS_MODE, Dashboard: $PORT, Open WebUI: $WEBUI_PORT" \
        --cores "$CORES" \
        --memory "$RAM_MB" \
        --swap "$SWAP_MB" \
        --rootfs "${STORAGE}:${DISK_GB}" \
        --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp,firewall=0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --tags "$APP" \
        --start 1
    ok "CT $CTID erstellt"
fi

if [ "$DRY_RUN" != "1" ]; then
    pct status "$CTID" 2>/dev/null | grep -q "status: running" || run pct start "$CTID"
    msg "warte auf Netzwerk im CT"
    ip=""
    for _ in $(seq 1 45); do
        ip="$(ct_ip)"
        [ -n "$ip" ] && break
        sleep 2
    done
    [ -n "$ip" ] || die "CT hat nach 90 s keine IP bekommen (DHCP auf $BRIDGE prüfen)"
    ok "CT-IP: $ip"
fi

msg "4/7 Setup-Skript + systemd-Unit in den Container bringen"
if [ -n "$ODS_LOCAL_CT_SCRIPT" ]; then
    cp "$ODS_LOCAL_CT_SCRIPT" /tmp/ods-ct-setup.sh
    ok "lokales Setup-Skript: $ODS_LOCAL_CT_SCRIPT"
else
    # harmloser GET – auch im Dry-Run, damit das generierte Skript zur Einsicht entsteht
    curl -fsSL "$RAW_BASE/install/ct-setup.sh" -o /tmp/ods-ct-setup.sh
fi
if [ -n "$ODS_LOCAL_SERVICE" ]; then
    cp "$ODS_LOCAL_SERVICE" /tmp/ods.service
    ok "lokale systemd-Unit: $ODS_LOCAL_SERVICE"
else
    curl -fsSL "$RAW_BASE/systemd/ods.service" -o /tmp/ods.service
fi
sed -i \
    -e "s|@@MODE@@|$ODS_MODE|g" \
    -e "s|@@TIER@@|$ODS_TIER|g" \
    -e "s|@@ODS_REF@@|$ODS_REF|g" \
    -e "s|@@PORT@@|$PORT|g" \
    -e "s|@@WEBUI_PORT@@|$WEBUI_PORT|g" \
    /tmp/ods-ct-setup.sh
if [ "$DRY_RUN" = "1" ]; then
    ok "generierte Dateien zur Einsicht: /tmp/ods-ct-setup.sh + /tmp/ods.service"
else
    run pct push "$CTID" /tmp/ods-ct-setup.sh "$CT_PAYLOAD"
    run pct push "$CTID" /tmp/ods.service "$CT_SERVICE"
fi

msg "5/7 Installation im Container ausführen (Docker-Images + Modell laden – dauert)"
if [ "$DRY_RUN" = "1" ]; then
    printf '  [dry-run] pct exec %s -- bash %s\n' "$CTID" "$CT_PAYLOAD"
else
    pct exec "$CTID" -- bash "$CT_PAYLOAD"
fi

msg "6/7 Verifikation vom Host"
IP="$(ct_ip)"
# Dashboard-Hauptport (3001) bindet ODS nur loopback im Gast; die
# LAN-erreichbare Dashboard-URL ist der Remote-/Login-Port (3011).
FINAL_URL="http://${IP}:${REMOTE_PORT}"
if http_any "$FINAL_URL/"; then
    ok "ODS-Dashboard (Login) erreichbar: $FINAL_URL"
else
    die "ODS-Dashboard nicht erreichbar unter $FINAL_URL (lokaler Port $PORT bindet nur loopback im CT) – CT-Log ansehen: pct exec $CTID -- tail -n 100 $CT_LOG"
fi
if http_any "http://${IP}:${WEBUI_PORT}/"; then
    ok "Open WebUI erreichbar: http://${IP}:${WEBUI_PORT}"
else
    warn "Open WebUI unter http://${IP}:${WEBUI_PORT} (noch) nicht erreichbar – im CT prüfen: pct exec $CTID -- runuser -u ods -- ods status"
fi

msg "7/7 Zusammenfassung"
echo "───────────────────────────────────────────────────────────"
ok "$APP_TITLE installiert"
echo "  CT-ID      : $CTID ($HN)"
[ "$DRY_RUN" != "1" ] && echo "  IP         : $IP"
echo "  Dashboard  : $FINAL_URL  (Login nötig; lokal im CT: Port $PORT loopback)"
echo "  Open WebUI : http://${IP}:${WEBUI_PORT}"
echo "  Upstream   : $UPSTREAM_GIT @ $ODS_REF"
echo "  Modus      : $ODS_MODE${ODS_TIER:+, Tier $ODS_TIER} (lokal, keine Cloud – außer Modus cloud)"
echo "  CT-Log     : pct exec $CTID -- tail -f $CT_LOG"
[ "$DRY_RUN" != "1" ] && echo "  Host-Log   : $HOST_LOG"
echo
echo "  Dashboard-Login: pct exec $CTID -- runuser -u ods -- ods dashboard-login"
echo "  Status         : pct exec $CTID -- runuser -u ods -- ods status"
echo "  Update         : Einzeiler erneut ausführen"
echo "  Deinstallation : ODS_UNINSTALL=1 bash -c \"\$(wget -qLO - $RAW_BASE/install/ods.sh)\""
echo "───────────────────────────────────────────────────────────"
