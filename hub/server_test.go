package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/pbkdf2"
)

const testPassword = "correct-horse-battery-staple"

type testEnv struct {
	cfg        Config
	store      *Store
	handler    http.Handler
	telegram   *fakeTelegram
	upstream   *httptest.Server
	upstreamMu sync.Mutex
	lastPath   string
	lastHeader http.Header
}

type fakeTelegram struct {
	mu       sync.Mutex
	messages []map[string]any
}

func (f *fakeTelegram) handler(w http.ResponseWriter, r *http.Request) {
	if strings.HasSuffix(r.URL.Path, "/sendMessage") {
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		f.mu.Lock()
		f.messages = append(f.messages, payload)
		f.mu.Unlock()
	} else if strings.HasSuffix(r.URL.Path, "/getUpdates") {
		_, _ = w.Write([]byte(`{"ok":true,"result":[]}`))
		return
	} else {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = w.Write([]byte(`{"ok":true,"result":{"message_id":1}}`))
}

func (f *fakeTelegram) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.messages)
}

func (f *fakeTelegram) lastText() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.messages) == 0 {
		return ""
	}
	value, _ := f.messages[len(f.messages)-1]["text"].(string)
	return value
}

func testPasswordHash(password string) string {
	salt := []byte("0123456789abcdef")
	key := pbkdf2.Key([]byte(password), salt, 1000, 32, sha256.New)
	return fmt.Sprintf("pbkdf2-sha256$1000$%s$%s",
		base64.RawURLEncoding.EncodeToString(salt),
		base64.RawURLEncoding.EncodeToString(key))
}

func newTestEnv(t *testing.T, telegramEnabled bool) *testEnv {
	t.Helper()
	env := &testEnv{}
	env.upstream = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		env.upstreamMu.Lock()
		env.lastPath = r.URL.RequestURI()
		env.lastHeader = r.Header.Clone()
		env.upstreamMu.Unlock()
		switch {
		case r.Method == http.MethodPatch && strings.HasSuffix(r.URL.Path, "/range/ping"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("ok"))
		case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/range"):
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"hex":"4BE13AC","puzzleCode":71,"workloadStart":"00000000000","workloadEnd":"1fffffffffff"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(env.upstream.Close)

	upstreamURL, _ := url.Parse(env.upstream.URL)
	upstreamURL.Path = "/api"
	cfg := Config{
		ListenAddr:          "127.0.0.1:0",
		DataDir:             t.TempDir(),
		DBPath:              t.TempDir() + string(os.PathSeparator) + "hub.db",
		UpstreamAPI:         upstreamURL,
		RelayToken:          strings.Repeat("A", 43),
		AdminPasswordHash:   testPasswordHash(testPassword),
		SessionSecret:       bytes.Repeat([]byte{7}, 32),
		TelegramAPIBase:     upstreamURL,
		OfflineAfter:        6 * time.Minute,
		CookieSecure:        false,
		TrustProxy:          false,
		TelegramPollTimeout: 0,
	}
	if telegramEnabled {
		env.telegram = &fakeTelegram{}
		tgServer := httptest.NewServer(http.HandlerFunc(env.telegram.handler))
		t.Cleanup(tgServer.Close)
		tgURL, _ := url.Parse(tgServer.URL)
		cfg.TelegramAPIBase = tgURL
		cfg.TelegramToken = "123456:TEST-TOKEN"
		cfg.TelegramChatID = "123456789"
	}
	store, err := openStore(cfg.DBPath, cfg.OfflineAfter)
	if err != nil {
		t.Fatalf("openStore: %v", err)
	}
	t.Cleanup(func() { _ = store.Close() })
	env.cfg = cfg
	env.store = store
	env.handler = newServer(cfg, store).Handler()
	return env
}

func (e *testEnv) doJSON(t *testing.T, method, path string, payload any, cookie *http.Cookie) *httptest.ResponseRecorder {
	t.Helper()
	var body io.Reader
	if payload != nil {
		raw, err := json.Marshal(payload)
		if err != nil {
			t.Fatal(err)
		}
		body = bytes.NewReader(raw)
	}
	req := httptest.NewRequest(method, path, body)
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if cookie != nil {
		req.AddCookie(cookie)
	}
	rec := httptest.NewRecorder()
	e.handler.ServeHTTP(rec, req)
	return rec
}

func (e *testEnv) login(t *testing.T) *http.Cookie {
	t.Helper()
	rec := e.doJSON(t, http.MethodPost, "/login", map[string]any{"password": testPassword}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("login status = %d, body=%s", rec.Code, rec.Body.String())
	}
	cookies := rec.Result().Cookies()
	if len(cookies) == 0 {
		t.Fatal("login did not set a cookie")
	}
	return cookies[0]
}

func TestRelayPingAndAuthenticatedDashboard(t *testing.T) {
	env := newTestEnv(t, false)
	secretUserToken := "MINER-TOKEN-MUST-NOT-BE-STORED"
	path := "/r/" + env.cfg.RelayToken + "/d/rig1/api/puzzle/71/range/ping"
	req := httptest.NewRequest(http.MethodPatch, path, nil)
	req.Header.Set("UserToken", secretUserToken)
	req.Header.Set("WorkerName", "rig1")
	req.Header.Set("GPUName", "CPU AMD Ryzen 7 5700U")
	req.Header.Set("GPUCount", "1")
	req.Header.Set("Speed", "123456789")
	req.Header.Set("Hex", "4BE13AC")
	rec := httptest.NewRecorder()
	env.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("relay status = %d, body=%s", rec.Code, rec.Body.String())
	}
	env.upstreamMu.Lock()
	gotPath := env.lastPath
	gotHeader := env.lastHeader.Clone()
	env.upstreamMu.Unlock()
	if gotPath != "/api/puzzle/71/range/ping" {
		t.Fatalf("upstream path = %q", gotPath)
	}
	if gotHeader.Get("UserToken") != secretUserToken {
		t.Fatalf("UserToken was not forwarded")
	}
	if gotHeader.Get("Speed") != "123456789" {
		t.Fatalf("Speed header was not forwarded")
	}

	wrong := httptest.NewRequest(http.MethodPatch, "/r/"+strings.Repeat("B", 43)+"/api/puzzle/71/range/ping", nil)
	wrongRec := httptest.NewRecorder()
	env.handler.ServeHTTP(wrongRec, wrong)
	if wrongRec.Code != http.StatusNotFound {
		t.Fatalf("wrong token status = %d, want 404", wrongRec.Code)
	}

	cookie := env.login(t)
	dashRec := env.doJSON(t, http.MethodGet, "/api/dashboard", nil, cookie)
	if dashRec.Code != http.StatusOK {
		t.Fatalf("dashboard status = %d body=%s", dashRec.Code, dashRec.Body.String())
	}
	var dash Dashboard
	if err := json.Unmarshal(dashRec.Body.Bytes(), &dash); err != nil {
		t.Fatal(err)
	}
	if len(dash.Workers) != 1 || !dash.Workers[0].Online {
		t.Fatalf("worker not online: %+v", dash.Workers)
	}
	if dash.Workers[0].Speed != 123456789 || dash.Summary.Online != 1 {
		t.Fatalf("unexpected worker summary: %+v", dash)
	}
	if !strings.Contains(dash.Workers[0].SpeedFormatted, "Mkeys/s") {
		t.Fatalf("speed format = %q", dash.Workers[0].SpeedFormatted)
	}
	if dash.Workers[0].Model != "CPU AMD Ryzen 7 5700U" {
		t.Fatalf("model = %q", dash.Workers[0].Model)
	}

	for _, path := range []string{env.cfg.DBPath, env.cfg.DBPath + "-wal"} {
		data, err := os.ReadFile(path)
		if err == nil && bytes.Contains(data, []byte(secretUserToken)) {
			t.Fatalf("miner UserToken was stored in %s", path)
		}
	}
}

func TestWebhookOnlyNotifiesOnEncryptedKeyFound(t *testing.T) {
	env := newTestEnv(t, true)
	hookPath := "/hook/" + env.cfg.RelayToken + "/d/rig1"

	postHook := func(status string, extra map[string]string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, hookPath, nil)
		req.Header.Set("Status", status)
		req.Header.Set("Workername", "rig1")
		req.Header.Set("Targetpuzzle", "71")
		for k, v := range extra {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		env.handler.ServeHTTP(rec, req)
		return rec
	}

	if rec := postHook("workerStarted", nil); rec.Code != http.StatusOK || strings.TrimSpace(rec.Body.String()) != "true" {
		t.Fatalf("workerStarted status=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec := postHook("workerExited", nil); rec.Code != http.StatusOK {
		t.Fatalf("workerExited status=%d", rec.Code)
	}
	if env.telegram.count() != 0 {
		t.Fatalf("worker events must not notify Telegram, got %d messages", env.telegram.count())
	}

	ciphertext := "RSA-OAEP-CIPHERTEXT-BASE64-EXAMPLE-0123456789"
	keyHeaders := map[string]string{
		"Encrypted":  "true",
		"PrivateKey": ciphertext,
		"Address":    "1PWo3JeB9jrGwfHDNpdGK54CRas7fsVzXU",
		"HEX":        "4BE13AC",
	}
	if rec := postHook("keyFound", keyHeaders); rec.Code != http.StatusOK || strings.TrimSpace(rec.Body.String()) != "true" {
		t.Fatalf("keyFound status=%d body=%q", rec.Code, rec.Body.String())
	}
	if env.telegram.count() != 1 {
		t.Fatalf("keyFound Telegram messages = %d, want 1", env.telegram.count())
	}
	if !strings.Contains(env.telegram.lastText(), ciphertext) {
		t.Fatalf("Telegram message does not contain ciphertext: %s", env.telegram.lastText())
	}
	// A webhook retry with the same ciphertext must not duplicate the alert.
	_ = postHook("keyFound", keyHeaders)
	if env.telegram.count() != 1 {
		t.Fatalf("duplicate keyFound sent another Telegram message")
	}

	plaintext := "PLAINTEXT-MUST-NEVER-BE-STORED"
	plainHeaders := map[string]string{
		"Encrypted":  "false",
		"PrivateKey": plaintext,
		"Address":    "1PWo3JeB9jrGwfHDNpdGK54CRas7fsVzXU",
		"HEX":        "4BE13AC",
	}
	if rec := postHook("keyFound", plainHeaders); rec.Code != http.StatusBadRequest {
		t.Fatalf("plaintext keyFound status = %d, want 400", rec.Code)
	}
	if env.telegram.count() != 1 {
		t.Fatalf("plaintext keyFound must not notify Telegram")
	}

	cookie := env.login(t)
	dashRec := env.doJSON(t, http.MethodGet, "/api/dashboard", nil, cookie)
	var dash Dashboard
	if err := json.Unmarshal(dashRec.Body.Bytes(), &dash); err != nil {
		t.Fatal(err)
	}
	if len(dash.FoundKeys) != 1 || dash.FoundKeys[0].EncryptedKey != ciphertext {
		t.Fatalf("found keys = %+v", dash.FoundKeys)
	}
	for _, path := range []string{env.cfg.DBPath, env.cfg.DBPath + "-wal"} {
		data, err := os.ReadFile(path)
		if err == nil && bytes.Contains(data, []byte(plaintext)) {
			t.Fatalf("plaintext private key was stored in %s", path)
		}
	}
}

func TestAgentRegisterProgressAndDashboard(t *testing.T) {
	env := newTestEnv(t, false)
	regPath := "/agent/" + env.cfg.RelayToken + "/d/rig1/register"
	rec := env.doJSON(t, http.MethodPost, regPath, map[string]any{
		"hostname":       "rig1",
		"worker_name":    "rig1",
		"backend":        "cpu",
		"puzzle":         71,
		"cpu_threads":    8,
		"client_version": "2.0.2",
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("register status=%d body=%s", rec.Code, rec.Body.String())
	}

	// Mark the worker online and provide speed through the regular ping relay.
	pingReq := httptest.NewRequest(http.MethodPatch,
		"/r/"+env.cfg.RelayToken+"/d/rig1/api/puzzle/71/range/ping", nil)
	pingReq.Header.Set("WorkerName", "rig1")
	pingReq.Header.Set("GPUName", "CPU test")
	pingReq.Header.Set("GPUCount", "1")
	pingReq.Header.Set("Speed", "1000")
	pingReq.Header.Set("Hex", "4BE13AC")
	pingRec := httptest.NewRecorder()
	env.handler.ServeHTTP(pingRec, pingReq)
	if pingRec.Code != http.StatusOK {
		t.Fatalf("ping status=%d", pingRec.Code)
	}

	progressPath := "/agent/" + env.cfg.RelayToken + "/d/rig1/progress"
	rec = env.doJSON(t, http.MethodPost, progressPath, map[string]any{
		"worker_name":    "rig1",
		"puzzle":         71,
		"range_hex":      "4BE13AC",
		"workload_start": "00000000000",
		"workload_end":   "1fffffffffff",
		"done":           "17592186044416",
		"saved_at":       time.Now().Unix(),
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("progress status=%d body=%s", rec.Code, rec.Body.String())
	}

	cookie := env.login(t)
	dashRec := env.doJSON(t, http.MethodGet, "/api/dashboard", nil, cookie)
	var dash Dashboard
	if err := json.Unmarshal(dashRec.Body.Bytes(), &dash); err != nil {
		t.Fatal(err)
	}
	if len(dash.Workers) != 1 {
		t.Fatalf("workers = %+v", dash.Workers)
	}
	w := dash.Workers[0]
	if !w.ProgressAvailable || w.ProgressPercent < 49.9 || w.ProgressPercent > 50.1 {
		t.Fatalf("progress = %+v", w)
	}
	if w.CPUThreads != 8 || w.Backend != "cpu" || w.ClientVersion != "2.0.2" {
		t.Fatalf("device metadata missing: %+v", w)
	}
	if w.ETASeconds <= 0 {
		t.Fatalf("ETA = %d, want positive", w.ETASeconds)
	}
}

func TestLoginRateLimitAndStaticAssets(t *testing.T) {
	env := newTestEnv(t, false)
	root := env.doJSON(t, http.MethodGet, "/", nil, nil)
	if root.Code != http.StatusOK || !strings.Contains(root.Body.String(), "Puzzle 中心") ||
		strings.Contains(root.Body.String(), "输入管理密码查看设备在线状态") ||
		strings.Contains(root.Body.String(), "安全命令终端") {
		t.Fatalf("index response status=%d", root.Code)
	}
	js := env.doJSON(t, http.MethodGet, "/app.js", nil, nil)
	if js.Code != http.StatusOK || !strings.Contains(js.Body.String(), "refreshDashboard") ||
		!strings.Contains(js.Body.String(), "sendDeviceCommand") ||
		strings.Contains(js.Body.String(), "handleTerminalCommand") {
		t.Fatalf("app.js response status=%d", js.Code)
	}
	health := env.doJSON(t, http.MethodGet, "/healthz", nil, nil)
	if health.Code != http.StatusOK || !strings.Contains(health.Body.String(), `"ok":true`) {
		t.Fatalf("health response = %d %s", health.Code, health.Body.String())
	}

	var last *httptest.ResponseRecorder
	for i := 0; i < 5; i++ {
		last = env.doJSON(t, http.MethodPost, "/login", map[string]any{"password": "wrong-password"}, nil)
	}
	if last.Code != http.StatusTooManyRequests {
		t.Fatalf("fifth failed login status = %d, want 429", last.Code)
	}
	blocked := env.doJSON(t, http.MethodPost, "/login", map[string]any{"password": testPassword}, nil)
	if blocked.Code != http.StatusTooManyRequests {
		t.Fatalf("blocked login status = %d, want 429", blocked.Code)
	}
}

func TestTelegramManualCommandsDoNotClaimOnlinePush(t *testing.T) {
	env := newTestEnv(t, true)
	srv := newServer(env.cfg, env.store)
	reply, _ := srv.telegram.handleCommand(t.Context(), "/help")
	if !strings.Contains(reply, "只主动推送 keyFound") {
		t.Fatalf("help text = %q", reply)
	}
	if err := env.store.touchWorkerStarted(t.Context(), "rig1", "rig1", 71, time.Now().Unix()); err != nil {
		t.Fatal(err)
	}
	reply, _ = srv.telegram.handleCommand(t.Context(), "/status")
	if !strings.Contains(reply, "rig1") || !strings.Contains(reply, "在线 1 / 1") {
		t.Fatalf("status reply = %q", reply)
	}
}

func TestLoadConfig(t *testing.T) {
	dataDir := t.TempDir()
	t.Setenv("HUB_DATA_DIR", dataDir)
	t.Setenv("HUB_DB_PATH", "")
	t.Setenv("HUB_LISTEN_ADDR", "")
	t.Setenv("HUB_RELAY_TOKEN", strings.Repeat("t", 43))
	t.Setenv("HUB_ADMIN_PASSWORD_HASH", testPasswordHash(testPassword))
	t.Setenv("HUB_SESSION_SECRET", strings.Repeat("ab", 32))
	t.Setenv("HUB_UPSTREAM_API", "")
	t.Setenv("HUB_TELEGRAM_API_BASE", "")
	t.Setenv("HUB_TELEGRAM_TOKEN", "")
	t.Setenv("HUB_TELEGRAM_CHAT_ID", "")
	t.Setenv("HUB_OFFLINE_AFTER_SECONDS", "300")
	t.Setenv("HUB_COOKIE_SECURE", "false")
	t.Setenv("HUB_TRUST_PROXY", "true")

	cfg, err := loadConfig()
	if err != nil {
		t.Fatalf("loadConfig: %v", err)
	}
	if cfg.ListenAddr != defaultListenAddr || cfg.OfflineAfter != 5*time.Minute {
		t.Fatalf("unexpected defaults: %+v", cfg)
	}
	if cfg.CookieSecure || !cfg.TrustProxy {
		t.Fatalf("boolean config mismatch: %+v", cfg)
	}
	if cfg.UpstreamAPI.String() != defaultUpstreamAPI {
		t.Fatalf("upstream = %s", cfg.UpstreamAPI)
	}
	if cfg.DBPath != dataDir+string(os.PathSeparator)+"hub.db" {
		t.Fatalf("db path = %q", cfg.DBPath)
	}

	t.Setenv("HUB_RELAY_TOKEN", "too-short")
	if _, err := loadConfig(); err == nil {
		t.Fatal("short relay token should be rejected")
	}
}

func TestCommandQueueRenameAndAgentLifecycle(t *testing.T) {
	env := newTestEnv(t, false)
	regPath := "/agent/" + env.cfg.RelayToken + "/d/rig1/register"
	rec := env.doJSON(t, http.MethodPost, regPath, map[string]any{
		"hostname":          "rig1",
		"worker_name":       "rig1",
		"backend":           "cpu",
		"puzzle":            71,
		"cpu_threads":       8,
		"cpu_total_threads": 16,
		"cpu_model":         "Test CPU 16-core",
		"client_version":    "2.0.2",
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("register status=%d body=%s", rec.Code, rec.Body.String())
	}
	if err := env.store.touchWorkerStarted(t.Context(), "rig1", "rig1", 71, time.Now().Unix()); err != nil {
		t.Fatal(err)
	}
	cookie := env.login(t)

	postCommand := func(deviceID, action string, value any, withMarker bool) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/api/commands", bytes.NewReader(mustJSON(t, map[string]any{
			"device_id": deviceID,
			"action":    action,
			"value":     value,
		})))
		req.Header.Set("Content-Type", "application/json")
		if withMarker {
			req.Header.Set("X-Requested-With", "btcpuzzle-hub")
		}
		req.AddCookie(cookie)
		out := httptest.NewRecorder()
		env.handler.ServeHTTP(out, req)
		return out
	}

	if out := postCommand("rig1", "rename", "工作机A", false); out.Code != http.StatusForbidden {
		t.Fatalf("missing request marker status=%d, want 403", out.Code)
	}
	renameRec := postCommand("rig1", "rename", "工作机A", true)
	if renameRec.Code != http.StatusOK {
		t.Fatalf("rename status=%d body=%s", renameRec.Code, renameRec.Body.String())
	}

	threadsRec := postCommand("rig1", "set_threads", "6", true)
	if threadsRec.Code != http.StatusOK {
		t.Fatalf("set_threads status=%d body=%s", threadsRec.Code, threadsRec.Body.String())
	}
	var queued struct {
		Command CommandRecord `json:"command"`
	}
	if err := json.Unmarshal(threadsRec.Body.Bytes(), &queued); err != nil || queued.Command.ID <= 0 {
		t.Fatalf("unexpected queued command: %s", threadsRec.Body.String())
	}

	agentRec := env.doJSON(t, http.MethodGet,
		"/agent/"+env.cfg.RelayToken+"/d/rig1/commands?wait=0", nil, nil)
	if agentRec.Code != http.StatusOK || !strings.Contains(agentRec.Body.String(), `"action":"set_threads"`) {
		t.Fatalf("agent command poll = %d %s", agentRec.Code, agentRec.Body.String())
	}
	emptyRec := env.doJSON(t, http.MethodGet,
		"/agent/"+env.cfg.RelayToken+"/d/rig1/commands?wait=0", nil, nil)
	if emptyRec.Code != http.StatusOK || !strings.Contains(emptyRec.Body.String(), `"command":null`) {
		t.Fatalf("delivered command repeated: %d %s", emptyRec.Code, emptyRec.Body.String())
	}

	resultPath := fmt.Sprintf("/agent/%s/d/rig1/commands/%d/result", env.cfg.RelayToken, queued.Command.ID)
	resultRec := env.doJSON(t, http.MethodPost, resultPath, map[string]any{
		"status": "done",
		"result": "threads updated; service restarted",
	}, nil)
	if resultRec.Code != http.StatusOK {
		t.Fatalf("command result status=%d body=%s", resultRec.Code, resultRec.Body.String())
	}

	if out := postCommand("rig1", "set_threads", "99", true); out.Code != http.StatusBadRequest {
		t.Fatalf("too many threads status=%d, want 400", out.Code)
	}

	dashRec := env.doJSON(t, http.MethodGet, "/api/dashboard", nil, cookie)
	var dash Dashboard
	if err := json.Unmarshal(dashRec.Body.Bytes(), &dash); err != nil {
		t.Fatal(err)
	}
	if len(dash.Workers) != 1 {
		t.Fatalf("workers = %+v", dash.Workers)
	}
	worker := dash.Workers[0]
	if worker.DisplayName != "工作机A" || worker.CPUTotalThreads != 16 || worker.CPUModel != "Test CPU 16-core" {
		t.Fatalf("updated device metadata missing: %+v", worker)
	}
	if len(dash.RecentCommands) < 2 || dash.RecentCommands[0].Status != "done" {
		t.Fatalf("recent commands = %+v", dash.RecentCommands)
	}

	// A pending long-poll is woken immediately when a command is queued.
	longPollReq := httptest.NewRequest(http.MethodGet,
		"/agent/"+env.cfg.RelayToken+"/d/rig1/commands?wait=5", nil)
	longPollRec := httptest.NewRecorder()
	done := make(chan struct{})
	go func() {
		env.handler.ServeHTTP(longPollRec, longPollReq)
		close(done)
	}()
	time.Sleep(100 * time.Millisecond)
	restartRec := postCommand("rig1", "restart", "", true)
	if restartRec.Code != http.StatusOK {
		t.Fatalf("restart enqueue status=%d body=%s", restartRec.Code, restartRec.Body.String())
	}
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("long-poll command was not woken")
	}
	if !strings.Contains(longPollRec.Body.String(), `"action":"restart"`) {
		t.Fatalf("long-poll body = %s", longPollRec.Body.String())
	}
}

func TestXMRMetricsSwitchAndTelegramStatus(t *testing.T) {
	env := newTestEnv(t, true)
	regPath := "/agent/" + env.cfg.RelayToken + "/d/rig-xmr/register"
	rec := env.doJSON(t, http.MethodPost, regPath, map[string]any{
		"hostname":          "rig-xmr",
		"worker_name":       "rig-xmr",
		"backend":           "cpu",
		"miner_mode":        "btcpuzzle",
		"xmr_available":     true,
		"puzzle":            71,
		"cpu_threads":       8,
		"cpu_total_threads": 16,
		"cpu_model":         "Test XMR CPU",
		"client_version":    "6.27.0",
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("register status=%d body=%s", rec.Code, rec.Body.String())
	}

	metricsPath := "/agent/" + env.cfg.RelayToken + "/d/rig-xmr/metrics"
	rec = env.doJSON(t, http.MethodPost, metricsPath, map[string]any{
		"worker_name":             "rig-xmr",
		"backend":                 "cpu",
		"miner_mode":              "xmr",
		"xmr_available":           true,
		"service_active":          true,
		"puzzle":                  71,
		"cpu_threads":             8,
		"xmr_hashrate":            6000.0,
		"xmr_hashrate_1m":         5900.0,
		"xmr_hashrate_15m":        5800.0,
		"xmr_shares_good":         3,
		"xmr_shares_total":        4,
		"xmr_uptime":              120,
		"xmr_hugepages_allocated": 8,
		"xmr_hugepages_total":     8,
		"xmr_connected":           true,
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("metrics status=%d body=%s", rec.Code, rec.Body.String())
	}

	cookie := env.login(t)
	dashRec := env.doJSON(t, http.MethodGet, "/api/dashboard", nil, cookie)
	var dash Dashboard
	if err := json.Unmarshal(dashRec.Body.Bytes(), &dash); err != nil {
		t.Fatal(err)
	}
	if len(dash.Workers) != 1 {
		t.Fatalf("workers = %+v", dash.Workers)
	}
	w := dash.Workers[0]
	if w.MinerMode != "xmr" || !w.Online || !w.XMRConnected || w.XMRHashrate != 6000 {
		t.Fatalf("unexpected XMR worker: %+v", w)
	}
	if w.XMRHashrateText != "6 kH/s" || w.XMRSharesGood != 3 || w.XMRSharesTotal != 4 {
		t.Fatalf("unexpected XMR metrics: %+v", w)
	}
	if dash.Summary.TotalXMRHash != 6000 || dash.Summary.TotalSpeed != 0 ||
		dash.Summary.XMRHashText != "6 kH/s" {
		t.Fatalf("unexpected XMR summary: %+v", dash.Summary)
	}

	postSwitch := func(deviceID, target string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/api/commands", bytes.NewReader(mustJSON(t, map[string]any{
			"device_id": deviceID,
			"action":    "switch_miner",
			"value":     target,
		})))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Requested-With", "btcpuzzle-hub")
		req.AddCookie(cookie)
		out := httptest.NewRecorder()
		env.handler.ServeHTTP(out, req)
		return out
	}
	if out := postSwitch("rig-xmr", "xmr"); out.Code != http.StatusOK {
		t.Fatalf("switch_miner status=%d body=%s", out.Code, out.Body.String())
	}
	postThreads := func(deviceID, value string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/api/commands", bytes.NewReader(mustJSON(t, map[string]any{
			"device_id": deviceID,
			"action":    "set_threads",
			"value":     value,
		})))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Requested-With", "btcpuzzle-hub")
		req.AddCookie(cookie)
		out := httptest.NewRecorder()
		env.handler.ServeHTTP(out, req)
		return out
	}
	if out := postThreads("rig-xmr", "auto"); out.Code != http.StatusOK ||
		!strings.Contains(out.Body.String(), `"value":"auto"`) {
		t.Fatalf("XMR auto-tune command status=%d body=%s", out.Code, out.Body.String())
	}
	postControl := func(deviceID, action string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/api/commands", bytes.NewReader(mustJSON(t, map[string]any{
			"device_id": deviceID,
			"action":    action,
			"value":     "",
		})))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Requested-With", "btcpuzzle-hub")
		req.AddCookie(cookie)
		out := httptest.NewRecorder()
		env.handler.ServeHTTP(out, req)
		return out
	}
	for _, action := range []string{"stop_miner", "start_miner"} {
		if out := postControl("rig-xmr", action); out.Code != http.StatusOK {
			t.Fatalf("%s status=%d body=%s", action, out.Code, out.Body.String())
		}
	}

	if rec := env.doJSON(t, http.MethodPost,
		"/agent/"+env.cfg.RelayToken+"/d/rig-no-xmr/register",
		map[string]any{
			"hostname": "rig-no-xmr", "worker_name": "rig-no-xmr",
			"backend": "cpu", "miner_mode": "btcpuzzle", "xmr_available": false,
			"cpu_threads": 2, "cpu_total_threads": 4,
		}, nil); rec.Code != http.StatusOK {
		t.Fatalf("register no-xmr status=%d", rec.Code)
	}
	if out := postSwitch("rig-no-xmr", "xmr"); out.Code != http.StatusConflict {
		t.Fatalf("switch without XMRig status=%d, want 409", out.Code)
	}
	if out := postThreads("rig-no-xmr", "auto"); out.Code != http.StatusBadRequest {
		t.Fatalf("BTC auto-tune status=%d, want 400", out.Code)
	}

	srv := newServer(env.cfg, env.store)
	reply, _ := srv.telegram.handleCommand(t.Context(), "/hashrate")
	if !strings.Contains(reply, "XMR：6 kH/s") || !strings.Contains(reply, "rig-xmr：6 kH/s") {
		t.Fatalf("telegram XMR hashrate reply = %q", reply)
	}

	// A live agent with a dead miner process must be reported offline, not online at 0 H/s.
	rec = env.doJSON(t, http.MethodPost, metricsPath, map[string]any{
		"worker_name": "rig-xmr", "backend": "cpu", "miner_mode": "xmr",
		"xmr_available": true, "service_active": false, "puzzle": 71, "cpu_threads": 8,
		"xmr_hashrate": 0, "xmr_hashrate_1m": 0, "xmr_hashrate_15m": 0,
		"xmr_shares_good": 0, "xmr_shares_total": 0, "xmr_uptime": 0,
		"xmr_hugepages_allocated": 0, "xmr_hugepages_total": 0, "xmr_connected": false,
	}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("offline metrics status=%d body=%s", rec.Code, rec.Body.String())
	}
	dashRec = env.doJSON(t, http.MethodGet, "/api/dashboard", nil, cookie)
	if err := json.Unmarshal(dashRec.Body.Bytes(), &dash); err != nil {
		t.Fatal(err)
	}
	for _, worker := range dash.Workers {
		if worker.DeviceID == "rig-xmr" && (worker.Online || worker.XMRConnected || !worker.Paused) {
			t.Fatalf("paused xmrig status incorrect: %+v", worker)
		}
	}
}

func TestBatchAgentUpdateEndpoint(t *testing.T) {
	env := newTestEnv(t, false)
	for _, id := range []string{"rig-a", "rig-b"} {
		rec := env.doJSON(t, http.MethodPost,
			"/agent/"+env.cfg.RelayToken+"/d/"+id+"/register",
			map[string]any{
				"hostname": id, "worker_name": id, "backend": "cpu",
				"miner_mode": "btcpuzzle", "cpu_threads": 2, "cpu_total_threads": 4,
			}, nil)
		if rec.Code != http.StatusOK {
			t.Fatalf("register %s status=%d body=%s", id, rec.Code, rec.Body.String())
		}
	}
	cookie := env.login(t)
	postBatch := func(withMarker bool) *httptest.ResponseRecorder {
		body, _ := json.Marshal(map[string]any{"action": "update_agent", "device_ids": []string{}})
		req := httptest.NewRequest(http.MethodPost, "/api/commands/batch", bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		if withMarker {
			req.Header.Set("X-Requested-With", "btcpuzzle-hub")
		}
		req.AddCookie(cookie)
		out := httptest.NewRecorder()
		env.handler.ServeHTTP(out, req)
		return out
	}
	if out := postBatch(false); out.Code != http.StatusForbidden {
		t.Fatalf("batch without marker status=%d, want 403", out.Code)
	}
	first := postBatch(true)
	if first.Code != http.StatusOK {
		t.Fatalf("batch status=%d body=%s", first.Code, first.Body.String())
	}
	var result struct {
		Queued  []batchQueuedItem  `json:"queued"`
		Skipped []batchSkippedItem `json:"skipped"`
	}
	if err := json.Unmarshal(first.Body.Bytes(), &result); err != nil {
		t.Fatal(err)
	}
	if len(result.Queued) != 2 || len(result.Skipped) != 0 {
		t.Fatalf("first batch result = %s", first.Body.String())
	}
	second := postBatch(true)
	if second.Code != http.StatusOK {
		t.Fatalf("second batch status=%d body=%s", second.Code, second.Body.String())
	}
	if err := json.Unmarshal(second.Body.Bytes(), &result); err != nil {
		t.Fatal(err)
	}
	if len(result.Queued) != 0 || len(result.Skipped) != 2 {
		t.Fatalf("second batch result = %s", second.Body.String())
	}
	for _, skipped := range result.Skipped {
		if skipped.Reason != "already_pending" {
			t.Fatalf("unexpected skip reason: %+v", skipped)
		}
	}
	poll := env.doJSON(t, http.MethodGet,
		"/agent/"+env.cfg.RelayToken+"/d/rig-a/commands?wait=0", nil, nil)
	if poll.Code != http.StatusOK || !strings.Contains(poll.Body.String(), `"action":"update_agent"`) {
		t.Fatalf("batch command poll = %d %s", poll.Code, poll.Body.String())
	}
}

func mustJSON(t *testing.T, value any) []byte {
	t.Helper()
	raw, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}
