package compiler

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"github.com/kafeifei/xdial/core/model"
)

// CompileOptions controls how a scenario in a model.Library is compiled into a sing-box configuration.
type CompileOptions struct {
	ScenarioID                         string
	Credentials                        model.Credentials
	WorkingDir                         string
	RuleSetCacheDir                    string
	DisableLocalRuleSetMaterialization bool
	EnableTUN                          bool
	TUNStack                           string // 默认 "mixed"
	IncludeLocalPort                   bool
	HostHasGlobalIPv6                  *bool // nil 时在 ipv6_mode="auto" 下自动检测宿主物理网卡是否具备全局公网 IPv6
}

// CompileResult contains the compiled sing-box configuration and closure metadata.
type CompileResult struct {
	ScenarioID         string         `json:"scenario_id"`
	ScenarioName       string         `json:"scenario_name"`
	RuntimeFingerprint string         `json:"runtime_fingerprint"`
	SingBoxJSON        []byte         `json:"-"`
	Config             map[string]any `json:"config"`
	ActiveLines        []string       `json:"active_lines"`
	ActiveGroups       []string       `json:"active_groups"`
	RuleSets           []string       `json:"rule_sets"`
	Warnings           []string       `json:"warnings,omitempty"`
}

// Compile validates lib, resolves the minimal reachable closure for opts.ScenarioID,
// injects credentials, and emits a sing-box v1.14+ configuration with aligned 3-layer DNS and routing rules.
func Compile(lib *model.Library, opts CompileOptions) (*CompileResult, error) {
	if err := lib.Validate(); err != nil {
		return nil, err
	}
	sc, err := lib.FindScenario(opts.ScenarioID)
	if err != nil {
		return nil, err
	}

	finalLineID := sc.FinalLineID
	if finalLineID == "" {
		finalLineID = model.LineDirect
	}

	c := &compilerState{
		lib:                 lib,
		sc:                  sc,
		opts:                opts,
		finalLineID:         finalLineID,
		lineMap:             make(map[string]model.Line, len(lib.Lines)),
		groupMap:            make(map[string]model.LineGroup, len(lib.Groups)),
		ruleSetMap:          make(map[string]model.RuleSet, len(lib.RuleSets)),
		visitedTargets:      make(map[string]bool),
		visitedRuleSets:     make(map[string]bool),
		groupEnabledMembers: make(map[string][]string),
		remoteDNSByLine:     make(map[string]string),
		hostHasGlobalIPv6:   resolveHostGlobalIPv6(opts.HostHasGlobalIPv6),
	}
	for _, ln := range lib.Lines {
		c.lineMap[ln.ID] = ln
	}
	for _, grp := range lib.Groups {
		c.groupMap[grp.ID] = grp
	}
	for _, rs := range lib.RuleSets {
		c.ruleSetMap[rs.ID] = rs
	}

	if err := c.collectClosure(); err != nil {
		return nil, err
	}

	config, err := c.buildConfig()
	if err != nil {
		return nil, err
	}

	compactJSON, err := json.Marshal(config)
	if err != nil {
		return nil, fmt.Errorf("marshal sing-box config: %w", err)
	}

	var prettyBuf bytes.Buffer
	if err := json.Indent(&prettyBuf, compactJSON, "", "  "); err != nil {
		return nil, fmt.Errorf("format sing-box config: %w", err)
	}

	fingerprint, err := computeFingerprintFromJSON(compactJSON)
	if err != nil {
		return nil, err
	}

	return &CompileResult{
		ScenarioID:         sc.ID,
		ScenarioName:       sc.Name,
		RuntimeFingerprint: fingerprint,
		SingBoxJSON:        prettyBuf.Bytes(),
		Config:             config,
		ActiveLines:        c.activeLineIDs,
		ActiveGroups:       c.activeGroupIDs,
		RuleSets:           c.activeRuleSetIDs,
		Warnings:           c.warnings,
	}, nil
}

type compilerState struct {
	lib                 *model.Library
	sc                  *model.Scenario
	opts                CompileOptions
	finalLineID         string
	lineMap             map[string]model.Line
	groupMap            map[string]model.LineGroup
	ruleSetMap          map[string]model.RuleSet
	visitedTargets      map[string]bool
	visitedRuleSets     map[string]bool
	groupEnabledMembers map[string][]string

	activeLines      []model.Line
	activeLineIDs    []string
	activeGroups     []model.LineGroup
	activeGroupIDs   []string
	activeRuleSets   []model.RuleSet
	activeRuleSetIDs []string

	ocLine            *model.Line
	tsLine            *model.Line
	remoteDNSByLine   map[string]string
	warnings          []string
	hostHasGlobalIPv6 bool
}

func (c *compilerState) collectClosure() error {
	for _, r := range c.sc.Rules {
		if !r.IsEnabled() {
			continue
		}
		rs, ok := c.ruleSetMap[r.RuleSetID]
		if !ok {
			return fmt.Errorf("规则集 %q 不存在", r.RuleSetID)
		}
		if !c.visitedRuleSets[rs.ID] {
			c.visitedRuleSets[rs.ID] = true
			c.activeRuleSets = append(c.activeRuleSets, rs)
			c.activeRuleSetIDs = append(c.activeRuleSetIDs, rs.ID)
		}
		if err := c.visitTarget(r.LineID); err != nil {
			return err
		}
		if rs.Kind == model.RuleSetRemote && rs.DownloadDetour != "" {
			if err := c.visitTarget(rs.DownloadDetour); err != nil {
				return err
			}
		}
	}
	return c.visitTarget(c.finalLineID)
}

func (c *compilerState) visitTarget(id string) error {
	if id == "" || id == model.LineDirect || id == model.LineBlock || c.visitedTargets[id] {
		return nil
	}
	c.visitedTargets[id] = true

	if ln, ok := c.lineMap[id]; ok {
		if !ln.IsEnabled() {
			return fmt.Errorf("引用的线路 %q 已停用", id)
		}
		if detour, ok := ln.Extra["detour"].(string); ok && detour != "" {
			if err := c.visitTarget(detour); err != nil {
				return err
			}
		}
		c.activeLines = append(c.activeLines, ln)
		c.activeLineIDs = append(c.activeLineIDs, ln.ID)
		switch ln.Type {
		case model.LineTypeOpenConnect:
			lnCopy := ln
			c.ocLine = &lnCopy
		case model.LineTypeTailscale:
			lnCopy := ln
			c.tsLine = &lnCopy
		}
		return nil
	}

	if grp, ok := c.groupMap[id]; ok {
		rawMembers := c.lib.EffectiveGroupMembers(grp)
		members := make([]string, 0, len(rawMembers))
		for _, m := range rawMembers {
			if ln, isLine := c.lineMap[m]; isLine && !ln.IsEnabled() {
				continue
			}
			members = append(members, m)
		}
		if len(members) == 0 {
			return fmt.Errorf("线路组 %q 成员为空", grp.ID)
		}
		c.groupEnabledMembers[grp.ID] = members
		c.activeGroups = append(c.activeGroups, grp)
		c.activeGroupIDs = append(c.activeGroupIDs, grp.ID)
		for _, m := range members {
			if err := c.visitTarget(m); err != nil {
				return err
			}
		}
		return nil
	}

	return fmt.Errorf("引用的目标 %q 不存在", id)
}

func (c *compilerState) buildConfig() (map[string]any, error) {
	inbounds := c.buildInbounds()
	outbounds, endpoints, err := c.buildOutboundsAndEndpoints()
	if err != nil {
		return nil, err
	}
	dnsConfig, routeConfig, err := c.buildDNSAndRoute()
	if err != nil {
		return nil, err
	}

	cfg := map[string]any{
		"log": map[string]any{
			"level":     "info",
			"timestamp": true,
		},
		"dns":       dnsConfig,
		"inbounds":  inbounds,
		"outbounds": outbounds,
		"route":     routeConfig,
	}
	if len(endpoints) > 0 {
		cfg["endpoints"] = endpoints
	}
	return cfg, nil
}

func (c *compilerState) effectiveIPv6Enabled() bool {
	switch strings.TrimSpace(c.lib.Settings.IPv6Mode) {
	case "ipv4_only":
		return false
	case "", "auto", "prefer_ipv4":
		return c.hostHasGlobalIPv6
	default:
		return c.hostHasGlobalIPv6
	}
}

func (c *compilerState) effectiveDNSStrategy() string {
	switch strings.TrimSpace(c.lib.Settings.IPv6Mode) {
	case "ipv4_only":
		return "ipv4_only"
	case "", "auto", "prefer_ipv4":
		if !c.hostHasGlobalIPv6 {
			return "ipv4_only"
		}
		return "prefer_ipv4"
	default:
		if !c.hostHasGlobalIPv6 {
			return "ipv4_only"
		}
		return "prefer_ipv4"
	}
}

func (c *compilerState) buildInbounds() []map[string]any {
	inbounds := make([]map[string]any, 0, 2)
	if c.opts.EnableTUN {
		stack := c.opts.TUNStack
		if stack == "" {
			stack = "mixed"
		}
		// Use RFC 2544 benchmark block 198.18.0.1/30 (rather than 172.19.0.1/30) so TUN never
		// collides with corporate OpenConnect 172.16.0.0/12 routes, and omit hardcoded MTU 9000
		// so sing-box automatically selects 4064 under Apple NetworkExtension (utun headroom limit).
		addrs := []string{"198.18.0.1/30"}
		if c.effectiveIPv6Enabled() {
			addrs = append(addrs, "fd00::1/126")
		}
		inbounds = append(inbounds, map[string]any{
			"type":         "tun",
			"tag":          "tun-in",
			"address":      addrs,
			"auto_route":   true,
			"strict_route": false,
			"stack":        stack,
		})
	}
	if c.opts.IncludeLocalPort && c.lib.Settings.LocalMixedPort > 0 {
		inbounds = append(inbounds, map[string]any{
			"type":        "mixed",
			"tag":         "mixed-in",
			"listen":      "127.0.0.1",
			"listen_port": c.lib.Settings.LocalMixedPort,
		})
	}
	return inbounds
}

func (c *compilerState) buildOutboundsAndEndpoints() ([]map[string]any, []map[string]any, error) {
	outbounds := []map[string]any{
		{
			"type": model.LineDirect,
			"tag":  model.LineDirect,
		},
	}
	var endpoints []map[string]any

	for _, ln := range c.activeLines {
		if ln.IsEndpoint() {
			ep, err := c.compileEndpoint(ln)
			if err != nil {
				return nil, nil, err
			}
			endpoints = append(endpoints, ep)
			continue
		}
		ob, err := c.compileProxyOutbound(ln)
		if err != nil {
			return nil, nil, err
		}
		outbounds = append(outbounds, ob)
	}

	for _, grp := range c.activeGroups {
		members := c.groupEnabledMembers[grp.ID]
		g := map[string]any{
			"type":      grp.Mode,
			"tag":       grp.ID,
			"outbounds": members,
		}
		switch grp.Mode {
		case model.GroupModeSelector:
			if grp.Selected != "" && slices.Contains(members, grp.Selected) {
				g["default"] = grp.Selected
			}
		case model.GroupModeURLTest:
			if grp.TestURL != "" {
				g["url"] = grp.TestURL
			}
			if grp.Interval != "" {
				g["interval"] = grp.Interval
				if needsIdleTimeout(grp.Interval) {
					// idle_timeout = max(30m, interval): see urlTestIdleTimeoutDefault.
					g["idle_timeout"] = grp.Interval
				}
			}
			if grp.ToleranceMS > 0 {
				g["tolerance"] = grp.ToleranceMS
			}
		}
		outbounds = append(outbounds, g)
	}

	return outbounds, endpoints, nil
}

func (c *compilerState) resolveCredential(ref string, label string) (string, error) {
	if ref == "" {
		return "", nil
	}
	if c.opts.Credentials == nil {
		c.warnings = append(c.warnings, fmt.Sprintf("%s 未注入凭据 %q（Credentials 为空）", label, ref))
		return "", nil
	}
	val := c.opts.Credentials[ref]
	if val == "" {
		return "", fmt.Errorf("%s 缺少凭据 %q", label, ref)
	}
	return val, nil
}

func (c *compilerState) compileProxyOutbound(ln model.Line) (map[string]any, error) {
	out := map[string]any{
		"type":        ln.Type,
		"tag":         ln.ID,
		"server":      stripInvisibleRunes(strings.TrimSpace(ln.Server)),
		"server_port": ln.ServerPort,
	}

	cred, err := c.resolveCredential(ln.CredentialRef, fmt.Sprintf("线路 %s (%s)", ln.ID, ln.Type))
	if err != nil {
		return nil, err
	}

	switch ln.Type {
	case model.LineTypeShadowsocks:
		if method := NormalizeShadowsocksMethod(ln.Method); method != "" {
			out["method"] = method
		}
		if cred != "" {
			out["password"] = cred
		}
		if ln.Plugin != "" {
			out["plugin"] = ln.Plugin
		}
		if ln.PluginOpts != "" {
			out["plugin_opts"] = ln.PluginOpts
		}
		if ln.Network != "" {
			out["network"] = ln.Network
		}
		if ln.UDPOverTCP {
			out["udp_over_tcp"] = true
		}
		if mx := buildMultiplex(ln.Multiplex); mx != nil {
			out["multiplex"] = mx
		}

	case model.LineTypeTrojan:
		if cred != "" {
			out["password"] = cred
		}
		if ln.Network != "" {
			out["network"] = ln.Network
		}
		if tlsCfg := buildTLS(ln.TLS, false); tlsCfg != nil {
			out["tls"] = tlsCfg
		}
		if mx := buildMultiplex(ln.Multiplex); mx != nil {
			out["multiplex"] = mx
		}
		if tr := buildTransport(ln.Transport); tr != nil {
			out["transport"] = tr
		}

	case model.LineTypeVMess:
		uuid := ln.UUID
		if uuid == "" && cred != "" {
			uuid = cred
		}
		if uuid != "" {
			out["uuid"] = uuid
		}
		if ln.Security != "" {
			out["security"] = ln.Security
		}
		if ln.AlterID > 0 {
			out["alter_id"] = ln.AlterID
		}
		if ln.Network != "" {
			out["network"] = ln.Network
		}
		if tlsCfg := buildTLS(ln.TLS, false); tlsCfg != nil {
			out["tls"] = tlsCfg
		}
		if mx := buildMultiplex(ln.Multiplex); mx != nil {
			out["multiplex"] = mx
		}
		if tr := buildTransport(ln.Transport); tr != nil {
			out["transport"] = tr
		}

	case model.LineTypeVLESS:
		uuid := ln.UUID
		if uuid == "" && cred != "" {
			uuid = cred
		}
		if uuid != "" {
			out["uuid"] = uuid
		}
		if ln.Flow != "" {
			out["flow"] = ln.Flow
		}
		if ln.Network != "" {
			out["network"] = ln.Network
		}
		if tlsCfg := buildTLS(ln.TLS, false); tlsCfg != nil {
			out["tls"] = tlsCfg
		}
		if mx := buildMultiplex(ln.Multiplex); mx != nil {
			out["multiplex"] = mx
		}
		if tr := buildTransport(ln.Transport); tr != nil {
			out["transport"] = tr
		}

	case model.LineTypeHysteria2:
		if cred != "" {
			out["password"] = cred
		}
		if ln.UpMbps > 0 {
			out["up_mbps"] = ln.UpMbps
		}
		if ln.DownMbps > 0 {
			out["down_mbps"] = ln.DownMbps
		}
		if ln.Network != "" {
			out["network"] = ln.Network
		}
		if ln.ObfsType != "" {
			obfsPwd, err := c.resolveCredential(ln.ObfsPasswordRef, fmt.Sprintf("线路 %s 混淆", ln.ID))
			if err != nil {
				return nil, err
			}
			obfs := map[string]any{"type": ln.ObfsType}
			if obfsPwd != "" {
				obfs["password"] = obfsPwd
			}
			out["obfs"] = obfs
		}
		if tlsCfg := buildTLS(ln.TLS, true); tlsCfg != nil {
			out["tls"] = tlsCfg
		}

	case model.LineTypeTUIC:
		uuid := ln.UUID
		password := cred
		if uuid == "" && cred != "" {
			uuid = cred
			password = ""
		}
		if uuid != "" {
			out["uuid"] = uuid
		}
		if password != "" {
			out["password"] = password
		}
		if ln.CongestionControl != "" {
			out["congestion_control"] = ln.CongestionControl
		}
		if mode := NormalizeTUICUDPRelayMode(ln.UDPRelayMode); mode != "" {
			out["udp_relay_mode"] = mode
		}
		if ln.ZeroRTTHandshake {
			out["zero_rtt_handshake"] = true
		}
		if ln.UDPOverTCP {
			out["udp_over_stream"] = true
		}
		if ln.Network != "" {
			out["network"] = ln.Network
		}
		if tlsCfg := buildTLS(ln.TLS, true); tlsCfg != nil {
			out["tls"] = tlsCfg
		}

	case model.LineTypeAnyTLS:
		if cred != "" {
			out["password"] = cred
		}
		if tlsCfg := buildTLS(ln.TLS, true); tlsCfg != nil {
			out["tls"] = tlsCfg
		}

	case model.LineTypeSOCKS:
		if ln.TLS != nil && ln.TLS.Enabled {
			c.warnings = append(c.warnings, fmt.Sprintf("线路 %q (socks) 配置了 TLS，但上游 sing-box socks 出站不支持 TLS，已按明文 SOCKS 编译", ln.Name))
		}
		if ln.Username != "" {
			out["username"] = ln.Username
		}
		if cred != "" {
			out["password"] = cred
		}
		if ln.Network != "" {
			out["network"] = ln.Network
		}
		if ln.UDPOverTCP {
			out["udp_over_tcp"] = true
		}

	case model.LineTypeHTTP:
		if ln.Username != "" {
			out["username"] = ln.Username
		}
		if cred != "" {
			out["password"] = cred
		}
		if tlsCfg := buildTLS(ln.TLS, false); tlsCfg != nil {
			out["tls"] = tlsCfg
		}

	case model.LineTypeSSH:
		if ln.Username != "" {
			out["user"] = ln.Username
		}
		if cred != "" {
			if strings.Contains(cred, "-----BEGIN") {
				out["private_key"] = []string{cred}
			} else {
				out["password"] = cred
			}
		}

	default:
		return nil, fmt.Errorf("不支持的代理线路类型 %q", ln.Type)
	}

	mergeExtra(out, ln.Extra)
	stripDirectDetour(out)
	if ln.Type == model.LineTypeAnyTLS {
		delete(out, "tcp_fast_open")
	}
	if c.opts.EnableTUN && runtime.GOOS == "darwin" && out["bind_interface"] == nil && out["detour"] == nil {
		if srv, _ := out["server"].(string); isLoopbackIPServer(srv) {
			out["bind_interface"] = "lo0"
		}
	}
	return out, nil
}

func (c *compilerState) compileEndpoint(ln model.Line) (map[string]any, error) {
	ep := map[string]any{
		"type": ln.Type,
		"tag":  ln.ID,
	}

	switch ln.Type {
	case model.LineTypeOpenConnect:
		oc := ln.OpenConnect
		ep["server"] = formatOpenConnectServer(ln.Server, ln.ServerPort)
		flavor := "anyconnect"
		if oc != nil && oc.Flavor != "" {
			flavor = oc.Flavor
		}
		ep["flavor"] = flavor
		if ln.Username != "" {
			ep["username"] = ln.Username
		}
		password, err := c.resolveCredential(ln.CredentialRef, fmt.Sprintf("OpenConnect 线路 %s", ln.ID))
		if err != nil {
			return nil, err
		}
		if password != "" {
			ep["password"] = password
		}
		if oc != nil {
			if oc.AuthGroup != "" {
				ep["auth_group"] = oc.AuthGroup
			}
			if oc.ReportedOS != "" {
				ep["reported_os"] = oc.ReportedOS
			}
			if oc.UserAgent != "" {
				ep["user_agent"] = oc.UserAgent
			}
			if oc.NoUDP {
				ep["no_udp"] = true
			}
			if oc.DPDInterval != "" {
				ep["dpd_interval"] = oc.DPDInterval
			}
			cookie, err := c.resolveCredential(oc.CookieRef, fmt.Sprintf("OpenConnect Cookie %s", ln.ID))
			if err != nil {
				return nil, err
			}
			if cookie != "" {
				ep["cookie"] = cookie
			}
			totpSecret, err := c.resolveCredential(oc.TOTPCredentialRef, fmt.Sprintf("OpenConnect Token %s", ln.ID))
			if err != nil {
				return nil, err
			}
			if totpSecret != "" || oc.TokenMode != "" {
				mode := oc.TokenMode
				if mode == "" {
					mode = "totp"
				}
				token := map[string]any{"mode": mode}
				if totpSecret != "" {
					token["secret"] = totpSecret
				}
				ep["token"] = token
			}
		}
		if ln.TLS != nil {
			ocTLS := map[string]any{}
			if ln.TLS.Insecure {
				ocTLS["insecure"] = true
			}
			if ln.TLS.ServerName != "" {
				ocTLS["server_name"] = ln.TLS.ServerName
			}
			if ln.TLS.CertificatePEM != "" {
				ocTLS["certificate_authority"] = ln.TLS.CertificatePEM
			}
			if len(ocTLS) > 0 {
				ep["tls"] = ocTLS
			}
		}

	case model.LineTypeTailscale:
		ts := ln.Tailscale
		// Always keep Tailscale state inside the extension/runtime working directory
		// so host paths never violate System Extension or App Extension sandboxes.
		var stateDir string
		if c.opts.WorkingDir != "" {
			stateDir = filepath.Join(c.opts.WorkingDir, "tailscale", ln.ID)
		} else {
			stateDir = filepath.Join("tailscale", ln.ID)
		}
		ep["state_directory"] = stateDir
		if ts != nil {
			if ts.ControlURL != "" {
				ep["control_url"] = ts.ControlURL
			}
			if ts.Hostname != "" {
				ep["hostname"] = ts.Hostname
			}
			if ts.AcceptRoutes {
				ep["accept_routes"] = true
			}
			if ts.ExitNode != "" {
				ep["exit_node"] = ts.ExitNode
			}
			if ts.ExitNodeAllowLAN {
				ep["exit_node_allow_lan_access"] = true
			}
			if ts.Ephemeral {
				ep["ephemeral"] = true
			}
			authKey, err := c.resolveCredential(ts.AuthKeyRef, fmt.Sprintf("Tailscale AuthKey %s", ln.ID))
			if err != nil {
				return nil, err
			}
			if authKey != "" {
				ep["auth_key"] = authKey
			}
		}

	case model.LineTypeWireGuard:
		wg := ln.WireGuard
		if wg == nil {
			return nil, fmt.Errorf("WireGuard 线路 %s 缺少 wireguard 配置", ln.ID)
		}
		ep["address"] = NormalizeWireGuardPrefixes(wg.LocalAddress)
		privKey, err := c.resolveCredential(wg.PrivateKeyRef, fmt.Sprintf("WireGuard 私钥 %s", ln.ID))
		if err != nil {
			return nil, err
		}
		if privKey != "" {
			ep["private_key"] = privKey
		}
		if wg.MTU > 0 {
			ep["mtu"] = wg.MTU
		}
		peers := make([]map[string]any, 0, len(wg.Peers))
		for i, p := range wg.Peers {
			peer := map[string]any{
				"address":    p.Server,
				"port":       p.ServerPort,
				"public_key": p.PublicKey,
			}
			psk, err := c.resolveCredential(p.PreSharedKeyRef, fmt.Sprintf("WireGuard Peer[%d] PSK %s", i, ln.ID))
			if err != nil {
				return nil, err
			}
			if psk != "" {
				peer["pre_shared_key"] = psk
			}
			if len(p.AllowedIPs) > 0 {
				peer["allowed_ips"] = NormalizeWireGuardPrefixes(p.AllowedIPs)
			}
			if len(p.Reserved) > 0 {
				peer["reserved"] = p.Reserved
			}
			if p.PersistentKeepalive > 0 {
				peer["persistent_keepalive_interval"] = p.PersistentKeepalive
			}
			peers = append(peers, peer)
		}
		ep["peers"] = peers

	default:
		return nil, fmt.Errorf("不支持的端点类型 %q", ln.Type)
	}

	mergeExtra(ep, ln.Extra)
	stripDirectDetour(ep)
	if c.opts.EnableTUN && runtime.GOOS == "darwin" && ep["bind_interface"] == nil && ep["detour"] == nil {
		if isEndpointLoopbackServer(ln) {
			ep["bind_interface"] = "lo0"
		}
	}
	return ep, nil
}

func (c *compilerState) buildDNSAndRoute() (map[string]any, map[string]any, error) {
	remoteServer, remotePort, remotePath := normalizeRemoteDoHEndpoint(
		c.lib.Settings.RemoteDNSServer,
		c.lib.Settings.RemoteDNSPath,
	)
	_, addrErr := netip.ParseAddr(remoteServer)
	remoteIsDomain := addrErr != nil

	dnsServers := []map[string]any{
		{
			"type": "local",
			"tag":  "dns-direct",
		},
		{
			"type":        "https",
			"tag":         "dns-bootstrap",
			"server":      "1.1.1.1",
			"server_port": 443,
			"path":        "/dns-query",
		},
	}

	ensureRemoteDNS := func(lineID string) string {
		if tag, exists := c.remoteDNSByLine[lineID]; exists {
			return tag
		}
		tag := "dns-via-" + lineID
		srv := map[string]any{
			"type":        "https",
			"tag":         tag,
			"server":      remoteServer,
			"server_port": int(remotePort),
			"path":        remotePath,
			"detour":      lineID,
		}
		if remoteIsDomain {
			srv["domain_resolver"] = "dns-bootstrap"
		}
		dnsServers = append(dnsServers, srv)
		c.remoteDNSByLine[lineID] = tag
		return tag
	}

	var tsDNSTag string
	if c.tsLine != nil {
		tsDNSTag = "dns-ts-" + c.tsLine.ID
		finalIsTSWithExit := c.finalLineID == c.tsLine.ID &&
			c.tsLine.Tailscale != nil &&
			strings.TrimSpace(c.tsLine.Tailscale.ExitNode) != ""
		dnsServers = append(dnsServers, map[string]any{
			"type":                     "tailscale",
			"tag":                      tsDNSTag,
			"endpoint":                 c.tsLine.ID,
			"accept_search_domain":     true,
			"accept_default_resolvers": finalIsTSWithExit,
		})
	}

	var ocDNSTag string
	if c.ocLine != nil {
		ocDNSTag = "dns-oc-" + c.ocLine.ID
		dnsServers = append(dnsServers, map[string]any{
			"type":                     "openconnect",
			"tag":                      ocDNSTag,
			"endpoint":                 c.ocLine.ID,
			"accept_search_domain":     true,
			"accept_default_resolvers": true,
		})
	}

	dnsRules := make([]map[string]any, 0, 8+len(c.sc.Rules))
	routeRules := make([]map[string]any, 0, 8+len(c.sc.Rules))
	routeRules = append(routeRules,
		map[string]any{"action": "sniff"},
		map[string]any{"protocol": "dns", "action": "hijack-dns"},
	)
	if c.opts.IncludeLocalPort && c.lib.Settings.LocalMixedPort > 0 {
		routeRules = append(routeRules, map[string]any{
			"inbound": []string{"mixed-in"},
			"ip_cidr": []string{"127.0.0.0/8", "::1/128"},
			"port":    []uint16{c.lib.Settings.LocalMixedPort},
			"action":  "reject",
		})
	}

	// Layer 1: Intranet authoritative domain suffixes & server-pushed Split-DNS (Tailscale & OpenConnect)
	if c.tsLine != nil {
		tsSuffixes := []string{".ts.net"}
		var explicitTS []string
		if c.tsLine.Tailscale != nil {
			explicitTS = normalizeDomains(c.tsLine.Tailscale.Domains)
			for _, d := range explicitTS {
				if !slices.Contains(tsSuffixes, d) {
					tsSuffixes = append(tsSuffixes, d)
				}
			}
		}
		dnsRules = append(dnsRules,
			map[string]any{
				"domain_suffix": tsSuffixes,
				"server":        tsDNSTag,
			},
			map[string]any{
				"preferred_by": []string{tsDNSTag},
				"server":       tsDNSTag,
			},
		)
		routeRules = append(routeRules, map[string]any{
			"domain_suffix": tsSuffixes,
			"outbound":      c.tsLine.ID,
		})
	}

	if c.ocLine != nil {
		var explicitOC []string
		if c.ocLine.OpenConnect != nil {
			explicitOC = normalizeDomains(c.ocLine.OpenConnect.Domains)
		}
		if len(explicitOC) > 0 {
			dnsRules = append(dnsRules, map[string]any{
				"domain_suffix": explicitOC,
				"server":        ocDNSTag,
			})
			routeRules = append(routeRules, map[string]any{
				"domain_suffix": explicitOC,
				"outbound":      c.ocLine.ID,
			})
		}
		dnsRules = append(dnsRules, map[string]any{
			"preferred_by": []string{ocDNSTag},
			"server":       ocDNSTag,
		})
	}

	// Layer 2: Scenario rules in deterministic order (same-source DNS & route).
	// Explicit user Scenario bindings always precede automatic endpoint subnet capture.
	for _, r := range c.sc.Rules {
		if !r.IsEnabled() {
			continue
		}
		rs := c.ruleSetMap[r.RuleSetID]

		routeRules = append(routeRules, buildScenarioRouteRule(rs, r, c.opts.RuleSetCacheDir))

		if r.LineID == model.LineBlock {
			if dnsRule, ok := buildScenarioDNSRule(rs, r.Invert, map[string]any{"action": "reject"}, c.opts.RuleSetCacheDir); ok {
				dnsRules = append(dnsRules, dnsRule)
			}
			continue
		}

		var targetDNS string
		switch {
		case r.LineID == model.LineDirect:
			targetDNS = "dns-direct"
		case c.ocLine != nil && r.LineID == c.ocLine.ID:
			// Layer 1 already directs server-pushed SplitDNS/SearchDomains (preferred_by) and
			// explicit oc.Domains to dns-oc-<id>; general domain rules targeting OpenConnect
			// use encrypted DoH detoured over the OpenConnect tunnel so public domains work reliably.
			targetDNS = ensureRemoteDNS(r.LineID)
		case c.tsLine != nil && r.LineID == c.tsLine.ID:
			// Tailscale DNS transport only forwards tailnet routes unless DefaultResolvers are pushed;
			// explicit rules targeting Tailscale fall back to DoH via Tailscale unless matched in Layer 1.
			targetDNS = ensureRemoteDNS(r.LineID)
		default:
			targetDNS = ensureRemoteDNS(r.LineID)
		}
		if dnsRule, ok := buildScenarioDNSRule(rs, r.Invert, map[string]any{"server": targetDNS}, c.opts.RuleSetCacheDir); ok {
			dnsRules = append(dnsRules, dnsRule)
		}
	}

	// Post-Layer 2 endpoint IP route capture: placed AFTER explicit user Scenario rules so
	// user bindings always override implicit endpoint routes, and restricted to Tailnet /
	// enterprise private ranges in split-tunnel scenarios so exit_node or gateway 0.0.0.0/0
	// never hijacks public traffic away from FinalLineID.
	if c.tsLine != nil {
		if c.finalLineID == c.tsLine.ID {
			routeRules = append(routeRules, map[string]any{
				"preferred_by": []string{c.tsLine.ID},
				"outbound":     c.tsLine.ID,
			})
		} else {
			routeRules = append(routeRules, map[string]any{
				"preferred_by": []string{c.tsLine.ID},
				"ip_cidr":      tailscaleSplitTunnelCIDRs(c.tsLine.Tailscale),
				"outbound":     c.tsLine.ID,
			})
		}
	}
	if c.ocLine != nil {
		if c.finalLineID == c.ocLine.ID {
			routeRules = append(routeRules, map[string]any{
				"preferred_by": []string{c.ocLine.ID},
				"outbound":     c.ocLine.ID,
			})
		} else {
			routeRules = append(routeRules, map[string]any{
				"preferred_by": []string{c.ocLine.ID},
				"ip_cidr":      openConnectSplitTunnelCIDRs(),
				"outbound":     c.ocLine.ID,
			})
		}
	}

	if shouldBypassLANBeforeFinal(c.finalLineID, c.tsLine) {
		dnsRules = append(dnsRules, map[string]any{
			"domain":        []string{"localhost"},
			"domain_suffix": []string{".localhost", ".local"},
			"server":        "dns-direct",
		})
		routeRules = append(routeRules,
			map[string]any{
				"domain":        []string{"localhost"},
				"domain_suffix": []string{".localhost", ".local"},
				"outbound":      model.LineDirect,
			},
			map[string]any{
				"ip_is_private": true,
				"outbound":      model.LineDirect,
			},
		)
	}

	// Layer 3: Final exit alignment (zero-leak guarantee)
	var routeFinal string
	var dnsFinal string

	switch {
	case c.finalLineID == model.LineBlock:
		routeFinal = model.LineDirect
		dnsFinal = "dns-direct"
		routeRules = append(routeRules, map[string]any{
			"network": []string{"tcp", "udp", "icmp"},
			"action":  "reject",
		})
		dnsRules = append(dnsRules, map[string]any{
			"action": "reject",
		})
	case c.finalLineID == model.LineDirect:
		routeFinal = model.LineDirect
		dnsFinal = "dns-direct"
	case c.ocLine != nil && c.finalLineID == c.ocLine.ID:
		routeFinal = c.finalLineID
		// Layer 1 already directs server-pushed SplitDNS/SearchDomains and oc.Domains to dns-oc-<id>;
		// general public DNS queries route through encrypted DoH detoured over the OpenConnect endpoint.
		dnsFinal = ensureRemoteDNS(c.finalLineID)
	case c.tsLine != nil && c.finalLineID == c.tsLine.ID:
		routeFinal = c.finalLineID
		// Per sing-box protocol/tailscale/dns_transport.go, Tailscale DNSTransport returns
		// "missing default resolvers" for public domains when the tailnet does not push DefaultResolvers.
		// Layer 1 already directs .ts.net, ts.Domains, and MagicDNS/search domains to dns-ts-<id>;
		// general public DNS queries route through encrypted DoH detoured over the Tailscale endpoint.
		dnsFinal = ensureRemoteDNS(c.finalLineID)
	default:
		routeFinal = c.finalLineID
		dnsFinal = ensureRemoteDNS(c.finalLineID)
	}

	dnsConfig := map[string]any{
		"servers":           dnsServers,
		"rules":             dnsRules,
		"final":             dnsFinal,
		"independent_cache": true,
		"timeout":           "5s",
	}
	if strategy := c.effectiveDNSStrategy(); strategy != "" {
		dnsConfig["strategy"] = strategy
	}

	materializeCacheDir := c.opts.RuleSetCacheDir
	if c.opts.DisableLocalRuleSetMaterialization {
		materializeCacheDir = ""
	}
	compiledRuleSets := make([]map[string]any, 0, len(c.activeRuleSets))
	for _, rs := range c.activeRuleSets {
		compiledRuleSets = append(compiledRuleSets, compileRuleSet(rs, materializeCacheDir))
	}

	routeConfig := map[string]any{
		"default_domain_resolver": map[string]any{
			"server": "dns-direct",
		},
		"rules": routeRules,
		"final": routeFinal,
	}
	if c.opts.EnableTUN {
		routeConfig["auto_detect_interface"] = true
	}
	if len(compiledRuleSets) > 0 {
		routeConfig["rule_set"] = compiledRuleSets
	}

	return dnsConfig, routeConfig, nil
}

func compileRuleSet(rs model.RuleSet, ruleSetCacheDir string) map[string]any {
	if rs.Kind == model.RuleSetRemote {
		if meta, ok := LookupCachedRuleSet(ruleSetCacheDir, rs.URL); ok {
			return map[string]any{
				"type":   "local",
				"tag":    rs.ID,
				"format": meta.Format,
				"path":   meta.FilePath,
			}
		}
		m := map[string]any{
			"type": "remote",
			"tag":  rs.ID,
			"url":  rs.URL,
		}
		if rs.Format != "" {
			m["format"] = rs.Format
		} else if !hasKnownRuleSetExt(rs.URL) {
			m["format"] = "binary"
		}
		if rs.UpdateInterval != "" {
			m["update_interval"] = rs.UpdateInterval
		}
		if rs.DownloadDetour != "" {
			if rs.DownloadDetour == model.LineDirect {
				m["download_detour"] = model.LineDirect
			} else {
				m["http_client"] = map[string]any{
					"detour": rs.DownloadDetour,
				}
			}
		}
		return m
	}

	// Inline rule-set: emit separate headless rules for domain conditions, IP CIDRs, and ports
	// so they compose with OR semantics in sing-box PlainRuleSet.
	var rules []map[string]any

	domainRule := map[string]any{}
	if domains := normalizeDomains(rs.Domains); len(domains) > 0 {
		domainRule["domain"] = domains
	}
	if suffixes := normalizeDomains(rs.DomainSuffixes); len(suffixes) > 0 {
		domainRule["domain_suffix"] = suffixes
	}
	if keywords := normalizeStrings(rs.DomainKeywords); len(keywords) > 0 {
		domainRule["domain_keyword"] = keywords
	}
	if regexes := normalizeRawStrings(rs.DomainRegexes); len(regexes) > 0 {
		domainRule["domain_regex"] = regexes
	}
	if len(domainRule) > 0 {
		rules = append(rules, domainRule)
	}

	if cidrs := normalizeRawStrings(rs.IPCIDRs); len(cidrs) > 0 {
		rules = append(rules, map[string]any{
			"ip_cidr": cidrs,
		})
	}

	portRule := map[string]any{}
	if len(rs.Ports) > 0 {
		portRule["port"] = rs.Ports
	}
	if ranges := normalizePortRanges(rs.PortRanges); len(ranges) > 0 {
		portRule["port_range"] = ranges
	}
	if len(portRule) > 0 {
		rules = append(rules, portRule)
	}

	return map[string]any{
		"type":  "inline",
		"tag":   rs.ID,
		"rules": rules,
	}
}

// defaultRealityUTLSFingerprint is the uTLS fingerprint a REALITY client without one uses. sing-box
// refuses to start a REALITY client without uTLS ("uTLS is required by reality client"), while
// subscriptions and share links often leave the fingerprint out. Xray-core treats an empty
// fingerprint as Chrome (transport/internet/tls/tls.go: GetFingerprint("") returns
// utls.HelloChrome_Auto), and subscription generators such as 3x-ui fill in "chrome" for Mihomo
// REALITY nodes that set none; XDial does the same, so libraries that already hold such nodes work.
const defaultRealityUTLSFingerprint = "chrome"

func buildTLS(t *model.TLSOptions, forceEnabled bool) map[string]any {
	if t == nil && !forceEnabled {
		return nil
	}
	enabled := forceEnabled
	if t != nil && (t.Enabled || (t.Reality != nil && t.Reality.Enabled)) {
		enabled = true
	}
	if !enabled {
		return nil
	}
	m := map[string]any{"enabled": true}
	if t == nil {
		return m
	}
	if t.ServerName != "" {
		m["server_name"] = t.ServerName
	}
	if t.Insecure {
		m["insecure"] = true
	}
	if len(t.ALPN) > 0 {
		m["alpn"] = t.ALPN
	}
	if t.CertificatePEM != "" {
		m["certificate"] = t.CertificatePEM
	}
	fingerprint := strings.TrimSpace(t.UTLSFingerprint)
	if fingerprint == "" && t.Reality != nil && t.Reality.Enabled {
		fingerprint = defaultRealityUTLSFingerprint
	}
	if fingerprint != "" {
		m["utls"] = map[string]any{
			"enabled":     true,
			"fingerprint": fingerprint,
		}
	}
	if t.Reality != nil && t.Reality.Enabled {
		r := map[string]any{"enabled": true}
		if t.Reality.PublicKey != "" {
			r["public_key"] = t.Reality.PublicKey
		}
		if t.Reality.ShortID != "" {
			r["short_id"] = t.Reality.ShortID
		}
		m["reality"] = r
	}
	return m
}

func buildTransport(tr *model.TransportOptions) map[string]any {
	if tr == nil || tr.Type == "" {
		return nil
	}
	m := map[string]any{
		"type": tr.Type,
	}
	switch tr.Type {
	case "ws":
		if tr.Path != "" {
			m["path"] = tr.Path
		}
		headers := cloneHeaders(tr.Headers)
		if len(tr.Host) > 0 {
			if headers == nil {
				headers = map[string]string{}
			}
			if _, ok := headers["Host"]; !ok {
				headers["Host"] = tr.Host[0]
			}
		}
		if len(headers) > 0 {
			m["headers"] = headers
		}
		if tr.MaxEarlyData > 0 {
			m["max_early_data"] = tr.MaxEarlyData
		}
		if tr.EarlyDataHeaderName != "" {
			m["early_data_header_name"] = tr.EarlyDataHeaderName
		}
	case "grpc":
		if tr.ServiceName != "" {
			m["service_name"] = tr.ServiceName
		}
	case "http":
		if len(tr.Host) > 0 {
			m["host"] = tr.Host
		}
		if tr.Path != "" {
			m["path"] = tr.Path
		}
		if len(tr.Headers) > 0 {
			m["headers"] = tr.Headers
		}
	case "httpupgrade":
		if len(tr.Host) > 0 {
			m["host"] = tr.Host[0]
		}
		if tr.Path != "" {
			m["path"] = tr.Path
		}
		if len(tr.Headers) > 0 {
			m["headers"] = tr.Headers
		}
	case "quic":
		// V2RayQUICOptions has no additional fields.
	}
	return m
}

func buildMultiplex(mx *model.MultiplexOptions) map[string]any {
	if mx == nil || !mx.Enabled {
		return nil
	}
	m := map[string]any{"enabled": true}
	if mx.Protocol != "" {
		m["protocol"] = mx.Protocol
	}
	if mx.MaxConnections > 0 {
		m["max_connections"] = mx.MaxConnections
	}
	if mx.Padding {
		m["padding"] = true
	}
	return m
}

func mergeExtra(dst map[string]any, extra map[string]any) {
	for k, v := range extra {
		if k == "type" || k == "tag" {
			continue
		}
		if _, exists := dst[k]; !exists {
			dst[k] = v
		}
	}
}

func stripDirectDetour(dst map[string]any) {
	if detour, ok := dst["detour"].(string); ok {
		trimmed := strings.TrimSpace(detour)
		if trimmed == "" || trimmed == model.LineDirect {
			delete(dst, "detour")
		} else if trimmed != detour {
			dst["detour"] = trimmed
		}
	}
}

func formatOpenConnectServer(server string, port uint16) string {
	server = strings.TrimSpace(server)
	if server == "" || port == 0 || port == 443 {
		return server
	}
	if strings.Contains(server, "://") {
		u, err := url.Parse(server)
		if err == nil && u.Host != "" && u.Port() == "" {
			u.Host = net.JoinHostPort(u.Hostname(), strconv.Itoa(int(port)))
			return u.String()
		}
		return server
	}
	if _, _, err := net.SplitHostPort(server); err == nil {
		return server
	}
	if addr, err := netip.ParseAddr(strings.Trim(server, "[]")); err == nil {
		return net.JoinHostPort(addr.String(), strconv.Itoa(int(port)))
	}
	return net.JoinHostPort(server, strconv.Itoa(int(port)))
}

func hasKnownRuleSetExt(rawURL string) bool {
	u, err := url.Parse(rawURL)
	if err != nil {
		return false
	}
	ext := filepath.Ext(u.Path)
	return ext == ".srs" || ext == ".json"
}

func normalizeDomains(in []string) []string {
	out := make([]string, 0, len(in))
	seen := make(map[string]bool, len(in))
	for _, s := range in {
		s = strings.ToLower(strings.TrimSpace(stripInvisibleRunes(s)))
		s = strings.TrimSuffix(s, ".")
		if s == "" || seen[s] {
			continue
		}
		seen[s] = true
		out = append(out, s)
	}
	return out
}

func normalizeStrings(in []string) []string {
	out := make([]string, 0, len(in))
	seen := make(map[string]bool, len(in))
	for _, s := range in {
		s = strings.ToLower(strings.TrimSpace(stripInvisibleRunes(s)))
		if s == "" || seen[s] {
			continue
		}
		seen[s] = true
		out = append(out, s)
	}
	return out
}

func normalizeRawStrings(in []string) []string {
	out := make([]string, 0, len(in))
	seen := make(map[string]bool, len(in))
	for _, s := range in {
		s = strings.TrimSpace(stripInvisibleRunes(s))
		if s == "" || seen[s] {
			continue
		}
		seen[s] = true
		out = append(out, s)
	}
	return out
}

func stripInvisibleRunes(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Cc, r) || unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, s)
}

func normalizeRemoteDoHEndpoint(rawServer, rawPath string) (server string, port uint16, path string) {
	server = strings.TrimSpace(stripInvisibleRunes(rawServer))
	path = strings.TrimSpace(stripInvisibleRunes(rawPath))
	port = 443

	if strings.Contains(server, "://") {
		if u, err := url.Parse(server); err == nil && u.Hostname() != "" {
			server = u.Hostname()
			if pStr := u.Port(); pStr != "" {
				if p64, pErr := strconv.ParseUint(pStr, 10, 16); pErr == nil && p64 > 0 {
					port = uint16(p64)
				}
			}
			if (path == "" || path == "/dns-query") && u.Path != "" && u.Path != "/" {
				path = u.Path
			}
		}
	} else if h, pStr, err := net.SplitHostPort(server); err == nil && h != "" {
		server = strings.Trim(h, "[]")
		if p64, pErr := strconv.ParseUint(pStr, 10, 16); pErr == nil && p64 > 0 {
			port = uint16(p64)
		}
	} else {
		server = strings.Trim(server, "[]")
	}

	server = strings.TrimSuffix(server, ".")
	if server == "" {
		server = "1.1.1.1"
	}
	if path == "" {
		path = "/dns-query"
	} else if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	return server, port, path
}

func normalizePortRanges(in []string) []string {
	out := make([]string, 0, len(in))
	for _, s := range in {
		s = strings.TrimSpace(s)
		if s == "" {
			continue
		}
		if !strings.Contains(s, ":") && strings.Contains(s, "-") {
			s = strings.Replace(s, "-", ":", 1)
		}
		if parts := strings.SplitN(s, ":", 2); len(parts) == 2 {
			s = strings.TrimSpace(parts[0]) + ":" + strings.TrimSpace(parts[1])
		}
		out = append(out, s)
	}
	return out
}

func cloneHeaders(h map[string]string) map[string]string {
	if len(h) == 0 {
		return nil
	}
	out := make(map[string]string, len(h))
	for k, v := range h {
		out[k] = v
	}
	return out
}

func classifySingleDimensionRuleSet(rs model.RuleSet, cacheDir string) (pureDomain bool, pureIP bool) {
	switch rs.Kind {
	case model.RuleSetInline:
		hasDom := rs.HasDomainConditions()
		hasIP := rs.HasIPConditions()
		hasPort := len(rs.Ports) > 0 || len(rs.PortRanges) > 0
		pureDomain = hasDom && !hasIP && !hasPort
		pureIP = !hasDom && hasIP && !hasPort
	case model.RuleSetRemote:
		if meta, ok := LookupCachedRuleSet(cacheDir, rs.URL); ok {
			pureDomain = meta.HasDomain && !meta.HasIP && !meta.HasOther
			pureIP = !meta.HasDomain && meta.HasIP && !meta.HasOther
		}
	}
	return pureDomain, pureIP
}

func buildScenarioRouteRule(rs model.RuleSet, r model.ScenarioRule, cacheDir string) map[string]any {
	var routeRule map[string]any
	if r.Invert {
		pureDomain, pureIP := classifySingleDimensionRuleSet(rs, cacheDir)
		switch {
		case pureDomain:
			routeRule = map[string]any{
				"type": "logical",
				"mode": "and",
				"rules": []map[string]any{
					{"domain_regex": []string{".+"}},
					{"rule_set": []string{rs.ID}, "invert": true},
				},
			}
		case pureIP:
			routeRule = map[string]any{
				"type": "logical",
				"mode": "and",
				"rules": []map[string]any{
					{"domain_regex": []string{".+"}, "invert": true},
					{"rule_set": []string{rs.ID}, "invert": true},
				},
			}
		default:
			routeRule = map[string]any{
				"rule_set": []string{rs.ID},
				"invert":   true,
			}
		}
	} else {
		routeRule = map[string]any{
			"rule_set": []string{rs.ID},
		}
	}
	if r.LineID == model.LineBlock {
		routeRule["action"] = "reject"
	} else {
		routeRule["outbound"] = r.LineID
	}
	return routeRule
}

// buildScenarioDNSRule emits a domain-only DNS rule corresponding to rs without ever
// referencing ip_cidr sub-rules in dns.rules (which would otherwise force sing-box into
// legacyDNSMode speculative destination-IP DNS resolution across all queries).
func buildScenarioDNSRule(rs model.RuleSet, invert bool, actionFields map[string]any, ruleSetCacheDir string) (map[string]any, bool) {
	var dnsRule map[string]any

	if rs.Kind == model.RuleSetRemote {
		if meta, ok := LookupCachedRuleSet(ruleSetCacheDir, rs.URL); ok {
			if !meta.HasDomain {
				return nil, false
			}
			if !meta.HasIP && !meta.HasOther {
				dnsRule = map[string]any{
					"rule_set": []string{rs.ID},
				}
			} else {
				if invert {
					return nil, false
				}
				dnsRule = map[string]any{
					"rule_set":                      []string{rs.ID},
					"rule_set_ip_cidr_match_source": true,
				}
			}
		} else {
			// Remote rule-sets whose content cannot be statically proven pure-domain must not
			// use invert in dns.rules (inverting only the domain portion of a mixed rule-set
			// would misroute nearly all public DNS queries), and GeoIP/IP remote lists are skipped.
			if invert || isLikelyPureIPRemoteRuleSet(rs) {
				return nil, false
			}
			dnsRule = map[string]any{
				"rule_set":                      []string{rs.ID},
				"rule_set_ip_cidr_match_source": true,
			}
		}
	} else {
		if !rs.HasDomainConditions() {
			return nil, false
		}
		hasNonDomain := rs.HasIPConditions() || len(rs.Ports) > 0 || len(rs.PortRanges) > 0
		if invert && hasNonDomain {
			// !(domain OR ip) == (!domain AND !ip); emitting !domain alone in dns.rules
			// would falsely hijack unrelated domains before IP resolution.
			return nil, false
		}
		if !hasNonDomain {
			dnsRule = map[string]any{
				"rule_set": []string{rs.ID},
			}
		} else {
			dnsRule = map[string]any{}
			if domains := normalizeDomains(rs.Domains); len(domains) > 0 {
				dnsRule["domain"] = domains
			}
			if suffixes := normalizeDomains(rs.DomainSuffixes); len(suffixes) > 0 {
				dnsRule["domain_suffix"] = suffixes
			}
			if keywords := normalizeStrings(rs.DomainKeywords); len(keywords) > 0 {
				dnsRule["domain_keyword"] = keywords
			}
			if regexes := normalizeRawStrings(rs.DomainRegexes); len(regexes) > 0 {
				dnsRule["domain_regex"] = regexes
			}
			if len(dnsRule) == 0 {
				return nil, false
			}
		}
	}

	if invert {
		dnsRule["invert"] = true
	}
	for k, v := range actionFields {
		dnsRule[k] = v
	}
	return dnsRule, true
}

func isLikelyPureIPRemoteRuleSet(rs model.RuleSet) bool {
	for _, candidate := range []string{rs.ID, rs.Name, rs.URL} {
		lower := strings.ToLower(strings.TrimSpace(candidate))
		if lower == "" {
			continue
		}
		for _, marker := range []string{"geoip", "ip-cidr", "ipcidr", "-ip.", "_ip.", "/ip/", "-asn", "_asn"} {
			if strings.Contains(lower, marker) {
				return true
			}
		}
	}
	return false
}

func resolveHostGlobalIPv6(override *bool) bool {
	if override != nil {
		return *override
	}
	return DetectPhysicalGlobalIPv6()
}

// DetectPhysicalGlobalIPv6 returns true iff at least one active physical
// (non-loopback, non-tunnel; cellular pdp_ip* point-to-point allowed) network interface
// holds a global unicast IPv6 address (2000::/3).
func DetectPhysicalGlobalIPv6() bool {
	ifaces, err := net.Interfaces()
	if err != nil {
		return false
	}
	for _, iface := range ifaces {
		if !isEligiblePhysicalIPv6Interface(iface.Name, iface.Flags) {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			var ip net.IP
			switch v := a.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}
			if len(ip) == 0 || ip.To4() != nil {
				continue
			}
			ip16 := ip.To16()
			if ip16 != nil && (ip16[0]&0xe0) == 0x20 {
				return true
			}
		}
	}
	return false
}

func isEligiblePhysicalIPv6Interface(name string, flags net.Flags) bool {
	if strings.TrimSpace(name) == "" {
		return false
	}
	lower := strings.ToLower(name)
	if flags&net.FlagUp == 0 || flags&net.FlagLoopback != 0 {
		return false
	}
	if flags&net.FlagPointToPoint != 0 && !strings.HasPrefix(lower, "pdp_ip") {
		return false
	}
	for _, prefix := range []string{"lo", "utun", "awdl", "llw", "anpi", "gif", "stf", "xhc", "ppp", "ipsec"} {
		if strings.HasPrefix(lower, prefix) {
			return false
		}
	}
	return true
}

func isLoopbackIPServer(raw string) bool {
	s := strings.TrimSpace(stripInvisibleRunes(raw))
	if s == "" {
		return false
	}
	host := s
	if strings.Contains(s, "://") {
		if u, err := url.Parse(s); err == nil && u.Hostname() != "" {
			host = u.Hostname()
		}
	} else if h, _, err := net.SplitHostPort(s); err == nil {
		host = h
	}
	host = strings.Trim(host, "[]")
	ip, err := netip.ParseAddr(host)
	return err == nil && ip.Unmap().IsLoopback()
}

func isEndpointLoopbackServer(ln model.Line) bool {
	switch ln.Type {
	case model.LineTypeOpenConnect:
		return isLoopbackIPServer(ln.Server)
	case model.LineTypeTailscale:
		if ln.Tailscale != nil && isLoopbackIPServer(ln.Tailscale.ControlURL) {
			return true
		}
		return isLoopbackIPServer(ln.Server)
	case model.LineTypeWireGuard:
		if ln.WireGuard != nil && len(ln.WireGuard.Peers) > 0 {
			for _, p := range ln.WireGuard.Peers {
				if !isLoopbackIPServer(p.Server) {
					return false
				}
			}
			return true
		}
		return isLoopbackIPServer(ln.Server)
	default:
		return false
	}
}

func openConnectSplitTunnelCIDRs() []string {
	return []string{
		"10.0.0.0/8",
		"172.16.0.0/12",
		"192.168.0.0/16",
		"100.64.0.0/10",
		"fc00::/7",
	}
}

func tailscaleSplitTunnelCIDRs(ts *model.TailscaleOptions) []string {
	if ts != nil && ts.AcceptRoutes {
		return []string{
			"100.64.0.0/10",
			"fd7a:115c:a1e0::/48",
			"10.0.0.0/8",
			"172.16.0.0/12",
			"192.168.0.0/16",
			"fc00::/7",
		}
	}
	return []string{
		"100.64.0.0/10",
		"fd7a:115c:a1e0::/48",
	}
}

func shouldBypassLANBeforeFinal(finalLineID string, tsLine *model.Line) bool {
	if finalLineID == model.LineDirect || finalLineID == model.LineBlock {
		return false
	}
	if tsLine != nil &&
		finalLineID == tsLine.ID &&
		tsLine.Tailscale != nil &&
		strings.TrimSpace(tsLine.Tailscale.ExitNode) != "" &&
		!tsLine.Tailscale.ExitNodeAllowLAN {
		return false
	}
	return true
}
