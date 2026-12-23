# openrouteservice — Proxmox VE Installer

[![openrouteservice](https://img.shields.io/badge/openrouteservice-v10.2.0-blue)](https://github.com/GIScience/openrouteservice)
[![Lizenz Installer](https://img.shields.io/badge/Installer-MIT-green)](LICENSE)
[![Upstream](https://img.shields.io/badge/Upstream-GPL--3.0-lightgrey)](https://github.com/GIScience/openrouteservice/blob/master/LICENSE)

Ein-Klick-Installer für **[openrouteservice (ORS)](https://openrouteservice.org)** — die
OpenStreetMap-basierte Routing-Engine von HeiGIT / Universität Heidelberg (REST-API für
Auto-, Rad- und Fußgänger-Routing) — als **unprivileged LXC-Container** auf Proxmox VE,
im Stil der Proxmox VE Community Scripts.

![Vorschaubild der Web-UI von openrouteservice](docs/preview.png)

## Einzeiler

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRouteServiceServer/main/install/openrouteservice.sh)"
```

Das Script muss **auf dem Proxmox-Host** (als `root`) ausgeführt werden.

Nicht-interaktiv (Automation, Defaults oder Umgebungsvariablen):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRouteServiceServer/main/install/openrouteservice.sh)" -- --non-interactive
```

Optionen stehen immer **hinter** dem schließenden Anführungszeichen (mit `--` davor).

## Was passiert

| Schritt | Details |
|---|---|
| CT-ID | automatisch die nächste freie ID (`pvesh get /cluster/nextid`), überschreibbar via `CTID=` oder `--id` |
| Template | Debian 13 (`debian-13-standard`, passend zur Host-Architektur `amd64`/`arm64`); falls nicht in `local`: `pveam download` |
| Ressourcen | 2 vCPU · 2048 MB RAM · 2048 MB Swap · 8 GB Disk |
| Features | unprivileged, `nesting=1,keyctl=1`, `onboot=1`, Autostart |
| Storage | Auto-Wahl: Thin-Pools (`lvmthin`/`zfspool`/`btrfs`) zuerst, **aber nur mit 25 % (min. 5 GB) Reserve**; sonst `dir`/`lvm` mit genug freiem Platz; sonst Abbruch vor `pct create` |
| Netzwerk | `vmbr0` + DHCP (oder statisch via `STATIC_IP`/`GATEWAY`) |
| Laufzeit | **Temurin JRE 25** (Adoptium, `/opt/java`) im Container |
| App | offizielles Release `ors.jar` (~85 MB, Fat-JAR) von GitHub (`GIScience/openrouteservice/releases`, automatisch neuestes Tag) |
| Konfiguration | `/opt/openrouteservice/config/ors-config.yml` (Port 8080, Context `/ors`, Profil `driving-car`, Swagger UI aktiv) |
| OSM-Daten | Standard: Heidelberger Test-Extrakt (`heidelberg.test.pbf`, ~2,5 MB) als `files/data.osm.pbf`; eigener Extrakt via `OSM_PBF_URL` |
| Benutzer | eigener Systembenutzer `ors` (nologin), Rechte auf `/opt/openrouteservice` mit `750`/`640` |
| Service | systemd-Unit `openrouteservice.service` mit Hardening (`NoNewPrivileges`, `PrivateTmp`, `ProtectSystem=full`, `ProtectHome`, `ReadWritePaths`), `Restart=always` |
| Verifikation | `systemctl is-active` = `active`; Poll auf `GET /ors/v2/health` bis `{"status":"ready"}`; Beispielroute `GET /ors/v2/directions/driving-car?...` = HTTP 200 |
| JVM-Heap | automatisch 55 % des CT-RAM, auf 128 MB gerundet (min. 512 MB); überschreibbar via `JVM_XMS`/`JVM_XMX` |

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (kleiner PBF-Extrakt, 1 Profil, wenig Traffic) | 1–2 | 2048 MB (JVM max. 1024m) | 8 GB |
| mittel (Stadt/Region, 2–4 Profile) | 2–4 | 4096 MB (JVM max. 2176m) | 16–32 GB |
| build-/datenintensiv (Bundesland/Land, viele Profile) | 4+ | 8192 MB+ | 32 GB+ |

Regel für den JVM-Heap: **Xmx ≈ PBF-Größe × Anzahl aktiver Profile × 2** (grobe Faustregel).
Der erste Start baut die Routing-Graphen aus dem PBF und lädt Höhendaten (SRTM) aus dem
Internet nach; das kann bei großen Extrakten dauern (Minuten bis Stunden) und braucht
RAM. Der Installer wartet bis zu 10 Minuten auf `ready` — bei großen Extrakten
`JVM_XMX` passend setzen und die Diagnose (`journalctl -u openrouteservice`) prüfen.

## Optionen

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRouteServiceServer/main/install/openrouteservice.sh)" -- [Optionen]
```

| Option | Bedeutung |
|---|---|
| `--update` | neuestes openrouteservice-Release in den bestehenden CT einspielen (Config/Daten/PBF bleiben erhalten; Graphen werden bei Versionswechsel neu gebaut) |
| `--status` | Zustand, IP, Version, Basis-URL und Health der Installation anzeigen |
| `--uninstall` | bestehenden openrouteservice-CT löschen (fragt nach; mit `--yes` ohne Rückfrage) |
| `--id <VMID>` | bestehenden CT explizit adressieren (z. B. `--update --id 150`) |
| `--yes`, `-y` | Rückfrage bei `--uninstall` überspringen |
| `--non-interactive` | keine Rückfragen, Defaults + Umgebungsvariablen verwenden |
| `--debug`, `-x` | Bash-Trace (`set -x`) für vollständige Fehlersuche |
| `-h`, `--help` | Hilfe |

Ein erneuter Aufruf **ohne** `--update` erkennt einen bestehenden CT mit Hostname
`openrouteservice` und bietet ein Update an, statt einen doppelten Container anzulegen.

### Umgebungsvariablen

| Variable | Default | Bedeutung |
|---|---|---|
| `CTID` | nächste freie ID | Container-ID |
| `CPU` | `2` | vCPU-Kerne (1–64) |
| `RAM` | `2048` | RAM in MB (min. 2048) |
| `DISK` | `8` | Disk in GB (4–4096) |
| `UNPRIV` | `1` | unprivileged Container |
| `BRIDGE` | `vmbr0` | Netzwerk-Bridge |
| `STATIC_IP` / `GATEWAY` | leer (DHCP) | z. B. `STATIC_IP=192.168.1.50/24 GATEWAY=192.168.1.1` |
| `STORAGE` | Auto-Wahl | Ziel-Storage für den Rootfs |
| `CT_PASSWORD` | im interaktiven Modus generiert | Root-Passwort des CT (bei `--non-interactive` leer = kein Passwort gesetzt) |
| `APP_PORT` | `8080` | HTTP-Port von ORS im CT (1024–65535) |
| `ORS_VERSION` | neuestes Release | Version pinnen, z. B. `v10.2.0` |
| `JAVA_MAJOR` | `25` | Temurin-JRE-Hauptversion |
| `JVM_XMS` / `JVM_XMX` | `256m` / 55 % RAM | JVM-Heap (z. B. `JVM_XMX=2048m`) |
| `OSM_PBF_URL` | Heidelberg-Test-Extrakt | URL eines eigenen `.osm.pbf`-Extrakts |

## Nach der Installation

Der Installer gibt am Ende IP, Port und URLs aus (im interaktiven Modus auch das Root-Passwort). Typische Adressen:

| Endpunkt | URL |
|---|---|
| Basis / Kontext | `http://<CT-IP>:8080/ors` |
| Health | `http://<CT-IP>:8080/ors/v2/health` → `{"status":"ready"}` |
| Swagger UI (API-Doku; „Try it out“ nutzt die im OpenAPI-Dokument hinterlegten Server-URLs) | `http://<CT-IP>:8080/ors/swagger-ui/index.html` |
| OpenAPI-Spezifikation | `http://<CT-IP>:8080/ors/v2/api-docs` |
| Beispielroute (Heidelberg) | `http://<CT-IP>:8080/ors/v2/directions/driving-car?start=8.687872,49.420318&end=8.676581,49.418204` |

Beispiel:

```bash
curl -sS "http://<CT-IP>:8080/ors/v2/health"
curl -sS "http://<CT-IP>:8080/ors/v2/directions/driving-car?start=8.687872,49.420318&end=8.676581,49.418204" | jq '.features[0].properties.summary'
```

### Eigene OSM-Daten

```bash
OSM_PBF_URL="https://download.geofabrik.de/europe/germany/baden-wuerttemberg-latest.osm.pbf" \
  bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRouteServiceServer/main/install/openrouteservice.sh)" -- --non-interactive
```

Die Datei landet als `/opt/openrouteservice/files/data.osm.pbf`. Nach einem manuellen
Austausch der PBF die Graphen neu bauen lassen (`rm -rf /opt/openrouteservice/graphs/*`
und `systemctl restart openrouteservice`) oder `--update` mit anderer Version nutzen.
Weitere Profile (z. B. `cycling-regular`, `foot-walking`, `driving-hgv`) werden in
`config/ors-config.yml` unter `ors.engine.profiles` aktiviert — jedes Profil kostet RAM
und Bauzeit.

### Update

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRouteServiceServer/main/install/openrouteservice.sh)" -- --update
```

Ablauf: neues Release-Tag ermitteln → `ors.jar` als `ors.jar.new` laden und prüfen
(Größe + ZIP-Signatur) → Dienst stoppen → JAR tauschen → bei Versionswechsel
`graphs/*` löschen (Graph-Format kann sich ändern) → Dienst starten → warten auf
`{"status":"ready"}` + Routing-Test. Konfiguration, PBF und Höhen-Cache bleiben erhalten.
Schlägt der Download fehl, läuft die alte Version unverändert weiter.

### Status / Deinstallation

```bash
# Status
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRouteServiceServer/main/install/openrouteservice.sh)" -- --status

# Deinstallation (fragt nach; --yes überspringt die Rückfrage)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRouteServiceServer/main/install/openrouteservice.sh)" -- --uninstall --yes
```

Manuell nach `pct stop <ID> && pct destroy <ID> --purge` ggf. `pvesm status` prüfen und
nicht mehr benötigte Templates/Snapshots aufräumen.

## Produktiv nutzen

openrouteservice ist eine **REST-API für Routing** – kein fertiges Karten-Frontend. Die von
ORS ausgelieferte Swagger UI ist nur eine interaktive API-Dokumentation; `/` und `/ors/`
liefern bewusst 404 (siehe „UI / PWA-Status“). Produktiv heißt deshalb: **echte OSM-Daten**,
**ausreichend RAM**, ein **Reverse Proxy mit TLS und Zugriffsschutz** davor – und ein Client
(eigene Web-/Mobile-App mit Karte, GIS oder Backend), der die API aufruft.

### 1. Produktive Architektur

```
Client / Web-App / PWA / GIS
        │ HTTPS + API-Key oder Basic Auth
        ▼
Reverse Proxy (nginx / Caddy / Traefik)   ← TLS, Auth, Rate-Limit, Logs
        │ HTTP im internen Netz, Port 8080 nicht öffentlich
        ▼
openrouteservice-CT  →  /ors/v2/directions/...  /ors/v2/matrix/...  /ors/v2/isochrones/...
```

- **Port 8080 nicht ins Internet stellen:** per PVE-Firewall bzw. Firewall im CT nur den
  Reverse Proxy auf `8080` zugreifen lassen. ORS bringt **keine Benutzerverwaltung, keine
  API-Keys, kein TLS und kein Rate-Limit** mit.
- Der Proxy beendet TLS, prüft API-Key oder Basic Auth, begrenzt Anfragen pro IP und leitet
  den Pfad `/ors/...` unverändert an `http://<CT-IP>:8080` weiter.
- **Swagger UI/OpenAPI in Produktion abschalten**, wenn sie nicht gebraucht werden – in
  `/opt/openrouteservice/config/ors-config.yml`:

  ```yaml
  springdoc:
    swagger-ui:
      enabled: false
    api-docs:
      enabled: false
  ```

  Danach im CT `systemctl restart openrouteservice`. Wer die Doku intern braucht, lässt sie
  aktiv und schützt `/ors/swagger-ui/` sowie `/ors/v2/api-docs` zusätzlich im Proxy (oder
  erlaubt sie nur aus dem Admin-/VPN-Netz).

Beispiel **nginx** (`/etc/nginx/conf.d/openrouteservice.conf` auf dem Proxy; Domain, Token und
Zertifikatspfade anpassen):

```nginx
limit_req_zone $binary_remote_addr zone=ors:10m rate=5r/s;

server {
    listen 443 ssl;
    http2 on;
    server_name routing.example.de;

    ssl_certificate     /etc/letsencrypt/live/routing.example.de/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/routing.example.de/privkey.pem;

    client_max_body_size 1m;

    location /ors/ {
        # API-Key-Schutz – langes Zufallstoken, nicht ins Repo schreiben
        if ($http_x_api_key != "DEIN-LANGES-GEHEIMES-TOKEN") {
            return 401;
        }
        limit_req zone=ors burst=10 nodelay;

        # Proxy auf anderem Host: http://10.120.1.53:8080
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 60s;
    }
}
```

Clients rufen dann `https://routing.example.de/ors/v2/...` mit Header
`X-API-Key: DEIN-LANGES-GEHEIMES-TOKEN` auf. TLS-Zertifikate gibt es z. B. per `certbot`;
Caddy erledigt das automatisch. Statt API-Key geht auch Basic Auth (`auth_basic`) oder ein
vorgeschaltetes API-Gateway. Der Proxy steht entweder auf einem eigenen Host (dann
`proxy_pass http://<CT-IP>:8080` und Port 8080 nur für die Proxy-IP freigeben) oder im selben
CT wie ORS (`proxy_pass http://127.0.0.1:8080`; dann Port 8080 von außen komplett blockieren,
z. B. per PVE-Firewall oder iptables im CT, sodass nur 80/443 des Proxys erreichbar sind).

### 2. Echte OSM-Daten statt Heidelberg-Test-Extrakt

Der standardmäßig geladene Heidelberger Extrakt (2,5 MB) ist **nur zum Testen** gedacht. Für
den produktiven Betrieb einen regionalen Extrakt von
[Geofabrik](https://download.geofabrik.de/) verwenden. Orientierung (Upstream-Doku; die
PBF-Größe für Baden-Württemberg wurde am 2026-12-23 mit ~657 MB geprüft):

| Region | PBF-Größe | RAM-Richtwert | Disk |
|---|---|---|---|
| Heidelberg (Default, Test) | 2,5 MB | 2048 MB CT-RAM, JVM-Xmx 1024m | 8 GB |
| Baden-Württemberg | ~657 MB | 4096 MB CT-RAM (JVM-Xmx automatisch 2176m) | 16–32 GB |
| Deutschland | ~3 GB | ~8 GB RAM | 64 GB+ |
| Planet | ~50 GB | ~100 GB+ (viele Profile) | mehrere TB |

Der Installer berechnet `JVM_XMX` aus dem CT-RAM (55 %, min. 512 MB, gerundet auf 128 MB);
bei `RAM=4096` also **2176m**; mit `JVM_XMX=...` überschreibbar. Faustregel:
`Xmx ≈ PBF-Größe × Anzahl aktiver Profile × 2`. RAM ist der Flaschenhals beim Graph-Build –
zu wenig Heap endet in `OutOfMemoryError`. Auf **ProxSmartHome** (Host ~7,7 GB RAM, viele
CTs) ist ein 4-GB-CT nur bei ausreichend freiem Host-RAM sinnvoll; Deutschland ist auf diesem
Host nicht realistisch – dafür einen größeren Host nehmen.

Neuer CT mit eigenem Extrakt (Beispiel Baden-Württemberg, nicht-interaktiv):

```bash
OSM_PBF_URL="https://download.geofabrik.de/europe/germany/baden-wuerttemberg-latest.osm.pbf" \
RAM=4096 DISK=32 CPU=2 \
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRouteServiceServer/main/install/openrouteservice.sh)" -- --non-interactive
```

- **Startdauer:** Der Installer wartet maximal 10 Minuten auf `ready`. Bei großen Extrakten
  kann er mit Exit 1 enden, **obwohl der Dienst weiterbaut**. Dann nicht hektisch neu starten,
  sondern beobachten: `pct exec <ID> -- journalctl -u openrouteservice -f` und
  `curl http://<CT-IP>:8080/ors/v2/health` (503 beim Bau, 200 `{"status":"ready"}` danach).
  Der erste Build kann Minuten bis Stunden dauern.
- **Bestehenden CT umstellen:** zuerst RAM/Heap anpassen (auf dem Host
  `pct set <ID> --memory 4096 --swap 4096`; im CT in
  `/etc/systemd/system/openrouteservice.service` `-Xmx1024m` durch `-Xmx2176m` ersetzen,
  `systemctl daemon-reload`, CT einmal neu starten, damit die neue RAM-Grenze gilt). Danach
  im CT (`pct enter <ID>`, als `root`):

  ```bash
  cd /opt/openrouteservice/files
  curl -fLO https://download.geofabrik.de/europe/germany/baden-wuerttemberg-latest.osm.pbf
  curl -fLO https://download.geofabrik.de/europe/germany/baden-wuerttemberg-latest.osm.pbf.md5
  md5sum -c baden-wuerttemberg-latest.osm.pbf.md5

  systemctl stop openrouteservice
  mv -f baden-wuerttemberg-latest.osm.pbf data.osm.pbf
  rm -f baden-wuerttemberg-latest.osm.pbf.md5
  chown ors:ors data.osm.pbf && chmod 640 data.osm.pbf
  rm -rf /opt/openrouteservice/graphs/*
  systemctl start openrouteservice
  ```

  Der Höhen-Cache (`/opt/openrouteservice/elevation_cache`) kann bleiben; neue Kacheln werden
  nachgeladen. Alte Graphen werden immer dann ungültig, wenn sich PBF, Profile oder
  Build-Einstellungen ändern.

### 3. Profile und CORS

Standardmäßig ist nur `driving-car` aktiv. Jedes weitere Profil kostet eigenen Graph, RAM und
Build-Zeit. In `/opt/openrouteservice/config/ors-config.yml` unter `ors.engine.profiles` z. B.:

```yaml
ors:
  engine:
    profiles:
      driving-car:
        enabled: true
      cycling-regular:
        enabled: true
      foot-walking:
        enabled: true
```

Danach `systemctl restart openrouteservice`; neue Profile werden beim Start gebaut (bestehende
Graphen bleiben, solange sich ihre Einstellungen nicht ändern). Verfügbare Profile sind u. a.
`driving-car`, `driving-hgv`, `cycling-regular`, `cycling-road`, `cycling-mountain`,
`foot-walking`, `foot-hiking` und `wheelchair` – nur die aktivieren, die gebraucht werden.
`--update` überschreibt `ors-config.yml` nicht.

**CORS** ist nur nötig, wenn eine Web-App die API direkt aus dem Browser aufruft (Backend-zu-
Backend braucht kein CORS). Standard ist `allowed_origins: "*"`; für Produktion auf die eigenen
Origins einschränken und – falls der Proxy einen eigenen Header wie `X-API-Key` prüft – diesen
in `allowed_headers` aufnehmen:

```yaml
ors:
  cors:
    allowed_origins: "https://app.example.de"
    allowed_headers: "Content-Type, X-Requested-With, accept, Origin, Authorization, X-API-Key"
```

Mehrere Origins gehen kommagetrennt. Nach Änderungen `systemctl restart openrouteservice`.

### 4. API aufrufen (Beispiele)

Basis-URL ist intern `http://<CT-IP>:8080/ors`, produktiv hinter dem Proxy
`https://routing.example.de/ors` (plus ggf. `X-API-Key`-Header). Koordinaten sind immer
**`[Länge, Breite]`** (lon, lat, WGS84). Die Profile in der URL müssen aktiviert sein.

```bash
BASE="http://10.120.1.53:8080/ors"   # produktiv: https://routing.example.de/ors

# Health (200 = ready; 503 während Graph-Build)
curl -sS "$BASE/v2/health"

# Route (GET, Standardantwort GeoJSON)
curl -sS "$BASE/v2/directions/driving-car?start=8.687872,49.420318&end=8.676581,49.418204" \
  | jq '.features[0].properties.summary'

# Route (POST, JSON; Abbiegehinweise)
curl -sS -X POST "$BASE/v2/directions/driving-car" \
  -H 'Content-Type: application/json' -H 'Accept: application/json' \
  -d '{"coordinates":[[8.687872,49.420318],[8.676581,49.418204]],"instructions":true}' \
  | jq '{summary: .routes[0].summary, steps: [.routes[0].segments[0].steps[] | .instruction]}'

# Matrix (Distanzen/Dauern zwischen mehreren Punkten)
curl -sS -X POST "$BASE/v2/matrix/driving-car" -H 'Content-Type: application/json' \
  -d '{"locations":[[8.687872,49.420318],[8.676581,49.418204]],"metrics":["distance","duration"]}' \
  | jq '.distances, .durations'

# Isochronen (300 s Fahrzeit um einen Punkt; Standardantwort GeoJSON)
curl -sS -X POST "$BASE/v2/isochrones/driving-car" -H 'Content-Type: application/json' \
  -d '{"locations":[[8.687872,49.420318]],"range":[300]}' \
  | jq '.features[0].properties'
```

Beispielantworten (gekürzt): `summary` = `{"distance":1322.4,"duration":271.6}`,
`steps` = Liste der Abbiegehinweise, `distances`/`durations` = 2×2-Matrizen,
Isochronen-Properties = `{"center":[8.68787,49.42032],"value":300.0}`.

- Weitere Endpunkte: `/v2/snap/{profile}`, `/v2/match/{profile}`, `/v2/export/{profile}`;
  die vollständige Spezifikation liefert `/ors/v2/api-docs` (OpenAPI 3) bzw. die Swagger UI.
- **Adress-Geocoding ist nicht Teil des selbst gehosteten ORS-JARs.** ORS routet Koordinaten;
  Adressen müssen Clients vorher auflösen (z. B. über einen separaten Nominatim-/Geocoder-
  Dienst) oder per Karte/Autocomplete als Koordinaten liefern.
- Offizielle Upstream-Clients (Python-Paket `openrouteservice`, JS-Paket
  `openrouteservice-js`) sprechen dieselbe v2-API; `base_url` dabei auf die eigene Instanz
  zeigen lassen. Ein API-Key im Browser-JavaScript ist für Nutzer sichtbar – für öffentliche
  Web-Apps besser eine Backend-Forwardschicht oder Session-Auth im Proxy verwenden.
- Für eine eigene Webkarte/PWA: Karte mit Leaflet, MapLibre oder OpenLayers rendern, Punkte
  über die ORS-Endpunkte routen und das GeoJSON direkt als Layer anzeigen. ORS liefert nur
  Routingdaten/GeoJSON – kein Karten-Tile-Hosting und kein fertiges Frontend.

### 5. Betrieb, Monitoring und Updates

- **Health-Monitoring:** `GET /ors/v2/health` alle 30–60 s; `200 {"status":"ready"}`
  bedeutet bereit, `503` läuft noch beim Graph-Build. Zusätzlich
  `pct exec <ID> -- systemctl is-active openrouteservice`.
- **Logs:** `pct exec <ID> -- journalctl -u openrouteservice -f` (systemd) und
  `/opt/openrouteservice/logs/ors.log`. `Restart=always` startet den Dienst nach Absturz neu;
  die Startfreigabe dauert bei großen Graphen, bis der Graph geladen/gebaut ist.
- **Update:** `… -- --update` holt das neueste Release, tauscht nur `ors.jar`, lässt Config,
  PBF und Höhen-Cache unangetastet und löscht bei einem Versionswechsel `graphs/*` (Neubau
  beim Start, Downtime je nach Region). Vor produktiven Updates Backup/Snapshot anlegen und
  ein Wartungsfenster einplanen; `--update` wartet ebenfalls nur 10 Minuten auf `ready`.
- **Backup:** Wichtig sind `/opt/openrouteservice/config/ors-config.yml` und die PBF; Graphen
  und Höhen-Cache sind neu aufbaubar. Komplettsicherung: `vzdump <ID> --storage <backup> --mode snapshot`.
- **Kapazität:** Host-RAM ist die entscheidende Größe, nicht die Anzahl der vCPUs. `htop`/
  `free -m` auf dem Host und `journalctl` im CT beobachten; bei `OutOfMemoryError` RAM und
  `JVM_XMX` erhöhen. Erfahrungswerte: Heidelberg läuft mit 1024m Heap, Baden-Württemberg mit
  ~2176m, Deutschland braucht deutlich mehr (Faustregel `Xmx ≈ PBF-Größe × Profile × 2`).

## Architektur

```
Proxmox-Host (pct)
└─ LXC openrouteservice (Debian 13, unprivileged, 2 vCPU / 2048 MB / 8 GB)
   ├─ /opt/java                     Temurin JRE 25 (Adoptium)
   ├─ /opt/openrouteservice
   │  ├─ ors.jar                    offizielles ORS-Release (Fat-JAR)
   │  ├─ config/ors-config.yml      Routing-/Server-Konfiguration
   │  ├─ files/data.osm.pbf         OSM-Extrakt
   │  ├─ graphs/                    gebaute Routing-Graphen (pro Profil)
   │  ├─ elevation_cache/           SRTM-Höhendaten (Download beim 1. Start)
   │  └─ logs/ors.log
   └─ systemd: openrouteservice.service  (User `ors`, Port 8080)
```

## Stolpersteine auf LXC

- **RAM beim ersten Start:** Der Graph-Build ist der Speicher-Höhepunkt. 2048 MB CT-RAM
  reichen für den mitgelieferten Heidelberg-Extrakt; für Stadt-/Regions-Extrakte RAM
  erhöhen und `JVM_XMX` mitgeben. Zu wenig Heap → `OutOfMemoryError` beim Graph-Build.
- **Erster Start braucht Internet:** Neben dem JAR werden Höhendaten (SRTM-Kacheln) von
  externen Servern geladen; ohne ausgehendes HTTPS bleibt der Graph-Build hängen bzw.
  Höhen werden nicht eingerechnet.
- **Graph-Format ist versionsgebunden:** Deshalb löscht `--update` bei einem
  Versionswechsel `graphs/*` und baut neu; bei gleicher Version bleiben die Graphen
  erhalten. Ein manueller JAR-Tausch ohne Graph-Neubau kann zu Ladeefehlern führen.
- **Storage-Reserve:** Auf Hosts mit knappem Thin-Pool (z. B. `local-lvm` > 75 % belegt)
  wählt der Installer automatisch `local` (`dir`) bzw. bricht ab, wenn nirgends genug
  Platz inkl. Reserve ist. `STORAGE=...` erzwingt ein Ziel (Platz dann selbst prüfen).
- **Kein Docker nötig:** ORS läuft hier nativ als Java-Prozess; `nesting`/`keyctl` sind
  gesetzt, damit der CT auch für andere Zwecke flexibel bleibt.
- **Lange Startzeit:** `Type=simple`, `TimeoutStartSec=120`; die eigentliche Bereitschaft
  meldet `/ors/v2/health` (`503` solange Graphen gebaut werden, `200 {"status":"ready"}`
  danach). Der Installer pollt bis zu 10 Minuten.
- **Port 8080:** Belegt, falls im CT bereits etwas anderes lauscht; `APP_PORT=8090`
  o. ä. verwenden.

## Sicherheit & Backup

- **Vorher sichern:** Snapshot/Backup der vorhandenen CTs/VMs bzw. der PVE-Konfiguration
  (`/etc/pve`), bevor ein neuer Container angelegt oder ein Update eingespielt wird.
- **Root-Passwort:** Im interaktiven Modus fragt der Installer nach einem Root-Passwort
  (leer = generieren) und zeigt es am Ende im Klartext an; damit steht es auch im
  Installer-Protokoll `/tmp/openrouteservice-install.log` (Modus `600` auf dem Host).
  Danach ändern (`pct enter <ID>` → `passwd`). Bei `--non-interactive` ohne
  `CT_PASSWORD` wird kein Passwort gesetzt; der Zugang läuft dann über
  `pct enter <ID>` auf dem Host (oder `CT_PASSWORD` explizit mitgeben).
- **API ohne Authentifizierung:** openrouteservice ist als Routing-Engine für den Betrieb
  hinter Reverse-Proxy/Firewall gedacht. Port 8080 nicht ungeschützt ins Internet
  stellen; Zugriff auf LAN/VPN beschränken, Rate-Limits setzen.
- **CORS:** Standard ist `allowed_origins: "*"` (bequem für Tests) — für Web-Frontends auf
  eigene Origins einschränken (`config/ors-config.yml`).
- **Dienstbenutzer:** Der Dienst läuft als `ors` (nologin), nicht als root; Unit mit
  `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem=full`, `ProtectHome`.
- **Backup des CT:** `vzdump <ID> --storage <backup-storage> --mode snapshot`; gesichert
  werden Config, OSM-PBF und ggf. Graphen/Höhen-Cache (Graphen lassen sich neu bauen).
- **Logs:** `/opt/openrouteservice/logs/ors.log` und `journalctl -u openrouteservice`
  im CT; Installer-Protokoll `/tmp/openrouteservice-install.log` auf dem Host.

## Community-Scripts-Check

Am 2026-12-23 geprüft: es gibt **kein** offizielles Community-Script für openrouteservice.

- `https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct/openrouteservice.sh` → **HTTP 404**
- Katalog `community-scripts/ProxmoxVE` → `ct/` (Stand main) enthält kein `openrouteservice`/`ors`-Script
- `https://community-scripts.org` / `https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct/` → kein Treffer

Daher ist dieser eigene Installer entstanden. Das Script hängt nicht von
`community-scripts/core` ab, folgt aber den Konventionen (LXC, Storage-/Template-Wahl,
Idempotenz, Fehlerkette, One-Liner).

## Lizenz

- Installer-Script, systemd-Unit, Harness und README: **MIT** (siehe [LICENSE](LICENSE))
- Installiertes openrouteservice: **GPL-3.0** (separat lizenziert, Upstream
  [GIScience/openrouteservice](https://github.com/GIScience/openrouteservice))
- openrouteservice ist ein Projekt von HeiGIT / GIScience, Universität Heidelberg.

<!-- LIVE-EVIDENCE-START -->
## Tests & Live-Nachweis

Stand: **2026-12-23**. Getestetes Script: Commit
`c67d7fdfdf709f6dead4460d69a582a6a1dcc21d`, SHA-256
`8a64cadffdc256493343349d2e0c30c5dc94b576556bdc76306d14ee4a4974ba` (unverändert; dieses
README wurde danach um die Nachweise ergänzt). Der One-Liner wurde über die veröffentlichte
Raw-URL ausgeführt, nicht aus der lokalen Arbeitskopie.

### Lokaler Smoke-Test

ORS 10.2.0 mit Temurin JRE 25, `-Xms256m -Xmx1024m` und Heidelberg-PBF lokal gestartet:
`/ors/v2/health` → `200 {"status":"ready"}`, `/ors/v2/status` → 200, Swagger UI → 200,
`/ors/v2/api-docs` → 200, Beispielroute `driving-car` → 200 (`application/geo+json`),
gemessener RSS ~490 MB. Der erste Start lud Höhendaten (SRTM) nach und baute Graphen (~26 MB).

### Mock-Harness (`harness/run.sh`)

`bash -n` + `shellcheck -S warning` clean; **146/146** Tests grün (u. a. Storage-Auswahl inkl.
Thin-Pool-Reserve, Template-Arch-Filter, ID-Kollision mit VM, Idempotenz/Update, Status,
Uninstall mit/ohne `--yes`, Fehlerkette, `bash -c`-/$0-Fallback-One-Liner-Formen,
JVM-Heap-Rendering, Unit-Inhalt, `onboot`-Prüfung).

### Live-Test auf Proxmox VE (ProxSmartHome)

Host: **ProxSmartHome**, `pve-manager/9.1.1/42db4a6cf33dac83`, Kernel `6.17.2-2-pve`, amd64;
bestehender Host mit vielen CTs/VMs und knappem Thin-Pool.

- **Storage-Wahl:** `local-lvm` 73,71 % belegt → Thin-Pool-Reserve (25 % / min. 5 GB) nicht
  erfüllt; der Installer wählte automatisch `local` (`dir`, 22,7 GB frei) und nutzte
  `local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst`.
- **Container:** ID **118** (nächste freie ID), Hostname `openrouteservice`, unprivileged,
  2 vCPU, 2048 MB RAM, 2048 MB Swap, 8 GB Rootfs `local:118/vm-118-disk-0.raw`,
  `features: nesting=1,keyctl=1`, `onboot: 1`, `vmbr0` + DHCP → **10.120.1.53**.
- **Installationslauf** (One-Liner mit `-- --non-interactive`, 2026-12-23 09:48–09:53):
  **Exit 0**; Protokoll auf dem Host: `/root/openrouteservice-install-2026-12-23-094836.log`.
- **Laufzeit:** Temurin JRE `25.0.5.1` (2026-11-17 LTS); `ors.jar` 85.189.692 Bytes
  (v10.2.0, SHA-256 `da12bfad…f38c2cd`); `data.osm.pbf` 2.490.706 Bytes (Heidelberg);
  JVM `-Xms256m -Xmx1024m -XX:+UseG1GC -XX:ParallelGCThreads=2`; Prozess läuft als
  Benutzer `ors`, lauscht auf `*:8080`, RSS ~472 MB.
- **Graph-Build:** Graphen 26 MB, Elevation-Cache 106 MB (beim ersten Start nachgeladen);
  `Started Application in 12.954 seconds`; Health-Poll `503 {"status":"not ready"}` → `200`.
- **HTTP-Checks:** `/ors/v2/health` 200 `{"status":"ready"}`; `/ors/v2/status` 200;
  `/ors/swagger-ui/index.html` 200; `/ors/v2/api-docs` 200; `/ors/v2/api-docs/swagger-config` 200;
  `/` 404; `/ors` 302 → `/ors/` (404).
- **Beispielroute** `GET /ors/v2/directions/driving-car?start=8.687872,49.420318&end=8.676581,49.418204`:
  HTTP 200, `application/geo+json;charset=UTF-8`, **1322,4 m / 271,6 s**.

**Reboot-Test** (2026-12-23 09:56): `pct reboot 118` → Container `running`,
`openrouteservice.service` `enabled` + `active`, `onboot: 1`, gleiche IP `10.120.1.53`.
Health nach ~15 s wieder `200 {"status":"ready"}`, Beispielroute 200 (1322,4 m / 271,6 s).

**Update-Test** (2026-12-23 09:57–09:59): veröffentlichter One-Liner mit
`-- --update --non-interactive` (ohne `--id`; erkennt CT 118 automatisch am Hostnamen) →
**Exit 0** nach 83 s. Version v10.2.0 → v10.2.0 (aktuellstes Release); `ors-config.yml`,
`data.osm.pbf` und `ors.jar` sind byte-identisch (gleiche SHA-256-Summen), Graph-Hash bleibt
gleich (kein Neuaufbau bei gleicher Version), Dienst `active`/`enabled`, Health 200, Route 200.
Ein Update über einen Versionssprung (mit Graph-Neubau) war live nicht möglich, weil v10.2.0
das neueste Release ist; dieser Pfad ist durch die Mock-Harness abgedeckt.

**Status-Test** (2026-12-23 09:59): `… -- --status --id 118` → **Exit 0**, meldet CT 118,
`running`, Service `active`, Version `v10.2.0`, Basis-URL `http://10.120.1.53:8080/ors`,
Health `{"status":"ready"} (HTTP 200)`.

### UI-Check (Playwright, Chromium)

Getestet wurde die Swagger UI unter `http://10.120.1.53:8080/ors/swagger-ui/index.html`
(17 Operationen geladen, 0 Konsolenfehler, 0 fehlgeschlagene Requests).

| Breite | Dokumentbreite | Horizontaler Überlauf | Beobachtung |
|---|---|---|---|
| 320 px | 326 px | 6 px | Titel „Openrouteservice“ rechts angeschnitten; tiefe Schema-Blöcke zu schmal |
| 360–430 px | = Viewport | 0 px | Dokumentbreite stabil; einzelne lange Schema-Bezeichner werden rechts beschnitten |
| 768–1920 px | = Viewport | 0 px | sauber; Topbar 60 px (unter 768 px umbrechend auf 146 px), alle 17 Operationen sichtbar |

**Smartphone-Emulation** (Pixel-8-Profil, 390/430 px, `isMobile` + Touch): Das Upstream-`index.html`
hat **kein `<meta name="viewport">`**; der Layout-Viewport ist 980 px und wird auf 0,398 (390 px)
bzw. 0,439 (430 px) herunterskaliert → sehr kleine Schrift, kein eigenes Mobile-Layout.

Screenshots: [320 px](docs/evidence/swagger-320.png) · [390 px](docs/evidence/swagger-390.png) ·
[768 px](docs/evidence/swagger-768.png) · [1440 px](docs/evidence/swagger-1440.png) ·
[Mobile-Emulation 390 px](docs/evidence/swagger-mobile-emulated-390.png)
<!-- LIVE-EVIDENCE-END -->

## UI / PWA-Status

**Kurz:** openrouteservice bringt **keine eigene Web-UI und keine PWA** mit. Die einzige
Weboberfläche ist die Upstream-**Swagger UI** (`/ors/swagger-ui/index.html`) zur
API-Dokumentation; sie ist kein installierbares Web-App-Frontend.

- **Kein Web-App-Manifest:** kein `<link rel="manifest">`; `/manifest.webmanifest`,
  `/ors/manifest.webmanifest`, `/ors/swagger-ui/manifest.json` und
  `/ors/swagger-ui/manifest.webmanifest` → **404**.
- **Keine PWA-Bausteine:** keine PWA-Icons, kein `theme-color`, kein `apple-touch-icon`
  (`favicon-32x32.png` liefert 200), **kein Service Worker** (`navigator.serviceWorker.getRegistrations()` → 0;
  `/sw.js`, `/ors/sw.js`, `/service-worker.js` → 404), keine Offline-Fähigkeit.
  ORS ist eine reine Online-API.
- **Kein `<meta name="viewport">`:** Auf echten Smartphones rendert die Swagger UI als
  980-px-Layout herunterskaliert (siehe UI-Check). Am Desktop/Tablet ist sie bei 768–1920 px
  sauber; ab 360 px bleibt die Dokumentbreite stabil, bei 320 px gibt es 6 px Überlauf.
- **Routen:** `/` liefert 404 (kein Root-UI); `/ors` leitet mit 302 auf `/ors/` weiter (404).
  API-Endpunkte liegen unter `/ors/v2/...`.
- **„Try it out“ in der Swagger UI:** nutzt die im OpenAPI-Dokument hinterlegten Server-URLs
  (`https://api.heigit.org/openrouteservice` und `http://localhost:8080/ors`) — nicht
  automatisch die IP des Containers. Für Tests der eigenen Instanz die curl-Beispiele oben
  bzw. einen HTTP-Client verwenden.
- **PWA-Fazit:** Eine echte PWA (Manifest, Icons, Service Worker, Offline-Shell) wäre ein
  separates Frontend-Projekt und ist nicht Teil von openrouteservice; hier wird bewusst keine
  solche UI vorgetäuscht. Für Mobilgeräte empfiehlt sich die REST-API über eine eigene App;
  die Swagger UI dient als Nachschlagewerk. Wie man ORS produktiv als Backend einsetzt
  (Reverse Proxy mit TLS/API-Key, echte OSM-Daten, API-Beispiele), steht oben unter
  „Produktiv nutzen“.
