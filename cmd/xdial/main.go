package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
)

const (
	SchemaVersion = 1

	ExitOK          = 0
	ExitInvalidArg  = 2
	ExitValidation  = 3
	ExitHostUnavail = 4
	ExitRuntime     = 5
)

// Version can be overridden at build time via -ldflags "-X main.Version=..."
var Version = "3.0.0-dev"

type cliError struct {
	ExitCode int
	Code     string
	Message  string
	Hint     string
	Details  any
}

func (e *cliError) Error() string {
	return e.Message
}

type jsonEnvelope struct {
	SchemaVersion int        `json:"schema_version"`
	OK            bool       `json:"ok"`
	Command       string     `json:"command"`
	Data          any        `json:"data,omitempty"`
	Error         *errorBody `json:"error,omitempty"`
}

type errorBody struct {
	Code    string `json:"code"`
	Message string `json:"message"`
	Hint    string `json:"hint,omitempty"`
	Details any    `json:"details,omitempty"`
}

type globalConfig struct {
	JSON     bool
	Identity string // "", "release", or "debug"
	Help     bool
}

type execContext struct {
	Global globalConfig
	Stdout io.Writer
	Stderr io.Writer
}

func main() {
	code := run(os.Args[1:], os.Stdout, os.Stderr)
	os.Exit(code)
}

func run(args []string, stdout, stderr io.Writer) int {
	g, rest, gErr := extractGlobalFlags(args)
	ctx := &execContext{
		Global: g,
		Stdout: stdout,
		Stderr: stderr,
	}
	if gErr != nil {
		return ctx.fail("xdial", gErr)
	}

	if g.Help && len(rest) == 0 {
		return ctx.printRootHelp()
	}
	if len(rest) == 0 {
		return ctx.fail("xdial", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "缺少子命令",
			Hint:     "运行 `xdial --help` 或 `xdial schema --json` 查看可用命令",
		})
	}

	cmd := rest[0]
	subArgs := rest[1:]

	if g.Help || hasHelpFlag(subArgs) {
		if (cmd == "config" || cmd == "sub" || cmd == "library") && len(subArgs) > 0 && !strings.HasPrefix(subArgs[0], "-") {
			return ctx.printSubHelp(cmd + " " + subArgs[0])
		}
		return ctx.printSubHelp(cmd)
	}

	switch cmd {
	case "version":
		return ctx.handleVersion(subArgs)
	case "schema":
		return ctx.handleSchema(subArgs)
	case "init":
		return ctx.handleInit(subArgs)
	case "config":
		return ctx.handleConfig(subArgs)
	case "explain":
		return ctx.handleExplain(subArgs)
	case "sub":
		return ctx.handleSub(subArgs)
	case "import-legacy":
		return ctx.handleImportLegacy(subArgs)
	case "status":
		return ctx.handleStatus(subArgs)
	case "connect":
		return ctx.handleConnect(subArgs)
	case "disconnect":
		return ctx.handleDisconnect(subArgs)
	case "switch":
		return ctx.handleSwitch(subArgs)
	case "select":
		return ctx.handleSelect(subArgs)
	case "urltest":
		return ctx.handleURLTest(subArgs)
	case "logs":
		return ctx.handleLogs(subArgs)
	case "doctor":
		return ctx.handleDoctor(subArgs)
	case "reload":
		return ctx.handleReload(subArgs)
	case "library":
		return ctx.handleLibrary(subArgs)
	default:
		return ctx.fail("xdial", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_UNKNOWN_COMMAND",
			Message:  fmt.Sprintf("未知子命令 %q", cmd),
			Hint:     "运行 `xdial --help` 或 `xdial schema --json` 查看支持的子命令",
		})
	}
}

// extractGlobalFlags extracts --json, --identity, and -h/--help regardless of position.
func extractGlobalFlags(args []string) (globalConfig, []string, *cliError) {
	var cfg globalConfig
	rest := make([]string, 0, len(args))
	afterDashDash := false

	for i := 0; i < len(args); i++ {
		a := args[i]
		if afterDashDash {
			rest = append(rest, a)
			continue
		}
		if a == "--" {
			afterDashDash = true
			rest = append(rest, a)
			continue
		}
		switch {
		case a == "--json" || a == "-json":
			cfg.JSON = true
		case strings.HasPrefix(a, "--json="):
			v := strings.TrimPrefix(a, "--json=")
			b, err := parseBoolFlag(v)
			if err != nil {
				return cfg, nil, &cliError{
					ExitCode: ExitInvalidArg,
					Code:     "ERR_INVALID_ARGS",
					Message:  fmt.Sprintf("无效的 --json 值 %q", v),
					Hint:     "使用 --json 或 --json=true/false",
				}
			}
			cfg.JSON = b
		case a == "-h" || a == "--help" || a == "-help":
			cfg.Help = true
		case a == "--identity" || a == "-identity":
			if i+1 >= len(args) {
				return cfg, nil, &cliError{
					ExitCode: ExitInvalidArg,
					Code:     "ERR_INVALID_ARGS",
					Message:  "--identity 缺少参数值",
					Hint:     "合法值为 release 或 debug",
				}
			}
			i++
			cfg.Identity = strings.TrimSpace(args[i])
		case strings.HasPrefix(a, "--identity="):
			cfg.Identity = strings.TrimSpace(strings.TrimPrefix(a, "--identity="))
		case strings.HasPrefix(a, "-identity="):
			cfg.Identity = strings.TrimSpace(strings.TrimPrefix(a, "-identity="))
		default:
			rest = append(rest, a)
		}
	}

	if cfg.Identity != "" && cfg.Identity != "release" && cfg.Identity != "debug" {
		return cfg, nil, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("无效的 --identity %q（仅支持 release 或 debug）", cfg.Identity),
			Hint:     "使用 --identity release 或 --identity debug",
		}
	}
	return cfg, rest, nil
}

func parseBoolFlag(s string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "1", "t", "true", "yes":
		return true, nil
	case "0", "f", "false", "no":
		return false, nil
	default:
		return false, fmt.Errorf("invalid bool %q", s)
	}
}

func hasHelpFlag(args []string) bool {
	for _, a := range args {
		if a == "--" {
			return false
		}
		if a == "-h" || a == "--help" || a == "-help" {
			return true
		}
	}
	return false
}

// parseCommandArgs allows flags to appear before, between, or after positional arguments.
func parseCommandArgs(fs *flag.FlagSet, args []string) ([]string, *cliError) {
	fs.SetOutput(io.Discard)

	var flagArgs []string
	var posArgs []string
	afterDashDash := false

	for i := 0; i < len(args); i++ {
		a := args[i]
		if afterDashDash {
			posArgs = append(posArgs, a)
			continue
		}
		if a == "--" {
			afterDashDash = true
			continue
		}
		if strings.HasPrefix(a, "-") && a != "-" {
			name := strings.TrimLeft(a, "-")
			hasEq := false
			if eqIdx := strings.IndexByte(name, '='); eqIdx >= 0 {
				name = name[:eqIdx]
				hasEq = true
			}
			f := fs.Lookup(name)
			if f == nil {
				return nil, &cliError{
					ExitCode: ExitInvalidArg,
					Code:     "ERR_INVALID_ARGS",
					Message:  fmt.Sprintf("未知参数 %q", a),
					Hint:     "添加 --help 查看该命令支持的选项",
				}
			}
			flagArgs = append(flagArgs, a)
			if !hasEq && !isBoolFlag(f) {
				if i+1 >= len(args) {
					return nil, &cliError{
						ExitCode: ExitInvalidArg,
						Code:     "ERR_INVALID_ARGS",
						Message:  fmt.Sprintf("选项 %s 缺少参数值", a),
						Hint:     "添加 --help 查看该命令支持的选项",
					}
				}
				i++
				flagArgs = append(flagArgs, args[i])
			}
		} else {
			posArgs = append(posArgs, a)
		}
	}

	if err := fs.Parse(flagArgs); err != nil {
		return nil, &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("参数解析失败: %v", err),
			Hint:     "添加 --help 查看该命令支持的选项",
		}
	}
	outPos := make([]string, 0, fs.NArg()+len(posArgs))
	outPos = append(outPos, fs.Args()...)
	outPos = append(outPos, posArgs...)
	return outPos, nil
}

type boolFlag interface {
	IsBoolFlag() bool
}

func isBoolFlag(f *flag.Flag) bool {
	bf, ok := f.Value.(boolFlag)
	return ok && bf.IsBoolFlag()
}

func (c *execContext) success(cmd string, data any, humanFn func(io.Writer) error) int {
	if c.Global.JSON {
		env := jsonEnvelope{
			SchemaVersion: SchemaVersion,
			OK:            true,
			Command:       cmd,
			Data:          data,
		}
		enc := json.NewEncoder(c.Stdout)
		enc.SetEscapeHTML(false)
		enc.SetIndent("", "  ")
		if err := enc.Encode(env); err != nil {
			return c.fail(cmd, &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_JSON_ENCODE",
				Message:  err.Error(),
			})
		}
		return ExitOK
	}
	if humanFn != nil {
		if err := humanFn(c.Stdout); err != nil {
			return c.fail(cmd, &cliError{
				ExitCode: ExitRuntime,
				Code:     "ERR_OUTPUT",
				Message:  err.Error(),
			})
		}
	}
	return ExitOK
}

func (c *execContext) fail(cmd string, err error) int {
	var ce *cliError
	if !errors.As(err, &ce) {
		ce = &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_RUNTIME",
			Message:  err.Error(),
		}
	}
	if ce.ExitCode == 0 {
		ce.ExitCode = ExitRuntime
	}
	if ce.Code == "" {
		ce.Code = "ERR_RUNTIME"
	}

	if c.Global.JSON {
		env := jsonEnvelope{
			SchemaVersion: SchemaVersion,
			OK:            false,
			Command:       cmd,
			Error: &errorBody{
				Code:    ce.Code,
				Message: ce.Message,
				Hint:    ce.Hint,
				Details: ce.Details,
			},
		}
		enc := json.NewEncoder(c.Stdout)
		enc.SetEscapeHTML(false)
		enc.SetIndent("", "  ")
		_ = enc.Encode(env)
		return ce.ExitCode
	}

	fmt.Fprintf(c.Stderr, "错误 [%s]: %s\n", ce.Code, ce.Message)
	if ce.Hint != "" {
		fmt.Fprintf(c.Stderr, "提示: %s\n", ce.Hint)
	}
	return ce.ExitCode
}

func (c *execContext) printRootHelp() int {
	doc := buildSchemaDoc()
	if c.Global.JSON {
		return c.success("help", doc, nil)
	}
	fmt.Fprintln(c.Stdout, "XDial v3 CLI — 面向人与 AI 的网络场景分流工具")
	fmt.Fprintln(c.Stdout, "\n用法:")
	fmt.Fprintln(c.Stdout, "  xdial [--json] [--identity <release|debug>] <command> [args...]")
	fmt.Fprintln(c.Stdout, "\n离线子命令 (无需宿主运行):")
	for _, cmd := range doc.Commands {
		if cmd.Mode == "offline" {
			fmt.Fprintf(c.Stdout, "  %-28s %s\n", cmd.Usage, cmd.Summary)
		}
	}
	fmt.Fprintln(c.Stdout, "\n在线控制子命令 (连接宿主控制 socket):")
	for _, cmd := range doc.Commands {
		if cmd.Mode != "offline" {
			fmt.Fprintf(c.Stdout, "  %-28s %s\n", cmd.Usage, cmd.Summary)
		}
	}
	fmt.Fprintln(c.Stdout, "\n全局选项:")
	fmt.Fprintln(c.Stdout, "  --json                       以标准 JSON 信封输出结果（位置灵活）")
	fmt.Fprintln(c.Stdout, "  --identity <release|debug>   指定宿主身份（默认自动检测或 release；支持 XDIAL_SOCKET 覆盖）")
	fmt.Fprintln(c.Stdout, "  -h, --help                   显示帮助信息")
	fmt.Fprintln(c.Stdout, "\n退出码:")
	for _, ec := range doc.ExitCodes {
		fmt.Fprintf(c.Stdout, "  %d  %s\n", ec.Code, ec.Meaning)
	}
	return ExitOK
}

func (c *execContext) printSubHelp(name string) int {
	doc := buildSchemaDoc()
	var matched []commandSchema
	for _, cmd := range doc.Commands {
		if cmd.Name == name || strings.HasPrefix(cmd.Name, name+" ") {
			matched = append(matched, cmd)
		}
	}
	if len(matched) == 0 {
		return c.fail("xdial", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_UNKNOWN_COMMAND",
			Message:  fmt.Sprintf("未知子命令 %q", name),
			Hint:     "运行 `xdial --help` 或 `xdial schema --json` 查看支持的子命令",
		})
	}
	if c.Global.JSON {
		if len(matched) == 1 {
			return c.success("help", matched[0], nil)
		}
		return c.success("help", matched, nil)
	}
	for i, cmd := range matched {
		if i > 0 {
			fmt.Fprintln(c.Stdout)
		}
		fmt.Fprintf(c.Stdout, "命令: %s (%s)\n", cmd.Name, cmd.Mode)
		fmt.Fprintf(c.Stdout, "用法: %s\n", cmd.Usage)
		fmt.Fprintf(c.Stdout, "说明: %s\n", cmd.Summary)
		if len(cmd.Args) > 0 {
			fmt.Fprintln(c.Stdout, "位置参数:")
			for _, a := range cmd.Args {
				req := "可选"
				if a.Required {
					req = "必填"
				}
				fmt.Fprintf(c.Stdout, "  %-18s [%s] %s\n", a.Name, req, a.Description)
			}
		}
		if len(cmd.Flags) > 0 {
			fmt.Fprintln(c.Stdout, "选项:")
			for _, f := range cmd.Flags {
				fmt.Fprintf(c.Stdout, "  %-22s (%s) %s\n", f.Name, f.Type, f.Description)
			}
		}
	}
	return ExitOK
}
