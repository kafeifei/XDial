package compiler

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"

	"github.com/kafeifei/xdial/core/model"
)

// RuntimeFingerprintPrefix versions the runtime sing-box configuration hash format.
const RuntimeFingerprintPrefix = "runtime-v1:"

// computeFingerprintFromJSON deterministically hashes already-marshaled compact sing-box JSON.
// Go's encoding/json sorts all map keys lexicographically before serialization.
func computeFingerprintFromJSON(raw []byte) (string, error) {
	if len(raw) == 0 {
		return "", fmt.Errorf("配置为空，无法计算运行时指纹")
	}
	sum := sha256.Sum256(raw)
	return RuntimeFingerprintPrefix + hex.EncodeToString(sum[:]), nil
}

// computeConfigFingerprint deterministically hashes the compiled sing-box configuration map.
func computeConfigFingerprint(config map[string]any) (string, error) {
	if config == nil {
		return "", fmt.Errorf("配置为空，无法计算运行时指纹")
	}
	raw, err := json.Marshal(config)
	if err != nil {
		return "", fmt.Errorf("序列化配置计算指纹失败: %w", err)
	}
	return computeFingerprintFromJSON(raw)
}

// ComputeRuntimeFingerprint compiles lib under opts and returns its deterministic runtime fingerprint.
func ComputeRuntimeFingerprint(lib *model.Library, opts CompileOptions) (string, error) {
	res, err := Compile(lib, opts)
	if err != nil {
		return "", err
	}
	return res.RuntimeFingerprint, nil
}
