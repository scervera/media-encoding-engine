package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPrepareScratchMakesSubdirectories(t *testing.T) {
	dir := t.TempDir()
	if err := prepareScratch(dir); err != nil {
		t.Fatal(err)
	}
	for _, sub := range []string{"sources", "tmp"} {
		if info, err := os.Stat(filepath.Join(dir, sub)); err != nil || !info.IsDir() {
			t.Errorf("%s was not created: %v", sub, err)
		}
	}
}

// An unmounted volume: the scratch directory must not be created on the
// startup disk in its place.
func TestPrepareScratchDoesNotCreateAMissingDirectory(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "Server HD", "scratch")
	err := prepareScratch(dir)
	if err == nil || !strings.Contains(err.Error(), "mounted") {
		t.Fatalf("want a missing-volume error, got %v", err)
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Errorf("the directory was created: %v", err)
	}
}

func TestPrepareScratchRefusesAFile(t *testing.T) {
	file := filepath.Join(t.TempDir(), "scratch")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := prepareScratch(file); err == nil {
		t.Fatal("want an error for a file")
	}
}
