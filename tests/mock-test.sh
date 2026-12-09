#!/usr/bin/env bash
# Offline-Test für install/ods.sh + vm/ods-vm.sh mit pct/qm/pvesm-Stubs.
# Kein echter Proxmox-Host nötig, es wird nichts verändert:
#  - Szenario A: frischer CT (nächste freie ID 999, Storage local-lvm)
#  - Szenario B: Update-Lauf (bestehender CT "ods" wird erkannt, kein create)
#  - Szenario C: VM-Dry-Run (qm-create-Zeile + Cloud-Init-YAML ohne Token-Reste)
# Aufruf: bash tests/mock-test.sh   (Exit 0 = alle Assertions grün)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
STUBBIN="${WORK}/bin"
mkdir -p "$STUBBIN"
export STUB_LOG="${WORK}/calls.log"
export STUB_STATE="${WORK}/state"
: > "$STUB_LOG"; mkdir -p "$STUB_STATE"
PASS=0; FAIL=0

note() { printf '\n▶ %s\n' "$*"; }
assert_contains() { # $1 Datei, $2 Muster, $3 Label
    if grep -qF -- "$2" "$1" 2>/dev/null; then
        PASS=$((PASS+1)); printf '  ✔ %s\n' "$3"
    else
        FAIL=$((FAIL+1)); printf '  ✗ FEHLT in %s: %s (%s)\n' "$1" "$2" "$3"
    fi
}
assert_absent() {
    if grep -qF -- "$2" "$1" 2>/dev/null; then
        FAIL=$((FAIL+1)); printf '  ✗ DARF NICHT enthalten sein: %s (%s)\n' "$2" "$3"
    else
        PASS=$((PASS+1)); printf '  ✔ %s\n' "$3"
    fi
}

# ── Stubs ───────────────────────────────────────────────────────────────────
cat > "${STUBBIN}/pct" <<'STUB'
#!/usr/bin/env bash
echo "pct $*" >> "$STUB_LOG"
case "${1:-}" in
    status)
        [ -f "$STUB_STATE/created" ] && { echo "status: running"; exit 0; }
        exit 1 ;;
    create) touch "$STUB_STATE/created"; exit 0 ;;
    list)
        echo "VMID       Status     Lock         Name"
        [ "${STUB_EXISTING:-0}" = "1" ] && echo "206        running                 ods"
        exit 0 ;;
    config)
        cat <<'CFG'
hostname: ods
cores: 4
memory: 8192
swap: 2048
features: nesting=1,keyctl=1
CFG
        exit 0 ;;
    exec)
        case "$*" in
            *dashboard-login*) printf 'One-time link:\n  http://10.0.0.5:3011/#ods-login=TESTTOKEN123\n' ;;
            *"hostname -I"*) echo "10.0.0.5" ;;
            *) echo "[stub] pct exec ok: $*" ;;
        esac
        exit 0 ;;
    push|set|start|stop|reboot|destroy) exit 0 ;;
    *) exit 0 ;;
esac
STUB
cat > "${STUBBIN}/qm" <<'STUB'
#!/usr/bin/env bash
echo "qm $*" >> "$STUB_LOG"
case "${1:-}" in
    status) exit 1 ;;            # ID ist frei
    list) echo "VMID       Status      Name"; exit 0 ;;
    config) exit 1 ;;
    *) exit 0 ;;
esac
STUB
cat > "${STUBBIN}/pvesh" <<'STUB'
#!/usr/bin/env bash
echo "pvesh $*" >> "$STUB_LOG"
[ "${1:-} ${2:-}" = "get /cluster/nextid" ] && { echo 999; exit 0; }
exit 0
STUB
cat > "${STUBBIN}/pveam" <<'STUB'
#!/usr/bin/env bash
echo "pveam $*" >> "$STUB_LOG"
case "${1:-}" in
    available) printf 'system debian-12-standard_12.12-1_amd64.tar.zst\nsystem debian-13-standard_13.6-1_amd64.tar.zst\n' ;;
    list) echo "debian-12-standard_12.12-1_amd64.tar.zst" ;;
    *) : ;;
esac
exit 0
STUB
cat > "${STUBBIN}/pvesm" <<'STUB'
#!/usr/bin/env bash
echo "pvesm $*" >> "$STUB_LOG"
cat <<'TBL'
Name      Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local-lvm lvmthin  active       165195776       116198708        48997067   70.34%
local     dir      active        71126168        34679428        32787988   48.76%
TBL
exit 0
STUB
cat > "${STUBBIN}/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$STUB_LOG"
# -w '%{http_code}'-Aufrufe (HTTP-Checks) beantworten mit 200,
# sonst (HEAD/Test) erfolgreich ohne Ausgabe.
case " $* " in *" %{http_code} "*) printf '200' ;; esac
exit 0
STUB
cat > "${STUBBIN}/lspci" <<'STUB'
#!/usr/bin/env bash
echo "0000:01:00.0 VGA compatible controller: NVIDIA Corporation (rev a1)"
exit 0
STUB
chmod +x "${STUBBIN}"/*

run_as_fake_root() {  # $1 = Logprefix
    # Installer verlangt root; ohne echten Root via unshare-User-Namespace
    # simulieren, falls verfügbar. Fallback: normaler User (Dry-Run-Pfad
    # des Scripts warnt dann nur). Stubs liegen per PATH davor.
    if unshare -rm true 2>/dev/null; then
        unshare -rm env PATH="${STUBBIN}:$PATH" STUB_LOG="$STUB_LOG" STUB_STATE="$STUB_STATE" \
            STUB_EXISTING="${STUB_EXISTING:-0}" HOME="$WORK" \
            ODS_LOCAL_CT_SCRIPT="${REPO}/install/ct-setup.sh" \
            ODS_LOCAL_SERVICE="${REPO}/systemd/ods.service" \
            ODS_CONFIG_FILE="${ODS_CONFIG_FILE:-}" \
            ODS_LOGIN_FILE="${ODS_LOGIN_FILE:-}" \
            ODS_LOG="${WORK}/host.log" \
            bash "${REPO}/install/ods.sh" > "${WORK}/$1.out" 2>&1
    else
        printf '  (kein unshare verfügbar – Fallback: Dry-Run des Installers)\n' >&2
        env PATH="${STUBBIN}:$PATH" STUB_LOG="$STUB_LOG" STUB_STATE="$STUB_STATE" \
            STUB_EXISTING="${STUB_EXISTING:-0}" HOME="$WORK" \
            ODS_CONFIG_FILE="${ODS_CONFIG_FILE:-}" \
            ODS_LOGIN_FILE="${ODS_LOGIN_FILE:-}" \
            ODS_LOG="${WORK}/host.log" ODS_LOCAL_CT_SCRIPT="${REPO}/install/ct-setup.sh" \
            ODS_LOCAL_SERVICE="${REPO}/systemd/ods.service" ODS_DRY_RUN=1 \
            bash "${REPO}/install/ods.sh" > "${WORK}/$1.out" 2>&1
    fi
}

note "Szenario A: frischer LXC (Stub-Host, Fake-Root)"
rm -f "${STUB_STATE}/created"; : > "$STUB_LOG"
STUB_EXISTING=0 ODS_LOGIN_FILE="${WORK}/login.txt" run_as_fake_root a
rc=$?
[ "$rc" = "0" ] || { FAIL=$((FAIL+1)); echo "  ✗ Installer-Exit $rc"; tail -n 40 "${WORK}/a.out"; }
assert_contains "$STUB_LOG" "pvesh get /cluster/nextid" "nächste freie ID ermittelt"
assert_contains "$STUB_LOG" "pct create 999" "CT mit ID 999 angelegt"
assert_contains "$STUB_LOG" "debian-12-standard" "Debian-12-Template gewählt (ODS-qualifiziert)"
assert_contains "$STUB_LOG" "--hostname ods" "Hostname 'ods'"
assert_contains "$STUB_LOG" "--onboot 1" "CT startet automatisch (onboot)"
assert_contains "$STUB_LOG" "--unprivileged 1" "unprivilegiert"
assert_contains "$STUB_LOG" "nesting=1,keyctl=1" "Docker-Nesting aktiviert"
assert_contains "$STUB_LOG" "local-lvm:32" "Storage local-lvm (Thin-Pool) gewählt"
assert_contains "$STUB_LOG" "pct push 999" "Setup-Skript in CT gepusht"
assert_contains "$STUB_LOG" "pct exec 999" "Installation im CT ausgeführt"
assert_contains "${WORK}/a.out" "http://10.0.0.5:3011" "finale Dashboard-URL = Remote/Login-Port 3011 (3001 ist loopback im Gast)"
assert_contains "${WORK}/a.out" "DASHBOARD-PASSWORT VERGEBEN" "Login-Box mit Passwort-vergeben-Hinweis am Ende"
assert_contains "${WORK}/a.out" "http://10.0.0.5:3011/#ods-login=TESTTOKEN123" "frischer Login-Link prominent in der Ausgabe"
assert_contains "${WORK}/login.txt" "TESTTOKEN123" "Login-Link in Datei gespeichert (ODS_LOGIN_FILE)"
# generiertes ct-setup ohne Token-Reste?
if [ -f /tmp/ods-ct-setup.sh ]; then
    assert_absent /tmp/ods-ct-setup.sh "@@" "ct-setup: alle @@TOKENS@@ ersetzt"
    assert_contains /tmp/ods-ct-setup.sh 'MODE="cpu"' "ct-setup: Modus cpu eingesetzt"
    assert_contains /tmp/ods-ct-setup.sh '84dd3f16' "ct-setup: gepinnter Upstream-Ref eingesetzt"
fi

note "Szenario B: Update-Lauf auf bestehenden CT 'ods'"
: > "$STUB_LOG"; touch "${STUB_STATE}/created"
STUB_EXISTING=1 run_as_fake_root b
rc=$?
[ "$rc" = "0" ] || { FAIL=$((FAIL+1)); echo "  ✗ Installer-Exit $rc"; tail -n 40 "${WORK}/b.out"; }
assert_contains "${WORK}/b.out" "Update-Modus" "bestehender CT erkannt (Update-Modus)"
assert_absent "$STUB_LOG" "pct create" "kein zweiter CT angelegt"

note "Szenario C: VM-Dry-Run (kein Host nötig)"
printf 'ssh-ed25519 AAAA mock\n' > "${WORK}/id.pub"
env HOME="$WORK" SSH_PUBKEY="${WORK}/id.pub" ODS_DRY_RUN=1 ODS_YES=1 \
    bash "${REPO}/vm/ods-vm.sh" > "${WORK}/c.out" 2>&1
rc=$?
[ "$rc" = "0" ] || { FAIL=$((FAIL+1)); echo "  ✗ VM-Script-Exit $rc"; tail -n 40 "${WORK}/c.out"; }
assert_contains "${WORK}/c.out" "[dry-run] qm create 999" "VM mit nächster freier ID (dry)"
assert_contains "${WORK}/c.out" "--name ODS" "VM-Name 'ODS'"
assert_contains "${WORK}/c.out" "--agent enabled=1" "Guest-Agent aktiviert (sonst liefert qm agent keine IP)"
assert_contains "${WORK}/c.out" "[dry-run] qm set 999 --pci0 0000:01:00.0" "GPU-Passthrough als Schritt gezeigt"
assert_contains "${WORK}/c.out" "local-lvm" "VM-Storage local-lvm"
if [ -f /tmp/ods-vm-user.yaml ]; then
    assert_absent /tmp/ods-vm-user.yaml "@@" "Cloud-Init-YAML: alle @@TOKENS@@ ersetzt"
    assert_contains /tmp/ods-vm-user.yaml 'ODS_MODE="cpu"' "Cloud-Init: Modus eingesetzt"
    assert_contains /tmp/ods-vm-user.yaml 'ssh-ed25519 AAAA mock' "Cloud-Init: SSH-Key in users:-Sektion eingebettet"
fi

note "Szenario D: gespeicherte Konfiguration + Feature-Flags (Wizard-Ergebnis)"
cat > "${WORK}/ods.conf" <<'CONF'
ODS_MODE=cpu
ODS_TIER=0
CORES=2
DISK_GB=20
ODS_VOICE=1
ODS_RAG=1
CONF
rm -f "${STUB_STATE}/created"; : > "$STUB_LOG"
STUB_EXISTING=0 ODS_CONFIG_FILE="${WORK}/ods.conf" run_as_fake_root d
rc=$?
[ "$rc" = "0" ] || { FAIL=$((FAIL+1)); echo "  ✗ Installer-Exit $rc"; tail -n 40 "${WORK}/d.out"; }
assert_contains "${WORK}/d.out" "Gespeicherte Konfiguration geladen" "Config-Datei erkannt (ohne TTY wird sie direkt geladen)"
assert_contains "$STUB_LOG" "--cores 2" "CORES=2 aus Config übernommen"
assert_contains "$STUB_LOG" "local-lvm:20" "DISK_GB=20 aus Config übernommen"
if [ -f /tmp/ods-ct-setup.sh ]; then
    assert_contains /tmp/ods-ct-setup.sh 'TIER="0"' "Tier=0 aus Config eingesetzt"
    assert_contains /tmp/ods-ct-setup.sh '--voice --no-workflows --rag' "Feature-Flags aus Config (Voice+RAG an, Rest aus)"
fi

note "Ergebnis: ${PASS} bestanden, ${FAIL} fehlgeschlagen (Workdir: ${WORK})"
[ "$FAIL" = "0" ]
