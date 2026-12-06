package legacy

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
)

const (
	LegacyVaultAAD        = "XDial Profile Library v1"
	LegacyKeychainService = "com.kafeifei.xdial.configuration"
	LegacyKeychainAccount = "profile-library-key-v1"
	MaxVaultSize          = 32<<20 + 28
)

// DecryptVault decrypts an AES-256-GCM sealed legacy profiles.enc payload.
// Format: 12-byte nonce || ciphertext || 16-byte GCM tag, with AAD LegacyVaultAAD.
func DecryptVault(combined []byte, key []byte) ([]byte, error) {
	if len(key) != 32 {
		return nil, fmt.Errorf("旧配置库密钥长度无效：期望 32 字节，实际 %d 字节", len(key))
	}
	if len(combined) > MaxVaultSize {
		return nil, fmt.Errorf("旧配置库超过大小上限（最大 %d 字节）", MaxVaultSize)
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	minLen := gcm.NonceSize() + gcm.Overhead()
	if len(combined) < minLen {
		return nil, errors.New("旧配置库数据过短，不是有效的加密配置库")
	}
	plain, err := gcm.Open(nil, combined[:gcm.NonceSize()], combined[gcm.NonceSize():], []byte(LegacyVaultAAD))
	if err != nil {
		return nil, errors.New("旧配置库解密失败：密钥不匹配或文件已损坏")
	}
	return plain, nil
}

// ParseKeychainKey normalizes raw keychain bytes (either raw 32 bytes or 64-char hex).
func ParseKeychainKey(raw []byte) ([]byte, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 64 {
		decoded, err := hex.DecodeString(string(trimmed))
		if err == nil && len(decoded) == 32 {
			return decoded, nil
		}
	}
	if len(trimmed) == 32 {
		out := make([]byte, 32)
		copy(out, trimmed)
		return out, nil
	}
	if len(raw) == 32 {
		out := make([]byte, 32)
		copy(out, raw)
		return out, nil
	}
	return nil, fmt.Errorf("旧配置库密钥长度无效：期望 32 字节，实际 %d 字节", len(raw))
}

func readVaultFile(encPath string) ([]byte, error) {
	f, err := os.Open(encPath)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	data, err := io.ReadAll(io.LimitReader(f, MaxVaultSize+1))
	if err != nil {
		return nil, err
	}
	if len(data) > MaxVaultSize {
		return nil, fmt.Errorf("旧配置库超过大小上限（最大 %d 字节）", MaxVaultSize)
	}
	return data, nil
}
