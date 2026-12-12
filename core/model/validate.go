package model

import (
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

type ValidationIssue struct {
	Path    string `json:"path"`
	Message string `json:"message"`
}

func (v ValidationIssue) Error() string {
	return fmt.Sprintf("%s: %s", v.Path, v.Message)
}

type ValidationError struct {
	Issues []ValidationIssue `json:"issues"`
}

func (e *ValidationError) Error() string {
	if len(e.Issues) == 0 {
		return "validation failed"
	}
	parts := make([]string, 0, len(e.Issues))
	for _, it := range e.Issues {
		parts = append(parts, it.Error())
	}
	return strings.Join(parts, "; ")
}

var validIDPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)

func isBuiltInTargetID(id string) bool {
	return id == LineDirect || id == LineBlock
}

// IsReservedTargetID reports whether id is a built-in routing target or internal sing-box tag.
func IsReservedTargetID(id string) bool {
	switch id {
	case LineDirect, LineBlock, "tun-in", "mixed-in", "dns-direct", "dns-bootstrap":
		return true
	default:
		return false
	}
}

// IsValidPortRange reports whether raw is a valid sing-box port range ("start:end", ":end", "start:", or "start-end").
func IsValidPortRange(raw string) bool {
	s := strings.TrimSpace(raw)
	if s == "" {
		return false
	}
	if !strings.Contains(s, ":") && strings.Contains(s, "-") {
		s = strings.Replace(s, "-", ":", 1)
	}
	parts := strings.Split(s, ":")
	if len(parts) != 2 || (parts[0] == "" && parts[1] == "") {
		return false
	}
	start := uint64(1)
	end := uint64(65535)
	var err error
	if parts[0] != "" {
		start, err = strconv.ParseUint(strings.TrimSpace(parts[0]), 10, 16)
		if err != nil || start == 0 {
			return false
		}
	}
	if parts[1] != "" {
		end, err = strconv.ParseUint(strings.TrimSpace(parts[1]), 10, 16)
		if err != nil || end == 0 {
			return false
		}
	}
	return start <= end
}

// Validate checks schema version, identifier uniqueness, group cycles, rule-set validity,
// and per-scenario endpoint cardinality constraints.
func (lib *Library) Validate() error {
	var issues []ValidationIssue
	add := func(path, msg string) {
		issues = append(issues, ValidationIssue{Path: path, Message: msg})
	}

	if lib == nil {
		return &ValidationError{Issues: []ValidationIssue{{Path: "$", Message: "配置为空"}}}
	}
	if lib.SchemaVersion != 0 && lib.SchemaVersion != CurrentSchemaVersion {
		add("schema_version", fmt.Sprintf("不支持的配置版本 %d（当前支持 %d）", lib.SchemaVersion, CurrentSchemaVersion))
	}

	sourceIDs := map[string]bool{}
	for i, src := range lib.Sources {
		p := fmt.Sprintf("sources[%d]", i)
		if !validIDPattern.MatchString(src.ID) {
			add(p+".id", "无效的来源 ID")
		} else if sourceIDs[src.ID] {
			add(p+".id", fmt.Sprintf("重复的来源 ID %q", src.ID))
		} else {
			sourceIDs[src.ID] = true
		}
		if strings.TrimSpace(src.Name) == "" {
			add(p+".name", "来源名称不能为空")
		}
		switch src.Kind {
		case "", SourceManual, SourceSubscription, SourceImported, SourceSeed:
		default:
			add(p+".kind", fmt.Sprintf("未知来源类型 %q", src.Kind))
		}
	}

	lineByID := map[string]Line{}
	targetIDs := map[string]string{
		LineDirect: "builtin",
		LineBlock:  "builtin",
	}

	for i, ln := range lib.Lines {
		p := fmt.Sprintf("lines[%d]", i)
		if IsReservedTargetID(ln.ID) {
			add(p+".id", fmt.Sprintf("%q 是系统保留 ID", ln.ID))
			continue
		}
		if !validIDPattern.MatchString(ln.ID) {
			add(p+".id", fmt.Sprintf("无效的线路 ID %q", ln.ID))
			continue
		}
		if _, dup := targetIDs[ln.ID]; dup {
			add(p+".id", fmt.Sprintf("重复的线路 ID %q", ln.ID))
			continue
		}
		if strings.TrimSpace(ln.Name) == "" {
			add(p+".name", "线路名称不能为空")
		}
		if ln.SourceID != "" && !sourceIDs[ln.SourceID] {
			add(p+".source_id", fmt.Sprintf("引用了不存在的来源 %q", ln.SourceID))
		}
		validateLineFields(ln, p, add)
		validateLineMixedPortLoop(ln, lib.Settings.LocalMixedPort, p, add)
		targetIDs[ln.ID] = "line"
		lineByID[ln.ID] = ln
	}

	groupByID := map[string]LineGroup{}
	for i, grp := range lib.Groups {
		p := fmt.Sprintf("groups[%d]", i)
		if IsReservedTargetID(grp.ID) {
			add(p+".id", fmt.Sprintf("%q 是系统保留 ID", grp.ID))
			continue
		}
		if !validIDPattern.MatchString(grp.ID) {
			add(p+".id", fmt.Sprintf("无效的线路组 ID %q", grp.ID))
			continue
		}
		if _, dup := targetIDs[grp.ID]; dup {
			add(p+".id", fmt.Sprintf("线路组 ID %q 与已有线路或组重名", grp.ID))
			continue
		}
		if strings.TrimSpace(grp.Name) == "" {
			add(p+".name", "线路组名称不能为空")
		}
		switch grp.Mode {
		case GroupModeSelector, GroupModeURLTest:
		default:
			add(p+".mode", fmt.Sprintf("不支持的线路组模式 %q（仅支持 selector 手动选择、urltest 自动测速）", grp.Mode))
		}
		if grp.FollowSourceID != "" && !sourceIDs[grp.FollowSourceID] {
			add(p+".follow_source_id", fmt.Sprintf("引用了不存在的来源 %q", grp.FollowSourceID))
		}
		targetIDs[grp.ID] = "group"
		groupByID[grp.ID] = grp
	}

	// Validate line extra.detour targets now that all line and group IDs are registered. The path
	// already says it is the front proxy (the app shows "线路「X」的前置代理："), so the messages
	// do not repeat it in front; they keep "不存在" for the reconnect logic and the app's ID removal.
	// The remedy only asks for what the apps share: the iPhone can remove a front proxy but not pick
	// another one.
	for i, ln := range lib.Lines {
		if rawDetour, hasDetour := ln.Extra["detour"]; hasDetour && rawDetour != nil {
			p := fmt.Sprintf("lines[%d].extra.detour", i)
			detour, ok := rawDetour.(string)
			if !ok {
				add(p, "必须是线路或线路组的 ID")
				continue
			}
			detour = strings.TrimSpace(detour)
			if detour == "" {
				continue
			}
			if detour == LineBlock {
				add(p, "不能是「阻断」，请去掉前置代理")
			} else if _, exists := targetIDs[detour]; !exists {
				add(p, fmt.Sprintf("引用的线路或线路组 %q 不存在，请去掉前置代理", detour))
			}
		}
	}

	// Pre-index enabled lines by SourceID and precompute effective members per group.
	enabledBySource := lib.indexEnabledLinesBySource()
	effectiveMembersByGroup := make(map[string][]string, len(lib.Groups))
	for _, grp := range lib.Groups {
		effectiveMembersByGroup[grp.ID] = effectiveGroupMembersWithSourceIndex(grp, enabledBySource)
	}

	// Validate group members and check cycles
	for i, grp := range lib.Groups {
		p := fmt.Sprintf("groups[%d]", i)
		resolved := effectiveMembersByGroup[grp.ID]
		seenMember := map[string]bool{}
		for j, m := range resolved {
			mp := fmt.Sprintf("%s.members[%d]", p, j)
			if seenMember[m] {
				continue
			}
			seenMember[m] = true
			kind, ok := targetIDs[m]
			if !ok {
				add(mp, fmt.Sprintf("引用了不存在的成员 %q", m))
				continue
			}
			if m == LineBlock {
				add(mp, "线路组不能包含「阻断」")
			}
			if grp.Mode == GroupModeURLTest {
				if m == LineDirect {
					add(mp, "自动测速组不能包含「直连」")
				}
				if kind == "line" && (lineByID[m].Type == LineTypeOpenConnect || lineByID[m].Type == LineTypeTailscale) {
					add(mp, fmt.Sprintf("自动测速组不能包含端点线路 %q (%s)", m, lineByID[m].Type))
				}
			}
		}
		if grp.Selected != "" && len(resolved) > 0 {
			found := false
			for _, m := range resolved {
				if m == grp.Selected {
					found = true
					break
				}
			}
			if !found {
				add(p+".selected", fmt.Sprintf("默认选中项 %q 不在成员列表中", grp.Selected))
			}
		}
	}

	// Unified cycle detection across groups and line extra.detour chains.
	// The cycle is reported by name ("「A」→「B」→「A」"), as people read it; an object without a
	// name shows its ID.
	cycleLabel := func(id string) string {
		name := ""
		if grp, isGrp := groupByID[id]; isGrp {
			name = grp.Name
		} else if ln, isLine := lineByID[id]; isLine {
			name = ln.Name
		}
		if name = strings.TrimSpace(name); name == "" {
			name = id
		}
		return "「" + name + "」"
	}
	visiting := map[string]int{} // 0=unvisited, 1=visiting, 2=done
	var dfsTarget func(id string, stack []string) bool
	dfsTarget = func(id string, stack []string) bool {
		if id == "" || isBuiltInTargetID(id) {
			return false
		}
		if visiting[id] == 1 {
			chain := make([]string, 0, len(stack)+1)
			for _, s := range stack {
				chain = append(chain, cycleLabel(s))
			}
			chain = append(chain, cycleLabel(id))
			add("groups", "线路或线路组存在循环引用："+strings.Join(chain, "→"))
			return true
		}
		if visiting[id] == 2 {
			return false
		}
		visiting[id] = 1
		if grp, isGrp := groupByID[id]; isGrp {
			for _, m := range effectiveMembersByGroup[grp.ID] {
				if dfsTarget(m, append(stack, id)) {
					return true
				}
			}
		} else if ln, isLine := lineByID[id]; isLine {
			if detour, ok := ln.Extra["detour"].(string); ok {
				if d := strings.TrimSpace(detour); d != "" {
					if dfsTarget(d, append(stack, id)) {
						return true
					}
				}
			}
		}
		visiting[id] = 2
		return false
	}
	for _, grp := range lib.Groups {
		if visiting[grp.ID] == 0 {
			dfsTarget(grp.ID, nil)
		}
	}
	for _, ln := range lib.Lines {
		if visiting[ln.ID] == 0 {
			dfsTarget(ln.ID, nil)
		}
	}

	ruleSetIDs := map[string]RuleSet{}
	for i, rs := range lib.RuleSets {
		p := fmt.Sprintf("rule_sets[%d]", i)
		if !validIDPattern.MatchString(rs.ID) {
			add(p+".id", fmt.Sprintf("无效的规则集 ID %q", rs.ID))
			continue
		}
		if _, dup := ruleSetIDs[rs.ID]; dup {
			add(p+".id", fmt.Sprintf("重复的规则集 ID %q", rs.ID))
			continue
		}
		if strings.TrimSpace(rs.Name) == "" {
			add(p+".name", "规则集名称不能为空")
		}
		if rs.SourceID != "" && !sourceIDs[rs.SourceID] {
			add(p+".source_id", fmt.Sprintf("引用了不存在的来源 %q", rs.SourceID))
		}
		switch rs.Kind {
		case RuleSetInline:
			if !rs.HasDomainConditions() && !rs.HasIPConditions() && len(rs.Ports) == 0 && len(rs.PortRanges) == 0 {
				add(p, "内联规则集至少需要一项匹配条件")
			}
			for j, cidr := range rs.IPCIDRs {
				if _, err := netip.ParsePrefix(cidr); err != nil {
					if _, addrErr := netip.ParseAddr(cidr); addrErr != nil {
						add(fmt.Sprintf("%s.ip_cidrs[%d]", p, j), fmt.Sprintf("无效的 CIDR 或 IP %q", cidr))
					}
				}
			}
			for j, re := range rs.DomainRegexes {
				if _, err := regexp.Compile(re); err != nil {
					add(fmt.Sprintf("%s.domain_regexes[%d]", p, j), fmt.Sprintf("无效的正则表达式 %q: %v", re, err))
				}
			}
			for j, port := range rs.Ports {
				if port == 0 {
					add(fmt.Sprintf("%s.ports[%d]", p, j), "端口号不能为 0")
				}
			}
			for j, pr := range rs.PortRanges {
				if !IsValidPortRange(pr) {
					add(fmt.Sprintf("%s.port_ranges[%d]", p, j), fmt.Sprintf("无效的端口范围 %q（格式应为 start:end）", pr))
				}
			}
		case RuleSetRemote:
			u, err := url.Parse(rs.URL)
			if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" {
				add(p+".url", fmt.Sprintf("无效的远程规则集地址 %q", rs.URL))
			}
			switch rs.Format {
			case "", "binary", "source":
			default:
				add(p+".format", fmt.Sprintf("不支持的远程规则集格式 %q", rs.Format))
			}
			if rs.DownloadDetour != "" && rs.DownloadDetour != LineDirect {
				if _, ok := targetIDs[rs.DownloadDetour]; !ok || rs.DownloadDetour == LineBlock {
					add(p+".download_detour", fmt.Sprintf("无效的下载出口 %q", rs.DownloadDetour))
				}
			}
		default:
			add(p+".kind", fmt.Sprintf("不支持的规则集类型 %q（仅支持 inline / remote）", rs.Kind))
		}
		ruleSetIDs[rs.ID] = rs
	}

	if len(lib.Scenarios) == 0 {
		add("scenarios", "至少需要定义一个场景")
	}

	groupEnabledCache := map[string]bool{}
	var groupHasEnabledMember func(grpID string, visiting map[string]bool) (bool, bool)
	groupHasEnabledMember = func(grpID string, visiting map[string]bool) (bool, bool) {
		if cached, ok := groupEnabledCache[grpID]; ok {
			return cached, false
		}
		if visiting[grpID] {
			return false, true
		}
		if _, ok := groupByID[grpID]; !ok {
			groupEnabledCache[grpID] = false
			return false, false
		}
		visiting[grpID] = true
		defer delete(visiting, grpID)

		hitCycle := false
		for _, m := range effectiveMembersByGroup[grpID] {
			if m == LineDirect {
				groupEnabledCache[grpID] = true
				return true, false
			}
			if ln, isLine := lineByID[m]; isLine {
				if ln.IsEnabled() {
					groupEnabledCache[grpID] = true
					return true, false
				}
				continue
			}
			if _, isGrp := groupByID[m]; isGrp {
				ok, cyc := groupHasEnabledMember(m, visiting)
				if ok {
					groupEnabledCache[grpID] = true
					return true, false
				}
				if cyc {
					hitCycle = true
				}
			}
		}
		if !hitCycle {
			groupEnabledCache[grpID] = false
		}
		return false, hitCycle
	}

	scenarioIDs := map[string]bool{}
	for i, sc := range lib.Scenarios {
		p := fmt.Sprintf("scenarios[%d]", i)
		if !validIDPattern.MatchString(sc.ID) {
			add(p+".id", fmt.Sprintf("无效的场景 ID %q", sc.ID))
		} else if scenarioIDs[sc.ID] {
			add(p+".id", fmt.Sprintf("重复的场景 ID %q", sc.ID))
		} else {
			scenarioIDs[sc.ID] = true
		}
		if strings.TrimSpace(sc.Name) == "" {
			add(p+".name", "场景名称不能为空")
		}
		finalID := sc.FinalLineID
		if finalID == "" {
			finalID = LineDirect
		}
		if _, ok := targetIDs[finalID]; !ok {
			add(p+".final_line_id", fmt.Sprintf("兜底出口 %q 不存在", finalID))
		} else if ln, isLine := lineByID[finalID]; isLine && !ln.IsEnabled() {
			add(p+".final_line_id", fmt.Sprintf("兜底出口线路 %q 已停用", finalID))
		}

		for j, r := range sc.Rules {
			rp := fmt.Sprintf("%s.rules[%d]", p, j)
			if _, ok := ruleSetIDs[r.RuleSetID]; !ok {
				add(rp+".rule_set_id", fmt.Sprintf("规则集 %q 不存在", r.RuleSetID))
			}
			if _, ok := targetIDs[r.LineID]; !ok {
				add(rp+".line_id", fmt.Sprintf("出口 %q 不存在", r.LineID))
			} else if r.IsEnabled() {
				if ln, isLine := lineByID[r.LineID]; isLine && !ln.IsEnabled() {
					add(rp+".line_id", fmt.Sprintf("启用规则引用的出口线路 %q 已停用", r.LineID))
				}
			}
		}

		// Check single-instance endpoint constraint per scenario closure
		closureLines := lib.ScenarioReachableLines(&sc)
		ocCount, tsCount := 0, 0
		for _, ln := range closureLines {
			switch ln.Type {
			case LineTypeOpenConnect:
				ocCount++
			case LineTypeTailscale:
				tsCount++
			}
		}
		if ocCount > 1 {
			add(p, fmt.Sprintf("单个场景最多只能使用 1 条 OpenConnect/AnyConnect 线路（当前引用了 %d 条）", ocCount))
		}
		if tsCount > 1 {
			add(p, fmt.Sprintf("单个场景最多只能使用 1 条 Tailscale 线路（当前引用了 %d 条）", tsCount))
		}

		// Verify every LineGroup and extra/download detour reachable from this scenario is enabled & non-empty
		visitedTargets := map[string]bool{}
		var reachableGroupIDs []string
		var visitForGroups func(id string, contextPath string)
		visitForGroups = func(id string, contextPath string) {
			if id == "" || isBuiltInTargetID(id) || visitedTargets[id] {
				return
			}
			visitedTargets[id] = true
			if ln, ok := lineByID[id]; ok {
				if !ln.IsEnabled() {
					if contextPath != "" {
						add(contextPath, fmt.Sprintf("引用的前置代理或下载出口线路 %q 已停用", id))
					}
					return
				}
				if detour, ok := ln.Extra["detour"].(string); ok {
					if d := strings.TrimSpace(detour); d != "" {
						visitForGroups(d, p)
					}
				}
				return
			}
			if _, ok := groupByID[id]; ok {
				reachableGroupIDs = append(reachableGroupIDs, id)
				for _, m := range effectiveMembersByGroup[id] {
					if ln, isLine := lineByID[m]; isLine && !ln.IsEnabled() {
						continue
					}
					visitForGroups(m, "")
				}
			}
		}
		for j, r := range sc.Rules {
			if !r.IsEnabled() {
				continue
			}
			visitForGroups(r.LineID, "")
			if rs, ok := ruleSetIDs[r.RuleSetID]; ok && rs.Kind == RuleSetRemote && rs.DownloadDetour != "" {
				visitForGroups(rs.DownloadDetour, fmt.Sprintf("%s.rules[%d].download_detour", p, j))
			}
		}
		visitForGroups(finalID, "")
		for _, grpID := range reachableGroupIDs {
			if ok, _ := groupHasEnabledMember(grpID, map[string]bool{}); !ok {
				add(p, fmt.Sprintf("场景 %q 引用的线路组 %q 没有可用启用成员", sc.ID, grpID))
			}
		}
	}

	if lib.Settings.ActiveScenarioID != "" && len(scenarioIDs) > 0 && !scenarioIDs[lib.Settings.ActiveScenarioID] {
		add("settings.active_scenario_id", fmt.Sprintf("当前活动场景 %q 不存在", lib.Settings.ActiveScenarioID))
	}
	switch strings.TrimSpace(lib.Settings.IPv6Mode) {
	case "", "auto", "prefer_ipv4", "ipv4_only":
	default:
		add("settings.ipv6_mode", fmt.Sprintf("不支持的 IPv6 策略 %q（仅支持 auto / prefer_ipv4 / ipv4_only）", lib.Settings.IPv6Mode))
	}
	switch strings.TrimSpace(lib.Settings.UpdateChannel) {
	case "", "stable", "beta":
	default:
		add("settings.update_channel", fmt.Sprintf("不支持的更新通道 %q（仅支持 stable / beta）", lib.Settings.UpdateChannel))
	}

	if len(issues) > 0 {
		return &ValidationError{Issues: issues}
	}
	return nil
}

func validateLineFields(ln Line, path string, add func(string, string)) {
	switch ln.Type {
	case LineTypeShadowsocks, LineTypeTrojan, LineTypeVMess, LineTypeVLESS,
		LineTypeHysteria2, LineTypeTUIC, LineTypeAnyTLS, LineTypeSOCKS, LineTypeHTTP, LineTypeSSH:
		if strings.TrimSpace(ln.Server) == "" {
			add(path+".server", "代理服务器地址不能为空")
		}
		if ln.ServerPort == 0 {
			add(path+".server_port", "代理服务器端口不能为 0")
		}
		if (ln.Type == LineTypeVMess || ln.Type == LineTypeVLESS || ln.Type == LineTypeTUIC) && strings.TrimSpace(ln.UUID) == "" && ln.CredentialRef == "" {
			add(path+".uuid", fmt.Sprintf("%s 线路需要填写 uuid 或 credential_ref", ln.Type))
		}
		if ln.Type == LineTypeAnyTLS {
			if tfo, ok := ln.Extra["tcp_fast_open"].(bool); ok && tfo {
				add(path+".extra.tcp_fast_open", "AnyTLS 线路不支持 TCP 快速打开（TFO）")
			}
		}
	case LineTypeOpenConnect:
		if strings.TrimSpace(ln.Server) == "" {
			add(path+".server", "OpenConnect/AnyConnect 服务器地址不能为空")
		}
	case LineTypeTailscale:
		// Tailscale can use default controlplane.tailscale.com and interactive login
	case LineTypeWireGuard:
		if ln.WireGuard == nil || len(ln.WireGuard.LocalAddress) == 0 || len(ln.WireGuard.Peers) == 0 {
			add(path+".wireguard", "WireGuard 线路需要配置 local_address 与至少一个 peer")
			break
		}
		for j, addr := range ln.WireGuard.LocalAddress {
			if _, err := netip.ParsePrefix(strings.TrimSpace(addr)); err != nil {
				if _, ipErr := netip.ParseAddr(strings.TrimSpace(addr)); ipErr != nil {
					add(fmt.Sprintf("%s.wireguard.local_address[%d]", path, j), fmt.Sprintf("无效的本机地址 %q", addr))
				}
			}
		}
		for j, peer := range ln.WireGuard.Peers {
			pp := fmt.Sprintf("%s.wireguard.peers[%d]", path, j)
			if strings.TrimSpace(peer.Server) == "" {
				add(pp+".server", "WireGuard Peer 服务器地址不能为空")
			}
			if peer.ServerPort == 0 {
				add(pp+".server_port", "WireGuard Peer 端口不能为 0")
			}
			if strings.TrimSpace(peer.PublicKey) == "" {
				add(pp+".public_key", "WireGuard Peer 公钥不能为空")
			}
			for k, allowed := range peer.AllowedIPs {
				if _, err := netip.ParsePrefix(strings.TrimSpace(allowed)); err != nil {
					if _, ipErr := netip.ParseAddr(strings.TrimSpace(allowed)); ipErr != nil {
						add(fmt.Sprintf("%s.allowed_ips[%d]", pp, k), fmt.Sprintf("无效的 allowed_ips 条目 %q", allowed))
					}
				}
			}
		}
	default:
		add(path+".type", fmt.Sprintf("不支持的线路类型 %q", ln.Type))
	}
}

func validateLineMixedPortLoop(ln Line, localMixedPort uint16, path string, add func(string, string)) {
	if localMixedPort == 0 {
		return
	}
	switch ln.Type {
	case LineTypeWireGuard:
		if ln.WireGuard == nil {
			return
		}
		for j, peer := range ln.WireGuard.Peers {
			if peer.ServerPort == localMixedPort && isLoopbackOrLocalhostServer(peer.Server) {
				add(
					fmt.Sprintf("%s.wireguard.peers[%d].server_port", path, j),
					fmt.Sprintf("WireGuard Peer 目标 %s:%d 与本地混合入站端口 settings.local_mixed_port (%d) 相同，会导致自环连接耗尽", strings.TrimSpace(peer.Server), localMixedPort, localMixedPort),
				)
			}
		}
	case LineTypeTailscale:
		return
	case LineTypeOpenConnect:
		host, port := extractServerHostAndPort(ln.Server, ln.ServerPort, 443)
		if port == localMixedPort && isLoopbackOrLocalhostHost(host) {
			add(
				path+".server_port",
				fmt.Sprintf("线路目标 %s:%d 与本地混合入站端口 settings.local_mixed_port (%d) 相同，会导致自环连接耗尽", strings.TrimSpace(ln.Server), localMixedPort, localMixedPort),
			)
		}
	default:
		host, port := extractServerHostAndPort(ln.Server, ln.ServerPort, 0)
		if port == localMixedPort && isLoopbackOrLocalhostHost(host) {
			add(
				path+".server_port",
				fmt.Sprintf("线路目标 %s:%d 与本地混合入站端口 settings.local_mixed_port (%d) 相同，会导致自环连接耗尽", strings.TrimSpace(ln.Server), localMixedPort, localMixedPort),
			)
		}
	}
}

func isLoopbackOrLocalhostServer(raw string) bool {
	host, _ := extractServerHostAndPort(raw, 0, 0)
	return isLoopbackOrLocalhostHost(host)
}

func extractServerHostAndPort(raw string, explicitPort uint16, defaultPort uint16) (string, uint16) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", explicitPort
	}
	port := explicitPort
	if strings.Contains(s, "://") {
		if u, err := url.Parse(s); err == nil && u.Hostname() != "" {
			if port == 0 {
				if pStr := u.Port(); pStr != "" {
					if p64, pErr := strconv.ParseUint(pStr, 10, 16); pErr == nil && p64 > 0 {
						port = uint16(p64)
					}
				}
			}
			if port == 0 {
				port = defaultPort
			}
			return u.Hostname(), port
		}
	}
	if h, pStr, err := net.SplitHostPort(s); err == nil {
		if port == 0 {
			if p64, pErr := strconv.ParseUint(pStr, 10, 16); pErr == nil && p64 > 0 {
				port = uint16(p64)
			}
		}
		if port == 0 {
			port = defaultPort
		}
		return strings.Trim(h, "[]"), port
	}
	if port == 0 {
		port = defaultPort
	}
	return strings.Trim(s, "[]"), port
}

func isLoopbackOrLocalhostHost(host string) bool {
	h := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(strings.Trim(host, "[]"))), ".")
	if h == "" {
		return false
	}
	if h == "localhost" || strings.HasSuffix(h, ".localhost") {
		return true
	}
	if ip, err := netip.ParseAddr(h); err == nil {
		return ip.Unmap().IsLoopback()
	}
	return false
}

func (lib *Library) indexEnabledLinesBySource() map[string][]Line {
	bySource := make(map[string][]Line)
	for _, ln := range lib.Lines {
		if ln.SourceID != "" && ln.IsEnabled() {
			bySource[ln.SourceID] = append(bySource[ln.SourceID], ln)
		}
	}
	return bySource
}

func effectiveGroupMembersWithSourceIndex(grp LineGroup, enabledBySource map[string][]Line) []string {
	sourceLines := enabledBySource[grp.FollowSourceID]
	out := make([]string, 0, len(grp.Members)+len(sourceLines))
	seen := make(map[string]bool, len(grp.Members)+len(sourceLines))
	for _, m := range grp.Members {
		if !seen[m] {
			seen[m] = true
			out = append(out, m)
		}
	}
	if grp.FollowSourceID != "" {
		for _, ln := range sourceLines {
			if !seen[ln.ID] {
				if grp.Mode == GroupModeURLTest && (ln.Type == LineTypeOpenConnect || ln.Type == LineTypeTailscale) {
					continue
				}
				seen[ln.ID] = true
				out = append(out, ln.ID)
			}
		}
	}
	return out
}

// EffectiveGroupMembers returns explicit members plus enabled lines belonging to FollowSourceID.
func (lib *Library) EffectiveGroupMembers(grp LineGroup) []string {
	out := make([]string, 0, len(grp.Members)+8)
	seen := map[string]bool{}
	for _, m := range grp.Members {
		if !seen[m] {
			seen[m] = true
			out = append(out, m)
		}
	}
	if grp.FollowSourceID != "" {
		for _, ln := range lib.Lines {
			if ln.SourceID == grp.FollowSourceID && ln.IsEnabled() && !seen[ln.ID] {
				if grp.Mode == GroupModeURLTest && (ln.Type == LineTypeOpenConnect || ln.Type == LineTypeTailscale) {
					continue
				}
				seen[ln.ID] = true
				out = append(out, ln.ID)
			}
		}
	}
	return out
}

// ScenarioReachableLines returns enabled Lines reachable from the Scenario's enabled rules,
// final_line_id, and referenced remote rule-set download detours, in deterministic order.
func (lib *Library) ScenarioReachableLines(sc *Scenario) []Line {
	lineMap := make(map[string]Line, len(lib.Lines))
	enabledBySource := make(map[string][]Line)
	for _, ln := range lib.Lines {
		if ln.IsEnabled() {
			lineMap[ln.ID] = ln
			if ln.SourceID != "" {
				enabledBySource[ln.SourceID] = append(enabledBySource[ln.SourceID], ln)
			}
		}
	}
	groupMap := make(map[string]LineGroup, len(lib.Groups))
	for _, grp := range lib.Groups {
		groupMap[grp.ID] = grp
	}
	ruleSetMap := make(map[string]RuleSet, len(lib.RuleSets))
	for _, rs := range lib.RuleSets {
		ruleSetMap[rs.ID] = rs
	}

	visitedTargets := map[string]bool{}
	var ordered []Line
	addedLines := map[string]bool{}

	var visitTarget func(id string)
	visitTarget = func(id string) {
		if id == "" || isBuiltInTargetID(id) || visitedTargets[id] {
			return
		}
		visitedTargets[id] = true
		if ln, ok := lineMap[id]; ok {
			if !addedLines[ln.ID] {
				addedLines[ln.ID] = true
				ordered = append(ordered, ln)
			}
			if detour, ok := ln.Extra["detour"].(string); ok && detour != "" {
				visitTarget(detour)
			}
			return
		}
		if grp, ok := groupMap[id]; ok {
			for _, m := range effectiveGroupMembersWithSourceIndex(grp, enabledBySource) {
				visitTarget(m)
			}
		}
	}

	for _, r := range sc.Rules {
		if !r.IsEnabled() {
			continue
		}
		visitTarget(r.LineID)
		if rs, ok := ruleSetMap[r.RuleSetID]; ok && rs.Kind == RuleSetRemote && rs.DownloadDetour != "" {
			visitTarget(rs.DownloadDetour)
		}
	}
	finalID := sc.FinalLineID
	if finalID == "" {
		finalID = LineDirect
	}
	visitTarget(finalID)
	return ordered
}

// FindScenario returns the scenario matching id, or ActiveScenarioID, or the first scenario.
func (lib *Library) FindScenario(id string) (*Scenario, error) {
	if len(lib.Scenarios) == 0 {
		return nil, fmt.Errorf("配置中没有可用场景")
	}
	target := id
	if target == "" {
		target = lib.Settings.ActiveScenarioID
	}
	if target == "" {
		return &lib.Scenarios[0], nil
	}
	for i := range lib.Scenarios {
		if lib.Scenarios[i].ID == target {
			return &lib.Scenarios[i], nil
		}
	}
	return nil, fmt.Errorf("找不到场景 %q", target)
}
