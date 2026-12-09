# ODS – Proxmox Installer (LXC + VM)

Installiert [ODS (Osmantic Deployment System)](https://github.com/Osmantic/ODS) –
einen privaten, lokalen KI-Stack (llama.cpp-Inferenz, Dashboard, Open WebUI,
optionale Erweiterungen wie n8n, RAG, Voice) – als **LXC-Container** oder als
**VM mit GPU-Passthrough** auf Proxmox VE, im Stil der
[Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE).

Dieses Repo enthält **keine eigene App** – es installiert den gepinnten
Upstream-Stand von ODS (dessen Dashboard/Open WebUI sind die Weboberflächen)
per Docker Compose im Container bzw. in der VM.

## Welcher Modus?

| | LXC (`install/ods.sh`) | VM (`vm/ods-vm.sh`) |
|---|---|---|
| **Einzeiler-Script** | `install/ods.sh` | `vm/ods-vm.sh` |
| **Geeignet für** | CPU-Betrieb (kleine Modelle), Cloud-Modus (API-Keys), Testlauf | Lokale GPU-Inferenz (NVIDIA CUDA / AMD Vulkan) |
| **GPU** | keine (Durchreichung ins LXC ist fragil – bewusst nicht unterstützt) | PCI-Passthrough, geführter Schritt im Script |
| **Standard-Ressourcen** | 4 vCPU / 8 GB RAM / 32 GB Disk | adaptiv nach Host (bis 8 vCPU / 16 GB / 80 GB; auf 4-CPU-/8-GB-Maschinen z. B. 4 vCPU / 4 GB / Tier 0) |
| **Container-/VM-Name** | `ods` | `ODS` |
| **IDs** | nächste freie CT-ID (Cluster-weit) | nächste freie VM-ID (Cluster-weit) |

Für alles mit GPU (über 2B/9B-CPU-Modellen) die VM nehmen. Für „mal eben
ausprobieren“ reicht der LXC.

## Installation (Einzeiler auf dem Proxmox-Host, root)

### LXC (CPU / Cloud)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OsmanticServer/main/install/ods.sh)"
```

### VM (GPU)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OsmanticServer/main/vm/ods-vm.sh)"
```

Beide Scripts:

1. nehmen die **nächste freie ID** (`pvesh get /cluster/nextid`; überschreibbar mit `CTID=`/`VMID=`),
2. wählen das **rootfs-Storage automatisch**: bevorzugt den Thin-Pool `local-lvm`,
   sonst `local` (nie ohne Prüfung auf die Host-Root-Platte),
3. legen den Container/die VM mit passendem Namen an (`onboot: 1`),
4. installieren **alle Abhängigkeiten und ODS selbst** im Gast (gepinnter Upstream-Commit, s. u.),
5. sind **idempotent** (`set -euo pipefail`, erneuter Lauf = Update; vorhandene
   CT-Ressourcen werden bei Bedarf angehoben, ODS erhält Modellwahl + `.env`),
6. verifizieren selbst: Dienst aktiv + HTTP-Check auf die Weboberfläche,
7. geben die fertige URL mit Gast-IP aus.

**Dauer:** LXC ~15–40 min (Docker-Images + Modelldownload), VM zusätzlich
Image-Download (~1 GB) und Cloud-Init-Erststart.

### Erwartete Ausgabe (Ende, LXC)

```
───────────────────────────────────────────────────────────
✔ ODS installiert
  CT-ID      : 206 (ods)
  IP         : 192.168.178.141
  Dashboard  : http://192.168.178.141:3011  (Login nötig; lokal im CT: Port 3001 loopback)
  Open WebUI : http://192.168.178.141:3000
  Upstream   : https://github.com/Osmantic/ODS @ 84dd3f16…
  Modus      : cpu (lokal, keine Cloud – außer Modus cloud)
  Features   : --no-voice --no-workflows --no-rag --no-comfyui --no-hermes --no-opencode
  Konfig     : /root/.ods-proxmox.conf (Wizard-Werte; löschen = zurück zu Defaults)
  CT-Log     : pct exec 206 -- tail -f /var/log/ods-install.log
  Host-Log   : /var/log/ods-install.log

  Dashboard-Login: pct exec 206 -- runuser -u ods -- ods dashboard-login
  Status         : pct exec 206 -- runuser -u ods -- ods status
  Update         : Einzeiler erneut ausführen
  Deinstallation : ODS_UNINSTALL=1 bash -c "$(wget -qLO - …/install/ods.sh)"
───────────────────────────────────────────────────────────
```

Danach im Browser öffnen: **Dashboard** `http://<IP>:3011` zur Verwaltung
(Port `3001` bindet ODS nur loopback *im* Gast — von außen ist es der
Remote-/Login-Port `3011`), **Open WebUI** `http://<IP>:3000` zum Chatten.

**Passwort:** Es gibt kein vorgegebenes Dashboard-Passwort. Der Installer
gibt am aller Ende einen frischen **Login-Link** aus (10 Minuten gültig,
einmalig nutzbar) und speichert ihn zusätzlich in
`/root/ods-dashboard-login.txt` bzw. `/root/ods-vm-dashboard-login.txt`.
Link im Browser öffnen → dort das eigene Passwort wählen. Abgelaufen?
Jederzeit neu erzeugen mit `ods dashboard-login` im Gast.

## Einrichtung (Wizard) & gespeicherte Konfiguration

Beim ersten Start auf einem interaktiven Terminal fragt das Script einmalig
alles ab (`Enter` = Wert in `[Klammern]` übernehmen):

- **Modus** (`cpu` lokal / `cloud`), **Tier** (Modellgröße)
- **Ressourcen:** vCPUs, RAM, Disk (+ Swap im LXC)
- **Storage** (aktive Storages nummeriert zur Auswahl, `0`/leer = Auto:
  `local-lvm` bevorzugt), **Bridge**, Hostname bzw. VM-Name/User
- **Ports:** Dashboard-Remote (3011) und Open WebUI (3000)
- **ODS-Features:** Voice, Workflows (n8n), RAG, ComfyUI, Hermes, OpenCode
  (Standard aus = schlanker Core-Stack; später per `ods enable …` zubuchbar)
- nur VM: **GPU-Passthrough** (`auto`/`none`/PCI-ID), **SSH-Key-Pfad**, ODS-Ref

Danach fragt es, ob die Auswahl als Standard gespeichert werden soll.
Gespeichert wird nach `/root/.ods-proxmox.conf` (LXC) bzw.
`/root/.ods-proxmox-vm.conf` (VM), Rechte `600`. **Jeder weitere Lauf lädt
diese Datei automatisch** und fragt nur noch: `Enter` = gespeicherte Werte
übernehmen, `b` = Wizard erneut durchlaufen und dabei Rettungsstand ändern.

Regeln im Detail:

- **Env-Variablen schlagen die Datei** (z. B. `RAM_MB=16384 bash -c …`
  überschreibt für diesen einen Lauf den gespeicherten Wert).
- Wizard aus: `ODS_INTERACTIVE=0`, `ODS_YES=1` oder kein TTY
  (Cron/CI/Pipe) → es gelten gespeicherte Werte bzw. die Defaults.
- Zurück zu den Defaults: Konfigurationsdatei löschen
  (`rm /root/.ods-proxmox.conf`).
- Eigener Ablageort: `ODS_CONFIG_FILE=/pfad/datei` vor dem Einzeiler.
- Im `ODS_DRY_RUN=1` fragt der Wizard nur bei TTY und **schreibt nichts**.

## Variablen (als Env-Prefix vor dem Einzeiler)

Beide Scripts (VM-Script nur mit `VMID` statt `CTID`):

| Variable | Default | Bedeutung |
|---|---|---|
| `CTID` / `VMID` | nächste freie ID | Container-/VM-ID |
| `CORES` | `4` (LXC) / auto (VM: min(Host-CPUs, 8)) | vCPUs |
| `RAM_MB` | `8192` (LXC) / auto (VM: nach Host-RAM, ≥24 GB→16384, ≥12 GB→8192, sonst 4096) | RAM in MB. Nur VM: Werte über Host-Maximum werden mit Warnung geklemmt (`ODS_ALLOW_OVERCOMMIT=1` schaltet das ab); bei ≤4 GB VM-RAM wird automatisch `ODS_TIER=0` gewählt |
| `DISK_GB` | `32` (LXC) / `80` (VM) | rootfs/Disk in GB |
| `STORAGE` | auto | Storage-ID; auto bevorzugt `local-lvm`, sonst `local` |
| `BRIDGE` | `vmbr0` | Netzwerk-Bridge (DHCP) |
| `PORT` | `3001` | ODS-Dashboard lokal im Gast (loopback, nur interne Prüfung) |
| `REMOTE_PORT` | `3011` | ODS-Dashboard Remote/Login — die LAN-erreichbare URL |
| `WEBUI_PORT` | `3000` | Open WebUI-Port |
| `ODS_MODE` | `cpu` | `cpu` = lokal ohne GPU · `cloud` = LiteLLM + Provider-API-Keys (Keys danach in der VM/CT-`.env` eintragen) |
| `ODS_TIER` | auto | Modell-Tier: `0`=2B (minimal), `1`=9B … `4`. Im LXC nur `0`/`1` sinnvoll; in der VM erkennt ODS die GPU selbst |
| `ODS_REF` | gepinnter Commit | Upstream-Ref (SHA/Tag/Branch). **Nicht** blind `main` oder den historischen Tag `v3.0.0` verwenden (GHSA-vqpg-pvjj-4cmq, unsignierter Dev-Stand) – vor Ref-Wechsel [Advisories](https://github.com/Osmantic/ODS/security/advisories) prüfen |
| `ODS_DRY_RUN=1` | – | nur anzeigen, nichts ausführen (generierte Setup-Dateien landen in `/tmp/` zur Einsicht) |
| `ODS_DEBUG=1` | – | `bash -x`-Durchlauf |
| `ODS_YES=1` | – | Bestätigungs-Prompts (GPU-Passthrough, Deinstall) überspringen |
| `GPU_PASSTHROUGH` | `auto` | nur VM: `auto` (erstes Anzeige-Gerät, mit Rückfrage) \| `none` \| konkrete PCI-ID, z. B. `0000:01:00.0` |
| `SSH_PUBKEY` | `~/.ssh/id_ed25519.pub` | nur VM: Cloud-Init-Login-Key |
| `HN` / `VM_NAME` | `ods` / `ODS` | Hostname des CT bzw. Name der VM (wird vom Wizard gespeichert; Update findet CT/VM darüber wieder) |
| `ODS_VOICE` / `ODS_WORKFLOWS` / `ODS_RAG` / `ODS_COMFYUI` / `ODS_HERMES` / `ODS_OPENCODE` | `0` | ODS-Features beim Installieren aktivieren (`1`/`0`); Standard aus = Core-Stack |
| `ODS_INTERACTIVE` | `1` | `0` = Wizard überspringen (gespeicherte Config/Defaults gelten) |
| `ODS_CONFIG_FILE` | `/root/.ods-proxmox.conf` bzw. `…-vm.conf` | Ablageort der gespeicherten Wizard-Konfiguration |

Beispiele:

```bash
# Minimal-Profil (LXC, kleines 2B-Modell, schnell zum Ausprobieren):
ODS_TIER=0 RAM_MB=4096 DISK_GB=20 bash -c "$(wget -qLO - https://…/install/ods.sh)"

# Cloud-Modus im LXC (ODS rechnet über API-Keys, keine lokale Inference):
ODS_MODE=cloud bash -c "$(wget -qLO - https://…/install/ods.sh)"
```

Bei jedem Tier gilt zusätzlich das Minimum aus dem ODS-Hardware-Guide
(Tier 0: 4 GB/15 GB · Tier 1: 16 GB/30 GB empfohlen · Tier 3: 48 GB/80 GB · Tier 4: 64 GB/150 GB).

## Update

Einfach den Einzeiler erneut ausführen. Er findet den bestehenden CT/VM am
Hostnamen, Checkout und ODS-Installer laufen idempotent darüber (Modellwahl
und Konfiguration bleiben erhalten).

Upstream-Update (= neuer gepinnter Stand): `ODS_REF=<neue-sha>` vor dem
Einzeiler setzen. Container-interne Image-Aktualisierung macht
`ods update` im Gast selbst.

## Deinstallation

```bash
# LXC komplett löschen (CT + alle Daten: Chats, Modelle, .env – Rückfrage, mit ODS_YES=1 ohne):
ODS_UNINSTALL=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OsmanticServer/main/install/ods.sh)"

# VM komplett löschen:
ODS_UNINSTALL=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OsmanticServer/main/vm/ods-vm.sh)"
```

Wer nur den ODS-Stack (nicht den CT) entfernen will: im Gast
`cd ~/ods && ./ods-uninstall.sh --force` (Upstream-Uninstaller).

## Betrieb im Gast

Reboot-sicher doppelt abgesichert: `onboot: 1` am CT/VM, `systemctl enable`
für `docker.service` und die Wrapper-Unit `ods.service`
(`Restart`-Verhalten über die Compose-Policy `restart: unless-stopped`),
`After=network-online.target` in der Unit. Der CT startet aus `firewall=0`
heraus – wer die PVE-Firewall nutzen will, aktiviert sie in der CT-Konfig
und gibt die Ports `3000`/`3011` frei.

Nützliche Befehle (LXC; in der VM ohne `pct exec … -- runuser …` als User `ods`):

```bash
pct exec <CTID> -- runuser -u ods -- ods status
pct exec <CTID> -- runuser -u ods -- ods logs llm
pct exec <CTID> -- runuser -u ods -- ods dashboard-login
pct exec <CTID> -- tail -f /var/log/ods-install.log
```

## GPU-Passthrough (nur VM)

Der VM-Einzeiler erkennt die Anzeige-Geräte (`lspci`) und bietet das erste
per PCI-Passthrough an – **nachdem** du den Host einmalig vorbereitet hast
(das macht aus Sicherheitsgründen kein Script automatisch):

1. IOMMU im BIOS/UEFI aktivieren (VT-d bzw. AMD-Vi).
2. Kernel-Parameter setzen (`intel_iommu=on` bzw. `amd_iommu=on`) und Host neu booten.
3. GPU-Treiber am Host an `vfio-pci` binden (Host-GPU wird dann nicht mehr vom Host genutzt!
   Bei Desktop-/NUC-Hosts mit nur einer GPU: iGPU des Hosts weiterverwenden oder eine
   zweite GPU nur für die VM dedizieren).
4. Prüfen: `lspci -nnk | grep -A3 -i vga` → „Kernel driver in use: vfio-pci“.
5. VM-Einzeiler ausführen (Schritt 5/6 bestätigt die PCI-ID) – oder später jederzeit:
   `qm stop <VMID> && qm set <VMID> --pci0 0000:01:00.0 && qm start <VMID>`

In der VM installiert/installiert der ODS-Installer dann den passenden
Treiberpfad selbst (NVIDIA: Treiber 570+ im Gast; AMD: `/dev/dri` Vulkan).
Der Installer erkennt die GPU beim Erststart und wählt Tier/Modell danach.

## Sicherheitshinweise

- Der ODS-Installer verweigert root → im Gast läuft er als User `ods` mit
  **Passwordless-Sudo**. Das ist absichtlich und nur für diesen dedizierten,
  unprivilegierten CT / diese VM gedacht. Wer das nicht will: VM statt LXC
  und sudo im Gast nachträglich auf Passwort zurückstellen (Helper im CT:
  `visudo -f /etc/sudoers.d/ods`).
- Der One-Liner lädt Code von `raw.githubusercontent.com` (dieses Repo) und
  klont ODS auf einen **gepinnten Commit**. `main` von ODS ist ein
  unsignierter Entwicklungsstand — `ODS_REF` bewusst pinnen und die
  [Security Advisories](https://github.com/Osmantic/ODS/security/advisories) prüfen.
- Die Dashboard-Login-Link-Datei (`/root/ods-dashboard-login.txt` bzw. VM-Pendant)
  enthält einen gültigen Einmal-Link — wie ein Passwort behandeln (Rechte `600`).
- Dienste binden per `--lan` an `0.0.0.0` (im eigenen LAN gewollt); das
  Dashboard-Hauptport `3001` bleibt loopback im Gast, der LAN-Zugriff läuft
  über den Login-Port `3011`.
- ODS selbst meldet upstreams „keine Telemetrie“; Websuche/Cloud-Modelle
  senden nur dann Daten an externe Dienste, wenn du sie aktivierst.

## Debugging

Bei Fehlern geben beide Scripts die **komplette Fehlerkette** aus
(Befehl, Zeile, Exit-Code, letzte Log-Zeilen) und verlinken auf die Logs:

```bash
cat /var/log/ods-install.log                                   # Host-Log (LXC)
pct exec <CTID> -- tail -n 200 /var/log/ods-install.log        # CT-Log
journalctl -u ods.service -u docker.service --no-pager -n 100  # im Gast
ODS_DEBUG=1 bash -c "$(wget -qLO - …)"                          # Voller bash -x-Durchlauf
ODS_DRY_RUN=1 bash -c "$(wget -qLO - …)"                        # Vorschau ohne Ausführung
```

## Repo-Struktur

```
install/ods.sh        Host-Einzeiler: erstellt den LXC, ruft ct-setup.sh auf
install/ct-setup.sh   In-Container-Setup (User, Checkout, ODS-Installer, Unit, Verifikation)
systemd/ods.service   Reboot-Wrapper-Unit (wird in den Gast gepusht)
vm/ods-vm.sh          Host-Einzeiler: erstellt die Ubuntu-VM inkl. Cloud-Init + GPU-Schritt
tests/mock-test.sh    Offline-Test mit pct/qm-Stubs (kein echter Host nötig)
```

## Lizenz

Installer-Code: MIT. ODS selbst steht unter Apache-2.0 (Portal-Runtime:
ODS-only-Lizenz) – es gelten die Bedingungen des Upstream-Repos
(<https://github.com/Osmantic/ODS>); Modellgewichte haben eigene Lizenzen.
