package logfile

import (
	"os"
	"path/filepath"
	"testing"
)

func TestRotatesAndKeepsTheNewestFiles(t *testing.T) {
	path := filepath.Join(t.TempDir(), "worker.log")
	w := &Writer{Path: path, MaxBytes: 10, Keep: 2}
	for _, line := range []string{"one-----\n", "two-----\n", "three---\n", "four----\n"} {
		if _, err := w.Write([]byte(line)); err != nil {
			t.Fatal(err)
		}
	}
	for file, want := range map[string]string{path: "four----\n", path + ".1": "three---\n", path + ".2": "two-----\n"} {
		if got, _ := os.ReadFile(file); string(got) != want {
			t.Errorf("%s = %q, want %q", filepath.Base(file), got, want)
		}
	}
	if _, err := os.Stat(path + ".3"); !os.IsNotExist(err) {
		t.Error("only Keep old files may remain")
	}
}

func TestAppendsAfterARestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "worker.log")
	for _, line := range []string{"a\n", "b\n"} {
		if _, err := (&Writer{Path: path, MaxBytes: 100, Keep: 1}).Write([]byte(line)); err != nil {
			t.Fatal(err)
		}
	}
	if got, _ := os.ReadFile(path); string(got) != "a\nb\n" {
		t.Errorf("got %q", got)
	}
}
