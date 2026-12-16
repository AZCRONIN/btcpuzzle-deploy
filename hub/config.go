package main

import (
	"encoding/hex"
	"errors"
	"fmt"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const (
	defaultListenAddr    = "127.0.0.1:8787"
	defaultUpstreamAPI   = "https://btcpuzzle.info/api"
	defaultTelegramBase  = "https://api.telegram.org"
	defaultOfflineAfter  = 6 * time.Minute
	minRelayTokenBytes   = 32
	maxRelayTokenBytes   = 128
	maxJSONRequestBytes  = 64 << 10
	maxProxyRequestBytes = 2 << 20
)

var (
	relayTokenPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{32,128}$`)
	deviceIDPattern   = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)
)

type Config struct {
	ListenAddr          string
	DataDir             string
	DBPath              string
	UpstreamAPI         *url.URL
	RelayToken          string
	AdminPasswordHash   string
	SessionSecret       []byte
	TelegramToken       string
	TelegramChatID      string
	TelegramAPIBase     *url.URL
	OfflineAfter        time.Duration
	CookieSecure        bool
	TrustProxy          bool
	PublicURL           string
	TelegramPollTimeout int
}

func envOrDefault(key, fallback string) string {
	if value := strings.TrimSpace(os.Getenv(key)); value != "" {
		return value
	}
	return fallback
}

func envBool(key string, fallback bool) (bool, error) {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback, nil
	}
	switch strings.ToLower(raw) {
	case "1", "true", "yes", "on":
		return true, nil
	case "0", "false", "no", "off":
		return false, nil
	default:
		return false, fmt.Errorf("%s must be true or false", key)
	}
}

func validatePublicURL(raw string, allowLocalHTTP bool) (*url.URL, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return nil, err
	}
	if u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return nil, errors.New("URL must contain a host and no credentials, query or fragment")
	}
	switch strings.ToLower(u.Scheme) {
	case "https":
		return u, nil
	case "http":
		host := strings.ToLower(u.Hostname())
		if allowLocalHTTP && (host == "localhost" || host == "127.0.0.1" || host == "::1") {
			return u, nil
		}
	}
	return nil, errors.New("URL must use https")
}

func loadConfig() (Config, error) {
	cfg := Config{
		ListenAddr:          envOrDefault("HUB_LISTEN_ADDR", defaultListenAddr),
		DataDir:             envOrDefault("HUB_DATA_DIR", "/var/lib/btcpuzzle-hub"),
		RelayToken:          strings.TrimSpace(os.Getenv("HUB_RELAY_TOKEN")),
		AdminPasswordHash:   strings.TrimSpace(os.Getenv("HUB_ADMIN_PASSWORD_HASH")),
		TelegramToken:       strings.TrimSpace(os.Getenv("HUB_TELEGRAM_TOKEN")),
		TelegramChatID:      strings.TrimSpace(os.Getenv("HUB_TELEGRAM_CHAT_ID")),
		PublicURL:           strings.TrimSpace(os.Getenv("HUB_PUBLIC_URL")),
		TelegramPollTimeout: 25,
	}

	if cfg.DBPath = strings.TrimSpace(os.Getenv("HUB_DB_PATH")); cfg.DBPath == "" {
		cfg.DBPath = cfg.DataDir + string(os.PathSeparator) + "hub.db"
	}
	if cfg.DataDir == "" || cfg.DBPath == "" {
		return Config{}, errors.New("HUB_DATA_DIR and HUB_DB_PATH must not be empty")
	}

	if !relayTokenPattern.MatchString(cfg.RelayToken) {
		return Config{}, errors.New("HUB_RELAY_TOKEN must be 32-128 URL-safe characters (A-Z, a-z, 0-9, _ or -)")
	}
	if !strings.HasPrefix(cfg.AdminPasswordHash, "pbkdf2-sha256$") {
		return Config{}, errors.New("HUB_ADMIN_PASSWORD_HASH is missing or invalid")
	}

	secretHex := strings.TrimSpace(os.Getenv("HUB_SESSION_SECRET"))
	secret, err := hex.DecodeString(secretHex)
	if err != nil || len(secret) < 32 {
		return Config{}, errors.New("HUB_SESSION_SECRET must be at least 64 hex characters (32 random bytes)")
	}
	cfg.SessionSecret = secret

	cfg.UpstreamAPI, err = validatePublicURL(envOrDefault("HUB_UPSTREAM_API", defaultUpstreamAPI), true)
	if err != nil {
		return Config{}, fmt.Errorf("HUB_UPSTREAM_API: %w", err)
	}
	cfg.TelegramAPIBase, err = validatePublicURL(envOrDefault("HUB_TELEGRAM_API_BASE", defaultTelegramBase), true)
	if err != nil {
		return Config{}, fmt.Errorf("HUB_TELEGRAM_API_BASE: %w", err)
	}

	offlineSeconds := int(defaultOfflineAfter.Seconds())
	if raw := strings.TrimSpace(os.Getenv("HUB_OFFLINE_AFTER_SECONDS")); raw != "" {
		offlineSeconds, err = strconv.Atoi(raw)
		if err != nil || offlineSeconds < 120 || offlineSeconds > 3600 {
			return Config{}, errors.New("HUB_OFFLINE_AFTER_SECONDS must be an integer between 120 and 3600")
		}
	}
	cfg.OfflineAfter = time.Duration(offlineSeconds) * time.Second

	if cfg.CookieSecure, err = envBool("HUB_COOKIE_SECURE", true); err != nil {
		return Config{}, err
	}
	if cfg.TrustProxy, err = envBool("HUB_TRUST_PROXY", true); err != nil {
		return Config{}, err
	}
	if raw := strings.TrimSpace(os.Getenv("HUB_TELEGRAM_POLL_TIMEOUT")); raw != "" {
		cfg.TelegramPollTimeout, err = strconv.Atoi(raw)
		if err != nil || cfg.TelegramPollTimeout < 0 || cfg.TelegramPollTimeout > 50 {
			return Config{}, errors.New("HUB_TELEGRAM_POLL_TIMEOUT must be between 0 and 50")
		}
	}

	return cfg, nil
}

func validRelayToken(got, want string) bool {
	if len(got) != len(want) {
		return false
	}
	var diff byte
	for i := 0; i < len(got); i++ {
		diff |= got[i] ^ want[i]
	}
	return diff == 0
}

func sanitizeDeviceID(raw, fallback string) string {
	raw = strings.TrimSpace(strings.ToLower(raw))
	var b strings.Builder
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-' {
			b.WriteRune(r)
		}
	}
	value := strings.Trim(b.String(), ".-_")
	if len(value) > 64 {
		value = value[:64]
	}
	if deviceIDPattern.MatchString(value) {
		return value
	}
	fallback = strings.TrimSpace(strings.ToLower(fallback))
	if len(fallback) > 64 {
		fallback = fallback[:64]
	}
	if deviceIDPattern.MatchString(fallback) {
		return fallback
	}
	return "unknown"
}

func sanitizeWorkerName(raw string) string {
	return sanitizeDeviceID(raw, "worker")
}

func truncateString(value string, max int) string {
	value = strings.TrimSpace(value)
	if len(value) > max {
		return value[:max]
	}
	return value
}
