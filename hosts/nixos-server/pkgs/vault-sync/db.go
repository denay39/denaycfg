package main

import (
	"compress/gzip"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	_ "github.com/mattn/go-sqlite3"
)

const (
	defaultStateDir     = "/var/lib/vault-sync"
	defaultPort         = 8484
	defaultMaxFileMB    = 250
	defaultHistoryKeep  = 10
	defaultSweepSeconds = 60
	chunkSize           = 65536
	lastSeenThrottleMs  = 60000
)

type FileRecord struct {
	Path      string
	Rev       int64
	Sha256    string
	Size      int64
	MtimeMs   int64
	MtimeNs   int64
	Deleted   bool
	UpdatedMs int64
}

type ChangeEvent struct {
	Seq     int64  `json:"seq"`
	Path    string `json:"path"`
	Rev     int64  `json:"rev"`
	Sha256  string `json:"sha256"`
	Size    int64  `json:"size"`
	MtimeMs int64  `json:"mtime_ms"`
	Deleted bool   `json:"deleted"`
}

type HistoryEntry struct {
	ID       int64  `json:"id"`
	Path     string `json:"path"`
	Rev      int64  `json:"rev"`
	Sha256   string `json:"sha256"`
	Size     int64  `json:"size"`
	BlobName string `json:"blob_name"`
	Device   string `json:"device"`
	TsMs     int64  `json:"ts_ms"`
}

type DeletedEntry struct {
	Path      string `json:"path"`
	Rev       int64  `json:"rev"`
	DeletedMs int64  `json:"deleted_ms"`
	HistoryID *int64 `json:"history_id"`
	Size      int64  `json:"size"`
	Device    string `json:"device"`
}

type TokenInfo struct {
	Name       string
	CreatedMs  int64
	LastSeenMs sql.NullInt64
	Revoked    bool
}

type StateDB struct {
	stateDir    string
	historyDir  string
	historyKeep int
	db          *sql.DB
	seenMu      sync.Mutex
	lastSeen    map[string]int64
}

func nowMs() int64 {
	return time.Now().UnixMilli()
}

func randomHex(n int) string {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		panic(err)
	}
	return hex.EncodeToString(buf)
}

func openStateDB(stateDir string, historyKeep int) (*StateDB, error) {
	if historyKeep < 0 {
		historyKeep = 0
	}
	historyDir := filepath.Join(stateDir, "history")
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return nil, err
	}
	if err := os.Chmod(stateDir, 0o700); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(historyDir, 0o700); err != nil {
		return nil, err
	}
	if err := os.Chmod(historyDir, 0o700); err != nil {
		return nil, err
	}

	dbPath := filepath.Join(stateDir, "state.db")
	dsn := fmt.Sprintf("file:%s?_busy_timeout=30000&_journal_mode=WAL&_synchronous=FULL&_foreign_keys=ON", dbPath)
	db, err := sql.Open("sqlite3", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)

	s := &StateDB{
		stateDir:    stateDir,
		historyDir:  historyDir,
		historyKeep: historyKeep,
		db:          db,
		lastSeen:    make(map[string]int64),
	}
	if err := s.initSchema(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func (s *StateDB) initSchema() error {
	schema := `
		PRAGMA journal_mode=WAL;
		PRAGMA synchronous=FULL;
		PRAGMA foreign_keys=ON;
		CREATE TABLE IF NOT EXISTS files (
			path TEXT PRIMARY KEY,
			rev INTEGER NOT NULL,
			sha256 TEXT NOT NULL,
			size INTEGER NOT NULL,
			mtime_ms INTEGER NOT NULL,
			mtime_ns INTEGER NOT NULL,
			deleted INTEGER NOT NULL DEFAULT 0,
			updated_ms INTEGER NOT NULL
		);
		CREATE TABLE IF NOT EXISTS changelog (
			seq INTEGER PRIMARY KEY AUTOINCREMENT,
			path TEXT NOT NULL,
			rev INTEGER NOT NULL,
			sha256 TEXT NOT NULL,
			size INTEGER NOT NULL,
			mtime_ms INTEGER NOT NULL,
			deleted INTEGER NOT NULL,
			device TEXT NOT NULL,
			ts_ms INTEGER NOT NULL
		);
		CREATE INDEX IF NOT EXISTS idx_changelog_path ON changelog(path);
		CREATE TABLE IF NOT EXISTS history (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			path TEXT NOT NULL,
			rev INTEGER NOT NULL,
			sha256 TEXT NOT NULL,
			size INTEGER NOT NULL,
			blob_name TEXT NOT NULL,
			device TEXT NOT NULL,
			ts_ms INTEGER NOT NULL
		);
		CREATE INDEX IF NOT EXISTS idx_history_path ON history(path, id);
		CREATE TABLE IF NOT EXISTS tokens (
			name TEXT PRIMARY KEY,
			token_hash TEXT NOT NULL UNIQUE,
			created_ms INTEGER NOT NULL,
			last_seen_ms INTEGER,
			revoked INTEGER NOT NULL DEFAULT 0
		);
	`
	_, err := s.db.Exec(schema)
	return err
}

func (s *StateDB) Close() error {
	return s.db.Close()
}

func (s *StateDB) HeadSeq() (int64, error) {
	var seq int64
	err := s.db.QueryRow("SELECT COALESCE(MAX(seq), 0) FROM changelog").Scan(&seq)
	return seq, err
}

func (s *StateDB) LiveCount() (int64, error) {
	var cnt int64
	err := s.db.QueryRow("SELECT COUNT(*) FROM files WHERE deleted = 0").Scan(&cnt)
	return cnt, err
}

func (s *StateDB) LiveBytes() (int64, error) {
	var total int64
	err := s.db.QueryRow("SELECT COALESCE(SUM(size), 0) FROM files WHERE deleted = 0").Scan(&total)
	return total, err
}

func (s *StateDB) HistoryBytes() int64 {
	var total int64
	entries, err := os.ReadDir(s.historyDir)
	if err != nil {
		return 0
	}
	for _, entry := range entries {
		if entry.Type()&os.ModeSymlink != 0 || entry.IsDir() {
			continue
		}
		if info, err := entry.Info(); err == nil {
			total += info.Size()
		}
	}
	return total
}

func (s *StateDB) GetFile(relPath string) (*FileRecord, error) {
	row := s.db.QueryRow(
		"SELECT path, rev, sha256, size, mtime_ms, mtime_ns, deleted, updated_ms FROM files WHERE path = ?",
		relPath,
	)
	var rec FileRecord
	var del int
	err := row.Scan(&rec.Path, &rec.Rev, &rec.Sha256, &rec.Size, &rec.MtimeMs, &rec.MtimeNs, &del, &rec.UpdatedMs)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	rec.Deleted = del != 0
	return &rec, nil
}

func (s *StateDB) AllFiles() (map[string]FileRecord, error) {
	rows, err := s.db.Query(
		"SELECT path, rev, sha256, size, mtime_ms, mtime_ns, deleted, updated_ms FROM files",
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[string]FileRecord)
	for rows.Next() {
		var rec FileRecord
		var del int
		if err := rows.Scan(&rec.Path, &rec.Rev, &rec.Sha256, &rec.Size, &rec.MtimeMs, &rec.MtimeNs, &del, &rec.UpdatedMs); err != nil {
			return nil, err
		}
		rec.Deleted = del != 0
		out[rec.Path] = rec
	}
	return out, rows.Err()
}

func (s *StateDB) GetChangesSince(sinceSeq int64) (int64, bool, []ChangeEvent, error) {
	head, err := s.HeadSeq()
	if err != nil {
		return 0, false, nil, err
	}
	changes := make([]ChangeEvent, 0)
	if sinceSeq <= 0 || sinceSeq > head {
		rows, err := s.db.Query(
			"SELECT path, rev, sha256, size, mtime_ms FROM files WHERE deleted = 0 ORDER BY path ASC",
		)
		if err != nil {
			return 0, false, nil, err
		}
		defer rows.Close()
		for rows.Next() {
			var ev ChangeEvent
			ev.Seq = head
			if err := rows.Scan(&ev.Path, &ev.Rev, &ev.Sha256, &ev.Size, &ev.MtimeMs); err != nil {
				return 0, false, nil, err
			}
			changes = append(changes, ev)
		}
		return head, true, changes, rows.Err()
	}

	rows, err := s.db.Query(`
		SELECT c.seq, c.path, c.rev, c.sha256, c.size, c.mtime_ms, c.deleted
		FROM changelog c
		INNER JOIN (
			SELECT path, MAX(seq) AS max_seq
			FROM changelog WHERE seq > ? GROUP BY path
		) latest ON c.path = latest.path AND c.seq = latest.max_seq
		ORDER BY c.seq ASC
	`, sinceSeq)
	if err != nil {
		return 0, false, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var ev ChangeEvent
		var del int
		if err := rows.Scan(&ev.Seq, &ev.Path, &ev.Rev, &ev.Sha256, &ev.Size, &ev.MtimeMs, &del); err != nil {
			return 0, false, nil, err
		}
		ev.Deleted = del != 0
		changes = append(changes, ev)
	}
	return head, false, changes, rows.Err()
}

func (s *StateDB) SnapshotFile(relPath string, rev int64, shaHex string, size int64, diskPath string, device string) error {
	if s.historyKeep <= 0 {
		return nil
	}
	st, err := os.Lstat(diskPath)
	if err != nil || !st.Mode().IsRegular() {
		return nil
	}

	blobName := shaHex + ".gz"
	blobPath := filepath.Join(s.historyDir, blobName)
	if _, err := os.Stat(blobPath); os.IsNotExist(err) {
		tmpPath := filepath.Join(s.historyDir, fmt.Sprintf(".%s.%s.tmp", blobName, randomHex(6)))
		srcFd, err := syscall.Open(diskPath, syscall.O_RDONLY|syscall.O_NOFOLLOW, 0)
		if err != nil {
			return nil
		}
		srcFile := os.NewFile(uintptr(srcFd), diskPath)
		dstFile, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			_ = srcFile.Close()
			return nil
		}
		gz, _ := gzip.NewWriterLevel(dstFile, 6)
		_, copyErr := io.Copy(gz, srcFile)
		closeGzErr := gz.Close()
		syncErr := dstFile.Sync()
		closeDstErr := dstFile.Close()
		_ = srcFile.Close()
		if copyErr != nil || closeGzErr != nil || syncErr != nil || closeDstErr != nil {
			_ = os.Remove(tmpPath)
			return nil
		}
		_ = os.Chmod(tmpPath, 0o600)
		if err := os.Rename(tmpPath, blobPath); err != nil {
			_ = os.Remove(tmpPath)
			return nil
		}
	}

	ts := nowMs()
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() {
		if tx != nil {
			_ = tx.Rollback()
		}
	}()

	if _, err := tx.Exec(
		"INSERT INTO history (path, rev, sha256, size, blob_name, device, ts_ms) VALUES (?, ?, ?, ?, ?, ?, ?)",
		relPath, rev, shaHex, size, blobName, device, ts,
	); err != nil {
		return err
	}

	rows, err := tx.Query(
		"SELECT id, blob_name FROM history WHERE path = ? ORDER BY id DESC LIMIT -1 OFFSET ?",
		relPath, s.historyKeep,
	)
	if err != nil {
		return err
	}
	type oldRow struct {
		id       int64
		blobName string
	}
	var toDrop []oldRow
	for rows.Next() {
		var r oldRow
		if err := rows.Scan(&r.id, &r.blobName); err != nil {
			_ = rows.Close()
			return err
		}
		toDrop = append(toDrop, r)
	}
	_ = rows.Close()

	candidates := make(map[string]struct{})
	for _, r := range toDrop {
		if _, err := tx.Exec("DELETE FROM history WHERE id = ?", r.id); err != nil {
			return err
		}
		candidates[r.blobName] = struct{}{}
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	tx = nil

	for cand := range candidates {
		var dummy int
		err := s.db.QueryRow("SELECT 1 FROM history WHERE blob_name = ? LIMIT 1", cand).Scan(&dummy)
		if errors.Is(err, sql.ErrNoRows) {
			_ = os.Remove(filepath.Join(s.historyDir, cand))
		}
	}
	return nil
}

func (s *StateDB) RecordUpsert(relPath string, shaHex string, size int64, mtimeNs int64, device string) (ChangeEvent, error) {
	mtimeMs := mtimeNs / 1_000_000
	ts := nowMs()
	tx, err := s.db.Begin()
	if err != nil {
		return ChangeEvent{}, err
	}
	defer func() {
		if tx != nil {
			_ = tx.Rollback()
		}
	}()

	var curRev int64
	err = tx.QueryRow("SELECT rev FROM files WHERE path = ?", relPath).Scan(&curRev)
	var newRev int64 = 1
	if err == nil {
		newRev = curRev + 1
	} else if !errors.Is(err, sql.ErrNoRows) {
		return ChangeEvent{}, err
	}

	if _, err := tx.Exec(`
		INSERT INTO files (path, rev, sha256, size, mtime_ms, mtime_ns, deleted, updated_ms)
		VALUES (?, ?, ?, ?, ?, ?, 0, ?)
		ON CONFLICT(path) DO UPDATE SET
			rev = excluded.rev,
			sha256 = excluded.sha256,
			size = excluded.size,
			mtime_ms = excluded.mtime_ms,
			mtime_ns = excluded.mtime_ns,
			deleted = 0,
			updated_ms = excluded.updated_ms
	`, relPath, newRev, shaHex, size, mtimeMs, mtimeNs, ts); err != nil {
		return ChangeEvent{}, err
	}

	res, err := tx.Exec(
		"INSERT INTO changelog (path, rev, sha256, size, mtime_ms, deleted, device, ts_ms) VALUES (?, ?, ?, ?, ?, 0, ?, ?)",
		relPath, newRev, shaHex, size, mtimeMs, device, ts,
	)
	if err != nil {
		return ChangeEvent{}, err
	}
	seq, err := res.LastInsertId()
	if err != nil {
		return ChangeEvent{}, err
	}
	if err := tx.Commit(); err != nil {
		return ChangeEvent{}, err
	}
	tx = nil

	return ChangeEvent{
		Seq:     seq,
		Path:    relPath,
		Rev:     newRev,
		Sha256:  shaHex,
		Size:    size,
		MtimeMs: mtimeMs,
		Deleted: false,
	}, nil
}

func (s *StateDB) UpdateMtimeOnly(relPath string, mtimeNs int64) error {
	mtimeMs := mtimeNs / 1_000_000
	_, err := s.db.Exec("UPDATE files SET mtime_ns = ?, mtime_ms = ? WHERE path = ?", mtimeNs, mtimeMs, relPath)
	return err
}

func (s *StateDB) RecordDelete(relPath string, device string) (*ChangeEvent, error) {
	ts := nowMs()
	tx, err := s.db.Begin()
	if err != nil {
		return nil, err
	}
	defer func() {
		if tx != nil {
			_ = tx.Rollback()
		}
	}()

	var curRev int64
	var deleted int
	err = tx.QueryRow("SELECT rev, deleted FROM files WHERE path = ?", relPath).Scan(&curRev, &deleted)
	if errors.Is(err, sql.ErrNoRows) || deleted != 0 {
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return nil, err
		}
		_ = tx.Commit()
		tx = nil
		return nil, nil
	}

	newRev := curRev + 1
	if _, err := tx.Exec(
		"UPDATE files SET rev = ?, sha256 = '', size = 0, mtime_ms = ?, mtime_ns = ?, deleted = 1, updated_ms = ? WHERE path = ?",
		newRev, ts, ts*1_000_000, ts, relPath,
	); err != nil {
		return nil, err
	}
	res, err := tx.Exec(
		"INSERT INTO changelog (path, rev, sha256, size, mtime_ms, deleted, device, ts_ms) VALUES (?, ?, '', 0, ?, 1, ?, ?)",
		relPath, newRev, ts, device, ts,
	)
	if err != nil {
		return nil, err
	}
	seq, err := res.LastInsertId()
	if err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	tx = nil

	return &ChangeEvent{
		Seq:     seq,
		Path:    relPath,
		Rev:     newRev,
		Sha256:  "",
		Size:    0,
		MtimeMs: ts,
		Deleted: true,
	}, nil
}

func (s *StateDB) ListDeleted(limit int) ([]DeletedEntry, error) {
	rows, err := s.db.Query(`
		SELECT f.path, f.rev, f.updated_ms,
			(SELECT h.id FROM history h WHERE h.path = f.path ORDER BY h.id DESC LIMIT 1),
			(SELECT h.size FROM history h WHERE h.path = f.path ORDER BY h.id DESC LIMIT 1),
			(SELECT h.device FROM history h WHERE h.path = f.path ORDER BY h.id DESC LIMIT 1)
		FROM files f
		WHERE f.deleted = 1
		ORDER BY f.updated_ms DESC
		LIMIT ?
	`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]DeletedEntry, 0)
	for rows.Next() {
		var item DeletedEntry
		var histID sql.NullInt64
		var size sql.NullInt64
		var dev sql.NullString
		if err := rows.Scan(&item.Path, &item.Rev, &item.DeletedMs, &histID, &size, &dev); err != nil {
			return nil, err
		}
		if histID.Valid {
			v := histID.Int64
			item.HistoryID = &v
		}
		if size.Valid {
			item.Size = size.Int64
		}
		if dev.Valid {
			item.Device = dev.String
		}
		out = append(out, item)
	}
	return out, rows.Err()
}

func (s *StateDB) ListHistory(relPath string) ([]HistoryEntry, error) {
	rows, err := s.db.Query(
		"SELECT id, path, rev, sha256, size, blob_name, device, ts_ms FROM history WHERE path = ? ORDER BY id DESC",
		relPath,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]HistoryEntry, 0)
	for rows.Next() {
		var item HistoryEntry
		if err := rows.Scan(&item.ID, &item.Path, &item.Rev, &item.Sha256, &item.Size, &item.BlobName, &item.Device, &item.TsMs); err != nil {
			return nil, err
		}
		out = append(out, item)
	}
	return out, rows.Err()
}

func (s *StateDB) ListHistoryPrefix(prefix string, limit int) ([]HistoryEntry, error) {
	escaped := strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(prefix) + "%"
	rows, err := s.db.Query(
		`SELECT id, path, rev, sha256, size, blob_name, device, ts_ms FROM history WHERE path LIKE ? ESCAPE '\' ORDER BY id DESC LIMIT ?`,
		escaped, limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]HistoryEntry, 0)
	for rows.Next() {
		var item HistoryEntry
		if err := rows.Scan(&item.ID, &item.Path, &item.Rev, &item.Sha256, &item.Size, &item.BlobName, &item.Device, &item.TsMs); err != nil {
			return nil, err
		}
		out = append(out, item)
	}
	return out, rows.Err()
}

func (s *StateDB) GetHistoryEntry(relPath string, historyID int64) (*HistoryEntry, error) {
	row := s.db.QueryRow(
		"SELECT id, path, rev, sha256, size, blob_name, device, ts_ms FROM history WHERE path = ? AND id = ?",
		relPath, historyID,
	)
	var item HistoryEntry
	err := row.Scan(&item.ID, &item.Path, &item.Rev, &item.Sha256, &item.Size, &item.BlobName, &item.Device, &item.TsMs)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &item, nil
}

func (s *StateDB) GetLatestHistoryEntry(relPath string) (*HistoryEntry, error) {
	row := s.db.QueryRow(
		"SELECT id, path, rev, sha256, size, blob_name, device, ts_ms FROM history WHERE path = ? ORDER BY id DESC LIMIT 1",
		relPath,
	)
	var item HistoryEntry
	err := row.Scan(&item.ID, &item.Path, &item.Rev, &item.Sha256, &item.Size, &item.BlobName, &item.Device, &item.TsMs)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &item, nil
}

func (s *StateDB) CreateToken(name string, replace bool) (string, error) {
	clean := strings.TrimSpace(name)
	if clean == "" || len(clean) > 64 {
		return "", errors.New("device name must be 1-64 characters")
	}
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	token := "vs_" + base64.RawURLEncoding.EncodeToString(raw)
	sum := sha256.Sum256([]byte(token))
	digest := hex.EncodeToString(sum[:])
	ts := nowMs()

	tx, err := s.db.Begin()
	if err != nil {
		return "", err
	}
	defer func() {
		if tx != nil {
			_ = tx.Rollback()
		}
	}()

	var revoked int
	err = tx.QueryRow("SELECT revoked FROM tokens WHERE name = ?", clean).Scan(&revoked)
	if err == nil && revoked == 0 && !replace {
		return "", fmt.Errorf("active token already exists for '%s' (pass --replace to rotate)", clean)
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}

	if _, err := tx.Exec(`
		INSERT INTO tokens (name, token_hash, created_ms, last_seen_ms, revoked)
		VALUES (?, ?, ?, NULL, 0)
		ON CONFLICT(name) DO UPDATE SET
			token_hash = excluded.token_hash,
			created_ms = excluded.created_ms,
			last_seen_ms = NULL,
			revoked = 0
	`, clean, digest, ts); err != nil {
		return "", err
	}
	if err := tx.Commit(); err != nil {
		return "", err
	}
	tx = nil
	return token, nil
}

func (s *StateDB) ListTokens() ([]TokenInfo, error) {
	rows, err := s.db.Query("SELECT name, created_ms, last_seen_ms, revoked FROM tokens ORDER BY name ASC")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]TokenInfo, 0)
	for rows.Next() {
		var t TokenInfo
		var rev int
		if err := rows.Scan(&t.Name, &t.CreatedMs, &t.LastSeenMs, &rev); err != nil {
			return nil, err
		}
		t.Revoked = rev != 0
		out = append(out, t)
	}
	return out, rows.Err()
}

func (s *StateDB) RevokeToken(name string) (bool, error) {
	res, err := s.db.Exec("UPDATE tokens SET revoked = 1 WHERE name = ? AND revoked = 0", name)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

func (s *StateDB) IsDeviceActive(name string) bool {
	var revoked int
	err := s.db.QueryRow("SELECT revoked FROM tokens WHERE name = ?", name).Scan(&revoked)
	return err == nil && revoked == 0
}

func (s *StateDB) VerifyToken(rawToken string) string {
	if rawToken == "" || len(rawToken) > 256 {
		return ""
	}
	sum := sha256.Sum256([]byte(rawToken))
	digest := hex.EncodeToString(sum[:])

	var name, storedHash string
	err := s.db.QueryRow(
		"SELECT name, token_hash FROM tokens WHERE token_hash = ? AND revoked = 0",
		digest,
	).Scan(&name, &storedHash)
	if err != nil {
		return ""
	}
	if subtle.ConstantTimeCompare([]byte(storedHash), []byte(digest)) != 1 {
		return ""
	}

	ts := nowMs()
	s.seenMu.Lock()
	prev := s.lastSeen[name]
	shouldUpdate := ts-prev >= lastSeenThrottleMs
	if shouldUpdate {
		s.lastSeen[name] = ts
	}
	s.seenMu.Unlock()
	if shouldUpdate {
		_, _ = s.db.Exec("UPDATE tokens SET last_seen_ms = ? WHERE name = ?", ts, name)
	}
	return name
}
