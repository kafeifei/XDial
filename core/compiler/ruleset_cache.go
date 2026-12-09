package compiler

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/sagernet/sing-box/common/srs"
	"github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	singjson "github.com/sagernet/sing/common/json"
)

const defaultRuleSetCacheMaxBytes = 4 * 1024 * 1024

// CachedRuleSetMeta describes a pre-materialized remote rule-set stored on local disk.
type CachedRuleSetMeta struct {
	URL       string `json:"url"`
	Format    string `json:"format"`
	FilePath  string `json:"file_path"`
	SizeBytes int    `json:"size_bytes"`
	HasDomain bool   `json:"has_domain"`
	HasIP     bool   `json:"has_ip"`
	HasOther  bool   `json:"has_other"`
	UpdatedAt int64  `json:"updated_at"`
}

// CacheRemoteRuleSet parses, validates, classifies, and atomically caches a remote rule-set on disk.
func CacheRemoteRuleSet(cacheDir, rawURL, formatHint string, content []byte, maxBytes int) (*CachedRuleSetMeta, error) {
	cleanDir := strings.TrimSpace(cacheDir)
	if cleanDir == "" {
		return nil, fmt.Errorf("规则集缓存目录不能为空")
	}
	trimmedURL := strings.TrimSpace(rawURL)
	if trimmedURL == "" {
		return nil, fmt.Errorf("远程规则集 URL 不能为空")
	}
	if maxBytes <= 0 {
		maxBytes = defaultRuleSetCacheMaxBytes
	}
	if len(content) == 0 {
		return nil, fmt.Errorf("远程规则集内容为空")
	}
	if len(content) > maxBytes {
		return nil, fmt.Errorf("远程规则集大小 %d 字节超过上限 %d 字节", len(content), maxBytes)
	}

	hint := strings.ToLower(strings.TrimSpace(formatHint))
	var format string
	switch hint {
	case "":
		if isJSONRuleSetURL(trimmedURL) {
			format = "source"
		} else {
			format = "binary"
		}
	case "source", "binary":
		format = hint
	default:
		return nil, fmt.Errorf("不支持的规则集格式 %q", formatHint)
	}

	plain, err := parsePlainRuleSet(format, content)
	if err != nil && hint == "" && format == "binary" {
		if fallbackPlain, fallbackErr := parsePlainRuleSet("source", content); fallbackErr == nil {
			plain = fallbackPlain
			format = "source"
			err = nil
		}
	}
	if err != nil {
		return nil, fmt.Errorf("解析远程规则集 (%s) 失败: %w", format, err)
	}

	hasDomain, hasIP, hasOther := classifyPlainRuleSet(plain)

	storedBytes := content
	if format == "source" {
		var srsBuf bytes.Buffer
		if err := srs.Write(&srsBuf, plain, constant.RuleSetVersionCurrent); err != nil {
			return nil, fmt.Errorf("编译远程规则集为二进制 .srs 失败: %w", err)
		}
		storedBytes = srsBuf.Bytes()
		format = "binary"
	}

	if err := os.MkdirAll(cleanDir, 0o700); err != nil {
		return nil, fmt.Errorf("创建规则集缓存目录失败: %w", err)
	}

	key := ruleSetCacheKey(trimmedURL)
	baseDir := filepath.Clean(cleanDir)
	dataPath := filepath.Join(baseDir, key+".srs")
	stalePath := filepath.Join(baseDir, key+".json")
	metaPath := filepath.Join(baseDir, key+".meta.json")

	if err := writeFileAtomic(dataPath, storedBytes, 0o600); err != nil {
		return nil, fmt.Errorf("写入规则集缓存文件失败: %w", err)
	}

	meta := CachedRuleSetMeta{
		URL:       trimmedURL,
		Format:    format,
		FilePath:  dataPath,
		SizeBytes: len(storedBytes),
		HasDomain: hasDomain,
		HasIP:     hasIP,
		HasOther:  hasOther,
		UpdatedAt: time.Now().Unix(),
	}
	metaJSON, err := json.MarshalIndent(meta, "", "  ")
	if err != nil {
		return nil, fmt.Errorf("序列化规则集元数据失败: %w", err)
	}
	if err := writeFileAtomic(metaPath, metaJSON, 0o600); err != nil {
		return nil, fmt.Errorf("写入规则集元数据失败: %w", err)
	}
	_ = os.Remove(stalePath)
	return &meta, nil
}

// LookupCachedRuleSet reads cached rule-set metadata for rawURL and verifies the data file exists and is non-empty.
func LookupCachedRuleSet(cacheDir, rawURL string) (*CachedRuleSetMeta, bool) {
	cleanDir := strings.TrimSpace(cacheDir)
	trimmedURL := strings.TrimSpace(rawURL)
	if cleanDir == "" || trimmedURL == "" {
		return nil, false
	}

	key := ruleSetCacheKey(trimmedURL)
	baseDir := filepath.Clean(cleanDir)
	metaPath := filepath.Join(baseDir, key+".meta.json")
	raw, err := os.ReadFile(metaPath)
	if err != nil {
		return nil, false
	}

	var meta CachedRuleSetMeta
	if err := json.Unmarshal(raw, &meta); err != nil {
		return nil, false
	}
	if meta.URL != trimmedURL {
		return nil, false
	}
	var ext string
	switch meta.Format {
	case "binary":
		ext = ".srs"
	case "source":
		ext = ".json"
	default:
		return nil, false
	}

	// Recompute FilePath inside cleanDir so container relocation (e.g. iOS/tvOS AppGroup UUID rotation)
	// never strands or leaks paths outside the active cache directory.
	resolvedPath := filepath.Join(baseDir, key+ext)
	info, err := os.Stat(resolvedPath)
	if err != nil || info.IsDir() || info.Size() == 0 {
		return nil, false
	}
	meta.FilePath = resolvedPath
	return &meta, true
}

func ruleSetCacheKey(trimmedURL string) string {
	sum := sha256.Sum256([]byte(trimmedURL))
	return hex.EncodeToString(sum[:])[:16]
}

func isJSONRuleSetURL(rawURL string) bool {
	if u, err := url.Parse(rawURL); err == nil {
		return strings.HasSuffix(strings.ToLower(u.Path), ".json")
	}
	return strings.HasSuffix(strings.ToLower(rawURL), ".json")
}

func parsePlainRuleSet(format string, content []byte) (option.PlainRuleSet, error) {
	var compat option.PlainRuleSetCompat
	var err error
	switch format {
	case "binary":
		compat, err = srs.Read(bytes.NewReader(content), true)
	case "source":
		compat, err = singjson.UnmarshalExtended[option.PlainRuleSetCompat](content)
	default:
		return option.PlainRuleSet{}, fmt.Errorf("unsupported format %q", format)
	}
	if err != nil {
		return option.PlainRuleSet{}, err
	}
	return compat.Upgrade()
}

func classifyPlainRuleSet(plain option.PlainRuleSet) (hasDomain, hasIP, hasOther bool) {
	if len(plain.Rules) == 0 {
		return false, false, true
	}
	for _, rule := range plain.Rules {
		walkHeadlessRule(rule, &hasDomain, &hasIP, &hasOther)
	}
	return hasDomain, hasIP, hasOther
}

func walkHeadlessRule(rule option.HeadlessRule, hasDomain, hasIP, hasOther *bool) {
	switch rule.Type {
	case "", constant.RuleTypeDefault:
		opt := rule.DefaultOptions
		ruleHasDomain := len(opt.Domain) > 0 ||
			len(opt.DomainSuffix) > 0 ||
			len(opt.DomainKeyword) > 0 ||
			len(opt.DomainRegex) > 0 ||
			opt.DomainMatcher != nil ||
			len(opt.AdGuardDomain) > 0 ||
			opt.AdGuardDomainMatcher != nil
		ruleHasIP := len(opt.IPCIDR) > 0 || opt.IPSet != nil
		ruleHasOther := opt.Invert ||
			len(opt.QueryType) > 0 ||
			len(opt.Network) > 0 ||
			len(opt.SourceIPCIDR) > 0 ||
			opt.SourceIPSet != nil ||
			len(opt.SourcePort) > 0 ||
			len(opt.SourcePortRange) > 0 ||
			len(opt.Port) > 0 ||
			len(opt.PortRange) > 0 ||
			len(opt.ProcessName) > 0 ||
			len(opt.ProcessPath) > 0 ||
			len(opt.ProcessPathRegex) > 0 ||
			len(opt.PackageName) > 0 ||
			len(opt.PackageNameRegex) > 0 ||
			len(opt.NetworkType) > 0 ||
			opt.NetworkIsExpensive ||
			opt.NetworkIsConstrained ||
			len(opt.WIFISSID) > 0 ||
			len(opt.WIFIBSSID) > 0 ||
			(opt.NetworkInterfaceAddress != nil && opt.NetworkInterfaceAddress.Size() > 0) ||
			len(opt.DefaultInterfaceAddress) > 0

		if !ruleHasDomain && !ruleHasIP && !ruleHasOther {
			ruleHasOther = true
		}
		if ruleHasDomain {
			*hasDomain = true
		}
		if ruleHasIP {
			*hasIP = true
		}
		if ruleHasOther {
			*hasOther = true
		}
	case constant.RuleTypeLogical:
		if rule.LogicalOptions.Invert || len(rule.LogicalOptions.Rules) == 0 {
			*hasOther = true
		}
		for _, sub := range rule.LogicalOptions.Rules {
			walkHeadlessRule(sub, hasDomain, hasIP, hasOther)
		}
	default:
		*hasOther = true
	}
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	base := filepath.Base(path)
	tmp, err := os.CreateTemp(dir, base+".tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}
