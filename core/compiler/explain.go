package compiler

import (
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/kafeifei/xdial/core/model"
	singnet "github.com/sagernet/sing/common/network"
)

// ExplainResult describes which rule, exit line, and DNS perspective apply to a target in a scenario.
type ExplainResult struct {
	Target       string `json:"target"`
	ParsedHost   string `json:"parsed_host,omitempty"`
	ParsedIP     string `json:"parsed_ip,omitempty"`
	ParsedPort   uint16 `json:"parsed_port,omitempty"`
	ScenarioID   string `json:"scenario_id"`
	ScenarioName string `json:"scenario_name"`
	// MatchedRuleIndex is the index of the scenario rule that matched, or -1 when no scenario rule
	// did: first-layer intranet suffixes, the built-in subnet capture / LAN protection, or no match.
	MatchedRuleIndex int    `json:"matched_rule_index"`
	MatchedRuleSetID string `json:"matched_rule_set_id,omitempty"`
	// MatchedRuleSetName is the name of the matched rule set (its ID when it has no name).
	MatchedRuleSetName string `json:"matched_rule_set_name,omitempty"`
	// MatchedReason and DNSPerspective are prose for people: they name lines, groups and rule sets
	// by their names, never by their IDs (the ID fields carry those).
	MatchedReason    string `json:"matched_reason"`
	SelectedLineID   string `json:"selected_line_id"`
	SelectedLineName string `json:"selected_line_name"`
	SelectedLineType string `json:"selected_line_type"`
	// IsFallback is true only when the target certainly ends at the scenario's final exit: nothing
	// matched and no remote rule set stood in the way. It is always emitted, including false.
	IsFallback     bool   `json:"is_fallback"`
	DNSServerTag   string `json:"dns_server_tag"`
	DNSPerspective string `json:"dns_perspective"`
	// CandidateRemoteRuleSets lists the remote rule sets that are ordered before the verdict. Their
	// content is only known to the running engine, so a non-empty list means the verdict is not
	// certain: any of them may match first and send the target to its own exit.
	CandidateRemoteRuleSets []string `json:"candidate_remote_rule_sets,omitempty"`
	// CandidateRemoteRuleSetNames holds the names of CandidateRemoteRuleSets, index for index.
	CandidateRemoteRuleSetNames []string `json:"candidate_remote_rule_set_names,omitempty"`
}

// explainNames names the objects an explanation talks about.
type explainNames struct {
	targets  map[string]string
	ruleSets map[string]string
}

func newExplainNames(lib *model.Library) explainNames {
	n := explainNames{
		targets: map[string]string{
			model.LineDirect: "直连",
			model.LineBlock:  "阻断",
		},
		ruleSets: make(map[string]string, len(lib.RuleSets)),
	}
	for _, ln := range lib.Lines {
		if name := strings.TrimSpace(ln.Name); name != "" {
			n.targets[ln.ID] = name
		}
	}
	for _, grp := range lib.Groups {
		if name := strings.TrimSpace(grp.Name); name != "" {
			n.targets[grp.ID] = name
		}
	}
	for _, rs := range lib.RuleSets {
		if name := strings.TrimSpace(rs.Name); name != "" {
			n.ruleSets[rs.ID] = name
		}
	}
	return n
}

// target names a line, a group or a built-in exit; one without a name is called by its ID.
func (n explainNames) target(id string) string {
	if name, ok := n.targets[id]; ok {
		return name
	}
	return id
}

func (n explainNames) ruleSet(id string) string {
	if name, ok := n.ruleSets[id]; ok {
		return name
	}
	return id
}

// ruleSetLabel is how a rule set appears in prose.
func ruleSetLabel(rs model.RuleSet) string {
	if name := strings.TrimSpace(rs.Name); name != "" {
		return "「" + name + "」"
	}
	return "「" + rs.ID + "」"
}

// Explain simulates the compiled 3-layer DNS and routing rules for target within scenarioID.
func Explain(lib *model.Library, scenarioID string, target string) (*ExplainResult, error) {
	if err := lib.Validate(); err != nil {
		return nil, err
	}
	sc, err := lib.FindScenario(scenarioID)
	if err != nil {
		return nil, err
	}

	parsedHost, parsedAddr, parsedPort, err := parseExplainTarget(target)
	if err != nil {
		return nil, err
	}

	finalLineID := sc.FinalLineID
	if finalLineID == "" {
		finalLineID = model.LineDirect
	}

	lineTypes := map[string]string{
		model.LineDirect: model.LineDirect,
		model.LineBlock:  model.LineBlock,
	}
	for _, ln := range lib.Lines {
		lineTypes[ln.ID] = ln.Type
	}
	for _, grp := range lib.Groups {
		lineTypes[grp.ID] = grp.Mode
	}

	ruleSetMap := make(map[string]model.RuleSet, len(lib.RuleSets))
	for _, rs := range lib.RuleSets {
		ruleSetMap[rs.ID] = rs
	}

	var tsLine, ocLine *model.Line
	for _, ln := range lib.ScenarioReachableLines(sc) {
		lnCopy := ln
		switch ln.Type {
		case model.LineTypeTailscale:
			tsLine = &lnCopy
		case model.LineTypeOpenConnect:
			ocLine = &lnCopy
		}
	}

	names := newExplainNames(lib)

	buildResult := func(ruleIdx int, ruleSetID, reason, lineID string, candidates []string) *ExplainResult {
		dnsTag, dnsPerspective := resolveExplainDNS(sc, ruleSetMap, parsedHost, parsedAddr, lineID, finalLineID, ocLine, tsLine, names)
		res := &ExplainResult{
			Target:                  target,
			ParsedHost:              parsedHost,
			ParsedPort:              parsedPort,
			ScenarioID:              sc.ID,
			ScenarioName:            sc.Name,
			MatchedRuleIndex:        ruleIdx,
			MatchedRuleSetID:        ruleSetID,
			MatchedReason:           reason,
			SelectedLineID:          lineID,
			SelectedLineName:        names.target(lineID),
			SelectedLineType:        lineTypes[lineID],
			DNSServerTag:            dnsTag,
			DNSPerspective:          dnsPerspective,
			CandidateRemoteRuleSets: candidates,
		}
		if ruleSetID != "" {
			res.MatchedRuleSetName = names.ruleSet(ruleSetID)
		}
		for _, id := range candidates {
			res.CandidateRemoteRuleSetNames = append(res.CandidateRemoteRuleSetNames, names.ruleSet(id))
		}
		if parsedAddr.IsValid() {
			res.ParsedIP = parsedAddr.String()
		}
		return res
	}

	// Layer 1: Intranet authoritative names (Tailscale & OpenConnect)
	if parsedHost != "" {
		if tsLine != nil {
			if matchDomainSuffix(parsedHost, ".ts.net") {
				return buildResult(-1, "", "第一层内网权威域名优先（匹配 Tailscale .ts.net）", tsLine.ID, nil), nil
			}
			if tsLine.Tailscale != nil {
				for _, suf := range normalizeDomains(tsLine.Tailscale.Domains) {
					if matchDomainSuffix(parsedHost, suf) {
						return buildResult(-1, "", fmt.Sprintf("第一层内网权威域名优先（匹配 Tailscale 后缀 %s）", suf), tsLine.ID, nil), nil
					}
				}
			}
		}
		if ocLine != nil && ocLine.OpenConnect != nil {
			for _, suf := range normalizeDomains(ocLine.OpenConnect.Domains) {
				if matchDomainSuffix(parsedHost, suf) {
					return buildResult(-1, "", fmt.Sprintf("第一层内网权威域名优先（匹配 OpenConnect 后缀 %s）", suf), ocLine.ID, nil), nil
				}
			}
		}
	}

	// Layer 2: Scenario rules in order
	var candidates []string
	for idx, r := range sc.Rules {
		if !r.IsEnabled() {
			continue
		}
		rs, ok := ruleSetMap[r.RuleSetID]
		if !ok {
			continue
		}
		if rs.Kind == model.RuleSetRemote {
			if !slices.Contains(candidates, rs.ID) {
				candidates = append(candidates, rs.ID)
			}
			continue
		}

		var matched bool
		var reason string
		if r.Invert {
			matched, reason = matchInvertedInlineRule(rs, parsedHost, parsedAddr, parsedPort)
		} else {
			_, matched, reason = matchInlineRuleSet(rs, parsedHost, parsedAddr, parsedPort)
		}
		if matched {
			return buildResult(idx, rs.ID, reason, r.LineID, candidates), nil
		}
	}

	// Post-Layer 2: Endpoint private subnet capture & LAN/localhost direct bypass (aligned with compile.go)
	if parsedAddr.IsValid() {
		if tsLine != nil && isTailscaleSubnetAddr(parsedAddr, tsLine.Tailscale) {
			return buildResult(
				-1,
				"",
				fmt.Sprintf("命中 Tailscale 内网网段自动捕获（%s）", parsedAddr.String()),
				tsLine.ID,
				candidates,
			), nil
		}
		if ocLine != nil && isOpenConnectPrivateAddr(parsedAddr) {
			return buildResult(
				-1,
				"",
				fmt.Sprintf("命中 OpenConnect 企业内网网段候选捕获（%s，以网关实际下发路由为准）", parsedAddr.String()),
				ocLine.ID,
				candidates,
			), nil
		}
	}

	if shouldBypassLANBeforeFinal(finalLineID, tsLine) {
		if parsedHost != "" && isLocalhostOrLocalDomain(parsedHost) {
			return buildResult(
				-1,
				"",
				fmt.Sprintf("命中本地域名直连保护（%s）", parsedHost),
				model.LineDirect,
				candidates,
			), nil
		}
		if parsedAddr.IsValid() && !singnet.IsPublicAddr(parsedAddr) {
			return buildResult(
				-1,
				"",
				fmt.Sprintf("命中局域网/私网地址直连保护（%s）", parsedAddr.String()),
				model.LineDirect,
				candidates,
			), nil
		}
	}

	// Layer 3: nothing that can be decided offline matched. With remote rule sets in the way that is
	// not a verdict: the final exit is only where the target ends up if none of them matches either.
	if len(candidates) > 0 {
		labels := make([]string, len(candidates))
		for i, id := range candidates {
			labels[i] = "「" + names.ruleSet(id) + "」"
		}
		reason := fmt.Sprintf("未命中本地可判定的规则；运行时可能命中远程规则集%s，否则走兜底出口", strings.Join(labels, "、"))
		return buildResult(-1, "", reason, finalLineID, candidates), nil
	}
	res := buildResult(-1, "", "未命中任何规则，走场景兜底出口 final", finalLineID, nil)
	res.IsFallback = true
	return res, nil
}

// matchInvertedInlineRule mirrors the route rule buildScenarioRouteRule emits for an inverted
// scenario rule, so explain and the compiled configuration always agree:
//
//   - pure domain rule-set: `domain_regex ".+" AND NOT rule_set` — only connections that carry a
//     domain are considered; a literal-IP target can never hit the rule.
//   - pure IP rule-set: `NOT domain_regex ".+" AND NOT rule_set` — only connections without a domain
//     are considered; a domain target can never hit the rule.
//   - any other (mixed / port) rule-set: bare `NOT rule_set` — sing-box simply cannot match a
//     condition whose dimension the connection lacks, so every target that satisfies none of the
//     conditions hits the rule, including targets missing those dimensions altogether.
func matchInvertedInlineRule(rs model.RuleSet, host string, addr netip.Addr, port uint16) (bool, string) {
	pureDomain, pureIP := classifySingleDimensionRuleSet(rs, "")
	switch {
	case pureDomain && host == "":
		return false, ""
	case pureIP && host != "":
		return false, ""
	}
	if _, rawMatched, _ := matchInlineRuleSet(rs, host, addr, port); rawMatched {
		return false, ""
	}
	reason := fmt.Sprintf("取反命中规则集%s（未命中其正向条件）", ruleSetLabel(rs))
	if port == 0 && (len(rs.Ports) > 0 || len(rs.PortRanges) > 0) {
		reason = fmt.Sprintf("取反命中规则集%s（未命中其正向条件；目标未指定端口，端口条件按未命中推演）", ruleSetLabel(rs))
	}
	return true, reason
}

func resolveExplainDNS(sc *model.Scenario, ruleSetMap map[string]model.RuleSet, parsedHost string, parsedAddr netip.Addr, routeLineID string, finalLineID string, ocLine, tsLine *model.Line, names explainNames) (string, string) {
	explainDNS := func(lineID string, ocLine, tsLine *model.Line, layer1TS, layer1OC, isIPOnly bool) (string, string) {
		return explainDNSFor(lineID, ocLine, tsLine, layer1TS, layer1OC, isIPOnly, names)
	}
	if parsedHost == "" {
		return explainDNS(routeLineID, ocLine, tsLine, false, false, parsedAddr.IsValid())
	}

	// Layer 1: Intranet authoritative names (Tailscale & OpenConnect)
	if tsLine != nil {
		if matchDomainSuffix(parsedHost, ".ts.net") {
			return explainDNS(tsLine.ID, ocLine, tsLine, true, false, false)
		}
		if tsLine.Tailscale != nil {
			for _, suf := range normalizeDomains(tsLine.Tailscale.Domains) {
				if matchDomainSuffix(parsedHost, suf) {
					return explainDNS(tsLine.ID, ocLine, tsLine, true, false, false)
				}
			}
		}
	}
	if ocLine != nil && ocLine.OpenConnect != nil {
		for _, suf := range normalizeDomains(ocLine.OpenConnect.Domains) {
			if matchDomainSuffix(parsedHost, suf) {
				return explainDNS(ocLine.ID, ocLine, tsLine, false, true, false)
			}
		}
	}

	// Layer 2: Scenario rules eligible for dns.rules (matching buildScenarioDNSRule)
	for _, r := range sc.Rules {
		if !r.IsEnabled() {
			continue
		}
		rs, ok := ruleSetMap[r.RuleSetID]
		if !ok || rs.Kind == model.RuleSetRemote {
			continue
		}
		if !rs.HasDomainConditions() {
			continue
		}
		hasNonDomain := rs.HasIPConditions() || len(rs.Ports) > 0 || len(rs.PortRanges) > 0
		if r.Invert && hasNonDomain {
			continue
		}
		_, domMatched, _ := matchInlineRuleSet(model.RuleSet{
			ID:             rs.ID,
			Domains:        rs.Domains,
			DomainSuffixes: rs.DomainSuffixes,
			DomainKeywords: rs.DomainKeywords,
			DomainRegexes:  rs.DomainRegexes,
		}, parsedHost, netip.Addr{}, 0)
		if r.Invert {
			domMatched = !domMatched
		}
		if domMatched {
			return explainDNS(r.LineID, ocLine, tsLine, false, false, false)
		}
	}

	if shouldBypassLANBeforeFinal(finalLineID, tsLine) && isLocalhostOrLocalDomain(parsedHost) {
		return explainDNS(model.LineDirect, ocLine, tsLine, false, false, false)
	}

	// Layer 3: dns.final fallback
	return explainDNS(finalLineID, ocLine, tsLine, false, false, false)
}

func explainDNSFor(lineID string, ocLine, tsLine *model.Line, layer1TS, layer1OC, isIPOnly bool, names explainNames) (string, string) {
	var tag, perspective string
	switch {
	case lineID == model.LineBlock:
		tag = "reject"
		perspective = "阻断解析（直接拒绝，不发起上游 DNS 查询）"
	case lineID == model.LineDirect:
		tag = "dns-direct"
		perspective = "直连本地 DNS（经物理网络默认接口）"
	case ocLine != nil && lineID == ocLine.ID:
		if layer1OC {
			tag = "dns-oc-" + ocLine.ID
			perspective = fmt.Sprintf("经 OpenConnect 端点「%s」内网 DNS 解析", names.target(ocLine.ID))
		} else {
			tag = "dns-via-" + ocLine.ID
			perspective = fmt.Sprintf("经 OpenConnect 端点「%s」隧道远端 DoH 解析", names.target(ocLine.ID))
		}
	case tsLine != nil && lineID == tsLine.ID:
		if layer1TS {
			tag = "dns-ts-" + tsLine.ID
			perspective = fmt.Sprintf("经 Tailscale 端点「%s」MagicDNS 解析", names.target(tsLine.ID))
		} else {
			tag = "dns-via-" + tsLine.ID
			perspective = fmt.Sprintf("经 Tailscale 端点「%s」隧道远端 DoH 解析", names.target(tsLine.ID))
		}
	default:
		tag = "dns-via-" + lineID
		perspective = fmt.Sprintf("经出口「%s」隧道加密 DoH 解析", names.target(lineID))
	}
	if isIPOnly && lineID != model.LineBlock {
		perspective += "（目标为字面 IP，连接时无需 DNS 解析）"
	}
	return tag, perspective
}

func parseExplainTarget(raw string) (host string, addr netip.Addr, port uint16, err error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", netip.Addr{}, 0, fmt.Errorf("explain 目标不能为空")
	}

	if strings.Contains(s, "://") {
		u, parseErr := url.Parse(s)
		if parseErr != nil || u.Hostname() == "" {
			return "", netip.Addr{}, 0, fmt.Errorf("无法解析目标 URL %q", raw)
		}
		h := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
		if pStr := u.Port(); pStr != "" {
			p64, pErr := strconv.ParseUint(pStr, 10, 16)
			if pErr != nil || p64 == 0 {
				return "", netip.Addr{}, 0, fmt.Errorf("无效端口 %q", pStr)
			}
			port = uint16(p64)
		} else {
			port = defaultSchemePort(u.Scheme)
		}
		if ip, ipErr := netip.ParseAddr(h); ipErr == nil {
			return "", ip, port, nil
		}
		return h, netip.Addr{}, port, nil
	}

	// Bare IP (including IPv6 without brackets)
	if ip, ipErr := netip.ParseAddr(strings.Trim(s, "[]")); ipErr == nil {
		return "", ip, 0, nil
	}

	// host:port or [ipv6]:port
	if h, pStr, splitErr := net.SplitHostPort(s); splitErr == nil {
		p64, pErr := strconv.ParseUint(pStr, 10, 16)
		if pErr != nil || p64 == 0 {
			return "", netip.Addr{}, 0, fmt.Errorf("无效端口 %q", pStr)
		}
		port = uint16(p64)
		h = strings.TrimSuffix(strings.ToLower(strings.Trim(h, "[]")), ".")
		if ip, ipErr := netip.ParseAddr(h); ipErr == nil {
			return "", ip, port, nil
		}
		return h, netip.Addr{}, port, nil
	}

	// Bare domain
	h := strings.TrimSuffix(strings.ToLower(s), ".")
	if h == "" {
		return "", netip.Addr{}, 0, fmt.Errorf("无效目标 %q", raw)
	}
	return h, netip.Addr{}, 0, nil
}

func defaultSchemePort(scheme string) uint16 {
	switch strings.ToLower(scheme) {
	case "https", "wss":
		return 443
	case "http", "ws":
		return 80
	case "ssh":
		return 22
	case "ftp":
		return 21
	default:
		return 0
	}
}

func matchInlineRuleSet(rs model.RuleSet, host string, addr netip.Addr, port uint16) (applicable bool, matched bool, reason string) {
	hasDomain := host != "" && rs.HasDomainConditions()
	hasIP := addr.IsValid() && rs.HasIPConditions()
	hasPort := port > 0 && (len(rs.Ports) > 0 || len(rs.PortRanges) > 0)
	applicable = hasDomain || hasIP || hasPort
	if !applicable {
		return false, false, ""
	}

	if hasDomain {
		for _, d := range normalizeDomains(rs.Domains) {
			if host == d {
				return true, true, fmt.Sprintf("命中规则集%s精确域名 %s", ruleSetLabel(rs), d)
			}
		}
		for _, suf := range normalizeDomains(rs.DomainSuffixes) {
			if matchDomainSuffix(host, suf) {
				return true, true, fmt.Sprintf("命中规则集%s域名后缀 %s", ruleSetLabel(rs), suf)
			}
		}
		for _, kw := range normalizeStrings(rs.DomainKeywords) {
			if strings.Contains(host, kw) {
				return true, true, fmt.Sprintf("命中规则集%s域名关键词 %s", ruleSetLabel(rs), kw)
			}
		}
		for _, expr := range normalizeRawStrings(rs.DomainRegexes) {
			re, err := regexp.Compile(expr)
			if err == nil && re.MatchString(host) {
				return true, true, fmt.Sprintf("命中规则集%s域名正则 %s", ruleSetLabel(rs), expr)
			}
		}
	}

	if hasIP {
		for _, rawCIDR := range normalizeRawStrings(rs.IPCIDRs) {
			if prefix, err := netip.ParsePrefix(rawCIDR); err == nil {
				if prefix.Contains(addr) {
					return true, true, fmt.Sprintf("命中规则集%sIP CIDR %s", ruleSetLabel(rs), rawCIDR)
				}
			} else if ip, ipErr := netip.ParseAddr(rawCIDR); ipErr == nil {
				if ip == addr {
					return true, true, fmt.Sprintf("命中规则集%sIP %s", ruleSetLabel(rs), rawCIDR)
				}
			}
		}
	}

	if hasPort {
		if slices.Contains(rs.Ports, port) {
			return true, true, fmt.Sprintf("命中规则集%s目标端口 %d", ruleSetLabel(rs), port)
		}
		for _, pr := range normalizePortRanges(rs.PortRanges) {
			if matchPortRange(port, pr) {
				return true, true, fmt.Sprintf("命中规则集%s端口范围 %s", ruleSetLabel(rs), pr)
			}
		}
	}

	return true, false, ""
}

func matchDomainSuffix(host string, suffix string) bool {
	if suffix == "" {
		return false
	}
	if strings.HasPrefix(suffix, ".") {
		return strings.HasSuffix(host, suffix)
	}
	return host == suffix || strings.HasSuffix(host, "."+suffix)
}

var (
	tailscaleIPv4Prefix = netip.MustParsePrefix("100.64.0.0/10")
	tailscaleIPv6Prefix = netip.MustParsePrefix("fd7a:115c:a1e0::/48")
	private10Prefix     = netip.MustParsePrefix("10.0.0.0/8")
	private172Prefix    = netip.MustParsePrefix("172.16.0.0/12")
	private192Prefix    = netip.MustParsePrefix("192.168.0.0/16")
	privateULAPrefix    = netip.MustParsePrefix("fc00::/7")
)

func isTailscaleSubnetAddr(addr netip.Addr, ts *model.TailscaleOptions) bool {
	a := addr.Unmap()
	if tailscaleIPv4Prefix.Contains(a) || tailscaleIPv6Prefix.Contains(a) {
		return true
	}
	if ts != nil && ts.AcceptRoutes {
		return private10Prefix.Contains(a) ||
			private172Prefix.Contains(a) ||
			private192Prefix.Contains(a) ||
			privateULAPrefix.Contains(a)
	}
	return false
}

func isOpenConnectPrivateAddr(addr netip.Addr) bool {
	a := addr.Unmap()
	return private10Prefix.Contains(a) ||
		private172Prefix.Contains(a) ||
		private192Prefix.Contains(a) ||
		tailscaleIPv4Prefix.Contains(a) ||
		privateULAPrefix.Contains(a)
}

func isLocalhostOrLocalDomain(host string) bool {
	return host == "localhost" ||
		matchDomainSuffix(host, ".localhost") ||
		matchDomainSuffix(host, ".local")
}

func matchPortRange(port uint16, portRange string) bool {
	parts := strings.SplitN(portRange, ":", 2)
	if len(parts) != 2 {
		return false
	}
	left := strings.TrimSpace(parts[0])
	right := strings.TrimSpace(parts[1])
	if left == "" && right == "" {
		return false
	}
	start := uint64(1)
	end := uint64(65535)
	var err error
	if left != "" {
		start, err = strconv.ParseUint(left, 10, 16)
		if err != nil || start == 0 {
			return false
		}
	}
	if right != "" {
		end, err = strconv.ParseUint(right, 10, 16)
		if err != nil || end == 0 {
			return false
		}
	}
	return start <= end && uint64(port) >= start && uint64(port) <= end
}
