/*
============================================================================
PickGuard - BLE Pickpocket / Separation Alarm with GPS & MQTT Confirmation
============================================================================
Board : Cytron Maker Feather AIoT S3 (ESP32-S3)
Core : Arduino-ESP32 3.x (uses ledcAttach / ledcWrite PWM volume)
Libraries: Adafruit NeoPixel, PubSubClient (install from the Library Manager)
============================================================================
*/

// ============================================================================
// 1. LIBRARIES

// ============================================================================
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <esp_gap_ble_api.h>
#include <Preferences.h>
#include <Adafruit_NeoPixel.h>
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <PubSubClient.h>
#include <math.h>
#include <time.h>
#include <string.h>
#include "secrets.h"  // Wi-Fi, MQTT password and CA certificate (not in git)

// ============================================================================
// 2. USER SETTINGS & PINS

// ============================================================================
#define BTN_PIN 3  // Built-in button: Arm / Disarm (active LOW)
#define BTN_NO_PIN 39  // External '-' button: No, false alarm (active LOW)
#define BTN_YES_PIN 38  // External '+' button: Yes, confirm pickpocketing (active LOW)
#define BUZZER_PIN 12  // Onboard passive piezo buzzer
#define LED_PIN 2  // Onboard NeoPixel RGB LED
String bleName = "PickGuard";
String phoneModel = "";  // set by the iOS app over Bluetooth: "MODEL:iPhone 15 Pro"

// ---- MQTT topic (Wi-Fi, broker password and CA certificate are in secrets.h) -
const char* MQTT_TOPIC = "pickguard/alerts";

// ---- Default tuning (configurable from the iOS app) ------------------------
const float DEFAULT_LIMIT_M = 1.5;  // proximity alert distance in metres
const int DEFAULT_TX_1M = -59;  // RSSI measured at 1 m
const float PATH_LOSS_N = 3.0;  // 2.0 = open air, 2.5-3.5 = pockets/bags
const float DEFAULT_HOME_RADIUS_M = 50.0;  // auto-arm beyond this radius from home
const int DEFAULT_ESP_VOLUME = 100;  // 0 = muted, 100 = max buzzer volume

// ---- Timing ----------------------------------------------------------------
const unsigned long RSSI_POLL_MS = 200;
const unsigned long TELEMETRY_MS = 500;
const unsigned long DISTANCE_CONFIRM_MS = 1000;
const unsigned long LOST_GRACE_MS = 4000;
const float RETURN_FACTOR = 0.85;
const unsigned long BUTTON_DEBOUNCE_MS = 250;
const unsigned long WIFI_RETRY_MS = 10000;
const unsigned long MQTT_RETRY_MS = 5000;
const unsigned long MQTT_PUBLISH_RETRY_MS = 5000;

// ---- BLE UUIDs -------------------------------------------------------------
#define SERVICE_UUID "4fafc201-1fb5-459e-8fcc-c5c9c331914b"
#define CHAR_STATUS_UUID "828917c1-ea55-4d4a-a66e-fd202cea0645"  // READ | NOTIFY
#define CHAR_CMD_UUID "9a48ecba-2e92-432f-8d0a-2e5714c30101"  // WRITE | WRITE_NR

// ============================================================================
// 3. GLOBAL STATE

// ============================================================================
enum State {
  ST_DISARMED,
  ST_ARMED,
  ST_ALARM_DISTANCE,
  ST_ALARM_LOST,
  ST_ALARM_CONFIRMED
};

enum GeoZone {
  ZONE_UNKNOWN,
  ZONE_HOME,
  ZONE_AWAY
};

const char* stateName(State s) {
  switch (s) {
    case ST_DISARMED: return "DISARMED";
    case ST_ARMED: return "ARMED";
    case ST_ALARM_DISTANCE: return "ALARM_DISTANCE";
    case ST_ALARM_LOST: return "ALARM_LOST";
    case ST_ALARM_CONFIRMED: return "ALARM_CONFIRMED";
  }
  return "?";
}

Adafruit_NeoPixel pixel(1, LED_PIN, NEO_GRB + NEO_KHZ800);
Preferences prefs;
BLECharacteristic* pStatusChar;
BLECharacteristic* pCmdChar;
WiFiClientSecure mqttTransport;
PubSubClient mqttClient(mqttTransport);
State state = ST_DISARMED;
// Persistent settings (loaded from flash in setup)
float limitMeters;
int txPower1m;
double homeLat = 0.0;
double homeLon = 0.0;
bool homeSet = false;
float homeRadiusM = DEFAULT_HOME_RADIUS_M;
int espVolume = DEFAULT_ESP_VOLUME;  // 0 to 100 (steps of 20)
// Live GPS state from iPhone
volatile double curLat = 0.0;
volatile double curLon = 0.0;
volatile long long curLocationTimestamp = 0;
volatile bool hasGps = false;
volatile bool gpsNew = false;
double homeDistM = -1.0;
GeoZone geoZone = ZONE_UNKNOWN;
// Deferred commands from BLE task to main loop()
volatile int pendingArmCmd = -1;
volatile bool pendingCalibrate = false;
volatile bool pendingSettingsSave = false;
volatile bool pendingHomeEval = false;
volatile bool pendingVolPreview = false;
volatile bool pendingConfirmationAck = false;
volatile bool pendingBluetoothNameChange = false;
String pendingBluetoothName;
volatile bool pendingPhoneModelChange = false;
String pendingPhoneModel;
bool pendingIncidentPublish = false;
double incidentLat = 0.0;
double incidentLon = 0.0;
long long incidentLocationTimestamp = 0;
// BLE & RSSI state
volatile bool bleConnected = false;
volatile bool rssiNew = false;
volatile int rawRssi = -60;
esp_bd_addr_t remoteAddr;
// RSSI filtering
const int MEDIAN_N = 5;
int rssiWin[MEDIAN_N];
int winIdx = 0, winCount = 0;
float rssiSmooth = -60;
bool haveSmooth = false;
float distanceM = -1;
// Timers
unsigned long lastPoll = 0, lastTelemetry = 0, lastToggle = 0;
unsigned long lastBtnArm = 0, lastBtnNo = 0, lastBtnYes = 0;
unsigned long lastWiFiAttempt = 0, lastMqttAttempt = 0, lastMqttPublishAttempt = 0;
unsigned long outsideSince = 0;
unsigned long lostSince = 0;
bool alarmPhase = false;

void setState(State s);

// ============================================================================
// 4. HELPERS: LED, NON-LINEAR PIEZO VOLUME, SETTINGS, HAVERSINE GPS

// ============================================================================
void setLED(uint8_t r, uint8_t g, uint8_t b) {
  pixel.setPixelColor(0, pixel.Color(r, g, b));
  pixel.show();
}

// Drives the onboard passive piezo buzzer on GPIO 12 with audible volume steps
void playToneVol(int freq) {
  if (espVolume <= 0 || freq <= 0) {
    ledcWrite(BUZZER_PIN, 0);
    return;
  }
  uint8_t duty = 128;  // 100% = 50% square-wave duty cycle (max piezo output)
  int actualFreq = freq;
  if (espVolume <= 20) {
    duty = 1;  // 0.4% pulse width
    actualFreq = freq / 3;  // Detune away from piezo resonance (very quiet)
  } else if (espVolume <= 40) {
    duty = 3;  // 1.2% pulse width
    actualFreq = freq / 2;  // Soft off-resonance tone
  } else if (espVolume <= 60) {
    duty = 10;  // 3.9% pulse width (moderate)
  } else if (espVolume <= 80) {
    duty = 35;  // 13.7% pulse width (loud)
  }
  ledcWrite(BUZZER_PIN, 0);
  ledcChangeFrequency(BUZZER_PIN, actualFreq, 8);
  ledcWrite(BUZZER_PIN, duty);
}

void stopToneVol() {
  ledcWrite(BUZZER_PIN, 0);
}

void beep(int freq, int ms) {
  playToneVol(freq);
  delay(ms);
  stopToneVol();
}

// Click feedback for the Yes / No buttons. It uses playToneVol(), so it follows
// the volume setting, and it is loud and long enough to hear over the alarm.
// Call it AFTER handleAlarmResponse(), because setState() stops the tone.
void playClickFeedback(bool confirmed) {
  if (confirmed) {
    beep(2500, 45);  // Yes: two rising beeps
    delay(25);
    beep(3200, 70);
  } else {
    beep(1400, 90);  // No: one low beep
  }
}

void showIdleLED() {
  if (state == ST_DISARMED) setLED(0, 0, 60);  // blue = disarmed
  if (state == ST_ARMED) setLED(0, 200, 0);  // green = armed and safe
  if (state == ST_ALARM_CONFIRMED) setLED(255, 90, 0);  // orange = confirmed, awaiting phone authentication
}

void loadSettings() {
  prefs.begin("pickguard", false);
  limitMeters = prefs.getFloat("limit", DEFAULT_LIMIT_M);
  txPower1m = prefs.getInt("tx1m", DEFAULT_TX_1M);
  homeLat = prefs.getDouble("hlat", 0.0);
  homeLon = prefs.getDouble("hlon", 0.0);
  homeSet = prefs.getBool("hset", false);
  homeRadiusM = prefs.getFloat("hrad", DEFAULT_HOME_RADIUS_M);
  espVolume = constrain(prefs.getInt("vol", DEFAULT_ESP_VOLUME), 0, 100);
  bleName = prefs.getString("bleName", "PickGuard");
  phoneModel = prefs.getString("model", "");
  // Remove old Wi-Fi credentials saved by earlier firmware versions.
  prefs.remove("wssid");
  prefs.remove("wpass");
}

void saveSettings() {
  prefs.putFloat("limit", limitMeters);
  prefs.putInt("tx1m", txPower1m);
  prefs.putDouble("hlat", homeLat);
  prefs.putDouble("hlon", homeLon);
  prefs.putBool("hset", homeSet);
  prefs.putFloat("hrad", homeRadiusM);
  prefs.putInt("vol", espVolume);
  prefs.putString("model", phoneModel);
}

double calcDistanceMeters(double lat1, double lon1, double lat2, double lon2) {
  const double R = 6371000.0;
  double dLat = (lat2 - lat1) * DEG_TO_RAD;
  double dLon = (lon2 - lon1) * DEG_TO_RAD;
  double a = sin(dLat * 0.5) * sin(dLat * 0.5) +
             cos(lat1 * DEG_TO_RAD) * cos(lat2 * DEG_TO_RAD) *
               sin(dLon * 0.5) * sin(dLon * 0.5);
  double c = 2.0 * atan2(sqrt(a), sqrt(1.0 - a));
  return R * c;
}

// ============================================================================
// 5. RSSI FILTER, DISTANCE ESTIMATION & BLE TELEMETRY

// ============================================================================
void resetFilter() {
  winCount = 0;
  winIdx = 0;
  haveSmooth = false;
  distanceM = -1;
}

float rssiToDistance(float rssi) {
  float d = powf(10.0f, ((float)txPower1m - rssi) / (10.0f * PATH_LOSS_N));
  return constrain(d, 0.1f, 50.0f);
}

void pushRssi(int r) {
  rssiWin[winIdx] = r;
  winIdx = (winIdx + 1) % MEDIAN_N;
  if (winCount < MEDIAN_N) winCount++;
  int tmp[MEDIAN_N];
  for (int i = 0; i < winCount; i++) tmp[i] = rssiWin[i];
  for (int i = 1; i < winCount; i++) {
    int key = tmp[i], j = i - 1;
    while (j >= 0 && tmp[j] > key) {
      tmp[j + 1] = tmp[j];
      j--;
    }
    tmp[j + 1] = key;
  }
  int median = tmp[winCount / 2];
  rssiSmooth = haveSmooth ? (0.7f * rssiSmooth + 0.3f * median) : (float)median;
  haveSmooth = true;
  distanceM = rssiToDistance(rssiSmooth);
}

// Format: STATE,dist,rssi,limit,tx1m,hrad,hset,hdist,vol
void notifyTelemetry() {
  char buf[112];
  snprintf(buf, sizeof(buf),
           "%s,%.2f,%d,%.1f,%d,%.0f,%d,%.1f,%d",
           stateName(state),
           haveSmooth ? distanceM : -1.0f,
           haveSmooth ? (int)lroundf(rssiSmooth) : 0,
           limitMeters,
           txPower1m,
           homeRadiusM,
           homeSet ? 1 : 0,
           homeDistM,
           espVolume);
  pStatusChar->setValue(buf);
  if (bleConnected) {
    pStatusChar->notify();
  }
}

void giveVolumeFeedback() {
  Serial.printf("ESP32 Buzzer Volume -> %d%%\n", espVolume);
  if (espVolume <= 0) {
    stopToneVol();
    // White flash confirms Mute (0%) even without buzzer sound
    setLED(200, 200, 200);
    delay(150);
    showIdleLED();
  } else if (state == ST_DISARMED || state == ST_ARMED) {
    // 120 ms preview chirp at the newly selected volume
    beep(2800, 120);
  }
}

void queueIncidentConfirmation() {
  if (!hasGps || curLocationTimestamp <= 0) {
    Serial.println("Cannot publish confirmation: no timestamped phone location received.");
    return;
  }
  incidentLat = curLat;
  incidentLon = curLon;
  incidentLocationTimestamp = curLocationTimestamp;
  pendingIncidentPublish = true;
  lastMqttPublishAttempt = 0;
  Serial.println("Pickpocket confirmation queued for MQTT.");
}

void handleAlarmResponse(bool confirmed) {
  if (state != ST_ALARM_DISTANCE && state != ST_ALARM_LOST) return;
  if (confirmed) {
    queueIncidentConfirmation();
    setState(ST_ALARM_CONFIRMED);
  } else {
    Serial.println("Alarm marked as a false alarm.");
    setState(ST_DISARMED);
  }
}

void connectWiFi() {
  if (strlen(WIFI_SSID) == 0) {
    Serial.println("No Wi-Fi SSID set in the sketch.");
    return;
  }
  Serial.printf("Connecting to Wi-Fi \"%s\"...\n", WIFI_SSID);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
}

void maintainMqtt(unsigned long now) {
  if (WiFi.status() != WL_CONNECTED) {
    if (strlen(WIFI_SSID) > 0 && now - lastWiFiAttempt >= WIFI_RETRY_MS) {
      lastWiFiAttempt = now;
      connectWiFi();
    }
    return;
  }

  if (!mqttClient.connected() && now - lastMqttAttempt >= MQTT_RETRY_MS) {
    lastMqttAttempt = now;
    String clientId = "PickGuard-" + WiFi.macAddress();
    bool connected = strlen(MQTT_USERNAME) == 0
      ? mqttClient.connect(clientId.c_str())
      : mqttClient.connect(clientId.c_str(), MQTT_USERNAME, MQTT_PASSWORD);
    if (!connected) {
      Serial.printf("MQTT connection failed, state=%d\n", mqttClient.state());
    } else {
      Serial.println("Connected to MQTT broker.");
    }
  }

  if (mqttClient.connected()) mqttClient.loop();
}

void publishPendingIncident(unsigned long now) {
  if (!pendingIncidentPublish || !mqttClient.connected() ||
      now - lastMqttPublishAttempt < MQTT_PUBLISH_RETRY_MS) return;
  lastMqttPublishAttempt = now;

  time_t locationTime = (time_t)incidentLocationTimestamp;
  struct tm utcTime;
  char timestamp[25];
  if (gmtime_r(&locationTime, &utcTime) == nullptr ||
      strftime(timestamp, sizeof(timestamp), "%Y-%m-%dT%H:%M:%SZ", &utcTime) == 0) {
    Serial.println("Cannot publish confirmation: phone location timestamp is invalid.");
    pendingIncidentPublish = false;
    return;
  }

  char payload[256];
  if (phoneModel.length() > 0) {
    snprintf(payload, sizeof(payload),
             "{\"event\":\"pickpocket_confirmed\",\"latitude\":%.6f,"
             "\"longitude\":%.6f,\"timestamp\":\"%s\",\"model\":\"%s\"}",
             incidentLat, incidentLon, timestamp, phoneModel.c_str());
  } else {
    snprintf(payload, sizeof(payload),
             "{\"event\":\"pickpocket_confirmed\",\"latitude\":%.6f,"
             "\"longitude\":%.6f,\"timestamp\":\"%s\"}",
             incidentLat, incidentLon, timestamp);
  }
  if (mqttClient.publish(MQTT_TOPIC, payload)) {
    pendingIncidentPublish = false;
    Serial.printf("Published pickpocket confirmation to %s\n", MQTT_TOPIC);
  } else {
    Serial.println("MQTT publish failed; confirmation will be retried.");
  }
}

// ============================================================================
// 6. STATE MACHINE & GEOFENCE AUTO-ARM / AUTO-DISARM

// ============================================================================
void setState(State s) {
  if (s == state) return;
  state = s;
  alarmPhase = false;
  stopToneVol();
  outsideSince = 0;
  lostSince = 0;
  notifyTelemetry();
  showIdleLED();
}

bool armSystem() {
  if (state == ST_ALARM_CONFIRMED) return false;
  if (!bleConnected) {
    beep(400, 300);
    return false;
  }
  setState(ST_ARMED);
  beep(2000, 120);
  return true;
}

void disarmSystem() {
  if (state == ST_ALARM_CONFIRMED) return;
  setState(ST_DISARMED);
  beep(1000, 120);
}

void evaluateProximity(unsigned long now) {
  if (state == ST_ARMED) {
    if (distanceM > limitMeters) {
      if (outsideSince == 0) outsideSince = now;
      else if (now - outsideSince >= DISTANCE_CONFIRM_MS)
        setState(ST_ALARM_DISTANCE);
    } else {
      outsideSince = 0;
    }
  }
  else if (state == ST_ALARM_DISTANCE && distanceM < limitMeters * RETURN_FACTOR) {
    setState(ST_ARMED);
  }
}

void evaluateGeofence() {
  if (!hasGps || !homeSet) {
    homeDistM = -1.0;
    return;
  }
  homeDistM = calcDistanceMeters(curLat, curLon, homeLat, homeLon);
  GeoZone newZone = geoZone;
  if (homeDistM > homeRadiusM) {
    newZone = ZONE_AWAY;
  } else if (homeDistM < homeRadiusM * 0.80f || geoZone == ZONE_UNKNOWN) {
    newZone = ZONE_HOME;
  }
  if (newZone != geoZone) {
    geoZone = newZone;
    if (geoZone == ZONE_AWAY && state == ST_DISARMED && bleConnected) {
      armSystem();
    } else if (geoZone == ZONE_HOME && state != ST_DISARMED) {
      disarmSystem();
    }
  }
}

// ============================================================================
// 7. BLE SERVER (Telemetry + App Configuration, Volume & GPS Receiver)

// ============================================================================
static void gapHandler(esp_gap_ble_cb_event_t event, esp_ble_gap_cb_param_t* param) {
  if (event == ESP_GAP_BLE_READ_RSSI_COMPLETE_EVT &&
      param->read_rssi_cmpl.status == ESP_BT_STATUS_SUCCESS) {
    rawRssi = param->read_rssi_cmpl.rssi;
    rssiNew = true;
  }
}

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer* s, esp_ble_gatts_cb_param_t* param) override {
    memcpy(remoteAddr, param->connect.remote_bda, sizeof(esp_bd_addr_t));
    bleConnected = true;
  }
  void onDisconnect(BLEServer* s) override {
    bleConnected = false;
    BLEDevice::startAdvertising();
  }
};

class CmdCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* pChar) override {
    String val = pChar->getValue();
    val.trim();
    double lat = 0.0, lon = 0.0;
    if (val.startsWith("NAME:")) {
      String requestedName = val.substring(5);
      requestedName.trim();
      bool validName = requestedName.length() > 0 && requestedName.length() <= 20;
      for (size_t i = 0; validName && i < requestedName.length(); i++) {
        char c = requestedName.charAt(i);
        validName = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == ' ' || c == '_' || c == '-';
      }
      if (validName) {
        pendingBluetoothName = requestedName;
        pendingBluetoothNameChange = true;
      }
    } else if (val == "ARM:1") {
      pendingArmCmd = 1;
    } else if (val == "ARM:0") {
      pendingArmCmd = 0;
    } else if (val.startsWith("MODEL:")) {
      // Phone model name, for example "MODEL:iPhone 15 Pro".
      String requested = val.substring(6);
      requested.trim();
      String clean = "";
      for (size_t i = 0; i < requested.length() && clean.length() < 32; i++) {
        char c = requested.charAt(i);
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == ' ' || c == '-' || c == '+' ||
            c == '(' || c == ')' || c == '.') {
          clean += c;
        }
      }
      clean.trim();
      pendingPhoneModel = clean;
      pendingPhoneModelChange = true;
    } else if (val == "ACK_CONFIRMATION") {
      pendingConfirmationAck = true;
    } else if (val == "CAL") {
      pendingCalibrate = true;
    } else if (val.startsWith("VOL:")) {
      int newVol = constrain(val.substring(4).toInt(), 0, 100);
      espVolume = newVol;
      pendingSettingsSave = true;
      pendingVolPreview = true;
    } else if (val.startsWith("LIMIT:")) {
      float newLim = val.substring(6).toFloat();
      if (newLim >= 0.5f && newLim <= 20.0f) {
        limitMeters = newLim;
        pendingSettingsSave = true;
      }
    } else if (val.startsWith("HRAD:")) {
      float newRad = val.substring(5).toFloat();
      if (newRad >= 20.0f && newRad <= 500.0f) {
        homeRadiusM = newRad;
        pendingSettingsSave = true;
        pendingHomeEval = true;
      }
    } else if (val.startsWith("HOME:")) {
      if (sscanf(val.c_str() + 5, "%lf,%lf", &lat, &lon) == 2) {
        if (lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0 && (lat != 0.0 || lon != 0.0)) {
          homeLat = lat;
          homeLon = lon;
          homeSet = true;
          geoZone = ZONE_UNKNOWN;
          pendingSettingsSave = true;
          pendingHomeEval = true;
        }
      }
    } else if (val == "CLEAR_HOME") {
      homeSet = false;
      homeLat = 0.0;
      homeLon = 0.0;
      homeDistM = -1.0;
      geoZone = ZONE_UNKNOWN;
      pendingSettingsSave = true;
    } else if (val.startsWith("GPS:")) {
      long long timestamp = 0;
      if (sscanf(val.c_str() + 4, "%lf,%lf,%lld", &lat, &lon, &timestamp) == 3 &&
          lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0 &&
          (lat != 0.0 || lon != 0.0) && timestamp > 0) {
        curLat = lat;
        curLon = lon;
        curLocationTimestamp = timestamp;
        hasGps = true;
        gpsNew = true;
      }
    } else if (sscanf(val.c_str(), "%lf,%lf", &lat, &lon) == 2) {
      if (lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0 && (lat != 0.0 || lon != 0.0)) {
        curLat = lat;
        curLon = lon;
        curLocationTimestamp = (long long)time(nullptr);
        hasGps = true;
        gpsNew = true;
      }
    }
  }
};

void configureBLEAdvertising() {
  BLEAdvertising* adv = BLEDevice::getAdvertising();
  BLEAdvertisementData scanResponseData;
  scanResponseData.setName(bleName.c_str());
  scanResponseData.setManufacturerData("PGS3");

  adv->addServiceUUID(SERVICE_UUID);
  adv->setScanResponseData(scanResponseData);
  adv->setScanResponse(true);
}

void setupBLE() {
  BLEDevice::init(bleName.c_str());
  BLEDevice::setCustomGapHandler(gapHandler);
  BLEServer* server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());
  BLEService* service = server->createService(SERVICE_UUID);
  pStatusChar = service->createCharacteristic(
    CHAR_STATUS_UUID,
    BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_NOTIFY
  );
  pStatusChar->addDescriptor(new BLE2902());
  pCmdChar = service->createCharacteristic(
    CHAR_CMD_UUID,
    BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR
  );
  pCmdChar->setCallbacks(new CmdCallbacks());
  service->start();
  notifyTelemetry();
  configureBLEAdvertising();
  BLEDevice::startAdvertising();
}

// ============================================================================
// 8. SETUP

// ============================================================================
void setup() {
  Serial.begin(115200);
  pinMode(BTN_PIN, INPUT_PULLUP);
  pinMode(BTN_NO_PIN, INPUT_PULLUP);
  pinMode(BTN_YES_PIN, INPUT_PULLUP);
  // Attach 8-bit LEDC PWM channel to BUZZER_PIN (GPIO 12) for volume control
  ledcAttach(BUZZER_PIN, 2000, 8);
  stopToneVol();
  pixel.begin();
  pixel.setBrightness(80);
  loadSettings();
  setupBLE();
  mqttTransport.setCACert(MQTT_ROOT_CA_CERT);
  mqttClient.setServer(MQTT_HOST, MQTT_PORT);
  mqttClient.setBufferSize(256);
  WiFi.mode(WIFI_STA);
  connectWiFi();
  configTime(0, 0, "pool.ntp.org", "time.nist.gov");
  showIdleLED();
  beep(1500, 80);
}

// ============================================================================
// 9. MAIN LOOP

// ============================================================================
void loop() {
  unsigned long now = millis();

  // --- A1. Physical Arm / Disarm button (GPIO 3) ----------------------------
  if (digitalRead(BTN_PIN) == LOW && now - lastBtnArm > BUTTON_DEBOUNCE_MS) {
    lastBtnArm = now;
    beep(3000, 35);  // short click, then the arm / disarm beep follows
    if (state == ST_DISARMED) armSystem();
    else disarmSystem();
  }

  // --- A2. Physical No '-' button (GPIO 39) ---------------------------------
  if (digitalRead(BTN_NO_PIN) == LOW && now - lastBtnNo > BUTTON_DEBOUNCE_MS) {
    lastBtnNo = now;
    handleAlarmResponse(false);
    playClickFeedback(false);
  }

  // --- A3. Physical Yes '+' button (GPIO 38) --------------------------------
  if (digitalRead(BTN_YES_PIN) == LOW && now - lastBtnYes > BUTTON_DEBOUNCE_MS) {
    lastBtnYes = now;
    handleAlarmResponse(true);
    playClickFeedback(true);
  }

  // --- A4. Maintain Wi-Fi/MQTT and deliver confirmed incident events --------
  maintainMqtt(now);
  publishPendingIncident(now);

  // --- B. Process app commands received over BLE ----------------------------
  if (pendingBluetoothNameChange) {
    pendingBluetoothNameChange = false;
    bleName = pendingBluetoothName;
    prefs.putString("bleName", bleName);
    esp_ble_gap_set_device_name(bleName.c_str());
    configureBLEAdvertising();
    Serial.printf("Bluetooth device name changed to: %s\n", bleName.c_str());
  }
  if (pendingPhoneModelChange) {
    pendingPhoneModelChange = false;
    if (phoneModel != pendingPhoneModel) {
      phoneModel = pendingPhoneModel;
      saveSettings();
      Serial.printf("Phone model set to: %s\n", phoneModel.c_str());
    }
  }
  if (pendingArmCmd != -1) {
    int cmd = pendingArmCmd;
    pendingArmCmd = -1;
    if (cmd == 1) armSystem();
    else disarmSystem();
    notifyTelemetry();
  }
  if (pendingConfirmationAck) {
    pendingConfirmationAck = false;
    if (state == ST_ALARM_CONFIRMED) {
      setState(ST_DISARMED);
      Serial.println("Confirmed incident acknowledged by the phone.");
    }
  }
  if (pendingCalibrate) {
    pendingCalibrate = false;
    if (bleConnected && haveSmooth) {
      txPower1m = (int)lroundf(rssiSmooth);
      distanceM = rssiToDistance(rssiSmooth);
      saveSettings();
      beep(2400, 80);
      notifyTelemetry();
    }
  }
  if (pendingVolPreview) {
    pendingVolPreview = false;
    giveVolumeFeedback();
  }
  if (pendingSettingsSave) {
    pendingSettingsSave = false;
    saveSettings();
    notifyTelemetry();
  }
  if (pendingHomeEval) {
    pendingHomeEval = false;
    evaluateGeofence();
    notifyTelemetry();
  }

  // --- C. React to the phone connecting or disconnecting --------------------
  static bool prevConnected = false;
  if (bleConnected && !prevConnected) {
    resetFilter();
    lostSince = 0;
    if (state == ST_ALARM_LOST) setState(ST_ARMED);
    if (hasGps && homeSet) evaluateGeofence();
    notifyTelemetry();
  }
  if (!bleConnected && prevConnected) {
    haveSmooth = false;
    distanceM = -1;
  }
  prevConnected = bleConnected;

  // --- D. Ask the BLE stack for a fresh RSSI reading ------------------------
  if (bleConnected && now - lastPoll >= RSSI_POLL_MS) {
    lastPoll = now;
    esp_ble_gap_read_rssi(remoteAddr);
  }

  // --- E. Process a new RSSI reading ----------------------------------------
  if (rssiNew && bleConnected) {
    rssiNew = false;
    pushRssi(rawRssi);
    evaluateProximity(now);
  }

  // --- E2. Process incoming GPS location from iPhone ------------------------
  if (gpsNew) {
    gpsNew = false;
    evaluateGeofence();
  }

  // --- F. Push live telemetry to iPhone app twice per second ----------------
  if (bleConnected && now - lastTelemetry >= TELEMETRY_MS) {
    lastTelemetry = now;
    notifyTelemetry();
  }

  // --- G. Link-loss alarm (BLE dropped while armed) -------------------------
  if (state == ST_ARMED || state == ST_ALARM_DISTANCE) {
    if (!bleConnected) {
      if (lostSince == 0) lostSince = now;
      else if (now - lostSince >= LOST_GRACE_MS) setState(ST_ALARM_LOST);
    } else {
      lostSince = 0;
    }
  }

  // --- H. Alarm outputs (non-blocking) --------------------------------------
  if (state == ST_ALARM_DISTANCE) {
    if (now - lastToggle >= 150) {
      lastToggle = now;
      alarmPhase = !alarmPhase;
      if (alarmPhase) {
        setLED(255, 0, 0);
        playToneVol(3200);
      }
      else {
        setLED(0, 0, 0);
        playToneVol(2400);
      }
    }
  }
  else if (state == ST_ALARM_LOST) {
    if (now - lastToggle >= 400) {
      lastToggle = now;
      alarmPhase = !alarmPhase;
      if (alarmPhase) {
        setLED(255, 90, 0);
        playToneVol(3000);
      }
      else {
        setLED(0, 0, 0);
        stopToneVol();
      }
    }
  }
}