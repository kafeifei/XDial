package subscription

import (
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
)

var surgeSectionPattern = regexp.MustCompile(`(?im)^\[(General|Proxy|Proxy Group|Rule|Host|URL Rewrite|MITM)\]\s*$`)

func isSurgeConfig(text string) bool {
	return surgeSectionPattern.MatchString(text)
}

func parseSurge(text string, src model.Source, opts ParseOptions) (*ParseResult, error) {
	sections := map[string][]string{}
	curSection := ""
	for _, rawLine := range strings.Split(text, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") || strings.HasPrefix(line, "//") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			curSection = strings.ToLower(strings.TrimSpace(line[1 : len(line)-1]))
			continue
		}
		if curSection != "" {
			sections[curSection] = append(sections[curSection], line)
		}
	}

	tracker := newStableIDTracker(src.ID)
	creds := model.Credentials{}
	profile := surgeProfile{sections: sections}
	addWarning := func(msg string) {
		src.ImportWarnings = append(src.ImportWarnings, msg)
	}

	var lines []model.Line
	lineIDByName := map[string]string{}
	builtinProxy := map[string]string{}
	filteredNodeNames := map[string]bool{}
	var detourReqs []detourRequest

	for _, entry := range sections["proxy"] {
		eqIdx := strings.IndexByte(entry, '=')
		if eqIdx <= 0 {
			continue
		}
		name := strings.TrimSpace(entry[:eqIdx])
		rhs := strings.TrimSpace(entry[eqIdx+1:])
		parts := splitCSVRespectQuotes(rhs)
		if len(parts) == 0 {
			continue
		}
		typ := strings.ToLower(strings.TrimSpace(parts[0]))
		switch typ {
		case "direct":
			builtinProxy[name] = model.LineDirect
			continue
		case "reject", "reject-tinygif", "reject-no-drop", "reject-drop":
			builtinProxy[name] = model.LineBlock
			continue
		}

		ln, ok, warn := convertSurgeProxy(name, typ, parts[1:], src.ID, tracker, creds, profile)
		if !ok {
			var rawSrv string
			var rawPort uint16
			if len(parts) >= 3 {
				rawSrv = strings.TrimSpace(parts[1])
				if p, pErr := strconv.Atoi(strings.TrimSpace(parts[2])); pErr == nil && p >= 0 && p <= 65535 {
					rawPort = uint16(p)
				}
			}
			if isInformationalNode(name, rawSrv, rawPort) {
				filteredNodeNames[name] = true
				addWarning("已过滤订阅提示项: " + name)
				continue
			}
			if warn != "" {
				addWarning(warn)
			}
			continue
		}
		if warn != "" {
			addWarning(warn)
		}
		// tfo=true switches TCP Fast Open on. udp-relay only applies to SOCKS5 and Shadowsocks (other
		// protocols always relay UDP in Surge); it is not sing-box's UDP-over-TCP (which needs a
		// sing-box compatible server), so only an explicit false is honoured, by keeping UDP off.
		udpRelayOff := false
		switch typ {
		case "ss", "custom", "socks5", "socks5-tls":
			udpRelayOff = surgeExplicitFalse(map[string]string{"udp-relay": surgeProxyOption(parts[1:], "udp-relay")}, "udp-relay")
		}
		if warn := applyNodeSwitches(&ln, nodeSwitches{
			tfo:   parseSurgeBool(surgeProxyOption(parts[1:], "tfo")),
			noUDP: udpRelayOff,
		}, "Surge"); warn != "" {
			addWarning(warn)
		}
		checkSrv, checkPort := ln.Server, ln.ServerPort
		if ln.Type == model.LineTypeWireGuard && checkSrv == "" && ln.WireGuard != nil && len(ln.WireGuard.Peers) > 0 {
			checkSrv = ln.WireGuard.Peers[0].Server
			checkPort = ln.WireGuard.Peers[0].ServerPort
		}
		if isInformationalNode(ln.Name, checkSrv, checkPort) {
			deleteLineCredentials(ln, creds)
			filteredNodeNames[name] = true
			addWarning("已过滤订阅提示项: " + ln.Name)
			continue
		}
		lines = append(lines, ln)
		if _, exists := lineIDByName[name]; !exists {
			lineIDByName[name] = ln.ID
		}
		if underlying := surgeProxyOption(parts[1:], "underlying-proxy"); underlying != "" {
			detourReqs = append(detourReqs, detourRequest{lineID: ln.ID, field: "underlying-proxy", target: underlying})
		}
	}

	if len(lines) == 0 {
		return nil, errors.New("订阅中未解析出任何有效节点")
	}

	res := &ParseResult{
		Source:      src,
		Lines:       lines,
		Credentials: creds,
	}

	// surgeDetourBuiltin resolves the names an underlying-proxy cannot use as a node.
	surgeDetourBuiltin := func(rejectOnly map[string]bool) func(string) (string, bool) {
		return func(name string) (string, bool) {
			switch {
			case strings.EqualFold(name, "DIRECT"):
				return model.LineDirect, true
			case isSurgeReject(name), rejectOnly[name]:
				return model.LineBlock, true
			}
			if b, ok := builtinProxy[name]; ok {
				return b, true
			}
			return "", false
		}
	}

	if opts.LinesOnly {
		// The declared groups are not imported, but their IDs are still needed: a node may use one
		// of them as its front proxy, and the library may already hold that group.
		_, declaredGroupIDs, rejectOnly := declareSurgeGroups(sections["proxy group"], builtinProxy, tracker.clone())
		res.pendingGroupDetours = applyDetourRequests(lines, detourReqs, detourScope{
			lineIDByName:  lineIDByName,
			groupIDByName: declaredGroupIDs,
			builtin:       surgeDetourBuiltin(rejectOnly),
		}, addWarning)
		dropCyclicDetours(lines, nil, nil, addWarning)
		res.Groups = buildDefaultGroups(src, lines, tracker)
		res.defaultGroups = true
		res.Source = src
		return res, nil
	}

	// Parse [Proxy Group]
	rawGroups, groupIDByName, rejectOnlyGroups := declareSurgeGroups(sections["proxy group"], builtinProxy, tracker)
	declaredGroupIDs := make(map[string]string, len(groupIDByName))
	for name, id := range groupIDByName {
		declaredGroupIDs[name] = id
	}

	resolveTarget := func(raw string) (string, bool) {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			return "", false
		}
		if strings.EqualFold(raw, "DIRECT") {
			return model.LineDirect, true
		}
		if isSurgeReject(raw) {
			return model.LineBlock, true
		}
		if b, ok := builtinProxy[raw]; ok {
			return b, true
		}
		if rejectOnlyGroups[raw] {
			return model.LineBlock, true
		}
		if id, ok := groupIDByName[raw]; ok {
			return id, true
		}
		if id, ok := lineIDByName[raw]; ok {
			return id, true
		}
		return "", false
	}

	var groups []model.LineGroup
	activeGroupIDs := map[string]bool{}
	for _, g := range rawGroups {
		gID := groupIDByName[g.name]
		mode := model.GroupModeSelector
		switch g.typ {
		case "select":
			mode = model.GroupModeSelector
		case "url-test", "fallback", "load-balance", "smart":
			mode = model.GroupModeURLTest
		default:
			addWarning(fmt.Sprintf("Surge 策略组 %q 类型 %q 已按「手动选择」导入", g.name, g.typ))
		}

		var members []string
		seenMem := map[string]bool{}
		for _, m := range g.members {
			if filteredNodeNames[m] || isSurgeReject(m) || builtinProxy[m] == model.LineBlock {
				continue
			}
			target, ok := resolveTarget(m)
			if !ok || target == model.LineBlock || target == gID || seenMem[target] {
				continue
			}
			if mode == model.GroupModeURLTest && target == model.LineDirect {
				addWarning(fmt.Sprintf("Surge 自动测速组 %q 不能包含直连，已移除其中的 DIRECT 成员", g.name))
				continue
			}
			seenMem[target] = true
			members = append(members, target)
		}

		if len(members) == 0 {
			if g.hasUse {
				addWarning(fmt.Sprintf("Surge 策略组 %q 仅引用了外部 policy-path，未包含静态成员，已跳过", g.name))
			} else {
				addWarning(fmt.Sprintf("Surge 策略组 %q 没有有效成员，已跳过", g.name))
			}
			delete(groupIDByName, g.name)
			continue
		}

		lg := model.LineGroup{
			ID:      gID,
			Name:    g.name,
			Mode:    mode,
			Members: members,
		}
		if mode == model.GroupModeSelector {
			lg.Selected = members[0]
		} else {
			lg.TestURL = g.kv["url"]
			if iv, err := strconv.Atoi(g.kv["interval"]); err == nil && iv > 0 {
				lg.Interval = fmt.Sprintf("%ds", iv)
			}
			if tol, err := strconv.Atoi(g.kv["tolerance"]); err == nil && tol > 0 && tol <= 65535 {
				lg.ToleranceMS = uint16(tol)
			}
		}
		activeGroupIDs[gID] = true
		groups = append(groups, lg)
	}

	groups = sanitizeParsedGroups(groups, activeGroupIDs, lineIDByName, addWarning)
	if len(groups) == 0 && len(lines) > 0 {
		groups = buildDefaultGroups(src, lines, tracker)
		res.defaultGroups = true
	}

	survivingGroups := make(map[string]bool, len(groups))
	for _, g := range groups {
		survivingGroups[g.ID] = true
	}
	survivingLineIDs := make(map[string]bool, len(lines))
	for _, ln := range lines {
		survivingLineIDs[ln.ID] = true
	}

	// Front proxies (underlying-proxy) can only be resolved now that it is known which groups survived.
	applyDetourRequests(lines, detourReqs, detourScope{
		lineIDByName:   lineIDByName,
		groupIDByName:  declaredGroupIDs,
		importedGroups: survivingGroups,
		builtin:        surgeDetourBuiltin(rejectOnlyGroups),
	}, addWarning)
	dropCyclicDetours(lines, groups, nil, addWarning)
	resolveRuleTarget := func(raw string) (string, bool) {
		t, ok := resolveTarget(raw)
		if !ok {
			return "", false
		}
		if t == model.LineDirect || t == model.LineBlock || survivingGroups[t] || survivingLineIDs[t] {
			return t, true
		}
		return "", false
	}

	// Parse [Rule]
	agg := newRuleAggregator(src.ID, src.Name, tracker)
	for _, ln := range lines {
		agg.registerTargetName(ln.ID, ln.Name)
	}
	for _, g := range groups {
		agg.registerTargetName(g.ID, g.Name)
	}
	finalLineID := model.LineDirect
	if len(groups) > 0 {
		finalLineID = groups[0].ID
	} else if len(lines) > 0 {
		finalLineID = lines[0].ID
	}

	for _, rawRule := range sections["rule"] {
		parts := splitCSVRespectQuotes(rawRule)
		if len(parts) < 2 {
			continue
		}
		rType := strings.ToUpper(parts[0])
		switch rType {
		case "FINAL":
			targetRaw := strings.TrimSpace(parts[1])
			if filteredNodeNames[targetRaw] {
				continue
			}
			target, ok := resolveRuleTarget(targetRaw)
			if ok {
				finalLineID = target
			} else {
				addWarning(fmt.Sprintf("Surge FINAL 规则引用了不存在的出口 %q", parts[1]))
			}

		case "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-REGEX", "IP-CIDR", "IP-CIDR6", "DST-PORT":
			if len(parts) < 3 {
				addWarning(fmt.Sprintf("已忽略格式不完整的 Surge 规则: %s", rawRule))
				continue
			}
			targetRaw := extractClashRuleTarget(parts[2:])
			if filteredNodeNames[targetRaw] {
				continue
			}
			target, ok := resolveRuleTarget(targetRaw)
			if !ok {
				addWarning(fmt.Sprintf("Surge 规则 %q 引用了不存在的出口 %q，已忽略", rawRule, targetRaw))
				continue
			}
			agg.addInlineRule(rType, parts[1], target, addWarning)

		case "GEOIP":
			if len(parts) < 3 {
				continue
			}
			cc := strings.TrimSpace(parts[1])
			targetRaw := extractClashRuleTarget(parts[2:])
			if filteredNodeNames[targetRaw] {
				continue
			}
			target, ok := resolveRuleTarget(targetRaw)
			if !ok {
				addWarning(fmt.Sprintf("Surge GEOIP 规则 %q 引用了不存在的出口 %q，已忽略", rawRule, targetRaw))
				continue
			}
			if strings.EqualFold(cc, "LAN") || strings.EqualFold(cc, "PRIVATE") {
				agg.addLANRule(target)
			} else {
				lowerCC := strings.ToLower(cc)
				rsURL := fmt.Sprintf("https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-%s.srs", lowerCC)
				agg.addRemoteRuleSet("geoip-"+lowerCC, rsURL, "binary", target)
			}

		case "RULE-SET":
			if len(parts) < 3 {
				continue
			}
			rsRef := unquoteSurge(strings.TrimSpace(parts[1]))
			targetRaw := extractClashRuleTarget(parts[2:])
			if filteredNodeNames[targetRaw] {
				continue
			}
			target, ok := resolveRuleTarget(targetRaw)
			if !ok {
				addWarning(fmt.Sprintf("Surge RULE-SET %q 引用了不存在的出口 %q，已忽略", rawRule, targetRaw))
				continue
			}
			if strings.EqualFold(rsRef, "LAN") {
				agg.addLANRule(target)
				continue
			}
			u, err := url.Parse(rsRef)
			if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
				addWarning(fmt.Sprintf("已忽略非远程 URL 的 Surge RULE-SET %q", rsRef))
				continue
			}
			agg.addRemoteRuleSet("surge-ruleset-"+shortHash(rsRef, 6), rsRef, "", target)

		default:
			addWarning(fmt.Sprintf("已忽略不支持的 Surge 规则类型 %s（%s）", rType, rawRule))
		}
	}

	ruleSets, scenRules := agg.finish()
	res.Groups = groups
	res.RuleSets = ruleSets
	res.legacyRuleSetNames = agg.legacyNames
	if len(scenRules) > 0 || finalLineID != "" {
		res.Scenario = &model.Scenario{
			ID:          tracker.scenarioID(),
			Name:        src.Name,
			Rules:       scenRules,
			FinalLineID: finalLineID,
		}
	}
	res.Source = src
	return res, nil
}

// rawSurgeGroup is one [Proxy Group] entry before its members are resolved.
type rawSurgeGroup struct {
	name    string
	typ     string
	members []string
	kv      map[string]string
	hasUse  bool
}

// declareSurgeGroups reads the [Proxy Group] entries and assigns every group its stable ID, in
// document order, so the IDs are the same whether or not the groups end up being imported. Groups
// whose only members are REJECT policies stand for "block" and get no ID.
func declareSurgeGroups(entries []string, builtinProxy map[string]string, tracker *stableIDTracker) (rawGroups []rawSurgeGroup, groupIDByName map[string]string, rejectOnlyGroups map[string]bool) {
	groupIDByName = map[string]string{}
	rejectOnlyGroups = map[string]bool{}
	for _, entry := range entries {
		eqIdx := strings.IndexByte(entry, '=')
		if eqIdx <= 0 {
			continue
		}
		name := strings.TrimSpace(entry[:eqIdx])
		rhs := strings.TrimSpace(entry[eqIdx+1:])
		parts := splitCSVRespectQuotes(rhs)
		if len(parts) == 0 {
			continue
		}
		typ := strings.ToLower(strings.TrimSpace(parts[0]))
		var members []string
		kv := map[string]string{}
		hasUse := false
		for _, tok := range parts[1:] {
			tok = strings.TrimSpace(tok)
			if tok == "" {
				continue
			}
			if kIdx := strings.IndexByte(tok, '='); kIdx > 0 {
				k := strings.ToLower(strings.TrimSpace(tok[:kIdx]))
				v := unquoteSurge(strings.TrimSpace(tok[kIdx+1:]))
				kv[k] = v
				if k == "policy-path" || k == "include-other-group" {
					hasUse = true
				}
			} else {
				members = append(members, tok)
			}
		}

		hasReject := false
		hasNonReject := false
		for _, m := range members {
			if isSurgeReject(m) || builtinProxy[m] == model.LineBlock {
				hasReject = true
			} else {
				hasNonReject = true
			}
		}
		if hasReject && !hasNonReject && !hasUse {
			rejectOnlyGroups[name] = true
			continue
		}

		groupIDByName[name] = tracker.groupID(name)
		rawGroups = append(rawGroups, rawSurgeGroup{
			name:    name,
			typ:     typ,
			members: members,
			kv:      kv,
			hasUse:  hasUse,
		})
	}
	return rawGroups, groupIDByName, rejectOnlyGroups
}

// surgeProxyOption returns the value of a key=value option of a [Proxy] entry ("" when absent).
func surgeProxyOption(args []string, key string) string {
	for _, arg := range args {
		arg = strings.TrimSpace(arg)
		eq := strings.IndexByte(arg, '=')
		if eq <= 0 || !strings.EqualFold(strings.TrimSpace(arg[:eq]), key) {
			continue
		}
		return unquoteSurge(strings.TrimSpace(arg[eq+1:]))
	}
	return ""
}

func convertSurgeProxy(name, typ string, args []string, sourceID string, tracker *stableIDTracker, creds model.Credentials, profile surgeProfile) (model.Line, bool, string) {
	if typ == "wireguard" {
		// A WireGuard policy names a [WireGuard <section-name>] section instead of a server.
		return convertSurgeWireGuard(name, args, sourceID, tracker, creds, profile)
	}
	if len(args) < 2 {
		return model.Line{}, false, fmt.Sprintf("Surge 节点 %q 参数不足，已跳过", name)
	}
	server := strings.TrimSpace(args[0])
	portNum, err := strconv.Atoi(strings.TrimSpace(args[1]))
	if server == "" || err != nil || portNum <= 0 || portNum > 65535 {
		return model.Line{}, false, fmt.Sprintf("Surge 节点 %q 服务器或端口无效，已跳过", name)
	}
	port := uint16(portNum)

	var positional []string
	kv := map[string]string{}
	for _, arg := range args[2:] {
		arg = strings.TrimSpace(arg)
		if arg == "" {
			continue
		}
		if eq := strings.IndexByte(arg, '='); eq > 0 {
			k := strings.ToLower(strings.TrimSpace(arg[:eq]))
			v := unquoteSurge(strings.TrimSpace(arg[eq+1:]))
			kv[k] = v
		} else {
			positional = append(positional, unquoteSurge(arg))
		}
	}

	sni := kv["sni"]
	insecure := parseSurgeBool(kv["skip-cert-verify"])
	alpn := splitCSVRespectQuotes(kv["alpn"])

	switch typ {
	case "ss", "custom":
		lineID := tracker.lineID(name, model.LineTypeShadowsocks)
		method := firstNonEmptyStr(kv["encrypt-method"], kv["cipher"])
		pw := kv["password"]
		if typ == "custom" && method == "" && len(positional) >= 2 {
			method = positional[0]
			pw = positional[1]
		}
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeShadowsocks,
			Server:     server,
			ServerPort: port,
			Method:     compiler.NormalizeShadowsocksMethod(method),
		}
		if pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		if obfs := kv["obfs"]; obfs != "" {
			ln.Plugin = "obfs-local"
			optsStr := "obfs=" + obfs
			if host := kv["obfs-host"]; host != "" {
				optsStr += ";obfs-host=" + host
			}
			ln.PluginOpts = optsStr
		}
		return ln, true, ""

	case "trojan":
		lineID := tracker.lineID(name, model.LineTypeTrojan)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeTrojan,
			Server:     server,
			ServerPort: port,
			TLS: &model.TLSOptions{
				Enabled:    true,
				ServerName: sni,
				Insecure:   insecure,
				ALPN:       alpn,
			},
			Transport: extractSurgeWS(kv),
		}
		if pw := kv["password"]; pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		return ln, true, ""

	case "vmess":
		uuid := firstNonEmptyStr(kv["username"], kv["uuid"])
		if uuid == "" {
			return model.Line{}, false, fmt.Sprintf("Surge VMess 节点 %q 缺少 username/uuid，已跳过", name)
		}
		lineID := tracker.lineID(name, model.LineTypeVMess)
		ref := "cred:" + lineID
		creds[ref] = uuid
		alterID := 0
		if !parseSurgeBool(kv["vmess-aead"]) {
			if a, err := strconv.Atoi(kv["alterid"]); err == nil {
				alterID = a
			}
		}
		var tlsOpts *model.TLSOptions
		if parseSurgeBool(kv["tls"]) || sni != "" || insecure {
			tlsOpts = &model.TLSOptions{
				Enabled:    parseSurgeBool(kv["tls"]),
				ServerName: sni,
				Insecure:   insecure,
				ALPN:       alpn,
			}
		}
		return model.Line{
			ID:            lineID,
			Name:          name,
			SourceID:      sourceID,
			Type:          model.LineTypeVMess,
			Server:        server,
			ServerPort:    port,
			CredentialRef: ref,
			AlterID:       alterID,
			Security:      firstNonEmptyStr(kv["encrypt-method"], "auto"),
			TLS:           tlsOpts,
			Transport:     extractSurgeWS(kv),
		}, true, ""

	case "hysteria2":
		// Surge writes the bandwidth as download-bandwidth and the obfuscation as
		// salamander-password / gecko-password; up / down / obfs / obfs-password are what
		// subscription converters write.
		obfsType, obfsPw := kv["obfs"], kv["obfs-password"]
		switch {
		case kv["salamander-password"] != "":
			obfsType, obfsPw = "salamander", kv["salamander-password"]
		case kv["gecko-password"] != "":
			obfsType, obfsPw = "gecko", kv["gecko-password"]
		}
		lineID := tracker.lineID(name, model.LineTypeHysteria2)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeHysteria2,
			Server:     server,
			ServerPort: port,
			UpMbps:     parseBandwidthMbps(kv["up"]),
			DownMbps:   parseBandwidthMbps(firstNonEmptyStr(kv["download-bandwidth"], kv["down"])),
			ObfsType:   obfsType,
			TLS: &model.TLSOptions{
				Enabled:    true,
				ServerName: sni,
				Insecure:   insecure,
				ALPN:       alpn,
			},
		}
		if pw := kv["password"]; pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		if obfsPw != "" {
			obfsRef := "cred:" + lineID + ":obfs"
			creds[obfsRef] = obfsPw
			ln.ObfsPasswordRef = obfsRef
		}
		// port-hopping lists ports and ranges separated by semicolons ("1234;5000-6000");
		// port-hopping-interval is in seconds. sing-box's Hysteria2 hops the same way.
		hop, hopWarn := hysteria2PortHopping(name, kv["port-hopping"], kv["port-hopping-interval"])
		if hop != nil {
			ln.Extra = hop
		}
		return ln, true, hopWarn

	case "tuic", "tuic-v5":
		// Surge's `tuic` is TUIC v4, authenticated with a token; a `tuic` proxy with a uuid and no
		// token is read as TUIC v5, and `tuic-v5` is always v5 (uuid + password). sing-box implements
		// TUIC v5 only, so a v4 proxy is skipped with the reason instead of being imported as a v5
		// line whose token the engine then rejects as a UUID.
		uuid := strings.TrimSpace(kv["uuid"])
		token := strings.TrimSpace(kv["token"])
		if typ == "tuic" && token != "" {
			return model.Line{}, false, fmt.Sprintf("Surge 节点 %q 是 TUIC v4（token 认证），sing-box 只支持 TUIC v5（uuid + password），已跳过", name)
		}
		if uuid == "" {
			return model.Line{}, false, fmt.Sprintf("Surge TUIC 节点 %q 缺少 uuid，已跳过", name)
		}
		pw := kv["password"]
		if len(alpn) == 0 {
			// Surge's TUIC ALPN defaults to h3; sing-box sends none unless told.
			alpn = []string{"h3"}
		}
		lineID := tracker.lineID(name, model.LineTypeTUIC)
		ln := model.Line{
			ID:                lineID,
			Name:              name,
			SourceID:          sourceID,
			Type:              model.LineTypeTUIC,
			Server:            server,
			ServerPort:        port,
			UUID:              uuid,
			CongestionControl: kv["congestion-control"],
			UDPRelayMode:      compiler.NormalizeTUICUDPRelayMode(kv["udp-relay-mode"]),
			TLS: &model.TLSOptions{
				Enabled:    true,
				ServerName: sni,
				Insecure:   insecure,
				ALPN:       alpn,
			},
		}
		if pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		} else {
			ref := "cred:" + lineID
			creds[ref] = uuid
			ln.CredentialRef = ref
			ln.UUID = ""
		}
		var warn string
		if hopping := strings.TrimSpace(kv["port-hopping"]); hopping != "" {
			// sing-box's TUIC outbound has no port hopping (no server_ports option).
			warn = fmt.Sprintf("Surge TUIC 节点 %q 设置了端口跳跃（port-hopping=%s），sing-box 的 TUIC 不支持，已忽略，该节点只用主端口 %d 连接", name, hopping, port)
		}
		return ln, true, warn

	case "anytls":
		lineID := tracker.lineID(name, model.LineTypeAnyTLS)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeAnyTLS,
			Server:     server,
			ServerPort: port,
			TLS: &model.TLSOptions{
				Enabled:    true,
				ServerName: sni,
				Insecure:   insecure,
				ALPN:       alpn,
			},
		}
		if pw := kv["password"]; pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		var warn string
		if surgeExplicitFalse(kv, "reuse") {
			warn = fmt.Sprintf("Surge AnyTLS 节点 %q 设置了 reuse=false，sing-box 不支持关闭连接复用，已忽略该项", name)
		}
		return ln, true, warn

	case "ssh":
		return convertSurgeSSH(name, server, port, kv, sourceID, tracker, creds, profile)

	case "http", "https":
		lineID := tracker.lineID(name, model.LineTypeHTTP)
		user := kv["username"]
		pw := kv["password"]
		if user == "" && len(positional) >= 1 {
			user = positional[0]
		}
		if pw == "" && len(positional) >= 2 {
			pw = positional[1]
		}
		var tlsOpts *model.TLSOptions
		if typ == "https" || parseSurgeBool(kv["tls"]) {
			tlsOpts = &model.TLSOptions{
				Enabled:    true,
				ServerName: sni,
				Insecure:   insecure,
			}
		}
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeHTTP,
			Server:     server,
			ServerPort: port,
			Username:   user,
			TLS:        tlsOpts,
		}
		if pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		return ln, true, ""

	case "socks5", "socks5-tls":
		lineID := tracker.lineID(name, model.LineTypeSOCKS)
		user := kv["username"]
		pw := kv["password"]
		if user == "" && len(positional) >= 1 {
			user = positional[0]
		}
		if pw == "" && len(positional) >= 2 {
			pw = positional[1]
		}
		// The line is imported as plain SOCKS, as the warning below says: it carries no TLS settings
		// the engine would not use anyway.
		wantsTLS := typ == "socks5-tls" || parseSurgeBool(kv["tls"])
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeSOCKS,
			Server:     server,
			ServerPort: port,
			Username:   user,
		}
		if pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		var warn string
		if wantsTLS {
			warn = fmt.Sprintf("Surge 节点 %q (%s) 配置了 TLS，但 sing-box socks 出站不支持 TLS，将按明文 SOCKS 导入", name, typ)
		}
		return ln, true, warn

	default:
		return model.Line{}, false, fmt.Sprintf("已忽略不支持的 Surge 节点协议 %q（节点 %q）", typ, name)
	}
}

func extractSurgeWS(kv map[string]string) *model.TransportOptions {
	if !parseSurgeBool(kv["ws"]) {
		return nil
	}
	tr := &model.TransportOptions{
		Type: "ws",
		Path: kv["ws-path"],
	}
	if hdrs := kv["ws-headers"]; hdrs != "" {
		m := map[string]string{}
		for _, pair := range strings.Split(hdrs, "|") {
			if colon := strings.IndexByte(pair, ':'); colon > 0 {
				hk := strings.TrimSpace(pair[:colon])
				hv := strings.TrimSpace(pair[colon+1:])
				if hk != "" {
					m[hk] = hv
				}
			}
		}
		if len(m) > 0 {
			tr.Headers = m
		}
	}
	return tr
}

func isSurgeReject(s string) bool {
	up := strings.ToUpper(strings.TrimSpace(s))
	return up == "REJECT" || up == "REJECT-TINYGIF" || up == "REJECT-NO-DROP" || up == "REJECT-DROP"
}

func parseSurgeBool(s string) bool {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "true", "1", "yes", "on":
		return true
	default:
		return false
	}
}

// surgeExplicitFalse reports whether key is present and spelled as a false value (a missing key or
// an unrecognised value is not an explicit false).
func surgeExplicitFalse(kv map[string]string, key string) bool {
	v, ok := kv[key]
	if !ok {
		return false
	}
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "false", "0", "no", "off":
		return true
	default:
		return false
	}
}

func unquoteSurge(s string) string {
	if len(s) >= 2 && ((s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'')) {
		return s[1 : len(s)-1]
	}
	return s
}

func splitCSVRespectQuotes(s string) []string {
	var out []string
	var cur strings.Builder
	inQuote := rune(0)
	for _, r := range s {
		switch {
		case inQuote != 0:
			if r == inQuote {
				inQuote = 0
			}
			cur.WriteRune(r)
		case r == '"' || r == '\'':
			inQuote = r
			cur.WriteRune(r)
		case r == ',':
			out = append(out, strings.TrimSpace(cur.String()))
			cur.Reset()
		default:
			cur.WriteRune(r)
		}
	}
	if cur.Len() > 0 || len(out) > 0 {
		out = append(out, strings.TrimSpace(cur.String()))
	}
	return out
}
