package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"slices"
	"strings"
	"time"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/legacy"
	"github.com/kafeifei/xdial/core/model"
	"github.com/kafeifei/xdial/core/subscription"
	"github.com/sagernet/sing-box/constant"
)

const (
	maxHTTPSubscriptionBytes = 16 << 20 // 16 MiB
	httpFetchTimeout         = 15 * time.Second
)

func (c *execContext) handleVersion(args []string) int {
	fs := flag.NewFlagSet("version", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("version", cliErr)
	}
	if len(pos) > 0 {
		return c.fail("version", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("version 不接受多余参数: %v", pos),
			Hint:     "用法: xdial version [--json]",
		})
	}

	sbVer := detectSingBoxVersion()
	info := struct {
		CLIVersion     string `json:"cli_version"`
		SingBoxVersion string `json:"sing_box_version"`
		GoVersion      string `json:"go_version"`
		OS             string `json:"os"`
		Arch           string `json:"arch"`
	}{
		CLIVersion:     Version,
		SingBoxVersion: sbVer,
		GoVersion:      runtime.Version(),
		OS:             runtime.GOOS,
		Arch:           runtime.GOARCH,
	}

	return c.success("version", info, func(w io.Writer) error {
		fmt.Fprintf(w, "xdial %s\nsing-box %s\n%s (%s/%s)\n",
			info.CLIVersion, info.SingBoxVersion, info.GoVersion, info.OS, info.Arch)
		return nil
	})
}

func detectSingBoxVersion() string {
	if constant.Version != "" && constant.Version != "unknown" {
		return constant.Version
	}
	if bi, ok := debug.ReadBuildInfo(); ok {
		for _, dep := range bi.Deps {
			if dep.Path == "github.com/sagernet/sing-box" && dep.Version != "" {
				return dep.Version
			}
		}
	}
	return "unknown"
}

func (c *execContext) handleInit(args []string) int {
	fs := flag.NewFlagSet("init", flag.ContinueOnError)
	outputPath := fs.String("output", "", "output library JSON file")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("init", cliErr)
	}
	if len(pos) > 0 {
		return c.fail("init", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("init 不接受多余位置参数: %v", pos),
			Hint:     "用法: xdial init [--output <file>] [--json]",
		})
	}
	if cliErr := validatePlaintextJSONOutputPath("--output", *outputPath); cliErr != nil {
		return c.fail("init", cliErr)
	}

	lib := model.DefaultLibrary()
	raw, err := json.MarshalIndent(lib, "", "  ")
	if err != nil {
		return c.fail("init", &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_JSON_ENCODE",
			Message:  err.Error(),
		})
	}
	raw = append(raw, '\n')

	written := false
	if *outputPath != "" {
		if err := writeFileAtomic(*outputPath, raw, 0o600); err != nil {
			return c.fail("init", &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_IO",
				Message:  fmt.Sprintf("写入配置文件失败: %v", err),
				Hint:     "检查目标目录权限与路径是否正确",
			})
		}
		written = true
	}

	payload := struct {
		Written bool           `json:"written"`
		Path    string         `json:"path,omitempty"`
		Library *model.Library `json:"library"`
	}{
		Written: written,
		Path:    *outputPath,
		Library: lib,
	}

	return c.success("init", payload, func(w io.Writer) error {
		if written {
			fmt.Fprintf(w, "已生成默认配置库: %s\n", *outputPath)
			return nil
		}
		_, err := w.Write(raw)
		return err
	})
}

func (c *execContext) handleConfig(args []string) int {
	if len(args) == 0 {
		return c.fail("config", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "缺少 config 子命令",
			Hint:     "支持: xdial config check <file> 或 xdial config compile <file>",
		})
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "check":
		return c.handleConfigCheck(rest)
	case "compile":
		return c.handleConfigCompile(rest)
	default:
		return c.fail("config", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_UNKNOWN_COMMAND",
			Message:  fmt.Sprintf("未知 config 子命令 %q", sub),
			Hint:     "支持: xdial config check <file> 或 xdial config compile <file>",
		})
	}
}

type scenarioCheckSummary struct {
	ScenarioID         string   `json:"scenario_id"`
	ScenarioName       string   `json:"scenario_name"`
	RuntimeFingerprint string   `json:"runtime_fingerprint"`
	ActiveLines        []string `json:"active_lines"`
	ActiveGroups       []string `json:"active_groups"`
	RuleSets           []string `json:"rule_sets"`
	Warnings           []string `json:"warnings,omitempty"`
}

func (c *execContext) handleConfigCheck(args []string) int {
	const cmdName = "config check"
	fs := flag.NewFlagSet("check", flag.ContinueOnError)
	credsPath := fs.String("credentials", "", "credentials JSON file")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if len(pos) != 1 {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "config check 需要且仅需要 1 个配置文件路径参数",
			Hint:     "用法: xdial config check <file> [--credentials <json-file>] [--json]",
		})
	}

	lib, cliErr := loadLibraryFile(pos[0])
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}

	if err := lib.Validate(); err != nil {
		return c.fail(cmdName, validationCLIError(err))
	}

	requiredCreds := collectRequiredCredentials(lib)
	var creds model.Credentials
	usedPlaceholder := false
	if *credsPath != "" {
		loaded, cErr := loadCredentialsFile(*credsPath)
		if cErr != nil {
			return c.fail(cmdName, cErr)
		}
		creds = loaded
	} else {
		creds = compiler.PlaceholderCredentials(lib)
		usedPlaceholder = len(requiredCreds) > 0
	}

	summaries := make([]scenarioCheckSummary, 0, len(lib.Scenarios))
	for _, sc := range lib.Scenarios {
		res, err := compiler.Compile(lib, compiler.CompileOptions{
			ScenarioID:       sc.ID,
			Credentials:      creds,
			EnableTUN:        true,
			TUNStack:         "mixed",
			IncludeLocalPort: true,
		})
		if err != nil {
			return c.fail(cmdName, &cliError{
				ExitCode: ExitValidation,
				Code:     "ERR_COMPILE_FAILED",
				Message:  fmt.Sprintf("场景 %q 编译失败: %v", sc.ID, err),
				Hint:     "检查场景引用线路、规则集与凭据引用是否完整",
			})
		}
		// Isolated: instantiating a Tailscale endpoint creates its state directories, and a check
		// must not leave those behind in whatever directory it was run from.
		if err := compiler.CheckCompiledConfigIsolated(res); err != nil {
			return c.fail(cmdName, &cliError{
				ExitCode: ExitValidation,
				Code:     "ERR_SINGBOX_CHECK_FAILED",
				Message:  fmt.Sprintf("场景 %q sing-box 实例校验失败: %v", sc.ID, err),
				Hint:     "检查协议参数、TLS/Transport/Endpoint 配置是否符合 sing-box v1.14 规范",
			})
		}
		summaries = append(summaries, scenarioCheckSummary{
			ScenarioID:         res.ScenarioID,
			ScenarioName:       res.ScenarioName,
			RuntimeFingerprint: res.RuntimeFingerprint,
			ActiveLines:        nonNilSlice(res.ActiveLines),
			ActiveGroups:       nonNilSlice(res.ActiveGroups),
			RuleSets:           nonNilSlice(res.RuleSets),
			Warnings:           res.Warnings,
		})
	}

	result := struct {
		Valid                      bool                   `json:"valid"`
		SchemaVersion              int                    `json:"schema_version"`
		ScenariosChecked           []scenarioCheckSummary `json:"scenarios_checked"`
		RequiredCredentials        []string               `json:"required_credentials"`
		UsedPlaceholderCredentials bool                   `json:"used_placeholder_credentials"`
	}{
		Valid:                      true,
		SchemaVersion:              lib.SchemaVersion,
		ScenariosChecked:           summaries,
		RequiredCredentials:        requiredCreds,
		UsedPlaceholderCredentials: usedPlaceholder,
	}

	return c.success(cmdName, result, func(w io.Writer) error {
		fmt.Fprintf(w, "配置校验通过（schema_version=%d，共检查 %d 个场景）\n", lib.SchemaVersion, len(summaries))
		for _, s := range summaries {
			fmt.Fprintf(w, "  - 场景 %-16s (%s): lines=%d groups=%d rule_sets=%d\n",
				s.ScenarioID, s.ScenarioName, len(s.ActiveLines), len(s.ActiveGroups), len(s.RuleSets))
		}
		if len(requiredCreds) > 0 {
			modeNote := "已加载凭据文件"
			if usedPlaceholder {
				modeNote = "未提供 --credentials，已使用结构占位凭据校验"
			}
			fmt.Fprintf(w, "需要凭据 (%s): %s\n", modeNote, strings.Join(requiredCreds, ", "))
		}
		return nil
	})
}

func (c *execContext) handleConfigCompile(args []string) int {
	const cmdName = "config compile"
	fs := flag.NewFlagSet("compile", flag.ContinueOnError)
	scenarioID := fs.String("scenario", "", "target scenario ID")
	credsPath := fs.String("credentials", "", "credentials JSON file")
	localPort := fs.Bool("local-port", false, "include local mixed inbound")
	workingDir := fs.String("working-dir", "", "working directory for state files")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if len(pos) != 1 {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "config compile 需要且仅需要 1 个配置文件路径参数",
			Hint:     "用法: xdial config compile <file> [--scenario <id>] [--credentials <json-file>] [--local-port] [--working-dir <dir>] [--json]",
		})
	}

	lib, cliErr := loadLibraryFile(pos[0])
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}

	var creds model.Credentials
	if *credsPath != "" {
		loaded, cErr := loadCredentialsFile(*credsPath)
		if cErr != nil {
			return c.fail(cmdName, cErr)
		}
		creds = loaded
	}

	res, err := compiler.Compile(lib, compiler.CompileOptions{
		ScenarioID:       *scenarioID,
		Credentials:      creds,
		WorkingDir:       *workingDir,
		EnableTUN:        true,
		TUNStack:         "mixed",
		IncludeLocalPort: *localPort,
	})
	if err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitValidation,
			Code:     "ERR_COMPILE_FAILED",
			Message:  err.Error(),
			Hint:     "检查场景 ID、配置模型或是否缺失 --credentials",
		})
	}

	// Isolated for the same reason as `config check`: compiling must not create Tailscale state
	// directories, neither in the current directory nor under --working-dir. The emitted
	// configuration keeps the real paths.
	if err := compiler.CheckCompiledConfigIsolated(res); err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitValidation,
			Code:     "ERR_SINGBOX_CHECK_FAILED",
			Message:  fmt.Sprintf("生成的 sing-box 配置实例校验未通过: %v", err),
			Hint:     "若线路需要密码/UUID/私钥，请通过 --credentials 传入凭据文件后再编译校验",
		})
	}

	// The compiler only emits the local mixed inbound when the library configures a port, so
	// --local-port alone is a silent no-op on a default library. Say so instead of staying quiet.
	warnings := slices.Clone(res.Warnings)
	if *localPort && lib.Settings.LocalMixedPort == 0 {
		warnings = append(warnings, "配置库未设置本地混合端口（settings.local_mixed_port），--local-port 未生效")
	}

	payload := struct {
		ScenarioID         string         `json:"scenario_id"`
		ScenarioName       string         `json:"scenario_name"`
		RuntimeFingerprint string         `json:"runtime_fingerprint"`
		ActiveLines        []string       `json:"active_lines"`
		ActiveGroups       []string       `json:"active_groups"`
		RuleSets           []string       `json:"rule_sets"`
		Warnings           []string       `json:"warnings,omitempty"`
		SingBoxConfig      map[string]any `json:"sing_box_config"`
	}{
		ScenarioID:         res.ScenarioID,
		ScenarioName:       res.ScenarioName,
		RuntimeFingerprint: res.RuntimeFingerprint,
		ActiveLines:        nonNilSlice(res.ActiveLines),
		ActiveGroups:       nonNilSlice(res.ActiveGroups),
		RuleSets:           nonNilSlice(res.RuleSets),
		Warnings:           warnings,
		SingBoxConfig:      res.Config,
	}

	return c.success(cmdName, payload, func(w io.Writer) error {
		// stdout stays a pure sing-box JSON document; warnings go to stderr.
		for _, warn := range warnings {
			fmt.Fprintf(c.Stderr, "警告: %s\n", warn)
		}
		if _, err := w.Write(res.SingBoxJSON); err != nil {
			return err
		}
		_, err := w.Write([]byte("\n"))
		return err
	})
}

func (c *execContext) handleExplain(args []string) int {
	const cmdName = "explain"
	fs := flag.NewFlagSet("explain", flag.ContinueOnError)
	scenarioID := fs.String("scenario", "", "target scenario ID")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if len(pos) != 2 {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "explain 需要 2 个位置参数: <file> <target>",
			Hint:     "用法: xdial explain <file> <target> [--scenario <id>] [--json]",
		})
	}

	lib, cliErr := loadLibraryFile(pos[0])
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}

	res, err := compiler.Explain(lib, *scenarioID, pos[1])
	if err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitValidation,
			Code:     "ERR_EXPLAIN_FAILED",
			Message:  err.Error(),
			Hint:     "检查配置库是否合法、场景是否存在以及目标域名/IP/URL 格式是否正确",
		})
	}

	return c.success(cmdName, res, func(w io.Writer) error {
		// Remote rule sets ordered before the verdict can only be evaluated by the running engine,
		// so everything below is what happens if none of them matches first.
		uncertain := len(res.CandidateRemoteRuleSets) > 0
		lineLabel := "出口线路"
		if uncertain {
			lineLabel = "出口线路（不确定）"
		}
		fmt.Fprintf(w, "目标: %s\n", res.Target)
		fmt.Fprintf(w, "场景: %s (%s)\n", res.ScenarioName, res.ScenarioID)
		fmt.Fprintf(w, "%s: %s (%s)\n", lineLabel, labelWithID(res.SelectedLineName, res.SelectedLineID), res.SelectedLineType)
		fmt.Fprintf(w, "命中原因: %s\n", res.MatchedReason)
		if res.MatchedRuleSetID != "" {
			fmt.Fprintf(w, "命中规则集: %s (rule #%d)\n", labelWithID(res.MatchedRuleSetName, res.MatchedRuleSetID), res.MatchedRuleIndex)
		}
		fmt.Fprintf(w, "DNS 服务器: %s\n", res.DNSServerTag)
		fmt.Fprintf(w, "DNS 视角: %s\n", res.DNSPerspective)
		if uncertain {
			names := res.CandidateRemoteRuleSetNames
			if len(names) != len(res.CandidateRemoteRuleSets) {
				names = res.CandidateRemoteRuleSets
			}
			fmt.Fprintf(w, "不确定: 远程规则集「%s」排在这个结论之前，离线无法判定；运行时其中任何一个先命中，都会改走它绑定的出口（DNS 视角随之改变）\n",
				strings.Join(names, "」、「"))
		}
		return nil
	})
}

// sourceDisplayName returns the name of a source (its ID when it has none).
func sourceDisplayName(lib *model.Library, id string) string {
	for _, src := range lib.Sources {
		if src.ID == id && strings.TrimSpace(src.Name) != "" {
			return src.Name
		}
	}
	return id
}

// labelWithID shows a name with its ID for people who also need the ID ("Proxy [grp-1]"); an
// object without a name of its own shows its ID once.
func labelWithID(name, id string) string {
	if name == "" || name == id {
		return id
	}
	return name + " [" + id + "]"
}

func (c *execContext) handleSub(args []string) int {
	if len(args) == 0 {
		return c.fail("sub", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "缺少 sub 子命令",
			Hint:     "支持: xdial sub preview <file-or-url> 或 xdial sub import <library-file> <sub-file-or-url>",
		})
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "preview":
		return c.handleSubPreview(rest)
	case "import":
		return c.handleSubImport(rest)
	default:
		return c.fail("sub", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_UNKNOWN_COMMAND",
			Message:  fmt.Sprintf("未知 sub 子命令 %q", sub),
			Hint:     "支持: xdial sub preview <file-or-url> 或 xdial sub import <library-file> <sub-file-or-url>",
		})
	}
}

type subLineSummary struct {
	ID            string `json:"id"`
	Name          string `json:"name"`
	Type          string `json:"type"`
	Server        string `json:"server,omitempty"`
	ServerPort    uint16 `json:"server_port,omitempty"`
	CredentialRef string `json:"credential_ref,omitempty"`
}

func (c *execContext) handleSubPreview(args []string) int {
	const cmdName = "sub preview"
	fs := flag.NewFlagSet("preview", flag.ContinueOnError)
	name := fs.String("name", "", "subscription source name")
	linesOnly := fs.Bool("lines-only", false, "import lines only and skip rules")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if len(pos) != 1 {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "sub preview 需要 1 个参数: <file-or-url>",
			Hint:     "用法: xdial sub preview <file-or-url> [--name <name>] [--lines-only] [--json]",
		})
	}

	content, sourceURL, fetchErr := loadSubscriptionSource(pos[0])
	if fetchErr != nil {
		return c.fail(cmdName, fetchErr)
	}

	res, err := subscription.Parse(content, subscription.ParseOptions{
		SourceName: *name,
		SourceURL:  sourceURL,
		LinesOnly:  *linesOnly,
	})
	if err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitValidation,
			Code:     "ERR_SUBSCRIPTION_INVALID",
			Message:  fmt.Sprintf("订阅解析失败: %v", err),
			Hint:     "确认订阅内容为有效的 Clash YAML、Surge 配置或 URI/Base64 节点列表",
		})
	}

	credRefs := sortedCredentialKeys(res.Credentials)
	lineSummaries := make([]subLineSummary, 0, len(res.Lines))
	for _, ln := range res.Lines {
		lineSummaries = append(lineSummaries, subLineSummary{
			ID:            ln.ID,
			Name:          ln.Name,
			Type:          ln.Type,
			Server:        ln.Server,
			ServerPort:    ln.ServerPort,
			CredentialRef: ln.CredentialRef,
		})
	}

	payload := struct {
		Source         model.Source      `json:"source"`
		LineCount      int               `json:"line_count"`
		GroupCount     int               `json:"group_count"`
		RuleSetCount   int               `json:"rule_set_count"`
		HasScenario    bool              `json:"has_scenario"`
		CredentialRefs []string          `json:"credential_refs"`
		Lines          []subLineSummary  `json:"lines"`
		Groups         []model.LineGroup `json:"groups,omitempty"`
		RuleSets       []model.RuleSet   `json:"rule_sets,omitempty"`
		Scenario       *model.Scenario   `json:"scenario,omitempty"`
		Warnings       []string          `json:"warnings,omitempty"`
		Notes          []string          `json:"notes,omitempty"`
	}{
		Source:         res.Source,
		LineCount:      len(res.Lines),
		GroupCount:     len(res.Groups),
		RuleSetCount:   len(res.RuleSets),
		HasScenario:    res.Scenario != nil,
		CredentialRefs: credRefs,
		Lines:          lineSummaries,
		Groups:         res.Groups,
		RuleSets:       res.RuleSets,
		Scenario:       res.Scenario,
		Warnings:       res.Source.ImportWarnings,
		Notes:          res.Notes(),
	}

	return c.success(cmdName, payload, func(w io.Writer) error {
		fmt.Fprintf(w, "来源: %s (%s)\n", res.Source.Name, res.Source.ID)
		fmt.Fprintf(w, "统计: %d 条线路, %d 个组, %d 个规则集, 默认场景=%v\n",
			len(res.Lines), len(res.Groups), len(res.RuleSets), res.Scenario != nil)
		fmt.Fprintf(w, "凭据引用键 (%d 个, 明文已隐藏): %s\n", len(credRefs), strings.Join(credRefs, ", "))
		for _, ln := range lineSummaries {
			fmt.Fprintf(w, "  - %-36s [%-12s] %s:%d\n", ln.Name, ln.Type, ln.Server, ln.ServerPort)
		}
		for _, note := range res.Notes() {
			fmt.Fprintf(w, "说明: %s\n", note)
		}
		for _, warn := range res.Source.ImportWarnings {
			fmt.Fprintf(w, "警告: %s\n", warn)
		}
		return nil
	})
}

func (c *execContext) handleSubImport(args []string) int {
	const cmdName = "sub import"
	fs := flag.NewFlagSet("import", flag.ContinueOnError)
	sourceID := fs.String("id", "", "source ID")
	name := fs.String("name", "", "source name")
	credsOut := fs.String("credentials-out", "", "merge credentials into JSON file")
	linesOnly := fs.Bool("lines-only", false, "import lines only and skip rules")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if len(pos) != 2 {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "sub import 需要 2 个位置参数: <library-file> <sub-file-or-url>",
			Hint:     "用法: xdial sub import <library-file> <sub-file-or-url> [--id <source-id>] [--name <name>] [--credentials-out <file>] [--lines-only] [--json]",
		})
	}

	libPath := pos[0]
	if cliErr := validatePlaintextJSONOutputPath("library-file", libPath); cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if cliErr := validatePlaintextJSONOutputPath("--credentials-out", *credsOut); cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	lib, cliErr := loadLibraryFile(libPath)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}

	existingCreds := model.Credentials{}
	if *credsOut != "" {
		if _, statErr := os.Stat(*credsOut); statErr == nil {
			loaded, cErr := loadCredentialsFile(*credsOut)
			if cErr != nil {
				return c.fail(cmdName, cErr)
			}
			existingCreds = loaded
		} else if !os.IsNotExist(statErr) {
			return c.fail(cmdName, &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_IO",
				Message:  fmt.Sprintf("检查凭据文件 %s 失败: %v", *credsOut, statErr),
			})
		}
	}

	content, sourceURL, fetchErr := loadSubscriptionSource(pos[1])
	if fetchErr != nil {
		return c.fail(cmdName, fetchErr)
	}

	var updatedLib *model.Library
	var updatedCreds model.Credentials
	var targetSrc model.Source
	var mergedWarnings []string
	refreshed := false

	// A new source asked to be called --id gets the ID Parse derives from it ("My Sub" becomes
	// "my-sub-…"); whether the source already exists is decided on that ID, so importing with the
	// same --id twice refreshes the source instead of adding a second one.
	var notes []string
	if requested := strings.TrimSpace(*sourceID); requested != "" {
		normalized := subscription.NormalizeSourceID(requested)
		if normalized != requested {
			notes = append(notes, fmt.Sprintf("来源 ID %q 不是合法 ID，已规范化为 %q", requested, normalized))
		}
		*sourceID = normalized
	}

	if *sourceID != "" && hasSourceID(lib, *sourceID) {
		refreshed = true
		notes = append(notes, fmt.Sprintf("来源「%s」（%s）已存在，已按增量刷新更新它，没有新建来源", sourceDisplayName(lib, *sourceID), *sourceID))
		var err error
		var report subscription.MergeReport
		updatedLib, updatedCreds, report, err = subscription.RefreshWithNotes(lib, existingCreds, *sourceID, content)
		mergedWarnings = report.Warnings
		notes = append(notes, report.Notes...)
		if err != nil {
			return c.fail(cmdName, &cliError{
				ExitCode: ExitValidation,
				Code:     "ERR_SUBSCRIPTION_INVALID",
				Message:  fmt.Sprintf("刷新订阅失败: %v", err),
			})
		}
		if *name != "" || sourceURL != "" {
			for i := range updatedLib.Sources {
				if updatedLib.Sources[i].ID == *sourceID {
					if *name != "" {
						updatedLib.Sources[i].Name = *name
					}
					if sourceURL != "" {
						updatedLib.Sources[i].URL = sourceURL
						updatedLib.Sources[i].Kind = model.SourceSubscription
					}
					break
				}
			}
			if err := updatedLib.Validate(); err != nil {
				return c.fail(cmdName, &cliError{
					ExitCode: ExitValidation,
					Code:     "ERR_CONFIG_INVALID",
					Message:  err.Error(),
				})
			}
		}
	} else {
		parsed, report, libOut, credsOutMap, err := func() (*subscription.ParseResult, subscription.MergeReport, *model.Library, model.Credentials, error) {
			if strings.TrimSpace(*sourceID) == "" {
				l, cr, p, rep, e := subscription.ImportAndApplyWithNotes(lib, existingCreds, content, subscription.ParseOptions{
					SourceName: *name,
					SourceURL:  sourceURL,
					LinesOnly:  *linesOnly,
				})
				return p, rep, l, cr, e
			}
			p, e := subscription.Parse(content, subscription.ParseOptions{
				SourceID:   *sourceID,
				SourceName: *name,
				SourceURL:  sourceURL,
				LinesOnly:  *linesOnly,
			})
			if e != nil {
				return nil, subscription.MergeReport{}, nil, nil, e
			}
			l, cr, rep, applyErr := subscription.ApplyToLibraryWithNotes(lib, existingCreds, p)
			return p, rep, l, cr, applyErr
		}()
		if err != nil {
			errCode := "ERR_SUBSCRIPTION_INVALID"
			if parsed != nil {
				errCode = "ERR_CONFIG_INVALID"
			}
			return c.fail(cmdName, &cliError{
				ExitCode: ExitValidation,
				Code:     errCode,
				Message:  err.Error(),
			})
		}
		updatedLib = libOut
		updatedCreds = credsOutMap
		mergedWarnings = report.Warnings
		notes = append(notes, report.Notes...)
		targetSrc = parsed.Source
	}

	for _, s := range updatedLib.Sources {
		if (refreshed && s.ID == *sourceID) || (!refreshed && s.ID == targetSrc.ID) {
			targetSrc = s
			break
		}
	}
	if len(mergedWarnings) == 0 {
		mergedWarnings = targetSrc.ImportWarnings
	}

	libRaw, err := json.MarshalIndent(updatedLib, "", "  ")
	if err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_JSON_ENCODE",
			Message:  err.Error(),
		})
	}
	libRaw = append(libRaw, '\n')

	// Write credentials BEFORE library so a failed credentials write never leaves dangling CredentialRefs.
	if *credsOut != "" {
		credRaw, err := json.MarshalIndent(updatedCreds, "", "  ")
		if err != nil {
			return c.fail(cmdName, &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_JSON_ENCODE",
				Message:  err.Error(),
			})
		}
		credRaw = append(credRaw, '\n')
		if err := writeFileAtomic(*credsOut, credRaw, 0o600); err != nil {
			return c.fail(cmdName, &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_IO",
				Message:  fmt.Sprintf("写入凭据文件失败: %v", err),
			})
		}
	}

	if err := writeFileAtomic(libPath, libRaw, 0o600); err != nil {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_IO",
			Message:  fmt.Sprintf("写回配置库失败: %v", err),
		})
	}

	// Only the keys this source's lines reference, not every key that happens to be in the file.
	credRefs := sourceCredentialRefs(updatedLib, targetSrc.ID)

	// Without --credentials-out the parsed secrets have nowhere to go: the library keeps each
	// line's credential_ref but the secret itself is dropped. Never let that pass silently.
	unsavedCount := 0
	if *credsOut == "" {
		for _, ref := range credRefs {
			if updatedCreds[ref] != "" {
				unsavedCount++
			}
		}
	}
	unsavedWarning := ""
	warnings := slices.Clone(mergedWarnings)
	if unsavedCount > 0 {
		unsavedWarning = fmt.Sprintf("%d 条凭据未保存，线路将无法连接；请加 --credentials-out <file> 重新导入", unsavedCount)
		warnings = append(warnings, unsavedWarning)
	}

	payload := struct {
		LibraryFile            string   `json:"library_file"`
		CredentialsFile        string   `json:"credentials_file,omitempty"`
		Refreshed              bool     `json:"refreshed"`
		SourceID               string   `json:"source_id"`
		SourceName             string   `json:"source_name"`
		TotalLines             int      `json:"total_lines"`
		TotalGroups            int      `json:"total_groups"`
		TotalRuleSets          int      `json:"total_rule_sets"`
		TotalScenarios         int      `json:"total_scenarios"`
		CredentialRefs         []string `json:"credential_refs"`
		CredentialsSaved       bool     `json:"credentials_saved"`
		UnsavedCredentialCount int      `json:"unsaved_credential_count"`
		Warnings               []string `json:"warnings,omitempty"`
		Notes                  []string `json:"notes,omitempty"`
	}{
		LibraryFile:            libPath,
		CredentialsFile:        *credsOut,
		Refreshed:              refreshed,
		SourceID:               targetSrc.ID,
		SourceName:             targetSrc.Name,
		TotalLines:             len(updatedLib.Lines),
		TotalGroups:            len(updatedLib.Groups),
		TotalRuleSets:          len(updatedLib.RuleSets),
		TotalScenarios:         len(updatedLib.Scenarios),
		CredentialRefs:         credRefs,
		CredentialsSaved:       unsavedCount == 0,
		UnsavedCredentialCount: unsavedCount,
		Warnings:               warnings,
		Notes:                  notes,
	}

	return c.success(cmdName, payload, func(w io.Writer) error {
		for _, note := range notes {
			fmt.Fprintf(w, "说明: %s\n", note)
		}
		action := "导入"
		if refreshed {
			action = "刷新"
		}
		fmt.Fprintf(w, "已%s订阅 %s (%s) -> %s\n", action, targetSrc.Name, targetSrc.ID, libPath)
		fmt.Fprintf(w, "配置库当前规模: %d 条线路, %d 个组, %d 个规则集, %d 个场景\n",
			payload.TotalLines, payload.TotalGroups, payload.TotalRuleSets, payload.TotalScenarios)
		if *credsOut != "" {
			fmt.Fprintf(w, "已把本次来源的 %d 项凭据明文合并写入 %s (0600，文件现共 %d 项)\n", len(credRefs), *credsOut, len(updatedCreds))
		}
		for _, warn := range mergedWarnings {
			fmt.Fprintf(w, "提示: %s\n", warn)
		}
		if unsavedWarning != "" {
			fmt.Fprintf(c.Stderr, "\n警告: %s\n\n", unsavedWarning)
		}
		nextStep := fmt.Sprintf("xdial library import %s --replace", libPath)
		if *credsOut != "" {
			nextStep = fmt.Sprintf("xdial library import %s --credentials %s --replace", libPath, *credsOut)
		}
		fmt.Fprintf(w, "下一步: 这里只改了 JSON 文件，执行 `%s` 才会进入 App（整体替换 App 当前配置库）\n", nextStep)
		return nil
	})
}

func (c *execContext) handleImportLegacy(args []string) int {
	const cmdName = "import-legacy"
	fs := flag.NewFlagSet("import-legacy", flag.ContinueOnError)
	vaultPath := fs.String("vault", "", "legacy profiles.enc path")
	keyHex := fs.String("key-hex", "", "64-char hex AES-256 key")
	outputPath := fs.String("output", "", "output library JSON path")
	credsOut := fs.String("credentials-out", "", "output credentials JSON path")
	syncKeychain := fs.Bool("sync-keychain", false, "sync migrated credentials to macOS Keychain")
	dryRun := fs.Bool("dry-run", false, "validate and report without writing files")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if len(pos) > 0 {
		return c.fail(cmdName, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("import-legacy 不接受多余位置参数: %v", pos),
			Hint:     "用法: xdial import-legacy [--vault <profiles.enc>] [--key-hex <64-hex>] [--output <library.json>] [--credentials-out <creds.json>] [--sync-keychain] [--dry-run] [--json]",
		})
	}
	if cliErr := validatePlaintextJSONOutputPath("--output", *outputPath); cliErr != nil {
		return c.fail(cmdName, cliErr)
	}
	if cliErr := validatePlaintextJSONOutputPath("--credentials-out", *credsOut); cliErr != nil {
		return c.fail(cmdName, cliErr)
	}

	resolvedVault := strings.TrimSpace(*vaultPath)
	if resolvedVault == "" {
		// With XDIAL_HOME set the host reads <XDIAL_HOME>/configuration/profiles.enc; follow it.
		home := ""
		if os.Getenv("XDIAL_HOME") == "" {
			userHome, err := os.UserHomeDir()
			if err != nil {
				return c.fail(cmdName, &cliError{
					ExitCode: ExitRuntime,
					Code:     "ERR_IO",
					Message:  fmt.Sprintf("无法确定用户主目录: %v", err),
				})
			}
			home = userHome
		}
		resolvedVault = resolveLegacyVaultPath(home)
	}

	var key []byte
	if strings.TrimSpace(*keyHex) != "" {
		parsed, err := legacy.ParseKeychainKey([]byte(*keyHex))
		if err != nil {
			return c.fail(cmdName, &cliError{
				ExitCode: ExitInvalidArg,
				Code:     "ERR_INVALID_KEY",
				Message:  err.Error(),
				Hint:     "提供 64 位十六进制字符串作为 --key-hex",
			})
		}
		key = parsed
	} else {
		loaded, kErr := readLegacyKeychainKey()
		if kErr != nil {
			return c.fail(cmdName, kErr)
		}
		key = loaded
	}

	res, err := legacy.MigrateVaultFile(resolvedVault, key)
	if err != nil {
		code := ExitRuntime
		errCode := "ERR_LEGACY_MIGRATION"
		if os.IsNotExist(err) {
			errCode = "ERR_IO"
		}
		return c.fail(cmdName, &cliError{
			ExitCode: code,
			Code:     errCode,
			Message:  err.Error(),
			Hint:     "确认旧库路径与 AES-256 密钥是否正确（旧文件不会被修改）",
		})
	}

	var writtenLib, writtenCreds, syncedKeychain, hostReload, hostReloadDetail string
	if !*dryRun {
		// Everything that can fail without leaving a trace comes first: which Keychain item to write
		// (never guessed for a custom socket) and the encoding of both documents.
		keychainIdentity := ""
		if *syncKeychain {
			identity, idErr := resolveHostIdentity(c.Global.Identity)
			if idErr != nil {
				return c.fail(cmdName, idErr)
			}
			keychainIdentity = identity
		}
		var credsRaw, libRaw []byte
		if *credsOut != "" {
			raw, err := json.MarshalIndent(res.Credentials, "", "  ")
			if err != nil {
				return c.fail(cmdName, &cliError{
					ExitCode: ExitRuntime,
					Code:     "ERR_JSON_ENCODE",
					Message:  err.Error(),
				})
			}
			credsRaw = append(raw, '\n')
		}
		if *outputPath != "" {
			raw, err := json.MarshalIndent(res.Library, "", "  ")
			if err != nil {
				return c.fail(cmdName, &cliError{
					ExitCode: ExitRuntime,
					Code:     "ERR_JSON_ENCODE",
					Message:  err.Error(),
				})
			}
			libRaw = append(raw, '\n')
		}

		// failPartway reports a failing step together with what the earlier steps already did:
		// nothing is rolled back, so the caller has to know what is on disk and in the Keychain.
		failPartway := func(stepErr *cliError) int {
			details := map[string]any{}
			if existing, ok := stepErr.Details.(map[string]any); ok {
				for k, v := range existing {
					details[k] = v
				}
			}
			details["written_creds"] = writtenCreds
			details["written_library"] = writtenLib
			details["synced_keychain"] = syncedKeychain
			stepErr.Details = details
			var done []string
			if writtenCreds != "" {
				done = append(done, "已写入凭据文件 "+writtenCreds)
			}
			if writtenLib != "" {
				done = append(done, "已写入配置库 "+writtenLib)
			}
			if syncedKeychain != "" {
				done = append(done, "已同步钥匙串 "+syncedKeychain)
			}
			if len(done) > 0 {
				stepErr.Hint = strings.TrimSpace("此前的步骤已完成且不会回滚：" + strings.Join(done, "；") + "。" + stepErr.Hint)
			}
			return c.fail(cmdName, stepErr)
		}

		// Files first, the Keychain last. A file can be written again or deleted; the Keychain item
		// is what the installed app reads, so it is only touched once everything else has worked.
		if credsRaw != nil {
			if err := writeFileAtomic(*credsOut, credsRaw, 0o600); err != nil {
				return failPartway(&cliError{
					ExitCode: ExitRuntime,
					Code:     "ERR_IO",
					Message:  fmt.Sprintf("写入迁移凭据文件失败: %v", err),
				})
			}
			writtenCreds = *credsOut
		}
		if libRaw != nil {
			if err := writeFileAtomic(*outputPath, libRaw, 0o600); err != nil {
				return failPartway(&cliError{
					ExitCode: ExitRuntime,
					Code:     "ERR_IO",
					Message:  fmt.Sprintf("写入迁移配置库失败: %v", err),
				})
			}
			writtenLib = *outputPath
		}
		if *syncKeychain {
			svc, acct := credentialKeychainTarget(keychainIdentity)
			if kErr := keychainSyncFn(svc, acct, res.Credentials); kErr != nil {
				return failPartway(kErr)
			}
			syncedKeychain = svc + "/" + acct
			// A running host keeps credentials in memory and writes that whole set back on its next
			// save, which would silently undo this sync. Make it reload right away.
			hostReload, hostReloadDetail = hostReloadFn(keychainIdentity, c.Global.Identity != "")
		}
	}

	// "written" is true only when something actually landed on disk or in the keychain. Without
	// --output / --credentials-out / --sync-keychain the command is just a preview.
	written := writtenLib != "" || writtenCreds != "" || syncedKeychain != ""

	credRefs := sortedCredentialKeys(res.Credentials)
	payload := struct {
		VaultPath        string                 `json:"vault_path"`
		DryRun           bool                   `json:"dry_run"`
		Written          bool                   `json:"written"`
		Report           legacy.MigrationReport `json:"report"`
		WrittenLibrary   string                 `json:"written_library,omitempty"`
		WrittenCreds     string                 `json:"written_creds,omitempty"`
		SyncedKeychain   string                 `json:"synced_keychain,omitempty"`
		HostReload       string                 `json:"host_reload,omitempty"`
		HostReloadDetail string                 `json:"host_reload_detail,omitempty"`
		CredentialRefs   []string               `json:"credential_refs"`
	}{
		VaultPath:        resolvedVault,
		DryRun:           *dryRun,
		Written:          written,
		Report:           res.Report,
		WrittenLibrary:   writtenLib,
		WrittenCreds:     writtenCreds,
		SyncedKeychain:   syncedKeychain,
		HostReload:       hostReload,
		HostReloadDetail: hostReloadDetail,
		CredentialRefs:   credRefs,
	}

	return c.success(cmdName, payload, func(w io.Writer) error {
		mode := "迁移完成"
		switch {
		case *dryRun:
			mode = "演练报告 (--dry-run，未写入任何文件)"
		case !written:
			mode = "仅预览，未写入任何文件"
		}
		fmt.Fprintf(w, "旧库 %s [%s]\n", mode, resolvedVault)
		fmt.Fprintf(w, "统计: sources=%d, lines=%d, groups=%d, rule_sets=%d, scenarios=%d, secrets=%d\n",
			res.Report.Sources, res.Report.Lines, res.Report.Groups, res.Report.RuleSets, res.Report.Scenarios, res.Report.Secrets)
		if !*dryRun && !written {
			fmt.Fprintln(w, "提示: 加 --output <library.json>（凭据另加 --credentials-out <creds.json>）才会写出迁移结果")
		}
		if writtenLib != "" {
			fmt.Fprintf(w, "已写入配置库: %s (0600)\n", writtenLib)
		}
		if writtenCreds != "" {
			fmt.Fprintf(w, "已写入凭据字典: %s (0600，内容为明文，请妥善保管)\n", writtenCreds)
		}
		if syncedKeychain != "" {
			fmt.Fprintf(w, "已同步凭据至系统钥匙串: %s（只同步凭据，配置库不会因此进入 App）\n", syncedKeychain)
			switch hostReload {
			case hostReloadDone:
				fmt.Fprintln(w, "已通知运行中的宿主重新加载凭据")
			case hostReloadNotRunning:
				fmt.Fprintln(w, "宿主未运行，下次启动时会读取新凭据")
			default:
				fmt.Fprintf(w, "警告: 未能通知宿主重新加载凭据（%s）；请手动执行 `xdial reload`，否则宿主下次保存配置时会用内存里的旧凭据覆盖钥匙串\n", hostReloadDetail)
			}
		}
		if writtenLib != "" {
			nextStep := fmt.Sprintf("xdial library import %s --replace", writtenLib)
			if writtenCreds != "" {
				nextStep = fmt.Sprintf("xdial library import %s --credentials %s --replace", writtenLib, writtenCreds)
			}
			fmt.Fprintf(w, "下一步: 执行 `%s` 才会进入 App（整体替换 App 当前配置库）\n", nextStep)
		}
		if len(res.Report.Skipped) > 0 {
			fmt.Fprintf(w, "跳过项 (%d):\n", len(res.Report.Skipped))
			for _, s := range res.Report.Skipped {
				fmt.Fprintf(w, "  - %s: %s\n", s.Name, s.Reason)
			}
		}
		return nil
	})
}

var keychainSyncFn = syncCredentialsToKeychain

func validatePlaintextJSONOutputPath(flagName, path string) *cliError {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return nil
	}
	if strings.HasSuffix(strings.ToLower(trimmed), ".enc") {
		return &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("%s 不能直接写入加密配置库路径 %q（.enc 由宿主以 AES-256-GCM 加密托管，离线命令仅输出明文 JSON）", flagName, path),
			Hint:     "请改用 .json 文件路径输出明文配置或凭据，切勿直接覆盖 .enc 加密库",
		}
	}
	return nil
}

// credentialKeychainTarget names the Keychain item that holds the credentials of the given host
// install ("release" or "debug", as resolved by resolveHostIdentity).
func credentialKeychainTarget(identity string) (service, account string) {
	service = "com.kafeifei.xdial.v3.credentials"
	if customHome := os.Getenv("XDIAL_HOME"); customHome != "" {
		sum := sha256.Sum256([]byte(customHome))
		service = "com.kafeifei.xdial.v3.credentials." + hex.EncodeToString(sum[:4])
	}
	if identity == "debug" {
		account = "credentials-v3-debug"
	} else {
		account = "credentials-v3"
	}
	return service, account
}

func syncCredentialsToKeychain(service, account string, incoming model.Credentials) *cliError {
	if runtime.GOOS != "darwin" {
		return &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_KEYCHAIN_SYNC",
			Message:  "非 macOS 环境不支持写入系统钥匙串",
			Hint:     "请使用 --credentials-out <file.json> 将凭据写入权限 0600 的 JSON 文件",
		}
	}

	// The item holds ALL of the user's credentials and is rewritten as a whole. Only a definite
	// "item does not exist" may be treated as empty; any other read or parse failure must abort,
	// otherwise the write below would wipe credentials we simply failed to read.
	merged := model.Credentials{}
	existingRaw, readErr := readKeychainRawSecret(service, account)
	switch {
	case errors.Is(readErr, errKeychainItemNotFound):
		// First sync for this identity: start from an empty set.
	case readErr != nil:
		return &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_KEYCHAIN_SYNC",
			Message:  fmt.Sprintf("读取钥匙串现有凭据 (%s/%s) 失败，已中止同步以免覆盖现有凭据: %v", service, account, readErr),
			Hint:     "确认当前用户登录钥匙串已解锁并允许访问，或改用 --credentials-out 导出 JSON 文件",
		}
	case len(bytes.TrimSpace(existingRaw)) > 0:
		var existing model.Credentials
		if err := json.Unmarshal(existingRaw, &existing); err != nil {
			return &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_KEYCHAIN_SYNC",
				Message:  fmt.Sprintf("钥匙串现有凭据 (%s/%s) 无法解析，已中止同步以免覆盖现有凭据: %v", service, account, err),
				Hint:     "改用 --credentials-out 导出 JSON 文件，再用 `xdial library import <file> --credentials <creds> --replace` 导入",
			}
		}
		for k, v := range existing {
			merged[k] = v
		}
	}
	for k, v := range incoming {
		if v != "" {
			merged[k] = v
		}
	}

	encoded, err := json.Marshal(merged)
	if err != nil {
		return &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_JSON_ENCODE",
			Message:  err.Error(),
		}
	}

	if err := writeKeychainRawSecret(service, account, encoded); err != nil {
		return &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_KEYCHAIN_SYNC",
			Message:  fmt.Sprintf("同步凭据至钥匙串 (%s/%s) 失败: %v", service, account, err),
			Hint:     "确认当前用户登录钥匙串已解锁，或改用 --credentials-out 导出 JSON 文件",
		}
	}
	return nil
}

func writeKeychainRawSecret(service, account string, secret []byte) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	hexSecret := hex.EncodeToString(secret)
	stdinLine := fmt.Sprintf("add-generic-password -U -s %q -a %q -X %s\n", service, account, hexSecret)
	cmd := exec.CommandContext(ctx, securityBinaryPath, "-i")
	cmd.Stdin = strings.NewReader(stdinLine)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		detail := strings.TrimSpace(stderr.String())
		if detail != "" {
			return fmt.Errorf("%w: %s", err, detail)
		}
		return err
	}
	return nil
}

// securityBinaryPath is a variable so tests can substitute a fake `security` executable.
var securityBinaryPath = "/usr/bin/security"

// errKeychainItemNotFound means the item definitely does not exist, as opposed to a keychain that
// is locked, denied, timed out or otherwise unreadable.
var errKeychainItemNotFound = errors.New("钥匙串条目不存在")

// securityExitItemNotFound is the exit status `security` uses for errSecItemNotFound.
const securityExitItemNotFound = 44

func readKeychainRawSecret(service, account string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, securityBinaryPath,
		"find-generic-password",
		"-s", service,
		"-a", account,
		"-g",
	)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) && exitErr.ExitCode() == securityExitItemNotFound {
			return nil, errKeychainItemNotFound
		}
		if detail := securityFailureDetail(stderr.Bytes()); detail != "" {
			return nil, fmt.Errorf("%w: %s", err, detail)
		}
		return nil, err
	}
	return parseSecurityGenericPasswordOutput(stderr.Bytes())
}

// securityFailureDetail extracts the tool's own diagnostic line. `-g` prints the secret on stderr,
// so anything that is not a "security:" diagnostic is dropped rather than echoed.
func securityFailureDetail(stderr []byte) string {
	for _, rawLine := range bytes.Split(stderr, []byte("\n")) {
		line := strings.TrimSpace(string(rawLine))
		if strings.HasPrefix(line, "security:") {
			return line
		}
	}
	return ""
}

func parseSecurityGenericPasswordOutput(stderr []byte) ([]byte, error) {
	const prefix = "password: "
	for _, rawLine := range bytes.Split(stderr, []byte("\n")) {
		line := bytes.TrimSuffix(rawLine, []byte("\r"))
		if !bytes.HasPrefix(line, []byte(prefix)) {
			continue
		}
		rest := line[len(prefix):]
		if len(rest) == 0 {
			return []byte{}, nil
		}
		if bytes.HasPrefix(rest, []byte("0x")) || bytes.HasPrefix(rest, []byte("0X")) {
			hexPart := rest[2:]
			end := 0
			for end < len(hexPart) {
				b := hexPart[end]
				if (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F') {
					end++
				} else {
					break
				}
			}
			if end == 0 || end%2 != 0 {
				return nil, fmt.Errorf("钥匙串二进制输出十六进制长度异常 (%d)", end)
			}
			out := make([]byte, end/2)
			if _, err := hex.Decode(out, hexPart[:end]); err != nil {
				return nil, err
			}
			return out, nil
		}
		if rest[0] == '"' && len(rest) >= 2 && rest[len(rest)-1] == '"' {
			inner := rest[1 : len(rest)-1]
			out := make([]byte, len(inner))
			copy(out, inner)
			return out, nil
		}
		out := make([]byte, len(rest))
		copy(out, rest)
		return out, nil
	}
	return nil, fmt.Errorf("未在 security 输出中找到 password 字段")
}

func readLegacyKeychainKey() ([]byte, *cliError) {
	if runtime.GOOS != "darwin" {
		return nil, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_LEGACY_KEYCHAIN",
			Message:  "非 macOS 环境无法自动读取系统钥匙串",
			Hint:     "请通过 --key-hex 传入 64 位十六进制密钥",
		}
	}
	raw, err := readKeychainRawSecret(legacy.LegacyKeychainService, legacy.LegacyKeychainAccount)
	if err != nil {
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_LEGACY_KEYCHAIN",
			Message:  fmt.Sprintf("从钥匙串读取旧库密钥失败: %v", err),
			Hint:     "确认当前用户钥匙串存在该密钥，或显式传入 --key-hex",
		}
	}
	key, parseErr := legacy.ParseKeychainKey(raw)
	if parseErr != nil {
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_LEGACY_KEYCHAIN",
			Message:  fmt.Sprintf("钥匙串中的旧库密钥格式无效: %v", parseErr),
			Hint:     "可显式通过 --key-hex 提供 64 位十六进制密钥",
		}
	}
	return key, nil
}

func loadLibraryFile(path string) (*model.Library, *cliError) {
	_, lib, cliErr := loadLibraryFileRaw(path)
	return lib, cliErr
}

// loadLibraryFileRaw also returns the file's bytes for callers that forward the document as-is.
func loadLibraryFileRaw(path string) ([]byte, *model.Library, *cliError) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_IO",
			Message:  fmt.Sprintf("读取配置文件 %s 失败: %v", path, err),
			Hint:     "确认文件路径存在且当前用户有读取权限",
		}
	}
	lib, err := model.ParseLibrary(data)
	if err != nil {
		return nil, nil, &cliError{
			ExitCode: ExitValidation,
			Code:     "ERR_CONFIG_INVALID",
			Message:  fmt.Sprintf("解析配置库 JSON 失败: %v", err),
			Hint:     "检查 JSON 语法与字段类型是否正确",
		}
	}
	return data, lib, nil
}

// validationCLIError wraps a model.Validate failure, exposing the individual issues in details.
func validationCLIError(err error) *cliError {
	var ve *model.ValidationError
	var details any
	if errorsAsValidation(err, &ve) {
		details = ve.Issues
	}
	return &cliError{
		ExitCode: ExitValidation,
		Code:     "ERR_VALIDATION",
		Message:  err.Error(),
		Hint:     "请根据校验问题修正配置库 JSON 字段或引用关系",
		Details:  details,
	}
}

func loadCredentialsFile(path string) (model.Credentials, *cliError) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_IO",
			Message:  fmt.Sprintf("读取凭据文件 %s 失败: %v", path, err),
		}
	}
	var creds model.Credentials
	if err := json.Unmarshal(data, &creds); err != nil {
		return nil, &cliError{
			ExitCode: ExitValidation,
			Code:     "ERR_CREDENTIALS_INVALID",
			Message:  fmt.Sprintf("解析凭据 JSON 失败: %v", err),
		}
	}
	if creds == nil {
		creds = model.Credentials{}
	}
	return creds, nil
}

func loadSubscriptionSource(src string) (content []byte, sourceURL string, cliErr *cliError) {
	u, err := url.Parse(src)
	if err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Host != "" {
		client := &http.Client{Timeout: httpFetchTimeout}
		req, reqErr := http.NewRequest(http.MethodGet, src, nil)
		if reqErr != nil {
			return nil, "", &cliError{
				ExitCode: ExitInvalidArg,
				Code:     "ERR_INVALID_ARGS",
				Message:  fmt.Sprintf("无效的订阅 URL: %v", reqErr),
			}
		}
		req.Header.Set("User-Agent", "XDial/"+Version)
		resp, respErr := client.Do(req)
		if respErr != nil {
			return nil, "", &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_FETCH_FAILED",
				Message:  fmt.Sprintf("拉取订阅 URL 失败: %v", respErr),
				Hint:     "检查网络连接、代理设置或 URL 是否可访问（超时 15s）",
			}
		}
		defer resp.Body.Close()
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return nil, "", &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_FETCH_FAILED",
				Message:  fmt.Sprintf("订阅服务器返回 HTTP %d", resp.StatusCode),
			}
		}
		data, readErr := io.ReadAll(io.LimitReader(resp.Body, maxHTTPSubscriptionBytes+1))
		if readErr != nil {
			return nil, "", &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_FETCH_FAILED",
				Message:  fmt.Sprintf("读取订阅响应失败: %v", readErr),
			}
		}
		if len(data) > maxHTTPSubscriptionBytes {
			return nil, "", &cliError{
				ExitCode: ExitValidation,
				Code:     "ERR_SUBSCRIPTION_INVALID",
				Message:  fmt.Sprintf("订阅内容超过大小上限 (%d MiB)", maxHTTPSubscriptionBytes>>20),
			}
		}
		return data, src, nil
	}

	data, readErr := os.ReadFile(src)
	if readErr != nil {
		return nil, "", &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_IO",
			Message:  fmt.Sprintf("读取订阅文件 %s 失败: %v", src, readErr),
		}
	}
	return data, "", nil
}

func collectRequiredCredentials(lib *model.Library) []string {
	return collectCredentialRefs(lib, func(model.Line) bool { return true })
}

// sourceCredentialRefs lists the credential keys referenced by the lines of one source.
func sourceCredentialRefs(lib *model.Library, sourceID string) []string {
	return collectCredentialRefs(lib, func(ln model.Line) bool { return ln.SourceID == sourceID })
}

// collectCredentialRefs returns the sorted, de-duplicated credential keys of the selected lines.
func collectCredentialRefs(lib *model.Library, include func(model.Line) bool) []string {
	seen := map[string]bool{}
	add := func(ref string) {
		if ref != "" {
			seen[ref] = true
		}
	}
	for _, ln := range lib.Lines {
		if !include(ln) {
			continue
		}
		add(ln.CredentialRef)
		add(ln.ObfsPasswordRef)
		if ln.OpenConnect != nil {
			add(ln.OpenConnect.TOTPCredentialRef)
			add(ln.OpenConnect.CookieRef)
		}
		if ln.Tailscale != nil {
			add(ln.Tailscale.AuthKeyRef)
		}
		if ln.WireGuard != nil {
			add(ln.WireGuard.PrivateKeyRef)
			for _, p := range ln.WireGuard.Peers {
				add(p.PreSharedKeyRef)
			}
		}
	}
	out := make([]string, 0, len(seen))
	for k := range seen {
		out = append(out, k)
	}
	slices.Sort(out)
	return out
}

func sortedCredentialKeys(creds model.Credentials) []string {
	out := make([]string, 0, len(creds))
	for k := range creds {
		out = append(out, k)
	}
	slices.Sort(out)
	return out
}

func hasSourceID(lib *model.Library, id string) bool {
	for _, s := range lib.Sources {
		if s.ID == id {
			return true
		}
	}
	return false
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
	}
	tmp, err := os.CreateTemp(dir, ".xdial-tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func errorsAsValidation(err error, target **model.ValidationError) bool {
	ve, ok := err.(*model.ValidationError)
	if ok {
		*target = ve
		return true
	}
	return false
}

func nonNilSlice(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}
