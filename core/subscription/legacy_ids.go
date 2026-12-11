package subscription

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"github.com/kafeifei/xdial/core/model"
)

// A source migrated from the legacy library by an earlier build carries the IDs the migration made
// up for its nodes and proxy groups ("hk-01", "proxy"), not the IDs a subscription parse generates
// for them. Matching lines by ID alone would treat every node as removed and re-added on the first
// refresh: the user's disabled nodes would come back, groups would be refilled from scratch and
// newly appearing nodes would never reach the migrated groups. remapLegacySourceIDs renames those
// lines and groups to their stable IDs once, before the merge, and rewrites every reference.

// legacyRemap is the outcome of remapLegacySourceIDs.
type legacyRemap struct {
	// lines maps the old ID of a node to the ID the same node has now: a migrated node's stable ID,
	// or the shifted ID of one of several nodes sharing a name (see planPositionalLineRemap).
	lines  map[string]string
	groups map[string]string // old group ID -> stable group ID
	// replaced holds the old IDs of nodes that left the subscription while another node of the same
	// name now has their ID: nothing of the old node (name, disabled state) carries over to it.
	replaced map[string]bool
	// vacated holds the old IDs a shifted node left behind and no continuing node took: a node
	// that has such an ID now is a new one.
	vacated map[string]bool
	// legacy is true when the source still had nodes with IDs a parse does not generate, i.e. it was
	// migrated by an earlier build. Only then can a group of the source be a migrated one.
	legacy bool
	// warnings need the user's attention (a node that could not be matched, or was matched by its
	// server and port only); notes only say what was matched.
	warnings []string
	notes    []string
}

// continuesOldLine reports whether old carries over to a node of the new parse (as the node at
// mappedLineID(old.ID)); false when the node is gone and another node took its ID.
func (r legacyRemap) continuesOldLine(old model.Line) bool {
	return !r.replaced[old.ID]
}

// settleOldLineIDs updates the set of the source's line IDs before the merge to the IDs the same
// nodes have now, so that what is new is told apart from what continues.
func (r legacyRemap) settleOldLineIDs(oldSourceLineIDs map[string]bool) {
	for _, to := range r.lines {
		oldSourceLineIDs[to] = true
	}
	for id := range r.vacated {
		delete(oldSourceLineIDs, id)
	}
}

// mappedLineID returns the stable ID an old line of the source was renamed to, or id itself.
func (r legacyRemap) mappedLineID(id string) string {
	if to, ok := r.lines[id]; ok {
		return to
	}
	return id
}

// remapLegacySourceIDs plans and applies the renames on lib (the library being merged into, which
// still holds the source's old lines). oldSourceLines are those old lines, newLines the parsed ones,
// and declaredGroups the proxy groups the subscription itself declares (nil when unknown). oldCreds
// are the credentials the library has, newCreds the ones parsed from the subscription; they only
// serve to tell apart nodes that share a name and differ in nothing else (either may be empty).
//
// Groups are only matched for a source that still has nodes migrated by an earlier build: a group
// the user built in XDial is never taken over, whatever it is called and whatever it lists.
func remapLegacySourceIDs(lib *model.Library, src model.Source, oldSourceLines, newLines []model.Line, declaredGroups []model.LineGroup, oldCreds, newCreds model.Credentials) legacyRemap {
	var out legacyRemap
	plan := planLegacyLineRemap(src.ID, oldSourceLines, newLines)
	out.lines, out.legacy, out.warnings = plan.lines, plan.legacy, plan.warnings
	migrated := len(out.lines)

	claimed := make(map[string]bool, len(out.lines))
	for _, to := range out.lines {
		claimed[to] = true
	}
	shift := planPositionalLineRemap(src.ID, oldSourceLines, newLines, claimed, oldCreds, newCreds)
	for from, to := range shift.lines {
		if out.lines == nil {
			out.lines = map[string]string{}
		}
		out.lines[from] = to
	}
	out.replaced, out.vacated = shift.replaced, shift.vacated
	out.warnings = append(out.warnings, shift.warnings...)
	if len(out.lines) > 0 {
		rewriteTargetRefs(lib, out.lines)
	}

	if out.legacy {
		sourceLines := unionIDSets(lineIDSet(oldSourceLines), lineIDSet(newLines))
		out.groups = planLegacyGroupRemap(lib, src.ID, declaredGroups, sourceLines)
	}
	if len(out.groups) > 0 {
		for i := range lib.Groups {
			if to, ok := out.groups[lib.Groups[i].ID]; ok {
				lib.Groups[i].ID = to
			}
		}
		rewriteTargetRefs(lib, out.groups)
	}

	if note := legacyRemapNote(src.Name, migrated, len(out.groups), plan.unmatched); note != "" {
		out.notes = []string{note}
	}
	return out
}

// legacyRemapNote says what was matched, naming only the kinds of which something was matched, and
// how many migrated nodes had no counterpart in the subscription (unmatched) and were dropped.
func legacyRemapNote(sourceName string, lines, groups, unmatched int) string {
	var counted, kinds []string
	if lines > 0 {
		counted = append(counted, fmt.Sprintf("%d 个节点", lines))
		kinds = append(kinds, "节点")
	}
	if groups > 0 {
		counted = append(counted, fmt.Sprintf("%d 个线路组", groups))
		kinds = append(kinds, "线路组")
	}
	switch {
	case len(counted) == 0 && unmatched == 0:
		return ""
	case len(counted) == 0:
		return fmt.Sprintf("来源「%s」里从旧版迁移来的 %d 个节点在订阅里都没有对应的节点，已按移除处理", sourceName, unmatched)
	case unmatched == 0:
		return fmt.Sprintf("来源「%s」里从旧版迁移来的 %s已对应到订阅里的%s，停用状态、线路组成员与场景引用均已保留",
			sourceName, strings.Join(counted, "、"), strings.Join(kinds, "和"))
	default:
		return fmt.Sprintf("来源「%s」里从旧版迁移来的 %s已对应到订阅里的%s，它们的停用状态、线路组成员与场景引用已保留；另有 %d 个旧版节点在订阅里没有对应的节点，已按移除处理",
			sourceName, strings.Join(counted, "、"), strings.Join(kinds, "和"), unmatched)
	}
}

type lineMatchKey struct {
	name string
	typ  string
}

// legacyLinePlan is the outcome of planLegacyLineRemap.
type legacyLinePlan struct {
	lines     map[string]string // old line ID -> stable line ID
	legacy    bool              // the source had lines with IDs a parse does not generate
	unmatched int               // migrated lines nothing was paired with
	warnings  []string
}

// planLegacyLineRemap pairs each old line of sourceID whose ID neither survives the parse nor has
// the shape of a generated ID with the new line of the same name and type that did not exist
// before. Several candidates with the same name and type are told apart by server, port and the
// settings that tell apart nodes behind one entrance (sameNode); a pair that is still not unique is
// not guessed but reported. An old line no new line is called like (renamed in XDial, or by the
// provider) is then paired by sameNode, if exactly one new line and exactly one such old line match;
// such a pair is reported for the user to check, since only its name tells it apart from another
// node of the provider's. One that only shares type, server and port with nodes of the subscription
// (a CDN entrance) is not paired, and the user is told that it was dropped and which nodes came in.
func planLegacyLineRemap(sourceID string, oldSourceLines, newLines []model.Line) legacyLinePlan {
	var plan legacyLinePlan
	newIDs := lineIDSet(newLines)
	oldIDs := lineIDSet(oldSourceLines)

	var keys []lineMatchKey
	olds := map[lineMatchKey][]model.Line{}
	for _, ln := range oldSourceLines {
		if newIDs[ln.ID] || looksGeneratedFor(sourceID, "", ln.ID) {
			continue
		}
		k := lineMatchKey{name: strings.TrimSpace(ln.Name), typ: ln.Type}
		if _, seen := olds[k]; !seen {
			keys = append(keys, k)
		}
		olds[k] = append(olds[k], ln)
	}
	if len(olds) == 0 {
		return plan
	}
	plan.legacy = true
	var freshLines []model.Line
	fresh := map[lineMatchKey][]model.Line{}
	for _, ln := range newLines {
		if oldIDs[ln.ID] {
			continue
		}
		freshLines = append(freshLines, ln)
		k := lineMatchKey{name: strings.TrimSpace(ln.Name), typ: ln.Type}
		fresh[k] = append(fresh[k], ln)
	}

	out := map[string]string{}
	var warnings []string
	var renamed []model.Line // old lines no new line is called like
	for _, k := range keys {
		os, ns := olds[k], fresh[k]
		if len(ns) == 0 {
			renamed = append(renamed, os...)
			continue
		}
		if len(os) == 1 && len(ns) == 1 {
			out[os[0].ID] = ns[0].ID
			continue
		}
		for _, o := range os {
			var hit *model.Line
			hits := 0
			for i := range ns {
				if sameNode(o, ns[i]) {
					hits++
					hit = &ns[i]
				}
			}
			rivals := 0
			if hits == 1 {
				for _, other := range os {
					if sameNode(other, *hit) {
						rivals++
					}
				}
			}
			if hits == 1 && rivals == 1 {
				out[o.ID] = hit.ID
				continue
			}
			warnings = append(warnings, fmt.Sprintf(
				"节点「%s」在订阅里有多个同名同类型的节点，无法确定对应哪一个，它原来的停用状态和在线路组、场景里的引用没有沿用", o.Name))
		}
	}

	// Second round: renamed nodes, by type, endpoint and identity among the new lines nothing
	// claimed yet.
	claimed := make(map[string]bool, len(out))
	for _, to := range out {
		claimed[to] = true
	}
	for _, o := range renamed {
		var hits []model.Line
		for _, n := range freshLines {
			if !claimed[n.ID] && sameNode(o, n) {
				hits = append(hits, n)
			}
		}
		if len(hits) == 0 {
			// The node is gone from the subscription, unless it is one of the nodes on its entrance
			// whose transport settings changed: nothing confirms which, so it is dropped, and said so.
			var sharing []string
			for _, n := range freshLines {
				if !claimed[n.ID] && n.Type == o.Type && sameLineEndpoint(o, n) {
					sharing = append(sharing, "「"+n.Name+"」")
				}
			}
			if len(sharing) > 0 {
				warnings = append(warnings, fmt.Sprintf(
					"从旧版迁移来的节点「%s」（%s）在订阅里找不到可以确认的对应节点（同一服务器和端口上的节点传输设置都不一样），已按移除处理，它的名字、停用状态和在线路组、场景里的位置没有保留；订阅里同一服务器和端口上的%s作为新节点加入",
					o.Name, lineHostPort(o), joinNamesCapped(sharing, 3)))
			}
			continue
		}
		rivals := 0
		for _, other := range renamed {
			if sameNode(other, hits[0]) {
				rivals++
			}
		}
		if len(hits) == 1 && rivals == 1 {
			out[o.ID] = hits[0].ID
			claimed[hits[0].ID] = true
			warnings = append(warnings, fmt.Sprintf(
				"从旧版迁移来的节点「%s」在订阅里没有同名节点，已按类型、服务器、端口（%s）和传输设置对应到订阅里的「%s」，沿用了「%s」这个名字、停用状态以及它在线路组和场景里的位置，请核对是不是同一个节点",
				o.Name, lineHostPort(o), hits[0].Name, o.Name))
			continue
		}
		warnings = append(warnings, fmt.Sprintf(
			"节点「%s」在订阅里没有同名节点，按类型、服务器、端口（%s）和传输设置也对应到不止一个节点，无法确定是哪一个，它原来的名字、停用状态和在线路组、场景里的引用没有沿用", o.Name, lineHostPort(o)))
	}
	for _, list := range olds {
		for _, o := range list {
			if _, ok := out[o.ID]; !ok {
				plan.unmatched++
			}
		}
	}
	plan.lines, plan.warnings = out, warnings
	return plan
}

// joinNamesCapped joins quoted names, naming at most limit of them.
func joinNamesCapped(names []string, limit int) string {
	if len(names) <= limit {
		return strings.Join(names, "、")
	}
	return fmt.Sprintf("%s等 %d 个节点", strings.Join(names[:limit], "、"), len(names))
}

func lineEndpoint(ln model.Line) (string, uint16) {
	if ln.Server == "" && ln.WireGuard != nil && len(ln.WireGuard.Peers) > 0 {
		return ln.WireGuard.Peers[0].Server, ln.WireGuard.Peers[0].ServerPort
	}
	return ln.Server, ln.ServerPort
}

func sameLineEndpoint(a, b model.Line) bool {
	as, ap := lineEndpoint(a)
	bs, bp := lineEndpoint(b)
	return ap == bp && strings.EqualFold(strings.TrimSpace(as), strings.TrimSpace(bs))
}

// lineHostPort writes a line's server and port the way the user sees them.
func lineHostPort(ln model.Line) string {
	server, port := lineEndpoint(ln)
	return net.JoinHostPort(strings.TrimSpace(server), strconv.Itoa(int(port)))
}

// sameNode reports whether a and b are the same node as far as the library can tell without the
// secrets in the keychain: the same type, server and port, and the same lineIdentity. Several nodes
// of a provider often share one entrance (a CDN or relay host and port) and differ only in the
// settings lineIdentity compares.
func sameNode(a, b model.Line) bool {
	server, _ := lineEndpoint(a)
	return a.Type == b.Type && strings.TrimSpace(server) != "" && sameLineEndpoint(a, b) &&
		lineIdentity(a) == lineIdentity(b)
}

// lineIdentityKey is what tells apart nodes of one type behind the same server and port.
type lineIdentityKey struct {
	transport, path, host, service string
	serverName                     string
	realityKey, realityShortID     string
	uuid, username                 string
	plugin, pluginOpts             string
	peerKey, localAddresses        string
}

// lineIdentity collects the plaintext settings by which an entrance shared by several nodes routes
// to one of them: the transport with its path, Host and gRPC service name, the TLS server name, the
// Reality public key and short ID, the plaintext user (TUIC UUID, username), the plugin options
// (obfs-host) and WireGuard's peer key and local addresses. Defaults are spelled out (no SNI or Host
// means the server, no path means "/") so that two spellings of one setting compare equal. Secrets
// kept in the keychain (passwords, VMess / VLESS UUIDs) are not compared, and neither are settings
// that do not pick a node but tune it (cipher, flow, obfuscation, bandwidth).
func lineIdentity(ln model.Line) lineIdentityKey {
	server, _ := lineEndpoint(ln)
	return lineIdentityWith(ln, strings.ToLower(strings.TrimSpace(server)))
}

// explicitLineIdentity is lineIdentity without the defaults taken from the server, so that it still
// matches after the provider moved a node to another server; the zero key means the line sets
// nothing that tells it apart.
func explicitLineIdentity(ln model.Line) lineIdentityKey {
	return lineIdentityWith(ln, "")
}

// lineIdentityWith is lineIdentity with server standing in for an unset SNI or Host.
func lineIdentityWith(ln model.Line, server string) lineIdentityKey {
	var k lineIdentityKey
	if t := ln.Transport; t != nil {
		k.transport = strings.ToLower(strings.TrimSpace(t.Type))
		if k.transport == "tcp" {
			k.transport = ""
		}
	}
	if t := ln.Transport; t != nil && k.transport != "" {
		k.path = strings.TrimSpace(t.Path)
		if k.path == "" {
			k.path = "/"
		}
		for name, value := range t.Headers {
			if strings.EqualFold(name, "host") {
				k.host = strings.ToLower(strings.TrimSpace(value))
			}
		}
		if k.host == "" && len(t.Host) > 0 {
			hosts := make([]string, 0, len(t.Host))
			for _, h := range t.Host {
				if h = strings.ToLower(strings.TrimSpace(h)); h != "" {
					hosts = append(hosts, h)
				}
			}
			slices.Sort(hosts)
			k.host = strings.Join(hosts, ",")
		}
		if k.host == "" {
			k.host = server
		}
		k.service = strings.TrimSpace(t.ServiceName)
	}
	k.serverName = server
	if tls := ln.TLS; tls != nil {
		if sni := strings.ToLower(strings.TrimSpace(tls.ServerName)); sni != "" {
			k.serverName = sni
		}
		if r := tls.Reality; r != nil && r.Enabled {
			k.realityKey = strings.TrimSpace(r.PublicKey)
			k.realityShortID = strings.ToLower(strings.TrimSpace(r.ShortID))
		}
	}
	k.uuid = strings.ToLower(strings.TrimSpace(ln.UUID))
	k.username = strings.TrimSpace(ln.Username)
	if k.plugin = strings.ToLower(strings.TrimSpace(ln.Plugin)); k.plugin != "" {
		var opts []string
		for _, opt := range strings.Split(ln.PluginOpts, ";") {
			if opt = strings.TrimSpace(opt); opt != "" {
				opts = append(opts, opt)
			}
		}
		slices.Sort(opts)
		k.pluginOpts = strings.Join(opts, ";")
	}
	if wg := ln.WireGuard; wg != nil {
		if len(wg.Peers) > 0 {
			k.peerKey = strings.TrimSpace(wg.Peers[0].PublicKey)
		}
		addrs := make([]string, 0, len(wg.LocalAddress))
		for _, a := range wg.LocalAddress {
			addrs = append(addrs, canonicalPrefix(a))
		}
		slices.Sort(addrs)
		k.localAddresses = strings.Join(addrs, ",")
	}
	return k
}

// canonicalPrefix writes an address or prefix as a prefix ("10.0.0.2" and "10.0.0.2/32" alike).
func canonicalPrefix(s string) string {
	s = strings.TrimSpace(s)
	if p, err := netip.ParsePrefix(s); err == nil {
		return p.String()
	}
	if a, err := netip.ParseAddr(s); err == nil {
		return netip.PrefixFrom(a, a.BitLen()).String()
	}
	return strings.ToLower(s)
}

// positionalPlan is the outcome of planPositionalLineRemap.
type positionalPlan struct {
	lines    map[string]string // old ID -> new ID of a node whose ID shifted
	replaced map[string]bool   // old IDs of nodes that are gone while another node now has the ID
	vacated  map[string]bool   // old IDs a shifted node left and no continuing node took
	warnings []string
}

// lineSecret is a digest of the line's main secret in creds (password, UUID kept in the keychain,
// WireGuard private key), or "" when creds does not have it.
func lineSecret(ln model.Line, creds model.Credentials) string {
	ref := ln.CredentialRef
	if ref == "" && ln.WireGuard != nil {
		ref = ln.WireGuard.PrivateKeyRef
	}
	secret := creds[ref]
	if ref == "" || secret == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(ln.Type + "\x00" + secret))
	return hex.EncodeToString(sum[:])
}

// planPositionalLineRemap follows the nodes a subscription lists several times under one name and
// type. Their stable IDs only differ by a collision suffix handed out in subscription order ("-2",
// "-3" ...), so when one of them leaves or another one is inserted the IDs shift and an ID no longer
// stands for the same node. Within such a name the old and the new nodes are paired by what they
// are, never by their position:
//
//  1. sameNode, and the same secret when both secrets are known: first the nodes that kept their
//     ID, then the ones only each other match, then nodes that cannot be told apart at all, in
//     their order;
//  2. then, for nodes the provider changed in part, by one property at a time: type, server and
//     port; the explicit transport and TLS settings (explicitLineIdentity); the secret. Such a
//     property only pairs a node when exactly one old and exactly one new node of the name have it.
//
// A new node that is still unpaired is a new node: enabled, with the subscription's name, nothing
// inherited. An old one is gone; when another node now has its ID (and so its place in groups and
// scenarios) the user is told.
//
// A name the subscription lists once is left alone: its stable ID stands for it even when the
// provider moves it to another server. claimed holds new IDs migrated nodes were already paired with.
func planPositionalLineRemap(sourceID string, oldSourceLines, newLines []model.Line, claimed map[string]bool, oldCreds, newCreds model.Credentials) positionalPlan {
	plan := positionalPlan{lines: map[string]string{}, replaced: map[string]bool{}, vacated: map[string]bool{}}
	type family struct{ olds, news []model.Line }
	families := map[string]*family{}
	var bases []string
	for _, n := range newLines {
		if claimed[n.ID] {
			continue
		}
		base := lineIDBase(sourceID, n.Name, n.Type)
		if !isGeneratedIDFrom(n.ID, base) {
			continue
		}
		if families[base] == nil {
			families[base] = &family{}
			bases = append(bases, base)
		}
		families[base].news = append(families[base].news, n)
	}
	for _, o := range oldSourceLines {
		if !looksGeneratedFor(sourceID, "", o.ID) {
			continue
		}
		f := families[o.ID]
		if f == nil {
			if cut := strings.LastIndexByte(o.ID, '-'); cut > 0 && isGeneratedIDFrom(o.ID, o.ID[:cut]) {
				f = families[o.ID[:cut]]
			}
		}
		if f != nil {
			f.olds = append(f.olds, o)
		}
	}

	targets := map[string]bool{}
	for _, base := range bases {
		f := families[base]
		positional := len(f.olds) > 1 || len(f.news) > 1
		for _, ln := range append(slices.Clone(f.olds), f.news...) {
			positional = positional || ln.ID != base
		}
		if len(f.olds) == 0 || !positional {
			continue
		}

		pairs := map[string]string{} // old ID -> new ID
		taken := map[string]bool{}   // new IDs
		pair := func(o, n model.Line) {
			pairs[o.ID] = n.ID
			taken[n.ID] = true
		}
		newByID := make(map[string]model.Line, len(f.news))
		for _, n := range f.news {
			newByID[n.ID] = n
		}
		same := func(o, n model.Line) bool {
			if !sameNode(o, n) {
				return false
			}
			os, ns := lineSecret(o, oldCreds), lineSecret(n, newCreds)
			return os == "" || ns == "" || os == ns
		}
		candidates := func(o model.Line) []model.Line {
			var out []model.Line
			for _, n := range f.news {
				if !taken[n.ID] && same(o, n) {
					out = append(out, n)
				}
			}
			return out
		}
		for _, o := range f.olds {
			if n, ok := newByID[o.ID]; ok && same(o, n) {
				pair(o, n)
			}
		}
		for _, o := range f.olds {
			if _, done := pairs[o.ID]; done {
				continue
			}
			c := candidates(o)
			if len(c) != 1 {
				continue
			}
			rivals := 0
			for _, other := range f.olds {
				if _, done := pairs[other.ID]; !done && same(other, c[0]) {
					rivals++
				}
			}
			if rivals == 1 {
				pair(o, c[0])
			}
		}
		for _, o := range f.olds {
			if _, done := pairs[o.ID]; done {
				continue
			}
			if c := candidates(o); len(c) > 0 {
				pair(o, c[0])
			}
		}

		// Nodes the provider changed in part, one property at a time, only where it is unique.
		byUniqueKey := func(key func(ln model.Line, creds model.Credentials) string) {
			oldCount, newCount := map[string]int{}, map[string]int{}
			newWith := map[string]model.Line{}
			for _, o := range f.olds {
				if k := key(o, oldCreds); k != "" {
					oldCount[k]++
				}
			}
			for _, n := range f.news {
				if k := key(n, newCreds); k != "" {
					newCount[k]++
					newWith[k] = n
				}
			}
			for _, o := range f.olds {
				if _, done := pairs[o.ID]; done {
					continue
				}
				k := key(o, oldCreds)
				if k == "" || oldCount[k] != 1 || newCount[k] != 1 || taken[newWith[k].ID] {
					continue
				}
				pair(o, newWith[k])
			}
		}
		byUniqueKey(func(ln model.Line, _ model.Credentials) string {
			if server, _ := lineEndpoint(ln); strings.TrimSpace(server) == "" {
				return ""
			}
			return strings.ToLower(lineHostPort(ln))
		})
		byUniqueKey(func(ln model.Line, _ model.Credentials) string {
			k := explicitLineIdentity(ln)
			if k == (lineIdentityKey{}) {
				return ""
			}
			return fmt.Sprintf("%+v", k)
		})
		byUniqueKey(lineSecret)

		continuing := map[string]model.Line{} // new ID -> the old node it continues
		for _, o := range f.olds {
			if to, ok := pairs[o.ID]; ok {
				continuing[to] = o
			}
		}
		for _, o := range f.olds {
			if _, done := pairs[o.ID]; done {
				continue
			}
			if holder, held := newByID[o.ID]; held {
				plan.replaced[o.ID] = true
				prev, holderContinues := continuing[holder.ID]
				holderName := holder.Name
				if holderContinues && strings.TrimSpace(prev.Name) != "" {
					holderName = prev.Name // the name keepUserLineNames gives it
				}
				plan.warnings = append(plan.warnings, replacedLineWarning(o, holder, holderName, holderContinues))
			}
		}

		for from, to := range pairs {
			targets[to] = true
			if from != to {
				plan.lines[from] = to
			}
		}
	}
	for from := range plan.lines {
		if !targets[from] {
			plan.vacated[from] = true
		}
	}
	return plan
}

// replacedLineWarning tells the user that old left the subscription and holder, another node of the
// same name, now has its place. holderName is what holder is called in the library after the merge,
// and holderContinues says whether holder is a node the library already had (it keeps its own
// settings) or a new one.
func replacedLineWarning(old, holder model.Line, holderName string, holderContinues bool) string {
	msg := fmt.Sprintf("节点「%s」（%s）已从订阅中移除；订阅里同名的另一个节点「%s」（%s）接替了它在线路组和场景里的位置，原来指向它的地方现在会走这个节点，请核对",
		old.Name, lineHostPort(old), holderName, lineHostPort(holder))
	var lost []string
	if strings.TrimSpace(old.Name) != strings.TrimSpace(holderName) {
		lost = append(lost, fmt.Sprintf("名字「%s」", old.Name))
	}
	if !old.IsEnabled() {
		lost = append(lost, "停用状态")
	}
	if len(lost) > 0 {
		msg += "。原节点的" + strings.Join(lost, "和") + "没有转给它，"
		if holderContinues {
			msg += "它保持自己原来的设置"
		} else {
			msg += "它按新节点处理（启用）"
		}
	}
	return msg
}

// planLegacyGroupRemap pairs static groups of lib that were migrated for sourceID with the
// subscription's proxy group of the same name. A library group qualifies when its ID is not a
// generated one, its name matches exactly one declared group (and no other library group with that
// name qualifies), the declared group's stable ID is still free, and its members are this source's
// lines (at least one), DIRECT, or groups the subscription declares or the source owns. Groups of
// the user's own making that mix in other sources' nodes never qualify.
func planLegacyGroupRemap(lib *model.Library, sourceID string, declaredGroups []model.LineGroup, sourceLines map[string]bool) map[string]string {
	if len(declaredGroups) == 0 {
		return nil
	}
	declaredByName := map[string]model.LineGroup{}
	ambiguous := map[string]bool{}
	for _, p := range declaredGroups {
		name := strings.TrimSpace(p.Name)
		if _, dup := declaredByName[name]; dup {
			ambiguous[name] = true
		}
		declaredByName[name] = p
	}
	existingIDs := make(map[string]bool, len(lib.Groups))
	groupByID := make(map[string]model.LineGroup, len(lib.Groups))
	for _, g := range lib.Groups {
		existingIDs[g.ID] = true
		groupByID[g.ID] = g
	}
	owned := sourceGroupIDs(lib, sourceID, sourceLines)
	isLine := make(map[string]bool, len(lib.Lines))
	for _, ln := range lib.Lines {
		isLine[ln.ID] = true
	}

	memberOK := func(m string) bool {
		switch {
		case m == model.LineDirect || sourceLines[m]:
			return true
		case isLine[m]:
			return false
		case owned[m]:
			return true
		default:
			g, isGroup := groupByID[m]
			if !isGroup {
				return false
			}
			_, declared := declaredByName[strings.TrimSpace(g.Name)]
			return declared
		}
	}

	candidates := map[string][]string{}
	for _, g := range lib.Groups {
		if g.FollowSourceID != "" && g.FollowSourceID != sourceID {
			continue
		}
		if generatedGroupOwner(lib, g) != "" || looksGeneratedFor(sourceID, "grp-", g.ID) {
			continue
		}
		name := strings.TrimSpace(g.Name)
		p, ok := declaredByName[name]
		if !ok || ambiguous[name] || p.ID == g.ID || existingIDs[p.ID] {
			continue
		}
		ownLine := false
		allOK := true
		for _, m := range g.Members {
			if !memberOK(m) {
				allOK = false
				break
			}
			if sourceLines[m] {
				ownLine = true
			}
		}
		if !allOK || (!ownLine && g.FollowSourceID != sourceID) {
			continue
		}
		candidates[name] = append(candidates[name], g.ID)
	}
	out := map[string]string{}
	for name, ids := range candidates {
		if len(ids) == 1 {
			out[ids[0]] = declaredByName[name].ID
		}
	}
	return out
}

// rewriteTargetRefs renames every reference to a line or group in lib according to rename: group
// members and selections, scenario rule exits and fallback exits, front proxies (extra.detour) and
// rule-set download detours. A group that ends up listing the same member twice keeps the first.
func rewriteTargetRefs(lib *model.Library, rename map[string]string) {
	mapped := func(id string) string {
		if to, ok := rename[id]; ok {
			return to
		}
		return id
	}
	for i := range lib.Groups {
		g := &lib.Groups[i]
		seen := make(map[string]bool, len(g.Members))
		members := g.Members[:0:0]
		for _, m := range g.Members {
			m = mapped(m)
			if seen[m] {
				continue
			}
			seen[m] = true
			members = append(members, m)
		}
		g.Members = members
		if g.Selected != "" {
			g.Selected = mapped(g.Selected)
		}
	}
	for i := range lib.Scenarios {
		sc := &lib.Scenarios[i]
		if sc.FinalLineID != "" {
			sc.FinalLineID = mapped(sc.FinalLineID)
		}
		for j := range sc.Rules {
			sc.Rules[j].LineID = mapped(sc.Rules[j].LineID)
		}
	}
	for i := range lib.Lines {
		if d, ok := lib.Lines[i].Extra["detour"].(string); ok && d != "" {
			if to, renamed := rename[strings.TrimSpace(d)]; renamed {
				lib.Lines[i].Extra["detour"] = to
			}
		}
	}
	for i := range lib.RuleSets {
		if lib.RuleSets[i].DownloadDetour != "" {
			lib.RuleSets[i].DownloadDetour = mapped(lib.RuleSets[i].DownloadDetour)
		}
	}
}

// findSameNameSourceGroup returns the index of the one group of lib that is called name and belongs
// to sourceID (it follows the source or is one of its generated groups, or, for a source that still
// has nodes migrated by an earlier build (legacy), it is a migrated group listing only the source's
// lines), or -1 when there is none or more than one. A group the user built in XDial never counts.
func findSameNameSourceGroup(lib *model.Library, name, sourceID string, sourceLines map[string]bool, legacy bool) int {
	name = strings.TrimSpace(name)
	owned := sourceGroupIDs(lib, sourceID, sourceLines)
	found := -1
	for i, g := range lib.Groups {
		if strings.TrimSpace(g.Name) != name {
			continue
		}
		belongs := owned[g.ID]
		if !belongs && legacy && g.FollowSourceID == "" && len(g.Members) > 0 {
			belongs = true
			for _, m := range g.Members {
				if !sourceLines[m] {
					belongs = false
					break
				}
			}
		}
		if !belongs {
			continue
		}
		if found >= 0 {
			return -1
		}
		found = i
	}
	return found
}

// nameBook remembers what lines, groups and rule sets are called, so that warnings name them the
// way the user knows them, including the ones a merge just removed.
type nameBook struct {
	targets  map[string]string // line and group IDs
	ruleSets map[string]string
}

func newNameBook(libs ...*model.Library) nameBook {
	b := nameBook{targets: map[string]string{}, ruleSets: map[string]string{}}
	for _, lib := range libs {
		b.add(lib)
	}
	return b
}

// add records the names of lib, overriding names recorded earlier.
func (b nameBook) add(lib *model.Library) {
	if lib == nil {
		return
	}
	for _, ln := range lib.Lines {
		if n := strings.TrimSpace(ln.Name); n != "" {
			b.targets[ln.ID] = n
		}
	}
	for _, g := range lib.Groups {
		if n := strings.TrimSpace(g.Name); n != "" {
			b.targets[g.ID] = n
		}
	}
	for _, rs := range lib.RuleSets {
		if n := strings.TrimSpace(rs.Name); n != "" {
			b.ruleSets[rs.ID] = n
		}
	}
}

// target names a line, a group or one of the built-in exits; an unknown ID stands for itself.
func (b nameBook) target(id string) string {
	switch id {
	case model.LineDirect:
		return "直连"
	case model.LineBlock:
		return "阻断"
	}
	if n := b.targets[id]; n != "" {
		return n
	}
	return id
}

func (b nameBook) ruleSet(id string) string {
	if n := b.ruleSets[id]; n != "" {
		return n
	}
	return id
}
