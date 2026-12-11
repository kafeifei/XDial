package compiler

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/kafeifei/xdial/core/model"
)

const (
	engineProbeIDPrefix = "xdial-engine-probe"

	// engineProbeBisectLimit bounds how many rejected lines are located by bisection before the
	// remaining suspects are checked one by one (bisection only pays off while rejections are rare).
	engineProbeBisectLimit = 8

	// engineProbeBudget is the wall-clock budget of a single FindEngineRejectedLines call. Once it is
	// spent the probe stops and returns what it has found so far; unprobed lines are left untouched.
	engineProbeBudget = 10 * time.Second
)

// ShortEngineReason strips the generic wrapping added by CheckSingBoxConfig and sing-box
// (`validate sing-box instance: initialize outbound[3]: ...`) and returns the innermost cause,
// which is what a user-facing warning should quote instead of a positional outbound index.
func ShortEngineReason(err error) string {
	if err == nil {
		return ""
	}
	msg := strings.TrimSpace(err.Error())
	for _, prefix := range []string{"validate sing-box instance: ", "decode sing-box config: "} {
		msg = strings.TrimPrefix(msg, prefix)
	}
	for {
		trimmed := trimEngineStagePrefix(msg)
		if trimmed == msg {
			break
		}
		msg = trimmed
	}
	return msg
}

// trimEngineStagePrefix removes one leading `initialize outbound[3]: ` / `outbounds[3].` style locator.
func trimEngineStagePrefix(msg string) string {
	for _, stage := range []string{"initialize outbound[", "initialize endpoint[", "outbounds[", "endpoints["} {
		if !strings.HasPrefix(msg, stage) {
			continue
		}
		closeIdx := strings.IndexByte(msg, ']')
		if closeIdx < 0 {
			return msg
		}
		rest := msg[closeIdx+1:]
		rest = strings.TrimPrefix(rest, ".")
		rest = strings.TrimPrefix(rest, ":")
		return strings.TrimSpace(rest)
	}
	return msg
}

// FindEngineRejectedLines asks the real sing-box engine (Compile + CheckSingBoxConfig, i.e. box.New)
// which of lineIDs it refuses to instantiate, and returns the rejected line IDs with the engine error.
// An empty result means every probed line is accepted.
//
// The probe never mutates lib. It compiles synthetic scenarios (no TUN, HostHasGlobalIPv6=false) that
// reuse lib's Sources/Lines/Groups/Settings, so lines whose extra.detour points at other lines or
// groups are checked together with their real dependencies; only the probe group's members shrink
// while a failure is being bisected. OpenConnect and Tailscale lines (at most one per scenario) are
// always probed alone.
//
// Only errors raised by the engine itself count as a rejection: disabled or unknown lines are skipped,
// and failures that happen before the engine sees the configuration (model validation, missing
// credentials, unusable detours) are ignored. A line whose detour chain contains a rejected line is
// reported as rejected as well, because the engine cannot instantiate it either.
//
// Cost is bounded: bisection is used while rejections are rare, once engineProbeBisectLimit lines have
// been rejected the remaining suspects are checked one by one, and after engineProbeBudget the probe
// stops and returns the rejections found so far.
func FindEngineRejectedLines(lib *model.Library, creds model.Credentials, lineIDs []string) map[string]error {
	if lib == nil || len(lineIDs) == 0 {
		return nil
	}
	p := newEngineProbe(lib, creds)
	if p == nil {
		return nil
	}

	var batch, solo []string
	seen := make(map[string]bool, len(lineIDs))
	for _, id := range lineIDs {
		ln, ok := p.lineByID[id]
		if !ok || seen[id] || !ln.IsEnabled() {
			continue
		}
		seen[id] = true
		switch ln.Type {
		case model.LineTypeOpenConnect, model.LineTypeTailscale:
			solo = append(solo, id)
		default:
			batch = append(batch, id)
		}
	}
	if len(batch) == 0 && len(solo) == 0 {
		return nil
	}

	// Fast path: the usual subscription is accepted as a whole with a single engine instantiation.
	if len(batch) > 0 {
		if _, err := p.check(batch); err != nil {
			// A failure that also reproduces without any candidate line is caused by the
			// surrounding library or settings and cannot be attributed to individual lines.
			if _, baseErr := p.check(nil); baseErr != nil {
				return nil
			}
			if len(batch) == 1 {
				p.probeSingle(batch[0])
			} else {
				mid := len(batch) / 2
				p.bisect(batch[:mid])
				p.bisect(batch[mid:])
			}
		}
	}
	for _, id := range solo {
		if p.exhausted() {
			break
		}
		p.probeSingle(id)
	}
	if len(p.rejected) == 0 {
		return nil
	}
	return p.rejected
}

type engineProbe struct {
	lib        *model.Library
	creds      model.Credentials
	lineByID   map[string]model.Line
	groupID    string
	scenarioID string
	deadline   time.Time
	rejected   map[string]error
}

func newEngineProbe(lib *model.Library, creds model.Credentials) *engineProbe {
	if creds == nil {
		// Compile only warns (instead of failing) when Credentials is nil; an empty map keeps
		// "missing credential" a compile-stage error so it is never mistaken for an engine rejection.
		creds = model.Credentials{}
	}
	p := &engineProbe{
		lib:      lib,
		creds:    creds,
		lineByID: make(map[string]model.Line, len(lib.Lines)),
		deadline: time.Now().Add(engineProbeBudget),
		rejected: map[string]error{},
	}
	usedTargets := make(map[string]bool, len(lib.Lines)+len(lib.Groups))
	for _, ln := range lib.Lines {
		p.lineByID[ln.ID] = ln
		usedTargets[ln.ID] = true
	}
	for _, grp := range lib.Groups {
		usedTargets[grp.ID] = true
	}
	p.groupID = uniqueProbeID(engineProbeIDPrefix+"-group", usedTargets)
	p.scenarioID = engineProbeIDPrefix + "-scenario"
	return p
}

func uniqueProbeID(base string, used map[string]bool) string {
	id := base
	for n := 2; used[id]; n++ {
		id = fmt.Sprintf("%s-%d", base, n)
	}
	return id
}

func (p *engineProbe) exhausted() bool {
	return time.Now().After(p.deadline)
}

// probeLibrary builds the synthetic library whose only scenario routes everything to the probe
// selector group holding ids (or straight to direct when ids is empty, for the baseline check).
func (p *engineProbe) probeLibrary(ids []string) *model.Library {
	probe := &model.Library{
		SchemaVersion: p.lib.SchemaVersion,
		Sources:       p.lib.Sources,
		Lines:         p.lib.Lines,
		Groups:        p.lib.Groups,
		Settings:      p.lib.Settings,
	}
	probe.Settings.ActiveScenarioID = p.scenarioID
	sc := model.Scenario{ID: p.scenarioID, Name: "引擎探测", FinalLineID: model.LineDirect}
	switch len(ids) {
	case 0:
	case 1:
		// A single line is routed to directly so endpoint lines never need a wrapping group.
		sc.FinalLineID = ids[0]
	default:
		groups := make([]model.LineGroup, 0, len(p.lib.Groups)+1)
		groups = append(groups, p.lib.Groups...)
		groups = append(groups, model.LineGroup{
			ID:      p.groupID,
			Name:    "引擎探测",
			Mode:    model.GroupModeSelector,
			Members: append([]string(nil), ids...),
		})
		probe.Groups = groups
		sc.FinalLineID = p.groupID
	}
	probe.Scenarios = []model.Scenario{sc}
	return probe
}

// check compiles the probe scenario for ids and instantiates it with the real engine.
// engineStage reports whether a returned error was raised by the engine (true) or earlier by
// model validation / compilation (false).
func (p *engineProbe) check(ids []string) (engineStage bool, err error) {
	noV6 := false
	res, err := Compile(p.probeLibrary(ids), CompileOptions{
		ScenarioID:                         p.scenarioID,
		Credentials:                        p.creds,
		DisableLocalRuleSetMaterialization: true,
		HostHasGlobalIPv6:                  &noV6,
	})
	if err != nil {
		return false, err
	}
	return checkCompiledConfigIsolated(res)
}

// CheckCompiledConfigIsolated instantiates a compiled configuration with the real sing-box engine
// (CheckSingBoxConfig, i.e. box.New) the way the host does before connecting, except that endpoint
// state directories (Tailscale state / Taildrop) are redirected into a throwaway directory, so the
// check never writes into the process working directory. Use it for configurations that were
// compiled without a WorkingDir, e.g. while migrating or probing.
//
// When the host cannot provide that scratch directory the configuration is only decoded strictly
// (ValidateSingBoxOptions): a missing temp directory must never be reported as an engine rejection.
func CheckCompiledConfigIsolated(res *CompileResult) error {
	engineStage, err := checkCompiledConfigIsolated(res)
	if err != nil && !engineStage && res != nil {
		return ValidateSingBoxOptions(res.SingBoxJSON)
	}
	return err
}

// checkCompiledConfigIsolated additionally reports whether a returned error was raised by the
// engine (true) or before the engine saw the configuration (false).
func checkCompiledConfigIsolated(res *CompileResult) (engineStage bool, err error) {
	if res == nil {
		return false, fmt.Errorf("编译结果为空")
	}
	raw, cleanup, err := isolateProbeEndpointState(res)
	if err != nil {
		// The host cannot provide scratch space for endpoint state: unknown, not a rejection.
		return false, err
	}
	defer cleanup()
	if err := CheckSingBoxConfig(raw); err != nil {
		return true, err
	}
	return false, nil
}

// isolateProbeEndpointState redirects Tailscale state/Taildrop directories of a probe configuration
// into a throwaway directory so instantiating the engine never touches the process working directory.
func isolateProbeEndpointState(res *CompileResult) (raw []byte, cleanup func(), err error) {
	cleanup = func() {}
	endpoints, _ := res.Config["endpoints"].([]map[string]any)
	hasTailscale := false
	for _, ep := range endpoints {
		if ep["type"] == model.LineTypeTailscale {
			hasTailscale = true
			break
		}
	}
	if !hasTailscale {
		return res.SingBoxJSON, cleanup, nil
	}
	tmpDir, err := os.MkdirTemp("", engineProbeIDPrefix+"-")
	if err != nil {
		return nil, cleanup, err
	}
	cleanup = func() { _ = os.RemoveAll(tmpDir) }
	// The redirect only exists in the bytes handed to the engine: the caller's res.Config is put
	// back as it was, since it may still be shown or written out (`xdial config compile`).
	var restore []func()
	redirect := func(ep map[string]any, key, dir string) {
		original, wasSet := ep[key]
		ep[key] = dir
		restore = append(restore, func() {
			if wasSet {
				ep[key] = original
			} else {
				delete(ep, key)
			}
		})
	}
	for i, ep := range endpoints {
		if ep["type"] != model.LineTypeTailscale {
			continue
		}
		redirect(ep, "state_directory", filepath.Join(tmpDir, fmt.Sprintf("state-%d", i)))
		if _, set := ep["taildrop_directory"]; !set {
			redirect(ep, "taildrop_directory", filepath.Join(tmpDir, fmt.Sprintf("taildrop-%d", i)))
		}
	}
	raw, err = json.Marshal(res.Config)
	for _, undo := range restore {
		undo()
	}
	if err != nil {
		cleanup()
		return nil, func() {}, err
	}
	return raw, cleanup, nil
}

// bisect locates rejected lines inside ids, a subset of a batch that is known to fail.
func (p *engineProbe) bisect(ids []string) {
	if len(ids) == 0 || p.exhausted() {
		return
	}
	if len(ids) == 1 {
		p.probeSingle(ids[0])
		return
	}
	if len(p.rejected) >= engineProbeBisectLimit {
		for _, id := range ids {
			if p.exhausted() {
				return
			}
			p.probeSingle(id)
		}
		return
	}
	if _, err := p.check(ids); err == nil {
		return
	}
	mid := len(ids) / 2
	p.bisect(ids[:mid])
	p.bisect(ids[mid:])
}

func (p *engineProbe) probeSingle(id string) {
	engineStage, err := p.check([]string{id})
	if err == nil || !engineStage {
		return
	}
	p.rejected[id] = err
}
