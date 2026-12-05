// Package failure carries a stage error's stable code and whether a retry can
// help (build spec: "Retry policy"). Workers report these codes to the engine.
package failure

import (
	"errors"
	"fmt"
)

// Stable error codes. The engine and IGLESIUM key on these strings.
const (
	SourceUnreachable = "source_unreachable"
	SourceExpired     = "source_expired"
	SourceTooLarge    = "source_too_large"
	InvalidMedia      = "invalid_media"
	EncodeFailed      = "encode_failed"
	TranscribeFailed  = "transcribe_failed"
	UploadFailed      = "upload_failed"
	DiskPressure      = "disk_pressure"
	StageTimeout      = "stage_timeout"
	WorkerShutdown    = "worker_shutdown"
	UnsupportedStage  = "unsupported_stage"
)

// Error is a stage failure with a stable code.
type Error struct {
	Code      string
	Message   string
	Retryable bool
	Err       error
}

func (e *Error) Error() string {
	if e.Err != nil {
		return fmt.Sprintf("%s: %s: %v", e.Code, e.Message, e.Err)
	}
	return fmt.Sprintf("%s: %s", e.Code, e.Message)
}

func (e *Error) Unwrap() error { return e.Err }

// Permanent is a failure that retrying cannot fix.
func Permanent(code, format string, args ...any) *Error {
	return &Error{Code: code, Message: fmt.Sprintf(format, args...)}
}

// Transient is a failure a later attempt may not hit (network, 5xx, disk pressure).
func Transient(code string, err error, format string, args ...any) *Error {
	return &Error{Code: code, Message: fmt.Sprintf(format, args...), Retryable: true, Err: err}
}

// Classify returns the failure inside err, or a retryable one with fallbackCode.
func Classify(err error, fallbackCode string) *Error {
	var f *Error
	if errors.As(err, &f) {
		return f
	}
	return &Error{Code: fallbackCode, Message: err.Error(), Retryable: true, Err: err}
}
