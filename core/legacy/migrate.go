package legacy

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"net/url"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"github.com/kafeifei/xdial/core/model"
)

type SkippedItem struct {
	Name   string `json:"name"`
	Reason string `json:"reason"`
}

type MigrationReport struct {
	Sources   int           `json:"sources"`
	Lines     int           `json:"lines"`
	Groups    int           `json:"groups"`
	RuleSets  int           `json:"rule_sets"`
	Scenarios int           `json:"scenarios"`
	Secrets   int           `json:"secrets"`
	Skipped   []SkippedItem `json:"skipped,omitempty"`
}

type MigrationResult struct {
	Library     *model.Library    `json:"library"`
	Credentials model.Credentials `json:"credentials"`
	Report      MigrationReport   `json:"report"`
}

// Legacy schema JSON structures (schema 3, backward-compatible with schema 1/2).

type legacyLibrary struct {
	SchemaVersion    int              `json:"schemaVersion"`
	Profiles         []legacyRecord   `json:"profiles"`
	Groups           []legacyLine     `json:"groups"`
	Scenarios        []legacyScenario `json:"scenarios"`
	ActiveScenarioID string           `json:"activeScenarioID"`
}

type legacyProfileSource struct {
	URL             string  `json:"url"`
	NodesOnly       bool    `json:"nodesOnly"`
	Format          string  `json:"format"`
	RefreshInterval float64 `json:"refreshInterval"`
}

type legacyRecord struct {
	ID      string               `json:"id"`
	Name    string               `json:"name"`
	Profile legacyProfile        `json:"profile"`
	Source  *legacyProfileSource `json:"source"`
}

type legacyProfile struct {
	Lines         []legacyLine      `json:"lines"`
	RuleSets      []legacyRuleSet   `json:"rule_sets"`
	Subscriptions []json.RawMessage `json:"subscriptions"`
	Tailscale     struct {
		Hostname string `json:"hostname"`
	} `json:"tailscale"`
}

type legacyLine struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Type       string `json:"type"`
	Enabled    *bool  `json:"enabled"`
	UDP        bool   `json:"udp"`
	UDPOverTCP bool   `json:"udp_over_tcp"`
	TFO        bool   `json:"tfo"`
	Insecure   bool   `json:"allow_insecure"`
	Insecure2  bool   `json:"insecure"`

	GroupMembers  []string `json:"group_members"`
	GroupDefault  string   `json:"group_default"`
	GroupURL      string   `json:"group_url"`
	GroupInterval string   `json:"group_interval"`

	NativeOptions json.RawMessage `json:"native_options"`

	VPNServer    string `json:"vpn_server"`
	VPNUsername  string `json:"vpn_username"`
	VPNPassword  string `json:"vpn_password"`
	VPNAuthGroup string `json:"vpn_auth_group"`

	TrojanServer   string `json:"trojan_server"`
	TrojanPort     int    `json:"trojan_port"`
	TrojanPassword string `json:"trojan_password"`
	TrojanSNI      string `json:"trojan_sni"`

	SSServer     string `json:"ss_server"`
	SSPort       int    `json:"ss_port"`
	SSMethod     string `json:"ss_method"`
	SSPassword   string `json:"ss_password"`
	SSPlugin     string `json:"ss_plugin"`
	SSPluginOpts string `json:"ss_plugin_opts"`

	VMessServer   string `json:"vmess_server"`
	VMessPort     int    `json:"vmess_port"`
	VMessUUID     string `json:"vmess_uuid"`
	VMessAltID    int    `json:"vmess_alt_id"`
	VMessSecurity string `json:"vmess_security"`

	VLESSServer string `json:"vless_server"`
	VLESSPort   int    `json:"vless_port"`
	VLESSUUID   string `json:"vless_uuid"`
	VLESSFlow   string `json:"vless_flow"`

	AnyTLSServer            string   `json:"anytls_server"`
	AnyTLSPort              int      `json:"anytls_port"`
	AnyTLSPassword          string   `json:"anytls_password"`
	AnyTLSSNI               string   `json:"anytls_sni"`
	AnyTLSClientFingerprint string   `json:"anytls_client_fingerprint"`
	AnyTLSALPN              []string `json:"anytls_alpn"`
	AnyTLSIdleCheck         int      `json:"anytls_idle_session_check_interval"`
	AnyTLSIdleTimeout       int      `json:"anytls_idle_session_timeout"`
	AnyTLSMinIdle           int      `json:"anytls_min_idle_session"`

	Hysteria2Server       string `json:"hysteria2_server"`
	Hysteria2Port         int    `json:"hysteria2_port"`
	Hysteria2Password     string `json:"hysteria2_password"`
	Hysteria2SNI          string `json:"hysteria2_sni"`
	Hysteria2UpMbps       int    `json:"hysteria2_up_mbps"`
	Hysteria2DownMbps     int    `json:"hysteria2_down_mbps"`
	Hysteria2ObfsType     string `json:"hysteria2_obfs_type"`
	Hysteria2ObfsPassword string `json:"hysteria2_obfs_password"`

	TUICServer            string `json:"tuic_server"`
	TUICPort              int    `json:"tuic_port"`
	TUICUUID              string `json:"tuic_uuid"`
	TUICPassword          string `json:"tuic_password"`
	TUICSNI               string `json:"tuic_sni"`
	TUICCongestionControl string `json:"tuic_congestion_control"`
	TUICUDPRelayMode      string `json:"tuic_udp_relay_mode"`

	TailscaleExitNode     string `json:"tailscale_exit_node"`
	TailscaleMagicDNS     bool   `json:"tailscale_magic_dns"`
	TailscaleHostname     string `json:"tailscale_hostname"`
	TailscaleAuthKey      string `json:"tailscale_auth_key"`
	TailscaleControlURL   string `json:"tailscale_control_url"`
	TailscaleAcceptRoutes bool   `json:"tailscale_accept_routes"`

	// Generic fallback fields if present in older/custom records
	Server     string `json:"server"`
	ServerPort int    `json:"server_port"`
	Username   string `json:"username"`
	Password   string `json:"password"`
	UUID       string `json:"uuid"`
	Method     string `json:"method"`
}

func (l *legacyLine) isEnabled() bool {
	return l.Enabled == nil || *l.Enabled
}

func (l *legacyLine) isGroup() bool {
	return l.Type == "selector" || l.Type == "urltest"
}

type legacyRuleSet struct {
	ID           string            `json:"id"`
	Name         string            `json:"name"`
	Type         string            `json:"type"`
	Enabled      *bool             `json:"enabled"`
	URL          string            `json:"url"`
	Format       string            `json:"format"`
	FetchLineID  string            `json:"fetch_line_id"`
	Invert       bool              `json:"invert"`
	NoResolve    bool              `json:"no_resolve"`
	Domains      []string          `json:"domains"`
	CIDRs        []string          `json:"cidrs"`
	Applications []legacyApp       `json:"applications"`
	Processes    []string          `json:"processes"`
	NativeRule   json.RawMessage   `json:"native_rule"`
	Conditions   []legacyRuleSet   `json:"conditions"`
}

func (r *legacyRuleSet) isEnabled() bool {
	return r.Enabled == nil || *r.Enabled
}

type legacyApp struct {
	BundleIdentifier string `json:"bundle_identifier"`
	Name             string `json:"name"`
	Path             string `json:"path"`
}

type legacyScenario struct {
	ID                    string          `json:"id"`
	Name                  string          `json:"name"`
	Bindings              []legacyBinding `json:"bindings"`
	DefaultLineID         string          `json:"default_line_id"`
	DefaultSubscriptionID string          `json:"default_subscription_id"`
	MatchOrder            []string        `json:"match_order"`
	MatchSSIDs            []string        `json:"match_ssids"`
	Icon                  string          `json:"icon"`
}

type legacyBinding struct {
	RuleSetID      string   `json:"rule_set_id"`
	LineID         string   `json:"line_id"`
	SubscriptionID string   `json:"subscription_id"`
	ConditionIDs   []string `json:"condition_ids"`
}

// MigrateVaultFile opens encPath read-only, decrypts it with key, and converts it to XDial v3 Library.
// The original file at encPath is never modified or deleted.
func MigrateVaultFile(encPath string, key []byte) (*MigrationResult, error) {
	sealed, err := readVaultFile(encPath)
	if err != nil {
		return nil, err
	}
	normKey, err := ParseKeychainKey(key)
	if err != nil {
		return nil, err
	}
	plain, err := DecryptVault(sealed, normKey)
	if err != nil {
		return nil, err
	}
	return MigratePlaintext(plain)
}

// MigratePlaintext converts a decrypted legacy profiles JSON payload into an XDial v3 Library.
func MigratePlaintext(plainJSON []byte) (*MigrationResult, error) {
	var raw legacyLibrary
	if err := json.Unmarshal(plainJSON, &raw); err != nil {
		return nil, fmt.Errorf("旧配置库 JSON 解析失败：%w", err)
	}
	if raw.SchemaVersion < 1 || raw.SchemaVersion > 3 {
		return nil, fmt.Errorf("不支持的旧配置库版本 schemaVersion=%d（仅支持 schema 1~3）", raw.SchemaVersion)
	}

	m := &migrator{
		raw:         &raw,
		lib:         model.DefaultLibrary(),
		creds:       model.Credentials{},
		usedTargets: map[string]bool{model.LineDirect: true, model.LineBlock: true},
		usedSources: map[string]bool{},
		usedRules:   map[string]bool{},
		usedScens:   map[string]bool{},
		lineIDs:     map[string]string{},
		lineTypes:   map[string]string{},
		condMap:     map[string]*migratedCond{},
		rsMembers:   map[string][]string{},
	}
	m.lib.Scenarios = nil
	m.lib.Settings.ActiveScenarioID = ""

	if raw.SchemaVersion < 3 {
		m.report.Skipped = append(m.report.Skipped, SkippedItem{
			Name:   fmt.Sprintf("schemaVersion=%d", raw.SchemaVersion),
			Reason: "检测到旧版 schema，已自动兼容展开内嵌线路组",
		})
	}

	m.migrateSourcesAndLines()
	m.migrateGroups()
	m.sanitizeLineDetours()
	m.buildRoutingIndex()
	m.migrateRuleSets()
	m.migrateScenarios()

	if len(m.lib.Scenarios) == 0 {
		m.lib.Scenarios = []model.Scenario{
			{
				ID:          "default",
				Name:        "默认直连",
				Icon:        "globe",
				FinalLineID: model.LineDirect,
			},
		}
		m.lib.Settings.ActiveScenarioID = "default"
	} else if m.lib.Settings.ActiveScenarioID == "" {
		m.lib.Settings.ActiveScenarioID = m.lib.Scenarios[0].ID
	}

	if err := m.lib.Validate(); err != nil {
		return nil, fmt.Errorf("迁移后配置校验失败：%w", err)
	}

	m.report.Sources = len(m.lib.Sources)
	m.report.Lines = len(m.lib.Lines)
	m.report.Groups = len(m.lib.Groups)
	m.report.RuleSets = len(m.lib.RuleSets)
	m.report.Scenarios = len(m.lib.Scenarios)
	m.report.Secrets = len(m.creds)

	return &MigrationResult{
		Library:     m.lib,
		Credentials: m.creds,
		Report:      m.report,
	}, nil
}

type migratedCond struct {
	oldRule legacyRuleSet
	newID   string
	skipped bool
}

type migrator struct {
	raw         *legacyLibrary
	lib         *model.Library
	creds       model.Credentials
	report      MigrationReport
	usedTargets map[string]bool
	usedSources map[string]bool
	usedRules   map[string]bool
	usedScens   map[string]bool

	// lineIDs maps old line/group ID -> new ID ("direct" for direct, "" if skipped/disabled-invalid)
	lineIDs       map[string]string
	lineTypes     map[string]string
	embeddedGrps  []legacyLine
	condMap       map[string]*migratedCond
	rsMembers     map[string][]string
	skippedLineID map[string]bool

	// Pre-built routing indexes and caches (populated after sanitizeLineDetours)
	lineByID          map[string]model.Line
	groupByID         map[string]model.LineGroup
	enabledBySource   map[string][]model.Line
	activeTargetCache map[string]bool
	endpointCache     map[string]endpointReach
}

var nonIDChars = regexp.MustCompile(`[^a-z0-9]+`)

func makeUniqueID(kind, name string, used map[string]bool) string {
	base := strings.Trim(nonIDChars.ReplaceAllString(strings.ToLower(name), "-"), "-")
	if len(base) > 48 {
		base = strings.TrimRight(base[:48], "-")
	}
	if strings.IndexFunc(base, func(r rune) bool { return r >= 'a' && r <= 'z' }) < 0 {
		base = strings.Trim(kind+"-"+base, "-")
	}
	if base == "" || model.IsReservedTargetID(base) {
		base = kind + "-1"
	}
	id := base
	for n := 2; used[id]; n++ {
		id = fmt.Sprintf("%s-%d", base, n)
	}
	used[id] = true
	return id
}

func sanitizeLegacyRuleEntry(s string) string {
	return strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Cc, r) || unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, s))
}

func (m *migrator) addSkipped(name, reason string) {
	m.report.Skipped = append(m.report.Skipped, SkippedItem{Name: name, Reason: reason})
}

func (m *migrator) setCred(ref, val string) {
	if val == "" {
		return
	}
	m.creds[ref] = val
}

func (m *migrator) migrateSourcesAndLines() {
	m.skippedLineID = map[string]bool{}
	for idx, rec := range m.raw.Profiles {
		srcName := strings.TrimSpace(rec.Name)
		if srcName == "" {
			srcName = fmt.Sprintf("旧配置 %d", idx+1)
		}
		srcID := makeUniqueID("legacy", srcName, m.usedSources)
		src := model.Source{
			ID:   srcID,
			Name: srcName,
			Kind: model.SourceImported,
		}
		if rec.Source != nil && strings.TrimSpace(rec.Source.URL) != "" {
			src.Kind = model.SourceSubscription
			src.URL = strings.TrimSpace(rec.Source.URL)
			if rec.Source.RefreshInterval >= 60 {
				src.AutoUpdateIntervalMinutes = int(rec.Source.RefreshInterval / 60)
			}
		} else if len(rec.Profile.Subscriptions) > 0 {
			for _, rawSub := range rec.Profile.Subscriptions {
				var subObj struct {
					URL string `json:"url"`
				}
				if json.Unmarshal(rawSub, &subObj) == nil && strings.TrimSpace(subObj.URL) != "" {
					src.Kind = model.SourceSubscription
					src.URL = strings.TrimSpace(subObj.URL)
					break
				}
			}
			src.ImportWarnings = append(src.ImportWarnings, fmt.Sprintf("旧配置包含 %d 条订阅记录，已保留导入的节点与规则", len(rec.Profile.Subscriptions)))
		}
		m.lib.Sources = append(m.lib.Sources, src)

		for _, l := range rec.Profile.Lines {
			if l.isGroup() {
				// Schema 1/2 compatibility: lift embedded groups into global group migration list.
				m.embeddedGrps = append(m.embeddedGrps, l)
				continue
			}
			if l.Type == "direct" {
				m.lineIDs[l.ID] = model.LineDirect
				continue
			}
			if l.Type == "block" || l.Type == "reject" {
				m.lineIDs[l.ID] = model.LineBlock
				continue
			}

			lineName := strings.TrimSpace(l.Name)
			if lineName == "" {
				lineName = l.Type + " 线路"
			}
			newID := makeUniqueID("line", lineName, m.usedTargets)
			ln, skipReason := m.convertLine(l, rec, srcID, newID, lineName)
			if skipReason != "" {
				delete(m.usedTargets, newID)
				m.skippedLineID[l.ID] = true
				m.addSkipped("线路 "+lineName, skipReason)
				continue
			}
			if !l.isEnabled() {
				ln.Enabled = model.BoolPtr(false)
			}
			m.lineIDs[l.ID] = ln.ID
			m.lineTypes[ln.ID] = ln.Type
			m.lib.Lines = append(m.lib.Lines, ln)
		}
	}
}

func (m *migrator) convertLine(l legacyLine, rec legacyRecord, sourceID, newID, name string) (model.Line, string) {
	ln := model.Line{
		ID:         newID,
		Name:       name,
		SourceID:   sourceID,
		UDPOverTCP: l.UDP || l.UDPOverTCP,
	}
	insecure := l.Insecure || l.Insecure2

	switch l.Type {
	case "shadowsocks", "ss":
		ln.Type = model.LineTypeShadowsocks
		ln.Server = firstNonEmpty(l.SSServer, l.Server)
		ln.ServerPort = portOrZero(l.SSPort, l.ServerPort)
		ln.Method = firstNonEmpty(l.SSMethod, l.Method)
		ln.Plugin = l.SSPlugin
		ln.PluginOpts = l.SSPluginOpts
		if pw := firstNonEmpty(l.SSPassword, l.Password); pw != "" {
			ref := "cred:" + newID
			m.setCred(ref, pw)
			ln.CredentialRef = ref
		}
	case "trojan":
		ln.Type = model.LineTypeTrojan
		ln.Server = firstNonEmpty(l.TrojanServer, l.Server)
		ln.ServerPort = portOrZero(l.TrojanPort, l.ServerPort)
		if pw := firstNonEmpty(l.TrojanPassword, l.Password); pw != "" {
			ref := "cred:" + newID
			m.setCred(ref, pw)
			ln.CredentialRef = ref
		}
		ln.TLS = &model.TLSOptions{
			Enabled:    true,
			ServerName: l.TrojanSNI,
			Insecure:   insecure,
		}
	case "vmess":
		ln.Type = model.LineTypeVMess
		ln.Server = firstNonEmpty(l.VMessServer, l.Server)
		ln.ServerPort = portOrZero(l.VMessPort, l.ServerPort)
		ln.AlterID = l.VMessAltID
		ln.Security = firstNonEmpty(l.VMessSecurity, "auto")
		if uuid := firstNonEmpty(l.VMessUUID, l.UUID); uuid != "" {
			ref := "cred:" + newID
			m.setCred(ref, uuid)
			ln.CredentialRef = ref
		}
		if insecure {
			ln.TLS = &model.TLSOptions{Insecure: true}
		}
	case "vless":
		ln.Type = model.LineTypeVLESS
		ln.Server = firstNonEmpty(l.VLESSServer, l.Server)
		ln.ServerPort = portOrZero(l.VLESSPort, l.ServerPort)
		ln.Flow = l.VLESSFlow
		if uuid := firstNonEmpty(l.VLESSUUID, l.UUID); uuid != "" {
			ref := "cred:" + newID
			m.setCred(ref, uuid)
			ln.CredentialRef = ref
		}
		if insecure {
			ln.TLS = &model.TLSOptions{Insecure: true}
		}
	case "anytls":
		ln.Type = model.LineTypeAnyTLS
		ln.Server = firstNonEmpty(l.AnyTLSServer, l.Server)
		ln.ServerPort = portOrZero(l.AnyTLSPort, l.ServerPort)
		if pw := firstNonEmpty(l.AnyTLSPassword, l.Password); pw != "" {
			ref := "cred:" + newID
			m.setCred(ref, pw)
			ln.CredentialRef = ref
		}
		sni := firstNonEmpty(l.AnyTLSSNI, ln.Server)
		ln.TLS = &model.TLSOptions{
			Enabled:         true,
			ServerName:      sni,
			Insecure:        insecure,
			ALPN:            append([]string(nil), l.AnyTLSALPN...),
			UTLSFingerprint: l.AnyTLSClientFingerprint,
		}
		extra := map[string]any{}
		if l.AnyTLSIdleCheck > 0 {
			extra["idle_session_check_interval"] = fmt.Sprintf("%ds", l.AnyTLSIdleCheck)
		}
		if l.AnyTLSIdleTimeout > 0 {
			extra["idle_session_timeout"] = fmt.Sprintf("%ds", l.AnyTLSIdleTimeout)
		}
		if l.AnyTLSMinIdle > 0 {
			extra["min_idle_session"] = l.AnyTLSMinIdle
		}
		if len(extra) > 0 {
			ln.Extra = extra
		}
	case "hysteria2":
		ln.Type = model.LineTypeHysteria2
		ln.Server = firstNonEmpty(l.Hysteria2Server, l.Server)
		ln.ServerPort = portOrZero(l.Hysteria2Port, l.ServerPort)
		ln.UpMbps = l.Hysteria2UpMbps
		ln.DownMbps = l.Hysteria2DownMbps
		ln.ObfsType = l.Hysteria2ObfsType
		if pw := firstNonEmpty(l.Hysteria2Password, l.Password); pw != "" {
			ref := "cred:" + newID
			m.setCred(ref, pw)
			ln.CredentialRef = ref
		}
		if l.Hysteria2ObfsPassword != "" {
			obfsRef := "cred:" + newID + ":obfs"
			m.setCred(obfsRef, l.Hysteria2ObfsPassword)
			ln.ObfsPasswordRef = obfsRef
		}
		ln.TLS = &model.TLSOptions{
			Enabled:    true,
			ServerName: l.Hysteria2SNI,
			Insecure:   insecure,
		}
	case "tuic":
		ln.Type = model.LineTypeTUIC
		ln.Server = firstNonEmpty(l.TUICServer, l.Server)
		ln.ServerPort = portOrZero(l.TUICPort, l.ServerPort)
		ln.UUID = firstNonEmpty(l.TUICUUID, l.UUID)
		ln.CongestionControl = l.TUICCongestionControl
		ln.UDPRelayMode = l.TUICUDPRelayMode
		if pw := firstNonEmpty(l.TUICPassword, l.Password); pw != "" {
			ref := "cred:" + newID
			m.setCred(ref, pw)
			ln.CredentialRef = ref
		}
		ln.TLS = &model.TLSOptions{
			Enabled:    true,
			ServerName: l.TUICSNI,
			Insecure:   insecure,
		}
	case "socks", "socks5":
		ln.Type = model.LineTypeSOCKS
		ln.Server = l.Server
		ln.ServerPort = portOrZero(l.ServerPort, 0)
		ln.Username = l.Username
		if l.Password != "" {
			ref := "cred:" + newID
			m.setCred(ref, l.Password)
			ln.CredentialRef = ref
		}
	case "http":
		ln.Type = model.LineTypeHTTP
		ln.Server = l.Server
		ln.ServerPort = portOrZero(l.ServerPort, 0)
		ln.Username = l.Username
		if l.Password != "" {
			ref := "cred:" + newID
			m.setCred(ref, l.Password)
			ln.CredentialRef = ref
		}
		if insecure {
			ln.TLS = &model.TLSOptions{Enabled: true, Insecure: true}
		}
	case "vpn", "openconnect":
		ln.Type = model.LineTypeOpenConnect
		ln.Server = firstNonEmpty(l.VPNServer, l.Server)
		ln.Username = firstNonEmpty(l.VPNUsername, l.Username)
		if pw := firstNonEmpty(l.VPNPassword, l.Password); pw != "" {
			ref := "cred:" + newID
			m.setCred(ref, pw)
			ln.CredentialRef = ref
		}
		ln.OpenConnect = &model.OpenConnectOptions{
			Flavor:    "anyconnect",
			AuthGroup: l.VPNAuthGroup,
		}
		if insecure {
			ln.TLS = &model.TLSOptions{Insecure: true}
		}
	case "tailscale":
		ln.Type = model.LineTypeTailscale
		hostname := firstNonEmpty(l.TailscaleHostname, rec.Profile.Tailscale.Hostname)
		if strings.HasPrefix(hostname, "xdial-next-") {
			hostname = "xdial-" + strings.TrimPrefix(hostname, "xdial-next-")
		}
		tsOpts := &model.TailscaleOptions{
			Hostname:     hostname,
			ControlURL:   l.TailscaleControlURL,
			AcceptRoutes: l.TailscaleAcceptRoutes,
			ExitNode:     l.TailscaleExitNode,
		}
		if l.TailscaleAuthKey != "" {
			authRef := "cred:" + newID + ":authkey"
			m.setCred(authRef, l.TailscaleAuthKey)
			tsOpts.AuthKeyRef = authRef
		}
		ln.Tailscale = tsOpts
	default:
		return model.Line{}, fmt.Sprintf("不支持的旧线路类型 %q", l.Type)
	}

	if l.TFO {
		if ln.Type == model.LineTypeAnyTLS {
			m.addSkipped(fmt.Sprintf("线路 %s TFO", ln.Name), "AnyTLS 与 TCP Fast Open 不兼容，已自动移除 tcp_fast_open")
		} else {
			if ln.Extra == nil {
				ln.Extra = map[string]any{}
			}
			ln.Extra["tcp_fast_open"] = true
		}
	}

	if err := applyNativeOptions(&ln, l.NativeOptions); err != nil {
		return model.Line{}, fmt.Sprintf("解析 native_options 失败: %v", err)
	}

	// Validate minimum required fields so Library.Validate() will always pass.
	switch ln.Type {
	case model.LineTypeOpenConnect:
		if strings.TrimSpace(ln.Server) == "" {
			return model.Line{}, "缺少 OpenConnect/AnyConnect 服务器地址"
		}
	case model.LineTypeTailscale:
		// No required fields
	case model.LineTypeWireGuard:
		if ln.WireGuard == nil || len(ln.WireGuard.LocalAddress) == 0 || len(ln.WireGuard.Peers) == 0 {
			return model.Line{}, "WireGuard 线路缺少 local_address 或 peers"
		}
	default:
		if strings.TrimSpace(ln.Server) == "" || ln.ServerPort == 0 {
			return model.Line{}, "缺少服务器地址或端口"
		}
		if (ln.Type == model.LineTypeVMess || ln.Type == model.LineTypeVLESS || ln.Type == model.LineTypeTUIC) &&
			strings.TrimSpace(ln.UUID) == "" && ln.CredentialRef == "" {
			return model.Line{}, fmt.Sprintf("%s 线路缺少 UUID", ln.Type)
		}
	}

	return ln, ""
}

func applyNativeOptions(ln *model.Line, raw json.RawMessage) error {
	if len(raw) == 0 || string(raw) == "null" {
		return nil
	}
	var opts map[string]any
	if err := json.Unmarshal(raw, &opts); err != nil {
		return err
	}
	if len(opts) == 0 {
		return nil
	}

	for k, v := range opts {
		switch k {
		case "server":
			if s, ok := v.(string); ok && ln.Server == "" {
				ln.Server = s
			}
		case "server_port":
			if p := asUint16(v); p > 0 && ln.ServerPort == 0 {
				ln.ServerPort = p
			}
		case "method":
			if s, ok := v.(string); ok && ln.Method == "" {
				ln.Method = s
			}
		case "security":
			if s, ok := v.(string); ok && ln.Security == "" {
				ln.Security = s
			}
		case "flow":
			if s, ok := v.(string); ok && ln.Flow == "" {
				ln.Flow = s
			}
		case "network":
			if s, ok := v.(string); ok && ln.Network == "" {
				ln.Network = s
			}
		case "plugin":
			if s, ok := v.(string); ok && ln.Plugin == "" {
				ln.Plugin = s
			}
		case "plugin_opts":
			if s, ok := v.(string); ok && ln.PluginOpts == "" {
				ln.PluginOpts = s
			}
		case "udp_over_tcp":
			switch uot := v.(type) {
			case bool:
				if uot {
					ln.UDPOverTCP = true
				}
			case map[string]any:
				if en, ok := uot["enabled"].(bool); ok && en {
					ln.UDPOverTCP = true
				}
			}
		case "tls":
			if tm, ok := v.(map[string]any); ok && len(tm) > 0 {
				mergeNativeTLS(ln, tm)
			}
		case "transport":
			if tr, ok := v.(map[string]any); ok && len(tr) > 0 {
				mergeNativeTransport(ln, tr)
			}
		case "multiplex":
			if mx, ok := v.(map[string]any); ok && len(mx) > 0 {
				mergeNativeMultiplex(ln, mx)
			}
		default:
			if v == nil {
				continue
			}
			if ln.Extra == nil {
				ln.Extra = map[string]any{}
			}
			ln.Extra[k] = v
		}
	}
	return nil
}

func mergeNativeTLS(ln *model.Line, tm map[string]any) {
	if ln.TLS == nil {
		ln.TLS = &model.TLSOptions{}
	}
	if en, ok := tm["enabled"].(bool); ok {
		ln.TLS.Enabled = en
	}
	if sni, ok := tm["server_name"].(string); ok && sni != "" {
		ln.TLS.ServerName = sni
	}
	if ins, ok := tm["insecure"].(bool); ok && ins {
		ln.TLS.Insecure = true
	}
	if alpn := asStringSlice(tm["alpn"]); len(alpn) > 0 {
		ln.TLS.ALPN = alpn
	}
	if cert, ok := tm["certificate_pem"].(string); ok && cert != "" {
		ln.TLS.CertificatePEM = cert
	} else if cert, ok := tm["certificate"].(string); ok && cert != "" {
		ln.TLS.CertificatePEM = cert
	}
	if fp, ok := tm["utls_fingerprint"].(string); ok && fp != "" {
		ln.TLS.UTLSFingerprint = fp
	}
	if utlsMap, ok := tm["utls"].(map[string]any); ok {
		if fp, ok := utlsMap["fingerprint"].(string); ok && fp != "" {
			ln.TLS.UTLSFingerprint = fp
		}
	}
	if rm, ok := tm["reality"].(map[string]any); ok {
		ro := &model.RealityOptions{}
		if en, ok := rm["enabled"].(bool); ok {
			ro.Enabled = en
		}
		if pk, ok := rm["public_key"].(string); ok {
			ro.PublicKey = pk
		}
		if sid, ok := rm["short_id"].(string); ok {
			ro.ShortID = sid
		}
		if ro.Enabled || ro.PublicKey != "" {
			ro.Enabled = true
			ln.TLS.Enabled = true
			ln.TLS.Reality = ro
		}
	}
	if !ln.TLS.Enabled && ln.TLS.ServerName == "" && !ln.TLS.Insecure && len(ln.TLS.ALPN) == 0 &&
		ln.TLS.UTLSFingerprint == "" && ln.TLS.CertificatePEM == "" && ln.TLS.Reality == nil {
		ln.TLS = nil
	}
}

func mergeNativeTransport(ln *model.Line, tr map[string]any) {
	t := &model.TransportOptions{}
	if typ, ok := tr["type"].(string); ok {
		t.Type = typ
	}
	if p, ok := tr["path"].(string); ok {
		t.Path = p
	}
	if h := asStringSlice(tr["host"]); len(h) > 0 {
		t.Host = h
	}
	if hdrs, ok := tr["headers"].(map[string]any); ok && len(hdrs) > 0 {
		t.Headers = map[string]string{}
		for hk, hv := range hdrs {
			switch val := hv.(type) {
			case string:
				t.Headers[hk] = val
			case []any:
				if len(val) > 0 {
					if s, ok := val[0].(string); ok {
						t.Headers[hk] = s
					}
				}
			}
		}
	}
	if sn, ok := tr["service_name"].(string); ok {
		t.ServiceName = sn
	}
	if med := asUint32(tr["max_early_data"]); med > 0 {
		t.MaxEarlyData = med
	}
	if edhn, ok := tr["early_data_header_name"].(string); ok {
		t.EarlyDataHeaderName = edhn
	}
	if t.Type != "" || t.Path != "" || t.ServiceName != "" || len(t.Host) > 0 || len(t.Headers) > 0 {
		ln.Transport = t
	}
}

func mergeNativeMultiplex(ln *model.Line, mx map[string]any) {
	mOpts := &model.MultiplexOptions{}
	if en, ok := mx["enabled"].(bool); ok {
		mOpts.Enabled = en
	}
	if proto, ok := mx["protocol"].(string); ok {
		mOpts.Protocol = proto
	}
	if mc := asInt(mx["max_connections"]); mc > 0 {
		mOpts.MaxConnections = mc
	}
	if pad, ok := mx["padding"].(bool); ok {
		mOpts.Padding = pad
	}
	if mOpts.Enabled || mOpts.Protocol != "" || mOpts.MaxConnections > 0 || mOpts.Padding {
		ln.Multiplex = mOpts
	}
}

func (m *migrator) migrateGroups() {
	allGroups := make([]legacyLine, 0, len(m.raw.Groups)+len(m.embeddedGrps))
	allGroups = append(allGroups, m.raw.Groups...)
	allGroups = append(allGroups, m.embeddedGrps...)

	// Pass 1: allocate stable IDs for groups so nested groups resolve properly.
	validGroupIDs := map[string]string{}
	for _, g := range allGroups {
		if !g.isGroup() {
			continue
		}
		name := strings.TrimSpace(g.Name)
		if name == "" {
			name = "线路组"
		}
		newID := makeUniqueID("group", name, m.usedTargets)
		validGroupIDs[g.ID] = newID
		m.lineIDs[g.ID] = newID
	}

	// Pass 2: convert members and validate mode constraints.
	for _, g := range allGroups {
		if !g.isGroup() {
			continue
		}
		newID := validGroupIDs[g.ID]
		mode := model.GroupModeSelector
		if g.Type == "urltest" {
			mode = model.GroupModeURLTest
		}

		var members []string
		seen := map[string]bool{}
		for _, oldMem := range g.GroupMembers {
			target, ok := m.resolveTarget(oldMem)
			if !ok || target == "" || target == newID || seen[target] {
				continue
			}
			if target == model.LineBlock {
				m.addSkipped("线路组 "+g.Name+" 成员 block", "线路组不能包含阻断目标")
				continue
			}
			if mode == model.GroupModeURLTest {
				if target == model.LineDirect {
					m.addSkipped("自动测速组 "+g.Name+" 成员 direct", "urltest 组不能包含直连")
					continue
				}
				lt := m.lineTypes[target]
				if lt == model.LineTypeOpenConnect || lt == model.LineTypeTailscale {
					m.addSkipped("自动测速组 "+g.Name+" 成员 "+target, "urltest 组不能包含 VPN/Tailscale 端点")
					continue
				}
			}
			seen[target] = true
			members = append(members, target)
		}

		if len(members) == 0 {
			delete(m.usedTargets, newID)
			delete(m.lineIDs, g.ID)
			m.skippedLineID[g.ID] = true
			m.addSkipped("线路组 "+g.Name, "没有可迁移的有效成员")
			continue
		}

		grp := model.LineGroup{
			ID:      newID,
			Name:    firstNonEmpty(strings.TrimSpace(g.Name), newID),
			Mode:    mode,
			Members: members,
		}
		if mode == model.GroupModeSelector && g.GroupDefault != "" {
			if sel, ok := m.resolveTarget(g.GroupDefault); ok && seen[sel] {
				grp.Selected = sel
			} else {
				grp.Selected = members[0]
			}
		}
		if mode == model.GroupModeURLTest {
			grp.TestURL = g.GroupURL
			grp.Interval = g.GroupInterval
		}
		m.lib.Groups = append(m.lib.Groups, grp)
	}

	// Break any accidental group cycles to guarantee Validate() passes.
	m.breakGroupCycles()
}

func (m *migrator) breakGroupCycles() {
	groupIdx := map[string]int{}
	for i, g := range m.lib.Groups {
		groupIdx[g.ID] = i
	}
	state := map[string]int{} // 0=unvisited, 1=visiting, 2=done
	var dfs func(id string)
	dfs = func(id string) {
		state[id] = 1
		idx, ok := groupIdx[id]
		if !ok {
			state[id] = 2
			return
		}
		var clean []string
		for _, mem := range m.lib.Groups[idx].Members {
			if _, isGrp := groupIdx[mem]; isGrp {
				if state[mem] == 1 {
					m.addSkipped("线路组循环引用 "+id+" -> "+mem, "已自动移除循环引用成员")
					continue
				}
				if state[mem] == 0 {
					dfs(mem)
				}
			}
			clean = append(clean, mem)
		}
		m.lib.Groups[idx].Members = clean
		if m.lib.Groups[idx].Selected != "" {
			found := false
			for _, mem := range clean {
				if mem == m.lib.Groups[idx].Selected {
					found = true
					break
				}
			}
			if !found {
				if len(clean) > 0 {
					m.lib.Groups[idx].Selected = clean[0]
				} else {
					m.lib.Groups[idx].Selected = ""
				}
			}
		}
		state[id] = 2
	}
	for _, g := range m.lib.Groups {
		if state[g.ID] == 0 {
			dfs(g.ID)
		}
	}

	// Iteratively prune any groups that became empty after breaking cycles,
	// and remove references to those dropped groups from remaining groups.
	for {
		dropped := map[string]bool{}
		var keptGroups []model.LineGroup
		for _, g := range m.lib.Groups {
			if len(g.Members) == 0 {
				dropped[g.ID] = true
				delete(m.usedTargets, g.ID)
				m.addSkipped("线路组 "+g.Name, "打破循环引用后成员为空，已自动移除")
				continue
			}
			keptGroups = append(keptGroups, g)
		}
		if len(dropped) == 0 {
			break
		}
		m.lib.Groups = keptGroups
		for oldID, newID := range m.lineIDs {
			if dropped[newID] {
				delete(m.lineIDs, oldID)
				m.skippedLineID[oldID] = true
			}
		}
		for i := range m.lib.Groups {
			var filtered []string
			for _, mem := range m.lib.Groups[i].Members {
				if !dropped[mem] {
					filtered = append(filtered, mem)
				}
			}
			m.lib.Groups[i].Members = filtered
			if m.lib.Groups[i].Selected != "" && dropped[m.lib.Groups[i].Selected] {
				if len(filtered) > 0 {
					m.lib.Groups[i].Selected = filtered[0]
				} else {
					m.lib.Groups[i].Selected = ""
				}
			}
		}
	}
}

func (m *migrator) migrateRuleSets() {
	for idx, rec := range m.raw.Profiles {
		srcID := ""
		if idx < len(m.lib.Sources) {
			srcID = m.lib.Sources[idx].ID
		}
		for _, r := range rec.Profile.RuleSets {
			if r.Type != "group" {
				m.rsMembers[r.ID] = []string{r.ID}
				m.convertSingleRuleSet(r, r.isEnabled(), srcID)
				continue
			}
			for _, cond := range r.Conditions {
				m.rsMembers[r.ID] = append(m.rsMembers[r.ID], cond.ID)
				cCopy := cond
				if cCopy.Name == "" || cCopy.Name == r.Name {
					cCopy.Name = r.Name
				} else {
					cCopy.Name = r.Name + " · " + cCopy.Name
				}
				m.convertSingleRuleSet(cCopy, r.isEnabled() && cond.isEnabled(), srcID)
			}
		}
	}
}

func (m *migrator) convertSingleRuleSet(r legacyRuleSet, enabled bool, sourceID string) {
	cond := &migratedCond{oldRule: r}
	m.condMap[r.ID] = cond

	label := firstNonEmpty(strings.TrimSpace(r.Name), r.ID)
	if !enabled {
		cond.skipped = true
		m.addSkipped("规则 "+label, "旧版中处于关闭状态，已跳过")
		return
	}

	switch r.Type {
	case "application":
		cond.skipped = true
		m.addSkipped("规则 "+label, "Packet Tunnel 不支持按进程/应用分流，已跳过该应用规则")
		return

	case "manual":
		rs := model.RuleSet{
			Name:     label,
			SourceID: sourceID,
			Kind:     model.RuleSetInline,
		}
		for _, d := range r.Domains {
			d = sanitizeLegacyRuleEntry(d)
			if d != "" {
				rs.DomainSuffixes = append(rs.DomainSuffixes, d)
			}
		}
		for _, cidr := range r.CIDRs {
			cidr = sanitizeLegacyRuleEntry(cidr)
			if cidr == "" {
				continue
			}
			if _, err := netip.ParsePrefix(cidr); err == nil {
				rs.IPCIDRs = append(rs.IPCIDRs, cidr)
			} else if _, err := netip.ParseAddr(cidr); err == nil {
				rs.IPCIDRs = append(rs.IPCIDRs, cidr)
			} else {
				m.addSkipped("规则 "+label+" CIDR "+cidr, "无效的 IP/CIDR 格式，已忽略")
			}
		}
		if len(r.Applications) > 0 || len(r.Processes) > 0 {
			m.addSkipped("规则 "+label+" 中的进程/应用条件", "Packet Tunnel 不支持按进程/应用分流，已剥离进程条件并保留其余域名/IP 条件")
		}
		if !rs.HasDomainConditions() && !rs.HasIPConditions() {
			cond.skipped = true
			m.addSkipped("规则 "+label, "规则无有效域名或 IP 条件，已跳过")
			return
		}
		rs.ID = makeUniqueID("rule", label, m.usedRules)
		cond.newID = rs.ID
		m.lib.RuleSets = append(m.lib.RuleSets, rs)

	case "native":
		rs, info, err := parseNativeRuleSet(label, sourceID, r.NativeRule)
		if err != nil {
			cond.skipped = true
			m.addSkipped("规则 "+label, fmt.Sprintf("原生规则解析失败: %v", err))
			return
		}
		if info.procRemoved {
			m.addSkipped("规则 "+label+" 中的进程/应用条件", "Packet Tunnel 不支持按进程/应用分流，已剥离进程条件")
		}
		if info.hasInvert {
			m.addSkipped("规则 "+label+" 中的 invert 条件", "原生规则内嵌 invert=true 暂不支持，已跳过对应取反子规则")
		}
		if len(info.unsupportedKeys) > 0 {
			m.addSkipped("规则 "+label+" 中的不支持条件", fmt.Sprintf("原生规则包含不支持的条件键 (%s)，已忽略这些条件", strings.Join(info.unsupportedKeys, ", ")))
		}
		if !rs.HasDomainConditions() && !rs.HasIPConditions() && len(rs.Ports) == 0 && len(rs.PortRanges) == 0 {
			cond.skipped = true
			m.addSkipped("规则 "+label, "剥离不支持的条件后无剩余域名/IP/端口条件，已跳过")
			return
		}
		rs.ID = makeUniqueID("rule", label, m.usedRules)
		cond.newID = rs.ID
		m.lib.RuleSets = append(m.lib.RuleSets, rs)

	case "url":
		u, err := url.Parse(strings.TrimSpace(r.URL))
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			cond.skipped = true
			m.addSkipped("规则 "+label, fmt.Sprintf("无效的远程规则集 URL %q", r.URL))
			return
		}
		rs := model.RuleSet{
			ID:       makeUniqueID("rule", label, m.usedRules),
			Name:     label,
			SourceID: sourceID,
			Kind:     model.RuleSetRemote,
			URL:      strings.TrimSpace(r.URL),
			Format:   detectLegacyRemoteFormat(r),
		}
		if r.FetchLineID != "" && r.FetchLineID != model.LineDirect {
			if target, ok := m.resolveTarget(r.FetchLineID); ok && target != "" && target != model.LineBlock && m.isTargetActiveForRouting(target) {
				rs.DownloadDetour = target
			} else {
				m.addSkipped("规则 "+label+" 的下载代理", "原下载线路不可用或已停用，已改为直连下载")
			}
		}
		cond.newID = rs.ID
		m.lib.RuleSets = append(m.lib.RuleSets, rs)

	default:
		cond.skipped = true
		m.addSkipped("规则 "+label, fmt.Sprintf("不支持的规则类型 %q", r.Type))
	}
}

func detectLegacyRemoteFormat(r legacyRuleSet) string {
	switch strings.ToLower(strings.TrimSpace(r.Format)) {
	case "srs", "binary":
		return "binary"
	case "json", "source":
		return "source"
	}
	if strings.EqualFold(path.Ext(r.URL), ".json") {
		return "source"
	}
	return "binary"
}

type nativeRuleParseInfo struct {
	procRemoved     bool
	hasInvert       bool
	unsupportedKeys []string
}

func parseNativeRuleSet(name, sourceID string, raw json.RawMessage) (model.RuleSet, nativeRuleParseInfo, error) {
	rs := model.RuleSet{
		Name:     name,
		SourceID: sourceID,
		Kind:     model.RuleSetInline,
	}
	var info nativeRuleParseInfo
	if len(raw) == 0 || string(raw) == "null" {
		return rs, info, fmt.Errorf("规则内容为空")
	}

	var anyVal any
	if err := json.Unmarshal(raw, &anyVal); err != nil {
		return rs, info, err
	}

	var ruleMaps []map[string]any
	switch v := anyVal.(type) {
	case map[string]any:
		if inner, ok := v["rules"].([]any); ok {
			if len(v) > 1 {
				for k := range v {
					if k != "rules" {
						info.unsupportedKeys = append(info.unsupportedKeys, k)
					}
				}
			}
			for _, item := range inner {
				if im, ok := item.(map[string]any); ok {
					ruleMaps = append(ruleMaps, im)
				}
			}
		} else {
			ruleMaps = append(ruleMaps, v)
		}
	case []any:
		for _, item := range v {
			if im, ok := item.(map[string]any); ok {
				ruleMaps = append(ruleMaps, im)
			}
		}
	default:
		return rs, info, fmt.Errorf("原生规则格式无效")
	}

	unsupportedSet := map[string]bool{}
	for _, k := range info.unsupportedKeys {
		unsupportedSet[k] = true
	}
	info.unsupportedKeys = nil

	for _, rm := range ruleMaps {
		if inv, ok := rm["invert"].(bool); ok && inv {
			info.hasInvert = true
			for k := range rm {
				switch k {
				case "process_name", "process_path", "process_path_regex", "package_name", "package_name_regex":
					info.procRemoved = true
				case "invert", "domain", "domain_suffix", "domain_keyword", "domain_regex", "ip_cidr", "port", "port_range":
				default:
					unsupportedSet[k] = true
				}
			}
			continue
		}
		for k := range rm {
			switch k {
			case "process_name", "process_path", "process_path_regex", "package_name", "package_name_regex":
				info.procRemoved = true
			case "domain", "domain_suffix", "domain_keyword", "domain_regex", "ip_cidr", "port", "port_range", "invert":
			default:
				unsupportedSet[k] = true
			}
		}
		rs.Domains = append(rs.Domains, asStringSlice(rm["domain"])...)
		rs.DomainSuffixes = append(rs.DomainSuffixes, asStringSlice(rm["domain_suffix"])...)
		rs.DomainKeywords = append(rs.DomainKeywords, asStringSlice(rm["domain_keyword"])...)
		for _, re := range asStringSlice(rm["domain_regex"]) {
			if _, err := regexp.Compile(re); err == nil {
				rs.DomainRegexes = append(rs.DomainRegexes, re)
			}
		}
		for _, cidr := range asStringSlice(rm["ip_cidr"]) {
			if _, err := netip.ParsePrefix(cidr); err == nil {
				rs.IPCIDRs = append(rs.IPCIDRs, cidr)
			} else if _, err := netip.ParseAddr(cidr); err == nil {
				rs.IPCIDRs = append(rs.IPCIDRs, cidr)
			}
		}
		for _, p := range asUint16Slice(rm["port"]) {
			rs.Ports = append(rs.Ports, p)
		}
		for _, pr := range asStringSlice(rm["port_range"]) {
			if model.IsValidPortRange(pr) {
				rs.PortRanges = append(rs.PortRanges, pr)
			}
		}
	}
	if len(unsupportedSet) > 0 {
		info.unsupportedKeys = make([]string, 0, len(unsupportedSet))
		for k := range unsupportedSet {
			info.unsupportedKeys = append(info.unsupportedKeys, k)
		}
		slices.Sort(info.unsupportedKeys)
	}
	return rs, info, nil
}

func (m *migrator) migrateScenarios() {
	scenarios := append([]legacyScenario(nil), m.raw.Scenarios...)
	// Put active scenario first.
	for i, s := range scenarios {
		if s.ID == m.raw.ActiveScenarioID && i > 0 {
			scenarios = append(append([]legacyScenario{s}, scenarios[:i]...), scenarios[i+1:]...)
			break
		}
	}

	for _, s := range scenarios {
		scenName := firstNonEmpty(strings.TrimSpace(s.Name), "场景")
		if len(s.MatchSSIDs) > 0 {
			m.addSkipped("场景 "+scenName+" 按 Wi-Fi SSID 切换", "XDial v3 不支持按 Wi-Fi SSID 自动切换场景")
		}

		// Expand bindings into ordered condition IDs respecting MatchOrder.
		selected := map[string]legacyBinding{}
		owners := map[string]string{}
		var natural []string
		for _, b := range s.Bindings {
			if b.SubscriptionID != "" {
				m.addSkipped("场景 "+scenName+" 中的订阅直绑规则", "不再支持规则直接绑定到订阅ID，已跳过该绑定")
				continue
			}
			ids, ok := m.rsMembers[b.RuleSetID]
			if !ok {
				m.addSkipped("场景 "+scenName+" 规则绑定 "+b.RuleSetID, "引用的规则集在旧库中不存在，已跳过")
				continue
			}
			if len(b.ConditionIDs) > 0 {
				memberSet := map[string]bool{}
				for _, id := range ids {
					memberSet[id] = true
				}
				var filtered []string
				for _, cid := range b.ConditionIDs {
					if memberSet[cid] {
						filtered = append(filtered, cid)
					}
				}
				ids = filtered
			}
			for _, cid := range ids {
				if _, dup := selected[cid]; dup || m.condMap[cid] == nil {
					continue
				}
				selected[cid] = b
				owners[cid] = b.RuleSetID
				natural = append(natural, cid)
			}
		}

		var order []string
		seen := map[string]bool{}
		for _, cid := range s.MatchOrder {
			if _, ok := selected[cid]; ok && !seen[cid] {
				order = append(order, cid)
				seen[cid] = true
			}
		}
		for _, cid := range natural {
			if seen[cid] {
				continue
			}
			at := len(order)
			if len(s.MatchOrder) > 0 {
				for i := len(order) - 1; i >= 0; i-- {
					if owners[order[i]] == owners[cid] {
						at = i + 1
						break
					}
				}
			}
			order = append(order[:at], append([]string{cid}, order[at:]...)...)
			seen[cid] = true
		}

		finalID := model.LineDirect
		if s.DefaultSubscriptionID != "" {
			m.addSkipped("场景 "+scenName+" 默认出口订阅", "不再支持默认出口直接指向订阅，已回退为直连")
		} else if s.DefaultLineID != "" {
			if target, ok := m.resolveTarget(s.DefaultLineID); ok && target != "" && m.isTargetActiveForRouting(target) {
				finalID = target
			} else {
				m.addSkipped("场景 "+scenName+" 默认线路", "原默认线路不可用或已停用，已回退为直连")
			}
		}

		var rules []model.ScenarioRule
		for _, cid := range order {
			cond := m.condMap[cid]
			b := selected[cid]
			if cond == nil || cond.skipped || cond.newID == "" {
				m.addSkipped("场景 "+scenName+" 规则绑定 "+firstNonEmpty(condName(cond), cid), "引用的规则集已被跳过，已同步移除对应场景规则")
				continue
			}
			lineID, ok := m.resolveTarget(b.LineID)
			if !ok || lineID == "" || !m.isTargetActiveForRouting(lineID) {
				m.addSkipped("场景 "+scenName+" 规则绑定 "+cond.oldRule.Name, "绑定的目标线路不可用或已停用，已跳过该规则")
				continue
			}
			rules = append(rules, model.ScenarioRule{
				RuleSetID: cond.newID,
				LineID:    lineID,
				Invert:    cond.oldRule.Invert,
			})
		}

		sc := model.Scenario{
			ID:          makeUniqueID("scenario", scenName, m.usedScens),
			Name:        scenName,
			Icon:        s.Icon,
			Rules:       rules,
			FinalLineID: finalID,
		}
		m.enforceEndpointLimit(&sc)
		m.lib.Scenarios = append(m.lib.Scenarios, sc)
		if s.ID == m.raw.ActiveScenarioID && m.lib.Settings.ActiveScenarioID == "" {
			m.lib.Settings.ActiveScenarioID = sc.ID
		}
	}
}

type endpointReach struct {
	ocIDs []string
	tsIDs []string
}

func (m *migrator) buildRoutingIndex() {
	m.lineByID = make(map[string]model.Line, len(m.lib.Lines))
	m.enabledBySource = map[string][]model.Line{}
	for _, ln := range m.lib.Lines {
		m.lineByID[ln.ID] = ln
		if ln.IsEnabled() && ln.SourceID != "" {
			m.enabledBySource[ln.SourceID] = append(m.enabledBySource[ln.SourceID], ln)
		}
	}
	m.groupByID = make(map[string]model.LineGroup, len(m.lib.Groups))
	for _, grp := range m.lib.Groups {
		m.groupByID[grp.ID] = grp
	}
	m.activeTargetCache = map[string]bool{
		model.LineDirect: true,
		model.LineBlock:  true,
	}
	m.endpointCache = map[string]endpointReach{}
}

func (m *migrator) effectiveGroupMembers(grp model.LineGroup) []string {
	sourceLines := m.enabledBySource[grp.FollowSourceID]
	out := make([]string, 0, len(grp.Members)+len(sourceLines))
	seen := make(map[string]bool, len(grp.Members)+len(sourceLines))
	for _, mem := range grp.Members {
		if !seen[mem] {
			seen[mem] = true
			out = append(out, mem)
		}
	}
	if grp.FollowSourceID != "" {
		for _, ln := range sourceLines {
			if !seen[ln.ID] {
				if grp.Mode == model.GroupModeURLTest && (ln.Type == model.LineTypeOpenConnect || ln.Type == model.LineTypeTailscale) {
					continue
				}
				seen[ln.ID] = true
				out = append(out, ln.ID)
			}
		}
	}
	return out
}

func (m *migrator) targetEndpoints(targetID string) endpointReach {
	if targetID == "" || targetID == model.LineDirect || targetID == model.LineBlock {
		return endpointReach{}
	}
	if cached, ok := m.endpointCache[targetID]; ok {
		return cached
	}
	visited := map[string]bool{}
	var ocIDs, tsIDs []string
	var visit func(id string)
	visit = func(id string) {
		if id == "" || id == model.LineDirect || id == model.LineBlock || visited[id] {
			return
		}
		visited[id] = true
		if ln, ok := m.lineByID[id]; ok {
			if !ln.IsEnabled() {
				return
			}
			switch ln.Type {
			case model.LineTypeOpenConnect:
				if !slices.Contains(ocIDs, ln.ID) {
					ocIDs = append(ocIDs, ln.ID)
				}
			case model.LineTypeTailscale:
				if !slices.Contains(tsIDs, ln.ID) {
					tsIDs = append(tsIDs, ln.ID)
				}
			}
			if detour, ok := ln.Extra["detour"].(string); ok && detour != "" {
				visit(detour)
			}
			return
		}
		if grp, ok := m.groupByID[id]; ok {
			for _, mem := range m.effectiveGroupMembers(grp) {
				visit(mem)
			}
		}
	}
	visit(targetID)
	res := endpointReach{ocIDs: ocIDs, tsIDs: tsIDs}
	m.endpointCache[targetID] = res
	return res
}

func (m *migrator) enforceEndpointLimit(sc *model.Scenario) {
	// Ensure at most 1 OpenConnect and 1 Tailscale reachable per scenario.
	seenOC := ""
	seenTS := ""

	checkTarget := func(targetID string) (bool, string) {
		reach := m.targetEndpoints(targetID)
		nextOC := seenOC
		for _, id := range reach.ocIDs {
			if nextOC != "" && nextOC != id {
				return false, "单个场景最多支持 1 条 OpenConnect/AnyConnect 线路"
			}
			nextOC = id
		}
		nextTS := seenTS
		for _, id := range reach.tsIDs {
			if nextTS != "" && nextTS != id {
				return false, "单个场景最多支持 1 条 Tailscale 线路"
			}
			nextTS = id
		}
		seenOC = nextOC
		seenTS = nextTS
		return true, ""
	}

	if ok, reason := checkTarget(sc.FinalLineID); !ok {
		m.addSkipped("场景 "+sc.Name+" 默认出口 "+sc.FinalLineID, reason+"，已回退为直连")
		sc.FinalLineID = model.LineDirect
		seenOC, seenTS = "", ""
	}

	var kept []model.ScenarioRule
	for _, r := range sc.Rules {
		if ok, reason := checkTarget(r.LineID); !ok {
			m.addSkipped("场景 "+sc.Name+" 规则出口 "+r.LineID, reason+"，已跳过该规则")
			continue
		}
		kept = append(kept, r)
	}
	sc.Rules = kept
}

func (m *migrator) sanitizeLineDetours() {
	lineIdx := make(map[string]int, len(m.lib.Lines))
	for i, ln := range m.lib.Lines {
		lineIdx[ln.ID] = i
	}
	groupMap := make(map[string]model.LineGroup, len(m.lib.Groups))
	for _, grp := range m.lib.Groups {
		groupMap[grp.ID] = grp
	}

	for i := range m.lib.Lines {
		if m.lib.Lines[i].Extra == nil {
			continue
		}
		rawDetour, has := m.lib.Lines[i].Extra["detour"]
		if !has || rawDetour == nil {
			delete(m.lib.Lines[i].Extra, "detour")
			continue
		}
		detourStr, ok := rawDetour.(string)
		if !ok {
			delete(m.lib.Lines[i].Extra, "detour")
			continue
		}
		detourStr = strings.TrimSpace(detourStr)
		if detourStr == "" {
			delete(m.lib.Lines[i].Extra, "detour")
			continue
		}
		if mapped, ok := m.resolveTarget(detourStr); ok {
			detourStr = mapped
		}
		if detourStr == model.LineDirect {
			delete(m.lib.Lines[i].Extra, "detour")
			continue
		}
		targetIdx, isLine := lineIdx[detourStr]
		_, isGrp := groupMap[detourStr]
		if detourStr == model.LineBlock || detourStr == m.lib.Lines[i].ID || (!isLine && !isGrp) || (isLine && !m.lib.Lines[targetIdx].IsEnabled()) {
			m.addSkipped("线路 "+m.lib.Lines[i].Name+" detour", "原前置代理不可用，已自动剥离 detour")
			delete(m.lib.Lines[i].Extra, "detour")
			continue
		}
		m.lib.Lines[i].Extra["detour"] = detourStr
	}

	// Break any cycle involving line extra.detour (including line -> group -> line cross-type cycles)
	visiting := map[string]int{}
	var dfs func(id string) string
	dfs = func(id string) string {
		if id == "" || id == model.LineDirect || id == model.LineBlock || visiting[id] == 2 {
			return ""
		}
		visiting[id] = 1
		if idx, isLine := lineIdx[id]; isLine {
			if m.lib.Lines[idx].Extra != nil {
				if detour, ok := m.lib.Lines[idx].Extra["detour"].(string); ok && detour != "" {
					if visiting[detour] == 1 {
						m.addSkipped("线路 "+m.lib.Lines[idx].Name+" detour 循环", "检测到前置代理循环引用，已自动剥离 detour")
						delete(m.lib.Lines[idx].Extra, "detour")
						visiting[id] = 2
						return ""
					}
					if visiting[detour] == 0 {
						if cyc := dfs(detour); cyc != "" {
							if cyc == id {
								m.addSkipped("线路 "+m.lib.Lines[idx].Name+" detour 循环", "检测到前置代理循环引用，已自动剥离 detour")
								delete(m.lib.Lines[idx].Extra, "detour")
								visiting[id] = 2
								return ""
							}
							visiting[id] = 0
							return cyc
						}
					}
				}
			}
		} else if grp, isGrp := groupMap[id]; isGrp {
			for _, mem := range m.lib.EffectiveGroupMembers(grp) {
				if visiting[mem] == 1 {
					visiting[id] = 0
					return mem
				}
				if visiting[mem] == 0 {
					if cyc := dfs(mem); cyc != "" {
						visiting[id] = 0
						return cyc
					}
				}
			}
		}
		visiting[id] = 2
		return ""
	}
	for _, ln := range m.lib.Lines {
		if visiting[ln.ID] == 0 {
			dfs(ln.ID)
		}
	}
}

func (m *migrator) isTargetActiveForRouting(targetID string) bool {
	ok, _ := m.isTargetActiveVisited(targetID, map[string]bool{})
	return ok
}

func (m *migrator) isTargetActiveVisited(targetID string, visiting map[string]bool) (bool, bool) {
	if targetID == "" {
		return false, false
	}
	if m.activeTargetCache != nil {
		if cached, ok := m.activeTargetCache[targetID]; ok {
			return cached, false
		}
	}
	if visiting[targetID] {
		return false, true
	}
	visiting[targetID] = true
	defer delete(visiting, targetID)

	if ln, ok := m.lineByID[targetID]; ok {
		if !ln.IsEnabled() {
			m.activeTargetCache[targetID] = false
			return false, false
		}
		if detour, ok := ln.Extra["detour"].(string); ok && strings.TrimSpace(detour) != "" {
			res, cyc := m.isTargetActiveVisited(strings.TrimSpace(detour), visiting)
			if res || !cyc {
				m.activeTargetCache[targetID] = res
			}
			return res, cyc
		}
		m.activeTargetCache[targetID] = true
		return true, false
	}
	if grp, ok := m.groupByID[targetID]; ok {
		hitCycle := false
		for _, mem := range m.effectiveGroupMembers(grp) {
			ok, cyc := m.isTargetActiveVisited(mem, visiting)
			if ok {
				m.activeTargetCache[targetID] = true
				return true, false
			}
			if cyc {
				hitCycle = true
			}
		}
		if !hitCycle {
			m.activeTargetCache[targetID] = false
		}
		return false, hitCycle
	}
	if m.activeTargetCache != nil {
		m.activeTargetCache[targetID] = false
	}
	return false, false
}

func (m *migrator) resolveTarget(oldID string) (string, bool) {
	if oldID == model.LineDirect || oldID == "DIRECT" {
		return model.LineDirect, true
	}
	if oldID == model.LineBlock || oldID == "REJECT" {
		return model.LineBlock, true
	}
	if m.skippedLineID[oldID] {
		return "", false
	}
	if id, ok := m.lineIDs[oldID]; ok && id != "" {
		return id, true
	}
	return "", false
}

func condName(c *migratedCond) string {
	if c == nil {
		return ""
	}
	return c.oldRule.Name
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

func portOrZero(primary, fallback int) uint16 {
	p := primary
	if p <= 0 {
		p = fallback
	}
	if p <= 0 || p > 65535 {
		return 0
	}
	return uint16(p)
}

func asInt(v any) int {
	switch x := v.(type) {
	case float64:
		return int(x)
	case int:
		return x
	case int64:
		return int(x)
	case json.Number:
		n, _ := x.Int64()
		return int(n)
	case string:
		n, _ := strconv.Atoi(strings.TrimSpace(x))
		return n
	}
	return 0
}

func asUint16(v any) uint16 {
	n := asInt(v)
	if n < 0 || n > 65535 {
		return 0
	}
	return uint16(n)
}

func asUint32(v any) uint32 {
	n := asInt(v)
	if n < 0 {
		return 0
	}
	return uint32(n)
}

func asStringSlice(v any) []string {
	switch x := v.(type) {
	case string:
		if strings.TrimSpace(x) != "" {
			return []string{strings.TrimSpace(x)}
		}
	case []string:
		return append([]string(nil), x...)
	case []any:
		var out []string
		for _, item := range x {
			if s, ok := item.(string); ok && strings.TrimSpace(s) != "" {
				out = append(out, strings.TrimSpace(s))
			}
		}
		return out
	}
	return nil
}

func asUint16Slice(v any) []uint16 {
	switch x := v.(type) {
	case float64, int, int64, string:
		if p := asUint16(x); p > 0 {
			return []uint16{p}
		}
	case []any:
		var out []uint16
		for _, item := range x {
			if p := asUint16(item); p > 0 {
				out = append(out, p)
			}
		}
		return out
	}
	return nil
}
