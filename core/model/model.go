package model

import (
	"encoding/json"
	"fmt"
)

const (
	CurrentSchemaVersion = 1

	LineDirect = "direct"
	LineBlock  = "block"

	// Proxy outbound types
	LineTypeShadowsocks = "shadowsocks"
	LineTypeTrojan      = "trojan"
	LineTypeVMess       = "vmess"
	LineTypeVLESS       = "vless"
	LineTypeHysteria2   = "hysteria2"
	LineTypeTUIC        = "tuic"
	LineTypeAnyTLS      = "anytls"
	LineTypeSOCKS       = "socks"
	LineTypeHTTP        = "http"
	LineTypeSSH         = "ssh"

	// Endpoint types
	LineTypeOpenConnect = "openconnect"
	LineTypeTailscale   = "tailscale"
	LineTypeWireGuard   = "wireguard"

	// Group modes
	GroupModeSelector = "selector"
	GroupModeURLTest  = "urltest"

	// RuleSet kinds
	RuleSetInline = "inline"
	RuleSetRemote = "remote"

	// Source kinds
	SourceManual       = "manual"
	SourceSubscription = "subscription"
	SourceImported     = "imported"
	SourceSeed         = "seed"
)

// Library is the root configuration document shared across macOS, iOS, tvOS, and CLI.
// Secret values (passwords, private keys, tokens) are referenced via CredentialRef
// and stored separately in Keychain or a credential map.
type Library struct {
	SchemaVersion int         `json:"schema_version"`
	Sources       []Source    `json:"sources,omitempty"`
	Lines         []Line      `json:"lines,omitempty"`
	Groups        []LineGroup `json:"groups,omitempty"`
	RuleSets      []RuleSet   `json:"rule_sets,omitempty"`
	Scenarios     []Scenario  `json:"scenarios"`
	Settings      Settings    `json:"settings,omitempty"`
}

type Source struct {
	ID                        string   `json:"id"`
	Name                      string   `json:"name"`
	Kind                      string   `json:"kind"`
	URL                       string   `json:"url,omitempty"`
	UpdatedAt                 int64    `json:"updated_at,omitempty"`
	AutoUpdateIntervalMinutes int      `json:"auto_update_interval_minutes,omitempty"`
	ImportWarnings            []string `json:"import_warnings,omitempty"`
}

type Line struct {
	ID            string `json:"id"`
	Name          string `json:"name"`
	SourceID      string `json:"source_id,omitempty"`
	Type          string `json:"type"`
	Enabled       *bool  `json:"enabled,omitempty"`
	Server        string `json:"server,omitempty"`
	ServerPort    uint16 `json:"server_port,omitempty"`
	Username      string `json:"username,omitempty"`
	CredentialRef string `json:"credential_ref,omitempty"`

	// Protocol-specific common fields
	UUID              string `json:"uuid,omitempty"`
	Method            string `json:"method,omitempty"`
	AlterID           int    `json:"alter_id,omitempty"`
	Security          string `json:"security,omitempty"`
	Flow              string `json:"flow,omitempty"`
	Plugin            string `json:"plugin,omitempty"`
	PluginOpts        string `json:"plugin_opts,omitempty"`
	Network           string `json:"network,omitempty"`
	UpMbps            int    `json:"up_mbps,omitempty"`
	DownMbps          int    `json:"down_mbps,omitempty"`
	CongestionControl string `json:"congestion_control,omitempty"`
	UDPRelayMode      string `json:"udp_relay_mode,omitempty"`
	ZeroRTTHandshake  bool   `json:"zero_rtt_handshake,omitempty"`
	UDPOverTCP        bool   `json:"udp_over_tcp,omitempty"`
	ObfsType          string `json:"obfs_type,omitempty"`
	ObfsPasswordRef   string `json:"obfs_password_ref,omitempty"`

	TLS         *TLSOptions         `json:"tls,omitempty"`
	Transport   *TransportOptions   `json:"transport,omitempty"`
	Multiplex   *MultiplexOptions   `json:"multiplex,omitempty"`
	OpenConnect *OpenConnectOptions `json:"openconnect,omitempty"`
	Tailscale   *TailscaleOptions   `json:"tailscale,omitempty"`
	WireGuard   *WireGuardOptions   `json:"wireguard,omitempty"`

	// Extra preserves additional valid sing-box protocol fields (e.g. from imported configs).
	Extra map[string]any `json:"extra,omitempty"`
}

func (l Line) IsEnabled() bool {
	return l.Enabled == nil || *l.Enabled
}

func (l Line) IsEndpoint() bool {
	switch l.Type {
	case LineTypeOpenConnect, LineTypeTailscale, LineTypeWireGuard:
		return true
	default:
		return false
	}
}

type TLSOptions struct {
	Enabled         bool            `json:"enabled,omitempty"`
	ServerName      string          `json:"server_name,omitempty"`
	Insecure        bool            `json:"insecure,omitempty"`
	ALPN            []string        `json:"alpn,omitempty"`
	UTLSFingerprint string          `json:"utls_fingerprint,omitempty"`
	CertificatePEM  string          `json:"certificate_pem,omitempty"`
	Reality         *RealityOptions `json:"reality,omitempty"`
}

type RealityOptions struct {
	Enabled   bool   `json:"enabled,omitempty"`
	PublicKey string `json:"public_key,omitempty"`
	ShortID   string `json:"short_id,omitempty"`
}

type TransportOptions struct {
	Type                string            `json:"type"` // ws, grpc, http, httpupgrade, quic
	Path                string            `json:"path,omitempty"`
	Host                []string          `json:"host,omitempty"`
	Headers             map[string]string `json:"headers,omitempty"`
	ServiceName         string            `json:"service_name,omitempty"`
	MaxEarlyData        uint32            `json:"max_early_data,omitempty"`
	EarlyDataHeaderName string            `json:"early_data_header_name,omitempty"`
}

type MultiplexOptions struct {
	Enabled        bool   `json:"enabled,omitempty"`
	Protocol       string `json:"protocol,omitempty"` // smux, yamux, h2mux
	MaxConnections int    `json:"max_connections,omitempty"`
	Padding        bool   `json:"padding,omitempty"`
}

type OpenConnectOptions struct {
	Flavor            string   `json:"flavor,omitempty"` // default "anyconnect"
	AuthGroup         string   `json:"auth_group,omitempty"`
	ReportedOS        string   `json:"reported_os,omitempty"`
	UserAgent         string   `json:"user_agent,omitempty"`
	NoUDP             bool     `json:"no_udp,omitempty"`
	DPDInterval       string   `json:"dpd_interval,omitempty"`
	TOTPCredentialRef string   `json:"totp_credential_ref,omitempty"`
	TokenMode         string   `json:"token_mode,omitempty"` // totp, hotp, stoken, oidc
	CookieRef         string   `json:"cookie_ref,omitempty"`
	Domains           []string `json:"domains,omitempty"` // explicit internal suffixes routed to OpenConnect DNS
}

type TailscaleOptions struct {
	StateDirectory   string   `json:"state_directory,omitempty"`
	ControlURL       string   `json:"control_url,omitempty"`
	Hostname         string   `json:"hostname,omitempty"`
	AcceptRoutes     bool     `json:"accept_routes,omitempty"`
	ExitNode         string   `json:"exit_node,omitempty"`
	ExitNodeAllowLAN bool     `json:"exit_node_allow_lan,omitempty"`
	AuthKeyRef       string   `json:"auth_key_ref,omitempty"`
	Ephemeral        bool     `json:"ephemeral,omitempty"`
	Domains          []string `json:"domains,omitempty"` // explicit tailnet suffixes in addition to .ts.net
}

type WireGuardOptions struct {
	LocalAddress  []string        `json:"local_address"`
	PrivateKeyRef string          `json:"private_key_ref"`
	MTU           uint32          `json:"mtu,omitempty"`
	Peers         []WireGuardPeer `json:"peers"`
}

type WireGuardPeer struct {
	Server              string   `json:"server"`
	ServerPort          uint16   `json:"server_port"`
	PublicKey           string   `json:"public_key"`
	PreSharedKeyRef     string   `json:"pre_shared_key_ref,omitempty"`
	AllowedIPs          []string `json:"allowed_ips,omitempty"`
	Reserved            ByteList `json:"reserved,omitempty"`
	PersistentKeepalive uint16   `json:"persistent_keepalive,omitempty"`
}

// ByteList is a small byte sequence that is written as a JSON number array (the form sing-box
// documents for `reserved` and the only form the Swift `[UInt8]` model decodes). Go's default
// []uint8 encoding is a base64 string, which the Apple hosts reject, so reads accept both forms.
type ByteList []uint8

func (b ByteList) MarshalJSON() ([]byte, error) {
	if b == nil {
		return []byte("null"), nil
	}
	numbers := make([]int, len(b))
	for i, v := range b {
		numbers[i] = int(v)
	}
	return json.Marshal(numbers)
}

func (b *ByteList) UnmarshalJSON(data []byte) error {
	var numbers []uint16
	if err := json.Unmarshal(data, &numbers); err == nil {
		if numbers == nil {
			*b = nil
			return nil
		}
		out := make(ByteList, len(numbers))
		for i, v := range numbers {
			if v > 255 {
				return fmt.Errorf("字节值 %d 超出 0-255 范围", v)
			}
			out[i] = uint8(v)
		}
		*b = out
		return nil
	}
	// Legacy form: files written by older builds carry Go's default base64 string.
	var raw []byte
	if err := json.Unmarshal(data, &raw); err != nil {
		return fmt.Errorf("必须是 0-255 的数字数组或 base64 字符串")
	}
	*b = ByteList(raw)
	return nil
}

type LineGroup struct {
	ID             string   `json:"id"`
	Name           string   `json:"name"`
	Mode           string   `json:"mode"` // "selector" or "urltest"
	Members        []string `json:"members,omitempty"`
	FollowSourceID string   `json:"follow_source_id,omitempty"`
	Selected       string   `json:"selected,omitempty"`
	TestURL        string   `json:"test_url,omitempty"`
	Interval       string   `json:"interval,omitempty"`
	ToleranceMS    uint16   `json:"tolerance_ms,omitempty"`
}

type RuleSet struct {
	ID             string   `json:"id"`
	Name           string   `json:"name"`
	SourceID       string   `json:"source_id,omitempty"`
	Kind           string   `json:"kind"` // "inline" or "remote"
	Domains        []string `json:"domains,omitempty"`
	DomainSuffixes []string `json:"domain_suffixes,omitempty"`
	DomainKeywords []string `json:"domain_keywords,omitempty"`
	DomainRegexes  []string `json:"domain_regexes,omitempty"`
	IPCIDRs        []string `json:"ip_cidrs,omitempty"`
	Ports          []uint16 `json:"ports,omitempty"`
	PortRanges     []string `json:"port_ranges,omitempty"`

	// Remote rule-set options
	URL            string `json:"url,omitempty"`
	Format         string `json:"format,omitempty"` // "binary" or "source"
	DownloadDetour string `json:"download_detour,omitempty"`
	UpdateInterval string `json:"update_interval,omitempty"`
}

func (r RuleSet) HasDomainConditions() bool {
	return len(r.Domains) > 0 || len(r.DomainSuffixes) > 0 || len(r.DomainKeywords) > 0 || len(r.DomainRegexes) > 0
}

func (r RuleSet) HasIPConditions() bool {
	return len(r.IPCIDRs) > 0
}

type Scenario struct {
	ID          string         `json:"id"`
	Name        string         `json:"name"`
	Icon        string         `json:"icon,omitempty"`
	Rules       []ScenarioRule `json:"rules,omitempty"`
	FinalLineID string         `json:"final_line_id"`
}

type ScenarioRule struct {
	RuleSetID string `json:"rule_set_id"`
	LineID    string `json:"line_id"`
	Enabled   *bool  `json:"enabled,omitempty"`
	Invert    bool   `json:"invert,omitempty"`
}

func (r ScenarioRule) IsEnabled() bool {
	return r.Enabled == nil || *r.Enabled
}

type Settings struct {
	ActiveScenarioID string `json:"active_scenario_id,omitempty"`
	LocalMixedPort   uint16 `json:"local_mixed_port,omitempty"`
	IPv6Mode         string `json:"ipv6_mode,omitempty"` // "auto", "prefer_ipv4", "ipv4_only"
	RemoteDNSServer  string `json:"remote_dns_server,omitempty"`
	RemoteDNSPath    string `json:"remote_dns_path,omitempty"`
	UpdateChannel    string `json:"update_channel,omitempty"` // "stable" or "beta"
	LaunchAtLogin    bool   `json:"launch_at_login,omitempty"`
}

// Credentials maps CredentialRef keys to secret plaintext values at compile time.
type Credentials map[string]string

func DefaultLibrary() *Library {
	return &Library{
		SchemaVersion: CurrentSchemaVersion,
		Scenarios: []Scenario{
			{
				ID:          "default",
				Name:        "默认直连",
				Icon:        "globe",
				FinalLineID: LineDirect,
			},
		},
		Settings: Settings{
			ActiveScenarioID: "default",
			IPv6Mode:         "auto",
			RemoteDNSServer:  "1.1.1.1",
			RemoteDNSPath:    "/dns-query",
			UpdateChannel:    "stable",
		},
	}
}

func ParseLibrary(data []byte) (*Library, error) {
	var lib Library
	if err := json.Unmarshal(data, &lib); err != nil {
		return nil, err
	}
	if lib.SchemaVersion == 0 {
		lib.SchemaVersion = CurrentSchemaVersion
	}
	return &lib, nil
}

func BoolPtr(v bool) *bool {
	return &v
}
