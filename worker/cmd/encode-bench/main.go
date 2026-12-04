// Command encode-bench measures this machine's encoders with the worker's own
// ffmpeg arguments and prints Markdown for docs/benchmarks/. Run it through
// scripts/benchmark-encode.sh, which supplies the engine's rung table.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/scervera/media-encoding-engine/worker/internal/media"
)

type bench struct {
	tools    media.Tools
	vmaf     string
	source   string
	summary  media.ProbeSummary
	duration float64
	fps      int
}

func main() {
	source := flag.String("source", "", "video to encode, at least as tall as the largest rung")
	rungsFile := flag.String("rungs", "", "JSON array of rungs from the plan builder")
	ffmpeg := flag.String("ffmpeg", "ffmpeg", "the worker's ffmpeg")
	ffprobe := flag.String("ffprobe", "ffprobe", "the worker's ffprobe")
	vmaf := flag.String("vmaf-ffmpeg", "", "an ffmpeg with libvmaf; empty skips quality scores")
	fps := flag.Int("fps", 30, "the plan's output frame rate")
	slots := flag.String("slots", "1,2,3,4,6", "concurrency levels to try; empty skips the test")
	flag.Parse()
	log.SetFlags(0)

	var rungs []media.Rung
	data, err := os.ReadFile(*rungsFile)
	if err == nil {
		err = json.Unmarshal(data, &rungs)
	}
	if err != nil || len(rungs) == 0 {
		log.Fatalf("read -rungs: %v", err)
	}
	b := bench{tools: media.Tools{FFmpeg: *ffmpeg, FFprobe: *ffprobe}, vmaf: *vmaf, source: *source, fps: *fps}
	probe, err := b.tools.Probe(context.Background(), *source)
	if err != nil {
		log.Fatal(err)
	}
	b.summary = media.Summarize(probe)
	b.duration = b.summary.Duration

	encoders := []media.Encoder{media.X264}
	if b.tools.HasVideoToolbox(context.Background()) {
		encoders = []media.Encoder{media.VideoToolbox, media.X264}
	}

	fmt.Println("| Rung | Encoder | Speed | Average kbps | Peak kbps | VMAF mean | VMAF worst 1% |")
	fmt.Println("| --- | --- | --- | --- | --- | --- | --- |")
	for _, rung := range rungs {
		for _, encoder := range encoders {
			b.quality(rung, encoder)
		}
	}
	if *slots == "" {
		return
	}
	fmt.Println("\n| Encoder | Slots | Seconds for two full ladders | Source minutes per minute |")
	fmt.Println("| --- | --- | --- | --- |")
	for _, encoder := range encoders {
		for _, n := range strings.Split(*slots, ",") {
			count, err := strconv.Atoi(n)
			if err != nil || count < 1 {
				log.Fatalf("bad -slots value %q", n)
			}
			seconds := b.throughput(rungs, encoder, count)
			fmt.Printf("| %s | %d | %.1f | %.1f |\n", encoder, count, seconds, 2*b.duration/seconds)
		}
	}
}

// encode runs one rung into a new directory and returns it with the time taken.
func (b bench) encode(rung media.Rung, encoder media.Encoder) (string, float64) {
	dir, err := os.MkdirTemp("", "encode-bench-")
	if err != nil {
		log.Fatal(err)
	}
	started := time.Now()
	err = b.tools.Encode(context.Background(), media.EncodeSpec{
		Encoder: encoder, Source: b.source, OutDir: dir, Rung: rung, FrameRate: b.fps, SegmentSeconds: 6, HasAudio: true,
		UntaggedHD: b.summary.UntaggedHD,
	}, func(media.Progress) {})
	if err != nil {
		log.Fatalf("%s %s: %v", rung.Name, encoder, err)
	}
	return dir, time.Since(started).Seconds()
}

func (b bench) quality(rung media.Rung, encoder media.Encoder) {
	dir, seconds := b.encode(rung, encoder)
	defer os.RemoveAll(dir)
	text, _ := os.ReadFile(filepath.Join(dir, "index.m3u8"))
	playlist, err := media.ParsePlaylist(string(text))
	if err != nil {
		log.Fatal(err)
	}
	sizes := map[string]int64{}
	for _, s := range playlist.Segments {
		if info, err := os.Stat(filepath.Join(dir, s.URI)); err == nil {
			sizes[s.URI] = info.Size()
		}
	}
	peak, average, err := media.Bandwidth(playlist.Segments, sizes)
	if err != nil {
		log.Fatal(err)
	}
	mean, worst := "-", "-"
	if b.vmaf != "" {
		m, w := b.score(dir)
		mean, worst = fmt.Sprintf("%.1f", m), fmt.Sprintf("%.1f", w)
	}
	fmt.Printf("| %s | %s | %.1fx | %d | %d | %s | %s |\n",
		rung.Name, encoder, b.duration/seconds, average/1000, peak/1000, mean, worst)
}

// score compares a rung with the source as a viewer sees it: both at 1920x1080,
// on the plan's frame rate.
func (b bench) score(dir string) (mean, worst float64) {
	report := filepath.Join(dir, "vmaf.json")
	graph := fmt.Sprintf("[0:v]setpts=PTS-STARTPTS,scale=1920:1080:flags=bicubic,format=yuv420p[out];"+
		"[1:v]fps=%d,setpts=PTS-STARTPTS,scale=1920:1080:flags=bicubic,format=yuv420p[ref];"+
		"[out][ref]libvmaf=log_fmt=json:log_path=%s:n_threads=8", b.fps, report)
	out, err := exec.Command(b.vmaf, "-hide_banner", "-nostdin", "-loglevel", "error",
		"-i", filepath.Join(dir, "index.m3u8"), "-i", b.source, "-lavfi", graph, "-f", "null", "-").CombinedOutput()
	if err != nil {
		log.Fatalf("vmaf: %v: %s", err, out)
	}
	var result struct {
		Frames []struct {
			Metrics struct {
				VMAF float64 `json:"vmaf"`
			} `json:"metrics"`
		} `json:"frames"`
	}
	data, err := os.ReadFile(report)
	if err == nil {
		err = json.Unmarshal(data, &result)
	}
	if err != nil || len(result.Frames) == 0 {
		log.Fatalf("vmaf report: %v", err)
	}
	scores := make([]float64, len(result.Frames))
	for i, f := range result.Frames {
		scores[i] = f.Metrics.VMAF
		mean += f.Metrics.VMAF / float64(len(scores))
	}
	slices.Sort(scores)
	return mean, scores[len(scores)/100]
}

// throughput encodes two full ladders with n slots, as the work queue would.
func (b bench) throughput(rungs []media.Rung, encoder media.Encoder, n int) float64 {
	queue := make(chan media.Rung, 2*len(rungs))
	for range 2 {
		for _, rung := range rungs {
			queue <- rung
		}
	}
	close(queue)
	started := time.Now()
	var wg sync.WaitGroup
	for range n {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for rung := range queue {
				dir, _ := b.encode(rung, encoder)
				_ = os.RemoveAll(dir)
			}
		}()
	}
	wg.Wait()
	return time.Since(started).Seconds()
}
