package subscription

import (
	"fmt"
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
	lines  map[string]string // old line ID -> stable line ID
	groups map[string]string // old group ID -> stable group ID
	// legacy is true when the source still had nodes with IDs a parse does not generate, i.e. it was
	// migrated by an earlier build. Only then can a group of the source be a migrated one.
	legacy bool
	// warnings need the user's attention (a node that could not be matched); notes only say what
	// was matched.
	warnings []string
	notes    []string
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
// and declaredGroups the proxy groups the subscription itself declares (nil when unknown).
//
// Groups are only matched for a source that still has nodes migrated by an earlier build: a group
// the user built in XDial is never taken over, whatever it is called and whatever it lists.
func remapLegacySourceIDs(lib *model.Library, src model.Source, oldSourceLines, newLines []model.Line, declaredGroups []model.LineGroup) legacyRemap {
	var out legacyRemap
	plan := planLegacyLineRemap(src.ID, oldSourceLines, newLines)
	out.lines, out.legacy, out.warnings = plan.lines, plan.legacy, plan.warnings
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

	if note := legacyRemapNote(src.Name, len(out.lines), len(out.groups), plan.byEndpoint); note != "" {
		out.notes = []string{note}
	}
	return out
}

// legacyRemapNote says what was matched, naming only the kinds of which something was matched.
func legacyRemapNote(sourceName string, lines, groups, byEndpoint int) string {
	var counted, kinds []string
	if lines > 0 {
		counted = append(counted, fmt.Sprintf("%d 个节点", lines))
		kinds = append(kinds, "节点")
	}
	if groups > 0 {
		counted = append(counted, fmt.Sprintf("%d 个线路组", groups))
		kinds = append(kinds, "线路组")
	}
	if len(counted) == 0 {
		return ""
	}
	note := fmt.Sprintf("来源「%s」里从旧版迁移来的 %s已对应到订阅里的%s，停用状态、线路组成员与场景引用均已保留",
		sourceName, strings.Join(counted, "、"), strings.Join(kinds, "和"))
	if byEndpoint > 0 {
		note += fmt.Sprintf("；其中 %d 个你改过名的节点按服务器和端口对应，保留了你起的名字", byEndpoint)
	}
	return note
}

type lineMatchKey struct {
	name string
	typ  string
}

// legacyLinePlan is the outcome of planLegacyLineRemap.
type legacyLinePlan struct {
	lines      map[string]string // old line ID -> stable line ID
	legacy     bool              // the source had lines with IDs a parse does not generate
	byEndpoint int               // how many of lines were matched by type, server and port
	warnings   []string
}

// planLegacyLineRemap pairs each old line of sourceID whose ID neither survives the parse nor has
// the shape of a generated ID with the new line of the same name and type that did not exist
// before. Several candidates with the same name and type are told apart by server and port; a pair
// that is still not unique is not guessed but reported. An old line no new line is called like
// (the user renamed it in XDial) is then paired by type, server and port, if exactly one new line
// and exactly one such old line share them.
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
				if sameLineEndpoint(o, ns[i]) {
					hits++
					hit = &ns[i]
				}
			}
			rivals := 0
			if hits == 1 {
				for _, other := range os {
					if sameLineEndpoint(other, *hit) {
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

	// Second round: renamed nodes, by type and endpoint among the new lines nothing claimed yet.
	claimed := make(map[string]bool, len(out))
	for _, to := range out {
		claimed[to] = true
	}
	sameEndpoint := func(a, b model.Line) bool {
		server, _ := lineEndpoint(a)
		return a.Type == b.Type && strings.TrimSpace(server) != "" && sameLineEndpoint(a, b)
	}
	for _, o := range renamed {
		var hits []model.Line
		for _, n := range freshLines {
			if !claimed[n.ID] && sameEndpoint(o, n) {
				hits = append(hits, n)
			}
		}
		if len(hits) == 0 {
			continue // the node is gone from the subscription
		}
		rivals := 0
		for _, other := range renamed {
			if sameEndpoint(other, hits[0]) {
				rivals++
			}
		}
		if len(hits) == 1 && rivals == 1 {
			out[o.ID] = hits[0].ID
			claimed[hits[0].ID] = true
			plan.byEndpoint++
			continue
		}
		server, port := lineEndpoint(o)
		warnings = append(warnings, fmt.Sprintf(
			"节点「%s」在订阅里没有同名节点，按类型、服务器和端口（%s:%d）也对应到不止一个节点，无法确定是哪一个，它原来的名字、停用状态和在线路组、场景里的引用没有沿用", o.Name, server, port))
	}
	plan.lines, plan.warnings = out, warnings
	return plan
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
