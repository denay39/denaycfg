package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"golang.org/x/text/unicode/norm"
)

const inotifyWatchMask = uint32(
	syscall.IN_CLOSE_WRITE |
		syscall.IN_MOVED_FROM |
		syscall.IN_MOVED_TO |
		syscall.IN_CREATE |
		syscall.IN_DELETE |
		syscall.IN_DELETE_SELF |
		syscall.IN_MOVE_SELF,
)

type InotifyWatcher struct {
	vaultRoot string
	onPaths   func([]string)
	onRescan  func()

	mu      sync.Mutex
	fd      int
	file    *os.File
	wdToDir map[int]string
	dirToWd map[string]int
	done    chan struct{}
}

func newInotifyWatcher(vaultRoot string, onPaths func([]string), onRescan func()) *InotifyWatcher {
	return &InotifyWatcher{
		vaultRoot: vaultRoot,
		onPaths:   onPaths,
		onRescan:  onRescan,
		fd:        -1,
		wdToDir:   make(map[int]string),
		dirToWd:   make(map[string]int),
	}
}

func (w *InotifyWatcher) Start() bool {
	fd, err := syscall.InotifyInit1(syscall.IN_NONBLOCK | syscall.IN_CLOEXEC)
	if err != nil {
		return false
	}
	w.mu.Lock()
	w.fd = fd
	w.file = os.NewFile(uintptr(fd), "inotify")
	w.done = make(chan struct{})
	w.mu.Unlock()

	w.AddTree(w.vaultRoot)
	go w.readLoop()
	return true
}

func (w *InotifyWatcher) Stop() {
	w.mu.Lock()
	file := w.file
	done := w.done
	w.fd = -1
	w.file = nil
	w.wdToDir = make(map[int]string)
	w.dirToWd = make(map[string]int)
	w.mu.Unlock()

	if file != nil {
		_ = file.SetReadDeadline(time.Now())
		_ = file.Close()
		if done != nil {
			<-done
		}
	}
}

func (w *InotifyWatcher) relDir(dir string) string {
	if dir == w.vaultRoot {
		return ""
	}
	rel, err := filepath.Rel(w.vaultRoot, dir)
	if err != nil {
		return ""
	}
	return filepath.ToSlash(rel)
}

func (w *InotifyWatcher) AddTree(root string) {
	info, err := os.Lstat(root)
	if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return
	}

	stack := []string{root}
	for len(stack) > 0 {
		cur := stack[len(stack)-1]
		stack = stack[:len(stack)-1]

		st, err := os.Lstat(cur)
		if err != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
			continue
		}
		rel := w.relDir(cur)
		if rel != "" && isIgnoredPath(norm.NFC.String(rel)) {
			continue
		}

		w.mu.Lock()
		fd := w.fd
		_, already := w.dirToWd[cur]
		if fd >= 0 && !already {
			wd, addErr := syscall.InotifyAddWatch(fd, cur, inotifyWatchMask)
			if addErr == nil && wd >= 0 {
				w.wdToDir[wd] = cur
				w.dirToWd[cur] = wd
			}
		}
		w.mu.Unlock()

		entries, err := os.ReadDir(cur)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if entry.Type()&os.ModeSymlink != 0 {
				continue
			}
			if entry.IsDir() {
				stack = append(stack, filepath.Join(cur, entry.Name()))
			}
		}
	}
}

func (w *InotifyWatcher) removeSubtree(prefixDir string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	prefixSlash := prefixDir + string(os.PathSeparator)
	for dir, wd := range w.dirToWd {
		if dir == prefixDir || len(dir) > len(prefixDir) && dir[:len(prefixSlash)] == prefixSlash {
			delete(w.dirToWd, dir)
			delete(w.wdToDir, wd)
			if w.fd >= 0 {
				_, _ = syscall.InotifyRmWatch(w.fd, uint32(wd))
			}
		}
	}
}

func (w *InotifyWatcher) readLoop() {
	defer close(w.done)
	buf := make([]byte, 65536)

	for {
		w.mu.Lock()
		f := w.file
		w.mu.Unlock()
		if f == nil {
			return
		}

		n, err := f.Read(buf)
		if err != nil {
			if errors.Is(err, os.ErrClosed) || errors.Is(err, io.EOF) || errors.Is(err, os.ErrDeadlineExceeded) {
				return
			}
			time.Sleep(100 * time.Millisecond)
			continue
		}

		dirtySet := make(map[string]struct{})
		needRescan := false
		offset := 0
		for offset+16 <= n {
			wd := int(int32(binary.NativeEndian.Uint32(buf[offset : offset+4])))
			mask := binary.NativeEndian.Uint32(buf[offset+4 : offset+8])
			nameLen := int(binary.NativeEndian.Uint32(buf[offset+12 : offset+16]))
			offset += 16
			if offset+nameLen > n {
				needRescan = true
				break
			}
			rawName := bytes.TrimRight(buf[offset:offset+nameLen], "\x00")
			offset += nameLen

			if mask&syscall.IN_Q_OVERFLOW != 0 {
				needRescan = true
				continue
			}
			if mask&syscall.IN_IGNORED != 0 {
				w.mu.Lock()
				if oldDir, ok := w.wdToDir[wd]; ok {
					delete(w.wdToDir, wd)
					delete(w.dirToWd, oldDir)
				}
				w.mu.Unlock()
				continue
			}

			w.mu.Lock()
			baseDir, ok := w.wdToDir[wd]
			w.mu.Unlock()
			if !ok {
				continue
			}
			if mask&(syscall.IN_DELETE_SELF|syscall.IN_MOVE_SELF) != 0 {
				w.removeSubtree(baseDir)
				needRescan = true
				continue
			}
			if len(rawName) == 0 {
				continue
			}

			fullPath := filepath.Join(baseDir, string(rawName))
			relRaw, err := filepath.Rel(w.vaultRoot, fullPath)
			if err != nil {
				continue
			}
			relPath, err := normalizeRelPath(filepath.ToSlash(relRaw))
			if err != nil || isIgnoredPath(relPath) {
				continue
			}

			if mask&syscall.IN_ISDIR != 0 {
				if mask&(syscall.IN_CREATE|syscall.IN_MOVED_TO) != 0 {
					w.AddTree(fullPath)
					needRescan = true
				} else if mask&(syscall.IN_DELETE|syscall.IN_MOVED_FROM) != 0 {
					w.removeSubtree(fullPath)
					needRescan = true
				}
			} else {
				dirtySet[relPath] = struct{}{}
			}
		}

		if needRescan {
			w.AddTree(w.vaultRoot)
			w.onRescan()
		} else if len(dirtySet) > 0 {
			paths := make([]string, 0, len(dirtySet))
			for p := range dirtySet {
				paths = append(paths, p)
			}
			w.onPaths(paths)
		}
	}
}
