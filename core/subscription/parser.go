package subscription

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
	"unicode"

	"github.com/kafeifei/xdial/core/model"
)

type ParseOptions struct {
	SourceID   string
	SourceName string
	SourceURL  string
	LinesOnly  bool // 为 true 时只导入节点并生成默认选择组，忽略订阅内的分流规则
}

type ParseResult struct {
	Source      model.Source      `json:"source"`
	Lines       []model.Line      `json:"lines"`
	Groups      []model.LineGroup `json:"groups,omitempty"`
	RuleSets    []model.RuleSet   `json:"rule_sets,omitempty"`
	Scenario    *model.Scenario   `json:"scenario,omitempty"`
	Credentials model.Credentials `json:"credentials"`

	// defaultGroups marks Groups as the generic selector / urltest pair built by buildDefaultGroups
	// (lines-only parse, or a subscription without usable proxy groups) rather than groups the
	// subscription itself defines. A repeated import never adds them to a source that already has groups.
	defaultGroups bool

	// pendingGroupDetours lists front proxies that name a proxy group the subscription declares but
	// this (lines-only) parse did not import. The merge points those lines at the group when the
	// library already holds it; Parse itself turns what is left into import warnings.
	pendingGroupDetours []pendingGroupDetour

	// legacyRuleSetNames maps each generated inline rule set ID to the name earlier builds gave it
	// ("订阅规则 -> <exit> (#n)"), so that a later merge can rename the ones nobody has renamed.
	legacyRuleSetNames map[string]string

	// notes say what the parse did that needs no attention: the information entries a provider
	// lists as nodes (remaining traffic, expiry date …), which are left out. See Notes.
	notes []string
}

// Notes are what the parse has to say that needs no attention, such as the remaining traffic and
// expiry date a provider lists as nodes (which are not imported). Unlike Source.ImportWarnings they
// are not stored with the source; a merge reports them in MergeReport.Notes.
func (r *ParseResult) Notes() []string {
	if r == nil {
		return nil
	}
	return r.notes
}

// pendingGroupDetour is a front proxy (Clash dialer-proxy / Surge underlying-proxy) whose target is
// a declared proxy group that is not part of the parse result.
type pendingGroupDetour struct {
	lineID    string
	lineName  string
	groupID   string
	groupName string
}

// maxSourceIDLen is the longest source ID the model accepts (see model.Library.Validate).
const maxSourceIDLen = 128

var lanCIDRs = []string{
	"10.0.0.0/8",
	"172.16.0.0/12",
	"192.168.0.0/16",
	"127.0.0.0/8",
	"100.64.0.0/10",
	"fc00::/7",
	"fe80::/10",
}

// DefaultGeoIPRuleSetURL returns the canonical remote .srs URL for a GeoIP country code.
func DefaultGeoIPRuleSetURL(countryCode string) string {
	return fmt.Sprintf("https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-%s.srs", strings.ToLower(strings.TrimSpace(countryCode)))
}

// LANCIDRs returns a copy of the standard private/LAN CIDR list used for GEOIP,LAN expansion.
func LANCIDRs() []string {
	return append([]string(nil), lanCIDRs...)
}

// Parse auto-detects Clash/Mihomo YAML, Surge configuration, or URI/Base64 subscription
// content and converts it into canonical XDial v3 structures.
//
// opts.SourceID names a NEW source: a value that is not a valid ID is normalized (and an empty one
// is derived from the URL or the name). Callers that update a source which is already in the library
// must go through ImportAndApply / RefreshWithWarnings, which keep the existing ID verbatim.
func Parse(content []byte, opts ParseOptions) (*ParseResult, error) {
	res, err := parseWithSourceID(content, opts, normalizeSourceID(opts))
	if err != nil {
		return nil, err
	}
	res.flushPendingGroupDetours()
	return res, nil
}

// parseForMerge is Parse for the callers that merge the result into lib themselves. A source that is
// already in lib keeps its ID exactly as stored: re-normalizing it (let alone truncating it) would
// attach the parsed lines to a different source ID than the one being updated. Front proxies that
// point at a group the parse did not import stay pending, for the merge to resolve against lib.
func parseForMerge(lib *model.Library, content []byte, opts ParseOptions) (*ParseResult, error) {
	if id := opts.SourceID; id != "" && lib != nil {
		for _, existing := range lib.Sources {
			if existing.ID == id {
				return parseWithSourceID(content, opts, id)
			}
		}
	}
	return parseWithSourceID(content, opts, normalizeSourceID(opts))
}

// nodeSwitches are the per-node switches of a Clash or Surge node that sing-box has a dial option for.
type nodeSwitches struct {
	tfo   bool // TCP Fast Open (TFO): dial option tcp_fast_open
	mptcp bool // Multipath TCP: dial option tcp_multi_path
	noUDP bool // the node may not carry UDP: network "tcp"
}

// applyNodeSwitches carries sw over to ln. TCP Fast Open and Multipath TCP only concern the
// protocols that dial their server over TCP (not Hysteria2, TUIC or WireGuard, which use UDP);
// AnyTLS refuses TCP Fast Open, which is reported. "No UDP" is honoured by the protocols whose
// sing-box outbound takes a network list and whose UDP relay Clash and Surge let a node switch off
// (Shadowsocks, VMess, VLESS, Trojan, SOCKS); HTTP and SSH carry no UDP anyway. format names the
// subscription format in the warning.
func applyNodeSwitches(ln *model.Line, sw nodeSwitches, format string) string {
	var warn string
	setExtra := func(key string) {
		if ln.Extra == nil {
			ln.Extra = map[string]any{}
		}
		ln.Extra[key] = true
	}
	switch ln.Type {
	case model.LineTypeShadowsocks, model.LineTypeVMess, model.LineTypeVLESS, model.LineTypeTrojan,
		model.LineTypeSOCKS, model.LineTypeHTTP, model.LineTypeSSH, model.LineTypeAnyTLS:
		if sw.tfo {
			if ln.Type == model.LineTypeAnyTLS {
				warn = fmt.Sprintf("%s 节点「%s」开启了 TCP 快速打开（TFO），AnyTLS 与它不兼容，已忽略这一项", format, ln.Name)
			} else {
				setExtra("tcp_fast_open")
			}
		}
		if sw.mptcp {
			setExtra("tcp_multi_path")
		}
	}
	if sw.noUDP {
		switch ln.Type {
		case model.LineTypeShadowsocks, model.LineTypeVMess, model.LineTypeVLESS, model.LineTypeTrojan, model.LineTypeSOCKS:
			ln.Network = "tcp"
		}
	}
	return warn
}

// flushPendingGroupDetours gives up on the front proxies that are still pending and reports them.
func (res *ParseResult) flushPendingGroupDetours() {
	for _, p := range res.pendingGroupDetours {
		res.Source.ImportWarnings = append(res.Source.ImportWarnings, fmt.Sprintf(
			"节点「%s」的前置代理是线路组「%s」，仅导入节点时不会导入线路组，已忽略前置代理，该节点将直接连接", p.lineName, p.groupName))
	}
	res.pendingGroupDetours = nil
}

func parseWithSourceID(content []byte, opts ParseOptions, sourceID string) (*ParseResult, error) {
	trimmed := bytes.TrimPrefix(content, []byte("\xef\xbb\xbf"))
	trimmed = bytes.TrimSpace(trimmed)
	if len(trimmed) == 0 {
		return nil, errors.New("订阅内容为空")
	}

	sourceName := strings.TrimSpace(opts.SourceName)
	if sourceName == "" {
		sourceName = "订阅导入"
	}

	src := model.Source{
		ID:   sourceID,
		Name: sourceName,
		Kind: model.SourceSubscription,
		URL:  strings.TrimSpace(opts.SourceURL),
	}
	if src.URL == "" {
		src.Kind = model.SourceImported
	}

	text := string(trimmed)

	// 1. Surge INI format check
	if isSurgeConfig(text) {
		return parseSurge(text, src, opts)
	}

	// 2. Clash / Mihomo YAML format check
	if looksLikeClashYAML(text) {
		res, ok, err := parseClashYAML(trimmed, src, opts)
		if err != nil {
			return nil, err
		}
		if ok {
			return res, nil
		}
	}

	// 3. URI list or Base64-encoded URI list
	return parseURISubscription(text, src, opts)
}

// normalizeSourceID derives the ID of a new source. A caller-supplied ID that the model accepts is
// kept as it is (the model allows up to maxSourceIDLen characters).
func normalizeSourceID(opts ParseOptions) string {
	if s := strings.TrimSpace(opts.SourceID); s != "" {
		return sanitizeID(s, "sub", maxSourceIDLen)
	}
	if u := strings.TrimSpace(opts.SourceURL); u != "" {
		return "sub-" + shortHash(u, 8)
	}
	if n := strings.TrimSpace(opts.SourceName); n != "" {
		slug := sanitizeSlug(n, 24)
		if slug == "" {
			return "sub-" + shortHash(n, 6)
		}
		return slug + "-" + shortHash(n, 6)
	}
	return unnamedImportSourceID
}

// unnamedImportSourceID is the ID of the source content imported without a name or link goes to.
const unnamedImportSourceID = "sub-import"

var nonSlugChars = regexp.MustCompile(`[^a-z0-9]+`)

func sanitizeSlug(s string, maxLen int) string {
	out := strings.Trim(nonSlugChars.ReplaceAllString(strings.ToLower(s), "-"), "-")
	if maxLen > 0 && len(out) > maxLen {
		out = strings.TrimRight(out[:maxLen], "-")
	}
	return out
}

var validIDChar = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)

func sanitizeID(raw, fallbackPrefix string, maxLen int) string {
	if validIDChar.MatchString(raw) && !model.IsReservedTargetID(raw) {
		if maxLen > 0 && len(raw) > maxLen {
			return raw[:maxLen]
		}
		return raw
	}
	slug := sanitizeSlug(raw, maxLen)
	if slug == "" || model.IsReservedTargetID(slug) {
		return fallbackPrefix + "-" + shortHash(raw, 6)
	}
	return slug
}

func shortHash(s string, hexLen int) string {
	sum := sha256.Sum256([]byte(s))
	full := hex.EncodeToString(sum[:])
	if hexLen <= 0 || hexLen >= len(full) {
		return full
	}
	return full[:hexLen]
}

// stableIDTracker allocates deterministic, collision-free IDs within a parse pass.
type stableIDTracker struct {
	sourceID string
	used     map[string]bool
}

func newStableIDTracker(sourceID string) *stableIDTracker {
	return &stableIDTracker{
		sourceID: sourceID,
		used: map[string]bool{
			model.LineDirect: true,
			model.LineBlock:  true,
			"tun-in":         true,
			"mixed-in":       true,
			"dns-direct":     true,
			"dns-bootstrap":  true,
		},
	}
}

// sourceIDSlug is the source part every generated line, group and rule-set ID starts with.
func sourceIDSlug(sourceID string) string {
	srcSlug := sanitizeSlug(sourceID, 20)
	if srcSlug == "" {
		srcSlug = "sub"
	}
	return srcSlug
}

func capGeneratedID(base string) string {
	if len(base) > 120 {
		base = strings.TrimRight(base[:120], "-")
	}
	return base
}

// lineIDBase is the ID of a node before any collision suffix: the source slug, the name and protocol
// slugs, and a hash of all three in full.
func lineIDBase(sourceID, name, proto string) string {
	nameSlug := sanitizeSlug(name, 32)
	protoSlug := sanitizeSlug(proto, 16)
	if protoSlug == "" {
		protoSlug = "node"
	}
	h := shortHash(sourceID+"\x00"+name+"\x00"+proto, 6)
	if nameSlug != "" {
		return capGeneratedID(fmt.Sprintf("%s-%s-%s-%s", sourceIDSlug(sourceID), nameSlug, protoSlug, h))
	}
	return capGeneratedID(fmt.Sprintf("%s-%s-%s", sourceIDSlug(sourceID), protoSlug, h))
}

// groupIDBase is the ID of a proxy group before any collision suffix. The trailing hash covers the
// full source ID and the group name, so it tells apart sources whose IDs share the 20-character slug.
func groupIDBase(sourceID, name string) string {
	nameSlug := sanitizeSlug(name, 32)
	h := shortHash(sourceID+"\x00group\x00"+name, 6)
	if nameSlug != "" {
		return capGeneratedID(fmt.Sprintf("%s-grp-%s-%s", sourceIDSlug(sourceID), nameSlug, h))
	}
	return capGeneratedID(fmt.Sprintf("%s-grp-%s", sourceIDSlug(sourceID), h))
}

func ruleSetIDBase(sourceID, hint string) string {
	hintSlug := sanitizeSlug(hint, 32)
	h := shortHash(sourceID+"\x00rs\x00"+hint, 6)
	if hintSlug != "" {
		return capGeneratedID(fmt.Sprintf("%s-rs-%s-%s", sourceIDSlug(sourceID), hintSlug, h))
	}
	return capGeneratedID(fmt.Sprintf("%s-rs-%s", sourceIDSlug(sourceID), h))
}

// claim hands out base, or base with the first free "-<n>" suffix.
func (t *stableIDTracker) claim(base string) string {
	id := base
	for n := 2; t.used[id]; n++ {
		id = fmt.Sprintf("%s-%d", base, n)
	}
	t.used[id] = true
	return id
}

func (t *stableIDTracker) lineID(name, proto string) string {
	return t.claim(lineIDBase(t.sourceID, name, proto))
}

func (t *stableIDTracker) groupID(name string) string {
	return t.claim(groupIDBase(t.sourceID, name))
}

func (t *stableIDTracker) ruleSetID(hint string) string {
	return t.claim(ruleSetIDBase(t.sourceID, hint))
}

// isGeneratedIDFrom reports whether id is base itself or base with a collision suffix "-<n>".
func isGeneratedIDFrom(id, base string) bool {
	if id == base {
		return true
	}
	rest, ok := strings.CutPrefix(id, base+"-")
	if !ok || rest == "" {
		return false
	}
	for _, r := range rest {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

// generatedIDTail matches the end of every generated line, group and rule-set ID: the 6-character
// hash, optionally followed by a collision suffix.
var generatedIDTail = regexp.MustCompile(`-[0-9a-f]{6}(-[0-9]+)?$`)

// looksGeneratedFor reports whether id has the shape of an ID a parse of sourceID generates for the
// given kind infix ("" for lines, "grp-" for groups, "rs-" for rule sets). It does not need the
// object's name, so it still holds after the user renamed the object.
func looksGeneratedFor(sourceID, kindInfix, id string) bool {
	return strings.HasPrefix(id, sourceIDSlug(sourceID)+"-"+kindInfix) && generatedIDTail.MatchString(id)
}

// StableIDs hands out the IDs a subscription parse gives the lines and groups of one source: the
// same formula and the same collision handling, in the order they are asked for. Code that builds a
// source's lines or groups outside of Parse (the legacy migration) uses it, so that a later refresh
// or repeated import of that source recognizes them as its own instead of replacing them. To get the
// IDs a parse would give, ask for every line first (in subscription order) and then for the groups
// (in declaration order), like the parsers do.
type StableIDs struct {
	tracker *stableIDTracker
}

// NewStableIDs starts the allocation for the source with the given (already final) ID.
func NewStableIDs(sourceID string) *StableIDs {
	return &StableIDs{tracker: newStableIDTracker(sourceID)}
}

// LineID returns the ID a parse gives the node called name whose model line type is lineType.
func (s *StableIDs) LineID(name, lineType string) string {
	return s.tracker.lineID(strings.TrimSpace(name), lineType)
}

// Release gives back an ID handed out for a node that turned out not to be importable after all, the
// way a parse never allocates one for a node it skips.
func (s *StableIDs) Release(id string) {
	delete(s.tracker.used, id)
}

// GroupID returns the ID a parse gives the proxy group called name.
func (s *StableIDs) GroupID(name string) string {
	return s.tracker.groupID(strings.TrimSpace(name))
}

// DefaultGroupIDs returns the IDs of the generic groups a lines-only parse builds for a source
// called sourceName: the selector (named like the source) and the urltest group.
func (s *StableIDs) DefaultGroupIDs(sourceName string) (selectorID, urlTestID string) {
	urlTestID = s.tracker.groupID(defaultURLTestGroupName(sourceName))
	selectorID = s.tracker.groupID(defaultSelectorGroupHashName(sourceName))
	return selectorID, urlTestID
}

// NormalizeSourceID returns the ID a new source asked to be called raw actually gets: raw itself
// when it is a valid source ID, otherwise its normalized form (the same rule Parse applies).
func NormalizeSourceID(raw string) string {
	return normalizeSourceID(ParseOptions{SourceID: raw})
}

func defaultURLTestGroupName(sourceName string) string { return sourceName + " 自动选优" }

// defaultSelectorGroupHashName is what the default selector's ID is derived from; the group itself
// is named like the source.
func defaultSelectorGroupHashName(sourceName string) string { return sourceName + " 节点选择" }

// clone returns an independent tracker with the same allocation state, for dry runs that must not
// influence the IDs handed out afterwards.
func (t *stableIDTracker) clone() *stableIDTracker {
	used := make(map[string]bool, len(t.used))
	for id := range t.used {
		used[id] = true
	}
	return &stableIDTracker{sourceID: t.sourceID, used: used}
}

// scenarioIDSlugLen is how much of the source slug the generated scenario ID carries.
const scenarioIDSlugLen = 32

func (t *stableIDTracker) scenarioID() string {
	return generatedScenarioID(t.sourceID)
}

// generatedScenarioID is the ID of the scenario generated for sourceID. Source IDs whose slug fits
// into scenarioIDSlugLen keep the plain "<slug>-scenario" form; a longer one would be cut to a prefix
// it may share with another source, so those carry a short hash of the full source ID as well.
func generatedScenarioID(sourceID string) string {
	fullSlug := sanitizeSlug(sourceID, 0)
	if len(fullSlug) <= scenarioIDSlugLen {
		return legacyGeneratedScenarioID(sourceID)
	}
	return sanitizeSlug(sourceID, scenarioIDSlugLen) + "-" + shortHash(sourceID, 6) + "-scenario"
}

// legacyGeneratedScenarioID is the form every source used before long source IDs got their hash; it
// is still looked up so a scenario generated by an earlier build is recognized as the source's own.
func legacyGeneratedScenarioID(sourceID string) string {
	srcSlug := sanitizeSlug(sourceID, scenarioIDSlugLen)
	if srcSlug == "" {
		srcSlug = "sub"
	}
	return srcSlug + "-scenario"
}

// ruleAggregator merges adjacent inline rules with the same target into clean RuleSets.
type ruleAggregator struct {
	sourceID    string
	sourceName  string
	tracker     *stableIDTracker
	ruleSets    []model.RuleSet
	scenRules   []model.ScenarioRule
	remoteByID  map[string]string // cacheKey (url) -> ruleSetID
	targetNames map[string]string // target line/group ID -> human-readable display name

	// inlineByName counts the inline rule sets kept so far per name, to number the later ones.
	inlineByName map[string]int
	// legacyNames maps each inline rule set ID to the name earlier builds gave the same segment.
	legacyNames map[string]string

	// Current inline buffer
	curTarget string
	curSeg    int
	curBuf    *model.RuleSet
	seen      map[string]struct{}
	seenPorts map[uint16]struct{}
	segCount  int
}

func newRuleAggregator(sourceID, sourceName string, tracker *stableIDTracker) *ruleAggregator {
	return &ruleAggregator{
		sourceID:     sourceID,
		sourceName:   strings.TrimSpace(sourceName),
		tracker:      tracker,
		remoteByID:   map[string]string{},
		targetNames:  map[string]string{},
		inlineByName: map[string]int{},
		legacyNames:  map[string]string{},
	}
}

func (a *ruleAggregator) registerTargetName(id, name string) {
	id = strings.TrimSpace(id)
	name = strings.TrimSpace(name)
	if id == "" || name == "" {
		return
	}
	if a.targetNames == nil {
		a.targetNames = map[string]string{}
	}
	a.targetNames[id] = name
}

func (a *ruleAggregator) ensureInline(target string) *model.RuleSet {
	if a.curBuf != nil && a.curTarget == target {
		return a.curBuf
	}
	a.flush()
	a.segCount++
	a.curTarget = target
	a.curSeg = a.segCount
	hint := fmt.Sprintf("%s-%d", target, a.segCount)
	a.curBuf = &model.RuleSet{
		ID:       a.tracker.ruleSetID(hint),
		SourceID: a.sourceID,
		Kind:     model.RuleSetInline,
	}
	a.seen = make(map[string]struct{})
	a.seenPorts = make(map[uint16]struct{})
	return a.curBuf
}

// unnamedSourceRuleSetPrefix leads the inline rule set names of a source without a name.
const unnamedSourceRuleSetPrefix = "订阅规则"

// inlineRuleSetName names the next inline rule set that goes to target: "<source> · <exit>" for
// the first one, then "<source> · <exit> 2", "<source> · <exit> 3" …
func (a *ruleAggregator) inlineRuleSetName(target string) string {
	prefix := a.sourceName
	if prefix == "" {
		prefix = unnamedSourceRuleSetPrefix
	}
	exit := target
	switch {
	case a.targetNames[target] != "":
		exit = a.targetNames[target]
	case target == model.LineDirect:
		exit = "直连"
	case target == model.LineBlock:
		exit = "阻断"
	}
	name := prefix + " · " + exit
	a.inlineByName[name]++
	if n := a.inlineByName[name]; n > 1 {
		name += " " + strconv.Itoa(n)
	}
	return name
}

// legacyInlineRuleSetName is the name earlier builds gave the inline rule set of segment seg (the
// running count over all inline segments) that goes to target. A refresh only replaces a name that
// still reads exactly like this; any other name is the user's.
func (a *ruleAggregator) legacyInlineRuleSetName(target string, seg int) string {
	exit := target
	if n := a.targetNames[target]; n != "" {
		exit = n
	}
	return fmt.Sprintf("订阅规则 -> %s (#%d)", exit, seg)
}

func (a *ruleAggregator) flush() {
	if a.curBuf == nil {
		return
	}
	rs := *a.curBuf
	a.curBuf = nil
	a.seen = nil
	a.seenPorts = nil
	target := a.curTarget
	a.curTarget = ""

	if !rs.HasDomainConditions() && !rs.HasIPConditions() && len(rs.Ports) == 0 && len(rs.PortRanges) == 0 {
		return
	}
	// Named once kept, so that a segment left empty does not leave a gap in the numbering.
	rs.Name = a.inlineRuleSetName(target)
	a.legacyNames[rs.ID] = a.legacyInlineRuleSetName(target, a.curSeg)
	a.ruleSets = append(a.ruleSets, rs)
	a.scenRules = append(a.scenRules, model.ScenarioRule{
		RuleSetID: rs.ID,
		LineID:    target,
	})
}

func (a *ruleAggregator) addInlineRule(ruleType, value, target string, addWarning func(string)) {
	ruleType = strings.ToUpper(strings.TrimSpace(ruleType))
	value = strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Cc, r) || unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, value))
	if value == "" {
		return
	}

	switch ruleType {
	case "DOMAIN":
		rs := a.ensureInline(target)
		a.appendUniqueStr("domain", &rs.Domains, value)
	case "DOMAIN-SUFFIX":
		rs := a.ensureInline(target)
		a.appendUniqueStr("domain_suffix", &rs.DomainSuffixes, value)
	case "DOMAIN-KEYWORD":
		rs := a.ensureInline(target)
		a.appendUniqueStr("domain_keyword", &rs.DomainKeywords, value)
	case "DOMAIN-REGEX":
		if _, err := regexp.Compile(value); err != nil {
			addWarning(fmt.Sprintf("已忽略无效正则规则 %s（%v）", value, err))
			return
		}
		rs := a.ensureInline(target)
		a.appendUniqueStr("domain_regex", &rs.DomainRegexes, value)
	case "IP-CIDR", "IP-CIDR6":
		if _, err := netip.ParsePrefix(value); err != nil {
			if _, addrErr := netip.ParseAddr(value); addrErr != nil {
				addWarning(fmt.Sprintf("已忽略无效 IP/CIDR 规则 %s", value))
				return
			}
		}
		rs := a.ensureInline(target)
		a.appendUniqueStr("ip_cidr", &rs.IPCIDRs, value)
	case "DST-PORT":
		port, portRange, ok := parsePortOrRange(value)
		if !ok {
			addWarning(fmt.Sprintf("已忽略无效端口规则 %s", value))
			return
		}
		rs := a.ensureInline(target)
		if port > 0 {
			a.appendUniquePort(&rs.Ports, port)
		} else if portRange != "" {
			a.appendUniqueStr("port_range", &rs.PortRanges, portRange)
		}
	}
}

func (a *ruleAggregator) addLANRule(target string) {
	rs := a.ensureInline(target)
	for _, cidr := range lanCIDRs {
		a.appendUniqueStr("ip_cidr", &rs.IPCIDRs, cidr)
	}
}

func (a *ruleAggregator) addRemoteRuleSet(name, rawURL, format, target string) {
	a.flush()
	if format == "" {
		if strings.HasSuffix(strings.ToLower(rawURL), ".json") {
			format = "source"
		} else {
			format = "binary"
		}
	}
	rsID, ok := a.remoteByID[rawURL]
	if !ok {
		rsID = a.tracker.ruleSetID(name)
		a.remoteByID[rawURL] = rsID
		a.ruleSets = append(a.ruleSets, model.RuleSet{
			ID:       rsID,
			Name:     name,
			SourceID: a.sourceID,
			Kind:     model.RuleSetRemote,
			URL:      rawURL,
			Format:   format,
		})
	}
	a.scenRules = append(a.scenRules, model.ScenarioRule{
		RuleSetID: rsID,
		LineID:    target,
	})
}

func (a *ruleAggregator) finish() ([]model.RuleSet, []model.ScenarioRule) {
	a.flush()
	return a.ruleSets, a.scenRules
}

func parsePortOrRange(s string) (uint16, string, bool) {
	s = strings.TrimSpace(s)
	if p, err := strconv.Atoi(s); err == nil {
		if p > 0 && p <= 65535 {
			return uint16(p), "", true
		}
		return 0, "", false
	}
	sep := "-"
	if strings.Contains(s, ":") {
		sep = ":"
	}
	parts := strings.Split(s, sep)
	if len(parts) != 2 {
		return 0, "", false
	}
	start, err1 := strconv.Atoi(strings.TrimSpace(parts[0]))
	end, err2 := strconv.Atoi(strings.TrimSpace(parts[1]))
	if err1 != nil || err2 != nil || start <= 0 || end > 65535 || start > end {
		return 0, "", false
	}
	return 0, fmt.Sprintf("%d:%d", start, end), true
}

func (a *ruleAggregator) appendUniqueStr(field string, slice *[]string, val string) {
	key := field + "\x00" + val
	if _, exists := a.seen[key]; exists {
		return
	}
	a.seen[key] = struct{}{}
	*slice = append(*slice, val)
}

func (a *ruleAggregator) appendUniquePort(slice *[]uint16, val uint16) {
	if _, exists := a.seenPorts[val]; exists {
		return
	}
	a.seenPorts[val] = struct{}{}
	*slice = append(*slice, val)
}

// parseBandwidthMbps parses bandwidth strings such as "100 Mbps", "1 Gbps", "5000 kbps", or "100".
func parseBandwidthMbps(v any) int {
	switch x := v.(type) {
	case int:
		if x > 0 {
			return x
		}
		return 0
	case int64:
		if x > 0 {
			return int(x)
		}
		return 0
	case float64:
		if x > 0 {
			return int(x)
		}
		return 0
	case string:
		s := strings.ToLower(strings.TrimSpace(x))
		if s == "" {
			return 0
		}
		var numStr strings.Builder
		var unitStr strings.Builder
		for _, r := range s {
			if (r >= '0' && r <= '9') || r == '.' {
				if unitStr.Len() == 0 {
					numStr.WriteRune(r)
					continue
				}
			}
			if r != ' ' && r != '\t' {
				unitStr.WriteRune(r)
			}
		}
		val, err := strconv.ParseFloat(numStr.String(), 64)
		if err != nil || val <= 0 {
			return 0
		}
		unit := unitStr.String()
		switch {
		case strings.HasPrefix(unit, "g"):
			val *= 1000
		case strings.HasPrefix(unit, "k"):
			val /= 1000
		case strings.HasPrefix(unit, "b") && !strings.HasPrefix(unit, "by"):
			val /= 1_000_000
		}
		if val > 0 && val < 1 {
			return 1
		}
		return int(val)
	}
	return 0
}

func decodeBase64Flexible(s string) ([]byte, error) {
	clean := strings.Map(func(r rune) rune {
		switch r {
		case ' ', '\t', '\r', '\n':
			return -1
		default:
			return r
		}
	}, s)
	if clean == "" {
		return nil, errors.New("empty base64 string")
	}

	// Try URL-safe or Std based on characters present, with and without padding.
	encodings := []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	}
	for _, enc := range encodings {
		if b, err := enc.DecodeString(clean); err == nil {
			return b, nil
		}
	}
	// Try adding missing padding to Std / URL
	if m := len(clean) % 4; m != 0 {
		padded := clean + strings.Repeat("=", 4-m)
		if b, err := base64.StdEncoding.DecodeString(padded); err == nil {
			return b, nil
		}
		if b, err := base64.URLEncoding.DecodeString(padded); err == nil {
			return b, nil
		}
	}
	return nil, errors.New("invalid base64 payload")
}

// detourRequest is a front proxy one node of a subscription asks for (Clash dialer-proxy, Surge
// underlying-proxy): the node connects to its server through the proxy or proxy group named target.
type detourRequest struct {
	lineID string
	field  string // the subscription field, quoted in warnings
	target string // proxy or group name as written in the subscription
}

// detourScope is what a subscription's front-proxy names can resolve to.
type detourScope struct {
	lineIDByName  map[string]string // imported nodes
	groupIDByName map[string]string // every declared, non-reject group with its stable ID
	// importedGroups holds the IDs of the groups that made it into the parse result. It is nil for a
	// lines-only parse, where declared groups are not imported at all.
	importedGroups map[string]bool
	// builtin resolves the format's built-in policies (DIRECT, REJECT ...), if the name is one.
	builtin func(name string) (string, bool)
}

// applyDetourRequests turns front-proxy requests into extra.detour. A target that was not imported
// is never guessed: the front proxy is left out and the node's warning says it will connect directly.
// Requests for a declared group that a lines-only parse did not import are returned as pending.
func applyDetourRequests(lines []model.Line, reqs []detourRequest, scope detourScope, addWarning func(string)) []pendingGroupDetour {
	if len(reqs) == 0 {
		return nil
	}
	lineIdx := make(map[string]int, len(lines))
	for i, ln := range lines {
		lineIdx[ln.ID] = i
	}
	groupNameByID := make(map[string]string, len(scope.groupIDByName))
	for name, id := range scope.groupIDByName {
		groupNameByID[id] = name
	}
	var pending []pendingGroupDetour
	for _, req := range reqs {
		idx, ok := lineIdx[req.lineID]
		if !ok {
			continue
		}
		ln := &lines[idx]
		target := strings.TrimSpace(req.target)
		if target == "" {
			continue
		}
		ignored := func(why string) {
			addWarning(fmt.Sprintf("节点「%s」的前置代理（%s）「%s」%s，已忽略前置代理，该节点将直接连接", ln.Name, req.field, target, why))
		}
		if scope.builtin != nil {
			if id, isBuiltin := scope.builtin(target); isBuiltin {
				// A direct front proxy is no front proxy; anything else built in cannot carry a node.
				if id != model.LineDirect {
					ignored("不是可用的代理")
				}
				continue
			}
		}
		if gid, isGroup := scope.groupIDByName[target]; isGroup {
			switch {
			case scope.importedGroups == nil:
				pending = append(pending, pendingGroupDetour{lineID: ln.ID, lineName: ln.Name, groupID: gid, groupName: groupNameByID[gid]})
			case scope.importedGroups[gid]:
				setLineDetour(ln, gid)
			default:
				ignored("是未被导入的线路组")
			}
			continue
		}
		targetID, isLine := scope.lineIDByName[target]
		switch {
		case !isLine:
			ignored("不存在或未被导入")
		case targetID == ln.ID:
			ignored("指向节点自身")
		default:
			setLineDetour(ln, targetID)
		}
	}
	return pending
}

func setLineDetour(ln *model.Line, target string) {
	if ln.Extra == nil {
		ln.Extra = map[string]any{}
	}
	ln.Extra["detour"] = target
}

func lineDetour(ln model.Line) string {
	d, _ := ln.Extra["detour"].(string)
	return strings.TrimSpace(d)
}

// dropCyclicDetours removes extra.detour from every candidate line whose front-proxy chain leads back
// to the line itself (through other lines' front proxies and through group membership, including
// groups that follow a source). Such a chain can never be dialed and fails library validation.
func dropCyclicDetours(lines []model.Line, groups []model.LineGroup, candidates map[string]bool, addWarning func(string)) {
	lineIdx := make(map[string]int, len(lines))
	linesBySource := map[string][]string{}
	for i, ln := range lines {
		lineIdx[ln.ID] = i
		if ln.SourceID != "" {
			linesBySource[ln.SourceID] = append(linesBySource[ln.SourceID], ln.ID)
		}
	}
	groupByID := make(map[string]model.LineGroup, len(groups))
	for _, g := range groups {
		groupByID[g.ID] = g
	}
	for i := range lines {
		start := lines[i].ID
		first := lineDetour(lines[i])
		if first == "" || (candidates != nil && !candidates[start]) {
			continue
		}
		visited := map[string]bool{}
		var reaches func(id string) bool
		reaches = func(id string) bool {
			if id == start {
				return true
			}
			if id == "" || visited[id] {
				return false
			}
			visited[id] = true
			if idx, isLine := lineIdx[id]; isLine {
				return reaches(lineDetour(lines[idx]))
			}
			grp, isGroup := groupByID[id]
			if !isGroup {
				return false
			}
			for _, m := range grp.Members {
				if reaches(m) {
					return true
				}
			}
			if grp.FollowSourceID != "" {
				for _, m := range linesBySource[grp.FollowSourceID] {
					if reaches(m) {
						return true
					}
				}
			}
			return false
		}
		if reaches(first) {
			delete(lines[i].Extra, "detour")
			if len(lines[i].Extra) == 0 {
				lines[i].Extra = nil
			}
			addWarning(fmt.Sprintf("节点「%s」的前置代理链会绕回它自己，已忽略前置代理，该节点将直接连接", lines[i].Name))
		}
	}
}

// buildDefaultGroups builds a selector and (if proxy lines exist) a urltest group for lines-only or URI imports.
func buildDefaultGroups(source model.Source, lines []model.Line, tracker *stableIDTracker) []model.LineGroup {
	if len(lines) == 0 {
		return nil
	}
	var allIDs []string
	var proxyIDs []string
	for _, ln := range lines {
		allIDs = append(allIDs, ln.ID)
		if ln.Type != model.LineTypeOpenConnect && ln.Type != model.LineTypeTailscale {
			proxyIDs = append(proxyIDs, ln.ID)
		}
	}

	var groups []model.LineGroup
	autoID := ""
	if len(proxyIDs) > 0 {
		autoID = tracker.groupID(defaultURLTestGroupName(source.Name))
		groups = append(groups, model.LineGroup{
			ID:             autoID,
			Name:           defaultURLTestGroupName(source.Name),
			Mode:           model.GroupModeURLTest,
			FollowSourceID: source.ID,
			TestURL:        "https://www.gstatic.com/generate_204",
			Interval:       "300s",
			ToleranceMS:    50,
		})
	}

	selID := tracker.groupID(defaultSelectorGroupHashName(source.Name))
	sel := model.LineGroup{
		ID:             selID,
		Name:           source.Name,
		Mode:           model.GroupModeSelector,
		FollowSourceID: source.ID,
	}
	if autoID != "" {
		sel.Members = []string{autoID}
		sel.Selected = autoID
	} else {
		sel.Selected = allIDs[0]
	}

	// Place selector first so callers looking for groups[0] find the main selector.
	return append([]model.LineGroup{sel}, groups...)
}

var quotaNodePattern = regexp.MustCompile(`(?i)\d+(\.\d+)?\s*(gb|tb)\s*[/|]`)

var informationalNameKeywords = []string{
	"剩余流量",
	"套餐到期",
	"到期时间",
	"过期时间",
	"距离下次重置",
	"流量重置",
	"官网",
	"最新网址",
	"备用网址",
	"官方群",
	"客服",
	"公告",
	"请勿外传",
	"节点故障",
	"traffic:",
	"expire:",
	"expired:",
	"reset in",
}

var noticeCueKeywords = []string{
	"：",
	":",
	"流量",
	"到期",
	"官网",
	"http://",
	"https://",
}

// informationalNodeNote is the note for an information entry the provider listed as a node (see
// isInformationalNode), which is left out: it is the subscription's own information, not a warning.
// Such an entry usually reads "label：value" itself ("剩余流量：86.4 GB"); right after the note's own
// colon a second one reads badly, so the label and the value are separated by a space instead.
func informationalNodeNote(name string) string {
	if label, value, ok := cutLabelColon(name); ok {
		name = label + " " + value
	}
	return "已过滤订阅提示项：" + name
}

// cutLabelColon splits "label：value" at its first full-width colon, or at a half-width one that
// directly follows a Chinese character ("剩余流量:86.4 GB"); a colon of a URL or a time of day is not
// a label's. ok is false when there is no such colon or either side is empty.
func cutLabelColon(s string) (label, value string, ok bool) {
	cut := -1
	width := 0
	if i := strings.Index(s, "："); i >= 0 {
		cut, width = i, len("：")
	} else {
		var prev rune
		for i, r := range s {
			if r == ':' && unicode.Is(unicode.Han, prev) {
				cut, width = i, 1
				break
			}
			prev = r
		}
	}
	if cut < 0 {
		return "", "", false
	}
	label, value = strings.TrimSpace(s[:cut]), strings.TrimSpace(s[cut+width:])
	return label, value, label != "" && value != ""
}

// socksTLSWarning is the warning for a SOCKS node configured with TLS, which is imported without it.
func socksTLSWarning(name string) string {
	return fmt.Sprintf("「%s」是 SOCKS 节点，不支持 TLS，已按不加密导入", name)
}

// isInformationalNode detects fake informational/notice entries injected by airport subscriptions
// without falsely filtering legitimate proxy nodes (including loopback test proxies on valid ports).
func isInformationalNode(name, server string, port uint16) bool {
	trimmedName := strings.TrimSpace(name)
	if trimmedName == "" {
		return false
	}
	lowerName := strings.ToLower(trimmedName)
	for _, kw := range informationalNameKeywords {
		if strings.Contains(lowerName, kw) {
			return true
		}
	}
	if quotaNodePattern.MatchString(trimmedName) {
		return true
	}

	srv := strings.ToLower(strings.TrimSpace(server))
	isLoopbackOrZero := srv == "0.0.0.0" || srv == "127.0.0.1" || srv == "localhost"
	if !isLoopbackOrZero && port > 1 {
		return false
	}
	if (srv == "127.0.0.1" || srv == "localhost") && port <= 1 {
		return true
	}
	if srv != "" && strings.EqualFold(trimmedName, fmt.Sprintf("%s:%d", srv, port)) {
		return false
	}
	for _, cue := range noticeCueKeywords {
		if strings.Contains(lowerName, cue) {
			return true
		}
	}
	return false
}

func deleteLineCredentials(ln model.Line, creds model.Credentials) {
	if len(creds) == 0 {
		return
	}
	refs := map[string]bool{}
	collectLineCredRefs(ln, refs)
	for ref := range refs {
		delete(creds, ref)
	}
}
