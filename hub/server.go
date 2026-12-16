package main

import (
	"crypto/tls"
	"log"
	"net/http"
	"os"
	"sync"
	"time"
)

type Server struct {
	cfg            Config
	store          *Store
	logger         *log.Logger
	upstreamClient *http.Client
	telegram       *TelegramService
	loginLimiter   *loginLimiter
	passwordGate   chan struct{}
	waitersMu      sync.Mutex
	deviceWaiters  map[string][]chan struct{}
}

func newServer(cfg Config, store *Store) *Server {
	transport := &http.Transport{
		Proxy:                 http.ProxyFromEnvironment,
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          32,
		MaxIdleConnsPerHost:   8,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		ResponseHeaderTimeout: 35 * time.Second,
		ExpectContinueTimeout: time.Second,
		TLSClientConfig:       &tls.Config{MinVersion: tls.VersionTLS12},
	}
	upstreamClient := &http.Client{
		Transport: transport,
		Timeout:   50 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	logger := log.New(os.Stderr, "", log.Ldate|log.Ltime|log.LUTC)
	return &Server{
		cfg:            cfg,
		store:          store,
		logger:         logger,
		upstreamClient: upstreamClient,
		telegram:       newTelegramService(cfg, store, upstreamClient, logger),
		loginLimiter:   newLoginLimiter(),
		passwordGate:   make(chan struct{}, 4),
		deviceWaiters:  make(map[string][]chan struct{}),
	}
}

func (s *Server) telegramConfigured() bool {
	return s.cfg.TelegramToken != "" && s.cfg.TelegramChatID != ""
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", s.handleHealthz)
	mux.HandleFunc("/login", s.handleLogin)
	mux.HandleFunc("/logout", s.handleLogout)
	mux.HandleFunc("/api/me", s.handleMe)
	mux.HandleFunc("/api/dashboard", s.handleDashboard)
	mux.HandleFunc("/api/commands/batch", s.handleBatchCommands)
	mux.HandleFunc("/api/commands", s.handleCommands)
	mux.HandleFunc("/r/", s.handleRelay)
	mux.HandleFunc("/hook/", s.handleWebhook)
	mux.HandleFunc("/agent/", s.handleAgent)
	mux.HandleFunc("/", s.handleStatic)

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		mux.ServeHTTP(w, r)
	})
}

func (s *Server) notifyDeviceWaiters(deviceID string) {
	s.waitersMu.Lock()
	waiters := s.deviceWaiters[deviceID]
	delete(s.deviceWaiters, deviceID)
	s.waitersMu.Unlock()
	for _, ch := range waiters {
		close(ch)
	}
}

func (s *Server) registerDeviceWaiter(deviceID string) (chan struct{}, func()) {
	ch := make(chan struct{})
	s.waitersMu.Lock()
	s.deviceWaiters[deviceID] = append(s.deviceWaiters[deviceID], ch)
	s.waitersMu.Unlock()
	cancel := func() {
		s.waitersMu.Lock()
		defer s.waitersMu.Unlock()
		list := s.deviceWaiters[deviceID]
		for i, waiter := range list {
			if waiter == ch {
				s.deviceWaiters[deviceID] = append(list[:i], list[i+1:]...)
				break
			}
		}
		if len(s.deviceWaiters[deviceID]) == 0 {
			delete(s.deviceWaiters, deviceID)
		}
	}
	return ch, cancel
}

func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"service": "btcpuzzle-hub",
		"time":    unixNow(),
	})
}
