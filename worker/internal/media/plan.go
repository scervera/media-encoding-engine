// Package media runs ffprobe and ffmpeg. Arguments are always built as an array
// and passed without a shell (build spec: "Encoding spec").
package media

// Rung is one ladder step from the engine's plan.
type Rung struct {
	Name      string `json:"name"`
	Width     int    `json:"width"`
	Height    int    `json:"height"`
	CRF       int    `json:"crf"`
	MaxrateK  int    `json:"maxrate_k"`
	BufsizeK  int    `json:"bufsize_k"`
	VTTargetK int    `json:"vt_target_k"`
	VTMaxK    int    `json:"vt_max_k"`
	AudioK    int    `json:"audio_k"`
	First     bool   `json:"first"`
}

// Filters are the probe-driven normalizations from the plan.
type Filters struct {
	Deinterlace       bool `json:"deinterlace"`
	TonemapHDR        bool `json:"tonemap_hdr"`
	Rotation          int  `json:"rotation"`
	ConstantFrameRate bool `json:"constant_frame_rate"`
}

// Loudness is the loudnorm target. Zero values take the spec's defaults.
type Loudness struct {
	Disabled bool    `json:"disabled"`
	I        float64 `json:"i"`
	TP       float64 `json:"tp"`
	LRA      float64 `json:"lra"`
}

// WithDefaults fills the spec's targets: about -16 LUFS, true peak -1.5 dB.
func (l Loudness) WithDefaults() Loudness {
	if l.I == 0 {
		l.I = -16
	}
	if l.TP == 0 {
		l.TP = -1.5
	}
	if l.LRA == 0 {
		l.LRA = 11
	}
	return l
}

// Encoder is the H.264 encoder a rung is encoded with, by its ffmpeg name.
type Encoder string

const (
	X264         Encoder = "libx264"
	VideoToolbox Encoder = "h264_videotoolbox"
)

// EncodeSpec is everything one rung's ffmpeg run needs.
type EncodeSpec struct {
	// Encoder is the video encoder. Empty means X264.
	Encoder        Encoder
	Source         string
	OutDir         string
	Rung           Rung
	FrameRate      int
	SegmentSeconds int
	Filters        Filters
	HasAudio       bool
	// UntaggedHD comes from the source's ProbeSummary.
	UntaggedHD bool
	// Loudnorm is the measured second-pass filter, or "" to skip normalization.
	Loudnorm string
}
