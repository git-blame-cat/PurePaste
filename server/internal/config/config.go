package config

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// Config 保存 Go Hub 服务端运行参数，全部支持通过环境变量覆盖。
type Config struct {
	ListenAddr       string
	DataDir          string
	HubToken         string
	SpaceID          string
	KeyEpoch         int
	TLSCertFile      string
	TLSKeyFile       string
	MaxBlobStorageGB int64
	BlobTTLDays      int
	MaxEventDays     int
	MaxChunkBytes    int64
	DevMode          bool
}

// Load 从环境变量加载配置并应用合理默认值。
func Load(devMode bool) Config {
	dataDir := envString("PUREPASTE_DATA_DIR", "/data")
	if devMode && os.Getenv("PUREPASTE_DATA_DIR") == "" {
		dataDir = filepath.Join(".", ".dev-data")
	}
	return Config{
		ListenAddr:       envString("PUREPASTE_LISTEN_ADDR", ":8787"),
		DataDir:          dataDir,
		HubToken:         strings.TrimSpace(os.Getenv("PUREPASTE_HUB_TOKEN")),
		SpaceID:          strings.TrimSpace(os.Getenv("PUREPASTE_SPACE_ID")),
		KeyEpoch:         envInt("PUREPASTE_KEY_EPOCH", 0),
		TLSCertFile:      strings.TrimSpace(os.Getenv("PUREPASTE_TLS_CERT_FILE")),
		TLSKeyFile:       strings.TrimSpace(os.Getenv("PUREPASTE_TLS_KEY_FILE")),
		MaxBlobStorageGB: int64(envInt("MAX_BLOB_STORAGE_GB", 20)),
		BlobTTLDays:      envInt("BLOB_TTL_DAYS", 7),
		MaxEventDays:     envInt("MAX_EVENT_DAYS", 90),
		// 4 MiB 明文分块加上固定 30 字节 AEAD envelope 开销。
		MaxChunkBytes: int64(4*1024*1024 + 30),
		DevMode:       devMode,
	}
}

func envString(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envInt(key string, fallback int) int {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v < 0 {
		return fallback
	}
	return v
}
