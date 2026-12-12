package main

import (
	"compress/gzip"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func envOr(key, fallback string) string {
	if val := os.Getenv(key); val != "" {
		return val
	}
	return fallback
}

func defaultVaultPath() string {
	if val := os.Getenv("VAULT_SYNC_DIR"); val != "" {
		return val
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "/home/ri/vaults/Obsidian"
	}
	return filepath.Join(home, "vaults", "Obsidian")
}

func cmdServe(vaultDir, stateDir string, args []string) error {
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	host := fs.String("host", "127.0.0.1", "")
	port := fs.Int("port", defaultPort, "")
	pluginDir := fs.String("plugin-dir", envOr("VAULT_SYNC_PLUGIN_DIR", ""), "")
	maxFileMB := fs.Int("max-file-mb", defaultMaxFileMB, "")
	historyKeep := fs.Int("history-keep", defaultHistoryKeep, "")
	sweepInterval := fs.Int("sweep-interval", defaultSweepSeconds, "")
	if err := fs.Parse(args); err != nil {
		return err
	}

	server, err := newVaultSyncServer(
		vaultDir,
		stateDir,
		*pluginDir,
		*maxFileMB,
		*historyKeep,
		*sweepInterval,
	)
	if err != nil {
		return err
	}
	server.Start()

	addr := fmt.Sprintf("%s:%d", *host, *port)
	httpSrv := &http.Server{
		Addr:              addr,
		Handler:           server.Handler(),
		ReadHeaderTimeout: 15 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	errCh := make(chan error, 1)
	go func() {
		fmt.Printf("vault-sync: listening on %s (vault=%s)\n", addr, server.vaultRoot)
		if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
		close(errCh)
	}()

	select {
	case err := <-errCh:
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		server.Stop(ctx, httpSrv)
		cancel()
		return err
	case <-sigCh:
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		server.Stop(ctx, httpSrv)
		cancel()
		return nil
	}
}

func cmdToken(stateDir string, args []string) error {
	if len(args) < 1 {
		return errors.New("usage: vault-sync token <create|list|revoke> ...")
	}
	db, err := openStateDB(stateDir, defaultHistoryKeep)
	if err != nil {
		return err
	}
	defer db.Close()

	switch args[0] {
	case "create":
		replace := false
		var name string
		for _, a := range args[1:] {
			if a == "--replace" || a == "-replace" {
				replace = true
			} else if strings.HasPrefix(a, "-") {
				return fmt.Errorf("unknown flag: %s", a)
			} else if name == "" {
				name = a
			} else {
				return errors.New("usage: vault-sync token create <name> [--replace]")
			}
		}
		if name == "" {
			return errors.New("usage: vault-sync token create <name> [--replace]")
		}
		token, err := db.CreateToken(name, replace)
		if err != nil {
			return err
		}
		fmt.Printf("Device: %s\n", name)
		fmt.Printf("Token:  %s\n", token)
		return nil
	case "list":
		rows, err := db.ListTokens()
		if err != nil {
			return err
		}
		if len(rows) == 0 {
			fmt.Println("No tokens configured.")
			return nil
		}
		for _, row := range rows {
			state := "active"
			if row.Revoked {
				state = "revoked"
			}
			seen := "never"
			if row.LastSeenMs.Valid {
				seen = time.UnixMilli(row.LastSeenMs.Int64).Format("2006-01-02 15:04:05")
			}
			fmt.Printf("%-20s %-8s last_seen=%s\n", row.Name, state, seen)
		}
		return nil
	case "revoke":
		if len(args) != 2 {
			return errors.New("usage: vault-sync token revoke <name>")
		}
		ok, err := db.RevokeToken(args[1])
		if err != nil {
			return err
		}
		if !ok {
			fmt.Fprintf(os.Stderr, "No active token found for '%s'.\n", args[1])
			os.Exit(1)
		}
		fmt.Printf("Revoked token for '%s'.\n", args[1])
		return nil
	default:
		return errors.New("usage: vault-sync token <create|list|revoke> ...")
	}
}

func cmdStatus(vaultDir, stateDir string) error {
	db, err := openStateDB(stateDir, defaultHistoryKeep)
	if err != nil {
		return err
	}
	defer db.Close()

	absVault, _ := filepath.Abs(vaultDir)
	headSeq, err := db.HeadSeq()
	if err != nil {
		return err
	}
	liveCount, err := db.LiveCount()
	if err != nil {
		return err
	}
	tokens, err := db.ListTokens()
	if err != nil {
		return err
	}
	active := make([]string, 0)
	for _, t := range tokens {
		if !t.Revoked {
			active = append(active, t.Name)
		}
	}
	devText := "none"
	if len(active) > 0 {
		devText = strings.Join(active, ", ")
	}
	fmt.Printf("Vault:     %s\n", absVault)
	fmt.Printf("State:     %s\n", stateDir)
	fmt.Printf("Head seq:  %d\n", headSeq)
	fmt.Printf("Files:     %d\n", liveCount)
	fmt.Printf("Devices:   %s\n", devText)
	return nil
}

func cmdHistory(stateDir string, args []string) error {
	if len(args) != 1 {
		return errors.New("usage: vault-sync history <path>")
	}
	relPath, err := normalizeRelPath(args[0])
	if err != nil {
		return err
	}
	db, err := openStateDB(stateDir, defaultHistoryKeep)
	if err != nil {
		return err
	}
	defer db.Close()

	items, err := db.ListHistory(relPath)
	if err != nil {
		return err
	}
	if len(items) == 0 {
		fmt.Printf("No history for %s\n", relPath)
		return nil
	}
	for _, item := range items {
		ts := time.UnixMilli(item.TsMs).Format("2006-01-02 15:04:05")
		fmt.Printf("id=%d rev=%d size=%d by=%s at=%s\n", item.ID, item.Rev, item.Size, item.Device, ts)
	}
	return nil
}

func cmdRestore(vaultDir, stateDir string, args []string) error {
	if len(args) != 2 {
		return errors.New("usage: vault-sync restore <path> <history-id>")
	}
	relPath, err := normalizeRelPath(args[0])
	if err != nil {
		return err
	}
	historyID, err := strconv.ParseInt(args[1], 10, 64)
	if err != nil {
		return errors.New("invalid history id")
	}
	absVault, err := filepath.Abs(vaultDir)
	if err != nil {
		return err
	}
	target, err := safeDiskPath(absVault, relPath)
	if err != nil {
		return err
	}
	db, err := openStateDB(stateDir, defaultHistoryKeep)
	if err != nil {
		return err
	}
	defer db.Close()

	entry, err := db.GetHistoryEntry(relPath, historyID)
	if err != nil {
		return err
	}
	if entry == nil {
		fmt.Fprintln(os.Stderr, "History snapshot not found.")
		os.Exit(1)
	}
	blobPath := filepath.Join(db.historyDir, entry.BlobName)
	src, err := os.Open(blobPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "Snapshot blob missing on disk.")
		os.Exit(1)
	}
	defer src.Close()
	gz, err := gzip.NewReader(src)
	if err != nil {
		return err
	}
	defer gz.Close()

	parent := filepath.Dir(target)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return err
	}
	tmpPath := filepath.Join(parent, ".vault-sync-tmp-"+randomHex(8))
	dst, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	defer func() {
		if tmpPath != "" {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := io.CopyBuffer(dst, gz, make([]byte, chunkSize)); err != nil {
		_ = dst.Close()
		return err
	}
	if err := dst.Sync(); err != nil {
		_ = dst.Close()
		return err
	}
	if err := dst.Close(); err != nil {
		return err
	}
	_ = os.Chmod(tmpPath, 0o600)
	if err := os.Rename(tmpPath, target); err != nil {
		return err
	}
	tmpPath = ""
	fmt.Printf("Restored %s from snapshot id=%d.\n", relPath, historyID)
	return nil
}

func main() {
	root := flag.NewFlagSet("vault-sync", flag.ExitOnError)
	vaultDir := root.String("vault-dir", defaultVaultPath(), "")
	stateDir := root.String("state-dir", envOr("VAULT_SYNC_STATE_DIR", defaultStateDir), "")
	_ = root.Parse(os.Args[1:])

	rest := root.Args()
	if len(rest) < 1 {
		fmt.Fprintln(os.Stderr, "usage: vault-sync [--vault-dir DIR] [--state-dir DIR] <serve|token|status|history|restore>")
		os.Exit(2)
	}

	var err error
	switch rest[0] {
	case "serve":
		err = cmdServe(*vaultDir, *stateDir, rest[1:])
	case "token":
		err = cmdToken(*stateDir, rest[1:])
	case "status":
		err = cmdStatus(*vaultDir, *stateDir)
	case "history":
		err = cmdHistory(*stateDir, rest[1:])
	case "restore":
		err = cmdRestore(*vaultDir, *stateDir, rest[1:])
	default:
		err = fmt.Errorf("unknown subcommand: %s", rest[0])
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "vault-sync: %v\n", err)
		os.Exit(2)
	}
}
