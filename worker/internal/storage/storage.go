// Package storage writes outputs to the engine's bucket (R2 in production,
// Garage in dev and CI) with bucket-scoped credentials from the environment.
// Every upload sets Content-Type and Cache-Control explicitly (build spec:
// "Storage layout and playback delivery").
package storage

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"strings"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/aws/smithy-go"
)

// Immutable is the Cache-Control for anything under a run prefix except playlists.
const Immutable = "public, max-age=31536000, immutable"

// Headers are the two headers set on every object.
type Headers struct {
	ContentType  string
	CacheControl string
}

// HeadersFor returns the headers for an output object, by file name. This table
// matches MediaEngine::Storage.headers_for in the API.
func HeadersFor(key string, ready bool) Headers {
	name := path.Base(key)
	switch {
	case name == "master.m3u8":
		maxAge := 30
		if ready {
			maxAge = 300
		}
		return Headers{"application/vnd.apple.mpegurl", fmt.Sprintf("public, max-age=%d", maxAge)}
	case strings.HasSuffix(name, ".m3u8"):
		return Headers{"application/vnd.apple.mpegurl", "public, max-age=300"}
	case strings.HasSuffix(name, ".m4s"), strings.HasSuffix(name, ".mp4"):
		return Headers{"video/mp4", Immutable}
	case strings.HasSuffix(name, ".jpg"), strings.HasSuffix(name, ".jpeg"):
		return Headers{"image/jpeg", Immutable}
	case strings.HasSuffix(name, ".vtt"):
		return Headers{"text/vtt", Immutable}
	case strings.HasSuffix(name, ".m4a"):
		return Headers{"audio/mp4", Immutable}
	case strings.HasSuffix(name, ".json"):
		return Headers{"application/json", Immutable}
	default:
		return Headers{"application/octet-stream", Immutable}
	}
}

// Store is what the stages need from object storage.
type Store interface {
	PutFile(ctx context.Context, key, file string) error
	PutBytes(ctx context.Context, key string, body []byte) error
	Exists(ctx context.Context, key string) (bool, error)
	Get(ctx context.Context, key string) ([]byte, error)
}

// Config locates the bucket.
type Config struct {
	Endpoint        string
	Region          string
	Bucket          string
	AccessKeyID     string
	SecretAccessKey string
	ForcePathStyle  bool
}

// S3 is a Store backed by an S3-compatible API.
type S3 struct {
	client *s3.Client
	bucket string
}

// New returns an S3 store.
func New(cfg Config) *S3 {
	region := cfg.Region
	if region == "" {
		region = "auto"
	}
	awsCfg := aws.Config{
		Region:      region,
		Credentials: credentials.NewStaticCredentialsProvider(cfg.AccessKeyID, cfg.SecretAccessKey, ""),
		// R2 and Garage do not support every checksum the SDK sends by default.
		RequestChecksumCalculation: aws.RequestChecksumCalculationWhenRequired,
		ResponseChecksumValidation: aws.ResponseChecksumValidationWhenRequired,
	}
	client := s3.NewFromConfig(awsCfg, func(o *s3.Options) {
		if cfg.Endpoint != "" {
			o.BaseEndpoint = aws.String(cfg.Endpoint)
		}
		o.UsePathStyle = cfg.ForcePathStyle
	})
	return &S3{client: client, bucket: cfg.Bucket}
}

// PutFile uploads a local file.
func (s *S3) PutFile(ctx context.Context, key, file string) error {
	f, err := os.Open(file)
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return err
	}
	return s.put(ctx, key, f, info.Size())
}

// PutBytes uploads a small object from memory.
func (s *S3) PutBytes(ctx context.Context, key string, body []byte) error {
	return s.put(ctx, key, bytes.NewReader(body), int64(len(body)))
}

func (s *S3) put(ctx context.Context, key string, body io.ReadSeeker, size int64) error {
	headers := HeadersFor(key, false)
	_, err := s.client.PutObject(ctx, &s3.PutObjectInput{
		Bucket:        aws.String(s.bucket),
		Key:           aws.String(key),
		Body:          body,
		ContentLength: aws.Int64(size),
		ContentType:   aws.String(headers.ContentType),
		CacheControl:  aws.String(headers.CacheControl),
	})
	if err != nil {
		return fmt.Errorf("put %s: %w", key, err)
	}
	return nil
}

// Exists reports whether key is present.
func (s *S3) Exists(ctx context.Context, key string) (bool, error) {
	_, err := s.client.HeadObject(ctx, &s3.HeadObjectInput{Bucket: aws.String(s.bucket), Key: aws.String(key)})
	if err == nil {
		return true, nil
	}
	if isNotFound(err) {
		return false, nil
	}
	return false, fmt.Errorf("head %s: %w", key, err)
}

// Get reads an object of up to 64 MiB, such as a segment.
func (s *S3) Get(ctx context.Context, key string) ([]byte, error) {
	out, err := s.client.GetObject(ctx, &s3.GetObjectInput{Bucket: aws.String(s.bucket), Key: aws.String(key)})
	if err != nil {
		return nil, fmt.Errorf("get %s: %w", key, err)
	}
	defer out.Body.Close()
	return io.ReadAll(io.LimitReader(out.Body, 64<<20))
}

func isNotFound(err error) bool {
	var notFound *types.NotFound
	var noKey *types.NoSuchKey
	if errors.As(err, &notFound) || errors.As(err, &noKey) {
		return true
	}
	var apiErr smithy.APIError
	return errors.As(err, &apiErr) && (apiErr.ErrorCode() == "NotFound" || apiErr.ErrorCode() == "NoSuchKey")
}
