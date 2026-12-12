package main

import (
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
	"golang.org/x/text/unicode/norm"
)

const (
	echoTTL            = 5 * time.Second
	authTimeout        = 5 * time.Second
	wsPingInterval     = 25 * time.Second
	wsPongWait         = 60 * time.Second
	wsWriteTimeout     = 10 * time.Second
	corsAllowMethods   = "GET, PUT, POST, DELETE, OPTIONS"
	corsAllowHeaders   = "Authorization, Content-Type, If-Match, X-Client-Id, X-Mtime-Ms"
	corsExposeHeaders  = "ETag, X-Rev, X-Sha256, X-Mtime-Ms, X-Size, X-Ts-Ms"
	staleTempThreshold = time.Hour
)

var (
	ignoredSegments = map[string]struct{}{
		".git":        {},
		".trash":      {},
		".DS_Store":   {},
		"Thumbs.db":   {},
		"desktop.ini": {},
	}
	ignoredExact = map[string]struct{}{
		".obsidian/workspace.json":        {},
		".obsidian/workspace-mobile.json": {},
		".obsidian/sync.json":             {},
		".obsidian/plugins/vault-sync":    {},
		".obsidian/cache":                 {},
		".obsidian/indexeddb":             {},
	}
	ignoredPrefixes = []string{
		".obsidian/plugins/vault-sync/",
		".obsidian/cache/",
		".obsidian/indexeddb/",
	}
	pluginFiles = map[string]string{
		"manifest.json": "application/json; charset=utf-8",
		"main.js":       "application/javascript; charset=utf-8",
		"styles.css":    "text/css; charset=utf-8",
	}
	allowedCorsOrigins = map[string]struct{}{
		"app://obsidian.md":     {},
		"capacitor://localhost": {},
		"http://localhost":      {},
		"https://localhost":     {},
	}
)

func normalizeRelPath(raw string) (string, error) {
	if raw == "" {
		return "", errors.New("empty path")
	}
	if strings.ContainsRune(raw, 0) || strings.ContainsRune(raw, '\\') {
		return "", errors.New("invalid characters in path")
	}
	if strings.HasPrefix(raw, "/") || strings.HasSuffix(raw, "/") {
		return "", errors.New("path must be relative")
	}
	normalized := norm.NFC.String(raw)
	parts := strings.Split(normalized, "/")
	for _, part := range parts {
		if part == "" || part == "." || part == ".." {
			return "", errors.New("invalid path segment")
		}
		for _, r := range part {
			if r < 32 || r == 127 {
				return "", errors.New("control character in path")
			}
		}
	}
	return strings.Join(parts, "/"), nil
}

func isIgnoredPath(relPath string) bool {
	if _, ok := ignoredExact[relPath]; ok {
		return true
	}
	for _, prefix := range ignoredPrefixes {
		if strings.HasPrefix(relPath, prefix) {
			return true
		}
	}
	for _, part := range strings.Split(relPath, "/") {
		if _, ok := ignoredSegments[part]; ok || strings.HasPrefix(part, ".vault-sync-tmp-") {
			return true
		}
	}
	return false
}

func safeDiskPath(vaultRoot string, relPath string) (string, error) {
	clean, err := normalizeRelPath(relPath)
	if err != nil {
		return "", err
	}
	cur := vaultRoot
	for _, part := range strings.Split(clean, "/") {
		cur = filepath.Join(cur, part)
		if info, err := os.Lstat(cur); err == nil {
			if info.Mode()&os.ModeSymlink != 0 {
				return "", errors.New("symlink not permitted")
			}
		}
	}
	return cur, nil
}

func hashFile(path string) (string, int64, int64, error) {
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return "", 0, 0, err
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()

	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return "", 0, 0, err
	}
	if st.Mode&syscall.S_IFMT != syscall.S_IFREG {
		return "", 0, 0, errors.New("not a regular file")
	}

	h := sha256.New()
	size, err := io.CopyBuffer(h, f, make([]byte, chunkSize))
	if err != nil {
		return "", 0, 0, err
	}
	mtimeNs := st.Mtim.Nano()
	return hex.EncodeToString(h.Sum(nil)), size, mtimeNs, nil
}

func fileMtimeNs(path string) (int64, error) {
	var st syscall.Stat_t
	if err := syscall.Lstat(path, &st); err != nil {
		return 0, err
	}
	return st.Mtim.Nano(), nil
}

func pruneEmptyParents(vaultRoot string, startDir string) {
	cur := startDir
	rootPrefix := vaultRoot + string(os.PathSeparator)
	for cur != vaultRoot && strings.HasPrefix(cur, rootPrefix) {
		if filepath.Base(cur) == ".obsidian" {
			break
		}
		if err := os.Remove(cur); err != nil {
			break
		}
		cur = filepath.Dir(cur)
	}
}

type echoEntry struct {
	hasHash bool
	sha256  string
	expires time.Time
}

type wsClient struct {
	conn     *websocket.Conn
	device   string
	clientID string
	writeMu  sync.Mutex
}

func (c *wsClient) sendJSON(v any) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_ = c.conn.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
	return c.conn.WriteJSON(v)
}

func (c *wsClient) sendControl(code int, msg string) {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_ = c.conn.WriteControl(
		websocket.CloseMessage,
		websocket.FormatCloseMessage(code, msg),
		time.Now().Add(2*time.Second),
	)
	_ = c.conn.Close()
}

func (c *wsClient) sendPing() error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	return c.conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(wsWriteTimeout))
}

type VaultSyncServer struct {
	vaultRoot     string
	pluginDir     string
	maxFileBytes  int64
	sweepInterval time.Duration
	db            *StateDB

	opMu         sync.Mutex
	echoMu       sync.Mutex
	recentWrites map[string]echoEntry

	wsMu      sync.Mutex
	wsClients map[*wsClient]struct{}

	watchMu       sync.Mutex
	pendingPaths  map[string]struct{}
	pendingRescan bool
	debounceTimer *time.Timer

	watcher  *InotifyWatcher
	upgrader websocket.Upgrader
	stopCh   chan struct{}
	wg       sync.WaitGroup
}

func newVaultSyncServer(
	vaultDir string,
	stateDir string,
	pluginDir string,
	maxFileMB int,
	historyKeep int,
	sweepSeconds int,
) (*VaultSyncServer, error) {
	absVault, err := filepath.Abs(vaultDir)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(absVault, 0o700); err != nil {
		return nil, err
	}
	if resolved, err := filepath.EvalSymlinks(absVault); err == nil {
		absVault = resolved
	}
	db, err := openStateDB(stateDir, historyKeep)
	if err != nil {
		return nil, err
	}
	if sweepSeconds < 10 {
		sweepSeconds = 10
	}

	s := &VaultSyncServer{
		vaultRoot:     absVault,
		pluginDir:     pluginDir,
		maxFileBytes:  int64(maxFileMB) * 1024 * 1024,
		sweepInterval: time.Duration(sweepSeconds) * time.Second,
		db:            db,
		recentWrites:  make(map[string]echoEntry),
		wsClients:     make(map[*wsClient]struct{}),
		pendingPaths:  make(map[string]struct{}),
		stopCh:        make(chan struct{}),
		upgrader: websocket.Upgrader{
			ReadBufferSize:  4096,
			WriteBufferSize: 4096,
			CheckOrigin: func(r *http.Request) bool {
				origin := r.Header.Get("Origin")
				if origin == "" {
					return true
				}
				if _, ok := allowedCorsOrigins[origin]; ok {
					return true
				}
				return strings.HasSuffix(origin, "://"+r.Host)
			},
		},
	}
	s.watcher = newInotifyWatcher(s.vaultRoot, s.schedulePaths, s.scheduleRescan)
	return s, nil
}

func (s *VaultSyncServer) Start() {
	_, _ = s.ScanVault()
	if !s.watcher.Start() {
		fmt.Fprintln(os.Stderr, "vault-sync: inotify unavailable, using periodic sweep")
	}
	s.wg.Add(1)
	go s.periodicSweepLoop()
}

func (s *VaultSyncServer) Stop(ctx context.Context, srv *http.Server) {
	close(s.stopCh)
	s.watchMu.Lock()
	if s.debounceTimer != nil {
		s.debounceTimer.Stop()
		s.debounceTimer = nil
	}
	s.watchMu.Unlock()

	s.watcher.Stop()
	_ = srv.Shutdown(ctx)

	s.wsMu.Lock()
	clients := make([]*wsClient, 0, len(s.wsClients))
	for c := range s.wsClients {
		clients = append(clients, c)
	}
	s.wsClients = make(map[*wsClient]struct{})
	s.wsMu.Unlock()
	for _, c := range clients {
		c.sendControl(websocket.CloseGoingAway, "server shutdown")
	}

	s.wg.Wait()
	_ = s.db.Close()
}

func (s *VaultSyncServer) markEcho(relPath string, hasHash bool, shaHex string) {
	now := time.Now()
	s.echoMu.Lock()
	s.recentWrites[relPath] = echoEntry{
		hasHash: hasHash,
		sha256:  shaHex,
		expires: now.Add(echoTTL),
	}
	if len(s.recentWrites) > 2048 {
		for k, v := range s.recentWrites {
			if now.After(v.expires) {
				delete(s.recentWrites, k)
			}
		}
	}
	s.echoMu.Unlock()
}

func (s *VaultSyncServer) isEcho(relPath string, hasHash bool, shaHex string) bool {
	s.echoMu.Lock()
	entry, ok := s.recentWrites[relPath]
	if ok && time.Now().After(entry.expires) {
		delete(s.recentWrites, relPath)
		ok = false
	}
	s.echoMu.Unlock()
	if !ok {
		return false
	}
	return entry.hasHash == hasHash && entry.sha256 == shaHex
}

func (s *VaultSyncServer) schedulePaths(paths []string) {
	s.watchMu.Lock()
	for _, p := range paths {
		s.pendingPaths[p] = struct{}{}
	}
	s.armDebounceLocked()
	s.watchMu.Unlock()
}

func (s *VaultSyncServer) scheduleRescan() {
	s.watchMu.Lock()
	s.pendingRescan = true
	s.armDebounceLocked()
	s.watchMu.Unlock()
}

func (s *VaultSyncServer) armDebounceLocked() {
	if s.debounceTimer != nil {
		s.debounceTimer.Stop()
	}
	s.debounceTimer = time.AfterFunc(250*time.Millisecond, s.flushWatchEvents)
}

func (s *VaultSyncServer) flushWatchEvents() {
	select {
	case <-s.stopCh:
		return
	default:
	}

	s.watchMu.Lock()
	doRescan := s.pendingRescan
	paths := make([]string, 0, len(s.pendingPaths))
	for p := range s.pendingPaths {
		paths = append(paths, p)
	}
	s.pendingRescan = false
	s.pendingPaths = make(map[string]struct{})
	s.debounceTimer = nil
	s.watchMu.Unlock()

	var events []ChangeEvent
	if doRescan {
		var err error
		events, err = s.ScanVault()
		if err != nil {
			fmt.Fprintf(os.Stderr, "vault-sync: rescan error: %v\n", err)
			return
		}
	} else {
		s.opMu.Lock()
		for _, relPath := range paths {
			if ev := s.reconcilePathLocked(relPath); ev != nil {
				events = append(events, *ev)
			}
		}
		s.opMu.Unlock()
	}

	for _, ev := range events {
		s.broadcastChange(ev, "")
	}
}

func (s *VaultSyncServer) reconcilePathLocked(relPath string) *ChangeEvent {
	if isIgnoredPath(relPath) {
		return nil
	}
	diskPath, err := safeDiskPath(s.vaultRoot, relPath)
	if err != nil {
		return nil
	}
	row, err := s.db.GetFile(relPath)
	if err != nil {
		return nil
	}

	var st syscall.Stat_t
	if err := syscall.Lstat(diskPath, &st); err != nil {
		if os.IsNotExist(err) || errors.Is(err, syscall.ENOENT) || errors.Is(err, syscall.ENOTDIR) {
			if s.isEcho(relPath, false, "") && (row == nil || row.Deleted) {
				return nil
			}
			if row != nil && !row.Deleted {
				ev, _ := s.db.RecordDelete(relPath, "local")
				return ev
			}
		}
		return nil
	}
	if st.Mode&syscall.S_IFMT != syscall.S_IFREG {
		return nil
	}
	if st.Size > s.maxFileBytes {
		return nil
	}
	mtimeNs := st.Mtim.Nano()
	if row != nil && !row.Deleted && row.Size == st.Size && row.MtimeNs == mtimeNs {
		return nil
	}
	shaHex, size, actualMtimeNs, err := hashFile(diskPath)
	if err != nil {
		return nil
	}
	if s.isEcho(relPath, true, shaHex) && row != nil && !row.Deleted && row.Sha256 == shaHex {
		return nil
	}
	if row != nil && !row.Deleted && row.Sha256 == shaHex {
		_ = s.db.UpdateMtimeOnly(relPath, actualMtimeNs)
		return nil
	}
	ev, err := s.db.RecordUpsert(relPath, shaHex, size, actualMtimeNs, "local")
	if err != nil {
		return nil
	}
	return &ev
}

func (s *VaultSyncServer) ScanVault() ([]ChangeEvent, error) {
	s.opMu.Lock()
	defer s.opMu.Unlock()

	existing, err := s.db.AllFiles()
	if err != nil {
		return nil, err
	}
	seen := make(map[string]struct{})
	events := make([]ChangeEvent, 0)
	stack := []string{s.vaultRoot}

	for len(stack) > 0 {
		curDir := stack[len(stack)-1]
		stack = stack[:len(stack)-1]

		entries, err := os.ReadDir(curDir)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if entry.Type()&os.ModeSymlink != 0 {
				continue
			}
			name := entry.Name()
			fullPath := filepath.Join(curDir, name)
			if strings.HasPrefix(name, ".vault-sync-tmp-") {
				if !entry.IsDir() {
					if info, err := entry.Info(); err == nil && time.Since(info.ModTime()) > staleTempThreshold {
						_ = os.Remove(fullPath)
					}
				}
				continue
			}

			relRaw, err := filepath.Rel(s.vaultRoot, fullPath)
			if err != nil {
				continue
			}
			relPath, err := normalizeRelPath(filepath.ToSlash(relRaw))
			if err != nil || isIgnoredPath(relPath) {
				continue
			}
			if entry.IsDir() {
				stack = append(stack, fullPath)
				continue
			}
			if !entry.Type().IsRegular() {
				continue
			}

			seen[relPath] = struct{}{}
			var st syscall.Stat_t
			if err := syscall.Lstat(fullPath, &st); err != nil {
				continue
			}
			if st.Size > s.maxFileBytes {
				continue
			}
			mtimeNs := st.Mtim.Nano()
			row, hasRow := existing[relPath]
			if hasRow && !row.Deleted && row.Size == st.Size && row.MtimeNs == mtimeNs {
				continue
			}
			shaHex, size, actualMtimeNs, err := hashFile(fullPath)
			if err != nil {
				continue
			}
			if hasRow && !row.Deleted && row.Sha256 == shaHex {
				_ = s.db.UpdateMtimeOnly(relPath, actualMtimeNs)
				continue
			}
			ev, err := s.db.RecordUpsert(relPath, shaHex, size, actualMtimeNs, "local")
			if err == nil {
				events = append(events, ev)
			}
		}
	}

	for relPath, row := range existing {
		if !row.Deleted {
			if _, ok := seen[relPath]; !ok {
				if ev, err := s.db.RecordDelete(relPath, "local"); err == nil && ev != nil {
					events = append(events, *ev)
				}
			}
		}
	}
	return events, nil
}

func (s *VaultSyncServer) periodicSweepLoop() {
	defer s.wg.Done()
	ticker := time.NewTicker(s.sweepInterval)
	defer ticker.Stop()
	for {
		select {
		case <-s.stopCh:
			return
		case <-ticker.C:
			events, err := s.ScanVault()
			if err != nil {
				fmt.Fprintf(os.Stderr, "vault-sync: sweep error: %v\n", err)
				continue
			}
			for _, ev := range events {
				s.broadcastChange(ev, "")
			}
		}
	}
}

func (s *VaultSyncServer) broadcastChange(ev ChangeEvent, clientID string) {
	s.wsMu.Lock()
	clients := make([]*wsClient, 0, len(s.wsClients))
	for c := range s.wsClients {
		clients = append(clients, c)
	}
	s.wsMu.Unlock()
	if len(clients) == 0 {
		return
	}

	msg := map[string]any{
		"type":      "change",
		"seq":       ev.Seq,
		"path":      ev.Path,
		"rev":       ev.Rev,
		"sha256":    ev.Sha256,
		"size":      ev.Size,
		"mtime_ms":  ev.MtimeMs,
		"deleted":   ev.Deleted,
		"client_id": clientID,
	}

	for _, c := range clients {
		if !s.db.IsDeviceActive(c.device) {
			s.removeWSClient(c)
			c.sendControl(4001, "token revoked")
			continue
		}
		if err := c.sendJSON(msg); err != nil {
			s.removeWSClient(c)
			_ = c.conn.Close()
		}
	}
}

func (s *VaultSyncServer) removeWSClient(c *wsClient) {
	s.wsMu.Lock()
	delete(s.wsClients, c)
	s.wsMu.Unlock()
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func (s *VaultSyncServer) requireAuth(w http.ResponseWriter, r *http.Request) (string, bool) {
	auth := r.Header.Get("Authorization")
	if !strings.HasPrefix(auth, "Bearer ") {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
		return "", false
	}
	device := s.db.VerifyToken(strings.TrimSpace(auth[7:]))
	if device == "" {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
		return "", false
	}
	return device, true
}

func (s *VaultSyncServer) parsePathParam(w http.ResponseWriter, r *http.Request) (string, string, bool) {
	raw := r.URL.Query().Get("path")
	relPath, err := normalizeRelPath(raw)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return "", "", false
	}
	if isIgnoredPath(relPath) {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "path is excluded from sync"})
		return "", "", false
	}
	diskPath, err := safeDiskPath(s.vaultRoot, relPath)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return "", "", false
	}
	return relPath, diskPath, true
}

func (s *VaultSyncServer) withCORS(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		origin := r.Header.Get("Origin")
		if _, ok := allowedCorsOrigins[origin]; ok {
			w.Header().Set("Access-Control-Allow-Origin", origin)
			w.Header().Set("Access-Control-Expose-Headers", corsExposeHeaders)
			w.Header().Set("Vary", "Origin")
			if r.Method == http.MethodOptions {
				w.Header().Set("Access-Control-Allow-Methods", corsAllowMethods)
				w.Header().Set("Access-Control-Allow-Headers", corsAllowHeaders)
				w.Header().Set("Access-Control-Max-Age", "86400")
				w.WriteHeader(http.StatusNoContent)
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *VaultSyncServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/", s.handleIndex)
	mux.HandleFunc("/v1/health", s.handleHealth)
	mux.HandleFunc("/v1/status", s.handleStatus)
	mux.HandleFunc("/v1/changes", s.handleChanges)
	mux.HandleFunc("/v1/file", s.handleFile)
	mux.HandleFunc("/v1/rescan", s.handleRescan)
	mux.HandleFunc("/v1/deleted", s.handleDeleted)
	mux.HandleFunc("/v1/history", s.handleHistory)
	mux.HandleFunc("/v1/history/content", s.handleHistoryContent)
	mux.HandleFunc("/v1/restore", s.handleRestore)
	mux.HandleFunc("/v1/events", s.handleWS)
	mux.HandleFunc("/plugin/", s.handlePlugin)
	return s.withCORS(mux)
}

func (s *VaultSyncServer) handleIndex(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	pluginBlock := ""
	if s.pluginDir != "" {
		if _, err := os.Stat(filepath.Join(s.pluginDir, "manifest.json")); err == nil {
			pluginBlock = `<h2>Obsidian Plugin</h2><ul>` +
				`<li><a href="/plugin/vault-sync-plugin.zip">vault-sync-plugin.zip</a></li>` +
				`<li><a href="/plugin/manifest.json">manifest.json</a></li>` +
				`<li><a href="/plugin/main.js">main.js</a></li>` +
				`<li><a href="/plugin/styles.css">styles.css</a></li>` +
				`</ul>`
		}
	}
	html := `<!doctype html><html><head><meta charset='utf-8'>` +
		`<meta name='viewport' content='width=device-width,initial-scale=1'>` +
		`<title>Vault Sync</title>` +
		`<style>body{font-family:system-ui,sans-serif;max-width:40rem;margin:3rem auto;padding:0 1rem;background:#111;color:#e5e5e5}a{color:#7cc4fa}</style>` +
		`</head><body><h1>Vault Sync</h1><p>Status: running. API requires per-device bearer token.</p>` +
		pluginBlock + `</body></html>`
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = io.WriteString(w, html)
}

func (s *VaultSyncServer) handleHealth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *VaultSyncServer) handleStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	device, ok := s.requireAuth(w, r)
	if !ok {
		return
	}
	headSeq, _ := s.db.HeadSeq()
	fileCount, _ := s.db.LiveCount()
	vaultBytes, _ := s.db.LiveBytes()
	histBytes := s.db.HistoryBytes()

	var diskTotal, diskFree uint64
	var vfs syscall.Statfs_t
	if err := syscall.Statfs(s.vaultRoot, &vfs); err == nil {
		diskTotal = vfs.Blocks * uint64(vfs.Bsize)
		diskFree = vfs.Bavail * uint64(vfs.Bsize)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":               true,
		"device":           device,
		"vault_name":       filepath.Base(s.vaultRoot),
		"head_seq":         headSeq,
		"file_count":       fileCount,
		"vault_bytes":      vaultBytes,
		"history_bytes":    histBytes,
		"disk_total_bytes": diskTotal,
		"disk_free_bytes":  diskFree,
	})
}

func (s *VaultSyncServer) handleChanges(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if _, ok := s.requireAuth(w, r); !ok {
		return
	}
	rawSince := r.URL.Query().Get("since")
	var since int64
	if rawSince != "" {
		v, err := strconv.ParseInt(rawSince, 10, 64)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid since cursor"})
			return
		}
		since = v
	}

	s.opMu.Lock()
	headSeq, full, changes, err := s.db.GetChangesSince(since)
	s.opMu.Unlock()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"head_seq": headSeq,
		"full":     full,
		"changes":  changes,
	})
}

func (s *VaultSyncServer) handleFile(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		s.handleGetFile(w, r)
	case http.MethodPut:
		s.handlePutFile(w, r)
	case http.MethodDelete:
		s.handleDeleteFile(w, r)
	default:
		w.WriteHeader(http.StatusMethodNotAllowed)
	}
}

func (s *VaultSyncServer) handleGetFile(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.requireAuth(w, r); !ok {
		return
	}
	relPath, diskPath, ok := s.parsePathParam(w, r)
	if !ok {
		return
	}

	s.opMu.Lock()
	s.reconcilePathLocked(relPath)
	row, err := s.db.GetFile(relPath)
	if err != nil || row == nil || row.Deleted {
		s.opMu.Unlock()
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "not found"})
		return
	}
	fd, err := syscall.Open(diskPath, syscall.O_RDONLY|syscall.O_NOFOLLOW, 0)
	s.opMu.Unlock()
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "not found"})
		return
	}
	f := os.NewFile(uintptr(fd), diskPath)
	defer f.Close()

	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("ETag", `"`+row.Sha256+`"`)
	w.Header().Set("X-Rev", strconv.FormatInt(row.Rev, 10))
	w.Header().Set("X-Sha256", row.Sha256)
	w.Header().Set("X-Mtime-Ms", strconv.FormatInt(row.MtimeMs, 10))
	w.Header().Set("X-Size", strconv.FormatInt(row.Size, 10))
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = io.CopyBuffer(w, f, make([]byte, chunkSize))
}

func (s *VaultSyncServer) handlePutFile(w http.ResponseWriter, r *http.Request) {
	device, ok := s.requireAuth(w, r)
	if !ok {
		return
	}
	relPath, diskPath, ok := s.parsePathParam(w, r)
	if !ok {
		return
	}
	ifMatch := strings.Trim(strings.TrimSpace(r.Header.Get("If-Match")), `"`)
	clientID := strings.TrimSpace(r.Header.Get("X-Client-Id"))
	if len(clientID) > 64 {
		clientID = clientID[:64]
	}
	rawMtime := strings.TrimSpace(r.Header.Get("X-Mtime-Ms"))

	parent := filepath.Dir(diskPath)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		writeJSON(w, http.StatusConflict, map[string]string{"error": "parent path is a file"})
		return
	}

	tmpPath := filepath.Join(parent, ".vault-sync-tmp-"+randomHex(8))
	tmpFile, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	defer func() {
		if tmpPath != "" {
			_ = os.Remove(tmpPath)
		}
	}()

	hasher := sha256.New()
	limited := io.LimitReader(r.Body, s.maxFileBytes+1)
	written, copyErr := io.CopyBuffer(io.MultiWriter(tmpFile, hasher), limited, make([]byte, chunkSize))
	if copyErr != nil {
		_ = tmpFile.Close()
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "read body failed"})
		return
	}
	if written > s.maxFileBytes {
		_ = tmpFile.Close()
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]string{"error": "file too large"})
		return
	}
	if err := tmpFile.Sync(); err != nil {
		_ = tmpFile.Close()
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "fsync failed"})
		return
	}
	if err := tmpFile.Close(); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "close failed"})
		return
	}

	newSha := hex.EncodeToString(hasher.Sum(nil))
	if rawMtime != "" {
		if reqMs, err := strconv.ParseInt(rawMtime, 10, 64); err == nil {
			if reqMs >= 946684800000 && reqMs <= nowMs()+86400000 {
				t := time.UnixMilli(reqMs)
				_ = os.Chtimes(tmpPath, t, t)
			}
		}
	}

	s.opMu.Lock()
	s.reconcilePathLocked(relPath)
	if info, err := os.Lstat(diskPath); err == nil && info.IsDir() {
		s.opMu.Unlock()
		writeJSON(w, http.StatusConflict, map[string]string{"error": "target is a directory"})
		return
	}
	cur, err := s.db.GetFile(relPath)
	if err != nil {
		s.opMu.Unlock()
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	curLive := cur != nil && !cur.Deleted

	if curLive && cur.Sha256 == newSha {
		headSeq, _ := s.db.HeadSeq()
		s.opMu.Unlock()
		writeJSON(w, http.StatusOK, ChangeEvent{
			Seq:     headSeq,
			Path:    relPath,
			Rev:     cur.Rev,
			Sha256:  cur.Sha256,
			Size:    cur.Size,
			MtimeMs: cur.MtimeMs,
			Deleted: false,
		})
		return
	}

	if ifMatch != "" {
		matched := false
		if ifMatch == "0" || ifMatch == "none" {
			matched = !curLive
		} else if curLive {
			matched = ifMatch == strconv.FormatInt(cur.Rev, 10) || ifMatch == cur.Sha256
		}
		if !matched {
			var curRev, curSize, curMtime int64
			curSha := ""
			if cur != nil {
				curRev = cur.Rev
			}
			if curLive {
				curSha = cur.Sha256
				curSize = cur.Size
				curMtime = cur.MtimeMs
			}
			s.opMu.Unlock()
			writeJSON(w, http.StatusConflict, map[string]any{
				"error": "conflict",
				"current": map[string]any{
					"rev":      curRev,
					"sha256":   curSha,
					"size":     curSize,
					"mtime_ms": curMtime,
					"deleted":  !curLive,
				},
			})
			return
		}
	}

	if curLive {
		_ = s.db.SnapshotFile(relPath, cur.Rev, cur.Sha256, cur.Size, diskPath, device)
	}
	s.markEcho(relPath, true, newSha)
	_ = os.Chmod(tmpPath, 0o600)
	if err := os.Rename(tmpPath, diskPath); err != nil {
		s.opMu.Unlock()
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	tmpPath = ""
	s.watcher.AddTree(parent)
	mtimeNs, err := fileMtimeNs(diskPath)
	if err != nil {
		mtimeNs = time.Now().UnixNano()
	}
	ev, err := s.db.RecordUpsert(relPath, newSha, written, mtimeNs, device)
	s.opMu.Unlock()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}

	s.broadcastChange(ev, clientID)
	writeJSON(w, http.StatusOK, ev)
}

func (s *VaultSyncServer) handleDeleteFile(w http.ResponseWriter, r *http.Request) {
	device, ok := s.requireAuth(w, r)
	if !ok {
		return
	}
	relPath, diskPath, ok := s.parsePathParam(w, r)
	if !ok {
		return
	}
	ifMatch := strings.Trim(strings.TrimSpace(r.Header.Get("If-Match")), `"`)
	clientID := strings.TrimSpace(r.Header.Get("X-Client-Id"))
	if len(clientID) > 64 {
		clientID = clientID[:64]
	}

	s.opMu.Lock()
	s.reconcilePathLocked(relPath)
	cur, err := s.db.GetFile(relPath)
	if err != nil {
		s.opMu.Unlock()
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	curLive := cur != nil && !cur.Deleted
	if !curLive {
		headSeq, _ := s.db.HeadSeq()
		var curRev int64
		if cur != nil {
			curRev = cur.Rev
		}
		s.opMu.Unlock()
		writeJSON(w, http.StatusOK, map[string]any{
			"seq":     headSeq,
			"path":    relPath,
			"rev":     curRev,
			"deleted": true,
		})
		return
	}

	if ifMatch != "" {
		if ifMatch != strconv.FormatInt(cur.Rev, 10) && ifMatch != cur.Sha256 {
			s.opMu.Unlock()
			writeJSON(w, http.StatusConflict, map[string]any{
				"error": "conflict",
				"current": map[string]any{
					"rev":      cur.Rev,
					"sha256":   cur.Sha256,
					"size":     cur.Size,
					"mtime_ms": cur.MtimeMs,
					"deleted":  false,
				},
			})
			return
		}
	}

	if info, err := os.Lstat(diskPath); err == nil && info.Mode().IsRegular() {
		_ = s.db.SnapshotFile(relPath, cur.Rev, cur.Sha256, cur.Size, diskPath, device)
		s.markEcho(relPath, false, "")
		_ = os.Remove(diskPath)
		pruneEmptyParents(s.vaultRoot, filepath.Dir(diskPath))
	}
	ev, err := s.db.RecordDelete(relPath, device)
	headSeq, _ := s.db.HeadSeq()
	s.opMu.Unlock()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	if ev != nil {
		s.broadcastChange(*ev, clientID)
		writeJSON(w, http.StatusOK, ev)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"seq":     headSeq,
		"path":    relPath,
		"rev":     cur.Rev,
		"deleted": true,
	})
}

func (s *VaultSyncServer) handleRescan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if _, ok := s.requireAuth(w, r); !ok {
		return
	}
	events, err := s.ScanVault()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	for _, ev := range events {
		s.broadcastChange(ev, "")
	}
	headSeq, _ := s.db.HeadSeq()
	writeJSON(w, http.StatusOK, map[string]any{
		"head_seq": headSeq,
		"updated":  len(events),
	})
}

func (s *VaultSyncServer) handleDeleted(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if _, ok := s.requireAuth(w, r); !ok {
		return
	}
	items, err := s.db.ListDeleted(500)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": items})
}

func (s *VaultSyncServer) handleHistory(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if _, ok := s.requireAuth(w, r); !ok {
		return
	}
	rawPrefix := r.URL.Query().Get("prefix")
	if rawPrefix != "" {
		normPrefix, err := normalizeRelPath(strings.TrimRight(rawPrefix, "/"))
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		items, err := s.db.ListHistoryPrefix(normPrefix+"/", 200)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"prefix":  normPrefix + "/",
			"history": items,
		})
		return
	}
	relPath, _, ok := s.parsePathParam(w, r)
	if !ok {
		return
	}
	items, err := s.db.ListHistory(relPath)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"path":    relPath,
		"history": items,
	})
}

func (s *VaultSyncServer) handleHistoryContent(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if _, ok := s.requireAuth(w, r); !ok {
		return
	}
	relPath, _, ok := s.parsePathParam(w, r)
	if !ok {
		return
	}
	historyID, err := strconv.ParseInt(r.URL.Query().Get("id"), 10, 64)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid history id"})
		return
	}
	entry, err := s.db.GetHistoryEntry(relPath, historyID)
	if err != nil || entry == nil {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "snapshot not found"})
		return
	}
	blobPath := filepath.Join(s.db.historyDir, entry.BlobName)
	f, err := os.Open(blobPath)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "snapshot blob missing"})
		return
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "corrupt snapshot"})
		return
	}
	defer gz.Close()

	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Rev", strconv.FormatInt(entry.Rev, 10))
	w.Header().Set("X-Sha256", entry.Sha256)
	w.Header().Set("X-Ts-Ms", strconv.FormatInt(entry.TsMs, 10))
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = io.CopyBuffer(w, gz, make([]byte, chunkSize))
}

func (s *VaultSyncServer) restoreEntryLocked(relPath string, diskPath string, entry *HistoryEntry, device string) (ChangeEvent, error) {
	blobPath := filepath.Join(s.db.historyDir, entry.BlobName)
	srcFile, err := os.Open(blobPath)
	if err != nil {
		return ChangeEvent{}, errors.New("snapshot blob missing")
	}
	defer srcFile.Close()
	gz, err := gzip.NewReader(srcFile)
	if err != nil {
		return ChangeEvent{}, errors.New("corrupt snapshot blob")
	}
	defer gz.Close()

	s.reconcilePathLocked(relPath)
	if info, err := os.Lstat(diskPath); err == nil && info.IsDir() {
		return ChangeEvent{}, errors.New("target is a directory")
	}
	if cur, err := s.db.GetFile(relPath); err == nil && cur != nil && !cur.Deleted {
		_ = s.db.SnapshotFile(relPath, cur.Rev, cur.Sha256, cur.Size, diskPath, device)
	}

	parent := filepath.Dir(diskPath)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return ChangeEvent{}, err
	}
	tmpPath := filepath.Join(parent, ".vault-sync-tmp-"+randomHex(8))
	dstFile, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return ChangeEvent{}, err
	}
	defer func() {
		if tmpPath != "" {
			_ = os.Remove(tmpPath)
		}
	}()

	hasher := sha256.New()
	written, err := io.CopyBuffer(io.MultiWriter(dstFile, hasher), gz, make([]byte, chunkSize))
	if err != nil {
		_ = dstFile.Close()
		return ChangeEvent{}, err
	}
	if err := dstFile.Sync(); err != nil {
		_ = dstFile.Close()
		return ChangeEvent{}, err
	}
	if err := dstFile.Close(); err != nil {
		return ChangeEvent{}, err
	}

	newSha := hex.EncodeToString(hasher.Sum(nil))
	s.markEcho(relPath, true, newSha)
	_ = os.Chmod(tmpPath, 0o600)
	if err := os.Rename(tmpPath, diskPath); err != nil {
		return ChangeEvent{}, err
	}
	tmpPath = ""
	s.watcher.AddTree(parent)
	mtimeNs, err := fileMtimeNs(diskPath)
	if err != nil {
		mtimeNs = time.Now().UnixNano()
	}
	return s.db.RecordUpsert(relPath, newSha, written, mtimeNs, device)
}

func (s *VaultSyncServer) handleRestore(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	device, ok := s.requireAuth(w, r)
	if !ok {
		return
	}
	clientID := strings.TrimSpace(r.Header.Get("X-Client-Id"))
	if len(clientID) > 64 {
		clientID = clientID[:64]
	}

	type restoreItem struct {
		Path string `json:"path"`
		ID   *int64 `json:"id"`
	}
	type restoreReq struct {
		Path  string        `json:"path"`
		ID    *int64        `json:"id"`
		Items []restoreItem `json:"items"`
	}
	var req restoreReq
	if err := json.NewDecoder(io.LimitReader(r.Body, 1024*1024)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json body"})
		return
	}
	items := req.Items
	if items == nil && req.Path != "" {
		items = []restoreItem{{Path: req.Path, ID: req.ID}}
	}
	if len(items) == 0 {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "items list required"})
		return
	}

	type failedItem struct {
		Path  string `json:"path"`
		Error string `json:"error"`
	}
	restored := make([]ChangeEvent, 0)
	failed := make([]failedItem, 0)

	s.opMu.Lock()
	for _, item := range items {
		relPath, err := normalizeRelPath(item.Path)
		if err != nil {
			failed = append(failed, failedItem{Path: item.Path, Error: err.Error()})
			continue
		}
		if isIgnoredPath(relPath) {
			failed = append(failed, failedItem{Path: relPath, Error: "path is excluded from sync"})
			continue
		}
		diskPath, err := safeDiskPath(s.vaultRoot, relPath)
		if err != nil {
			failed = append(failed, failedItem{Path: relPath, Error: err.Error()})
			continue
		}

		var entry *HistoryEntry
		if item.ID != nil {
			entry, err = s.db.GetHistoryEntry(relPath, *item.ID)
		} else {
			entry, err = s.db.GetLatestHistoryEntry(relPath)
		}
		if err != nil || entry == nil {
			failed = append(failed, failedItem{Path: relPath, Error: "snapshot not found"})
			continue
		}

		ev, err := s.restoreEntryLocked(relPath, diskPath, entry, device)
		if err != nil {
			failed = append(failed, failedItem{Path: relPath, Error: err.Error()})
			continue
		}
		restored = append(restored, ev)
	}
	s.opMu.Unlock()

	for _, ev := range restored {
		s.broadcastChange(ev, clientID)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"restored": restored,
		"failed":   failed,
	})
}

func (s *VaultSyncServer) handleWS(w http.ResponseWriter, r *http.Request) {
	conn, err := s.upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	conn.SetReadLimit(65536)
	_ = conn.SetReadDeadline(time.Now().Add(authTimeout))

	type wsAuthMsg struct {
		Type     string `json:"type"`
		Token    string `json:"token"`
		ClientID string `json:"client_id"`
	}
	var authMsg wsAuthMsg
	if err := conn.ReadJSON(&authMsg); err != nil || authMsg.Type != "auth" {
		_ = conn.WriteControl(
			websocket.CloseMessage,
			websocket.FormatCloseMessage(4001, "auth required"),
			time.Now().Add(2*time.Second),
		)
		_ = conn.Close()
		return
	}
	device := s.db.VerifyToken(authMsg.Token)
	if device == "" {
		_ = conn.WriteControl(
			websocket.CloseMessage,
			websocket.FormatCloseMessage(4001, "unauthorized"),
			time.Now().Add(2*time.Second),
		)
		_ = conn.Close()
		return
	}
	clientID := authMsg.ClientID
	if len(clientID) > 64 {
		clientID = clientID[:64]
	}

	client := &wsClient{
		conn:     conn,
		device:   device,
		clientID: clientID,
	}
	s.wsMu.Lock()
	s.wsClients[client] = struct{}{}
	s.wsMu.Unlock()

	pingStop := make(chan struct{})
	defer func() {
		close(pingStop)
		s.removeWSClient(client)
		_ = conn.Close()
	}()

	_ = conn.SetReadDeadline(time.Now().Add(wsPongWait))
	conn.SetPongHandler(func(string) error {
		return conn.SetReadDeadline(time.Now().Add(wsPongWait))
	})

	headSeq, _ := s.db.HeadSeq()
	if err := client.sendJSON(map[string]any{
		"type":     "hello",
		"device":   device,
		"head_seq": headSeq,
	}); err != nil {
		return
	}

	go func() {
		ticker := time.NewTicker(wsPingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-pingStop:
				return
			case <-s.stopCh:
				return
			case <-ticker.C:
				if err := client.sendPing(); err != nil {
					_ = conn.Close()
					return
				}
			}
		}
	}()

	for {
		var msg map[string]any
		if err := conn.ReadJSON(&msg); err != nil {
			return
		}
		_ = conn.SetReadDeadline(time.Now().Add(wsPongWait))
		if t, _ := msg["type"].(string); t == "ping" {
			if !s.db.IsDeviceActive(device) {
				client.sendControl(4001, "token revoked")
				return
			}
			seq, _ := s.db.HeadSeq()
			if err := client.sendJSON(map[string]any{
				"type":     "pong",
				"head_seq": seq,
			}); err != nil {
				return
			}
		}
	}
}

func (s *VaultSyncServer) handlePlugin(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if s.pluginDir == "" {
		http.NotFound(w, r)
		return
	}
	name := strings.TrimPrefix(r.URL.Path, "/plugin/")
	if name == "vault-sync-plugin.zip" {
		var buf bytes.Buffer
		zw := zip.NewWriter(&buf)
		for _, fname := range []string{"manifest.json", "main.js", "styles.css"} {
			data, err := os.ReadFile(filepath.Join(s.pluginDir, fname))
			if err != nil {
				http.NotFound(w, r)
				return
			}
			fw, err := zw.Create("vault-sync/" + fname)
			if err != nil {
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
			if _, err := fw.Write(data); err != nil {
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
		}
		if err := zw.Close(); err != nil {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/zip")
		w.Header().Set("Content-Disposition", `attachment; filename="vault-sync-plugin.zip"`)
		w.Header().Set("Cache-Control", "no-cache")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(buf.Bytes())
		return
	}
	ctype, ok := pluginFiles[name]
	if !ok {
		http.NotFound(w, r)
		return
	}
	data, err := os.ReadFile(filepath.Join(s.pluginDir, name))
	if err != nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", ctype)
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}
