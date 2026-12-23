#!/usr/bin/env bash
# =============================================================================
#  Mock-Harness für openrouteservice-Proxmox
#  Testet das Installer-Script gegen gemockte Proxmox-Befehle (pct, pvesh,
#  pvesm, pveam, qm, curl, dpkg, openssl) – ohne echten Container anzulegen.
#  Prüft zusätzlich: bash -n, innere Heredoc-Skripte, ShellCheck (falls da),
#  Unit-Template, Konfigurationsrendering, Fehlerkette.
#
#  Aufruf: bash harness/run.sh
# =============================================================================
set -uo pipefail

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SCRIPT="$REPO/install/openrouteservice.sh"
UNIT="$REPO/deploy/openrouteservice.service"

if [[ $EUID -ne 0 ]]; then
  exec unshare -rm bash "$0" "$@"
fi

PASS=0
FAIL=0
FAILED=""
OUT=""
ERR=""
RC=0

pass() { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); FAILED+="  - $1"$'\n'; printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
check_eq() {
  local label=$1 got=$2 want=$3
  if [[ "$got" == "$want" ]]; then pass "$label"; else fail "$label (got: '${got}', want: '${want}')"; fi
}
check_contains() {
  local label=$1 hay=$2 needle=$3
  if [[ "$hay" == *"$needle"* ]]; then pass "$label"; else fail "$label (fehlt: '${needle}')"; fi
}
check_not_contains() {
  local label=$1 hay=$2 needle=$3
  if [[ "$hay" != *"$needle"* ]]; then pass "$label"; else fail "$label (unerwartet: '${needle}')"; fi
}

MKROOT="$(mktemp -d /tmp/ors-harness.XXXXXX)"
BIN="$MKROOT/bin"
mkdir -p "$BIN"
cleanup() {
  if [[ "${HARNESS_KEEP:-0}" == "1" ]]; then echo "HARNESS_KEEP=1 – behalten: $MKROOT"; else rm -rf "$MKROOT"; fi
}
trap cleanup EXIT

# ── Mocks schreiben ──────────────────────────────────────────────────────────
cat > "$BIN/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$BIN/dpkg" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--print-architecture" ]]; then
  cat "${HARNESS_STATE}/arch" 2>/dev/null || echo amd64
  exit 0
fi
exec /usr/bin/dpkg "$@"
EOF

cat > "$BIN/openssl" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "rand" ]]; then echo "TestPassw0rdX"; exit 0; fi
exit 0
EOF

cat > "$BIN/pvesh" <<'EOF'
#!/usr/bin/env bash
S="${HARNESS_STATE:?}"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
  cat "$S/nextid" 2>/dev/null || echo 130
  exit 0
fi
exit 1
EOF

cat > "$BIN/pvesm" <<'EOF'
#!/usr/bin/env bash
S="${HARNESS_STATE:?}"
if [[ "${1:-}" == "status" ]]; then
  cat "$S/pvesm.txt"
  exit 0
fi
exit 1
EOF

cat > "$BIN/qm" <<'EOF'
#!/usr/bin/env bash
S="${HARNESS_STATE:?}"
if [[ "${1:-}" == "status" ]]; then
  if [[ -f "$S/qm/${2:-}" ]]; then echo "status: running"; exit 0; else exit 255; fi
elif [[ "${1:-}" == "list" ]]; then
  echo "      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID"
  exit 0
fi
exit 0
EOF

cat > "$BIN/pveam" <<'EOF'
#!/usr/bin/env bash
S="${HARNESS_STATE:?}"
case "${1:-}" in
  update) exit 0 ;;
  available)
    grep -E '^system' "$S/pveam.txt" 2>/dev/null || true
    exit 0 ;;
  list)
    echo "NAME                                                         SIZE"
    while read -r _sec name; do
      [[ -n "${name:-}" ]] && echo "local:vztmpl/${name}   123.93MB"
    done < "$S/pveam.txt"
    exit 0 ;;
  download) exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
S="${HARNESS_STATE:?}"
out=""; wfmt=""; url=""
args=("$@"); i=0
while ((i < ${#args[@]})); do
  a="${args[$i]}"
  case "$a" in
    -o) i=$((i + 1)); out="${args[$i]:-}" ;;
    -w) i=$((i + 1)); wfmt="${args[$i]:-}" ;;
    --retry|--retry-delay|--max-time) i=$((i + 1)) ;;
    http://*|https://*) url="$a" ;;
    *) : ;;
  esac
  i=$((i + 1))
done
printf '%s\n' "${args[*]}" >> "$S/curl.log"

if [[ "$url" == *"/deploy/openrouteservice.service" ]]; then
  if [[ -n "$out" && "$out" != "/dev/null" && -n "${HARNESS_REPO:-}" ]]; then
    cp "$HARNESS_REPO/deploy/openrouteservice.service" "$out"
  fi
  [[ "$wfmt" == *url_effective* ]] && echo "$url"
  exit 0
fi

if [[ "$wfmt" == *url_effective* ]]; then
  echo "https://github.com/GIScience/openrouteservice/releases/tag/${MOCK_ORS_TAG:-v10.2.0}"
  exit 0
fi

body='{"status":"ready"}'
if [[ "$wfmt" == *"HTTP"* ]]; then
  printf '%s (HTTP 200)\n' "$body"
elif [[ "$wfmt" == *$'\n'* ]]; then
  printf '%s\n200' "$body"
else
  printf '200'
fi
exit 0
EOF

cat > "$BIN/pct" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
S="${HARNESS_STATE:?}"
cmd="${1:-}"; shift || true
log() { printf '%s\n' "$*" >> "$S/pct.log"; }

case "$cmd" in
  list)
    printf 'VMID       Status     Lock         Name\n'
    for d in "$S"/ct/*; do
      [[ -d "$d" ]] || continue
      id=$(basename "$d")
      st=$(cat "$d/state" 2>/dev/null || echo running)
      hn=$(awk -F': *' '/^hostname:/{print $2; exit}' "$d/config" 2>/dev/null || echo "")
      printf '%-10s %-10s %-12s %s\n' "$id" "$st" "" "$hn"
    done
    exit 0 ;;
  status)
    id="${1:-}"; d="$S/ct/$id"
    if [[ -d "$d" ]]; then echo "status: $(cat "$d/state" 2>/dev/null || echo running)"; exit 0; else exit 255; fi ;;
  config)
    id="${1:-}"; cat "$S/ct/$id/config" 2>/dev/null || exit 255; exit 0 ;;
  create)
    if [[ "${PCT_CREATE_FAIL:-0}" == "1" ]]; then echo "mock pct create failure" >&2; exit 1; fi
    id="$1"; shift
    log "create $id $*"
    d="$S/ct/$id"; mkdir -p "$d/fs"
    printf '%s\n' "$*" > "$d/args"
    {
      echo "hostname: openrouteservice"
      while (($#)); do
        case "$1" in
          --hostname) echo "hostname: $2"; shift ;;
          --onboot) echo "onboot: $2"; shift ;;
          --unprivileged) echo "unprivileged: $2"; shift ;;
          --rootfs) echo "rootfs: $2"; shift ;;
          --net0) echo "net0: $2"; shift ;;
          --features) echo "features: $2"; shift ;;
          --memory) echo "memory: $2"; shift ;;
        esac
        shift
      done
    } > "$d/config"
    echo running > "$d/state"
    exit 0 ;;
  set)
    id="$1"; shift; log "set $id $*"; exit 0 ;;
  start)
    id="$1"; echo running > "$S/ct/$id/state"; log "start $id"; exit 0 ;;
  stop)
    id="$1"; echo stopped > "$S/ct/$id/state"; log "stop $id"; exit 0 ;;
  reboot)
    log "reboot $1"; exit 0 ;;
  destroy)
    id="$1"; log "destroy $id ${*:2}"; rm -rf "${S:?}/ct/$id"; exit 0 ;;
  exec)
    id="$1"; shift; [[ "${1:-}" == "--" ]] && shift
    log "exec $id $*"
    d="$S/ct/$id"
    [[ -d "$d" ]] || { echo "CT $id existiert nicht" >&2; exit 1; }
    case "$*" in
      "ip -4 -o addr show dev eth0"*)
        echo "2: eth0    inet $(cat "$S/ip" 2>/dev/null || echo 10.120.1.150)/24 brd 10.120.1.255 scope global eth0" ;;
      *"systemctl is-active --quiet openrouteservice"*)
        [[ "$(cat "$d/state")" == running ]] && exit 0 || exit 3 ;;
      *"systemctl is-active openrouteservice"*)
        if [[ "$(cat "$d/state")" == running ]]; then echo active; exit 0; else echo inactive; exit 3; fi ;;
      *"systemctl status"*|*"journalctl"*|*"tail -n"*)
        echo "mock diag" ;;
      "cat /opt/openrouteservice/VERSION")
        cat "$d/fs/opt/openrouteservice/VERSION" 2>/dev/null || { echo "v0.0.0"; exit 0; } ;;
      "cat /opt/openrouteservice/PORT")
        cat "$d/fs/opt/openrouteservice/PORT" 2>/dev/null || exit 1 ;;
      test\ -f\ *)
        p="${3:-}"
        [[ -e "$d/fs$p" ]] || exit 1 ;;
      tee\ *)
        for last; do :; done
        mkdir -p "$d/fs$(dirname "$last")"
        cat > "$d/fs$last" ;;
      *"bash -s"*)
        { echo "### exec $id $*"; cat; echo "### end"; } >> "$S/inner.log"
        # Seiteneffekte der inneren Skripte emulieren (Installer: bash -s -- <args>)
        args=(); seen=0
        for a in "$@"; do
          if ((seen)); then args+=("$a"); elif [[ "$a" == "--" ]]; then seen=1; fi
        done
        tag="${args[0]:-}"
        if [[ "$tag" =~ ^v[0-9] ]]; then
          fs="$d/fs/opt/openrouteservice"
          mkdir -p "$fs/config" "$fs/files" "$fs/graphs" "$fs/elevation_cache" "$fs/logs"
          printf '%s\n' "$tag" > "$fs/VERSION"
          : > "$fs/ors.jar"
          if ((${#args[@]} >= 3)); then
            printf '%s\n' "${args[2]}" > "$fs/PORT"
            printf 'mock-pbf\n' > "$fs/files/data.osm.pbf"
          fi
        fi
        ;;
      *) : ;;
    esac
    exit 0 ;;
  *) exit 0 ;;
esac
EOF

chmod +x "$BIN"/*

# ── Fixtures ─────────────────────────────────────────────────────────────────
new_state() {
  export HARNESS_STATE
  HARNESS_STATE=$(mktemp -d "$MKROOT/state.XXXXXX")
  mkdir -p "$HARNESS_STATE/home" "$HARNESS_STATE/ct" "$HARNESS_STATE/qm"
  {
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        43654720        23812696   61.38%"
    echo "local-lvm     lvmthin     active       165195776       122872618        42323157   74.38%"
  } > "$HARNESS_STATE/pvesm.txt"
  cat > "$HARNESS_STATE/pveam.txt" <<'EOF'
system          debian-12-standard_12.12-1_amd64.tar.zst
system          debian-13-standard_13.6-1_amd64.tar.zst
system          debian-13-standard_13.6-1_arm64.tar.zst
EOF
  echo amd64 > "$HARNESS_STATE/arch"
  echo 130 > "$HARNESS_STATE/nextid"
  echo 10.120.1.150 > "$HARNESS_STATE/ip"
  : > "$HARNESS_STATE/pct.log"
  : > "$HARNESS_STATE/curl.log"
  : > "$HARNESS_STATE/inner.log"
}

make_ct() { # <id> <hostname> [version]
  local id=$1 hn=$2 ver=${3:-v10.1.0}
  local d="$HARNESS_STATE/ct/$id"
  mkdir -p "$d/fs/opt/openrouteservice"/{config,files,graphs,logs}
  cat > "$d/config" <<EOF
hostname: ${hn}
onboot: 1
unprivileged: 1
rootfs: local:subvol-${id}-disk-0,size=8G
net0: name=eth0,bridge=vmbr0,ip=dhcp
features: nesting=1,keyctl=1
EOF
  echo running > "$d/state"
  echo "$ver" > "$d/fs/opt/openrouteservice/VERSION"
  echo 8080 > "$d/fs/opt/openrouteservice/PORT"
  : > "$d/fs/opt/openrouteservice/ors.jar"
}

run_sh() {
  OUT=$(env -i PATH="$BIN:/usr/bin:/bin" HOME="$HARNESS_STATE/home" LC_ALL=C \
    HARNESS_STATE="$HARNESS_STATE" HARNESS_REPO="$REPO" \
    CTID="${CTID:-}" CPU="${CPU:-}" RAM="${RAM:-}" DISK="${DISK:-}" UNPRIV="${UNPRIV:-}" \
    BRIDGE="${BRIDGE:-}" STATIC_IP="${STATIC_IP:-}" GATEWAY="${GATEWAY:-}" \
    CT_PASSWORD="${CT_PASSWORD:-}" STORAGE="${STORAGE:-}" APP_PORT="${APP_PORT:-}" \
    ORS_VERSION="${ORS_VERSION:-}" JAVA_MAJOR="${JAVA_MAJOR:-}" JVM_XMS="${JVM_XMS:-}" \
    JVM_XMX="${JVM_XMX:-}" OSM_PBF_URL="${OSM_PBF_URL:-}" \
    MOCK_ORS_TAG="${MOCK_ORS_TAG:-v10.2.0}" PCT_CREATE_FAIL="${PCT_CREATE_FAIL:-0}" \
    bash "$SCRIPT" "$@" 2>"$HARNESS_STATE/err")
  RC=$?
  ERR=$(cat "$HARNESS_STATE/err")
}

# Wie der veröffentlichte One-Liner: bash -c "$(wget ...)" "$@"
# ("$1" wird dabei $0, "$2..." werden Script-Argumente – inkl. $0-Fallback.)
run_bash_c() {
  OUT=$(env -i PATH="$BIN:/usr/bin:/bin" HOME="$HARNESS_STATE/home" LC_ALL=C \
    HARNESS_STATE="$HARNESS_STATE" HARNESS_REPO="$REPO" MOCK_ORS_TAG="${MOCK_ORS_TAG:-v10.2.0}" \
    bash -c "$(cat "$SCRIPT")" "$@" 2>"$HARNESS_STATE/err")
  RC=$?
  ERR=$(cat "$HARNESS_STATE/err")
}

# ── Statische Checks ─────────────────────────────────────────────────────────
echo "== Statische Checks =="
if bash -n "$SCRIPT"; then pass "bash -n install/openrouteservice.sh"; else fail "bash -n install/openrouteservice.sh"; fi
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$SCRIPT"; then pass "shellcheck -S warning sauber"; else fail "shellcheck -S warning"; fi
else
  echo "  skip shellcheck (nicht installiert)"
fi
if grep -q '__JVM_XMS__' "$UNIT" && grep -q '__JVM_XMX__' "$UNIT"; then
  pass "deploy-Unit enthält JVM-Platzhalter"
else
  fail "deploy-Unit enthält JVM-Platzhalter"
fi
check_contains "deploy-Unit: ORS_CONFIG_LOCATION" "$(cat "$UNIT")" "Environment=ORS_CONFIG_LOCATION=/opt/openrouteservice/config/ors-config.yml"
check_contains "deploy-Unit: Restart=always" "$(cat "$UNIT")" "Restart=always"
check_not_contains "deploy-Unit: kein root-User" "$(cat "$UNIT")" "User=root"

# Innere Heredoc-Skripte syntaktisch prüfen
INNER_DIR="$MKROOT/inner"; mkdir -p "$INNER_DIR"
awk -v out="$INNER_DIR" '
  /<<.INNER./ { n++; f = out "/inner-" n ".sh"; inb = 1; next }
  inb && /^INNER$/ { close(f); inb = 0; next }
  inb { print > f }
' "$SCRIPT"
n_inner=$(find "$INNER_DIR" -name 'inner-*.sh' | wc -l)
check_eq "4 innere Heredoc-Skripte gefunden" "$n_inner" "4"
inner_ok=1
for f in "$INNER_DIR"/inner-*.sh; do
  if ! bash -n "$f"; then inner_ok=0; fi
done
if ((inner_ok)); then pass "bash -n aller inneren Skripte"; else fail "bash -n eines inneren Skripts"; fi

# ── Testfälle ────────────────────────────────────────────────────────────────
echo "== Hilfe / Argumente / Root-Check =="
new_state
run_sh --help
check_eq "--help Exit 0" "$RC" "0"
check_contains "--help zeigt Optionen" "$OUT" "--uninstall"
check_contains "--help zeigt Umgebungsvariablen" "$OUT" "OSM_PBF_URL"

new_state
run_sh --bogus
check_eq "unbekannte Option Exit 1" "$RC" "1"
check_contains "unbekannte Option Meldung" "$ERR" "Unbekannte Option: --bogus"

if command -v setpriv >/dev/null 2>&1 && setpriv --reuid=65534 --regid=65534 --clear-groups true 2>/dev/null; then
  cp "$SCRIPT" "$MKROOT/script-copy.sh"; chmod 755 "$MKROOT" "$MKROOT/script-copy.sh"
  setpriv --reuid=65534 --regid=65534 --clear-groups \
    env -i PATH="$BIN:/usr/bin:/bin" bash "$MKROOT/script-copy.sh" --status >"$MKROOT/nonroot.out" 2>&1
  rc=$?
  check_eq "Nicht-root wird abgelehnt (Exit 1)" "$rc" "1"
  check_contains "Nicht-root-Meldung" "$(cat "$MKROOT/nonroot.out")" "Bitte als root"
else
  echo "  skip Nicht-root-Test (setpriv/Uid-Mapping in dieser Sandbox nicht verfügbar)"
fi

echo "== Fresh Install (non-interactive, Defaults) =="
new_state
run_sh --non-interactive
check_eq "Fresh-Install Exit 0" "$RC" "0"
ctargs=$(cat "$HARNESS_STATE/ct/130/args" 2>/dev/null || true)
check_contains "create: CTID 130 + Template" "$ctargs" "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
check_contains "create: hostname" "$ctargs" "--hostname openrouteservice"
check_contains "create: cores 2" "$ctargs" "--cores 2"
check_contains "create: memory 2048" "$ctargs" "--memory 2048"
check_contains "create: swap 2048" "$ctargs" "--swap 2048"
check_contains "create: rootfs local:8 (thin-Reserve beachtet)" "$ctargs" "--rootfs local:8"
check_contains "create: unprivileged 1" "$ctargs" "--unprivileged 1"
check_contains "create: Features nesting+keyctl" "$ctargs" "--features nesting=1,keyctl=1"
check_contains "create: onboot 1" "$ctargs" "--onboot 1"
check_contains "create: start 1" "$ctargs" "--start 1"
check_contains "create: DHCP net0" "$ctargs" "name=eth0,bridge=vmbr0,ip=dhcp"
unit=$(cat "$HARNESS_STATE/ct/130/fs/etc/systemd/system/openrouteservice.service" 2>/dev/null || true)
check_contains "Unit: -Xms256m" "$unit" "-Xms256m"
check_contains "Unit: -Xmx1024m (55% von 2048 MB)" "$unit" "-Xmx1024m"
check_not_contains "Unit: Platzhalter ersetzt" "$unit" "__JVM_"
check_contains "Unit: ExecStart /opt/java" "$unit" "/opt/java/bin/java"
cfg=$(cat "$HARNESS_STATE/ct/130/fs/opt/openrouteservice/config/ors-config.yml" 2>/dev/null || true)
check_contains "Config: Port 8080" "$cfg" "port: 8080"
check_contains "Config: Context-Path /ors" "$cfg" "context-path: /ors"
check_contains "Config: PBF-Pfad" "$cfg" "source_file: /opt/openrouteservice/files/data.osm.pbf"
check_contains "Config: Graph-Pfad" "$cfg" "graph_path: /opt/openrouteservice/graphs"
check_contains "Config: driving-car" "$cfg" "driving-car:"
inner=$(cat "$HARNESS_STATE/inner.log")
check_contains "Inner: Adoptium JRE-Download" "$inner" "api.adoptium.net/v3/binary/latest/\${JAVA_MAJOR}"
check_contains "Inner: ors.jar Release-URL" "$inner" "releases/download/\${ORS_TAG}/ors.jar"
check_contains "Inner: PBF-URL als Argument (aufgelöster Tag)" "$inner" "raw.githubusercontent.com/GIScience/openrouteservice/v10.2.0/ors-api/src/test/files/heidelberg.test.pbf"
check_contains "Inner: Dienstbenutzer ors" "$inner" "useradd --system"
check_contains "Fresh-Summary: Version aus VERSION-Datei" "$OUT" "Version v10.2.0"
curl_log=$(cat "$HARNESS_STATE/curl.log")
check_contains "Curl: Latest-Release-Auflösung" "$curl_log" "/releases/latest"
check_contains "Curl: Unit-Download vom Repo" "$curl_log" "/deploy/openrouteservice.service"
check_contains "Curl: Health-Poll" "$curl_log" "/ors/v2/health"
check_contains "Curl: Beispielroute als Smoke-Test" "$curl_log" "/ors/v2/directions/driving-car?start=8.687872,49.420318"
check_contains "Summary: Basis-URL" "$OUT" "http://10.120.1.150:8080/ors"
check_contains "Summary: Swagger-UI" "$OUT" "http://10.120.1.150:8080/ors/swagger-ui/index.html"
check_contains "Summary: Version" "$OUT" "Version v10.2.0"
check_contains "Summary: Storage local" "$OUT" "(local)"

check_contains "create: pct set onboot 1 explizit" "$(cat "$HARNESS_STATE/pct.log")" "set 130 --onboot 1"
check_contains "create: onboot im Summary/Log bestätigt" "$OUT" "onboot: 1"

echo "== One-Liner-Formen (bash -c, \$0-Fallback, --, Copy-Paste-Zitat) =="
new_state
make_ct 125 openrouteservice v10.1.0
run_bash_c -- --update --non-interactive
check_eq "bash -c '...' -- --update → Exit 0" "$RC" "0"
check_contains "bash -c -- --update: Summary" "$OUT" "erfolgreich aktualisiert"
check_contains "bash -c -- --update: CT 125" "$OUT" "CTID       : 125"

new_state
make_ct 125 openrouteservice v10.1.0
run_bash_c --id 125 --non-interactive
check_eq "bash -c '...' --id 125 (ohne --, \$0-Fallback) → Exit 0" "$RC" "0"
check_contains "\$0-Fallback: CT 125 aktualisiert" "$OUT" "CTID       : 125"
check_contains "\$0-Fallback: Summary" "$OUT" "erfolgreich aktualisiert"

new_state
make_ct 125 openrouteservice
run_bash_c -- --status '"'
check_eq "bash -c '...' -- --status mit Copy-Paste-Zitat → Exit 0" "$RC" "0"
check_contains "Copy-Paste-Zitat: Status CTID" "$OUT" "CTID        : 125"

new_state
run_bash_c -- --non-interactive
check_eq "bash -c '...' -- --non-interactive (Fresh) → Exit 0" "$RC" "0"
check_contains "bash -c Fresh: CT 130 erstellt" "$(cat "$HARNESS_STATE/pct.log")" "create 130 "
check_contains "bash -c Fresh: Summary" "$OUT" "http://10.120.1.150:8080/ors"

echo "== Custom-Parameter + Thin-Pool-Wahl =="
new_state
{
  echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
  echo "local             dir     active        71126168        60000000        11126168   84.38%"
  echo "local-lvm     lvmthin     active       165195776        50000000       104857600   30.00%"
} > "$HARNESS_STATE/pvesm.txt"
CTID=140 CPU=4 RAM=4096 DISK=12 STORAGE=local-lvm APP_PORT=8090 ORS_VERSION=10.2.0 \
  OSM_PBF_URL="https://example.org/custom.osm.pbf" run_sh --non-interactive
check_eq "Custom-Install Exit 0" "$RC" "0"
ctargs=$(cat "$HARNESS_STATE/ct/140/args" 2>/dev/null || true)
check_contains "Custom: rootfs local-lvm:12" "$ctargs" "--rootfs local-lvm:12"
check_contains "Custom: memory 4096" "$ctargs" "--memory 4096"
unit=$(cat "$HARNESS_STATE/ct/140/fs/etc/systemd/system/openrouteservice.service" 2>/dev/null || true)
check_contains "Custom: -Xmx2176m (55% von 4096 MB, 128er-Raster)" "$unit" "-Xmx2176m"
cfg=$(cat "$HARNESS_STATE/ct/140/fs/opt/openrouteservice/config/ors-config.yml" 2>/dev/null || true)
check_contains "Custom: Config Port 8090" "$cfg" "port: 8090"
check_contains "Custom: Summary Port 8090" "$OUT" "http://10.120.1.150:8090/ors"
check_contains "Custom: ORS_VERSION ohne v wird normalisiert" "$(cat "$HARNESS_STATE/ct/140/fs/opt/openrouteservice/VERSION" 2>/dev/null || true)" "v10.2.0"
check_contains "Custom: Version im Summary" "$OUT" "Version v10.2.0"
check_contains "Custom: PBF-URL als Argument übergeben" "$(cat "$HARNESS_STATE/pct.log")" "https://example.org/custom.osm.pbf"
check_not_contains "Custom: kein Heidelberg-Smoke-Test bei eigenem PBF" "$(cat "$HARNESS_STATE/curl.log")" "/ors/v2/directions/"

echo "== Thin-Pool mit genug Reserve wird bevorzugt =="
new_state
{
  echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
  echo "local             dir     active        71126168        60000000        11126168   84.38%"
  echo "local-lvm     lvmthin     active       165195776        50000000       104857600   30.00%"
} > "$HARNESS_STATE/pvesm.txt"
run_sh --non-interactive
check_eq "Thin-Wahl Exit 0" "$RC" "0"
check_contains "Thin-Wahl: rootfs local-lvm:8" "$(cat "$HARNESS_STATE/ct/130/args" 2>/dev/null || true)" "--rootfs local-lvm:8"

echo "== Static IP / Gateway =="
new_state
CTID=141 STATIC_IP=192.168.50.20/24 GATEWAY=192.168.50.1 run_sh --non-interactive
check_eq "Static-IP Exit 0" "$RC" "0"
check_contains "Static-IP: net0 mit ip+gw" "$(cat "$HARNESS_STATE/ct/141/args" 2>/dev/null || true)" "name=eth0,bridge=vmbr0,ip=192.168.50.20/24,gw=192.168.50.1"

echo "== Validierung =="
new_state; RAM=1024 run_sh --non-interactive
check_eq "RAM < 2048 → Exit 1" "$RC" "1"
check_contains "RAM-Meldung" "$ERR" "RAM muss zwischen 2048"
check_not_contains "RAM-Fehler legt keinen CT an" "$(cat "$HARNESS_STATE/pct.log")" "create "

new_state; APP_PORT=80 run_sh --non-interactive
check_eq "APP_PORT 80 → Exit 1" "$RC" "1"
check_contains "APP_PORT-Meldung" "$ERR" "APP_PORT muss zwischen 1024"

new_state; CTID=142 STATIC_IP=192.168.50.20/24 run_sh --non-interactive
check_eq "STATIC_IP ohne GATEWAY → Exit 1" "$RC" "1"
check_contains "Gateway-Meldung" "$ERR" "GATEWAY fehlt"

new_state; CPU=0 run_sh --non-interactive
check_eq "CPU 0 → Exit 1" "$RC" "1"
check_contains "CPU-Meldung" "$ERR" "CPU muss zwischen 1 und 64"

new_state; DISK=2 run_sh --non-interactive
check_eq "DISK 2 → Exit 1" "$RC" "1"
check_contains "DISK-Meldung" "$ERR" "DISK muss zwischen 4"

new_state; STORAGE=gibtsnicht run_sh --non-interactive
check_eq "STORAGE unbekannt → Exit 1" "$RC" "1"
check_contains "STORAGE-Meldung" "$ERR" "existiert nicht"

new_state; echo running > "$HARNESS_STATE/qm/124"; CTID=124 run_sh --non-interactive
check_eq "Belegte VM-ID → Exit 1" "$RC" "1"
check_contains "Belegte ID-Meldung" "$ERR" "bereits belegt"

new_state
{
  echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
  echo "local             dir     active        71126168        68000000         3112616   95.38%"
  echo "local-lvm     lvmthin     active       165195776       135000000        30195776   81.72%"
} > "$HARNESS_STATE/pvesm.txt"
run_sh --non-interactive
check_eq "Kein Storage mit Reserve → Exit 1" "$RC" "1"
check_contains "Storage-Reserve-Meldung" "$ERR" "Kein Storage hat genug freien Platz"

new_state
echo "system          debian-13-standard_13.6-1_arm64.tar.zst" > "$HARNESS_STATE/pveam.txt"
run_sh --non-interactive
check_eq "Kein Template für Architektur → Exit 1" "$RC" "1"
check_contains "Template-Architektur-Meldung" "$ERR" "für Architektur amd64"

echo "== Fehlerkette =="
new_state
PCT_CREATE_FAIL=1 run_sh --non-interactive
check_eq "pct create Fehler → Exit ungleich 0" "$([[ $RC -ne 0 ]] && echo 1 || echo 0)" "1"
check_contains "Fehlerkette: FEHLER-Block" "$ERR" "==================== FEHLER ===================="
check_contains "Fehlerkette: Phase Container-Erstellung" "$ERR" "Phase     : Container-Erstellung"
check_contains "Fehlerkette: Befehl pct create" "$ERR" "pct create"
check_contains "Fehlerkette: CTID" "$ERR" "CTID      : 130"
check_contains "Fehlerkette: mock-Fehlermeldung" "$ERR" "mock pct create failure"
check_contains "Fehlerkette: --debug-Tipp" "$ERR" "--debug"

echo "== Idempotenz: bestehende Installation wird erkannt =="
new_state
make_ct 125 openrouteservice v10.1.0
run_sh --non-interactive
check_eq "Auto-Detect bestehender CT → Exit 0" "$RC" "0"
check_not_contains "Auto-Detect legt keinen neuen CT an" "$(cat "$HARNESS_STATE/pct.log")" "create "
check_contains "Auto-Detect aktualisiert CT 125" "$(cat "$HARNESS_STATE/pct.log")" "exec 125"
check_contains "Auto-Detect Summary CTID 125" "$OUT" "CTID       : 125"
check_contains "Auto-Detect Summary aktualisiert" "$OUT" "erfolgreich aktualisiert"
check_contains "Auto-Detect: Update-Inner geladen" "$(cat "$HARNESS_STATE/inner.log")" "releases/download/\${ORS_TAG}/ors.jar"
check_contains "Auto-Detect: Warnung" "$OUT" "Bestehende openrouteservice-Installation gefunden: CT 125"

new_state
make_ct 125 openrouteservice
CTID=125 run_sh --non-interactive
check_eq "CTID=125 (belegt) → Update Exit 0" "$RC" "0"
check_not_contains "CTID=125: kein create" "$(cat "$HARNESS_STATE/pct.log")" "create "
check_contains "CTID=125: Summary" "$OUT" "CTID       : 125"

new_state
make_ct 126 fremdapp
CTID=126 run_sh --non-interactive
check_eq "Fremder CT (CTID=126) → Exit 1" "$RC" "1"
check_contains "Fremder CT Meldung" "$ERR" "gehört nicht zu openrouteservice"
check_not_contains "Fremder CT: kein create" "$(cat "$HARNESS_STATE/pct.log")" "create "

new_state
run_sh --update --non-interactive
check_eq "--update ohne bestehenden CT → Exit 1" "$RC" "1"
check_contains "--update-Meldung" "$ERR" "Kein bestehender openrouteservice-CT"

new_state
make_ct 125 openrouteservice v10.1.0
echo stopped > "$HARNESS_STATE/ct/125/state"
run_sh --update --id 125 --non-interactive
check_eq "--update --id 125 (gestoppt) → Exit 0" "$RC" "0"
check_contains "--update startet gestoppten CT" "$(cat "$HARNESS_STATE/pct.log")" "start 125"
check_contains "--update summary" "$OUT" "CTID       : 125"
check_contains "--update: neue Version geschrieben" "$(cat "$HARNESS_STATE/ct/125/fs/opt/openrouteservice/VERSION" 2>/dev/null)" "v10.2.0"
ui=$(cat "$HARNESS_STATE/inner.log")
check_contains "--update: Update-Inner räumt Graphen bei Versionswechsel" "$ui" 'find "$D/graphs" -mindepth 1 -maxdepth 1 -exec rm -rf {} +'
check_contains "--update: stoppt Dienst vor JAR-Tausch" "$ui" "systemctl stop openrouteservice"
check_contains "--update: startet Dienst nach JAR-Tausch" "$ui" "systemctl start openrouteservice"
check_contains "--update: Summary zeigt aktualisiert" "$OUT" "erfolgreich aktualisiert"

echo "== Status =="
new_state
make_ct 125 openrouteservice
run_sh --status --non-interactive
check_eq "--status Exit 0" "$RC" "0"
check_contains "--status CTID" "$OUT" "CTID        : 125"
check_contains "--status Service active" "$OUT" "Service     : active"
check_contains "--status Version" "$OUT" "Version     : v10.1.0"
check_contains "--status Basis-URL" "$OUT" "Basis-URL   : http://10.120.1.150:8080/ors"
check_contains "--status Health" "$OUT" "{\"status\":\"ready\"} (HTTP 200)"
check_contains "--status onboot" "$OUT" "onboot: 1"

new_state
run_sh --status --non-interactive
check_eq "--status ohne Installation → Exit 1" "$RC" "1"
check_contains "--status ohne Installation Meldung" "$ERR" "Keine openrouteservice-Installation gefunden"

echo "== Uninstall =="
new_state
make_ct 125 openrouteservice
run_sh --uninstall --yes --non-interactive
check_eq "--uninstall --yes Exit 0" "$RC" "0"
plog=$(cat "$HARNESS_STATE/pct.log")
check_contains "--uninstall stoppt CT" "$plog" "stop 125"
check_contains "--uninstall zerstört CT mit --purge" "$plog" "destroy 125 --purge"
if [[ ! -d "$HARNESS_STATE/ct/125" ]]; then pass "--uninstall entfernt CT"; else fail "--uninstall entfernt CT"; fi

new_state
make_ct 125 openrouteservice
run_sh --uninstall --non-interactive
check_eq "--uninstall ohne --yes (non-interactive) → Exit 1" "$RC" "1"
check_contains "--uninstall ohne --yes Meldung" "$ERR" "braucht --yes"
check_not_contains "--uninstall ohne --yes: kein destroy" "$(cat "$HARNESS_STATE/pct.log")" "destroy "
if [[ -d "$HARNESS_STATE/ct/125" ]]; then pass "--uninstall ohne --yes lässt CT stehen"; else fail "--uninstall ohne --yes lässt CT stehen"; fi

new_state
make_ct 126 fremdapp
CTID=126 run_sh --uninstall --yes --non-interactive
check_eq "--uninstall fremder CT → Exit 1" "$RC" "1"
check_contains "--uninstall fremder CT Meldung" "$ERR" "gehört nicht zu openrouteservice"
check_not_contains "--uninstall fremder CT: kein destroy" "$(cat "$HARNESS_STATE/pct.log")" "destroy "

echo "== Release-Auflösung =="
new_state
MOCK_ORS_TAG=v10.9.9 run_sh --non-interactive
check_eq "Release-Auflösung Exit 0" "$RC" "0"
check_contains "Release-Tag aus Redirect übernommen" "$(cat "$HARNESS_STATE/ct/130/fs/opt/openrouteservice/VERSION" 2>/dev/null || true)" "v10.9.9"
check_contains "Release-Tag im Summary" "$OUT" "Version v10.9.9"

# ── Ergebnis ─────────────────────────────────────────────────────────────────
echo
echo "=============================================="
printf 'Bestanden: %d   Fehlgeschlagen: %d\n' "$PASS" "$FAIL"
if ((FAIL > 0)); then
  printf 'Fehlgeschlagene Tests:\n%s' "$FAILED"
  exit 1
fi
echo "Alle Harness-Tests grün."
