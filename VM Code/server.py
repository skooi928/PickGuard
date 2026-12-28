"""PickGuard backend: MQTT subscriber + SQLite storage + REST API + dashboard host.

Run from this folder:
    uvicorn server:app --host 0.0.0.0 --port 8000
"""

import asyncio
import json
import os
import sqlite3
import threading
import time
import urllib.parse
import urllib.request
from contextlib import asynccontextmanager, closing
from datetime import datetime, timezone
from pathlib import Path

import paho.mqtt.client as mqtt
from fastapi import FastAPI, Query, Request
from fastapi.responses import FileResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles

BASE_DIR = Path(__file__).resolve().parent


def _load_env_file() -> None:
    """Load KEY=VALUE lines from .env next to this file. Real env vars win."""
    env_path = BASE_DIR / ".env"
    if not env_path.is_file():
        return
    for line in env_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip().strip('"').strip("'")
        if key and key not in os.environ:
            os.environ[key] = value


_load_env_file()

# ---- Settings: set them in the environment or in .env (never in this file) --
MQTT_HOST = os.environ.get("MQTT_HOST", "34-142-175-185.sslip.io")
MQTT_PORT = int(os.environ.get("MQTT_PORT", "8883"))
MQTT_USERNAME = os.environ.get("MQTT_USERNAME", "pickguard")
MQTT_PASSWORD = os.environ.get("MQTT_PASSWORD", "")
MQTT_TOPIC = os.environ.get("MQTT_TOPIC", "pickguard/alerts")
MQTT_CA_CERTS = os.environ.get("MQTT_CA_CERTS", "/etc/ssl/certs/ca-certificates.crt")

if not MQTT_PASSWORD:
    raise RuntimeError(
        "MQTT_PASSWORD is not set. Set it in the environment or in .env next to server.py."
    )

DB_PATH = os.environ.get("DB_PATH", str(BASE_DIR / "alerts.db"))

_db_lock = threading.Lock()

# ---- Live update: open dashboard pages wait here for a new alert ------------
_sse_queues: set[asyncio.Queue] = set()
_event_loop: asyncio.AbstractEventLoop | None = None


def notify_clients() -> None:
    """Call from the MQTT thread after an alert is saved."""
    if _event_loop is not None:
        _event_loop.call_soon_threadsafe(_broadcast_update)


def _broadcast_update() -> None:
    for queue in list(_sse_queues):
        try:
            queue.put_nowait("new_alert")
        except asyncio.QueueFull:
            pass


# ---- Database ----------------------------------------------------------------
def get_connection() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    with _db_lock, closing(get_connection()) as conn:
        conn.execute(
            """CREATE TABLE IF NOT EXISTS alerts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                event TEXT NOT NULL,
                latitude REAL NOT NULL,
                longitude REAL NOT NULL,
                timestamp TEXT,
                received_at TEXT NOT NULL
            )"""
        )
        # Add columns for older databases.
        columns = {row["name"] for row in conn.execute("PRAGMA table_info(alerts)")}
        if "model" not in columns:
            conn.execute("ALTER TABLE alerts ADD COLUMN model TEXT")
        if "area" not in columns:
            conn.execute("ALTER TABLE alerts ADD COLUMN area TEXT")
        conn.commit()


def save_alert(
    event: str,
    latitude: float,
    longitude: float,
    timestamp,
    model: str | None = None,
    area: str | None = None,
) -> None:
    received_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with _db_lock, closing(get_connection()) as conn:
        conn.execute(
            "INSERT INTO alerts (event, latitude, longitude, timestamp, received_at, model, area) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            (event, latitude, longitude, timestamp, received_at, model, area),
        )
        conn.commit()


# ---- Reverse geocoding: coordinate -> area name (for example "Gelugor") ----
_geocode_cache: dict[tuple[float, float], str | None] = {}
_geocode_lock = threading.Lock()
_geocode_last = 0.0


def reverse_geocode(latitude: float, longitude: float) -> str | None:
    """Ask OpenStreetMap Nominatim for a short area name near the coordinate."""
    global _geocode_last
    key = (round(latitude, 5), round(longitude, 5))
    with _geocode_lock:
        if key in _geocode_cache:
            return _geocode_cache[key]
    area = None
    try:
        # Nominatim allows one request per second.
        with _geocode_lock:
            wait = 1.1 - (time.monotonic() - _geocode_last)
            if wait > 0:
                time.sleep(wait)
            _geocode_last = time.monotonic()
        query = urllib.parse.urlencode(
            {
                "format": "jsonv2",
                "lat": f"{latitude:.6f}",
                "lon": f"{longitude:.6f}",
                "zoom": 16,
                "addressdetails": 1,
            }
        )
        request = urllib.request.Request(
            f"https://nominatim.openstreetmap.org/reverse?{query}",
            headers={"User-Agent": "PickGuardDashboard/1.0"},
        )
        with urllib.request.urlopen(request, timeout=5) as response:
            data = json.loads(response.read().decode("utf-8"))
        address = data.get("address", {})
        for field in (
            "suburb",
            "village",
            "neighbourhood",
            "quarter",
            "city_district",
            "town",
            "city",
            "municipality",
            "county",
            "state",
        ):
            value = address.get(field)
            if value:
                area = str(value)
                break
    except Exception as exc:  # network errors must not block alert saving
        print(f"Reverse geocoding failed: {exc}", flush=True)
    with _geocode_lock:
        _geocode_cache[key] = area
    return area


def backfill_areas() -> None:
    """Fill area names for old alerts that have none yet."""
    with _db_lock, closing(get_connection()) as conn:
        rows = conn.execute(
            "SELECT id, latitude, longitude FROM alerts WHERE area IS NULL ORDER BY id DESC"
        ).fetchall()
    for row in rows:
        area = reverse_geocode(row["latitude"], row["longitude"])
        if area:
            with _db_lock, closing(get_connection()) as conn:
                conn.execute("UPDATE alerts SET area = ? WHERE id = ?", (area, row["id"]))
                conn.commit()


# ---- MQTT subscriber ---------------------------------------------------------
def on_connect(client, userdata, flags, reason_code, properties) -> None:
    if reason_code == 0:
        print(f"Connected to MQTT broker, subscribing to {MQTT_TOPIC}", flush=True)
        client.subscribe(MQTT_TOPIC, qos=1)
    else:
        print(f"MQTT connect failed: {reason_code}", flush=True)


def on_message(client, userdata, message) -> None:
    try:
        data = json.loads(message.payload.decode("utf-8"))
        event = str(data.get("event", "unknown"))
        latitude = float(data["latitude"])
        longitude = float(data["longitude"])
        timestamp = data.get("timestamp")
        raw_model = data.get("model")
        model = str(raw_model).strip()[:40] if raw_model else None
    except (ValueError, KeyError, TypeError) as exc:
        print(f"Ignored invalid message on {message.topic}: {exc}", flush=True)
        return
    area = reverse_geocode(latitude, longitude)
    save_alert(event, latitude, longitude, timestamp, model, area)
    notify_clients()
    print(
        f"Saved alert: {event} ({model or 'unknown phone'}) at {latitude:.6f}, "
        f"{longitude:.6f} ({area or 'unknown area'})",
        flush=True,
    )


def start_mqtt() -> mqtt.Client:
    client = mqtt.Client(
        mqtt.CallbackAPIVersion.VERSION2,
        client_id="pickguard-backend",
    )
    client.username_pw_set(MQTT_USERNAME, MQTT_PASSWORD)
    client.tls_set(ca_certs=MQTT_CA_CERTS)
    client.on_connect = on_connect
    client.on_message = on_message
    client.connect_async(MQTT_HOST, MQTT_PORT, keepalive=60)
    client.loop_start()  # also reconnects automatically if the broker restarts
    return client


# ---- App ---------------------------------------------------------------------
init_db()
mqtt_client = start_mqtt()


@asynccontextmanager
async def lifespan(app: FastAPI):
    global _event_loop
    _event_loop = asyncio.get_running_loop()
    threading.Thread(target=backfill_areas, daemon=True).start()
    yield


app = FastAPI(title="PickGuard API", lifespan=lifespan)


@app.get("/api/alerts")
def list_alerts(limit: int = Query(50, ge=1, le=500)):
    with closing(get_connection()) as conn:
        rows = conn.execute(
            "SELECT id, event, latitude, longitude, timestamp, received_at, model, area "
            "FROM alerts ORDER BY id DESC LIMIT ?",
            (limit,),
        ).fetchall()
    return [dict(row) for row in rows]


@app.get("/api/events")
async def alert_events(request: Request):
    """Server-Sent Events stream. Sends one message each time an alert is saved."""
    queue: asyncio.Queue = asyncio.Queue(maxsize=10)
    _sse_queues.add(queue)

    async def stream():
        try:
            yield ": connected\n\n"
            while True:
                if await request.is_disconnected():
                    break
                try:
                    event = await asyncio.wait_for(queue.get(), timeout=25)
                    yield f"data: {event}\n\n"
                except asyncio.TimeoutError:
                    yield ": ping\n\n"  # keeps the connection open through nginx
        finally:
            _sse_queues.discard(queue)

    return StreamingResponse(
        stream(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "X-Accel-Buffering": "no",
        },
    )


# ---- Dashboard: Flutter web build copied into ./web ---------------------------
WEB_DIR = BASE_DIR / "web"
if WEB_DIR.is_dir():
    app.mount("/", StaticFiles(directory=WEB_DIR, html=True), name="web")
else:
    @app.get("/")
    def dashboard():
        return FileResponse(BASE_DIR / "index.html")
