#!/usr/bin/env bash
# =============================================================================
#  openrouteservice – Proxmox VE One-Liner Installer (Community-Scripts-Stil)
#  Repo:     https://github.com/HatchetMan111/openrouteservice-Proxmox
#  Upstream: https://github.com/GIScience/openrouteservice (GPL-3.0)
#  Zweck:    Erstellt einen Debian-13-LXC (unprivileged), installiert Temurin
#            JRE 25 + ors.jar aus dem offiziellen GitHub-Release, legt eine
#            Routing-Konfiguration an und betreibt openrouteservice als
#            systemd-Service. Verifiziert /ors/v2/health + eine Beispielroute.
#  Aufruf (auf dem Proxmox-Host, als root):
#      bash openrouteservice.sh [Optionen]
#  Nicht-interaktiv (Automation):
#      CTID=150 CPU=2 RAM=2048 DISK=8 UNPRIV=1 BRIDGE=vmbr0 \
#      bash openrouteservice.sh --non-interactive
# =============================================================================
set -Eeuo pipefail

# ── App-spezifische Konstanten ───────────────────────────────────────────────
APP_NAME="openrouteservice"
APP_SLUG="openrouteservice"
APP_PORT="${APP_PORT:-8080}"            # API-/Swagger-Port im CT
UPSTREAM_OWNER="GIScience"
UPSTREAM_REPO="openrouteservice"
UPSTREAM_RELEASES="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases"
DEFAULT_ORS_VERSION="v10.2.0"          # Fallback, falls Release-Abfrage scheitert
ORS_VERSION="${ORS_VERSION:-}"          # leer = neuestes GitHub-Release
JAVA_MAJOR="${JAVA_MAJOR:-25}"          # von ORS 10.2.x benötigt (pom.xml)
JVM_XMS="${JVM_XMS:-256m}"
JVM_XMX="${JVM_XMX:-}"                  # leer = 55 % CT-RAM, auf 128m gerundet
OSM_PBF_URL="${OSM_PBF_URL:-}"          # optional: eigener OSM-Extrakt (.osm.pbf)
INSTALL_DIR="/opt/openrouteservice"
SERVICE_NAME="openrouteservice"
SERVICE_USER="ors"
HEALTH_PATH="/ors/v2/health"
SWAGGER_PATH="/ors/swagger-ui/index.html"
REPO_BRANCH="main"
REPO_RAW_URL="https://raw.githubusercontent.com/HatchetMan111/openrouteservice-Proxmox/${REPO_BRANCH}"
LOG_FILE="/tmp/${APP_SLUG}-install.log"

# ── Defaults (per Umgebungsvariable überschreibbar) ──────────────────────────
DEFAULT_CPU=2
DEFAULT_RAM=2048
DEFAULT_DISK=8
DEFAULT_BRIDGE="vmbr0"
DEFAULT_OS="debian"
DEFAULT_OS_VERSION="13"

# ── Zustand ──────────────────────────────────────────────────────────────────
CTID="${CTID:-}"
CPU="${CPU:-$DEFAULT_CPU}"
RAM="${RAM:-$DEFAULT_RAM}"
DISK="${DISK:-$DEFAULT_DISK}"
UNPRIV="${UNPRIV:-1}"
BRIDGE="${BRIDGE:-$DEFAULT_BRIDGE}"
STATIC_IP="${STATIC_IP:-}"              # z. B. 192.168.1.50/24, leer = DHCP
GATEWAY="${GATEWAY:-}"                  # z. B. 192.168.1.1
CT_PASSWORD="${CT_PASSWORD:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_VOLID=""
CT_IP=""
ORS_TAG=""
PBF_IS_DEFAULT=0
NON_INTERACTIVE=0
ASSUME_YES=0
ACTION="install"
CURRENT_STAGE="Initialisierung"

# ── Ausgabe ──────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*"; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }

# Vollständige Fehlerkette inkl. Service-/Journal-Diagnose statt nur der letzten Zeile.
on_error() {
  local exit_code=$1 line=$2 cmd=$3
  trap - ERR
  set +e
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CTID:-<noch nicht gesetzt>}"
    printf '================================================\n'
  } >&2
  if [[ -n "${CTID:-}" ]] && command -v pct >/dev/null 2>&1 && pct status "$CTID" &>/dev/null; then
    {
      printf -- '---- systemctl status %s ----\n' "$SERVICE_NAME"
      pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 20
      printf -- '---- journalctl -u %s -n 80 ----\n' "$SERVICE_NAME"
      pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n 80 --no-pager 2>&1 | tail -n 80
      printf -- '---- %s/logs/ors.log (letzte 40 Zeilen) ----\n' "$INSTALL_DIR"
      pct exec "$CTID" -- tail -n 40 "$INSTALL_DIR/logs/ors.log" 2>&1
    } >&2
  fi
  printf 'Tipp: für den vollständigen Bash-Trace (set -x) erneut mit --debug starten.\n' >&2
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE

  bash $0 [Optionen]

Optionen:
  --update            Neuestes openrouteservice-Release in bestehenden CT einspielen
  --status            Status, IP und Health der bestehenden Installation anzeigen
  --uninstall         Bestehenden ${APP_NAME}-CT löschen (braucht --yes)
  --yes, -y           Rückfrage bei --uninstall überspringen
  --id <VMID>         Bestehenden Container explizit adressieren
  --debug, -x         Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive   Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  -h, --help          Diese Hilfe

Umgebungsvariablen:
  CTID CPU RAM DISK UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE CT_PASSWORD
  APP_PORT ORS_VERSION JAVA_MAJOR JVM_XMS JVM_XMX OSM_PBF_URL

Beispiele:
  bash $0
  CTID=150 CPU=2 RAM=4096 DISK=12 bash $0 --non-interactive
  bash $0 --update --id 150
  bash $0 --status
  bash $0 --uninstall --yes --id 150
EOF
}

# ── Argumente ────────────────────────────────────────────────────────────────
# `bash -c "$(wget …)" --id 150` setzt $0 auf "--id" (und $1 auf "150") –
# `bash -c "$(wget …)" -- --update` setzt $0 auf "--" und $1 auf "--update".
# Copy-Paste kann ein überzähliges Anführungszeichen hinterlassen.
parse_args() {
  local -a args=("$@")
  if [[ "$0" == -* && "$0" != "--" ]]; then
    args=("$0" "${args[@]}")
  fi
  local i=0 arg
  while ((i < ${#args[@]})); do
    arg="${args[$i]}"
    case "$arg" in
      ""|"--"|"\""|"'")  ;;
      --update)          ACTION="update" ;;
      --status)          ACTION="status" ;;
      --uninstall)       ACTION="uninstall" ;;
      --yes|-y)          ASSUME_YES=1 ;;
      --id)
        ((i + 1 < ${#args[@]})) || { msg_err "--id braucht eine Container-ID."; exit 1; }
        i=$((i + 1)); CTID="${args[$i]}" ;;
      --id=*)            CTID="${arg#*=}" ;;
      --debug|-x)        set -x ;;
      --non-interactive) NON_INTERACTIVE=1 ;;
      -h|--help)         usage; exit 0 ;;
      *)                 msg_err "Unbekannte Option: $arg"; usage; exit 1 ;;
    esac
    i=$((i + 1))
  done
}
parse_args "$@"

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || {
    msg_err "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
    exit 1
  }
  command -v pct >/dev/null || {
    msg_err "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
    exit 1
  }
}

# ── Interaktion ──────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if ((NON_INTERACTIVE)); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer
  else
    read -erp "${prompt}: " answer
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer=""
  if ((NON_INTERACTIVE)); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Container-Helfer ─────────────────────────────────────────────────────────
next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    ((id++))
  done
  printf '%s\n' "$id"
}

validate_ctid() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || { msg_err "CTID muss numerisch sein (ist: ${id:-leer})."; return 1; }
  ((id >= 100 && id <= 999999999)) || {
    msg_err "CTID muss zwischen 100 und 999999999 liegen."
    return 1
  }
  if pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; then
    msg_err "ID $id ist bereits belegt (CT oder VM)."
    return 1
  fi
  return 0
}

ct_running() {
  local st
  st=$(pct status "$1" 2>/dev/null) || return 1
  [[ "$st" == *running* ]]
}

ct_hostname() {
  pct config "$1" 2>/dev/null | awk -F': *' '/^hostname:/ {print $2; exit}' | tr -d '\r' || true
}

require_ours_ct() {
  local hn
  hn=$(ct_hostname "$CTID")
  if [[ "$hn" != "$APP_SLUG" ]]; then
    msg_err "CT ${CTID} gehört nicht zu ${APP_NAME} (Hostname: ${hn:-unbekannt}, erwartet: ${APP_SLUG})."
    exit 1
  fi
}

find_existing_ct() {
  local id
  while read -r id; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    if [[ "$(ct_hostname "$id")" == "$APP_SLUG" ]]; then
      printf '%s\n' "$id"
      return 0
    fi
  done < <(pct list 2>/dev/null | awk 'NR>1 {print $1}' | sort -n)
  return 1
}

installed_port() {
  local p=""
  if pct status "$CTID" &>/dev/null && ct_running "$CTID"; then
    p=$(pct exec "$CTID" -- cat "$INSTALL_DIR/PORT" 2>/dev/null | tr -d '\r\n' || true)
  fi
  [[ "$p" =~ ^[0-9]+$ ]] || p="$APP_PORT"
  printf '%s\n' "$p"
}

# ── Validierung ──────────────────────────────────────────────────────────────
validate_settings() {
  [[ "$CPU" =~ ^[0-9]+$ ]] && ((CPU >= 1 && CPU <= 64)) || {
    msg_err "CPU muss zwischen 1 und 64 liegen (ist: ${CPU})."; exit 1; }
  [[ "$RAM" =~ ^[0-9]+$ ]] && ((RAM >= 2048 && RAM <= 1048576)) || {
    msg_err "RAM muss zwischen 2048 und 1048576 MB liegen (ist: ${RAM})."; exit 1; }
  [[ "$DISK" =~ ^[0-9]+$ ]] && ((DISK >= 4 && DISK <= 4096)) || {
    msg_err "DISK muss zwischen 4 und 4096 GB liegen (ist: ${DISK})."; exit 1; }
  [[ "$APP_PORT" =~ ^[0-9]+$ ]] && ((APP_PORT >= 1024 && APP_PORT <= 65535)) || {
    msg_err "APP_PORT muss zwischen 1024 und 65535 liegen (ist: ${APP_PORT})."; exit 1; }
  [[ "$UNPRIV" == "0" || "$UNPRIV" == "1" ]] || {
    msg_err "UNPRIV muss 0 oder 1 sein."; exit 1; }
  [[ -n "$BRIDGE" ]] || { msg_err "BRIDGE darf nicht leer sein."; exit 1; }
  [[ "$JAVA_MAJOR" =~ ^[0-9]+$ ]] || { msg_err "JAVA_MAJOR muss numerisch sein."; exit 1; }
  if [[ -n "$STATIC_IP" ]]; then
    [[ "$STATIC_IP" =~ ^[0-9.]+/[0-9]{1,2}$ ]] || {
      msg_err "STATIC_IP muss CIDR sein, z. B. 192.168.1.50/24."; exit 1; }
    [[ -n "$GATEWAY" ]] || {
      msg_err "STATIC_IP gesetzt, aber GATEWAY fehlt."; exit 1; }
  fi
  return 0
}

finalize_jvm_opts() {
  if [[ -z "$JVM_XMX" ]]; then
    local mb=$((RAM * 55 / 100))
    mb=$((mb / 128 * 128))
    ((mb < 512)) && mb=512
    JVM_XMX="${mb}m"
  fi
  [[ "$JVM_XMS" =~ ^[0-9]+[mMgG]?$ ]] || { msg_err "JVM_XMS ungültig: ${JVM_XMS}"; exit 1; }
  [[ "$JVM_XMX" =~ ^[0-9]+[mMgG]?$ ]] || { msg_err "JVM_XMX ungültig: ${JVM_XMX}"; exit 1; }
  msg_info "JVM-Heap: -Xms${JVM_XMS} -Xmx${JVM_XMX} (CT-RAM: ${RAM} MB)"
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ─────────────────────────
select_storage() {
  if [[ -n "$STORAGE" ]]; then
    pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' \
      | grep -qx "$STORAGE" || {
        msg_err "Storage '$STORAGE' existiert nicht oder unterstützt kein rootdir."
        exit 1
      }
    msg_warn "Storage '${STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
    return
  fi

  # pvesm status: Name Type Status Total Used Available %. PVE 9 druckt KiB
  # (Header enthält "KiB"), ältere Versionen Bytes – der Header verrät die Einheit.
  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4
      avail = $(NF-1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }')

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        ((fits)) && [[ -z "$thin_pick" ]] && { thin_pick="$name"; thin_pick_avail="$avail_gb"; }
        ;;
      dir|lvm)
        # Andere Storages brauchen mindestens die Disk-Größe frei.
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        ((fits)) && [[ -z "$other_pick" ]] && { other_pick="$name"; other_pick_avail="$avail_gb"; }
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleineres Disk wählen oder STORAGE explizit setzen."
    exit 1
  fi
}

# ── Template ─────────────────────────────────────────────────────────────────
select_template() {
  CURRENT_STAGE="Template"
  local arch tpl
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || true

  tpl=$(pveam available --section system 2>/dev/null \
    | awk -v p="^${DEFAULT_OS}-${DEFAULT_OS_VERSION}-standard_" -v a="_${arch}." \
        '$2 ~ p && index($2, a) > 0 {print $2}' \
    | sort -V | tail -n1)
  [[ -n "$tpl" ]] || {
    msg_err "Kein Template ${DEFAULT_OS}-${DEFAULT_OS_VERSION}-standard für Architektur ${arch} verfügbar."
    exit 1
  }

  if ! pveam list local 2>/dev/null | awk 'NR>1 {print $1}' | grep -qF "/${tpl}"; then
    msg_info "Lade Template ${tpl}"
    pveam download local "$tpl" >/dev/null 2>&1 || true
  fi

  TEMPLATE_VOLID=$(pveam list local 2>/dev/null | awk 'NR>1 {print $1}' \
    | grep -F "/${tpl}" | head -n1 || true)
  [[ -n "$TEMPLATE_VOLID" ]] || {
    msg_err "Template ${tpl} wurde nicht in 'local' gefunden."
    exit 1
  }
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

# ── Release-Version ──────────────────────────────────────────────────────────
resolve_ors_version() {
  local tag=""
  if [[ -n "$ORS_VERSION" ]]; then
    tag="$ORS_VERSION"
  else
    tag=$(curl -fsSIL --max-time 20 -o /dev/null -w '%{url_effective}' \
      "${UPSTREAM_RELEASES}/latest" 2>/dev/null \
      | sed -n 's#.*/tag/##p' | head -n1 || true)
    if [[ ! "$tag" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+ ]]; then
      msg_warn "Release-Tag nicht ermittelbar – nutze Fallback ${DEFAULT_ORS_VERSION}."
      tag="$DEFAULT_ORS_VERSION"
    fi
  fi
  [[ "$tag" =~ ^[0-9] ]] && tag="v${tag}"
  [[ "$tag" =~ ^v[0-9][A-Za-z0-9._-]*$ ]] || {
    msg_err "Ungültige ORS-Version: ${tag}"; exit 1; }
  printf '%s\n' "$tag"
}

# ── Container ────────────────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [[ -n "$STATIC_IP" ]]; then
    net+=",ip=${STATIC_IP}"
    [[ -n "$GATEWAY" ]] && net+=",gw=${GATEWAY}"
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CTID" "$TEMPLATE_VOLID"
    --hostname "$APP_SLUG"
    --cores "$CPU"
    --memory "$RAM"
    --swap "$RAM"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "${APP_NAME} - https://github.com/HatchetMan111/openrouteservice-Proxmox"
  )
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  msg_info "Erstelle Container ${CTID}: ${CPU} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}"
  pct create "${args[@]}"
  # onboot nach dem Anlegen explizit setzen und verifizieren (Autostart nach Host-Reboot).
  pct set "$CTID" --onboot 1 >/dev/null
  local ob
  ob=$(pct config "$CTID" 2>/dev/null | awk -F': *' '/^onboot:/ {print $2; exit}' || true)
  [[ "$ob" == "1" ]] || {
    msg_err "onboot konnte nicht auf 1 gesetzt werden (ist: ${ob:-leer})."
    exit 1
  }
  msg_ok "Container ${CTID} erstellt und gestartet (onboot: 1)"
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for ((i = 1; i <= 60; i++)); do
    ct_running "$CTID" && break
    sleep 1
  done
  ct_running "$CTID" || {
    msg_err "Container ${CTID} läuft nach 60 s nicht."
    exit 1
  }

  for ((i = 1; i <= 90; i++)); do
    CT_IP=$(pct exec "$CTID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 | tr -d '\r' || true)
    [[ -n "$CT_IP" ]] && break
    sleep 1
  done
  [[ -n "$CT_IP" ]] || {
    msg_err "Container ${CTID} hat keine IPv4-Adresse erhalten."
    pct exec "$CTID" -- ip addr || true
    exit 1
  }
  msg_ok "Container-IP: ${CT_IP}"
}

# ── App-Installation im Container ────────────────────────────────────────────
install_runtime() {
  CURRENT_STAGE="Laufzeit (APT + Java ${JAVA_MAJOR})"
  msg_info "Installiere Basis-Pakete + Temurin JRE ${JAVA_MAJOR} im Container"
  pct exec "$CTID" -- env DEBIAN_FRONTEND=noninteractive bash -s -- "$JAVA_MAJOR" <<'INNER'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
JAVA_MAJOR="$1"

# apt-Lock-Retry: bei parallelen apt-Läufen im frischen CT bis zu 5× warten.
ok=0
for attempt in 1 2 3 4 5; do
  if apt-get update -qq -o Acquire::Retries=3 \
    && apt-get install -y -qq --no-install-recommends -o Acquire::Retries=3 \
         ca-certificates curl tzdata; then
    ok=1
    break
  fi
  echo "apt-Versuch ${attempt} fehlgeschlagen (evtl. Lock) – warte 10 s" >&2
  sleep 10
done
[[ "$ok" -eq 1 ]] || { echo "apt-Installation nach 5 Versuchen fehlgeschlagen." >&2; exit 1; }
apt-get check >/dev/null
for pkg in ca-certificates curl tzdata; do
  dpkg -s "$pkg" >/dev/null 2>&1 || { echo "Paket ${pkg} fehlt nach apt-Installation." >&2; exit 1; }
done
timedatectl set-timezone Europe/Berlin >/dev/null 2>&1 || true

if ! /opt/java/bin/java -version 2>&1 | grep -qE "\"${JAVA_MAJOR}(\.|\")"; then
  arch=$(dpkg --print-architecture)
  case "$arch" in
    amd64) a=x64 ;;
    arm64) a=aarch64 ;;
    *) echo "Nicht unterstützte Architektur: $arch" >&2; exit 1 ;;
  esac
  tmp=$(mktemp -d /tmp/ors-jre.XXXXXX)
  trap 'rm -rf "$tmp"' EXIT
  echo "Lade Temurin JRE ${JAVA_MAJOR} (${a}) ..."
  curl -fsSL --retry 3 --retry-delay 2 -o "$tmp/jre.tar.gz" \
    "https://api.adoptium.net/v3/binary/latest/${JAVA_MAJOR}/ga/linux/${a}/jre/hotspot/normal/eclipse"
  rm -rf /opt/java
  mkdir -p /opt/java
  tar -xzf "$tmp/jre.tar.gz" -C /opt/java --strip-components=1
fi
ln -sf /opt/java/bin/java /usr/local/bin/java
/opt/java/bin/java -version 2>&1 | head -n 1
INNER
  msg_ok "Java ${JAVA_MAJOR} bereit"
}

install_app_files() {
  CURRENT_STAGE="App-Download"
  ORS_TAG=$(resolve_ors_version)
  local pbf_url
  if [[ -n "$OSM_PBF_URL" ]]; then
    pbf_url="$OSM_PBF_URL"
    PBF_IS_DEFAULT=0
    msg_info "Eigener OSM-Extrakt: ${OSM_PBF_URL}"
  else
    pbf_url="https://raw.githubusercontent.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/${ORS_TAG}/ors-api/src/test/files/heidelberg.test.pbf"
    PBF_IS_DEFAULT=1
  fi

  msg_info "Lade openrouteservice ${ORS_TAG} (ors.jar) + OSM-Daten in den Container"
  pct exec "$CTID" -- bash -s -- "$ORS_TAG" "$pbf_url" "$APP_PORT" <<'INNER'
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ORS_TAG="$1"; PBF_URL="$2"; APP_PORT="$3"
D=/opt/openrouteservice

install -d -m 755 "$D" "$D/config" "$D/files" "$D/graphs" "$D/elevation_cache" "$D/logs"

tmpj="$D/ors.jar.new"
curl -fsSL --retry 3 --retry-delay 2 -o "$tmpj" \
  "https://github.com/GIScience/openrouteservice/releases/download/${ORS_TAG}/ors.jar"
size=$(stat -c%s "$tmpj")
if [ "$size" -lt 20000000 ] || [ "$(head -c 2 "$tmpj")" != "PK" ]; then
  rm -f "$tmpj"
  echo "ors.jar ist ungültig (${size} Bytes) – Abbruch." >&2
  exit 1
fi
mv -f "$tmpj" "$D/ors.jar"

if [ ! -s "$D/files/data.osm.pbf" ]; then
  tmp_pbf="$D/files/data.osm.pbf.tmp"
  curl -fsSL --retry 3 --retry-delay 2 -o "$tmp_pbf" "$PBF_URL"
  if [ ! -s "$tmp_pbf" ] || [ "$(stat -c%s "$tmp_pbf")" -lt 1000 ]; then
    rm -f "$tmp_pbf"
    echo "OSM-PBF-Download fehlgeschlagen oder zu klein (${PBF_URL})." >&2
    exit 1
  fi
  mv -f "$tmp_pbf" "$D/files/data.osm.pbf"
fi

printf '%s\n' "$ORS_TAG" > "$D/VERSION"
printf '%s\n' "$APP_PORT" > "$D/PORT"
echo "ors.jar: ${size} Bytes, Version ${ORS_TAG}, PBF: $(stat -c%s "$D/files/data.osm.pbf") Bytes"
INNER

  if ! pct exec "$CTID" -- test -f "$INSTALL_DIR/config/ors-config.yml"; then
    CURRENT_STAGE="Konfiguration"
    msg_info "Schreibe ${INSTALL_DIR}/config/ors-config.yml (Port ${APP_PORT}, Profil driving-car)"
    # shellcheck disable=SC2029  # ${APP_PORT} soll auf dem Host expandiert werden
    pct exec "$CTID" -- tee "$INSTALL_DIR/config/ors-config.yml" >/dev/null <<YAML
# openrouteservice – Konfiguration (vom Installer erzeugt; --update überschreibt sie NICHT)
# Doku: https://giscience.github.io/openrouteservice/run-instance/configuration/
server:
  port: ${APP_PORT}
  error:
    whitelabel:
      enabled: false
  servlet:
    context-path: /ors
springdoc:
  swagger-ui:
    enabled: true
    path: /swagger-ui
    tryItOutEnabled: true
  api-docs:
    enabled: true
    path: /v2/api-docs
    version: OPENAPI_3_0
  packages-to-scan: org.heigit.ors
  pathsToMatch: /v2/**
logging:
  file:
    name: /opt/openrouteservice/logs/ors.log
  level:
    root: WARN
    org.heigit: INFO
ors:
  cors:
    allowed_origins: "*"
  endpoints:
    routing:
      enabled: true
  engine:
    init_threads: 1
    elevation:
      cache_path: /opt/openrouteservice/elevation_cache
    profile_default:
      graph_path: /opt/openrouteservice/graphs
      build:
        source_file: /opt/openrouteservice/files/data.osm.pbf
    profiles:
      driving-car:
        enabled: true
      # Weitere Profile (kosten RAM, Graph wird neu gebaut):
      # driving-hgv:
      #   enabled: true
      # cycling-regular:
      #   enabled: true
      # foot-walking:
      #   enabled: true
      # wheelchair:
      #   enabled: true
YAML
  else
    msg_info "Bestehende Konfiguration bleibt erhalten"
  fi
  msg_ok "openrouteservice ${ORS_TAG} heruntergeladen"
}

setup_permissions() {
  CURRENT_STAGE="Benutzer & Rechte"
  pct exec "$CTID" -- bash -s -- "$SERVICE_USER" "$INSTALL_DIR" <<'INNER'
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
USER_NAME="$1"; D="$2"
if ! id -u "$USER_NAME" >/dev/null 2>&1; then
  useradd --system --home-dir "$D" --no-create-home --shell /usr/sbin/nologin "$USER_NAME"
fi
chown -R "$USER_NAME:$USER_NAME" "$D"
chmod 750 "$D" "$D/config" "$D/files" "$D/graphs" "$D/elevation_cache" "$D/logs"
chmod 644 "$D/ors.jar" "$D/VERSION" "$D/PORT"
[ -f "$D/files/data.osm.pbf" ] && chmod 644 "$D/files/data.osm.pbf"
[ -f "$D/config/ors-config.yml" ] && chmod 640 "$D/config/ors-config.yml"
INNER
  msg_ok "Dienstbenutzer ${SERVICE_USER} und Rechte gesetzt"
}

setup_service() {
  CURRENT_STAGE="systemd-Service"
  local unit_tmp
  unit_tmp=$(mktemp)
  msg_info "Lade systemd-Unit ${REPO_RAW_URL}/deploy/${SERVICE_NAME}.service"
  if ! curl -fsSL --retry 3 --retry-delay 2 -o "$unit_tmp" "${REPO_RAW_URL}/deploy/${SERVICE_NAME}.service"; then
    rm -f "$unit_tmp"
    msg_err "systemd-Unit konnte nicht geladen werden."
    exit 1
  fi
  sed -e "s/__JVM_XMS__/${JVM_XMS}/g" -e "s/__JVM_XMX__/${JVM_XMX}/g" "$unit_tmp" \
    | pct exec "$CTID" -- tee "/etc/systemd/system/${SERVICE_NAME}.service" >/dev/null
  rm -f "$unit_tmp"

  pct exec "$CTID" -- systemctl daemon-reload
  pct exec "$CTID" -- systemctl enable "$SERVICE_NAME" >/dev/null
  msg_ok "Service ${SERVICE_NAME}.service aktiviert (Autostart)"
}

# ── Verifikation ─────────────────────────────────────────────────────────────
wait_ready() { # <port> <max_versuche>
  local port=$1 max=$2 i body code
  for ((i = 1; i <= max; i++)); do
    body=$(curl -sS --max-time 5 -w $'\n%{http_code}' "http://${CT_IP}:${port}${HEALTH_PATH}" 2>/dev/null || true)
    code="${body##*$'\n'}"
    body="${body%$'\n'*}"
    if [[ "$code" == "200" && "$body" == *'"ready"'* ]]; then
      return 0
    fi
    if ((i % 10 == 0)); then
      msg_info "  warte auf Graph-Build/Health ... (HTTP ${code:-000}, ${body:-keine Antwort})"
    fi
    sleep 3
  done
  return 1
}

show_diagnostics() {
  msg_info "---- Diagnose ----"
  pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 20 || true
  pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n 80 --no-pager 2>&1 || true
  pct exec "$CTID" -- tail -n 40 "$INSTALL_DIR/logs/ors.log" 2>&1 || true
}

verify() {
  CURRENT_STAGE="Verifikation"
  local ok=1 port code
  port=$(installed_port)

  if pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME"; then
    msg_ok "Service ${SERVICE_NAME} ist aktiv"
  else
    msg_err "Service ${SERVICE_NAME} ist NICHT aktiv"
    ok=0
  fi

  msg_info "Warte auf ${HEALTH_PATH} = ready (Graph-Build, bis zu 10 Minuten) ..."
  if wait_ready "$port" 200; then
    msg_ok "Health: GET http://${CT_IP}:${port}${HEALTH_PATH} -> 200 {\"status\":\"ready\"}"
  else
    msg_err "Health-Endpunkt antwortet nicht mit 'ready' (Port ${port})."
    ok=0
  fi

  if ((PBF_IS_DEFAULT)); then
    code=$(curl -s --max-time 20 -o /dev/null -w '%{http_code}' \
      "http://${CT_IP}:${port}/ors/v2/directions/driving-car?start=8.687872,49.420318&end=8.676581,49.418204" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
      msg_ok "Routing-Test (Heidelberg, driving-car): HTTP 200"
    else
      msg_err "Routing-Test schlug fehl (HTTP ${code:-000})."
      ok=0
    fi
  fi

  if ((!ok)); then
    show_diagnostics
    msg_err "Installation unvollständig – siehe Ausgabe oben."
    exit 1
  fi
}

summary() {
  local port ver storage_info verdict
  port=$(installed_port)
  ver=$(pct exec "$CTID" -- cat "$INSTALL_DIR/VERSION" 2>/dev/null | tr -d '\r\n' || true)
  [[ -n "$ver" ]] || ver="${ORS_TAG:-unbekannt}"
  if [[ "$ACTION" == "update" ]]; then verdict="aktualisiert"; else verdict="installiert"; fi
  printf '\n'
  msg_ok "${APP_NAME} wurde erfolgreich ${verdict} (Version ${ver})."
  printf '  Basis-URL  : %shttp://%s:%s/ors%s\n' "$GN" "$CT_IP" "$port" "$CL"
  printf '  Health     : http://%s:%s%s\n' "$CT_IP" "$port" "$HEALTH_PATH"
  printf '  Swagger-UI : http://%s:%s%s\n' "$CT_IP" "$port" "$SWAGGER_PATH"
  printf '  Hostname   : %s\n' "$APP_SLUG"
  printf '  CTID       : %s\n' "$CTID"
  [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(pct config "$CTID" 2>/dev/null | awk -F': *' '/^password:/ {print $2; exit}' || true)
  storage_info="${STORAGE:-}"
  if [[ -z "$storage_info" ]]; then
    storage_info=$(pct config "$CTID" 2>/dev/null \
      | awk -F': ' '/^rootfs/ {split($2, a, ":"); print a[1]; exit}' || true)
  fi
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s GB Disk' "$CPU" "$RAM" "$DISK"
  [[ -n "$storage_info" ]] && printf ' (%s)' "$storage_info"
  printf '\n'
  if [[ -n "${CT_PASSWORD:-}" ]]; then
    printf '  Root-PW   : %s (wird im Klartext angezeigt – danach ändern!)\n' "$CT_PASSWORD"
  fi
  printf '  Update     : bash -c "$(wget -qLO - %s/install/%s.sh)" -- --update\n' "$REPO_RAW_URL" "$APP_SLUG"
  printf '  Status     : bash -c "$(wget -qLO - %s/install/%s.sh)" -- --status\n' "$REPO_RAW_URL" "$APP_SLUG"
  printf '  Konsole    : pct enter %s\n' "$CTID"
}

# ── Update ───────────────────────────────────────────────────────────────────
update_script() {
  CURRENT_STAGE="Update"
  pct status "$CTID" &>/dev/null || {
    msg_err "Container ${CTID} existiert nicht."
    exit 1
  }
  require_ours_ct
  pct exec "$CTID" -- test -f "$INSTALL_DIR/ors.jar" || {
    msg_err "CT ${CTID} enthält keine ${APP_NAME}-Installation (${INSTALL_DIR}/ors.jar fehlt)."
    exit 1
  }
  if ! pct status "$CTID" 2>/dev/null | grep -q running; then
    msg_info "Starte gestoppten Container ${CTID}"
    pct start "$CTID"
  fi
  wait_for_container

  ORS_TAG=$(resolve_ors_version)
  local old_ver
  old_ver=$(pct exec "$CTID" -- cat "$INSTALL_DIR/VERSION" 2>/dev/null | tr -d '\r\n' || true)
  msg_info "Aktualisiere ${APP_NAME}: ${old_ver:-unbekannt} -> ${ORS_TAG}"
  msg_info "Lade neues ors.jar (Dienst läuft weiter, bis das JAR geprüft ist) ..."

  pct exec "$CTID" -- bash -s -- "$ORS_TAG" "$old_ver" <<'INNER'
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ORS_TAG="$1"; OLD_VER="${2:-}"
D=/opt/openrouteservice
tmpj="$D/ors.jar.new"

curl -fsSL --retry 3 --retry-delay 2 -o "$tmpj" \
  "https://github.com/GIScience/openrouteservice/releases/download/${ORS_TAG}/ors.jar"
size=$(stat -c%s "$tmpj")
if [ "$size" -lt 20000000 ] || [ "$(head -c 2 "$tmpj")" != "PK" ]; then
  rm -f "$tmpj"
  echo "ors.jar ist ungültig (${size} Bytes) – Update abgebrochen, alte Version läuft weiter." >&2
  exit 1
fi

systemctl stop openrouteservice
mv -f "$tmpj" "$D/ors.jar"
printf '%s\n' "$ORS_TAG" > "$D/VERSION"
chown ors:ors "$D/ors.jar" "$D/VERSION"
chmod 644 "$D/ors.jar" "$D/VERSION"

if [ "$OLD_VER" != "$ORS_TAG" ] && [ -d "$D/graphs" ]; then
  # Graph-Format kann sich zwischen Versionen ändern: beim Start aus dem PBF neu bauen.
  find "$D/graphs" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  echo "Versionswechsel ${OLD_VER:-?} -> ${ORS_TAG}: Routing-Graphen werden neu gebaut."
fi
systemctl start openrouteservice
echo "ors.jar: ${size} Bytes, Version ${ORS_TAG}"
INNER

  verify
  msg_ok "Update abgeschlossen."
}

# ── Status ───────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  if [[ -z "$CTID" ]]; then
    CTID=$(find_existing_ct || true)
    [[ -n "$CTID" ]] || {
      msg_err "Keine ${APP_NAME}-Installation gefunden (kein CT mit Hostname ${APP_SLUG})."
      exit 1
    }
  fi
  pct status "$CTID" &>/dev/null || {
    msg_err "CT ${CTID} existiert nicht."
    exit 1
  }
  require_ours_ct

  local state port ver ip act
  state=$(pct status "$CTID" 2>/dev/null | awk '{print $2}')
  printf 'CTID        : %s\n' "$CTID"
  printf 'Status      : %s\n' "${state:-unbekannt}"
  pct config "$CTID" 2>/dev/null | grep -E '^(hostname|onboot|unprivileged|rootfs|net0|features):' || true
  if [[ "$state" != "running" ]]; then
    printf 'Service     : CT gestoppt\n'
    return 0
  fi
  act=$(pct exec "$CTID" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null | tr -d '\r' || true)
  printf 'Service     : %s\n' "${act:-unbekannt}"
  ver=$(pct exec "$CTID" -- cat "$INSTALL_DIR/VERSION" 2>/dev/null | tr -d '\r\n' || true)
  printf 'Version     : %s\n' "${ver:-unbekannt}"
  port=$(installed_port)
  CT_IP=$(pct exec "$CTID" -- ip -4 -o addr show dev eth0 2>/dev/null \
    | awk '{print $4}' | cut -d/ -f1 | head -n1 | tr -d '\r' || true)
  ip="${CT_IP:-unbekannt}"
  printf 'Basis-URL   : http://%s:%s/ors\n' "$ip" "$port"
  printf 'Swagger-UI  : http://%s:%s%s\n' "$ip" "$port" "$SWAGGER_PATH"
  printf 'Health      : '
  curl -sS --max-time 8 -w ' (HTTP %{http_code})\n' "http://${CT_IP}:${port}${HEALTH_PATH}" || printf 'nicht erreichbar\n'
}

# ── Deinstallation ───────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Deinstallation"
  if [[ -z "$CTID" ]]; then
    CTID=$(find_existing_ct || true)
    [[ -n "$CTID" ]] || {
      msg_err "Keine ${APP_NAME}-Installation gefunden (kein CT mit Hostname ${APP_SLUG})."
      exit 0
    }
  fi
  pct status "$CTID" &>/dev/null || {
    msg_info "CT ${CTID} existiert nicht – nichts zu tun."
    exit 0
  }
  require_ours_ct
  if ((ASSUME_YES != 1)); then
    if ((NON_INTERACTIVE)); then
      msg_err "--uninstall im --non-interactive-Modus braucht --yes."
      exit 1
    fi
    if ! ask_yes_no "CT ${CTID} (${APP_SLUG}) inklusive aller Daten endgültig löschen?" n; then
      msg_info "Abgebrochen – nichts gelöscht."
      exit 0
    fi
  fi
  msg_info "Stoppe und lösche CT ${CTID} ..."
  pct stop "$CTID" >/dev/null 2>&1 || true
  pct destroy "$CTID" --purge
  msg_ok "CT ${CTID} (${APP_NAME}) wurde gelöscht."
  pvesm status --content rootdir || true
}

# ── Hauptablauf ──────────────────────────────────────────────────────────────
main() {
  require_root
  : > "$LOG_FILE"
  chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2> >(tee -a "$LOG_FILE" >&2)
  msg_info "Protokoll: ${LOG_FILE}"

  if [[ "$ACTION" == "status" ]]; then
    status_script
    exit 0
  fi
  if [[ "$ACTION" == "uninstall" ]]; then
    uninstall_script
    exit 0
  fi

  if [[ "$ACTION" == "update" ]]; then
    if [[ -z "$CTID" ]]; then
      CTID=$(find_existing_ct || true)
    fi
    if [[ -z "$CTID" ]]; then
      if ((NON_INTERACTIVE)); then
        msg_err "Kein bestehender ${APP_NAME}-CT gefunden – bitte CTID (oder --id) setzen."
        exit 1
      fi
      ask "Container-ID der bestehenden Installation" "" CTID
    fi
    update_script
    summary
    exit 0
  fi

  # Installationspfad: bestehende Installation per Hostname finden (idempotent).
  if [[ -z "$CTID" ]]; then
    local existing
    existing=$(find_existing_ct || true)
    if [[ -n "$existing" ]]; then
      CTID="$existing"
      msg_warn "Bestehende ${APP_NAME}-Installation gefunden: CT ${CTID} (Hostname ${APP_SLUG})."
    else
      CTID=$(next_free_id)
    fi
  fi

  # Idempotenz: existierender Container → Update anbieten statt neu anlegen.
  if pct status "$CTID" &>/dev/null; then
    msg_warn "Container ${CTID} existiert bereits."
    require_ours_ct
    if ask_yes_no "Update von ${APP_NAME} in ${CTID} durchführen?" y; then
      ACTION="update"
      update_script
      summary
      exit 0
    fi
    msg_info "Kein Update gewünscht – beende."
    exit 0
  fi

  validate_settings

  # Interaktive Abfragen (Defaults in Klammern).
  if ((!NON_INTERACTIVE)); then
    local input
    ask "Container-ID" "$CTID" input
    while ! validate_ctid "$input"; do
      ask "Container-ID" "$CTID" input
    done
    CTID="$input"

    ask "CPU-Kerne" "$CPU" CPU
    ask "RAM in MB (min. 2048)" "$RAM" RAM
    ask "Disk in GB" "$DISK" DISK

    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
      UNPRIV=1
    else
      UNPRIV=0
      msg_warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi

    ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
    if [[ -n "$STATIC_IP" ]]; then
      ask "Gateway" "$GATEWAY" GATEWAY
    fi
    ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
    [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(openssl rand -base64 12)
    validate_settings
  fi

  finalize_jvm_opts
  select_storage
  select_template
  validate_ctid "$CTID" || exit 1
  create_container
  wait_for_container
  install_runtime
  install_app_files
  setup_permissions
  setup_service
  pct exec "$CTID" -- systemctl start "$SERVICE_NAME"
  verify
  summary
}

main "$@"
