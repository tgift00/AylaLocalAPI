# AylaLocalAPI — Ayla IoT Local Protocol Bridge

A Python bridge that communicates with Ayla IoT devices over the local network using the Ayla LAN protocol (AES-128-CBC encrypted, HMAC-SHA256 signed). Exposes a simple REST API for external consumers like SmartThings Edge drivers or home automation systems.

Currently tested with the **APC Smart SurgeArrest** (PH6U4X32) by Schneider Electric.

## Origin & Credits

This project is a fork of [jakecrowley/AylaLocalAPI](https://github.com/jakecrowley/AylaLocalAPI) by **Jake Crowley**, who reverse-engineered the Ayla IoT local LAN protocol — including the key exchange, AES-128-CBC encryption, and HMAC-SHA256 signing. His original work established the core protocol implementation (`AylaEncryption.py`, `AylaAPI.py`, `get_devices.py`) and documented the [Ayla IoT RSA key exchange](Ayla%20IoT%20RSA%20key%20exchange.md) process.

This fork extends the original with:
- **REST bridge API** (`/api/health`, `/api/status`, `/api/command`) for external consumers
- **Physical button state detection** — POST for initial registration, PUT with `notify=1` every 10s keep-alive (matching the official APC phone app's protocol)
- **IP rediscovery** — automatic subnet scan when a device's IP changes (e.g., DHCP lease renewal)
- **Container deployment** with host networking for Raspberry Pi — k3s (via a private registry) or plain Podman/Docker
- **mDNS advertisement** (`_ayla-bridge._tcp`) for automatic discovery
- **Threaded HTTP server** to handle concurrent requests
- **Property value caching** with immediate update on commands

## How It Works

```
APC Device ◄──Ayla LAN Protocol──► Python Bridge ◄──REST API──► Consumer
(192.168.1.25)    (port 80)        (<node IP>:10275)            (Edge Driver, curl, etc.)
```

1. Bridge sends POST to device's `/local_reg.json` to register (triggers key exchange)
2. Device initiates key exchange — bridge derives AES session keys from shared `lanip_key`
3. Bridge sends PUT with `notify=1` every 10s to maintain the session
4. Device pushes encrypted property updates (including physical button toggles) via datapoint POSTs
5. Bridge decrypts and caches property values, serves them via REST API
6. External consumers send commands via `POST /api/command`, bridge encrypts and queues them

## Prerequisites

- **APC Smart SurgeArrest** (or other Ayla IoT device) set up via the official app
- **Python 3.11+**, or a container runtime (**Podman** or Docker), optionally with **k3s**
- **Ayla cloud credentials** — needed once to retrieve `devices.json` with the device's `lanip_key`

## Quick Start

### 1. Retrieve Device Credentials

The bridge needs a `devices.json` file containing your device's DSN, IP, encryption keys, and properties. There are two ways to get it:

**Option A: Automatic (container)** — Set `APC_EMAIL` and `APC_PASSWORD` in your environment. The bridge will fetch `devices.json` from the Ayla cloud on first startup if the file doesn't exist.

**Option B: Manual** — Run `get_devices.py` yourself:

```bash
pip install -r requirements.txt
python src/get_devices.py <email> <password>
```

Either way, the cloud is only contacted once. The `lanip_key` in `devices.json` never changes unless you factory reset the device.

### 2. Deploy to k3s (Recommended)

On a k3s node with Podman, from the repo root:

```bash
./deploy.sh
```

See [k3s Deployment](#k3s-deployment) for what this does and what it expects.

### 3. Run with Podman or Docker

```bash
podman build -t ayla-bridge .
podman run -d --name ayla-bridge --network host --restart unless-stopped \
  -e BIND_IP=192.168.1.8 -e BIND_PORT=10275 \
  -e DEVICES_PATH=/app/data/devices.json \
  -v "$PWD/json:/app/data" \
  ayla-bridge
```

(`docker` works the same way.) Set `BIND_IP` to your host's LAN IP.

> **Note:** host networking is required — the device connects back to the bridge IP, which must be routable from the device's perspective.

### 4. Run Directly

```bash
python src/main.py --bind 192.168.1.8 --port 10275
```

### Environment Variables

| Variable       | Default          | Description                                      |
|----------------|------------------|--------------------------------------------------|
| `BIND_IP`      | *(auto-detect)*  | IP address for the bridge to listen on           |
| `BIND_PORT`    | `10275`          | Port for the bridge REST API                     |
| `DEVICES_PATH` | `../json/devices.json` | Path to device credentials file            |
| `SUBNET`       | *(from device IP)* | Subnet prefix for IP rediscovery (e.g., `192.168.1`) |
| `APC_EMAIL`    | *(none)*         | Ayla cloud email — if set with `APC_PASSWORD`, auto-fetches `devices.json` on first run |
| `APC_PASSWORD`  | *(none)*        | Ayla cloud password                              |

### 5. Verify

```bash
curl http://192.168.1.8:10275/api/health
# {"ok": true, "devices": 1, "uptime": 42}

curl http://192.168.1.8:10275/api/status
# {"devices": [{"dsn": "AC000W004147567", "connected": true, "properties": {...}}]}
```

## REST API

| Endpoint              | Method | Description                        |
|-----------------------|--------|------------------------------------|
| `/api/health`         | GET    | Bridge status and device count     |
| `/api/status`         | GET    | All devices with cached properties |
| `/api/status/<dsn>`   | GET    | Single device properties           |
| `/api/command`        | POST   | Send property change to device     |

### Command Example

```bash
# Turn on outlet 1
curl -X POST http://192.168.1.8:10275/api/command \
  -H "Content-Type: application/json" \
  -d '{"device": "AC000W004147567", "property": "outlet1", "value": 1}'
```

### Status Response

```json
{
  "dsn": "AC000W004147567",
  "name": "Sun Room Smart Surge Protector",
  "lan_ip": "192.168.1.25",
  "connected": true,
  "properties": {
    "outlet1": 1,
    "outlet2": 0,
    "outlet3": 0,
    "usb_charger1": 1,
    "usb_charger2": 1,
    "led": 1,
    "led_dim_level": 100
  }
}
```

## APC Smart SurgeArrest Properties

| Property         | Type    | Description                          |
|------------------|---------|--------------------------------------|
| `outlet1`        | boolean | Switched outlet 1 (0=off, 1=on)     |
| `outlet2`        | boolean | Switched outlet 2                    |
| `outlet3`        | boolean | Switched outlet 3                    |
| `usb_charger1`   | boolean | USB charger port 1                   |
| `usb_charger2`   | boolean | USB charger port 2                   |
| `led`            | boolean | Indicator LED on/off                 |
| `led_dim_level`  | integer | LED brightness (0–100)               |

> The PH6U4X32 has 6 physical outlets but only 3 are individually switchable. The other 3 are always-on surge-protected outlets.

## File Structure

```
AylaLocalAPI/
├── src/
│   ├── AylaAPI.py          # HTTP server, Ayla protocol handler, REST API
│   ├── AylaEncryption.py   # AES-128-CBC + HMAC-SHA256 crypto (original)
│   ├── get_devices.py       # One-time Ayla cloud auth to retrieve devices.json
│   └── main.py             # Entry point, keep-alive loop, mDNS registration
├── json/
│   └── devices.json        # Device credentials (gitignored)
├── Dockerfile
├── build-image.sh          # Build, push to registry, save tar, roll the k3s deployment
├── deploy.sh               # Repo check + devices.json sync, then build-image.sh
├── requirements.txt
└── Ayla IoT RSA key exchange.md
```

## k3s Deployment

The bridge runs in k3s as the `ayla-bridge` deployment (namespace `smart-home`) with host networking, so it binds to the IP of whichever node it lands on (`BIND_IP` comes from the pod's `status.hostIP`). A `LoadBalancer` service also exposes port `10275` on every node IP, so consumers such as the SmartThings Edge driver can use any node address.

### `deploy.sh`

1. Fetches `origin` and stops if the checkout is behind (run `git pull` first). Uncommitted changes are listed as a warning.
2. Validates `json/devices.json` and, if it differs, copies it to the live data folder the pod mounts (`/srv/k3s-data/storage/AylaLocalAPI/data`), keeping the last 3 copies as `devices.json.bak-*`.
3. Runs `build-image.sh`.

### `build-image.sh`

1. Checks that this host can reach the deployment with `kubectl` *before* building.
2. Builds the image with Podman (or Docker), tagged `YYYYMMDD-HHMMSS-<git sha>`.
3. Saves a tar copy to `/srv/k3s-data/images/ayla-bridge/` (last 3 kept).
4. Pushes it to the cluster registry (`10.43.0.50:5000`, its fixed cluster IP: reachable from the Pis only, not from the home network).
5. Updates the `image:` in the deployment manifest (`/srv/k3s-data/manifests/apps/ayla-bridge.yaml`) to `registry.local/ayla-bridge:<tag>` and applies it; k3s pulls the new image and restarts the pod.
6. Prunes the registry to the last 3 tags (matching the deployment's `revisionHistoryLimit: 3`) and cleans up old local images.

### Requirements on the node running the scripts

- Podman, and `/srv/k3s-data` mounted (shared over NFS between the nodes)
- A kubeconfig at `/etc/rancher/k3s/k3s.yaml` (used through `sudo k3s kubectl`)
- `/etc/rancher/k3s/registries.yaml` on every node, mapping `registry.local` to the registry:
  ```yaml
  mirrors:
    registry.local:
      endpoint:
        - "http://10.43.0.50:5000"
  ```
- A GitHub SSH key, for the repo check in `deploy.sh`

### Overrides

Every path and address above is a default that can be overridden with an environment variable, e.g. `KEEP=5 ./deploy.sh` or `REGISTRY_PUSH=10.43.0.50:5000 ./build-image.sh`:

| Variable        | Default                                            |
|-----------------|----------------------------------------------------|
| `IMAGE_NAME`    | `ayla-bridge`                                      |
| `IMAGE_DIR`     | `/srv/k3s-data/images/ayla-bridge`                 |
| `REGISTRY_PUSH` | `10.43.0.50:5000`                                  |
| `REGISTRY_PULL` | `registry.local`                                   |
| `MANIFEST`      | `/srv/k3s-data/manifests/apps/ayla-bridge.yaml`    |
| `NAMESPACE`     | `smart-home`                                       |
| `DEPLOYMENT`    | `ayla-bridge`                                      |
| `KEEP`          | `3` (tar copies and registry tags)                 |
| `LIVE_DIR`      | `/srv/k3s-data/storage/AylaLocalAPI/data` (`deploy.sh`) |
| `KEEP_BAK`      | `3` (`devices.json` backups, `deploy.sh`)          |

### Rolling back

```bash
sudo k3s kubectl rollout undo deployment/ayla-bridge -n smart-home
```

Then update the `image:` in the manifest to the tag that is running, so the manifest stays the source of truth.

## Device IP Rediscovery

If a device's IP address changes (e.g., DHCP lease renewal, router reboot), the bridge automatically rediscovers it:

1. Keep-alive pings fail 3 consecutive times
2. Bridge scans the subnet (derived from the device's last known IP) on port 80
3. For each host with port 80 open, bridge sends a registration request
4. Device responds with a key exchange — bridge matches the `key_id` to confirm identity
5. `lan_ip` is updated in memory and normal operation resumes

The subnet can be overridden via the `SUBNET` environment variable or `--subnet` CLI argument (e.g., `192.168.1`). If not set, it's derived from the device's last known IP.

The key exchange provides cryptographic identity verification — the bridge will never accidentally connect to the wrong device.

> **Tip:** For the most reliable setup, assign a DHCP reservation on your router for the device's MAC address. Rediscovery is a safety net, not a replacement for stable addressing.

## Physical Button State Detection

A key discovery in this fork: the device only reports physical button toggles when the bridge maintains a session using the same protocol as the official APC phone app:

1. **POST** `/local_reg.json` with `notify=0` — initial registration, triggers key exchange
2. **PUT** `/local_reg.json` with `notify=1` every 10 seconds — keep-alive

Without the PUT keep-alive (or using POST for both), the device establishes a session and responds to commands but never pushes state changes for physical button presses.

## Adding Devices

The bridge manages all APC devices registered to your Ayla cloud account. `devices.json` contains the credentials for every device — it's fetched once and reused.

### First Device

1. Set up the APC device via the official APC app (handles WiFi provisioning and Ayla cloud registration)
2. Retrieve credentials using one of:
   - **Auto-fetch**: Set `APC_EMAIL` and `APC_PASSWORD` env vars, start the bridge — `devices.json` is created automatically
   - **Manual**: Run `python src/get_devices.py <email> <password>`
3. Start (or restart) the bridge

### Adding Another Device

1. Set up the new APC device via the official APC app
2. Delete the existing `devices.json`:
   ```bash
   rm json/devices.json
   ```
3. Re-fetch credentials (pulls **all** devices from the account in one call):
   - **Auto-fetch**: Restart the bridge — it detects the missing file and re-fetches
   - **Manual**: Run `python src/get_devices.py <email> <password>`
4. Restart the bridge — it picks up all devices from the updated file. On k3s, run `./deploy.sh`, which copies the new `json/devices.json` to the live data folder and restarts the bridge.

> **Note:** `get_devices.py` always retrieves every device on the account. Deleting and re-fetching is safe — existing device credentials (including `lanip_key`) don't change.

### What's in `devices.json`

Each device entry contains:
- `dsn` — device serial number (permanent)
- `lan_ip` — current LAN IP (may change; bridge handles this via [rediscovery](#device-ip-rediscovery))
- `lanip_key` — shared secret for AES encryption (permanent unless factory reset)
- `properties` — full property list with names, types, and initial values

## Known Limitations

- **Phone app conflict** — Running the APC phone app simultaneously causes the device to flood repeated datapoints, which can overwhelm the bridge. The phone app becomes redundant once local control is working.
- **Session persistence** — If the bridge restarts, session keys are lost. The bridge re-registers on startup and the device re-initiates key exchange.
- **Rediscovery scan time** — Subnet scan probes up to 254 hosts with a 0.3s timeout each. Worst case ~76 seconds if the device is offline entirely.
- **Single device type tested** — Only verified with APC Smart SurgeArrest (PH6U4X32). Other Ayla IoT devices may work but are untested.

## SmartThings Integration

This bridge was built to support a [SmartThings Edge driver](https://github.com/tgift00/SmartThings-Integration) that creates parent + child devices for each surge protector, with individual control of outlets, USB ports, and LED from SmartThings, Alexa, and Google Home.

## License

MIT
