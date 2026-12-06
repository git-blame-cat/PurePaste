package config

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// Config 保存 Go Hub v3 服务端运行参数，全部支持通过环境变量覆盖。
type Config struct {
	ListenAddr        string
	DataDir           string
	HubToken          string
	SpaceID           string
	KeyEpoch          int
	TLSCertFile       string
	TLSKeyFile        string
	AllowInsecureHTTP bool
	MaxBlobStorageGB  int64
	MaxItems          int
	BlobTTLDays       int
	MaxItemDays       int
	MaxChunkBytes     int64
	DevMode           bool
}

// Load 从环境变量加载配置并应用合理默认值。
func Load(devMode bool) Config {
	dataDir := envString("PUREPASTE_DATA_DIR", "/data")
	if devMode && os.Getenv("PUREPASTE_DATA_DIR") == "" {
		dataDir = filepath.Join(".", ".dev-data")
	}
	maxItemDays := envInt("MAX_ITEM_DAYS", -1)
	if maxItemDays < 0 {
		maxItemDays = envInt("MAX_EVENT_DAYS", 90)
	}
	return Config{
		ListenAddr:        envString("PUREPASTE_LISTEN_ADDR", ":8787"),
		DataDir:           dataDir,
		HubToken:          strings.TrimSpace(os.Getenv("PUREPASTE_HUB_TOKEN")),
		SpaceID:           strings.TrimSpace(os.Getenv("PUREPASTE_SPACE_ID")),
		KeyEpoch:          envInt("PUREPASTE_KEY_EPOCH", 0),
		TLSCertFile:       strings.TrimSpace(os.Getenv("PUREPASTE_TLS_CERT_FILE")),
		TLSKeyFile:        strings.TrimSpace(os.Getenv("PUREPASTE_TLS_KEY_FILE")),
		AllowInsecureHTTP: envBool("PUREPASTE_ALLOW_INSECURE_HTTP", false),
		MaxBlobStorageGB:  int64(envInt("MAX_BLOB_STORAGE_GB", 20)),
		MaxItems:          envInt("MAX_ITEMS", 50000),
		BlobTTLDays:       envInt("BLOB_TTL_DAYS", 7),
		MaxItemDays:       maxItemDays,
		// 4 MiB 明文分块加上固定 30 字节 AEAD envelope 开销。
		MaxChunkBytes: int64(4*1024*1024 + 30),
		DevMode:       devMode,
	}
}

// MaxBlobStorageBytes 返回安全的密文总存储字节上限（0 表示不限制）。
func (c Config) MaxBlobStorageBytes() int64 {
	const gib = int64(1024 * 1024 * 1024)
	if c.MaxBlobStorageGB <= 0 || c.MaxBlobStorageGB > (1<<63-1)/gib {
		return 0
	}
	return c.MaxBlobStorageGB * gib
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

func envBool(key string, fallback bool) bool {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback
	}
	v, err := strconv.ParseBool(raw)
	if err != nil {
		return fallback
	}
	return v
}
