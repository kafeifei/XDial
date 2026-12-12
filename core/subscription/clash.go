package subscription

import (
	"errors"
	"fmt"
	"net/netip"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
	"gopkg.in/yaml.v3"
)

var clashTopKeyPattern = regexp.MustCompile(`(?m)^(proxies|proxy-groups|rules|rule-providers|Proxy|Proxy Group|Rule)\s*:`)

func looksLikeClashYAML(text string) bool {
	return clashTopKeyPattern.MatchString(text)
}

type clashDoc struct {
	Proxies       []map[string]any         `yaml:"proxies"`
	LegacyProxies []map[string]any         `yaml:"Proxy"`
	ProxyGroups   []clashGroup             `yaml:"proxy-groups"`
	LegacyGroups  []clashGroup             `yaml:"Proxy Group"`
	Rules         []string                 `yaml:"rules"`
	LegacyRules   []string                 `yaml:"Rule"`
	RuleProviders map[string]clashProvider `yaml:"rule-providers"`
	// ProxyProviders is only inspected for presence: nodes of proxy-providers are not imported.
	ProxyProviders map[string]any `yaml:"proxy-providers"`
}

type clashGroup struct {
	Name      string   `yaml:"name"`
	Type      string   `yaml:"type"`
	Proxies   []string `yaml:"proxies"`
	Use       []string `yaml:"use"`
	URL       string   `yaml:"url"`
	Interval  any      `yaml:"interval"`
	Tolerance any      `yaml:"tolerance"`

	// Mihomo's dynamic membership. include-all is include-all-proxies plus include-all-providers;
	// filter narrows the nodes include-all-proxies adds, exclude-filter drops members by name. Both
	// hold one or more regular expressions separated by a backtick. The switches are decoded loosely
	// (true / "true" / 1) the way Mihomo does.
	IncludeAll          any    `yaml:"include-all"`
	IncludeAllProxies   any    `yaml:"include-all-proxies"`
	IncludeAllProviders any    `yaml:"include-all-providers"`
	Filter              string `yaml:"filter"`
	ExcludeFilter       string `yaml:"exclude-filter"`
	ExcludeType         string `yaml:"exclude-type"`
}

// includesAllProxies reports whether the group takes every node of the subscription (before filters).
func (g clashGroup) includesAllProxies() bool {
	return looseBool(g.IncludeAll) || looseBool(g.IncludeAllProxies)
}

// usesProviders reports whether the group draws members from proxy-providers, which are not imported.
func (g clashGroup) usesProviders() bool {
	return len(g.Use) > 0 || looseBool(g.IncludeAllProviders)
}

func looseBool(v any) bool {
	switch x := v.(type) {
	case bool:
		return x
	case string:
		b, _ := strconv.ParseBool(strings.TrimSpace(x))
		return b
	case int:
		return x != 0
	}
	return false
}

// clashBuiltinPolicy resolves Clash's built-in policy names. Everything that is not DIRECT cannot
// carry traffic to a node and is reported as block.
func clashBuiltinPolicy(name string) (string, bool) {
	switch strings.ToUpper(strings.TrimSpace(name)) {
	case "DIRECT":
		return model.LineDirect, true
	case "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE":
		return model.LineBlock, true
	}
	return "", false
}

// declareClashGroups assigns the stable ID of every proxy group the document declares, in document
// order, so the IDs are the same whether or not the groups end up being imported. Groups whose only
// members are REJECT policies stand for "block" and get no ID.
func declareClashGroups(rawGroups []clashGroup, tracker *stableIDTracker) (groupIDByName map[string]string, rejectOnlyGroups map[string]bool) {
	groupIDByName = map[string]string{}
	rejectOnlyGroups = map[string]bool{}
	for _, g := range rawGroups {
		gName := strings.TrimSpace(g.Name)
		if gName == "" {
			continue
		}
		hasReject := false
		hasNonReject := false
		for _, m := range g.Proxies {
			up := strings.ToUpper(strings.TrimSpace(m))
			if up == "REJECT" || up == "REJECT-DROP" {
				hasReject = true
			} else if up != "" && up != "PASS" {
				hasNonReject = true
			}
		}
		if hasReject && !hasNonReject && !g.usesProviders() && !g.includesAllProxies() {
			rejectOnlyGroups[gName] = true
			continue
		}
		groupIDByName[gName] = tracker.groupID(gName)
	}
	return groupIDByName, rejectOnlyGroups
}

// compileClashGroupRegexes compiles a backtick separated filter / exclude-filter value. Mihomo uses
// a .NET flavoured engine, so an expression Go cannot compile (look-around, backreferences) is
// skipped with a warning that names the group and the field.
func compileClashGroupRegexes(groupName, field, raw string, addWarning func(string)) []*regexp.Regexp {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	var out []*regexp.Regexp
	for _, expr := range strings.Split(raw, "`") {
		if expr == "" {
			continue
		}
		re, err := regexp.Compile(expr)
		if err != nil {
			addWarning(fmt.Sprintf("线路组「%s」的 %s 正则 %s 无法解析（%v），该条件已忽略", groupName, field, expr, err))
			continue
		}
		out = append(out, re)
	}
	return out
}

func matchesAnyRegex(regs []*regexp.Regexp, s string) bool {
	for _, re := range regs {
		if re.MatchString(s) {
			return true
		}
	}
	return false
}

type clashProvider struct {
	Type     string `yaml:"type"`
	Behavior string `yaml:"behavior"`
	Format   string `yaml:"format"`
	URL      string `yaml:"url"`
	Interval any    `yaml:"interval"`
}

func parseClashYAML(content []byte, src model.Source, opts ParseOptions) (*ParseResult, bool, error) {
	var doc clashDoc
	if err := yaml.Unmarshal(content, &doc); err != nil {
		return nil, false, fmt.Errorf("Clash YAML 解析失败：%w", err)
	}

	rawProxies := doc.Proxies
	if len(rawProxies) == 0 {
		rawProxies = doc.LegacyProxies
	}
	rawGroups := doc.ProxyGroups
	if len(rawGroups) == 0 {
		rawGroups = doc.LegacyGroups
	}
	rawRules := doc.Rules
	if len(rawRules) == 0 {
		rawRules = doc.LegacyRules
	}

	if len(rawProxies) == 0 && len(rawGroups) == 0 && len(rawRules) == 0 {
		return nil, false, nil
	}

	tracker := newStableIDTracker(src.ID)
	creds := model.Credentials{}
	addWarning := func(msg string) {
		src.ImportWarnings = append(src.ImportWarnings, msg)
	}
	var notes []string

	var lines []model.Line
	lineIDByName := map[string]string{}
	filteredNodeNames := map[string]bool{}
	var detourReqs []detourRequest

	for _, pm := range rawProxies {
		name := strings.TrimSpace(mapStr(pm, "name"))
		typ := strings.ToLower(strings.TrimSpace(mapStr(pm, "type")))
		if name == "" || typ == "" {
			addWarning("已跳过缺少名称或类型的代理节点")
			continue
		}
		ln, ok, warn := convertClashProxy(pm, src.ID, name, typ, tracker, creds)
		if !ok {
			rawSrv := strings.TrimSpace(mapStr(pm, "server"))
			rawPort := mapPort(pm, "port")
			if isInformationalNode(name, rawSrv, rawPort) {
				filteredNodeNames[name] = true
				notes = append(notes, informationalNodeNote(name))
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
		// Mihomo's tfo / mptcp switch the dial options on; an explicit `udp: false` keeps UDP off the
		// node (a missing udp is not read as false: most subscriptions leave it out).
		if warn := applyNodeSwitches(&ln, nodeSwitches{
			tfo:   mapBool(pm, "tfo"),
			mptcp: mapBool(pm, "mptcp"),
			noUDP: mapExplicitFalse(pm, "udp"),
		}, "Clash"); warn != "" {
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
			notes = append(notes, informationalNodeNote(ln.Name))
			continue
		}
		lines = append(lines, ln)
		if _, exists := lineIDByName[name]; !exists {
			lineIDByName[name] = ln.ID
		}
		if dialer := strings.TrimSpace(mapStr(pm, "dialer-proxy")); dialer != "" {
			detourReqs = append(detourReqs, detourRequest{lineID: ln.ID, field: "dialer-proxy", target: dialer})
		}
	}

	if len(lines) == 0 {
		return nil, true, errors.New("订阅中未解析出任何有效节点")
	}

	res := &ParseResult{
		Source:      src,
		Lines:       lines,
		Credentials: creds,
		notes:       notes,
	}

	if opts.LinesOnly {
		// The declared groups are not imported, but their IDs are still needed: a node may use one
		// of them as its front proxy, and the library may already hold that group.
		declaredGroupIDs, rejectOnly := declareClashGroups(rawGroups, tracker.clone())
		res.pendingGroupDetours = applyDetourRequests(lines, detourReqs, detourScope{
			lineIDByName:  lineIDByName,
			groupIDByName: declaredGroupIDs,
			builtin:       clashDetourBuiltin(rejectOnly),
		}, addWarning)
		dropCyclicDetours(lines, nil, nil, addWarning)
		res.Groups = buildDefaultGroups(src, lines, tracker)
		res.defaultGroups = true
		res.Source = src
		return res, true, nil
	}

	// Parse proxy-groups
	groupIDByName, rejectOnlyGroups := declareClashGroups(rawGroups, tracker)
	declaredGroupIDs := make(map[string]string, len(groupIDByName))
	for name, id := range groupIDByName {
		declaredGroupIDs[name] = id
	}

	resolveTarget := func(raw string) (string, bool) {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			return "", false
		}
		switch strings.ToUpper(raw) {
		case "DIRECT":
			return model.LineDirect, true
		case "REJECT", "REJECT-DROP":
			return model.LineBlock, true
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
		gName := strings.TrimSpace(g.Name)
		if gName == "" || rejectOnlyGroups[gName] {
			continue
		}
		gID := groupIDByName[gName]
		mode := model.GroupModeSelector
		switch strings.ToLower(strings.TrimSpace(g.Type)) {
		case "select", "selector":
			mode = model.GroupModeSelector
		case "url-test", "urltest", "fallback", "load-balance", "smart":
			mode = model.GroupModeURLTest
		default:
			addWarning(fmt.Sprintf("线路组「%s」的类型 %s 已按「手动选择」导入", gName, g.Type))
		}

		var members []string
		var memberNames []string // the subscription's name of each member, for exclude-filter
		seenMem := map[string]bool{}
		for _, m := range g.Proxies {
			m = strings.TrimSpace(m)
			if m == "" || filteredNodeNames[m] {
				continue
			}
			up := strings.ToUpper(m)
			if up == "REJECT" || up == "REJECT-DROP" || up == "PASS" {
				continue
			}
			target, ok := resolveTarget(m)
			if !ok {
				continue
			}
			if target == model.LineBlock || target == gID || seenMem[target] {
				continue
			}
			if mode == model.GroupModeURLTest && target == model.LineDirect {
				addWarning(fmt.Sprintf("自动测速组「%s」不能包含直连，已移除其中的 DIRECT 成员", gName))
				continue
			}
			seenMem[target] = true
			members = append(members, target)
			memberNames = append(memberNames, m)
		}

		// include-all / include-all-proxies: without a filter the group simply follows the source and
		// keeps picking up nodes on every refresh; with a filter the matching nodes become static
		// members (a refresh appends newly matching ones).
		excludes := compileClashGroupRegexes(gName, "exclude-filter", g.ExcludeFilter, addWarning)
		followSource := false
		if g.includesAllProxies() {
			filters := compileClashGroupRegexes(gName, "filter", g.Filter, addWarning)
			if strings.TrimSpace(g.Filter) != "" && len(filters) == 0 {
				addWarning(fmt.Sprintf("线路组「%s」的 filter 没有可用的正则，已按包含全部节点导入", gName))
			}
			if len(filters) == 0 && len(excludes) == 0 {
				followSource = true
			} else {
				for _, ln := range lines {
					if seenMem[ln.ID] || (len(filters) > 0 && !matchesAnyRegex(filters, ln.Name)) {
						continue
					}
					seenMem[ln.ID] = true
					members = append(members, ln.ID)
					memberNames = append(memberNames, ln.Name)
				}
			}
		}
		if len(excludes) > 0 {
			keptMembers := members[:0:0]
			for i, m := range members {
				if !matchesAnyRegex(excludes, memberNames[i]) {
					keptMembers = append(keptMembers, m)
				}
			}
			members = keptMembers
		}

		if len(members) == 0 && !followSource {
			switch {
			case g.includesAllProxies():
				addWarning(fmt.Sprintf("线路组「%s」的 filter / exclude-filter 没有留下任何节点，已跳过", gName))
			case len(g.Use) > 0:
				addWarning(fmt.Sprintf("线路组「%s」仅引用了 proxy-providers（%s），未生成静态成员，已跳过", gName, strings.Join(g.Use, "、")))
			case looseBool(g.IncludeAllProviders):
				addWarning(fmt.Sprintf("线路组「%s」仅通过 include-all-providers 引用 proxy-providers，未生成静态成员，已跳过", gName))
			default:
				addWarning(fmt.Sprintf("线路组「%s」没有有效成员，已跳过", gName))
			}
			delete(groupIDByName, gName)
			continue
		}
		// Fields that change membership but cannot be honoured are named, never dropped silently.
		switch {
		case len(g.Use) > 0:
			addWarning(fmt.Sprintf("线路组「%s」的 use 引用了 proxy-providers（%s），不受支持，未导入其中的节点", gName, strings.Join(g.Use, "、")))
		case looseBool(g.IncludeAllProviders):
			addWarning(fmt.Sprintf("线路组「%s」的 include-all-providers 不受支持，未导入 proxy-providers 中的节点", gName))
		case looseBool(g.IncludeAll) && len(doc.ProxyProviders) > 0:
			addWarning(fmt.Sprintf("线路组「%s」的 include-all 只导入了订阅自带的节点，proxy-providers 中的节点不受支持", gName))
		}
		if strings.TrimSpace(g.ExcludeType) != "" {
			addWarning(fmt.Sprintf("线路组「%s」的 exclude-type 不受支持，未按协议类型排除节点", gName))
		}

		lg := model.LineGroup{
			ID:      gID,
			Name:    gName,
			Mode:    mode,
			Members: members,
		}
		if followSource {
			lg.FollowSourceID = src.ID
		}
		if mode == model.GroupModeSelector {
			if len(members) > 0 {
				lg.Selected = members[0]
			} else {
				lg.Selected = lines[0].ID
			}
		} else {
			lg.TestURL = strings.TrimSpace(g.URL)
			if iv := parseIntervalSeconds(g.Interval); iv > 0 {
				lg.Interval = fmt.Sprintf("%ds", iv)
			}
			if tol := mapIntVal(g.Tolerance); tol > 0 && tol <= 65535 {
				lg.ToleranceMS = uint16(tol)
			}
		}
		activeGroupIDs[gID] = true
		groups = append(groups, lg)
	}

	// Prune references to skipped groups and break cycles
	groups = sanitizeParsedGroups(groups, activeGroupIDs, lineIDByName, addWarning)
	if len(groups) == 0 && len(lines) > 0 {
		groups = buildDefaultGroups(src, lines, tracker)
		res.defaultGroups = true
	}

	// Refresh resolveTarget against surviving groups and lines
	survivingGroups := make(map[string]bool, len(groups))
	for _, g := range groups {
		survivingGroups[g.ID] = true
	}
	survivingLineIDs := make(map[string]bool, len(lines))
	for _, ln := range lines {
		survivingLineIDs[ln.ID] = true
	}

	// Front proxies (dialer-proxy) can only be resolved now that it is known which groups survived.
	applyDetourRequests(lines, detourReqs, detourScope{
		lineIDByName:   lineIDByName,
		groupIDByName:  declaredGroupIDs,
		importedGroups: survivingGroups,
		builtin:        clashDetourBuiltin(rejectOnlyGroups),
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

	// Parse rules
	agg := newRuleAggregator(src.ID, src.Name, tracker)
	for _, ln := range lines {
		agg.registerTargetName(ln.ID, ln.Name)
	}
	for _, g := range groups {
		agg.registerTargetName(g.ID, g.Name)
	}
	finalLineID := ""
	if len(groups) > 0 {
		finalLineID = groups[0].ID
	} else if len(lines) > 0 {
		finalLineID = lines[0].ID
	} else {
		finalLineID = model.LineDirect
	}
	// rule-provider name -> format label, for providers referenced by RULE-SET rules whose format
	// sing-box cannot load; every rule bound to them is dropped.
	unsupportedProviders := map[string]string{}

	for _, rawRule := range rawRules {
		line := strings.TrimSpace(rawRule)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		parts := splitRuleParts(line)
		if len(parts) < 2 {
			continue
		}
		rType := strings.ToUpper(parts[0])
		switch rType {
		case "MATCH", "FINAL":
			targetRaw := parts[1]
			if len(parts) >= 3 && strings.EqualFold(parts[1], "ALL") {
				targetRaw = parts[2]
			}
			if filteredNodeNames[strings.TrimSpace(targetRaw)] {
				continue
			}
			if t, ok := resolveRuleTarget(targetRaw); ok {
				finalLineID = t
			} else {
				addWarning(fmt.Sprintf("MATCH/FINAL 规则引用了不存在的出口「%s」", targetRaw))
			}

		case "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-REGEX", "IP-CIDR", "IP-CIDR6", "DST-PORT":
			if len(parts) < 3 {
				addWarning(fmt.Sprintf("已忽略格式不完整的规则 %s", line))
				continue
			}
			targetRaw := extractClashRuleTarget(parts[2:])
			if filteredNodeNames[targetRaw] {
				continue
			}
			target, ok := resolveRuleTarget(targetRaw)
			if !ok {
				addWarning(fmt.Sprintf("规则 %s 引用了不存在的出口「%s」，已忽略", line, targetRaw))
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
				addWarning(fmt.Sprintf("GEOIP 规则 %s 引用了不存在的出口「%s」，已忽略", line, targetRaw))
				continue
			}
			if strings.EqualFold(cc, "LAN") || strings.EqualFold(cc, "PRIVATE") {
				agg.addLANRule(target)
			} else {
				lowerCC := strings.ToLower(cc)
				rsURL := fmt.Sprintf("https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-%s.srs", lowerCC)
				agg.addRemoteRuleSet("geoip-"+lowerCC, rsURL, "binary", target)
			}

		case "GEOSITE":
			if len(parts) < 3 {
				continue
			}
			site := strings.ToLower(strings.TrimSpace(parts[1]))
			targetRaw := extractClashRuleTarget(parts[2:])
			if filteredNodeNames[targetRaw] {
				continue
			}
			target, ok := resolveRuleTarget(targetRaw)
			if !ok {
				addWarning(fmt.Sprintf("GEOSITE 规则 %s 引用了不存在的出口「%s」，已忽略", line, targetRaw))
				continue
			}
			rsURL := fmt.Sprintf("https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-%s.srs", site)
			agg.addRemoteRuleSet("geosite-"+site, rsURL, "binary", target)

		case "RULE-SET":
			if len(parts) < 3 {
				continue
			}
			providerName := strings.TrimSpace(parts[1])
			targetRaw := extractClashRuleTarget(parts[2:])
			if filteredNodeNames[targetRaw] {
				continue
			}
			target, ok := resolveRuleTarget(targetRaw)
			if !ok {
				addWarning(fmt.Sprintf("RULE-SET 规则 %s 引用了不存在的出口「%s」，已忽略", line, targetRaw))
				continue
			}
			prov, found := doc.RuleProviders[providerName]
			if !found {
				addWarning(fmt.Sprintf("RULE-SET 引用的 rule-provider「%s」不存在，已忽略", providerName))
				continue
			}
			pURL := strings.TrimSpace(prov.URL)
			u, err := url.Parse(pURL)
			if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
				unsupportedProviders[providerName] = providerLabelNoURL
				addWarning(fmt.Sprintf("rule-provider「%s」缺少有效 http/https URL，已忽略", providerName))
				continue
			}
			format, ok := clashProviderFormat(pURL, prov.Format)
			if !ok {
				unsupportedProviders[providerName] = clashProviderFormatLabel(pURL, prov.Format)
				what := "的格式不受支持"
				if label := unsupportedProviders[providerName]; label != "" {
					what = "是 " + label + " 格式"
				} else if f := strings.TrimSpace(prov.Format); f != "" {
					what = "是 " + f + " 格式"
				}
				addWarning(fmt.Sprintf("rule-provider「%s」%s，只支持 .srs 和 .json 规则集，已忽略（%s）", providerName, what, pURL))
				continue
			}
			agg.addRemoteRuleSet(providerName, pURL, format, target)

		default:
			addWarning(fmt.Sprintf("已忽略不支持的规则类型 %s（%s）", rType, line))
		}
	}

	ruleSets, scenRules := agg.finish()

	if summary := unsupportedProvidersSummary(unsupportedProviders); summary != "" {
		// Losing these rules silently changes where traffic goes, so the summary leads the warnings.
		src.ImportWarnings = append([]string{summary}, src.ImportWarnings...)
	}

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
	return res, true, nil
}

// clashDetourBuiltin resolves the names a dialer-proxy cannot use as a node: built-in policies and
// the groups that only reject.
func clashDetourBuiltin(rejectOnlyGroups map[string]bool) func(string) (string, bool) {
	return func(name string) (string, bool) {
		if rejectOnlyGroups[name] {
			return model.LineBlock, true
		}
		return clashBuiltinPolicy(name)
	}
}

// providerLabelNoURL labels rule-providers that carry no downloadable URL (file / inline providers).
const providerLabelNoURL = "无下载地址"

// unsupportedProvidersSummary builds the single headline warning for rule-providers that were dropped
// because sing-box cannot load them, e.g. "订阅中有 3 个规则集格式不受支持（mrs/yaml/text），…".
func unsupportedProvidersSummary(providers map[string]string) string {
	if len(providers) == 0 {
		return ""
	}
	present := map[string]bool{}
	for _, label := range providers {
		present[label] = true
	}
	var formats []string
	for _, label := range []string{"mrs", "yaml", "text", providerLabelNoURL} {
		if present[label] {
			formats = append(formats, label)
		}
	}
	detail := ""
	if len(formats) > 0 {
		detail = "（" + strings.Join(formats, "/") + "）"
	}
	return fmt.Sprintf("订阅中有 %d 个规则集格式不受支持%s，对应分流规则未导入，流量会落到兜底出口", len(providers), detail)
}

// clashProviderFormatLabel names the unsupported rule-provider format (mrs / yaml / text) for warnings.
func clashProviderFormatLabel(rawURL, provFormat string) string {
	lowerURL := strings.ToLower(strings.TrimSpace(rawURL))
	if idx := strings.IndexAny(lowerURL, "?#"); idx >= 0 {
		lowerURL = lowerURL[:idx]
	}
	switch {
	case strings.HasSuffix(lowerURL, ".mrs"):
		return "mrs"
	case strings.HasSuffix(lowerURL, ".yaml"), strings.HasSuffix(lowerURL, ".yml"):
		return "yaml"
	case strings.HasSuffix(lowerURL, ".txt"), strings.HasSuffix(lowerURL, ".list"):
		return "text"
	}
	switch strings.ToLower(strings.TrimSpace(provFormat)) {
	case "mrs":
		return "mrs"
	case "yaml", "yml":
		return "yaml"
	case "text", "txt", "list":
		return "text"
	}
	return ""
}

func clashProviderFormat(rawURL, provFormat string) (string, bool) {
	lowerURL := strings.ToLower(strings.TrimSpace(rawURL))
	if idx := strings.IndexAny(lowerURL, "?#"); idx >= 0 {
		lowerURL = lowerURL[:idx]
	}
	switch {
	case strings.HasSuffix(lowerURL, ".srs"):
		return "binary", true
	case strings.HasSuffix(lowerURL, ".json"):
		return "source", true
	case strings.HasSuffix(lowerURL, ".mrs"),
		strings.HasSuffix(lowerURL, ".yaml"),
		strings.HasSuffix(lowerURL, ".yml"),
		strings.HasSuffix(lowerURL, ".txt"),
		strings.HasSuffix(lowerURL, ".list"):
		return "", false
	}
	switch strings.ToLower(strings.TrimSpace(provFormat)) {
	case "binary", "srs":
		return "binary", true
	case "json", "source":
		return "source", true
	case "mrs", "yaml", "yml", "text", "txt", "list":
		return "", false
	default:
		return "binary", true
	}
}

func splitRuleParts(line string) []string {
	parts := strings.Split(line, ",")
	for i := range parts {
		parts[i] = strings.TrimSpace(parts[i])
	}
	return parts
}

func extractClashRuleTarget(rest []string) string {
	// Rule options like "no-resolve", "src" appear after the target.
	for _, p := range rest {
		if p == "" {
			continue
		}
		switch strings.ToLower(p) {
		case "no-resolve", "src", "extended-matching", "pre-matching":
			continue
		default:
			return p
		}
	}
	if len(rest) > 0 {
		return rest[0]
	}
	return ""
}

func sanitizeParsedGroups(groups []model.LineGroup, active map[string]bool, lineIDByName map[string]string, addWarning func(string)) []model.LineGroup {
	validLineIDs := map[string]bool{}
	for _, id := range lineIDByName {
		validLineIDs[id] = true
	}

	// Remove references to dropped groups
	for i := range groups {
		var filtered []string
		for _, m := range groups[i].Members {
			if m == model.LineDirect || validLineIDs[m] || active[m] {
				filtered = append(filtered, m)
			}
		}
		groups[i].Members = filtered
	}

	// Break cycles using DFS
	idxByID := map[string]int{}
	for i, g := range groups {
		idxByID[g.ID] = i
	}
	state := map[string]int{}
	var dfs func(id string)
	dfs = func(id string) {
		state[id] = 1
		idx, ok := idxByID[id]
		if !ok {
			state[id] = 2
			return
		}
		var clean []string
		for _, mem := range groups[idx].Members {
			if _, isGrp := idxByID[mem]; isGrp {
				if state[mem] == 1 {
					addWarning(fmt.Sprintf("已自动打破线路组循环引用：「%s」不再包含「%s」", groups[idx].Name, groups[idxByID[mem]].Name))
					continue
				}
				if state[mem] == 0 {
					dfs(mem)
				}
			}
			clean = append(clean, mem)
		}
		groups[idx].Members = clean
		state[id] = 2
	}
	for _, g := range groups {
		if state[g.ID] == 0 {
			dfs(g.ID)
		}
	}

	// A group that follows its source always has the source's nodes, whatever its static members.
	isEmpty := func(g model.LineGroup) bool {
		return len(g.Members) == 0 && g.FollowSourceID == ""
	}

	// Iteratively prune dangling group references and drop newly empty groups until fixed point.
	dropped := make(map[string]bool, len(groups))
	for {
		survivingGroupIDs := make(map[string]bool, len(groups))
		for _, g := range groups {
			if !isEmpty(g) {
				survivingGroupIDs[g.ID] = true
			}
		}
		changed := false
		for i := range groups {
			if isEmpty(groups[i]) {
				if !dropped[groups[i].ID] {
					dropped[groups[i].ID] = true
					addWarning(fmt.Sprintf("线路组「%s」成员为空，已跳过", groups[i].Name))
				}
				continue
			}
			filtered := make([]string, 0, len(groups[i].Members))
			for _, m := range groups[i].Members {
				if m == model.LineDirect || validLineIDs[m] || survivingGroupIDs[m] {
					filtered = append(filtered, m)
				}
			}
			if len(filtered) != len(groups[i].Members) {
				groups[i].Members = filtered
				if isEmpty(groups[i]) {
					changed = true
				}
			}
			if isEmpty(groups[i]) && !dropped[groups[i].ID] {
				dropped[groups[i].ID] = true
				addWarning(fmt.Sprintf("线路组「%s」成员为空，已跳过", groups[i].Name))
			}
		}
		if !changed {
			break
		}
	}

	var out []model.LineGroup
	for _, g := range groups {
		if isEmpty(g) {
			continue
		}
		if g.Mode == model.GroupModeSelector {
			found := g.FollowSourceID != "" && validLineIDs[g.Selected]
			for _, m := range g.Members {
				if m == g.Selected {
					found = true
					break
				}
			}
			if !found {
				g.Selected = ""
				if len(g.Members) > 0 {
					g.Selected = g.Members[0]
				}
			}
		}
		out = append(out, g)
	}
	return out
}

func convertClashProxy(pm map[string]any, sourceID, name, typ string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, string) {
	server := strings.TrimSpace(mapStr(pm, "server"))
	port := mapPort(pm, "port")

	switch typ {
	case "ss", "shadowsocks":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("Shadowsocks 节点「%s」缺少服务器或端口，已跳过", name)
		}
		lineID := tracker.lineID(name, model.LineTypeShadowsocks)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeShadowsocks,
			Server:     server,
			ServerPort: port,
			Method:     compiler.NormalizeShadowsocksMethod(mapStr(pm, "cipher")),
			UDPOverTCP: mapBool(pm, "udp-over-tcp"),
			Multiplex:  extractClashMultiplex(pm),
		}
		if pw := mapStr(pm, "password"); pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		plugin, pluginOpts := extractClashSSPlugin(pm)
		ln.Plugin = plugin
		ln.PluginOpts = pluginOpts
		return ln, true, ""

	case "trojan":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("Trojan 节点「%s」缺少服务器或端口，已跳过", name)
		}
		transport, unsupported := extractClashTransport(pm)
		if unsupported != "" {
			return model.Line{}, false, unsupportedClashTransportWarning(name, unsupported)
		}
		lineID := tracker.lineID(name, model.LineTypeTrojan)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeTrojan,
			Server:     server,
			ServerPort: port,
			TLS:        extractClashTLS(pm, true),
			Transport:  transport,
			Multiplex:  extractClashMultiplex(pm),
		}
		if pw := mapStr(pm, "password"); pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		return ln, true, ""

	case "vmess":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("VMess 节点「%s」缺少服务器或端口，已跳过", name)
		}
		uuid := strings.TrimSpace(mapStr(pm, "uuid"))
		if uuid == "" {
			return model.Line{}, false, fmt.Sprintf("VMess 节点「%s」缺少 UUID，已跳过", name)
		}
		transport, unsupported := extractClashTransport(pm)
		if unsupported != "" {
			return model.Line{}, false, unsupportedClashTransportWarning(name, unsupported)
		}
		lineID := tracker.lineID(name, model.LineTypeVMess)
		ref := "cred:" + lineID
		creds[ref] = uuid
		ln := model.Line{
			ID:            lineID,
			Name:          name,
			SourceID:      sourceID,
			Type:          model.LineTypeVMess,
			Server:        server,
			ServerPort:    port,
			CredentialRef: ref,
			AlterID:       mapInt(pm, "alterId", "alter_id"),
			Security:      firstNonEmptyStr(mapStr(pm, "cipher"), "auto"),
			UDPOverTCP:    mapBool(pm, "udp-over-tcp"),
			TLS:           extractClashTLS(pm, false),
			Transport:     transport,
			Multiplex:     extractClashMultiplex(pm),
		}
		if pe := mapStr(pm, "packet-encoding"); pe != "" {
			ln.Extra = map[string]any{"packet_encoding": pe}
		}
		return ln, true, ""

	case "vless":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("VLESS 节点「%s」缺少服务器或端口，已跳过", name)
		}
		uuid := strings.TrimSpace(mapStr(pm, "uuid"))
		if uuid == "" {
			return model.Line{}, false, fmt.Sprintf("VLESS 节点「%s」缺少 UUID，已跳过", name)
		}
		transport, unsupported := extractClashTransport(pm)
		if unsupported != "" {
			return model.Line{}, false, unsupportedClashTransportWarning(name, unsupported)
		}
		lineID := tracker.lineID(name, model.LineTypeVLESS)
		ref := "cred:" + lineID
		creds[ref] = uuid
		ln := model.Line{
			ID:            lineID,
			Name:          name,
			SourceID:      sourceID,
			Type:          model.LineTypeVLESS,
			Server:        server,
			ServerPort:    port,
			CredentialRef: ref,
			Flow:          mapStr(pm, "flow"),
			TLS:           extractClashTLS(pm, false),
			Transport:     transport,
			Multiplex:     extractClashMultiplex(pm),
		}
		if pe := mapStr(pm, "packet-encoding"); pe != "" {
			ln.Extra = map[string]any{"packet_encoding": pe}
		}
		return ln, true, ""

	case "hysteria2":
		hop, hopWarn := hysteria2PortHopping(name, mapStr(pm, "ports"), mapStr(pm, "hop-interval"))
		if port == 0 && hop != nil {
			// Mihomo lets a port-hopping node leave out port; the first hopping port stands in.
			port = hysteria2FirstPort(hop)
		}
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("Hysteria2 节点「%s」缺少服务器或端口，已跳过", name)
		}
		lineID := tracker.lineID(name, model.LineTypeHysteria2)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeHysteria2,
			Server:     server,
			ServerPort: port,
			UpMbps:     parseBandwidthMbps(pm["up"]),
			DownMbps:   parseBandwidthMbps(pm["down"]),
			ObfsType:   mapStr(pm, "obfs"),
			TLS:        extractClashTLS(pm, true),
		}
		if pw := mapStr(pm, "password"); pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		if obfsPw := mapStr(pm, "obfs-password"); obfsPw != "" {
			obfsRef := "cred:" + lineID + ":obfs"
			creds[obfsRef] = obfsPw
			ln.ObfsPasswordRef = obfsRef
		}
		if hop != nil {
			ln.Extra = hop
		}
		return ln, true, hopWarn

	case "tuic":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("TUIC 节点「%s」缺少服务器或端口，已跳过", name)
		}
		uuid := strings.TrimSpace(mapStr(pm, "uuid"))
		pw := mapStr(pm, "password")
		if uuid == "" && pw == "" {
			return model.Line{}, false, fmt.Sprintf("TUIC 节点「%s」缺少 UUID，已跳过", name)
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
			CongestionControl: mapStr(pm, "congestion-controller"),
			UDPRelayMode:      compiler.NormalizeTUICUDPRelayMode(mapStr(pm, "udp-relay-mode")),
			ZeroRTTHandshake:  mapBool(pm, "reduce-rtt"),
			TLS:               extractClashTLS(pm, true),
		}
		if pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		} else if uuid != "" {
			ref := "cred:" + lineID
			creds[ref] = uuid
			ln.CredentialRef = ref
			ln.UUID = ""
		}
		return ln, true, ""

	case "anytls":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("AnyTLS 节点「%s」缺少服务器或端口，已跳过", name)
		}
		lineID := tracker.lineID(name, model.LineTypeAnyTLS)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeAnyTLS,
			Server:     server,
			ServerPort: port,
			TLS:        extractClashTLS(pm, true),
		}
		if pw := mapStr(pm, "password"); pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		extra := map[string]any{}
		if v := mapInt(pm, "idle-session-check-interval"); v > 0 {
			if v < 6 {
				v = 30
			}
			extra["idle_session_check_interval"] = fmt.Sprintf("%ds", v)
		}
		if v := mapInt(pm, "idle-session-timeout"); v > 0 {
			if v < 6 {
				v = 30
			}
			extra["idle_session_timeout"] = fmt.Sprintf("%ds", v)
		}
		if v := mapInt(pm, "min-idle-session"); v > 0 {
			extra["min_idle_session"] = v
		}
		if len(extra) > 0 {
			ln.Extra = extra
		}
		return ln, true, ""

	case "socks5", "socks":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("SOCKS5 节点「%s」缺少服务器或端口，已跳过", name)
		}
		lineID := tracker.lineID(name, model.LineTypeSOCKS)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeSOCKS,
			Server:     server,
			ServerPort: port,
			Username:   mapStr(pm, "username"),
		}
		if pw := mapStr(pm, "password"); pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		// The line is imported as plain SOCKS, as the warning says: it carries no TLS settings the
		// engine would not use anyway.
		var warn string
		if tlsOpts := extractClashTLS(pm, false); tlsOpts != nil && tlsOpts.Enabled {
			warn = socksTLSWarning(name)
		}
		return ln, true, warn

	case "http":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("HTTP 节点「%s」缺少服务器或端口，已跳过", name)
		}
		lineID := tracker.lineID(name, model.LineTypeHTTP)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeHTTP,
			Server:     server,
			ServerPort: port,
			Username:   mapStr(pm, "username"),
			TLS:        extractClashTLS(pm, false),
		}
		if pw := mapStr(pm, "password"); pw != "" {
			ref := "cred:" + lineID
			creds[ref] = pw
			ln.CredentialRef = ref
		}
		return ln, true, ""

	case "wireguard":
		lineID := tracker.lineID(name, model.LineTypeWireGuard)
		var localAddrs []string
		if ip4 := strings.TrimSpace(mapStr(pm, "ip")); ip4 != "" {
			if c := ensureCIDRMask(ip4, false); isValidIPOrPrefix(c) {
				localAddrs = append(localAddrs, c)
			}
		}
		if ip6 := strings.TrimSpace(mapStr(pm, "ipv6")); ip6 != "" {
			if c := ensureCIDRMask(ip6, true); isValidIPOrPrefix(c) {
				localAddrs = append(localAddrs, c)
			}
		}
		privKey := strings.TrimSpace(mapStr(pm, "private-key"))
		if len(localAddrs) == 0 || privKey == "" {
			return model.Line{}, false, fmt.Sprintf("WireGuard 节点「%s」缺少有效 ip 或 private-key，已跳过", name)
		}
		privRef := "cred:" + lineID
		creds[privRef] = privKey

		var wgWarn string
		reservedOf := func(m map[string]any) []uint8 {
			reserved, ok := clashReservedBytes(m["reserved"])
			if !ok {
				wgWarn = fmt.Sprintf("WireGuard 节点「%s」的 reserved 无法解析（应为 3 个字节的数组或 base64 字符串），已忽略", name)
			}
			return reserved
		}
		// persistent-keepalive is a node-level field in Clash and applies to every peer.
		keepaliveOf := func(m map[string]any) uint16 {
			for _, src := range []map[string]any{m, pm} {
				if v := mapInt(src, "persistent-keepalive"); v > 0 && v <= 65535 {
					return uint16(v)
				}
			}
			return 0
		}

		var peers []model.WireGuardPeer
		if rawPeers, ok := pm["peers"].([]any); ok && len(rawPeers) > 0 {
			for idx, rp := range rawPeers {
				pMap, ok := rp.(map[string]any)
				if !ok {
					continue
				}
				pServer := strings.TrimSpace(mapStr(pMap, "server"))
				pPort := mapPort(pMap, "port")
				pub := strings.TrimSpace(mapStr(pMap, "public-key"))
				if pServer == "" || pPort == 0 || pub == "" {
					continue
				}
				peer := model.WireGuardPeer{
					Server:              pServer,
					ServerPort:          pPort,
					PublicKey:           pub,
					AllowedIPs:          filterValidIPOrPrefixes(mapStrSlice(pMap, "allowed-ips")),
					Reserved:            reservedOf(pMap),
					PersistentKeepalive: keepaliveOf(pMap),
				}
				if psk := strings.TrimSpace(mapStr(pMap, "pre-shared-key")); psk != "" {
					pskRef := fmt.Sprintf("cred:%s:psk:%d", lineID, idx)
					creds[pskRef] = psk
					peer.PreSharedKeyRef = pskRef
				}
				peers = append(peers, peer)
			}
		} else if server != "" && port > 0 {
			if pub := strings.TrimSpace(mapStr(pm, "public-key")); pub != "" {
				peer := model.WireGuardPeer{
					Server:              server,
					ServerPort:          port,
					PublicKey:           pub,
					AllowedIPs:          filterValidIPOrPrefixes(mapStrSlice(pm, "allowed-ips")),
					Reserved:            reservedOf(pm),
					PersistentKeepalive: keepaliveOf(pm),
				}
				if len(peer.AllowedIPs) == 0 {
					peer.AllowedIPs = []string{"0.0.0.0/0", "::/0"}
				}
				if psk := strings.TrimSpace(mapStr(pm, "pre-shared-key")); psk != "" {
					pskRef := fmt.Sprintf("cred:%s:psk", lineID)
					creds[pskRef] = psk
					peer.PreSharedKeyRef = pskRef
				}
				peers = append(peers, peer)
			}
		}
		if len(peers) == 0 {
			return model.Line{}, false, fmt.Sprintf("WireGuard 节点「%s」缺少有效 peer 配置，已跳过", name)
		}
		wgOpts := &model.WireGuardOptions{
			LocalAddress:  localAddrs,
			PrivateKeyRef: privRef,
			Peers:         peers,
		}
		if mtu := mapInt(pm, "mtu"); mtu > 0 {
			wgOpts.MTU = uint32(mtu)
		}
		return model.Line{
			ID:        lineID,
			Name:      name,
			SourceID:  sourceID,
			Type:      model.LineTypeWireGuard,
			WireGuard: wgOpts,
		}, true, wgWarn

	case "ssh":
		if server == "" || port == 0 {
			return model.Line{}, false, fmt.Sprintf("SSH 节点「%s」缺少服务器或端口，已跳过", name)
		}
		password := mapStr(pm, "password")
		privKey := strings.TrimSpace(mapStr(pm, "private-key"))
		passphrase := firstNonEmptyStr(mapStr(pm, "private-key-passphrase"), mapStr(pm, "private_key_passphrase"))
		secret := password
		var warn string
		if privKey != "" {
			// The private key travels as the line's credential, never inside the library. A key
			// file on the provider's machine or a passphrase-protected key cannot be imported.
			unusable := ""
			switch {
			case !strings.Contains(privKey, "-----BEGIN"):
				unusable = "私钥（private-key）是本机文件路径，无法随订阅导入"
			case passphrase != "":
				unusable = "私钥带口令（private-key-passphrase），暂不支持"
			}
			switch {
			case unusable == "":
				secret = privKey + "\n"
				if password != "" {
					warn = fmt.Sprintf("SSH 节点「%s」同时配置了密码与私钥，仅导入私钥", name)
				}
			case password == "":
				return model.Line{}, false, fmt.Sprintf("SSH 节点「%s」的%s，已跳过", name, unusable)
			default:
				warn = fmt.Sprintf("SSH 节点「%s」的%s，仅使用密码登录", name, unusable)
			}
		}
		lineID := tracker.lineID(name, model.LineTypeSSH)
		ln := model.Line{
			ID:         lineID,
			Name:       name,
			SourceID:   sourceID,
			Type:       model.LineTypeSSH,
			Server:     server,
			ServerPort: port,
			Username:   mapStr(pm, "username"),
		}
		if secret != "" {
			ref := "cred:" + lineID
			creds[ref] = secret
			ln.CredentialRef = ref
		}
		extra := map[string]any{}
		if hostKeys := mapStrSlice(pm, "host-key"); len(hostKeys) > 0 {
			extra["host_key"] = hostKeys
		}
		if algos := mapStrSlice(pm, "host-key-algorithms"); len(algos) > 0 {
			extra["host_key_algorithms"] = algos
		}
		if len(extra) > 0 {
			ln.Extra = extra
		}
		return ln, true, warn

	default:
		return model.Line{}, false, fmt.Sprintf("节点「%s」的协议 %s 不受支持，已忽略", name, typ)
	}
}

func extractClashTLS(pm map[string]any, defaultTLS bool) *model.TLSOptions {
	enabled := defaultTLS || mapBool(pm, "tls")
	sni := firstNonEmptyStr(mapStr(pm, "servername"), mapStr(pm, "sni"))
	insecure := mapBool(pm, "skip-cert-verify")
	alpn := mapStrSlice(pm, "alpn")
	fp := mapStr(pm, "client-fingerprint")

	var reality *model.RealityOptions
	if ro, ok := pm["reality-opts"].(map[string]any); ok {
		pk := strings.TrimSpace(mapStr(ro, "public-key"))
		sid := strings.TrimSpace(mapStr(ro, "short-id"))
		if pk != "" || sid != "" {
			enabled = true
			reality = &model.RealityOptions{
				Enabled:   true,
				PublicKey: pk,
				ShortID:   sid,
			}
		}
	}

	if !enabled && sni == "" && !insecure && len(alpn) == 0 && fp == "" && reality == nil {
		return nil
	}
	return &model.TLSOptions{
		Enabled:         enabled,
		ServerName:      sni,
		Insecure:        insecure,
		ALPN:            alpn,
		UTLSFingerprint: fp,
		Reality:         reality,
	}
}

func unsupportedClashTransportWarning(name, transport string) string {
	return (&unsupportedTransportError{node: name, transport: transport}).Error()
}

// extractClashTransport maps the Clash `network` field to transport options. A missing value, "tcp"
// and "raw" mean plain TCP (nil, ""); unsupported is the raw value when it names any other transport
// XDial cannot express (xhttp, kcp, splithttp ...), so the caller can skip the node instead of
// importing it as plain TCP.
func extractClashTransport(pm map[string]any) (tr *model.TransportOptions, unsupported string) {
	netType := strings.ToLower(strings.TrimSpace(mapStr(pm, "network")))
	switch netType {
	case "", "tcp", "raw":
		return nil, ""

	case "ws":
		tr = &model.TransportOptions{Type: "ws"}
		if ws, ok := pm["ws-opts"].(map[string]any); ok {
			tr.Path = mapStr(ws, "path")
			tr.Headers = mapStringMap(ws, "headers")
			if med := mapInt(ws, "max-early-data"); med > 0 {
				tr.MaxEarlyData = uint32(med)
			}
			tr.EarlyDataHeaderName = mapStr(ws, "early-data-header-name")
			if mapBool(ws, "v2ray-http-upgrade") {
				tr.Type = "httpupgrade"
			}
		}

	case "httpupgrade":
		tr = &model.TransportOptions{Type: "httpupgrade"}
		if hu, ok := pm["httpupgrade-opts"].(map[string]any); ok {
			tr.Path = mapStr(hu, "path")
			tr.Headers = mapStringMap(hu, "headers")
			if host := mapStr(hu, "host"); host != "" {
				tr.Host = []string{host}
			}
		} else if ws, ok := pm["ws-opts"].(map[string]any); ok {
			tr.Path = mapStr(ws, "path")
			tr.Headers = mapStringMap(ws, "headers")
		}

	case "grpc":
		tr = &model.TransportOptions{Type: "grpc"}
		if g, ok := pm["grpc-opts"].(map[string]any); ok {
			tr.ServiceName = mapStr(g, "grpc-service-name")
		}

	case "h2":
		tr = &model.TransportOptions{Type: "http"}
		if h2, ok := pm["h2-opts"].(map[string]any); ok {
			tr.Path = mapStr(h2, "path")
			tr.Host = mapStrSlice(h2, "host")
		}

	case "http":
		tr = &model.TransportOptions{Type: "http"}
		if ho, ok := pm["http-opts"].(map[string]any); ok {
			paths := mapStrSlice(ho, "path")
			if len(paths) > 0 {
				tr.Path = paths[0]
			}
			tr.Headers = mapStringMap(ho, "headers")
		}

	default:
		return nil, netType
	}
	return tr, ""
}

func extractClashMultiplex(pm map[string]any) *model.MultiplexOptions {
	smux, ok := pm["smux"].(map[string]any)
	if !ok {
		return nil
	}
	en := mapBool(smux, "enabled")
	proto := mapStr(smux, "protocol")
	mc := mapInt(smux, "max-connections")
	pad := mapBool(smux, "padding")
	if !en && proto == "" && mc == 0 && !pad {
		return nil
	}
	return &model.MultiplexOptions{
		Enabled:        en,
		Protocol:       proto,
		MaxConnections: mc,
		Padding:        pad,
	}
}

func extractClashSSPlugin(pm map[string]any) (string, string) {
	plugin := strings.TrimSpace(mapStr(pm, "plugin"))
	if plugin == "" {
		return "", ""
	}
	if plugin == "obfs" {
		plugin = "obfs-local"
	}
	rawOpts := pm["plugin-opts"]
	if rawOpts == nil {
		return plugin, ""
	}
	if s, ok := rawOpts.(string); ok {
		return plugin, strings.TrimSpace(s)
	}
	om, ok := rawOpts.(map[string]any)
	if !ok || len(om) == 0 {
		return plugin, ""
	}
	keys := make([]string, 0, len(om))
	for k := range om {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	var parts []string
	for _, k := range keys {
		v := om[k]
		if plugin == "obfs-local" {
			if k == "mode" {
				parts = append(parts, "obfs="+fmt.Sprint(v))
				continue
			}
			if k == "host" {
				parts = append(parts, "obfs-host="+fmt.Sprint(v))
				continue
			}
		}
		switch val := v.(type) {
		case bool:
			if val {
				parts = append(parts, k)
			}
		default:
			s := strings.TrimSpace(fmt.Sprint(val))
			if s != "" {
				parts = append(parts, k+"="+s)
			}
		}
	}
	return plugin, strings.Join(parts, ";")
}

// hysteria2PortHopping returns the extra options of a Hysteria2 line that hops between ports, or nil
// when ports lists none: server_ports in sing-box's "start:end" form, and hop_interval /
// hop_interval_max from interval, given in seconds ("30") or as a range of seconds ("30-60", Mihomo's
// hop-interval). sing-box (sing-quic hysteria.NewHopConn) refuses an interval under 5 seconds only
// when it dials, so a shorter one is raised to 5 seconds, as Mihomo does; an empty interval leaves
// the engine's default (30 seconds). A ports value of which nothing could be read is reported.
func hysteria2PortHopping(lineName, ports, interval string) (map[string]any, string) {
	serverPorts := normalizeHysteria2ServerPorts(ports)
	if len(serverPorts) == 0 {
		if strings.TrimSpace(ports) != "" {
			return nil, fmt.Sprintf("Hysteria2 节点「%s」的端口跳跃设置 %s 无法识别，已忽略，该节点只用主端口连接", lineName, ports)
		}
		return nil, ""
	}
	extra := map[string]any{"server_ports": serverPorts}
	seconds := func(s string) int {
		n, err := strconv.Atoi(strings.TrimSuffix(strings.TrimSpace(s), "s"))
		if err != nil || n <= 0 {
			return 0
		}
		return max(n, 5)
	}
	lo, hi, isRange := strings.Cut(strings.TrimSpace(interval), "-")
	start := seconds(lo)
	end := start
	if isRange {
		end = seconds(hi)
	}
	if start > 0 {
		extra["hop_interval"] = fmt.Sprintf("%ds", start)
		if end > start {
			extra["hop_interval_max"] = fmt.Sprintf("%ds", end)
		}
	}
	return extra, ""
}

// hysteria2FirstPort returns the first port of the server_ports of a hysteria2PortHopping result.
func hysteria2FirstPort(hop map[string]any) uint16 {
	ports, _ := hop["server_ports"].([]string)
	if len(ports) == 0 {
		return 0
	}
	first, _, _ := strings.Cut(ports[0], ":")
	p, err := strconv.Atoi(first)
	if err != nil || p <= 0 || p > 65535 {
		return 0
	}
	return uint16(p)
}

// normalizeHysteria2ServerPorts turns a list of ports and port ranges ("443", "20000-30000")
// separated by commas, semicolons (Surge) or slashes into sing-box's "start:end" ranges.
func normalizeHysteria2ServerPorts(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	var out []string
	for _, token := range strings.FieldsFunc(raw, func(r rune) bool { return r == ',' || r == ';' || r == '/' }) {
		t := strings.TrimSpace(token)
		if t == "" {
			continue
		}
		if strings.Contains(t, "-") && !strings.Contains(t, ":") {
			t = strings.Replace(t, "-", ":", 1)
		}
		if p, err := strconv.Atoi(t); err == nil && p > 0 && p <= 65535 {
			t = fmt.Sprintf("%d:%d", p, p)
		}
		if model.IsValidPortRange(t) {
			out = append(out, t)
		}
	}
	return out
}

func isValidIPOrPrefix(s string) bool {
	s = strings.TrimSpace(s)
	if s == "" {
		return false
	}
	if _, err := netip.ParsePrefix(s); err == nil {
		return true
	}
	_, err := netip.ParseAddr(s)
	return err == nil
}

func filterValidIPOrPrefixes(items []string) []string {
	var out []string
	for _, item := range items {
		trimmed := strings.TrimSpace(item)
		if isValidIPOrPrefix(trimmed) {
			out = append(out, trimmed)
		}
	}
	return out
}

func ensureCIDRMask(addr string, isV6 bool) string {
	if strings.Contains(addr, "/") {
		return addr
	}
	if p, err := netip.ParseAddr(addr); err == nil {
		if p.Is6() {
			return addr + "/128"
		}
		return addr + "/32"
	}
	if isV6 {
		return addr + "/128"
	}
	return addr + "/32"
}

func mapStr(m map[string]any, key string) string {
	v, ok := m[key]
	if !ok || v == nil {
		return ""
	}
	switch x := v.(type) {
	case string:
		return x
	case int, int64, float64, bool:
		return fmt.Sprint(x)
	}
	return ""
}

func mapInt(m map[string]any, keys ...string) int {
	for _, k := range keys {
		if v, ok := m[k]; ok && v != nil {
			if n := mapIntVal(v); n != 0 {
				return n
			}
		}
	}
	return 0
}

func mapIntVal(v any) int {
	switch x := v.(type) {
	case int:
		return x
	case int64:
		return int(x)
	case float64:
		return int(x)
	case string:
		n, _ := strconv.Atoi(strings.TrimSpace(x))
		return n
	}
	return 0
}

func mapPort(m map[string]any, key string) uint16 {
	n := mapInt(m, key)
	if n <= 0 || n > 65535 {
		return 0
	}
	return uint16(n)
}

// mapExplicitFalse reports whether key is present and spelled as false (a missing key, or a value
// that is not a boolean, is not an explicit false).
func mapExplicitFalse(m map[string]any, key string) bool {
	switch x := m[key].(type) {
	case bool:
		return !x
	case string:
		switch strings.ToLower(strings.TrimSpace(x)) {
		case "false", "0", "no", "off":
			return true
		}
	case int:
		return x == 0
	}
	return false
}

func mapBool(m map[string]any, key string) bool {
	v, ok := m[key]
	if !ok || v == nil {
		return false
	}
	switch x := v.(type) {
	case bool:
		return x
	case string:
		b, _ := strconv.ParseBool(strings.TrimSpace(x))
		return b
	case int:
		return x != 0
	}
	return false
}

func mapStrSlice(m map[string]any, key string) []string {
	v, ok := m[key]
	if !ok || v == nil {
		return nil
	}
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
			if s := strings.TrimSpace(fmt.Sprint(item)); s != "" && item != nil {
				out = append(out, s)
			}
		}
		return out
	}
	return nil
}

// clashReservedBytes reads a WireGuard `reserved` value, which Clash accepts as a byte array
// ([209, 98, 59]) or as the base64 of those three bytes ("U4An"). ok is false when a value is
// present but is neither.
func clashReservedBytes(v any) (reserved []uint8, ok bool) {
	switch x := v.(type) {
	case nil:
		return nil, true
	case []any:
		for _, item := range x {
			n := mapIntVal(item)
			if n >= 0 && n <= 255 {
				reserved = append(reserved, uint8(n))
			}
		}
		return reserved, true
	case string:
		s := strings.TrimSpace(x)
		if s == "" {
			return nil, true
		}
		if decoded, err := decodeBase64Flexible(s); err == nil && len(decoded) == 3 {
			return decoded, true
		}
		// Some generators write the array as a plain "209,98,59" string.
		if parts := strings.Split(s, ","); len(parts) == 3 {
			for _, part := range parts {
				n, err := strconv.Atoi(strings.TrimSpace(part))
				if err != nil || n < 0 || n > 255 {
					return nil, false
				}
				reserved = append(reserved, uint8(n))
			}
			return reserved, true
		}
		return nil, false
	}
	return nil, false
}

func mapStringMap(m map[string]any, key string) map[string]string {
	raw, ok := m[key].(map[string]any)
	if !ok || len(raw) == 0 {
		return nil
	}
	out := map[string]string{}
	for k, v := range raw {
		switch x := v.(type) {
		case string:
			out[k] = x
		case []any:
			if len(x) > 0 && x[0] != nil {
				out[k] = fmt.Sprint(x[0])
			}
		default:
			if v != nil {
				out[k] = fmt.Sprint(v)
			}
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func parseIntervalSeconds(v any) int {
	switch x := v.(type) {
	case int:
		return x
	case int64:
		return int(x)
	case float64:
		return int(x)
	case string:
		s := strings.TrimSuffix(strings.TrimSpace(strings.ToLower(x)), "s")
		n, _ := strconv.Atoi(s)
		return n
	}
	return 0
}

func firstNonEmptyStr(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
