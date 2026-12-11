package legacy

import (
	"bytes"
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

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
	"github.com/kafeifei/xdial/core/subscription"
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

// Result aliases MigrationResult for caller convenience.
type Result = MigrationResult

// Legacy schema JSON structures (schema 3, backward-compatible with schema 1/2).

type legacyGroupSource struct {
	ProfileID      string   `json:"profileID"`
	GroupID        string   `json:"groupID"`
	FollowsMembers bool     `json:"followsMembers"`
	SourceMembers  []string `json:"sourceMembers"`
}

type legacyLibrary struct {
	SchemaVersion    int                          `json:"schemaVersion"`
	Profiles         []legacyRecord               `json:"profiles"`
	ActiveProfileID  string                       `json:"activeProfileID"`
	Groups           []legacyLine                 `json:"groups"`
	Scenarios        []legacyScenario             `json:"scenarios"`
	ActiveScenarioID string                       `json:"activeScenarioID"`
	GroupSources     map[string]legacyGroupSource `json:"groupSources"`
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

type legacyProxyGroup struct {
	Name     string   `json:"name"`
	Type     string   `json:"type"`
	Proxies  []string `json:"proxies"`
	Selected string   `json:"selected"`
	URL      string   `json:"url"`
	Interval int      `json:"interval"`
}

type legacySubscriptionRule struct {
	Options string `json:"options"`
	Type    string `json:"type"`
	Value   string `json:"value"`
	Group   string `json:"group"`
}

type legacySubscription struct {
	ID                      string                   `json:"id"`
	Name                    string                   `json:"name"`
	URL                     string                   `json:"url"`
	Format                  string                   `json:"format"`
	Enabled                 *bool                    `json:"enabled"`
	Strategy                string                   `json:"strategy"`
	Selected                string                   `json:"selected"`
	Lines                   []legacyLine             `json:"lines"`
	ProxyGroups             []legacyProxyGroup       `json:"proxy_groups"`
	Rules                   []legacySubscriptionRule `json:"rules"`
	GeoIPRuleSetURLTemplate string                   `json:"geoip_rule_set_url_template"`
	UpdatedAt               int64                    `json:"updated_at"`
	TestURL                 string                   `json:"test_url"`
	TestInterval            int                      `json:"test_interval"`
}

func (s *legacySubscription) isEnabled() bool {
	return s.Enabled == nil || *s.Enabled
}

type legacyProfile struct {
	ProfileID        string               `json:"profile_id"`
	Lines            []legacyLine         `json:"lines"`
	RuleSets         []legacyRuleSet      `json:"rule_sets"`
	Scenarios        []legacyScenario     `json:"scenarios"`
	ActiveScenarioID string               `json:"active_scenario_id"`
	Subscriptions    []legacySubscription `json:"subscriptions"`
	Tailscale        struct {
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

	NativeOptions  json.RawMessage `json:"native_options"`
	NativeOutbound json.RawMessage `json:"native_outbound"`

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
	SNI        string `json:"sni"`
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
	ID           string          `json:"id"`
	Name         string          `json:"name"`
	Type         string          `json:"type"`
	Enabled      *bool           `json:"enabled"`
	URL          string          `json:"url"`
	Format       string          `json:"format"`
	FetchLineID  string          `json:"fetch_line_id"`
	Invert       bool            `json:"invert"`
	NoResolve    bool            `json:"no_resolve"`
	Domains      []string        `json:"domains"`
	CIDRs        []string        `json:"cidrs"`
	Applications []legacyApp     `json:"applications"`
	Processes    []string        `json:"processes"`
	NativeRule   json.RawMessage `json:"native_rule"`
	Conditions   []legacyRuleSet `json:"conditions"`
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

	nProfiles := len(raw.Profiles)
	m := &migrator{
		raw:                  &raw,
		lib:                  model.DefaultLibrary(),
		creds:                model.Credentials{},
		usedTargets:          map[string]bool{model.LineDirect: true, model.LineBlock: true},
		usedSources:          map[string]bool{},
		usedRules:            map[string]bool{},
		usedScens:            map[string]bool{},
		lineIDs:              map[string]string{},
		lineTypes:            map[string]string{},
		lineProfileIdx:       map[string]int{},
		lineSourceID:         map[string]string{},
		profileSourceID:      map[string]string{},
		profileIdxSourceID:   make([]string, nProfiles),
		profileLineIDMap:     make([]map[string]string, nProfiles),
		profileGroupIDMap:    make([]map[string]string, nProfiles),
		profileRuleIDMap:     make([]map[string][]string, nProfiles),
		profileCondMap:       make([]map[string]*migratedCond, nProfiles),
		profileSkippedLineID: make([]map[string]bool, nProfiles),
		profileSubMap:        make([]map[string]*migratedSub, nProfiles),
		condMap:              map[string]*migratedCond{},
		rsMembers:            map[string][]string{},
		subMap:               map[string]*migratedSub{},
	}
	for i := 0; i < nProfiles; i++ {
		m.profileLineIDMap[i] = map[string]string{}
		m.profileGroupIDMap[i] = map[string]string{}
		m.profileRuleIDMap[i] = map[string][]string{}
		m.profileCondMap[i] = map[string]*migratedCond{}
		m.profileSkippedLineID[i] = map[string]bool{}
		m.profileSubMap[i] = map[string]*migratedSub{}
	}
	m.lib.Scenarios = nil
	m.lib.Settings.ActiveScenarioID = ""

	if raw.SchemaVersion < 3 {
		m.report.Skipped = append(m.report.Skipped, SkippedItem{
			Name:   fmt.Sprintf("schemaVersion=%d", raw.SchemaVersion),
			Reason: "检测到旧版 schema，已自动兼容展开内嵌线路组与场景",
		})
	}

	m.migrateSourcesAndLines()
	m.migrateGroups()
	m.sanitizeLineDetours()
	m.buildRoutingIndex()
	m.migrateRuleSets()
	m.migrateSubscriptionRules()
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
	if err := m.validateAndSanitizeCompiledScenarios(); err != nil {
		return nil, fmt.Errorf("迁移后编译校验失败：%w", err)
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

type migratedCondEntry struct {
	newID  string
	invert bool
}

type migratedCond struct {
	oldRule legacyRuleSet
	entries []migratedCondEntry
	skipped bool
}

type scopedLegacyGroup struct {
	line       legacyLine
	profileIdx int
}

type migratedSub struct {
	oldID        string
	name         string
	sourceID     string
	profileIdx   int
	enabled      bool
	rawSub       legacySubscription
	mainTarget   string
	finalTarget  string
	groupTargets map[string]string
	nameToTarget map[string]string
	rules        []model.ScenarioRule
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

	// Global & per-profile resource ID maps
	lineIDs              map[string]string
	lineTypes            map[string]string
	lineProfileIdx       map[string]int
	lineSourceID         map[string]string
	profileSourceID      map[string]string
	profileIdxSourceID   []string
	profileLineIDMap     []map[string]string
	profileGroupIDMap    []map[string]string
	profileRuleIDMap     []map[string][]string
	profileCondMap       []map[string]*migratedCond
	profileSkippedLineID []map[string]bool
	profileSubMap        []map[string]*migratedSub

	embeddedGrps  []scopedLegacyGroup
	migratedSubs  []*migratedSub
	subMap        map[string]*migratedSub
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

// claimID reserves id in used; an ID that is taken already (only possible by coincidence, generated
// IDs carry a hash) gets the first free "-<n>" suffix instead.
func claimID(id string, used map[string]bool) string {
	out := id
	for n := 2; used[out]; n++ {
		out = fmt.Sprintf("%s-%d", id, n)
	}
	used[out] = true
	return out
}

// legacyModelLineType is the model line type convertLine gives a legacy line of type t, or "" when
// the type is not supported (the line will be skipped).
func legacyModelLineType(t string) string {
	switch t {
	case "shadowsocks", "ss":
		return model.LineTypeShadowsocks
	case "trojan":
		return model.LineTypeTrojan
	case "vmess":
		return model.LineTypeVMess
	case "vless":
		return model.LineTypeVLESS
	case "anytls":
		return model.LineTypeAnyTLS
	case "hysteria2":
		return model.LineTypeHysteria2
	case "tuic":
		return model.LineTypeTUIC
	case "socks", "socks5":
		return model.LineTypeSOCKS
	case "http":
		return model.LineTypeHTTP
	case "vpn", "openconnect":
		return model.LineTypeOpenConnect
	case "tailscale":
		return model.LineTypeTailscale
	default:
		return ""
	}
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

		hasOwnNonDirectLine := false
		for _, l := range rec.Profile.Lines {
			if !l.isGroup() && l.Type != "direct" {
				hasOwnNonDirectLine = true
				break
			}
		}
		needProfileSource := len(rec.Profile.Subscriptions) == 0 ||
			hasOwnNonDirectLine ||
			len(rec.Profile.RuleSets) > 0 ||
			rec.Source != nil

		var srcID string
		if needProfileSource {
			srcID = makeUniqueID("legacy", srcName, m.usedSources)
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
			}
			m.lib.Sources = append(m.lib.Sources, src)
			m.profileIdxSourceID[idx] = srcID
			if rec.ID != "" {
				m.profileSourceID[rec.ID] = srcID
			}
		}

		for _, l := range rec.Profile.Lines {
			if l.isGroup() {
				// Schema 1/2 compatibility: lift embedded groups with profile scope.
				m.embeddedGrps = append(m.embeddedGrps, scopedLegacyGroup{line: l, profileIdx: idx})
				continue
			}
			if l.Type == "direct" {
				m.profileLineIDMap[idx][l.ID] = model.LineDirect
				if _, exists := m.lineIDs[l.ID]; !exists {
					m.lineIDs[l.ID] = model.LineDirect
				}
				continue
			}
			if l.Type == "block" || l.Type == "reject" {
				m.profileLineIDMap[idx][l.ID] = model.LineBlock
				if _, exists := m.lineIDs[l.ID]; !exists {
					m.lineIDs[l.ID] = model.LineBlock
				}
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
				m.profileSkippedLineID[idx][l.ID] = true
				m.skippedLineID[l.ID] = true
				m.addSkipped("线路 "+lineName, skipReason)
				continue
			}
			if !l.isEnabled() {
				ln.Enabled = model.BoolPtr(false)
			}
			m.profileLineIDMap[idx][l.ID] = ln.ID
			if _, exists := m.lineIDs[l.ID]; !exists {
				m.lineIDs[l.ID] = ln.ID
			}
			m.lineTypes[ln.ID] = ln.Type
			m.lineProfileIdx[ln.ID] = idx
			m.lineSourceID[ln.ID] = srcID
			m.lib.Lines = append(m.lib.Lines, ln)
		}

		for subIdx, sub := range rec.Profile.Subscriptions {
			m.migrateEmbeddedSubscription(idx, subIdx, rec, sub)
		}
	}
}

func isLegacyRejectTarget(name string) bool {
	switch strings.ToUpper(strings.TrimSpace(name)) {
	case "REJECT", "REJECT-DROP", "REJECT-TINYGIF", "BLOCK":
		return true
	default:
		return false
	}
}

func (m *migrator) migrateEmbeddedSubscription(profileIdx, subIdx int, rec legacyRecord, sub legacySubscription) {
	subName := strings.TrimSpace(sub.Name)
	if subName == "" {
		subName = fmt.Sprintf("%s 订阅 %d", firstNonEmpty(strings.TrimSpace(rec.Name), "旧配置"), subIdx+1)
	}
	subSrcID := makeUniqueID("sub", subName, m.usedSources)
	src := model.Source{
		ID:        subSrcID,
		Name:      subName,
		Kind:      model.SourceImported,
		URL:       strings.TrimSpace(sub.URL),
		UpdatedAt: sub.UpdatedAt,
	}
	if src.URL != "" {
		src.Kind = model.SourceSubscription
	}
	m.lib.Sources = append(m.lib.Sources, src)
	if m.profileIdxSourceID[profileIdx] == "" {
		m.profileIdxSourceID[profileIdx] = subSrcID
		if rec.ID != "" && m.profileSourceID[rec.ID] == "" {
			m.profileSourceID[rec.ID] = subSrcID
		}
	}

	subEnabled := sub.isEnabled()
	mSub := &migratedSub{
		oldID:        sub.ID,
		name:         subName,
		sourceID:     subSrcID,
		profileIdx:   profileIdx,
		enabled:      subEnabled,
		rawSub:       sub,
		groupTargets: map[string]string{},
		nameToTarget: map[string]string{
			"DIRECT": model.LineDirect,
			"Direct": model.LineDirect,
			"direct": model.LineDirect,
		},
	}

	// The subscription's nodes and proxy groups get the IDs a parse of the subscription gives them
	// (lines first, in subscription order, then groups in declaration order), so refreshing the
	// migrated source later recognizes them instead of replacing them.
	stableIDs := subscription.NewStableIDs(subSrcID)

	var allSubLineIDs []string
	var enabledSubLineIDs []string
	for _, l := range sub.Lines {
		if l.isGroup() {
			m.embeddedGrps = append(m.embeddedGrps, scopedLegacyGroup{line: l, profileIdx: profileIdx})
			continue
		}
		if l.Type == "direct" {
			if strings.TrimSpace(l.Name) != "" {
				mSub.nameToTarget[strings.TrimSpace(l.Name)] = model.LineDirect
			}
			if l.ID != "" {
				mSub.nameToTarget[l.ID] = model.LineDirect
			}
			continue
		}
		if l.Type == "block" || l.Type == "reject" {
			if strings.TrimSpace(l.Name) != "" {
				mSub.nameToTarget[strings.TrimSpace(l.Name)] = model.LineBlock
			}
			if l.ID != "" {
				mSub.nameToTarget[l.ID] = model.LineBlock
			}
			continue
		}

		lineName := strings.TrimSpace(l.Name)
		if lineName == "" {
			lineName = l.Type + " 节点"
		}
		stableID := ""
		var newID string
		if lineType := legacyModelLineType(l.Type); lineType != "" {
			stableID = stableIDs.LineID(lineName, lineType)
			newID = claimID(stableID, m.usedTargets)
		} else {
			newID = makeUniqueID("line", lineName, m.usedTargets)
		}
		ln, skipReason := m.convertLine(l, rec, subSrcID, newID, lineName)
		if skipReason != "" {
			delete(m.usedTargets, newID)
			if stableID != "" {
				stableIDs.Release(stableID)
			}
			m.addSkipped("订阅 "+subName+" 线路 "+lineName, skipReason)
			continue
		}
		if !l.isEnabled() || !subEnabled {
			ln.Enabled = model.BoolPtr(false)
		}
		m.lineTypes[ln.ID] = ln.Type
		m.lineProfileIdx[ln.ID] = profileIdx
		m.lineSourceID[ln.ID] = subSrcID
		m.lib.Lines = append(m.lib.Lines, ln)

		allSubLineIDs = append(allSubLineIDs, ln.ID)
		if l.isEnabled() {
			enabledSubLineIDs = append(enabledSubLineIDs, ln.ID)
		}
		mSub.nameToTarget[lineName] = ln.ID
		if l.ID != "" {
			mSub.nameToTarget[l.ID] = ln.ID
			if _, exists := m.profileLineIDMap[profileIdx][l.ID]; !exists {
				m.profileLineIDMap[profileIdx][l.ID] = ln.ID
			}
			if sub.ID != "" {
				prefixed := sub.ID + "-" + l.ID
				m.profileLineIDMap[profileIdx][prefixed] = ln.ID
				if _, exists := m.lineIDs[prefixed]; !exists {
					m.lineIDs[prefixed] = ln.ID
				}
			}
			if _, exists := m.lineIDs[l.ID]; !exists {
				m.lineIDs[l.ID] = ln.ID
			}
		}
	}

	activeMemberPool := enabledSubLineIDs
	if !subEnabled {
		activeMemberPool = allSubLineIDs
	}

	if len(sub.ProxyGroups) > 0 {
		// Pass 1: allocate IDs for non-reject groups and mark pure-reject groups.
		rawGroupIDs := map[string]string{}
		for _, pg := range sub.ProxyGroups {
			gName := strings.TrimSpace(pg.Name)
			if gName == "" {
				continue
			}
			if _, exists := rawGroupIDs[gName]; exists {
				continue
			}
			hasNonReject := false
			hasReject := false
			for _, p := range pg.Proxies {
				if isLegacyRejectTarget(p) {
					hasReject = true
				} else {
					hasNonReject = true
				}
			}
			if !hasNonReject && hasReject {
				mSub.groupTargets[gName] = model.LineBlock
				continue
			}
			newGrpID := claimID(stableIDs.GroupID(gName), m.usedTargets)
			rawGroupIDs[gName] = newGrpID
			mSub.groupTargets[gName] = newGrpID
		}

		// Pass 2: resolve group members.
		processed := map[string]bool{}
		for _, pg := range sub.ProxyGroups {
			gName := strings.TrimSpace(pg.Name)
			newGrpID, ok := rawGroupIDs[gName]
			if !ok || processed[gName] {
				continue
			}
			processed[gName] = true

			mode := model.GroupModeSelector
			switch strings.ToLower(strings.TrimSpace(pg.Type)) {
			case "urltest", "url-test":
				mode = model.GroupModeURLTest
			}

			var members []string
			seen := map[string]bool{}
			selectedID := ""
			for _, p := range pg.Proxies {
				pTrim := strings.TrimSpace(p)
				if pTrim == "" || isLegacyRejectTarget(pTrim) {
					continue
				}
				var target string
				if t, ok := mSub.nameToTarget[pTrim]; ok {
					target = t
				} else if t, ok := mSub.groupTargets[pTrim]; ok && t != model.LineBlock {
					target = t
				}
				if target == "" || target == model.LineBlock || target == newGrpID || seen[target] {
					continue
				}
				if mode == model.GroupModeURLTest {
					lt := m.lineTypes[target]
					if target == model.LineDirect || lt == model.LineTypeOpenConnect || lt == model.LineTypeTailscale {
						continue
					}
				}
				seen[target] = true
				members = append(members, target)
				if pTrim == strings.TrimSpace(pg.Selected) {
					selectedID = target
				}
			}

			if len(members) == 0 {
				delete(m.usedTargets, newGrpID)
				delete(mSub.groupTargets, gName)
				continue
			}

			grp := model.LineGroup{
				ID:      newGrpID,
				Name:    gName,
				Mode:    mode,
				Members: members,
			}
			if mode == model.GroupModeSelector {
				if selectedID != "" {
					grp.Selected = selectedID
				} else if pg.Selected != "" {
					grp.Selected = members[0]
				}
			}
			if mode == model.GroupModeURLTest {
				if strings.TrimSpace(pg.URL) != "" {
					grp.TestURL = strings.TrimSpace(pg.URL)
				}
				if pg.Interval > 0 {
					grp.Interval = fmt.Sprintf("%ds", pg.Interval)
				}
			}
			m.lib.Groups = append(m.lib.Groups, grp)
			if mSub.mainTarget == "" {
				mSub.mainTarget = grp.ID
			}
		}
	} else if len(activeMemberPool) > 0 {
		mode := model.GroupModeURLTest
		switch strings.ToLower(strings.TrimSpace(sub.Strategy)) {
		case "selector", "select", "manual":
			mode = model.GroupModeSelector
		}
		var members []string
		for _, lid := range activeMemberPool {
			if mode == model.GroupModeURLTest {
				lt := m.lineTypes[lid]
				if lt == model.LineTypeOpenConnect || lt == model.LineTypeTailscale {
					continue
				}
			}
			members = append(members, lid)
		}
		if len(members) == 0 && mode == model.GroupModeURLTest {
			mode = model.GroupModeSelector
			members = append(members, activeMemberPool...)
		}
		if len(members) > 0 {
			// The ID of the matching default group a lines-only parse of the source builds.
			selectorID, urlTestID := stableIDs.DefaultGroupIDs(subName)
			grpID := claimID(selectorID, m.usedTargets)
			if mode == model.GroupModeURLTest {
				grpID = claimID(urlTestID, m.usedTargets)
			}
			grp := model.LineGroup{
				ID:             grpID,
				Name:           subName,
				Mode:           mode,
				Members:        members,
				FollowSourceID: subSrcID,
			}
			if mode == model.GroupModeSelector && strings.TrimSpace(sub.Selected) != "" {
				if sel, ok := mSub.nameToTarget[strings.TrimSpace(sub.Selected)]; ok && slices.Contains(members, sel) {
					grp.Selected = sel
				} else {
					grp.Selected = members[0]
				}
			}
			if mode == model.GroupModeURLTest {
				if strings.TrimSpace(sub.TestURL) != "" {
					grp.TestURL = strings.TrimSpace(sub.TestURL)
				}
				if sub.TestInterval > 0 {
					grp.Interval = fmt.Sprintf("%ds", sub.TestInterval)
				}
			}
			m.lib.Groups = append(m.lib.Groups, grp)
			mSub.mainTarget = grp.ID
		}
	}

	if mSub.mainTarget == "" && len(activeMemberPool) > 0 {
		mSub.mainTarget = activeMemberPool[0]
	}
	if mSub.mainTarget != "" {
		mSub.groupTargets["__default__"] = mSub.mainTarget
	}

	if sub.ID != "" {
		m.profileSubMap[profileIdx][sub.ID] = mSub
		if _, exists := m.subMap[sub.ID]; !exists {
			m.subMap[sub.ID] = mSub
		}
	}
	m.migratedSubs = append(m.migratedSubs, mSub)
}

func (m *migrator) convertLine(l legacyLine, rec legacyRecord, sourceID, newID, name string) (model.Line, string) {
	// The legacy `udp` flag is the subscription's "this node may relay UDP" declaration (Clash `udp`,
	// Surge `udp-relay`), not sing-box UDP-over-TCP; only an explicit udp_over_tcp (here or in
	// native_options) turns UoT on.
	ln := model.Line{
		ID:         newID,
		Name:       name,
		SourceID:   sourceID,
		UDPOverTCP: l.UDPOverTCP,
	}
	insecure := l.Insecure || l.Insecure2

	switch l.Type {
	case "shadowsocks", "ss":
		ln.Type = model.LineTypeShadowsocks
		ln.Server = firstNonEmpty(l.SSServer, l.Server)
		ln.ServerPort = portOrZero(l.SSPort, l.ServerPort)
		ln.Method = compiler.NormalizeShadowsocksMethod(firstNonEmpty(l.SSMethod, l.Method))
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
			ServerName: firstNonEmpty(l.TrojanSNI, l.SNI),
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
		if l.SNI != "" {
			ln.TLS = &model.TLSOptions{Enabled: true, ServerName: l.SNI, Insecure: insecure}
		} else if insecure {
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
		if l.SNI != "" {
			ln.TLS = &model.TLSOptions{Enabled: true, ServerName: l.SNI, Insecure: insecure}
		} else if insecure {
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
		sni := firstNonEmpty(l.AnyTLSSNI, l.SNI, ln.Server)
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
			ServerName: firstNonEmpty(l.Hysteria2SNI, l.SNI),
			Insecure:   insecure,
		}
	case "tuic":
		ln.Type = model.LineTypeTUIC
		ln.Server = firstNonEmpty(l.TUICServer, l.Server)
		ln.ServerPort = portOrZero(l.TUICPort, l.ServerPort)
		ln.UUID = firstNonEmpty(l.TUICUUID, l.UUID)
		ln.CongestionControl = l.TUICCongestionControl
		ln.UDPRelayMode = compiler.NormalizeTUICUDPRelayMode(l.TUICUDPRelayMode)
		if pw := firstNonEmpty(l.TUICPassword, l.Password); pw != "" {
			ref := "cred:" + newID
			m.setCred(ref, pw)
			ln.CredentialRef = ref
		}
		ln.TLS = &model.TLSOptions{
			Enabled:    true,
			ServerName: firstNonEmpty(l.TUICSNI, l.SNI),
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
			m.addSkipped(fmt.Sprintf("线路 %s TCP 快速打开（TFO）", ln.Name), "AnyTLS 线路不支持 TCP 快速打开（TFO），已去掉这一项")
		} else {
			if ln.Extra == nil {
				ln.Extra = map[string]any{}
			}
			ln.Extra["tcp_fast_open"] = true
		}
	}

	if err := m.applyNativeOptions(&ln, newID, l.NativeOutbound); err != nil {
		return model.Line{}, fmt.Sprintf("解析 native_outbound 失败: %v", err)
	}
	if err := m.applyNativeOptions(&ln, newID, l.NativeOptions); err != nil {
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

func (m *migrator) applyNativeOptions(ln *model.Line, newID string, raw json.RawMessage) error {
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
		case "type", "tag":
			continue
		case "server":
			if s, ok := v.(string); ok && ln.Server == "" {
				ln.Server = s
			}
		case "server_port":
			if p := asUint16(v); p > 0 && ln.ServerPort == 0 {
				ln.ServerPort = p
			}
		case "password":
			if s, ok := v.(string); ok && s != "" && ln.CredentialRef == "" {
				ref := "cred:" + newID
				m.setCred(ref, s)
				ln.CredentialRef = ref
			}
		case "uuid":
			if s, ok := v.(string); ok && s != "" {
				if ln.Type == model.LineTypeTUIC {
					if ln.UUID == "" {
						ln.UUID = s
					}
				} else if ln.UUID == "" && ln.CredentialRef == "" {
					ref := "cred:" + newID
					m.setCred(ref, s)
					ln.CredentialRef = ref
				}
			}
		case "private_key":
			if ln.CredentialRef == "" {
				if s, ok := v.(string); ok && s != "" {
					ref := "cred:" + newID
					m.setCred(ref, s)
					ln.CredentialRef = ref
				} else if sl := asStringSlice(v); len(sl) > 0 {
					ref := "cred:" + newID
					m.setCred(ref, strings.Join(sl, "\n"))
					ln.CredentialRef = ref
				}
			}
		case "username", "user":
			if s, ok := v.(string); ok && s != "" && ln.Username == "" {
				ln.Username = s
			}
		case "alter_id":
			if n := asInt(v); n > 0 && ln.AlterID == 0 {
				ln.AlterID = n
			}
		case "up_mbps":
			if n := asInt(v); n > 0 && ln.UpMbps == 0 {
				ln.UpMbps = n
			}
		case "down_mbps":
			if n := asInt(v); n > 0 && ln.DownMbps == 0 {
				ln.DownMbps = n
			}
		case "congestion_control":
			if s, ok := v.(string); ok && s != "" && ln.CongestionControl == "" {
				ln.CongestionControl = s
			}
		case "udp_relay_mode":
			if s, ok := v.(string); ok && s != "" && ln.UDPRelayMode == "" {
				ln.UDPRelayMode = compiler.NormalizeTUICUDPRelayMode(s)
			}
		case "zero_rtt_handshake":
			if b, ok := v.(bool); ok && b {
				ln.ZeroRTTHandshake = true
			}
		case "method":
			if s, ok := v.(string); ok && ln.Method == "" {
				ln.Method = compiler.NormalizeShadowsocksMethod(s)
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
			if ln.Type == model.LineTypeAnyTLS && k == "tcp_fast_open" {
				if b, ok := v.(bool); ok && b {
					m.addSkipped(fmt.Sprintf("线路 %s TCP 快速打开（TFO）", ln.Name), "AnyTLS 线路不支持 TCP 快速打开（TFO），已去掉这一项")
				}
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
	allGroups := make([]scopedLegacyGroup, 0, len(m.raw.Groups)+len(m.embeddedGrps))
	for _, g := range m.raw.Groups {
		allGroups = append(allGroups, scopedLegacyGroup{line: g, profileIdx: -1})
	}
	allGroups = append(allGroups, m.embeddedGrps...)

	// Pass 1: allocate stable IDs for groups so nested groups resolve properly.
	allocatedIDs := make([]string, len(allGroups))
	for i, sg := range allGroups {
		g := sg.line
		if !g.isGroup() {
			continue
		}
		name := strings.TrimSpace(g.Name)
		if name == "" {
			name = "线路组"
		}
		newID := makeUniqueID("group", name, m.usedTargets)
		allocatedIDs[i] = newID
		if sg.profileIdx >= 0 {
			m.profileGroupIDMap[sg.profileIdx][g.ID] = newID
			m.profileLineIDMap[sg.profileIdx][g.ID] = newID
			if _, exists := m.lineIDs[g.ID]; !exists {
				m.lineIDs[g.ID] = newID
			}
		} else {
			m.lineIDs[g.ID] = newID
		}
	}

	// Pass 2: convert members and validate mode constraints.
	for i, sg := range allGroups {
		g := sg.line
		if !g.isGroup() {
			continue
		}
		newID := allocatedIDs[i]
		mode := model.GroupModeSelector
		if g.Type == "urltest" {
			mode = model.GroupModeURLTest
		}

		var members []string
		seen := map[string]bool{}
		for _, oldMem := range g.GroupMembers {
			target, ok := m.resolveTargetInProfile(sg.profileIdx, oldMem)
			if !ok || target == "" || target == newID || seen[target] {
				continue
			}
			if target == model.LineBlock {
				m.addSkipped("线路组 "+g.Name+" 成员 "+m.targetLabel(target), "线路组不能包含「阻断」，已移除该成员")
				continue
			}
			if mode == model.GroupModeURLTest {
				if target == model.LineDirect {
					m.addSkipped("自动测速组 "+g.Name+" 成员 "+m.targetLabel(target), "自动测速组不能包含「直连」，已移除该成员")
					continue
				}
				lt := m.lineTypes[target]
				if lt == model.LineTypeOpenConnect || lt == model.LineTypeTailscale {
					m.addSkipped("自动测速组 "+g.Name+" 成员 "+m.targetLabel(target), "自动测速组不能包含 OpenConnect 或 Tailscale 线路，已移除该成员")
					continue
				}
			}
			seen[target] = true
			members = append(members, target)
		}

		followSourceID := m.resolveGroupFollowSourceID(g.ID, members)

		if len(members) == 0 && followSourceID == "" {
			delete(m.usedTargets, newID)
			if sg.profileIdx >= 0 {
				delete(m.profileGroupIDMap[sg.profileIdx], g.ID)
				delete(m.profileLineIDMap[sg.profileIdx], g.ID)
				m.profileSkippedLineID[sg.profileIdx][g.ID] = true
			}
			if m.lineIDs[g.ID] == newID {
				delete(m.lineIDs, g.ID)
			}
			m.skippedLineID[g.ID] = true
			m.addSkipped("线路组 "+g.Name, "没有可迁移的有效成员")
			continue
		}

		grp := model.LineGroup{
			ID:             newID,
			Name:           firstNonEmpty(strings.TrimSpace(g.Name), newID),
			Mode:           mode,
			Members:        members,
			FollowSourceID: followSourceID,
		}
		if mode == model.GroupModeSelector && g.GroupDefault != "" {
			if sel, ok := m.resolveTargetInProfile(sg.profileIdx, g.GroupDefault); ok && seen[sel] {
				grp.Selected = sel
			} else if len(members) > 0 {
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

func (m *migrator) resolveGroupFollowSourceID(oldGroupID string, members []string) string {
	if len(m.raw.GroupSources) == 0 {
		return ""
	}
	gs, ok := m.raw.GroupSources[oldGroupID]
	if !ok || !gs.FollowsMembers {
		return ""
	}
	if gs.ProfileID != "" {
		if srcID := m.profileSourceID[gs.ProfileID]; srcID != "" {
			return srcID
		}
	}
	commonSrc := ""
	for _, mem := range members {
		srcID := m.lineSourceID[mem]
		if srcID == "" {
			return ""
		}
		if commonSrc == "" {
			commonSrc = srcID
		} else if commonSrc != srcID {
			return ""
		}
	}
	return commonSrc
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
					m.addSkipped("线路组循环引用 "+m.targetLabel(id)+" -> "+m.targetLabel(mem), "已自动移除循环引用成员")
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
		for pIdx := range m.profileGroupIDMap {
			for oldID, newID := range m.profileGroupIDMap[pIdx] {
				if dropped[newID] {
					delete(m.profileGroupIDMap[pIdx], oldID)
					delete(m.profileLineIDMap[pIdx], oldID)
					m.profileSkippedLineID[pIdx][oldID] = true
				}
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
		srcID := m.profileIdxSourceID[idx]
		for _, r := range rec.Profile.RuleSets {
			if r.Type != "group" {
				m.profileRuleIDMap[idx][r.ID] = []string{r.ID}
				if _, exists := m.rsMembers[r.ID]; !exists {
					m.rsMembers[r.ID] = []string{r.ID}
				}
				m.convertSingleRuleSet(idx, r, r.isEnabled(), srcID)
				continue
			}
			var groupCondIDs []string
			for _, cond := range r.Conditions {
				groupCondIDs = append(groupCondIDs, cond.ID)
				cCopy := cond
				if cCopy.Name == "" || cCopy.Name == r.Name {
					cCopy.Name = r.Name
				} else {
					cCopy.Name = r.Name + " · " + cCopy.Name
				}
				m.convertSingleRuleSet(idx, cCopy, r.isEnabled() && cond.isEnabled(), srcID)
			}
			m.profileRuleIDMap[idx][r.ID] = groupCondIDs
			if _, exists := m.rsMembers[r.ID]; !exists {
				m.rsMembers[r.ID] = groupCondIDs
			}
		}
	}
}

func (m *migrator) convertSingleRuleSet(profileIdx int, r legacyRuleSet, enabled bool, sourceID string) {
	cond := &migratedCond{oldRule: r}
	m.profileCondMap[profileIdx][r.ID] = cond
	if _, exists := m.condMap[r.ID]; !exists {
		m.condMap[r.ID] = cond
	}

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

	case "manual", "domain":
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
		cond.entries = []migratedCondEntry{{newID: rs.ID, invert: r.Invert}}
		m.lib.RuleSets = append(m.lib.RuleSets, rs)

	case "native":
		parsedEntries, info, err := parseNativeRuleSets(label, sourceID, r.Invert, r.NativeRule)
		if err != nil {
			cond.skipped = true
			m.addSkipped("规则 "+label, fmt.Sprintf("原生规则解析失败: %v", err))
			return
		}
		if info.procRemoved {
			m.addSkipped("规则 "+label+" 中的进程/应用条件", "Packet Tunnel 不支持按进程/应用分流，已剥离进程条件")
		}
		for _, reason := range info.logicalWarnings {
			m.addSkipped("规则 "+label+" 中的逻辑条件", reason)
		}
		if len(info.unsupportedKeys) > 0 {
			m.addSkipped("规则 "+label+" 中的不支持条件", fmt.Sprintf("原生规则包含不支持的条件键 (%s)，已忽略这些条件", strings.Join(info.unsupportedKeys, ", ")))
		}
		if len(parsedEntries) == 0 {
			cond.skipped = true
			if len(info.logicalWarnings) == 0 {
				m.addSkipped("规则 "+label, "剥离不支持的条件后无剩余域名/IP/端口条件，已跳过")
			}
			return
		}
		for idx, item := range parsedEntries {
			rs := item.ruleSet
			if len(parsedEntries) > 1 {
				rs.Name = fmt.Sprintf("%s #%d", label, idx+1)
			}
			rs.ID = makeUniqueID("rule", rs.Name, m.usedRules)
			cond.entries = append(cond.entries, migratedCondEntry{
				newID:  rs.ID,
				invert: item.invert,
			})
			m.lib.RuleSets = append(m.lib.RuleSets, rs)
		}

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
			if target, ok := m.resolveTargetInProfile(profileIdx, r.FetchLineID); ok && target != "" && target != model.LineBlock && m.isTargetActiveForRouting(target) {
				rs.DownloadDetour = target
			} else {
				m.addSkipped("规则 "+label+" 的下载代理", "原下载线路不可用或已停用，已改为直连下载")
			}
		}
		cond.entries = []migratedCondEntry{{newID: rs.ID, invert: r.Invert}}
		m.lib.RuleSets = append(m.lib.RuleSets, rs)

	default:
		cond.skipped = true
		m.addSkipped("规则 "+label, fmt.Sprintf("不支持的规则类型 %q", r.Type))
	}
}

func (m *migrator) migrateSubscriptionRules() {
	for _, mSub := range m.migratedSubs {
		if !mSub.enabled || len(mSub.rawSub.Rules) == 0 {
			continue
		}
		for idx, entry := range mSub.rawSub.Rules {
			rType := strings.ToUpper(strings.TrimSpace(entry.Type))
			val := sanitizeLegacyRuleEntry(entry.Value)
			grpRaw := strings.TrimSpace(entry.Group)

			target := m.resolveSubscriptionRuleTarget(mSub, grpRaw)
			if target == "" {
				m.addSkipped(fmt.Sprintf("订阅 %s 规则 #%d", mSub.name, idx+1), fmt.Sprintf("引用了不可用的出口 %q，已忽略", grpRaw))
				continue
			}

			switch rType {
			case "FINAL", "MATCH":
				mSub.finalTarget = target

			case "DOMAIN":
				if val == "" {
					continue
				}
				m.appendInlineSubRule(mSub, model.RuleSet{
					Name:     fmt.Sprintf("%s · %s", mSub.name, val),
					SourceID: mSub.sourceID,
					Kind:     model.RuleSetInline,
					Domains:  []string{val},
				}, target)

			case "DOMAIN-SUFFIX":
				if val == "" {
					continue
				}
				m.appendInlineSubRule(mSub, model.RuleSet{
					Name:           fmt.Sprintf("%s · %s", mSub.name, val),
					SourceID:       mSub.sourceID,
					Kind:           model.RuleSetInline,
					DomainSuffixes: []string{val},
				}, target)

			case "DOMAIN-KEYWORD":
				if val == "" {
					continue
				}
				m.appendInlineSubRule(mSub, model.RuleSet{
					Name:           fmt.Sprintf("%s · %s", mSub.name, val),
					SourceID:       mSub.sourceID,
					Kind:           model.RuleSetInline,
					DomainKeywords: []string{val},
				}, target)

			case "DOMAIN-REGEX", "URL-REGEX":
				if val == "" {
					continue
				}
				if _, err := regexp.Compile(val); err != nil {
					m.addSkipped(fmt.Sprintf("订阅 %s 规则 %s", mSub.name, val), "无效的域名正则表达式，已忽略")
					continue
				}
				m.appendInlineSubRule(mSub, model.RuleSet{
					Name:          fmt.Sprintf("%s · 正则", mSub.name),
					SourceID:      mSub.sourceID,
					Kind:          model.RuleSetInline,
					DomainRegexes: []string{val},
				}, target)

			case "IP-CIDR", "IP-CIDR6":
				if val == "" {
					continue
				}
				if _, err := netip.ParsePrefix(val); err != nil {
					if _, ipErr := netip.ParseAddr(val); ipErr != nil {
						m.addSkipped(fmt.Sprintf("订阅 %s 规则 %s", mSub.name, val), "无效的 IP/CIDR，已忽略")
						continue
					}
				}
				m.appendInlineSubRule(mSub, model.RuleSet{
					Name:     fmt.Sprintf("%s · %s", mSub.name, val),
					SourceID: mSub.sourceID,
					Kind:     model.RuleSetInline,
					IPCIDRs:  []string{val},
				}, target)

			case "DST-PORT":
				if p, err := strconv.ParseUint(val, 10, 16); err == nil && p > 0 {
					m.appendInlineSubRule(mSub, model.RuleSet{
						Name:     fmt.Sprintf("%s · 端口 %s", mSub.name, val),
						SourceID: mSub.sourceID,
						Kind:     model.RuleSetInline,
						Ports:    []uint16{uint16(p)},
					}, target)
				} else if model.IsValidPortRange(val) {
					m.appendInlineSubRule(mSub, model.RuleSet{
						Name:       fmt.Sprintf("%s · 端口范围 %s", mSub.name, val),
						SourceID:   mSub.sourceID,
						Kind:       model.RuleSetInline,
						PortRanges: []string{val},
					}, target)
				}

			case "GEOIP":
				cc := strings.TrimSpace(val)
				if cc == "" {
					continue
				}
				if strings.EqualFold(cc, "LAN") || strings.EqualFold(cc, "PRIVATE") {
					m.appendInlineSubRule(mSub, model.RuleSet{
						Name:     fmt.Sprintf("%s · LAN", mSub.name),
						SourceID: mSub.sourceID,
						Kind:     model.RuleSetInline,
						IPCIDRs:  subscription.LANCIDRs(),
					}, target)
					continue
				}
				lowerCC := strings.ToLower(cc)
				rsURL := subscription.DefaultGeoIPRuleSetURL(lowerCC)
				if tmpl := strings.TrimSpace(mSub.rawSub.GeoIPRuleSetURLTemplate); tmpl != "" {
					if strings.Contains(tmpl, "{code}") {
						rsURL = strings.ReplaceAll(tmpl, "{code}", lowerCC)
					} else if strings.Contains(tmpl, "%s") {
						rsURL = fmt.Sprintf(tmpl, lowerCC)
					}
				}
				if u, err := url.Parse(rsURL); err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
					m.addSkipped(fmt.Sprintf("订阅 %s GEOIP %s", mSub.name, cc), fmt.Sprintf("无效的 GeoIP URL %q", rsURL))
					continue
				}
				rsName := fmt.Sprintf("%s · GEOIP %s", mSub.name, strings.ToUpper(cc))
				rs := model.RuleSet{
					ID:       makeUniqueID("rule", rsName, m.usedRules),
					Name:     rsName,
					SourceID: mSub.sourceID,
					Kind:     model.RuleSetRemote,
					URL:      rsURL,
					Format:   "binary",
				}
				m.lib.RuleSets = append(m.lib.RuleSets, rs)
				mSub.rules = append(mSub.rules, model.ScenarioRule{RuleSetID: rs.ID, LineID: target})

			case "RULE-SET":
				u, err := url.Parse(val)
				if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
					m.addSkipped(fmt.Sprintf("订阅 %s RULE-SET", mSub.name), fmt.Sprintf("无效的远程规则集 URL %q", val))
					continue
				}
				format := "binary"
				if strings.EqualFold(path.Ext(u.Path), ".json") {
					format = "source"
				}
				rsName := fmt.Sprintf("%s · 远程规则 #%d", mSub.name, idx+1)
				rs := model.RuleSet{
					ID:       makeUniqueID("rule", rsName, m.usedRules),
					Name:     rsName,
					SourceID: mSub.sourceID,
					Kind:     model.RuleSetRemote,
					URL:      val,
					Format:   format,
				}
				m.lib.RuleSets = append(m.lib.RuleSets, rs)
				mSub.rules = append(mSub.rules, model.ScenarioRule{RuleSetID: rs.ID, LineID: target})

			default:
				m.addSkipped(fmt.Sprintf("订阅 %s 规则 %s", mSub.name, rType), "Packet Tunnel 不支持该订阅规则类型，已忽略")
			}
		}
	}
}

func (m *migrator) resolveSubscriptionRuleTarget(mSub *migratedSub, rawGroup string) string {
	if rawGroup == "" || rawGroup == "__default__" {
		if mSub.mainTarget != "" && m.isTargetActiveForRouting(mSub.mainTarget) {
			return mSub.mainTarget
		}
		return ""
	}
	if strings.EqualFold(rawGroup, "DIRECT") {
		return model.LineDirect
	}
	if isLegacyRejectTarget(rawGroup) {
		return model.LineBlock
	}
	if t, ok := mSub.groupTargets[rawGroup]; ok {
		if t == model.LineBlock || m.isTargetActiveForRouting(t) {
			return t
		}
	}
	if t, ok := mSub.nameToTarget[rawGroup]; ok {
		if t == model.LineDirect || t == model.LineBlock || m.isTargetActiveForRouting(t) {
			return t
		}
	}
	return ""
}

func (m *migrator) appendInlineSubRule(mSub *migratedSub, candidate model.RuleSet, target string) {
	if len(mSub.rules) > 0 && len(m.lib.RuleSets) > 0 {
		lastScenarioRule := mSub.rules[len(mSub.rules)-1]
		lastRS := &m.lib.RuleSets[len(m.lib.RuleSets)-1]
		if lastScenarioRule.RuleSetID == lastRS.ID &&
			lastScenarioRule.LineID == target &&
			!lastScenarioRule.Invert &&
			lastRS.Kind == model.RuleSetInline &&
			sameInlineDimension(*lastRS, candidate) {
			lastRS.Domains = append(lastRS.Domains, candidate.Domains...)
			lastRS.DomainSuffixes = append(lastRS.DomainSuffixes, candidate.DomainSuffixes...)
			lastRS.DomainKeywords = append(lastRS.DomainKeywords, candidate.DomainKeywords...)
			lastRS.DomainRegexes = append(lastRS.DomainRegexes, candidate.DomainRegexes...)
			lastRS.IPCIDRs = append(lastRS.IPCIDRs, candidate.IPCIDRs...)
			lastRS.Ports = append(lastRS.Ports, candidate.Ports...)
			lastRS.PortRanges = append(lastRS.PortRanges, candidate.PortRanges...)
			return
		}
	}
	candidate.ID = makeUniqueID("rule", candidate.Name, m.usedRules)
	m.lib.RuleSets = append(m.lib.RuleSets, candidate)
	mSub.rules = append(mSub.rules, model.ScenarioRule{
		RuleSetID: candidate.ID,
		LineID:    target,
	})
}

func sameInlineDimension(a, b model.RuleSet) bool {
	aDom := a.HasDomainConditions()
	bDom := b.HasDomainConditions()
	aIP := a.HasIPConditions()
	bIP := b.HasIPConditions()
	aPort := len(a.Ports) > 0 || len(a.PortRanges) > 0
	bPort := len(b.Ports) > 0 || len(b.PortRanges) > 0
	return aDom == bDom && aIP == bIP && aPort == bPort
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

type migratedNativeRule struct {
	ruleSet model.RuleSet
	invert  bool
}

type nativeRuleParseInfo struct {
	procRemoved     bool
	logicalWarnings []string
	unsupportedKeys []string
}

func parseNativeRuleSets(name, sourceID string, outerInvert bool, raw json.RawMessage) ([]migratedNativeRule, nativeRuleParseInfo, error) {
	var info nativeRuleParseInfo
	if len(raw) == 0 || string(raw) == "null" {
		return nil, info, fmt.Errorf("规则内容为空")
	}

	var anyVal any
	if err := json.Unmarshal(raw, &anyVal); err != nil {
		return nil, info, err
	}

	unsupportedSet := map[string]bool{}
	parseDefaultMap := func(rm map[string]any) (model.RuleSet, bool, bool) {
		rs := model.RuleSet{
			Name:     name,
			SourceID: sourceID,
			Kind:     model.RuleSetInline,
		}
		subInvert, _ := rm["invert"].(bool)
		for k := range rm {
			switch k {
			case "process_name", "process_path", "process_path_regex", "package_name", "package_name_regex":
				info.procRemoved = true
			case "type", "domain", "domain_suffix", "domain_keyword", "domain_regex", "ip_cidr", "port", "port_range", "invert":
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
		hasAny := rs.HasDomainConditions() || rs.HasIPConditions() || len(rs.Ports) > 0 || len(rs.PortRanges) > 0
		return rs, subInvert, hasAny
	}

	finalizeUnsupported := func() {
		if len(unsupportedSet) > 0 {
			info.unsupportedKeys = make([]string, 0, len(unsupportedSet))
			for k := range unsupportedSet {
				info.unsupportedKeys = append(info.unsupportedKeys, k)
			}
			slices.Sort(info.unsupportedKeys)
		}
	}

	var out []migratedNativeRule

	parseORList := func(items []any, effectiveOuterInvert bool, splitEach bool) {
		if effectiveOuterInvert && len(items) > 1 {
			info.logicalWarnings = append(info.logicalWarnings, "取反的多分支 OR 规则等价于 AND，无法无损转换为单条规则集，已安全跳过")
			return
		}
		hasSubInvert := false
		for _, item := range items {
			if im, ok := item.(map[string]any); ok {
				if inv, _ := im["invert"].(bool); inv {
					hasSubInvert = true
				}
			}
		}
		if splitEach || hasSubInvert {
			for _, item := range items {
				im, ok := item.(map[string]any)
				if !ok {
					continue
				}
				if typ, _ := im["type"].(string); strings.EqualFold(strings.TrimSpace(typ), "logical") {
					info.logicalWarnings = append(info.logicalWarnings, "嵌套逻辑规则无法无损表示为单条规则集，已安全隔离并跳过该子分支")
					continue
				}
				rs, subInv, hasAny := parseDefaultMap(im)
				if !hasAny {
					continue
				}
				out = append(out, migratedNativeRule{
					ruleSet: rs,
					invert:  effectiveOuterInvert != subInv,
				})
			}
			return
		}

		merged := model.RuleSet{
			Name:     name,
			SourceID: sourceID,
			Kind:     model.RuleSetInline,
		}
		for _, item := range items {
			im, ok := item.(map[string]any)
			if !ok {
				continue
			}
			if typ, _ := im["type"].(string); strings.EqualFold(strings.TrimSpace(typ), "logical") {
				info.logicalWarnings = append(info.logicalWarnings, "嵌套逻辑规则无法无损表示为单条规则集，已安全隔离并跳过该子分支")
				continue
			}
			part, _, hasAny := parseDefaultMap(im)
			if !hasAny {
				continue
			}
			merged.Domains = append(merged.Domains, part.Domains...)
			merged.DomainSuffixes = append(merged.DomainSuffixes, part.DomainSuffixes...)
			merged.DomainKeywords = append(merged.DomainKeywords, part.DomainKeywords...)
			merged.DomainRegexes = append(merged.DomainRegexes, part.DomainRegexes...)
			merged.IPCIDRs = append(merged.IPCIDRs, part.IPCIDRs...)
			merged.Ports = append(merged.Ports, part.Ports...)
			merged.PortRanges = append(merged.PortRanges, part.PortRanges...)
		}
		if merged.HasDomainConditions() || merged.HasIPConditions() || len(merged.Ports) > 0 || len(merged.PortRanges) > 0 {
			out = append(out, migratedNativeRule{
				ruleSet: merged,
				invert:  effectiveOuterInvert,
			})
		}
	}

	switch v := anyVal.(type) {
	case map[string]any:
		ruleType, _ := v["type"].(string)
		if strings.EqualFold(strings.TrimSpace(ruleType), "logical") {
			mode, _ := v["mode"].(string)
			mode = strings.ToLower(strings.TrimSpace(mode))
			logInvert, _ := v["invert"].(bool)
			inner, _ := v["rules"].([]any)
			for k := range v {
				switch k {
				case "type", "mode", "rules", "invert":
				default:
					unsupportedSet[k] = true
				}
			}
			switch mode {
			case "or":
				parseORList(inner, outerInvert != logInvert, true)
			case "and":
				info.logicalWarnings = append(info.logicalWarnings, "原生逻辑规则 mode=and 无法无损表示为单条规则集，避免误转为 OR 已安全跳过")
			default:
				info.logicalWarnings = append(info.logicalWarnings, fmt.Sprintf("不支持的原生逻辑规则 mode=%q，已安全跳过", mode))
			}
		} else if inner, ok := v["rules"].([]any); ok {
			for k := range v {
				if k != "rules" && k != "version" {
					unsupportedSet[k] = true
				}
			}
			parseORList(inner, outerInvert, false)
		} else {
			rs, subInv, hasAny := parseDefaultMap(v)
			if hasAny {
				out = append(out, migratedNativeRule{
					ruleSet: rs,
					invert:  outerInvert != subInv,
				})
			}
		}
	case []any:
		parseORList(v, outerInvert, false)
	default:
		return nil, info, fmt.Errorf("原生规则格式无效")
	}

	finalizeUnsupported()
	return out, info, nil
}

type scopedLegacyScenario struct {
	scenario   legacyScenario
	profileIdx int
	isActive   bool
}

func (m *migrator) lookupRuleMembers(profileIdx int, ruleSetID string) ([]string, bool) {
	if profileIdx >= 0 && profileIdx < len(m.profileRuleIDMap) {
		if ids, ok := m.profileRuleIDMap[profileIdx][ruleSetID]; ok {
			return ids, true
		}
	}
	ids, ok := m.rsMembers[ruleSetID]
	return ids, ok
}

func (m *migrator) lookupCond(profileIdx int, condID string) *migratedCond {
	if profileIdx >= 0 && profileIdx < len(m.profileCondMap) {
		if c, ok := m.profileCondMap[profileIdx][condID]; ok {
			return c
		}
	}
	return m.condMap[condID]
}

func (m *migrator) lookupSub(profileIdx int, subID string) *migratedSub {
	if subID == "" {
		return nil
	}
	if profileIdx >= 0 && profileIdx < len(m.profileSubMap) {
		if s, ok := m.profileSubMap[profileIdx][subID]; ok {
			return s
		}
	}
	return m.subMap[subID]
}

func (m *migrator) migrateScenarios() {
	var scenarios []scopedLegacyScenario
	if len(m.raw.Scenarios) > 0 {
		for _, s := range m.raw.Scenarios {
			scenarios = append(scenarios, scopedLegacyScenario{
				scenario:   s,
				profileIdx: -1,
				isActive:   m.raw.ActiveScenarioID != "" && s.ID == m.raw.ActiveScenarioID,
			})
		}
	} else {
		activeProfileIdx := -1
		if m.raw.ActiveProfileID != "" {
			for i, rec := range m.raw.Profiles {
				if rec.ID == m.raw.ActiveProfileID {
					activeProfileIdx = i
					break
				}
			}
		}
		if activeProfileIdx < 0 && len(m.raw.Profiles) == 1 {
			activeProfileIdx = 0
		}
		for i, rec := range m.raw.Profiles {
			wantActiveScenID := rec.Profile.ActiveScenarioID
			if wantActiveScenID == "" && m.raw.ActiveScenarioID != "" {
				wantActiveScenID = m.raw.ActiveScenarioID
			}
			for _, s := range rec.Profile.Scenarios {
				isAct := (i == activeProfileIdx || activeProfileIdx < 0) && wantActiveScenID != "" && s.ID == wantActiveScenID
				scenarios = append(scenarios, scopedLegacyScenario{
					scenario:   s,
					profileIdx: i,
					isActive:   isAct,
				})
			}
		}
	}

	// Put active scenario first.
	for i, item := range scenarios {
		if item.isActive && i > 0 {
			scenarios = append(append([]scopedLegacyScenario{item}, scenarios[:i]...), scenarios[i+1:]...)
			break
		}
	}

	for _, item := range scenarios {
		s := item.scenario
		pIdx := item.profileIdx
		scenName := firstNonEmpty(strings.TrimSpace(s.Name), "场景")
		if len(s.MatchSSIDs) > 0 {
			m.addSkipped("场景 "+scenName+" 按 Wi-Fi SSID 切换", "XDial v3 不支持按 Wi-Fi SSID 自动切换场景")
		}

		var referencedSubs []*migratedSub
		seenSub := map[*migratedSub]bool{}
		recordSub := func(sub *migratedSub) {
			if sub != nil && sub.enabled && !seenSub[sub] {
				seenSub[sub] = true
				referencedSubs = append(referencedSubs, sub)
			}
		}

		// Expand bindings into ordered condition IDs respecting MatchOrder.
		selected := map[string]legacyBinding{}
		owners := map[string]string{}
		var natural []string
		for _, b := range s.Bindings {
			ids, ok := m.lookupRuleMembers(pIdx, b.RuleSetID)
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
				if _, dup := selected[cid]; dup || m.lookupCond(pIdx, cid) == nil {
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
			mSub := m.lookupSub(pIdx, s.DefaultSubscriptionID)
			if mSub != nil && mSub.enabled {
				recordSub(mSub)
				target := mSub.mainTarget
				if mSub.finalTarget != "" {
					target = mSub.finalTarget
				}
				if target != "" && m.isTargetActiveForRouting(target) {
					finalID = target
				} else {
					m.addSkipped("场景 "+scenName+" 兜底出口订阅", "原兜底出口订阅无可用节点，已回退为直连")
				}
			} else {
				m.addSkipped("场景 "+scenName+" 兜底出口订阅", "原兜底出口订阅不存在或已停用，已回退为直连")
			}
		} else if s.DefaultLineID != "" {
			if target, ok := m.resolveTargetInProfile(pIdx, s.DefaultLineID); ok && target != "" && m.isTargetActiveForRouting(target) {
				finalID = target
			} else {
				m.addSkipped("场景 "+scenName+" 兜底出口", "原兜底出口线路不可用或已停用，已回退为直连")
			}
		}

		var rules []model.ScenarioRule
		for _, cid := range order {
			cond := m.lookupCond(pIdx, cid)
			b := selected[cid]
			if cond == nil || cond.skipped || len(cond.entries) == 0 {
				m.addSkipped("场景 "+scenName+" 规则绑定 "+firstNonEmpty(condName(cond), cid), "引用的规则集已被跳过，已同步移除对应场景规则")
				continue
			}

			var lineID string
			var ok bool
			if b.SubscriptionID != "" {
				mSub := m.lookupSub(pIdx, b.SubscriptionID)
				if mSub != nil && mSub.enabled && mSub.mainTarget != "" && m.isTargetActiveForRouting(mSub.mainTarget) {
					recordSub(mSub)
					lineID = mSub.mainTarget
					ok = true
				}
			} else {
				lineID, ok = m.resolveTargetInProfile(pIdx, b.LineID)
				if ok && lineID != "" && !m.isTargetActiveForRouting(lineID) {
					ok = false
				}
			}
			if !ok || lineID == "" {
				m.addSkipped("场景 "+scenName+" 规则绑定 "+cond.oldRule.Name, "绑定的目标线路或订阅不可用或已停用，已跳过该规则")
				continue
			}

			for _, entry := range cond.entries {
				rules = append(rules, model.ScenarioRule{
					RuleSetID: entry.newID,
					LineID:    lineID,
					Invert:    entry.invert,
				})
			}
		}

		// Append built-in rules from any referenced embedded subscriptions after user explicit bindings.
		for _, mSub := range referencedSubs {
			rules = append(rules, mSub.rules...)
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
		if item.isActive && m.lib.Settings.ActiveScenarioID == "" {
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
		m.addSkipped("场景 "+sc.Name+" 兜底出口 "+m.targetLabel(sc.FinalLineID), reason+"，已回退为直连")
		sc.FinalLineID = model.LineDirect
		seenOC, seenTS = "", ""
	}

	var kept []model.ScenarioRule
	for _, r := range sc.Rules {
		if ok, reason := checkTarget(r.LineID); !ok {
			m.addSkipped("场景 "+sc.Name+" 规则出口 "+m.targetLabel(r.LineID), reason+"，已跳过该规则")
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
		pIdx := -1
		if idx, exists := m.lineProfileIdx[m.lib.Lines[i].ID]; exists {
			pIdx = idx
		}
		if mapped, ok := m.resolveTargetInProfile(pIdx, detourStr); ok {
			detourStr = mapped
		}
		if detourStr == model.LineDirect {
			delete(m.lib.Lines[i].Extra, "detour")
			continue
		}
		targetIdx, isLine := lineIdx[detourStr]
		_, isGrp := groupMap[detourStr]
		if detourStr == model.LineBlock || detourStr == m.lib.Lines[i].ID || (!isLine && !isGrp) || (isLine && !m.lib.Lines[targetIdx].IsEnabled()) {
			m.addSkipped("线路 "+m.lib.Lines[i].Name+" 前置代理", "原来的前置代理不可用，已去掉，该线路将直接连接")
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
						m.addSkipped("线路 "+m.lib.Lines[idx].Name+" 前置代理", "前置代理形成了循环引用，已去掉，该线路将直接连接")
						delete(m.lib.Lines[idx].Extra, "detour")
						visiting[id] = 2
						return ""
					}
					if visiting[detour] == 0 {
						if cyc := dfs(detour); cyc != "" {
							if cyc == id {
								m.addSkipped("线路 "+m.lib.Lines[idx].Name+" 前置代理", "前置代理形成了循环引用，已去掉，该线路将直接连接")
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

func (m *migrator) resolveTargetInProfile(profileIdx int, oldID string) (string, bool) {
	if oldID == model.LineDirect || oldID == "DIRECT" {
		return model.LineDirect, true
	}
	if oldID == model.LineBlock || oldID == "REJECT" {
		return model.LineBlock, true
	}
	if profileIdx >= 0 && profileIdx < len(m.profileLineIDMap) {
		if m.profileSkippedLineID[profileIdx][oldID] {
			return "", false
		}
		if id, ok := m.profileGroupIDMap[profileIdx][oldID]; ok && id != "" {
			return id, true
		}
		if id, ok := m.profileLineIDMap[profileIdx][oldID]; ok && id != "" {
			return id, true
		}
		if sub, ok := m.profileSubMap[profileIdx][oldID]; ok && sub != nil && sub.enabled && sub.mainTarget != "" {
			return sub.mainTarget, true
		}
	}
	return m.resolveTarget(oldID)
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
	if sub, ok := m.subMap[oldID]; ok && sub != nil && sub.enabled && sub.mainTarget != "" {
		return sub.mainTarget, true
	}
	return "", false
}

func (m *migrator) checkScenarioCompile(scID string) error {
	noV6 := false
	res, err := compiler.Compile(m.lib, compiler.CompileOptions{
		ScenarioID:        scID,
		Credentials:       m.creds,
		EnableTUN:         true,
		HostHasGlobalIPv6: &noV6,
	})
	if err != nil {
		return err
	}
	// The host instantiates the engine (box.New) before it connects, so the migration has to ask
	// the same question; decoding the options alone accepts ciphers, flows and keys the engine refuses.
	return compiler.CheckCompiledConfigIsolated(res)
}

// checkSingleLineCompile compiles a probe scenario whose default exit is the line and instantiates it
// with the real engine, using the migrated credentials.
func (m *migrator) checkSingleLineCompile(lineIdx int) error {
	return m.checkSingleLineCompileWith(lineIdx, m.creds)
}

func (m *migrator) checkSingleLineCompileWith(lineIdx int, creds model.Credentials) error {
	probeLib := &model.Library{
		SchemaVersion: m.lib.SchemaVersion,
		Sources:       m.lib.Sources,
		Lines:         m.lib.Lines,
		Groups:        m.lib.Groups,
		Scenarios: []model.Scenario{
			{
				ID:          "probe-line-check",
				Name:        "Probe",
				FinalLineID: m.lib.Lines[lineIdx].ID,
			},
		},
		Settings: m.lib.Settings,
	}
	probeLib.Settings.ActiveScenarioID = "probe-line-check"
	noV6 := false
	res, err := compiler.Compile(probeLib, compiler.CompileOptions{
		ScenarioID:        "probe-line-check",
		Credentials:       creds,
		EnableTUN:         true,
		HostHasGlobalIPv6: &noV6,
	})
	if err != nil {
		return err
	}
	return compiler.CheckCompiledConfigIsolated(res)
}

// sanitizeLineExtra drops the extra (native passthrough) fields that keep the line's own definition
// from being accepted by the engine and reports whether the line is accepted afterwards.
//
// extra.detour is left alone: a front proxy that cannot be used is handled where the front proxy
// itself is judged, so it is reported on that line instead of as an "incompatible field" here. A line
// that is rejected even without any extra field is broken by itself; its extras are kept untouched.
func (m *migrator) sanitizeLineExtra(lineIdx int, creds model.Credentials) bool {
	ln := &m.lib.Lines[lineIdx]
	origExtra := ln.Extra
	detourVal, hasDetour := origExtra["detour"]
	keys := make([]string, 0, len(origExtra))
	for k := range origExtra {
		if k != "detour" {
			keys = append(keys, k)
		}
	}
	if len(keys) == 0 {
		return false
	}
	slices.Sort(keys)

	// checkOwn evaluates the line with exactly the given extras (and without its detour).
	checkOwn := func(own map[string]any) error {
		if len(own) == 0 {
			ln.Extra = nil
		} else {
			ln.Extra = own
		}
		return m.checkSingleLineCompileWith(lineIdx, creds)
	}
	if err := checkOwn(nil); err != nil {
		ln.Extra = origExtra
		return false
	}

	kept := map[string]any{}
	var removed []string
	for _, k := range keys {
		candidate := make(map[string]any, len(kept)+1)
		for ck, cv := range kept {
			candidate[ck] = cv
		}
		candidate[k] = origExtra[k]
		if err := checkOwn(candidate); err == nil {
			kept[k] = origExtra[k]
		} else {
			removed = append(removed, k)
		}
	}

	if hasDetour {
		kept["detour"] = detourVal
	}
	if len(kept) == 0 {
		ln.Extra = nil
	} else {
		ln.Extra = kept
	}
	if len(removed) > 0 {
		m.addSkipped(
			fmt.Sprintf("线路 %s 原生扩展字段", ln.Name),
			fmt.Sprintf("原生附加参数 (%s) 与 sing-box 引擎不兼容，已自动清理", strings.Join(removed, ", ")),
		)
	}
	return true
}

// disableEngineRejectedLines asks the real sing-box engine about the own definition of every enabled
// line (not only the ones a scenario happens to reach) and disables the lines it refuses to
// instantiate, e.g. a removed Shadowsocks cipher or an unknown VLESS flow. Without this pass such a
// line migrates untouched and only fails when the user connects.
//
// Lines are judged without their extra.detour, so a broken front proxy is reported on that line and
// the lines chained through it merely lose the detour. Credentials missing from the old library are
// replaced by placeholders for this verdict: a missing secret is something the user can still fill
// in, it is not an engine rejection. A line that is only rejected because of incompatible extra
// fields keeps running without those fields instead of being disabled.
func (m *migrator) disableEngineRejectedLines() {
	creds := compiler.FillMissingCredentials(m.lib, m.creds)
	rejected := m.findEngineRejectedOwnDefinitions(creds)
	if len(rejected) == 0 {
		return
	}
	disabled := false
	for i := range m.lib.Lines {
		rejectErr, bad := rejected[m.lib.Lines[i].ID]
		if !bad || !m.lib.Lines[i].IsEnabled() {
			continue
		}
		if m.sanitizeLineExtra(i, creds) {
			continue
		}
		ln := &m.lib.Lines[i]
		ln.Enabled = model.BoolPtr(false)
		m.addSkipped("线路 "+ln.Name, fmt.Sprintf("无法通过引擎校验（%s），已自动停用", compileFailureReason(rejectErr)))
		disabled = true
	}
	if disabled {
		m.repairUnusableReferences()
	}
}

// findEngineRejectedOwnDefinitions runs compiler.FindEngineRejectedLines (bounded by its own time
// budget, bisecting while rejections are rare) over a copy of the library whose lines carry no
// extra.detour, so each verdict is about the line itself.
func (m *migrator) findEngineRejectedOwnDefinitions(creds model.Credentials) map[string]error {
	probeLines := make([]model.Line, len(m.lib.Lines))
	var ids []string
	for i, ln := range m.lib.Lines {
		if _, hasDetour := ln.Extra["detour"]; hasDetour {
			var own map[string]any
			for k, v := range ln.Extra {
				if k == "detour" {
					continue
				}
				if own == nil {
					own = map[string]any{}
				}
				own[k] = v
			}
			ln.Extra = own
		}
		probeLines[i] = ln
		if ln.IsEnabled() {
			ids = append(ids, ln.ID)
		}
	}
	if len(ids) == 0 {
		return nil
	}
	probeLib := &model.Library{
		SchemaVersion: m.lib.SchemaVersion,
		Sources:       m.lib.Sources,
		Lines:         probeLines,
		Groups:        m.lib.Groups,
		Settings:      m.lib.Settings,
	}
	return compiler.FindEngineRejectedLines(probeLib, creds, ids)
}

// validateAndSanitizeCompiledScenarios makes every migrated scenario compile into a configuration
// the sing-box engine really instantiates (the same box.New check the host runs before connecting).
// A legacy library must never fail to migrate as a whole because of one bad node or rule, so what
// the engine refuses is degraded step by step and every step is recorded in the report:
//
//  0. every enabled line the engine rejects on its own is disabled up front (incompatible extra
//     fields are dropped first), and whatever referenced it falls back;
//  1. lines in a scenario closure that still do not compile on their own (e.g. a missing credential)
//     are disabled, and whatever referenced them falls back;
//  2. rules that still keep the scenario from compiling are removed;
//  3. as a last resort the scenario becomes "no rules, default exit direct".
func (m *migrator) validateAndSanitizeCompiledScenarios() error {
	m.disableEngineRejectedLines()
	for i := range m.lib.Scenarios {
		m.ensureScenarioCompiles(i)
	}
	if err := m.lib.Validate(); err != nil {
		// Safety net: the library was valid before the degradation above, so resetting every
		// scenario to direct leaves nothing reachable that could still violate an invariant.
		for i := range m.lib.Scenarios {
			sc := &m.lib.Scenarios[i]
			if len(sc.Rules) > 0 || (sc.FinalLineID != "" && sc.FinalLineID != model.LineDirect) {
				m.degradeScenarioToDirect(i)
			}
		}
		m.repairUnusableReferences()
		if err := m.lib.Validate(); err != nil {
			return err
		}
	}
	return nil
}

// ensureScenarioCompiles applies the degradation ladder to one scenario until it compiles.
func (m *migrator) ensureScenarioCompiles(scIdx int) {
	scID := m.lib.Scenarios[scIdx].ID
	if m.checkScenarioCompile(scID) == nil {
		return
	}

	// Step 1: bad lines. Disabling a line can orphan detours, groups and scenario references
	// anywhere in the library, so they are repaired before the scenario is checked again.
	if m.disableUncompilableClosureLines(scIdx) {
		m.repairUnusableReferences()
		if m.checkScenarioCompile(scID) == nil {
			return
		}
	}
	if m.stripUncompilableClosureDetours(scIdx) {
		m.repairUnusableReferences()
		if m.checkScenarioCompile(scID) == nil {
			return
		}
	}

	// Step 2: bad rules (and a default exit that cannot be compiled).
	m.dropUncompilableRules(scIdx)
	if m.checkScenarioCompile(scID) == nil {
		return
	}

	// Step 3: nothing else helped.
	m.degradeScenarioToDirect(scIdx)
}

func (m *migrator) degradeScenarioToDirect(scIdx int) {
	sc := &m.lib.Scenarios[scIdx]
	sc.Rules = nil
	sc.FinalLineID = model.LineDirect
	m.addSkipped("场景 "+sc.Name, fmt.Sprintf("场景「%s」无法通过引擎校验，已降级为直连，请手动重建", sc.Name))
}

// compileFailureReason renders a compile / engine error as a short single-line reason for the report.
func compileFailureReason(err error) string {
	msg := strings.Join(strings.Fields(compiler.ShortEngineReason(err)), " ")
	if r := []rune(msg); len(r) > 160 {
		msg = string(r[:160]) + "…"
	}
	return msg
}

// checkLineOwnDefinition checks a line without its extra.detour, so the verdict is about the line
// itself: a front proxy that cannot be compiled is reported on that front proxy, not on every line
// chained through it.
func (m *migrator) checkLineOwnDefinition(lineIdx int) error {
	ln := &m.lib.Lines[lineIdx]
	if _, hasDetour := ln.Extra["detour"]; !hasDetour {
		return m.checkSingleLineCompile(lineIdx)
	}
	saved := ln.Extra
	var own map[string]any
	for k, v := range saved {
		if k == "detour" {
			continue
		}
		if own == nil {
			own = map[string]any{}
		}
		own[k] = v
	}
	ln.Extra = own
	err := m.checkSingleLineCompile(lineIdx)
	ln.Extra = saved
	return err
}

// disableUncompilableClosureLines disables every enabled line reachable from the scenario whose own
// definition does not compile, and reports whether any line was disabled.
func (m *migrator) disableUncompilableClosureLines(scIdx int) bool {
	lineIdx := make(map[string]int, len(m.lib.Lines))
	for i, ln := range m.lib.Lines {
		lineIdx[ln.ID] = i
	}
	disabled := false
	for _, reachable := range m.lib.ScenarioReachableLines(&m.lib.Scenarios[scIdx]) {
		idx, ok := lineIdx[reachable.ID]
		if !ok || !m.lib.Lines[idx].IsEnabled() {
			continue
		}
		err := m.checkLineOwnDefinition(idx)
		if err == nil {
			continue
		}
		m.lib.Lines[idx].Enabled = model.BoolPtr(false)
		m.addSkipped("线路 "+m.lib.Lines[idx].Name, fmt.Sprintf("无法通过引擎校验（%s），已自动停用", compileFailureReason(err)))
		disabled = true
	}
	return disabled
}

// stripUncompilableClosureDetours removes extra.detour from reachable lines that compile on their own
// but not together with their front proxy chain, and reports whether any detour was removed.
func (m *migrator) stripUncompilableClosureDetours(scIdx int) bool {
	lineIdx := make(map[string]int, len(m.lib.Lines))
	for i, ln := range m.lib.Lines {
		lineIdx[ln.ID] = i
	}
	stripped := false
	for _, reachable := range m.lib.ScenarioReachableLines(&m.lib.Scenarios[scIdx]) {
		idx, ok := lineIdx[reachable.ID]
		if !ok {
			continue
		}
		ln := &m.lib.Lines[idx]
		if _, hasDetour := ln.Extra["detour"]; !ln.IsEnabled() || !hasDetour {
			continue
		}
		if m.checkSingleLineCompile(idx) == nil {
			continue
		}
		delete(ln.Extra, "detour")
		if len(ln.Extra) == 0 {
			ln.Extra = nil
		}
		m.addSkipped("线路 "+ln.Name+" 前置代理", "原来的前置代理无法通过引擎校验，已去掉，该线路将直接连接")
		stripped = true
	}
	return stripped
}

// repairUnusableReferences restores the model invariants after lines were disabled or detours were
// removed: dangling detours are stripped, groups left without any usable member leave their parent
// groups, stale selections are reset, and rule-set download detours, scenario default exits and
// scenario rules that no longer resolve to a usable target fall back like everywhere else in the
// migration (direct download, direct exit, rule skipped).
func (m *migrator) repairUnusableReferences() {
	for round := 0; round <= len(m.lib.Lines)+len(m.lib.Groups); round++ {
		m.buildRoutingIndex()
		changed := false
		for i := range m.lib.Lines {
			ln := &m.lib.Lines[i]
			detour, _ := ln.Extra["detour"].(string)
			detour = strings.TrimSpace(detour)
			if !ln.IsEnabled() || detour == "" || m.isTargetActiveForRouting(detour) {
				continue
			}
			delete(ln.Extra, "detour")
			if len(ln.Extra) == 0 {
				ln.Extra = nil
			}
			m.addSkipped("线路 "+ln.Name+" 前置代理", "原来的前置代理不可用，已去掉，该线路将直接连接")
			changed = true
		}
		if changed {
			// Usability of everything chained through those lines has to be recomputed.
			continue
		}
		for i := range m.lib.Groups {
			grp := &m.lib.Groups[i]
			var kept []string
			for _, mem := range grp.Members {
				if _, isGroup := m.groupByID[mem]; isGroup && !m.isTargetActiveForRouting(mem) {
					m.addSkipped("线路组 "+grp.Name+" 成员 "+m.targetLabel(mem), "该子线路组已没有可用成员，已自动移除")
					changed = true
					continue
				}
				kept = append(kept, mem)
			}
			grp.Members = kept
		}
		if !changed {
			break
		}
	}
	m.buildRoutingIndex()

	for i := range m.lib.Groups {
		grp := &m.lib.Groups[i]
		if grp.Selected == "" {
			continue
		}
		effective := m.effectiveGroupMembers(*grp)
		if slices.Contains(effective, grp.Selected) && m.isTargetActiveForRouting(grp.Selected) {
			continue
		}
		grp.Selected = ""
		for _, mem := range effective {
			if m.isTargetActiveForRouting(mem) {
				grp.Selected = mem
				break
			}
		}
	}

	for i := range m.lib.RuleSets {
		rs := &m.lib.RuleSets[i]
		if rs.DownloadDetour == "" || m.isTargetActiveForRouting(rs.DownloadDetour) {
			continue
		}
		rs.DownloadDetour = ""
		m.addSkipped("规则 "+rs.Name+" 的下载代理", "原下载线路不可用或已停用，已改为直连下载")
	}

	for i := range m.lib.Scenarios {
		sc := &m.lib.Scenarios[i]
		if sc.FinalLineID != "" && !m.isTargetActiveForRouting(sc.FinalLineID) {
			m.addSkipped("场景 "+sc.Name+" 兜底出口 "+m.targetLabel(sc.FinalLineID), "原兜底出口不可用或已停用，已回退为直连")
			sc.FinalLineID = model.LineDirect
		}
		var kept []model.ScenarioRule
		for _, r := range sc.Rules {
			if !m.isTargetActiveForRouting(r.LineID) {
				m.addSkipped("场景 "+sc.Name+" 规则 "+m.ruleSetLabel(r.RuleSetID), fmt.Sprintf("出口「%s」不可用或已停用，已跳过该规则", m.targetLabel(r.LineID)))
				continue
			}
			kept = append(kept, r)
		}
		sc.Rules = kept
	}
}

// ruleSetLabel returns the rule-set's display name for report entries, falling back to its ID.
// targetLabel names a line, a group or a built-in exit of the migrated library for the report.
func (m *migrator) targetLabel(id string) string {
	switch id {
	case model.LineDirect:
		return "直连"
	case model.LineBlock:
		return "阻断"
	}
	for _, ln := range m.lib.Lines {
		if ln.ID == id && strings.TrimSpace(ln.Name) != "" {
			return ln.Name
		}
	}
	for _, g := range m.lib.Groups {
		if g.ID == id && strings.TrimSpace(g.Name) != "" {
			return g.Name
		}
	}
	return id
}

func (m *migrator) ruleSetLabel(ruleSetID string) string {
	for _, rs := range m.lib.RuleSets {
		if rs.ID == ruleSetID && strings.TrimSpace(rs.Name) != "" {
			return rs.Name
		}
	}
	return ruleSetID
}

// dropUncompilableRules removes the rules that keep the scenario from compiling. When the scenario
// does not even compile without rules, its default exit is the culprit and falls back to direct first.
func (m *migrator) dropUncompilableRules(scIdx int) {
	sc := &m.lib.Scenarios[scIdx]
	rules := sc.Rules
	if len(rules) == 0 {
		return
	}
	try := func(candidate []model.ScenarioRule) error {
		sc.Rules = candidate
		return m.checkScenarioCompile(sc.ID)
	}

	if baseErr := try(nil); baseErr != nil {
		origFinal := sc.FinalLineID
		if origFinal == "" || origFinal == model.LineDirect {
			// Not caused by rules or the default exit: nothing to salvage at this step.
			sc.Rules = rules
			return
		}
		sc.FinalLineID = model.LineDirect
		if try(nil) != nil {
			sc.FinalLineID = origFinal
			sc.Rules = rules
			return
		}
		m.addSkipped("场景 "+sc.Name+" 兜底出口 "+m.targetLabel(origFinal), fmt.Sprintf("无法通过引擎校验（%s），已回退为直连", compileFailureReason(baseErr)))
	}

	skip := func(r model.ScenarioRule, err error) {
		m.addSkipped("场景 "+sc.Name+" 规则 "+m.ruleSetLabel(r.RuleSetID), fmt.Sprintf("无法通过引擎校验（%s），已移除该规则", compileFailureReason(err)))
	}
	// Bisection keeps the number of compilations small when only a few of many rules are bad.
	var filter func(part []model.ScenarioRule) []model.ScenarioRule
	filter = func(part []model.ScenarioRule) []model.ScenarioRule {
		if len(part) == 0 {
			return nil
		}
		err := try(part)
		if err == nil {
			return part
		}
		if len(part) == 1 {
			skip(part[0], err)
			return nil
		}
		mid := len(part) / 2
		left := filter(part[:mid])
		right := filter(part[mid:])
		return append(append([]model.ScenarioRule{}, left...), right...)
	}
	kept := filter(rules)
	if len(kept) > 0 && try(kept) != nil {
		// Rules that only fail in combination: keep each rule that still compiles with the ones before it.
		var compatible []model.ScenarioRule
		for _, r := range kept {
			candidate := append(append([]model.ScenarioRule{}, compatible...), r)
			if err := try(candidate); err != nil {
				skip(r, err)
				continue
			}
			compatible = candidate
		}
		kept = compatible
	}
	sc.Rules = kept
}

// MigrateSingleProfileVault rehydrates a single legacy Profile (raw JSON, ProfilePersistenceEnvelope,
// MobileConfigurationEnvelope, or early v0.2 exits/rules/strategies format) together with an optional
// secure Vault payload (VaultEnvelope with entries/values or flat key-value dictionary), and migrates
// the result to an XDial v3 Library.
func MigrateSingleProfileVault(profileJSON []byte, vaultJSON []byte) (*MigrationResult, error) {
	trimmedProf := bytes.TrimSpace(bytes.TrimPrefix(profileJSON, []byte("\xef\xbb\xbf")))
	if len(trimmedProf) == 0 {
		return nil, fmt.Errorf("旧版单配置 JSON 为空")
	}

	var root map[string]any
	if err := json.Unmarshal(trimmedProf, &root); err != nil {
		return nil, fmt.Errorf("解析旧版单配置 JSON 失败：%w", err)
	}

	// If caller passed a multi-profile legacyLibrary directly with empty vault, handle gracefully.
	if _, hasProfiles := root["profiles"]; hasProfiles && root["lines"] == nil && root["profile"] == nil {
		return MigratePlaintext(trimmedProf)
	}

	if rawFmt, hasFmt := root["format"]; hasFmt || root["profile"] != nil {
		if fmtStr, ok := rawFmt.(string); ok && fmtStr != "" && fmtStr != "xdial-profile" && fmtStr != "xdial-mobile-configuration" {
			return nil, fmt.Errorf("不支持的旧版单配置信封格式 %q", fmtStr)
		}
		nested, ok := root["profile"].(map[string]any)
		if !ok {
			return nil, fmt.Errorf("旧版单配置信封缺少 profile 对象")
		}
		root = nested
	}

	normalizeV02ProfileMap(root)

	normalizedProfBytes, err := json.Marshal(root)
	if err != nil {
		return nil, fmt.Errorf("编码旧版单配置失败：%w", err)
	}
	var prof legacyProfile
	if err := json.Unmarshal(normalizedProfBytes, &prof); err != nil {
		return nil, fmt.Errorf("解码旧版单配置结构失败：%w", err)
	}

	vault, err := parseLegacyVaultEntries(vaultJSON)
	if err != nil {
		return nil, err
	}
	if len(vault) > 0 {
		rehydrateProfileFromVault(&prof, vault)
	}

	profID := firstNonEmpty(strings.TrimSpace(prof.ProfileID), "default-profile")
	wrapped := legacyLibrary{
		SchemaVersion:    3,
		ActiveProfileID:  profID,
		ActiveScenarioID: prof.ActiveScenarioID,
		Profiles: []legacyRecord{
			{
				ID:      profID,
				Name:    "默认配置",
				Profile: prof,
			},
		},
	}
	rawLib, err := json.Marshal(wrapped)
	if err != nil {
		return nil, fmt.Errorf("封装单配置迁移结构失败：%w", err)
	}
	return MigratePlaintext(rawLib)
}

func normalizeV02ProfileMap(root map[string]any) {
	if root["lines"] != nil || root["exits"] == nil {
		return
	}
	root["lines"] = root["exits"]
	delete(root, "exits")
	if root["rule_sets"] == nil && root["rules"] != nil {
		root["rule_sets"] = root["rules"]
		delete(root, "rules")
	}
	if root["scenarios"] == nil {
		if strategies, ok := root["strategies"].([]any); ok {
			converted := make([]any, 0, len(strategies))
			for _, item := range strategies {
				sm, ok := item.(map[string]any)
				if !ok {
					converted = append(converted, item)
					continue
				}
				if v, has := sm["default_exit_id"]; has {
					sm["default_line_id"] = v
					delete(sm, "default_exit_id")
				}
				if bindings, ok := sm["bindings"].([]any); ok {
					for _, bi := range bindings {
						if bm, ok := bi.(map[string]any); ok {
							if v, has := bm["rule_id"]; has {
								bm["rule_set_id"] = v
								delete(bm, "rule_id")
							}
							if v, has := bm["exit_id"]; has {
								bm["line_id"] = v
								delete(bm, "exit_id")
							}
						}
					}
				}
				converted = append(converted, sm)
			}
			root["scenarios"] = converted
		}
		delete(root, "strategies")
	}
	if root["active_scenario_id"] == nil && root["active_strategy_id"] != nil {
		root["active_scenario_id"] = root["active_strategy_id"]
		delete(root, "active_strategy_id")
	}
}

func parseLegacyVaultEntries(vaultJSON []byte) (map[string]string, error) {
	trimmed := bytes.TrimSpace(bytes.TrimPrefix(vaultJSON, []byte("\xef\xbb\xbf")))
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return nil, nil
	}
	var raw map[string]any
	if err := json.Unmarshal(trimmed, &raw); err != nil {
		return nil, fmt.Errorf("解析旧版 Vault JSON 失败：%w", err)
	}
	if len(raw) == 0 {
		return nil, nil
	}

	extractMap := func(m map[string]any, dst map[string]string) {
		for k, v := range m {
			switch val := v.(type) {
			case string:
				dst[k] = val
			case map[string]any, []any:
				if b, err := json.Marshal(val); err == nil {
					dst[k] = string(b)
				}
			}
		}
	}

	if rawFmt, hasFmt := raw["format"]; hasFmt {
		if fmtStr, ok := rawFmt.(string); ok && fmtStr != "" && fmtStr != "xdial-secure-vault" {
			return nil, fmt.Errorf("不支持的旧版 Vault 信封格式 %q", fmtStr)
		}
		out := map[string]string{}
		if vm, ok := raw["values"].(map[string]any); ok {
			extractMap(vm, out)
		}
		if em, ok := raw["entries"].(map[string]any); ok {
			extractMap(em, out)
		}
		return out, nil
	}

	if em, ok := raw["entries"].(map[string]any); ok && len(raw) <= 4 {
		out := map[string]string{}
		if vm, ok := raw["values"].(map[string]any); ok {
			extractMap(vm, out)
		}
		extractMap(em, out)
		return out, nil
	}
	if vm, ok := raw["values"].(map[string]any); ok && len(raw) <= 4 {
		out := map[string]string{}
		extractMap(vm, out)
		return out, nil
	}

	out := make(map[string]string, len(raw))
	extractMap(raw, out)
	return out, nil
}

func v2StructuredVaultKey(parts ...string) string {
	var b strings.Builder
	b.WriteString("v2")
	for _, p := range parts {
		b.WriteByte('|')
		b.WriteString(strconv.Itoa(len(p)))
		b.WriteByte(':')
		b.WriteString(p)
	}
	return b.String()
}

func rehydrateProfileFromVault(prof *legacyProfile, vault map[string]string) {
	// Track ambiguous unprefixed legacy owner keys (<id>-<suffix>) to prevent cross-line collision.
	ownerCounts := map[string]int{}
	for _, ln := range prof.Lines {
		for _, suf := range []string{"vpn", "trojan", "ss", "vmess", "vless", "anytls", "hysteria2", "tuic"} {
			ownerCounts[ln.ID+"-"+suf]++
		}
	}
	for _, sub := range prof.Subscriptions {
		for _, ln := range sub.Lines {
			for _, suf := range []string{"vpn", "trojan", "ss", "vmess", "vless", "anytls", "hysteria2", "tuic"} {
				ownerCounts[sub.ID+"-"+ln.ID+"-"+suf]++
			}
		}
	}

	lookup := func(structured string, prefixed []string, unprefixed string) (string, bool) {
		if structured != "" {
			if v, ok := vault[structured]; ok && v != "" {
				return v, true
			}
		}
		for _, k := range prefixed {
			if v, ok := vault[k]; ok && v != "" {
				return v, true
			}
		}
		if unprefixed != "" && ownerCounts[unprefixed] <= 1 {
			if v, ok := vault[unprefixed]; ok && v != "" {
				return v, true
			}
		}
		return "", false
	}

	setIfFound := func(dst *string, structured string, prefixed []string, unprefixed string) {
		if val, ok := lookup(structured, prefixed, unprefixed); ok {
			if *dst == "" || (structured != "" && vault[structured] != "") {
				*dst = val
			}
		}
	}

	setRawJSONIfFound := func(dst *json.RawMessage, structuredKeys []string, prefixedKeys []string) {
		for _, sk := range structuredKeys {
			if v, ok := vault[sk]; ok && strings.TrimSpace(v) != "" {
				*dst = json.RawMessage(v)
				return
			}
		}
		if len(*dst) > 0 && string(*dst) != "null" {
			return
		}
		for _, pk := range prefixedKeys {
			if v, ok := vault[pk]; ok && strings.TrimSpace(v) != "" {
				*dst = json.RawMessage(v)
				return
			}
		}
	}

	rehydrateLine := func(ln *legacyLine, scope []string, prefixes []string, unprefBase string) {
		sKey := func(field string) string {
			return v2StructuredVaultKey(append(append([]string(nil), scope...), field)...)
		}
		pKeys := func(suffixes ...string) []string {
			out := make([]string, 0, len(prefixes)*len(suffixes))
			for _, p := range prefixes {
				for _, suf := range suffixes {
					out = append(out, p+suf)
				}
			}
			return out
		}
		uKey := func(suf string) string {
			if unprefBase == "" {
				return ""
			}
			return unprefBase + "-" + suf
		}

		setIfFound(&ln.VPNServer, sKey("vpn-server"), pKeys("vpn-server", "vpn_server"), "")
		setIfFound(&ln.VPNUsername, sKey("vpn-username"), pKeys("vpn-username", "vpn_username"), "")
		setIfFound(&ln.VPNPassword, sKey("vpn-password"), pKeys("vpn-password", "vpn_password", "vpn"), uKey("vpn"))
		if (ln.Type == "vpn" || ln.Type == "openconnect") && ln.VPNPassword == "" && ln.ID == "vpn" {
			if v := vault["xdial-vpn"]; v != "" {
				ln.VPNPassword = v
			}
		}

		setIfFound(&ln.TrojanServer, sKey("trojan-server"), pKeys("trojan-server", "trojan_server"), "")
		setIfFound(&ln.TrojanSNI, sKey("trojan-sni"), pKeys("trojan-sni", "trojan_sni"), "")
		setIfFound(&ln.TrojanPassword, sKey("trojan"), pKeys("trojan-password", "trojan_password", "trojan"), uKey("trojan"))
		setIfFound(&ln.TrojanPassword, sKey("trojan-password"), nil, "")

		setIfFound(&ln.SSServer, sKey("ss-server"), pKeys("ss-server", "ss_server"), "")
		setIfFound(&ln.SSMethod, sKey("ss-method"), pKeys("ss-method", "ss_method"), "")
		setIfFound(&ln.SSPassword, sKey("ss"), pKeys("ss-password", "ss_password", "ss"), uKey("ss"))
		setIfFound(&ln.SSPassword, sKey("ss-password"), nil, "")

		setIfFound(&ln.VMessServer, sKey("vmess-server"), pKeys("vmess-server", "vmess_server"), "")
		setIfFound(&ln.VMessUUID, sKey("vmess"), pKeys("vmess-uuid", "vmess_uuid", "vmess"), uKey("vmess"))
		setIfFound(&ln.VMessUUID, sKey("vmess-uuid"), nil, "")

		setIfFound(&ln.VLESSServer, sKey("vless-server"), pKeys("vless-server", "vless_server"), "")
		setIfFound(&ln.VLESSUUID, sKey("vless"), pKeys("vless-uuid", "vless_uuid", "vless"), uKey("vless"))
		setIfFound(&ln.VLESSUUID, sKey("vless-uuid"), nil, "")

		setIfFound(&ln.AnyTLSServer, sKey("anytls-server"), pKeys("anytls-server", "anytls_server"), "")
		setIfFound(&ln.AnyTLSSNI, sKey("anytls-sni"), pKeys("anytls-sni", "anytls_sni"), "")
		setIfFound(&ln.AnyTLSPassword, sKey("anytls"), pKeys("anytls-password", "anytls_password", "anytls"), uKey("anytls"))
		setIfFound(&ln.AnyTLSPassword, sKey("anytls-password"), nil, "")

		setIfFound(&ln.Hysteria2Server, sKey("hysteria2-server"), pKeys("hysteria2-server", "hysteria2_server"), "")
		setIfFound(&ln.Hysteria2SNI, sKey("hysteria2-sni"), pKeys("hysteria2-sni", "hysteria2_sni"), "")
		setIfFound(&ln.Hysteria2Password, sKey("hysteria2"), pKeys("hysteria2-password", "hysteria2_password", "hysteria2"), uKey("hysteria2"))
		setIfFound(&ln.Hysteria2Password, sKey("hysteria2-password"), nil, "")
		setIfFound(&ln.Hysteria2ObfsPassword, sKey("hysteria2-obfs-password"), pKeys("hysteria2-obfs-password", "hysteria2_obfs_password"), "")

		setIfFound(&ln.TUICServer, sKey("tuic-server"), pKeys("tuic-server", "tuic_server"), "")
		setIfFound(&ln.TUICSNI, sKey("tuic-sni"), pKeys("tuic-sni", "tuic_sni"), "")
		setIfFound(&ln.TUICUUID, sKey("tuic-uuid"), pKeys("tuic-uuid", "tuic_uuid"), "")
		setIfFound(&ln.TUICPassword, sKey("tuic"), pKeys("tuic-password", "tuic_password", "tuic"), uKey("tuic"))
		setIfFound(&ln.TUICPassword, sKey("tuic-password"), nil, "")

		setIfFound(&ln.TailscaleExitNode, sKey("tailscale-exit-node"), pKeys("tailscale-exit-node", "tailscale_exit_node"), "")
		setIfFound(&ln.TailscaleAuthKey, sKey("tailscale-auth-key"), pKeys("tailscale-auth-key", "tailscale_auth_key"), "")

		setIfFound(&ln.Server, sKey("server"), pKeys("server"), "")
		setIfFound(&ln.SNI, sKey("sni"), pKeys("sni"), "")
		setIfFound(&ln.Username, sKey("username"), pKeys("username"), "")
		setIfFound(&ln.Password, sKey("password"), pKeys("password"), "")
		setIfFound(&ln.UUID, sKey("uuid"), pKeys("uuid"), "")

		setRawJSONIfFound(&ln.NativeOutbound, []string{sKey("native-outbound"), sKey("native_outbound")}, pKeys("native-outbound", "native_outbound"))
		setRawJSONIfFound(&ln.NativeOptions, []string{sKey("native-options"), sKey("native_options")}, pKeys("native-options", "native_options"))
	}

	for i := range prof.Lines {
		id := prof.Lines[i].ID
		rehydrateLine(
			&prof.Lines[i],
			[]string{"line", id},
			[]string{"xdial-line-" + id + "-", "xdial-port-" + id + "-", "xdial-exit-" + id + "-", "line-" + id + "-"},
			id,
		)
	}

	var rehydrateRule func(r *legacyRuleSet)
	rehydrateRule = func(r *legacyRuleSet) {
		if r.ID != "" && (r.Type == "url" || r.URL == "") {
			setIfFound(
				&r.URL,
				v2StructuredVaultKey("rule", r.ID, "url"),
				[]string{"xdial-rule-" + r.ID + "-url", "rule-" + r.ID + "-url"},
				"",
			)
		}
		for i := range r.Conditions {
			rehydrateRule(&r.Conditions[i])
		}
	}
	for i := range prof.RuleSets {
		rehydrateRule(&prof.RuleSets[i])
	}

	for sIdx := range prof.Subscriptions {
		sub := &prof.Subscriptions[sIdx]
		subID := sub.ID
		setIfFound(
			&sub.URL,
			v2StructuredVaultKey("subscription", subID, "url"),
			[]string{"xdial-sub-" + subID + "-url", "subscription-" + subID + "-url"},
			"",
		)
		setIfFound(
			&sub.TestURL,
			v2StructuredVaultKey("subscription", subID, "test-url"),
			[]string{"xdial-sub-" + subID + "-test-url", "subscription-" + subID + "-test-url"},
			"",
		)
		setIfFound(
			&sub.GeoIPRuleSetURLTemplate,
			v2StructuredVaultKey("subscription", subID, "geoip-rule-set-url-template"),
			[]string{"xdial-sub-" + subID + "-geoip-rule-set-url-template", "subscription-" + subID + "-geoip-rule-set-url-template"},
			"",
		)
		for gIdx := range sub.ProxyGroups {
			idxStr := strconv.Itoa(gIdx)
			setIfFound(
				&sub.ProxyGroups[gIdx].URL,
				v2StructuredVaultKey("subscription", subID, "group", idxStr, "url"),
				[]string{"xdial-sub-" + subID + "-group-" + idxStr + "-url", "subscription-" + subID + "-group-" + idxStr + "-url"},
				"",
			)
		}
		for rIdx := range sub.Rules {
			if strings.EqualFold(strings.TrimSpace(sub.Rules[rIdx].Type), "RULE-SET") {
				idxStr := strconv.Itoa(rIdx)
				setIfFound(
					&sub.Rules[rIdx].Value,
					v2StructuredVaultKey("subscription", subID, "rule", idxStr, "url"),
					[]string{"xdial-sub-" + subID + "-rule-" + idxStr + "-url", "subscription-" + subID + "-rule-" + idxStr + "-url"},
					"",
				)
			}
		}
		for lIdx := range sub.Lines {
			lid := sub.Lines[lIdx].ID
			rehydrateLine(
				&sub.Lines[lIdx],
				[]string{"subscription", subID, "line", lid},
				[]string{
					"xdial-sub-" + subID + "-" + lid + "-",
					"xdial-sub-" + subID + "-line-" + lid + "-",
					"subscription-" + subID + "-line-" + lid + "-",
				},
				subID+"-"+lid,
			)
		}
	}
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
