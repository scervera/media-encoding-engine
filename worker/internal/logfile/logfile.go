// Package logfile is a size-rotated log file. launchd holds the file it opened
// for a service's output, so newsyslog cannot rotate it; the agent rotates its own.
package logfile

import (
	"fmt"
	"os"
	"sync"
)

// Writer appends to Path and renames it to Path.1, Path.2, ... when it reaches
// MaxBytes, keeping Keep old files.
type Writer struct {
	Path     string
	MaxBytes int64
	Keep     int

	mu   sync.Mutex
	file *os.File
	size int64
}

// Write appends p, rotating first if p would pass MaxBytes.
func (w *Writer) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.file != nil && w.size+int64(len(p)) > w.MaxBytes {
		_ = w.file.Close()
		w.file = nil
		for i := w.Keep; i > 1; i-- {
			_ = os.Rename(fmt.Sprintf("%s.%d", w.Path, i-1), fmt.Sprintf("%s.%d", w.Path, i))
		}
		_ = os.Rename(w.Path, w.Path+".1")
	}
	if w.file == nil {
		file, err := os.OpenFile(w.Path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o640)
		if err != nil {
			return 0, err
		}
		info, err := file.Stat()
		if err != nil {
			_ = file.Close()
			return 0, err
		}
		w.file, w.size = file, info.Size()
	}
	n, err := w.file.Write(p)
	w.size += int64(n)
	return n, err
}
