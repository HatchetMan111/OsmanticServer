#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════
#  ODS – Proxmox VM Installer (GPU-Variante, Community-Scripts-Stil)
#
#  Erstellt eine Ubuntu-24.04-VM auf Proxmox VE und installiert ODS
#  (github.com/Osmantic/ODS) darin – für lokale GPU-Inferenz (NVIDIA CUDA /
#  AMD Vulkan). Die GPU wird per PCI-Passthrough an die VM gereicht; der
#  dafür nötige Host-Schritt (IOMMU/VFIO am Proxmox-Host) kann kein Skript
#  für dich entscheiden und wird deshalb als geführter Schritt mit
#  ausdrücklicher Bestätigung ausgeführt bzw. nur als Befehl ausgegeben
#  (siehe README, Abschnitt "GPU-Passthrough").
#
#  Einzeiler auf dem Proxmox-Host (root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OsmanticServer/main/vm/ods-vm.sh)"
#
#  Update:         Einzeiler erneut ausführen (VM existiert → Cloud-Init/
#                  Setup wird nicht erneut durchlaufen; stattdessen nur
#                  Hinweis auf ods-CLI in der VM)
#  Deinstallation: ODS_UNINSTALL=1 bash -c "$(wget -qLO - .../vm/ods-vm.sh)"
#  Debug:          ODS_DEBUG=1 (bash -x)
#  Testlauf:       ODS_DRY_RUN=1 (nichts wird ausgeführt)
# ═══════════════════════════════════════════════════════════════════════════
set -euo pipefail

# ── Variablen (per Env überschreibbar) ─────────────────────────────────────
APP="ods"
APP_TITLE="ODS"
GH_REPO="HatchetMan111/OsmanticServer"
RAW_BASE="https://raw.githubusercontent.com/${GH_REPO}/main"
UPSTREAM_GIT="https://github.com/Osmantic/ODS"
UPSTREAM_PIN="84dd3f169bdfd6da82ecd26f95c869af0add097e"

# ── Gespeicherte Konfiguration laden (Wizard, s. u.) ───────────────────────
# Env-Variablen haben Vorrang: Loader setzt Werte nur in noch leere Variablen.
CONFIG_FILE="${ODS_CONFIG_FILE:-/root/.ods-proxmox-vm.conf}"
config_loaded=0
if [ -f "$CONFIG_FILE" ]; then
    config_loaded=1
    while IFS='=' read -r _k _v || [ -n "${_k:-}" ]; do
        case "${_k:-}" in \#*|"") continue ;; esac
        _v="${_v#\"}"; _v="${_v%\"}"
        case "$_k" in
            ODS_MODE)       [ -n "${ODS_MODE:-}" ]       || ODS_MODE="$_v" ;;
            ODS_TIER)       [ -n "${ODS_TIER:-}" ]       || ODS_TIER="$_v" ;;
            ODS_REF)        [ -n "${ODS_REF:-}" ]        || ODS_REF="$_v" ;;
            CORES)          [ -n "${CORES:-}" ]          || CORES="$_v" ;;
            RAM_MB)         [ -n "${RAM_MB:-}" ]         || RAM_MB="$_v" ;;
            DISK_GB)        [ -n "${DISK_GB:-}" ]        || DISK_GB="$_v" ;;
            STORAGE)        [ -n "${STORAGE:-}" ]        || STORAGE="$_v" ;;
            BRIDGE)         [ -n "${BRIDGE:-}" ]         || BRIDGE="$_v" ;;
            VM_NAME)        [ -n "${VM_NAME:-}" ]        || VM_NAME="$_v" ;;
            VM_USER)        [ -n "${VM_USER:-}" ]        || VM_USER="$_v" ;;
            PORT)           [ -n "${PORT:-}" ]           || PORT="$_v" ;;
            REMOTE_PORT)    [ -n "${REMOTE_PORT:-}" ]    || REMOTE_PORT="$_v" ;;
            WEBUI_PORT)     [ -n "${WEBUI_PORT:-}" ]     || WEBUI_PORT="$_v" ;;
            GPU_PASSTHROUGH) [ -n "${GPU_PASSTHROUGH:-}" ] || GPU_PASSTHROUGH="$_v" ;;
            SSH_PUBKEY)     [ -n "${SSH_PUBKEY:-}" ]     || SSH_PUBKEY="$_v" ;;
            ODS_VOICE)      [ -n "${ODS_VOICE:-}" ]      || ODS_VOICE="$_v" ;;
            ODS_WORKFLOWS)  [ -n "${ODS_WORKFLOWS:-}" ]  || ODS_WORKFLOWS="$_v" ;;
            ODS_RAG)        [ -n "${ODS_RAG:-}" ]        || ODS_RAG="$_v" ;;
            ODS_COMFYUI)    [ -n "${ODS_COMFYUI:-}" ]    || ODS_COMFYUI="$_v" ;;
            ODS_HERMES)     [ -n "${ODS_HERMES:-}" ]     || ODS_HERMES="$_v" ;;
            ODS_OPENCODE)   [ -n "${ODS_OPENCODE:-}" ]   || ODS_OPENCODE="$_v" ;;
        esac
    done < "$CONFIG_FILE"
    unset _k _v
fi

ODS_REF="${ODS_REF:-$UPSTREAM_PIN}"
ODS_MODE="${ODS_MODE:-cpu}"          # cpu = lokale GPU-Inferenz | cloud = LiteLLM
ODS_TIER="${ODS_TIER:-}"             # leer = Auto (nach GPU-VRAM) | 0..4
ODS_VOICE="${ODS_VOICE:-0}"          # Whisper STT + Kokoro TTS
ODS_WORKFLOWS="${ODS_WORKFLOWS:-0}"  # n8n-Workflows
ODS_RAG="${ODS_RAG:-0}"              # Qdrant + Embeddings
ODS_COMFYUI="${ODS_COMFYUI:-0}"      # Bildgenerierung (~34 GB!)
ODS_HERMES="${ODS_HERMES:-0}"        # Hermes-Agent (braucht 64K Kontext)
ODS_OPENCODE="${ODS_OPENCODE:-0}"    # OpenCode-Browser-IDE

VMID="${VMID:-}"                     # leer → nächste freie ID (CTs + VMs)
VM_NAME="${VM_NAME:-ODS}"            # Anzeigename in der PVE-UI
VM_USER="${VM_USER:-ubuntu}"         # Cloud-Init-User der VM
PORT="${PORT:-3001}"                 # ODS-Dashboard lokal im Gast (loopback – nur intern)
REMOTE_PORT="${REMOTE_PORT:-3011}"   # ODS-Dashboard Remote/Login (LAN-erreichbar)
WEBUI_PORT="${WEBUI_PORT:-3000}"     # Open WebUI
CORES="${CORES:-}"                   # leer → adaptiv: min(Host-CPUs, 8)
RAM_MB="${RAM_MB:-}"                 # leer → adaptiv nach Host-RAM (s. u.); GPU-RAM zählt separat
DISK_GB="${DISK_GB:-80}"             # Modell + Images (Tier 3/4: 150+ GB erwägen)
STORAGE="${STORAGE:-}"               # leer → automatisch: local-lvm (Thin-Pool) bevorzugt
BRIDGE="${BRIDGE:-vmbr0}"

IMG_NAME="ubuntu-24.04-server-cloudimg-amd64.img"
IMG_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
IMG_DIR="${IMG_DIR:-/var/lib/vz/template/iso}"
SSH_PUBKEY="${SSH_PUBKEY:-}"         # leer → ~/.ssh/id_ed25519.pub bzw. id_rsa.pub
GPU_PASSTHROUGH="${GPU_PASSTHROUGH:-auto}"  # auto | none | konkrete PCI-ID (z. B. 0000:01:00.0)

DRY_RUN="${ODS_DRY_RUN:-0}"
DEBUG="${ODS_DEBUG:-0}"
UNINSTALL="${ODS_UNINSTALL:-0}"
YES="${ODS_YES:-0}"
HOST_LOG="${ODS_LOG:-/var/log/ods-vm-install.log}"
LOGIN_FILE="${ODS_LOGIN_FILE:-/root/ods-vm-dashboard-login.txt}"  # frischer Dashboard-Login-Link am Ende
SNIPPET_TMP="/tmp/ods-vm-user.yaml"

# ── Host-Profil (adaptive Defaults, z. B. Entwickler-Machine mit 4 CPU / 8 GB) ──
# qm start verweigert sonst z. B. 8 vCPU auf einem 4-CPU-Host
# ("MAX 4 vcpus allowed per VM on this node") – die VM wäre angelegt,
# aber nicht startbar. Darum: Defaults aus dem Host ableiten und Werte
# oberhalb der Host-Grenzen beim Erstellen/(seed) einer bestehenden VM
# mit Warnung auf das Host-Maximum klemmen (ODS_ALLOW_OVERCOMMIT=1 = aus).
HOST_CPUS="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
HOST_MEM_MB="$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 8192)"
[ "$HOST_CPUS" -ge 1 ] 2>/dev/null || HOST_CPUS=4
[ "$HOST_MEM_MB" -ge 512 ] 2>/dev/null || HOST_MEM_MB=8192
if [ "$HOST_MEM_MB" -ge 24000 ]; then DEFAULT_RAM_MB=16384;
elif [ "$HOST_MEM_MB" -ge 12000 ]; then DEFAULT_RAM_MB=8192;
elif [ "$HOST_MEM_MB" -ge 6000 ]; then DEFAULT_RAM_MB=4096;
else DEFAULT_RAM_MB=2048; fi
DEFAULT_CORES="$HOST_CPUS"; [ "$DEFAULT_CORES" -gt 8 ] && DEFAULT_CORES=8
[ -n "$CORES" ] || CORES="$DEFAULT_CORES"
[ -n "$RAM_MB" ] || RAM_MB="$DEFAULT_RAM_MB"
# Kleine VM (≤4 GB, Entwickler-Machine ohne GPU): Tier 0 (2B-Modell) statt
# Auto-Tier, sonst OOM im Gast beim Laden größerer Modelle.
if [ "$ODS_MODE" = "cpu" ] && [ -z "$ODS_TIER" ] && [ "$RAM_MB" -le 4096 ]; then
    ODS_TIER=0
fi

# ── Helpers (Hausmuster wie install/ods.sh) ────────────────────────────────
C_G=$'\033[1;32m'; C_Y=$'\033[1;33m'; C_R=$'\033[1;31m'; C_B=$'\033[1;36m'; C_0=$'\033[0m'
msg()  { printf "${C_B}▶%s %s\n" "$C_0" "$*"; }
ok()   { printf "${C_G}✔%s %s\n" "$C_0" "$*"; }
warn() { printf "${C_Y}⚠%s %s\n" "$C_0" "$*"; }
die()  { printf "${C_R}✗ FEHLER:%s %s\n" "$C_0" "$*" >&2; exit 1; }

run() {
    if [ "$DRY_RUN" = "1" ]; then
        printf '  [dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

clamp_to_host() {  # CORES/RAM_MB (Globals) auf Host-Maximum klemmen
    [ "${ODS_ALLOW_OVERCOMMIT:-0}" = "1" ] && return 0
    if [ "$CORES" -gt "$HOST_CPUS" ]; then
        warn "CORES=$CORES > Host-CPUs ($HOST_CPUS) – qm start würde scheitern ('MAX $HOST_CPUS vcpus') → klemme auf $HOST_CPUS"
        CORES="$HOST_CPUS"
    fi
    if [ "$RAM_MB" -gt "$HOST_MEM_MB" ]; then
        warn "RAM_MB=$RAM_MB > Host-RAM (${HOST_MEM_MB} MB) → klemme auf $DEFAULT_RAM_MB MB (ODS_ALLOW_OVERCOMMIT=1 schaltet die Klemmung ab)"
        RAM_MB="$DEFAULT_RAM_MB"
    fi
}

build_feature_args() {  # ODS_FEATURE_*-Flags → upstream-Installerflags
    FEATURE_ARGS=""
    if [ "$ODS_VOICE" = "1" ]; then FEATURE_ARGS="$FEATURE_ARGS --voice"; else FEATURE_ARGS="$FEATURE_ARGS --no-voice"; fi
    if [ "$ODS_WORKFLOWS" = "1" ]; then FEATURE_ARGS="$FEATURE_ARGS --workflows"; else FEATURE_ARGS="$FEATURE_ARGS --no-workflows"; fi
    if [ "$ODS_RAG" = "1" ]; then FEATURE_ARGS="$FEATURE_ARGS --rag"; else FEATURE_ARGS="$FEATURE_ARGS --no-rag"; fi
    if [ "$ODS_COMFYUI" = "1" ]; then FEATURE_ARGS="$FEATURE_ARGS --comfyui"; else FEATURE_ARGS="$FEATURE_ARGS --no-comfyui"; fi
    if [ "$ODS_HERMES" = "1" ]; then FEATURE_ARGS="$FEATURE_ARGS --hermes"; else FEATURE_ARGS="$FEATURE_ARGS --no-hermes"; fi
    if [ "$ODS_OPENCODE" = "1" ]; then FEATURE_ARGS="$FEATURE_ARGS --opencode"; else FEATURE_ARGS="$FEATURE_ARGS --no-opencode"; fi
}

# ── Wizard (Einrichtung einmalig, wird in $CONFIG_FILE gespeichert) ───────
wizard_possible() {
    [ "${ODS_INTERACTIVE:-1}" = "1" ] || return 1
    [ "$YES" = "1" ] && return 1
    [ -t 0 ] && return 0
    # /dev/tty nur als Device vorhanden reicht nicht (ENXIO ohne
    # Controlling-Terminal, z. B. in CI/containers) → echt öffnen testen
    [ -r /dev/tty ] && [ -w /dev/tty ] && (exec </dev/tty) 2>/dev/null
}
read_tty() {
    if [ -r /dev/tty ]; then IFS= read -r REPLY </dev/tty || REPLY=""
    else IFS= read -r REPLY || REPLY=""; fi
}
ask_raw() {
    printf '  %s [%s]: ' "$1" "$2"
    read_tty
    ANS="${REPLY:-$2}"
}
valid_pos_int() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) [ "$1" -gt 0 ] ;; esac; }
ask_int() {
    while :; do
        ask_raw "$1" "$2"
        if valid_pos_int "$ANS"; then printf -v "$3" '%s' "$ANS"; return 0; fi
        warn "'$ANS' ist keine positive Ganzzahl – bitte erneut eingeben"
    done
}
ask_choice() {
    local _label="$1" _cur="$2" _var="$3"; shift 3
    while :; do
        ask_raw "$_label (Optionen: $*)" "$_cur"
        local _o
        for _o in "$@"; do
            if [ "$ANS" = "$_o" ]; then printf -v "$_var" '%s' "$ANS"; return 0; fi
        done
        warn "'$ANS' ungültig – bitte eine der Optionen oben wählen"
    done
}
ask_yn() {
    local _def="n"; [ "$2" = "1" ] && _def="j"
    while :; do
        printf '  %s [%s]: ' "$1" "$_def"
        read_tty
        case "${REPLY:-}" in
            "") printf -v "$3" '%s' "$2"; return 0 ;;
            j|J|y|Y) printf -v "$3" '1'; return 0 ;;
            n|N) printf -v "$3" '0'; return 0 ;;
            *) warn "bitte j (ja) oder n (nein) eingeben" ;;
        esac
    done
}
ask_storage() {
    local _entries="" _line _name _type _st _rest _n=0 _choice
    if [ "$DRY_RUN" = "1" ]; then
        _entries="local-lvm local"
    else
        while read -r _name _type _st _rest; do
            [ "${_st:-}" = "active" ] && _entries="$_entries $_name"
        done < <(pvesm status 2>/dev/null | tail -n +2)
        _entries="${_entries# }"
    fi
    [ -n "$_entries" ] || { warn "keine aktiven Storages gefunden – Auto-Wahl bleibt"; return 0; }
    echo "  Aktive Storages:"
    for _line in $_entries; do _n=$((_n+1)); printf '    %s) %s\n' "$_n" "$_line"; done
    printf '    0) automatisch (local-lvm bevorzugt)\n'
    ask_raw "Storage (Nummer, Name oder leer=auto)" "${STORAGE:-auto}"
    case "$ANS" in
        ""|auto|0) STORAGE="" ;;
        *[!0-9]*) STORAGE="$ANS" ;;
        *)
            _choice="$ANS"; _n=0
            for _line in $_entries; do
                _n=$((_n+1))
                [ "$_n" = "$_choice" ] && STORAGE="$_line"
            done
            [ -n "$STORAGE" ] || warn "Nummer $_choice außerhalb der Liste – Auto-Wahl bleibt"
            ;;
    esac
}
save_config() {
    if [ "$DRY_RUN" = "1" ]; then
        printf '  [dry-run] Konfiguration würde gespeichert: %s\n' "$CONFIG_FILE"
        return 0
    fi
    local _tmp="${CONFIG_FILE}.tmp.$$"
    {
        printf '# ODS-Proxmox VM-Konfiguration (Wizard) – %s\n' "$(date '+%Y-%m-%d %H:%M' 2>/dev/null || echo manuell)"
        printf 'ODS_MODE=%s\n' "$ODS_MODE"
        printf 'ODS_TIER=%s\n' "$ODS_TIER"
        printf 'ODS_REF=%s\n' "$ODS_REF"
        printf 'CORES=%s\n' "$CORES"
        printf 'RAM_MB=%s\n' "$RAM_MB"
        printf 'DISK_GB=%s\n' "$DISK_GB"
        printf 'STORAGE=%s\n' "$STORAGE"
        printf 'BRIDGE=%s\n' "$BRIDGE"
        printf 'VM_NAME=%s\n' "$VM_NAME"
        printf 'VM_USER=%s\n' "$VM_USER"
        printf 'PORT=%s\n' "$PORT"
        printf 'REMOTE_PORT=%s\n' "$REMOTE_PORT"
        printf 'WEBUI_PORT=%s\n' "$WEBUI_PORT"
        printf 'GPU_PASSTHROUGH=%s\n' "$GPU_PASSTHROUGH"
        printf 'SSH_PUBKEY=%s\n' "$SSH_PUBKEY"
        printf 'ODS_VOICE=%s\n' "$ODS_VOICE"
        printf 'ODS_WORKFLOWS=%s\n' "$ODS_WORKFLOWS"
        printf 'ODS_RAG=%s\n' "$ODS_RAG"
        printf 'ODS_COMFYUI=%s\n' "$ODS_COMFYUI"
        printf 'ODS_HERMES=%s\n' "$ODS_HERMES"
        printf 'ODS_OPENCODE=%s\n' "$ODS_OPENCODE"
    } > "$_tmp" && chmod 600 "$_tmp" && mv "$_tmp" "$CONFIG_FILE" \
        && ok "Konfiguration gespeichert: $CONFIG_FILE (künftige Läufe laden sie automatisch)" \
        || warn "Konfiguration konnte nicht gespeichert werden ($CONFIG_FILE) – weiter mit den gewählten Werten"
}
run_wizard() {
    local _tier_ans=""
    msg "Einrichtung – Enter übernimmt den Wert in [eckigen Klammern]"
    ask_choice "Modus" "$ODS_MODE" ODS_MODE cpu cloud
    if [ "$ODS_MODE" = "cpu" ]; then
        ask_choice "Tier (auto, 0=2B minimal, 1=9B, 2-4 je nach GPU-VRAM)" "${ODS_TIER:-auto}" _tier_ans auto 0 1 2 3 4
        if [ "$_tier_ans" = "auto" ]; then ODS_TIER=""; else ODS_TIER="$_tier_ans"; fi
    else
        ODS_TIER=""
        msg "  Cloud-Modus: API-Keys danach in der .env in der VM eintragen"
    fi
    ask_int "vCPUs (Host hat $HOST_CPUS)" "$CORES" CORES
    ask_int "RAM (MB, Host: $HOST_MEM_MB)" "$RAM_MB" RAM_MB
    ask_int "Disk (GB)" "$DISK_GB" DISK_GB
    ask_storage
    ask_raw "Netzwerk-Bridge" "$BRIDGE"; BRIDGE="$ANS"
    ask_raw "VM-Name (PVE-UI)" "$VM_NAME"; VM_NAME="$ANS"
    ask_raw "VM-User (Cloud-Init)" "$VM_USER"; VM_USER="$ANS"
    ask_int "Dashboard-Remote-Port (Login, LAN)" "$REMOTE_PORT" REMOTE_PORT
    ask_int "Open-WebUI-Port (Chat)" "$WEBUI_PORT" WEBUI_PORT
    echo "  ODS-Features (Enter = Standard aus; später per 'ods enable …' in der VM zubuchbar):"
    ask_yn "Voice (Whisper + Kokoro TTS)" "$ODS_VOICE" ODS_VOICE
    ask_yn "Workflows (n8n)" "$ODS_WORKFLOWS" ODS_WORKFLOWS
    ask_yn "RAG (Qdrant/Embeddings)" "$ODS_RAG" ODS_RAG
    ask_yn "ComfyUI-Bildgenerierung (ca. +34 GB)" "$ODS_COMFYUI" ODS_COMFYUI
    ask_yn "Hermes-Agent (braucht 64K-Kontext)" "$ODS_HERMES" ODS_HERMES
    ask_yn "OpenCode-Browser-IDE" "$ODS_OPENCODE" ODS_OPENCODE
    while :; do
        ask_raw "GPU-Passthrough (auto=erstes Gerät mit Rückfrage, none=keine, oder PCI-ID z. B. 0000:01:00.0)" "$GPU_PASSTHROUGH"
        case "$ANS" in
            auto|none) GPU_PASSTHROUGH="$ANS"; break ;;
            [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F].[0-9]) GPU_PASSTHROUGH="$ANS"; break ;;
            *) warn "'$ANS' ungültig – bitte auto, none oder eine PCI-ID (0000:01:00.0) eingeben" ;;
        esac
    done
    ask_raw "SSH-Public-Key (Dateipfad)" "$SSH_PUBKEY"; SSH_PUBKEY="$ANS"
    ask_raw "ODS-Ref (gepinnter Commit; main = Dev-Stand, v3.0.0-Tag meiden)" "$ODS_REF"; ODS_REF="$ANS"
    echo "  ───────────────────────────────────────────"
    printf '  Auswahl: Modus=%s Tier=%s %svCPU/%sMB/%sGB Storage=%s Bridge=%s VM=%s GPU=%s Features[Voice=%s WF=%s RAG=%s Comfy=%s Hermes=%s OC=%s]\n' \
        "$ODS_MODE" "${ODS_TIER:-auto}" "$CORES" "$RAM_MB" "$DISK_GB" "${STORAGE:-auto}" "$BRIDGE" "$VM_NAME" "$GPU_PASSTHROUGH" \
        "$ODS_VOICE" "$ODS_WORKFLOWS" "$ODS_RAG" "$ODS_COMFYUI" "$ODS_HERMES" "$ODS_OPENCODE"
    ask_yn "Diese Konfiguration für künftige Läufe speichern ($CONFIG_FILE)?" 1 ODS_SAVE_CONF
    [ "$ODS_SAVE_CONF" = "1" ] && save_config
}
maybe_wizard() {
    if ! wizard_possible; then
        [ "$config_loaded" = "1" ] && ok "Gespeicherte Konfiguration geladen: $CONFIG_FILE (Wizard aus: kein TTY, ODS_INTERACTIVE=0 oder ODS_YES=1)"
        return 0
    fi
    if [ "$config_loaded" = "1" ] && [ -f "$CONFIG_FILE" ]; then
        echo "  Gespeicherte Konfiguration gefunden ($CONFIG_FILE):"
        printf '    Modus=%s Tier=%s %svCPU/%sMB/%sGB Storage=%s Bridge=%s VM=%s GPU=%s\n' \
            "$ODS_MODE" "${ODS_TIER:-auto}" "$CORES" "$RAM_MB" "$DISK_GB" "${STORAGE:-auto}" "$BRIDGE" "$VM_NAME" "$GPU_PASSTHROUGH"
        printf '  Konfiguration verwenden? [Enter=ja, b=bearbeiten]: '
        read_tty
        case "${REPLY:-}" in
            b|B) run_wizard ;;
            *) ok "Gespeicherte Konfiguration übernommen" ;;
        esac
    else
        run_wizard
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
    echo "Debug-Durchlauf (bash -x)       : ODS_DEBUG=1 bash -c \"\$(wget -qLO - $RAW_BASE/vm/ods-vm.sh)\"" >&2
    echo "VM-Konsole                      : qm terminal ${VMID:-<VMID>}" >&2
    exit "$rc"
}
trap err_trap ERR
[ "$DEBUG" = "1" ] && set -x

next_id() {
    if [ "$DRY_RUN" = "1" ]; then echo 999; else pvesh get /cluster/nextid; fi
}
id_free() {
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
    printf '%s\n' "$status" >&2
    die "kein aktives Storage local-lvm/local gefunden – STORAGE=… vorgeben"
}
find_vm_by_name() {
    if [ "$DRY_RUN" = "1" ]; then return 1; fi
    local id
    while read -r id; do
        [ -n "$id" ] || continue
        if qm config "$id" 2>/dev/null | grep -qE "^name: ${VM_NAME}\$"; then echo "$id"; return 0; fi
    done < <(qm list 2>/dev/null | awk 'NR>1 {print $1}')
    return 1
}
gpu_candidates() {  # PCI-Adressen aller Anzeige-Geräte am Host (leer = keine)
    if [ "$DRY_RUN" = "1" ]; then echo "0000:01:00.0"; return; fi
    lspci -Dnn 2>/dev/null | grep -Ei 'vga compatible|3d controller|display controller' | awk '{print $1}' || true
}
vm_ip() {  # best-effort über den QEMU-Guest-Agenten; leer wenn (noch) keine IP
    if [ "$DRY_RUN" = "1" ]; then echo "192.168.178.<vm-ip>"; return; fi
    qm agent "$VMID" network-get-interfaces 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
ifaces = d if isinstance(d, list) else d.get("result", [])
for iface in ifaces:
    if iface.get("name") == "lo":
        continue
    for a in iface.get("ip-addresses", []):
        if a.get("ip-address-type") == "ipv4":
            print(a["ip-address"]); sys.exit(0)
' 2>/dev/null || true
}
http_any() {
    if [ "$DRY_RUN" = "1" ]; then return 0; fi
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$1" 2>/dev/null || echo 000)"
    case "$code" in 200|301|302|307|308|401|403) return 0 ;; *) return 1 ;; esac
}
fetch_login_url() {  # $1 = VM-IP → frischer Dashboard-Login-Link (stdout, leer wenn nicht erhältlich)
    [ -n "${1:-}" ] || return 0
    [ "$DRY_RUN" = "1" ] && return 0
    local out url=""
    out="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "${VM_USER}@$1" \
        "sudo -u ods env HOME=/home/ods bash -lc 'cd /home/ods/ods && (ods dashboard-login || ./ods-cli dashboard-login)'" 2>/dev/null || true)"
    url="$(printf '%s' "$out" | grep -oE "https?://[^[:space:]\"']+#ods-login=[A-Za-z0-9_-]+" | grep ":${REMOTE_PORT}/" | head -n 1 || true)"
    [ -n "$url" ] || url="$(printf '%s' "$out" | grep -oE "https?://[^[:space:]\"']+#ods-login=[A-Za-z0-9_-]+" | head -n 1 || true)"
    if [ -n "$url" ]; then
        {
            printf 'ODS Dashboard-Login-Link (10 Min. gueltig, einmalig nutzbar – dort eigenes Passwort waehlen)\n'
            printf 'Erzeugt: %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo manuell)"
            printf '%s\n' "$url"
            printf 'Neu erzeugen: ssh %s@%s "ods dashboard-login" (10 Min. abgelaufen?)\n' "$VM_USER" "$1"
        } > "$LOGIN_FILE" 2>/dev/null && chmod 600 "$LOGIN_FILE" 2>/dev/null || true
    fi
    printf '%s' "$url"
}
print_login_box() {  # $1 = VM-IP (darf leer sein)
    local url=""
    url="$(fetch_login_url "${1:-}")"
    echo "───────────────────────────────────────────────────────────"
    echo "  ★ DASHBOARD-PASSWORT VERGEBEN (kein vorgegebenes Passwort nötig):"
    if [ -n "$url" ]; then
        echo "  Login-Link (10 Min. gültig, einmalig – dort eigenes Passwort wählen):"
        echo "  $url"
        [ -f "$LOGIN_FILE" ] && echo "  Link auch gespeichert: $LOGIN_FILE"
    else
        echo "  Login-Link erzeugen (10 Min. gültig, einmalig – dort Passwort wählen):"
        if [ -n "${1:-}" ]; then
            echo "  ssh ${VM_USER}@$1 'ods dashboard-login'"
        else
            echo "  ssh ${VM_USER}@<vm-ip> 'ods dashboard-login'   (IP: qm agent $VMID network-get-interfaces)"
        fi
    fi
    echo "───────────────────────────────────────────────────────────"
}
write_cloudinit_userdata() {  # $1 = Zieldatei (::@@TOKENS@@ werden ersetzt)
    cat > "$1" <<'YAML'
#cloud-config
# ODS-VM Erstinstallation (generiert von vm/ods-vm.sh – nicht von Hand editieren)
package_update: true
# SSH-Key direkt in der Userdata (PVE-meta public-keys kommt bei cicustom
# nachweislich nicht immer im Gast an → authorized_keys sonst leer).
users:
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: false
    ssh_authorized_keys:
      - @@SSH_KEY@@
packages:
  - git
  - curl
  - sudo
  - jq
  - python3
  - rsync
  - qemu-guest-agent
runcmd:
  - [systemctl, enable, --now, qemu-guest-agent]
  - /usr/local/bin/ods-proxmox-setup.sh
write_files:
  - path: /usr/local/bin/ods-proxmox-setup.sh
    permissions: "0755"
    content: |
      #!/usr/bin/env bash
      # Läuft bei Cloud-Init als root. ODS-Installer verweigert root →
      # eigener User "ods" mit Passwordless-Sudo (dedizierte VM).
      set -euo pipefail
      exec > >(tee -a /var/log/ods-install.log) 2>&1
      ODS_USER="ods"; ODS_HOME="/home/ods"; SRC="/home/ods/src/ODS"
      ODS_REF="@@ODS_REF@@"; ODS_MODE="@@ODS_MODE@@"; ODS_TIER="@@ODS_TIER@@"
      if ! id "$ODS_USER" >/dev/null 2>&1; then
        useradd --create-home --shell /bin/bash "$ODS_USER"
      fi
      printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$ODS_USER" > /etc/sudoers.d/ods
      chmod 440 /etc/sudoers.d/ods
      usermod -aG sudo "$ODS_USER" || true
      mkdir -p "${ODS_HOME}/src"
      chown "$ODS_USER:$ODS_USER" "${ODS_HOME}/src"
      if [ -d "${SRC}/.git" ]; then
        runuser -u "$ODS_USER" -- git -C "$SRC" fetch --all --prune -q
      else
        # DNS/Network beim Erststart kann hinterherhinken (im Testlauf:
        # "Could not resolve host: github.com") → warten + bis 5 Versuche.
        for attempt in 1 2 3 4 5; do
          getent hosts github.com >/dev/null || sleep 10
          if runuser -u "$ODS_USER" -- git clone https://github.com/Osmantic/ODS.git "$SRC"; then break; fi
          [ "$attempt" = "5" ] && exit 1
          rm -rf "$SRC"; sleep 10
        done
      fi
      runuser -u "$ODS_USER" -- git -C "$SRC" checkout --force "$ODS_REF"
      ARGS=(--non-interactive --lan --no-pixel --with-webui @@FEATURE_ARGS@@
            --summary-json "${ODS_HOME}/ods-install-summary.json")
      if [ "$ODS_MODE" = "cloud" ]; then ARGS+=(--cloud);
      elif [ -n "$ODS_TIER" ]; then ARGS+=(--tier "$ODS_TIER"); fi
      runuser -u "$ODS_USER" -- env HOME="$ODS_HOME" \
        bash -lc "cd '${SRC}/ods' && ./install.sh ${ARGS[*]}"
      # systemd-Wrapper (Repo-Datei), falls erreichbar; sonst greift die
      # Docker-Restart-Policy der Container (restart: unless-stopped).
      if curl -fsSL "https://raw.githubusercontent.com/HatchetMan111/OsmanticServer/main/systemd/ods.service" -o /etc/systemd/system/ods.service; then
        systemctl daemon-reload && systemctl enable ods.service || true
      fi
      echo "ODS-VM-Setup abgeschlossen."
YAML
    sed -i \
        -e "s|@@ODS_REF@@|$ODS_REF|g" \
        -e "s|@@ODS_MODE@@|$ODS_MODE|g" \
        -e "s|@@ODS_TIER@@|$ODS_TIER|g" \
        -e "s|@@FEATURE_ARGS@@|${FEATURE_ARGS:-}|g" \
        "$1"
    # SSH-Key (Base64 enthält weder | noch &) der users:-Sektion einsetzen;
    # Fallback-Token bleibt sonst als @@SSH_KEY@@ sichtbar (Mock fängt das).
    if [ -n "${SSH_KEY_CONTENT:-}" ]; then
        sed -i "s|@@SSH_KEY@@|${SSH_KEY_CONTENT}|g" "$1"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
#  Hauptprogramm
# ═══════════════════════════════════════════════════════════════════════════
if [ "$DRY_RUN" != "1" ]; then
    touch "$HOST_LOG" 2>/dev/null || HOST_LOG=/tmp/ods-vm-install.log
    exec > >(tee -a "$HOST_LOG") 2>&1
fi

echo "═══════════════════════════════════════════════════════════════"
echo "  $APP_TITLE – Proxmox VM Installer (Repo: $GH_REPO)"
[ "$DRY_RUN" = "1" ] && echo "  *** DRY-RUN: es wird nichts ausgeführt ***"
echo "  Modus: $ODS_MODE${ODS_TIER:+, Tier $ODS_TIER} · Upstream: $ODS_REF"
echo "═══════════════════════════════════════════════════════════════"

if [ "$UNINSTALL" = "1" ]; then
    if [ "$EUID" -ne 0 ] && [ "$DRY_RUN" != "1" ]; then die "bitte als root ausführen"; fi
    existing_vm="$(find_vm_by_name || true)"
    [ -n "$existing_vm" ] || die "keine VM mit Namen '$VM_NAME' gefunden – nichts zu deinstallieren"
    if [ "$YES" != "1" ]; then
        printf "${C_Y}VM %s (%s) stoppen und LÖSCHEN? Alle Daten gehen verloren! [y/N] %s" "$existing_vm" "$VM_NAME" "$C_0"
        read -r answer
        [ "${answer:-n}" = "y" ] || die "Abgebrochen"
    fi
    msg "stoppe und lösche VM $existing_vm ($VM_NAME)"
    run qm stop "$existing_vm" || true
    run qm destroy "$existing_vm" --purge
    ok "$APP_TITLE-VM deinstalliert (VM $existing_vm gelöscht)"
    exit 0
fi

if [ "$EUID" -ne 0 ]; then
    [ "$DRY_RUN" = "1" ] && warn "nicht root – Dry-Run zeigt nur die Vorschau" || die "bitte als root ausführen (Proxmox-Host)"
fi
[ "$DRY_RUN" = "1" ] || {
    command -v qm    >/dev/null 2>&1 || die "qm nicht gefunden – bitte auf dem Proxmox-Host ausführen"
    command -v pvesh >/dev/null 2>&1 || die "pvesh nicht gefunden"
    command -v pvesm >/dev/null 2>&1 || die "pvesm nicht gefunden"
    command -v curl  >/dev/null 2>&1 || die "curl nicht gefunden"
    curl -sfI --max-time 15 https://cloud-images.ubuntu.com >/dev/null 2>&1 \
        || die "kein Internetzugriff – Installation benötigt das Ubuntu-Cloud-Image + Downloads von github.com"
}

# SSH-Key für Cloud-Init bestimmen
if [ -z "$SSH_PUBKEY" ]; then
    for cand in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub" "/root/.ssh/id_ed25519.pub" "/root/.ssh/id_rsa.pub"; do
        [ -f "$cand" ] && { SSH_PUBKEY="$cand"; break; }
    done
fi
[ -n "$SSH_PUBKEY" ] && [ -f "$SSH_PUBKEY" ] \
    || die "kein SSH-Public-Key gefunden – SSH_PUBKEY=/pfad/key.pub vorgeben oder Key erzeugen: ssh-keygen -t ed25519"

msg "1/7 Einrichtung (Wizard/Konfiguration)"
maybe_wizard

# ── Validierung (nach Wizard, damit dort eingegebene Werte geprüft werden) ─
case "$ODS_MODE" in
    cpu|cloud) ;;
    *) die "ODS_MODE muss 'cpu' oder 'cloud' sein (aktuell: '$ODS_MODE')" ;;
esac
case "$ODS_TIER" in
    ""|0|1|2|3|4) ;;
    *) die "ODS_TIER muss leer (Auto) oder 0..4 sein (aktuell: '$ODS_TIER')" ;;
esac
[ "$ODS_MODE" = "cloud" ] && [ -n "$ODS_TIER" ] && die "ODS_TIER ist im Cloud-Modus wirkungslos – bitte ODS_TIER leer lassen"
for _v in CORES RAM_MB DISK_GB PORT REMOTE_PORT WEBUI_PORT; do
    _val="${!_v:-}"
    valid_pos_int "$_val" || die "$_v muss eine positive Ganzzahl sein (aktuell: '$_val')"
done
unset _v _val
for _v in ODS_VOICE ODS_WORKFLOWS ODS_RAG ODS_COMFYUI ODS_HERMES ODS_OPENCODE; do
    _val="${!_v:-0}"
    case "$_val" in 0|1) ;; *) die "$_v muss 0 oder 1 sein (aktuell: '$_val')" ;; esac
done
unset _v _val
[ -n "$SSH_PUBKEY" ] && [ -f "$SSH_PUBKEY" ] \
    || die "SSH_PUBKEY '$SSH_PUBKEY' nicht gefunden – Pfad im Wizard korrigieren oder SSH_PUBKEY=/pfad/key.pub vorgeben"
build_feature_args

msg "2/7 VM-ID ermitteln"
if [ -n "$VMID" ]; then
    id_free "$VMID" || die "VM-ID $VMID ist bereits belegt (VM oder CT)"
    ok "gewählte VM-ID: $VMID"
else
    VMID="$(next_id)"
    ok "nächste freie ID: $VMID"
fi
STORAGE="$(pick_storage)"
ok "Storage: $STORAGE (automatisch gewählt, wenn nicht vorgegeben)"

existing_vm="$(find_vm_by_name || true)"
if [ -n "$existing_vm" ]; then
    VMID="$existing_vm"
    ok "bestehende VM gefunden: $VMID ($VM_NAME) – nur Starten + Prüfen, kein Neuaufsetzen"
    # Zu große Alt-Config (z. B. 8 vCPU/16 GB auf 4-CPU/8-GB-Host) vor dem
    # Start auf Host-Maximum klemmen, sonst scheitert qm start sofort.
    if [ "$DRY_RUN" != "1" ] && [ "${ODS_ALLOW_OVERCOMMIT:-0}" != "1" ]; then
        cur_cores="$(qm config "$VMID" 2>/dev/null | awk '/^cores:/ {print $2}')"
        cur_mem="$(qm config "$VMID" 2>/dev/null | awk '/^memory:/ {print $2}')"
        if [ -n "$cur_cores" ] && [ "$cur_cores" -gt "$HOST_CPUS" ]; then
            warn "VM hat $cur_cores vCPU > Host-CPUs ($HOST_CPUS) → setze auf $HOST_CPUS"
            run qm set "$VMID" --cores "$HOST_CPUS"
        fi
        if [ -n "$cur_mem" ] && [ "$cur_mem" -gt "$HOST_MEM_MB" ]; then
            warn "VM hat ${cur_mem} MB RAM > Host-RAM (${HOST_MEM_MB} MB) → setze auf $DEFAULT_RAM_MB MB"
            run qm set "$VMID" --memory "$DEFAULT_RAM_MB"
        fi
    fi
    run qm start "$VMID" || true
    msg "7/7 Verifikation (best-effort)"
    IP="$(vm_ip)"
    [ -n "$IP" ] && echo "  VM-IP: $IP" || echo "  VM-IP: (Guest-Agent noch ohne Antwort – qm terminal $VMID oder Router-DHCP)"
    [ -n "$IP" ] && http_any "http://${IP}:${REMOTE_PORT}/" && ok "ODS-Dashboard (Login): http://${IP}:${REMOTE_PORT}" \
        || warn "Dashboard (noch) nicht antwortend – Erstinstallation/Modelldownload in der VM läuft evtl. noch: ssh ${VM_USER}@<vm-ip> 'tail -f /var/log/ods-install.log'"
    print_login_box "$IP"
    exit 0
fi

msg "3/7 Ubuntu-24.04-Cloud-Image"
IMG_PATH="${IMG_DIR}/${IMG_NAME}"
mkdir -p "$IMG_DIR" 2>/dev/null || true
# Download direkt (kein run-Wrapper: Datei muss für importdisk existieren)
if [ "$DRY_RUN" = "1" ]; then
    printf '  [dry-run] wget -qO %s %s\n' "$IMG_PATH" "$IMG_URL"
elif [ ! -f "$IMG_PATH" ]; then
    wget -qO "$IMG_PATH" "$IMG_URL" || die "Download fehlgeschlagen: $IMG_URL (voller wget-Output oben, Ziel: $IMG_PATH)"
    ok "Image geladen: $IMG_PATH ($(du -h "$IMG_PATH" | awk '{print $1}'))"
else
    ok "Image vorhanden: $IMG_PATH"
fi

msg "4/7 Cloud-Init-Userdata erzeugen"
SSH_KEY_CONTENT="$(head -n 1 "$SSH_PUBKEY" 2>/dev/null | tr -d '\r' || true)"
write_cloudinit_userdata "$SNIPPET_TMP"
SNIPPET_DIR="/var/lib/vz/snippets"
if [ "$DRY_RUN" = "1" ]; then
    ok "generierte Userdata zur Einsicht: $SNIPPET_TMP (Ziel: ${SNIPPET_DIR}/ods-user.yaml)"
else
    mkdir -p "$SNIPPET_DIR" || die "Snippet-Verzeichnis $SNIPPET_DIR nicht anlegbar – liegt 'local' woanders? In der PVE-UI Storage 'local' prüfen oder IMG_DIR/Snippets anpassen"
    cp "$SNIPPET_TMP" "${SNIPPET_DIR}/ods-user.yaml"
    ok "Snippet installiert: ${SNIPPET_DIR}/ods-user.yaml"
fi

clamp_to_host
printf '  Host-Profil: %s CPUs / %s MB RAM → VM: %s vCPU / %s MB RAM / %s GB @ %s (Tier: %s)\n' \
    "$HOST_CPUS" "$HOST_MEM_MB" "$CORES" "$RAM_MB" "$DISK_GB" "$STORAGE" "${ODS_TIER:-auto}"
msg "5/7 VM anlegen: $VMID ('$VM_NAME'): ${CORES} vCPU / ${RAM_MB} MB RAM / ${DISK_GB} GB @ $STORAGE"
run qm create "$VMID" \
    --name "$VM_NAME" \
    --ostype l26 \
    --machine q35 \
    --cpu host \
    --cores "$CORES" \
    --memory "$RAM_MB" \
    --scsihw virtio-scsi-pci \
    --net0 "virtio,bridge=${BRIDGE}" \
    --agent enabled=1 \
    --serial0 socket \
    --vga serial0 \
    --tags "$APP"
ok "VM $VMID angelegt"
if [ "$DRY_RUN" = "1" ]; then
    printf '  [dry-run] qm importdisk %s %s %s\n' "$VMID" "$IMG_PATH" "$STORAGE"
else
    import_out="$(qm importdisk "$VMID" "$IMG_PATH" "$STORAGE" 2>&1)" || { printf '%s\n' "$import_out" >&2; die "qm importdisk fehlgeschlagen (siehe Output oben)"; }
    printf '%s\n' "$import_out"
    disk_vol="$(printf '%s\n' "$import_out" | grep -oE "${STORAGE}:vm-${VMID}-disk-[0-9]+" | head -1 || true)"
    [ -n "$disk_vol" ] || die "importierte Disk-Volume nicht aus der importdisk-Ausgabe bestimmbar: $import_out"
    run qm set "$VMID" --scsi0 "$disk_vol" --boot "order=scsi0"
fi
run qm resize "$VMID" scsi0 "${DISK_GB}G"
run qm set "$VMID" \
    --ide2 "${STORAGE}:cloudinit" \
    --ipconfig0 ip=dhcp \
    --ciuser "$VM_USER" \
    --sshkeys "$SSH_PUBKEY" \
    --cicustom "user=local:snippets/ods-user.yaml"
ok "Cloud-Init konfiguriert (User: $VM_USER, Key: $SSH_PUBKEY)"

msg "6/7 GPU-Passthrough"
candidates="$(gpu_candidates)"
if [ "$GPU_PASSTHROUGH" = "none" ]; then
    warn "GPU_PASSTHROUGH=none – VM läuft ohne GPU (ODS fällt auf CPU zurück)"
elif [ -z "$candidates" ]; then
    warn "keine Anzeige-GPU am Host gefunden (lspci) – VM läuft ohne GPU-Passthrough"
else
    echo "  Gefundene Anzeige-Geräte am Host:"
    printf '%s\n' "$candidates" | while read -r c; do
        case "$c" in
            *:00:02.0) echo "    $c   ← vermutlich Host-iGPU: Passthrough entfernt dem HOST die Anzeige!" ;;
            *) echo "    $c" ;;
        esac
    done
    pci_addr="$GPU_PASSTHROUGH"
    if [ "$pci_addr" = "auto" ]; then
        # Nicht die Host-iGPU als Default vorschlagen, wenn es Alternativen gibt
        pci_addr="$(printf '%s\n' "$candidates" | grep -v ':00:02.0$' | head -1 || true)"
        [ -n "$pci_addr" ] || pci_addr="$(printf '%s\n' "$candidates" | head -1)"
    fi
    warn "Host-Voraussetzung (einmalig, NICHT Teil dieses Scripts): IOMMU im BIOS an,"
    warn "Kernel-Parameter intel_iommu=on/amd_iommu=on, vfio-pci-Treiber gebunden, Host-Reboot."
    warn "Danach in der VM: NVIDIA-Treiber (570+) bzw. /dev/dri für AMD – der ODS-"
    warn "Installer erkennt die GPU beim ersten Start selbst."
    if [ "$DRY_RUN" = "1" ]; then
        printf '  [dry-run] qm set %s --pci0 %s\n' "$VMID" "$pci_addr"
    elif [ "$YES" = "1" ]; then
        run qm set "$VMID" --pci0 "$pci_addr"
        ok "GPU $pci_addr an VM $VMID durchgereicht"
    else
        printf "${C_Y}PCI-Gerät %s per Passthrough an VM %s geben? [y/N] %s" "$pci_addr" "$VMID" "$C_0"
        read -r answer
        case "${answer:-n}" in
            y|Y) run qm set "$VMID" --pci0 "$pci_addr"; ok "GPU $pci_addr an VM $VMID durchgereicht" ;;
            *) warn "übersprungen – später jederzeit nachholbar: qm set $VMID --pci0 $pci_addr (VM vorher stoppen)" ;;
        esac
    fi
fi

msg "7/7 VM starten + Verifikation (best-effort)"
run qm start "$VMID" || die "qm start fehlgeschlagen (siehe Output oben) – häufig: CORES/RAM über Host-Maximum. Fix z. B.: qm set $VMID --cores $HOST_CPUS --memory $DEFAULT_RAM_MB && qm start $VMID"
IP=""
if [ "$DRY_RUN" != "1" ]; then
    for _ in $(seq 1 60); do
        IP="$(vm_ip)"
        [ -n "$IP" ] && break
        sleep 5
    done
fi
echo "───────────────────────────────────────────────────────────"
ok "$APP_TITLE-VM erstellt"
echo "  VM-ID      : $VMID ($VM_NAME)"
echo "  IP         : ${IP:-siehe VM (qm terminal $VMID / Router-DHCP)}"
echo "  Dashboard  : http://${IP:-<vm-ip>}:${REMOTE_PORT}  (Login nötig; lokal in der VM: Port $PORT loopback)"
echo "  Open WebUI : http://${IP:-<vm-ip>}:${WEBUI_PORT}"
echo "  SSH        : ssh ${VM_USER}@${IP:-<vm-ip>}"
echo "  Install-Log: ssh ${VM_USER}@<vm-ip> 'tail -f /var/log/ods-install.log' (Erststart: Cloud-Init + Modelldownload)"
echo "  Upstream   : $UPSTREAM_GIT @ $ODS_REF"
echo "  Modus      : $ODS_MODE${ODS_TIER:+, Tier $ODS_TIER}"
echo "  Features   :${FEATURE_ARGS:-}"
echo "  Konfig     : $CONFIG_FILE (Wizard-Werte; löschen = zurück zu Defaults)"
echo "  Host-Log   : $HOST_LOG"
echo "  GPU später : qm stop $VMID && qm set $VMID --pci0 <pci-id> && qm start $VMID"
echo "  Deinstall. : ODS_UNINSTALL=1 bash -c \"\$(wget -qLO - $RAW_BASE/vm/ods-vm.sh)\""
echo "───────────────────────────────────────────────────────────"
if [ -n "$IP" ] && http_any "http://${IP}:${REMOTE_PORT}/"; then
    ok "ODS-Dashboard antwortet bereits: http://${IP}:${REMOTE_PORT}"
else
    warn "Dashboard antwortet noch nicht – normal beim Erststart (Cloud-Init/Modelldownload in der VM, Log s. o.)"
fi
print_login_box "$IP"
