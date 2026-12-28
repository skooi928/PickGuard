// Copy this file to secrets.h and fill in your own values.
// secrets.h is ignored by git. Do not commit real passwords or certificates.
#pragma once

// ---- Wi-Fi: 2.4 GHz only (iPhone hotspot needs "Maximize Compatibility") ---
const char* WIFI_SSID = "YOUR_WIFI_SSID";
const char* WIFI_PASSWORD = "YOUR_WIFI_PASSWORD";

// ---- MQTT broker ------------------------------------------------------------
const char* MQTT_HOST = "YOUR_BROKER_HOST";
const uint16_t MQTT_PORT = 8883;
const char* MQTT_USERNAME = "pickguard";
const char* MQTT_PASSWORD = "YOUR_MQTT_PASSWORD";

// ---- TLS root certificate of the MQTT broker --------------------------------
// Paste the CA certificate that signed the broker certificate (PEM text).
const char* MQTT_ROOT_CA_CERT = R"PEM(
-----BEGIN CERTIFICATE-----
PASTE_YOUR_CA_CERTIFICATE_HERE
-----END CERTIFICATE-----
)PEM";
