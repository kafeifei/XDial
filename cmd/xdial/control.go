package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

const (
	defaultControlTimeout = 10 * time.Second
	connectControlTimeout = 25 * time.Second
	maxControlRespBytes   = 16 << 20 // 16 MiB
)

func controlMethodTimeout(method string) time.Duration {
	switch method {
	case "connect", "switch", "urltest":
		return connectControlTimeout
	default:
		return defaultControlTimeout
	}
}

type controlRequest struct {
	Method string         `json:"method"`
	Params map[string]any `json:"params,omitempty"`
}

type controlResponse struct {
	OK    bool            `json:"ok"`
	Data  json.RawMessage `json:"data,omitempty"`
	Error *errorBody      `json:"error,omitempty"`
}

func resolveControlSocket(identityFlag string) (sockPath string, resolvedIdentity string, isEnvOverride bool, err *cliError) {
	if envSock := strings.TrimSpace(os.Getenv("XDIAL_SOCKET")); envSock != "" {
		id := identityFlag
		if id == "" {
			id = "custom"
		}
		return envSock, id, true, nil
	}

	home, hErr := os.UserHomeDir()
	if hErr != nil {
		return "", "", false, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_IO",
			Message:  fmt.Sprintf("无法获取用户主目录: %v", hErr),
		}
	}

	v3Root := filepath.Join(home, ".xdial", "v3")
	if customHome := os.Getenv("XDIAL_HOME"); customHome != "" {
		v3Root = customHome
	}
	releaseSock := filepath.Join(v3Root, "run", "release", "control.sock")
	debugSock := filepath.Join(v3Root, "run", "debug", "control.sock")

	id := identityFlag
	if id == "" {
		if isUnixSocketAlive(releaseSock) {
			id = "release"
		} else if isUnixSocketAlive(debugSock) {
			id = "debug"
		} else if _, statErr := os.Stat(releaseSock); statErr == nil {
			id = "release"
		} else if _, statErr := os.Stat(debugSock); statErr == nil {
			id = "debug"
		} else {
			id = "release"
		}
	}

	if id == "debug" {
		return debugSock, "debug", false, nil
	}
	return releaseSock, "release", false, nil
}

func isUnixSocketAlive(sockPath string) bool {
	c, err := net.DialTimeout("unix", sockPath, 200*time.Millisecond)
	if err != nil {
		return false
	}
	_ = c.Close()
	return true
}

func callControlSocket(sockPath string, method string, params map[string]any) (json.RawMessage, *cliError) {
	conn, err := net.DialTimeout("unix", sockPath, 2*time.Second)
	if err != nil {
		return nil, &cliError{
			ExitCode: ExitHostUnavail,
			Code:     "ERR_HOST_UNAVAILABLE",
			Message:  fmt.Sprintf("无法连接到宿主控制 socket (%s): %v", sockPath, err),
			Hint:     "请先启动 XDial 应用，或通过 --identity <release|debug> / XDIAL_SOCKET 指定正确的控制 socket",
		}
	}
	defer conn.Close()

	timeout := controlMethodTimeout(method)
	_ = conn.SetDeadline(time.Now().Add(timeout))

	reqBytes, mErr := json.Marshal(controlRequest{
		Method: method,
		Params: params,
	})
	if mErr != nil {
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_JSON_ENCODE",
			Message:  mErr.Error(),
		}
	}
	reqBytes = append(reqBytes, '\n')
	if _, wErr := conn.Write(reqBytes); wErr != nil {
		return nil, &cliError{
			ExitCode: ExitHostUnavail,
			Code:     "ERR_SOCKET_WRITE",
			Message:  fmt.Sprintf("向宿主发送请求失败: %v", wErr),
			Hint:     "确认宿主控制服务正在监听且连接未中断",
		}
	}

	return parseControlResponse(conn, timeout)
}

func parseControlResponse(r io.Reader, timeout time.Duration) (json.RawMessage, *cliError) {
	reader := bufio.NewReader(io.LimitReader(r, maxControlRespBytes+1))
	line, rErr := reader.ReadBytes('\n')
	if len(line) > maxControlRespBytes {
		return nil, &cliError{
			ExitCode: ExitHostUnavail,
			Code:     "ERR_SOCKET_READ",
			Message:  "控制端响应超过 16 MiB 上限",
			Hint:     "请减少单次查询返回量（例如使用 logs --limit 限制条数）",
		}
	}
	if rErr != nil && (rErr != io.EOF || len(line) == 0) {
		return nil, &cliError{
			ExitCode: ExitHostUnavail,
			Code:     "ERR_SOCKET_READ",
			Message:  fmt.Sprintf("读取宿主响应失败: %v", rErr),
			Hint:     fmt.Sprintf("宿主可能正在关闭或超时未响应（超时 %s）", timeout),
		}
	}

	var resp controlResponse
	if uErr := json.Unmarshal(line, &resp); uErr != nil {
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_PROTOCOL_INVALID",
			Message:  fmt.Sprintf("解析宿主 JSON 响应失败: %v", uErr),
		}
	}

	if !resp.OK {
		errCode := "ERR_REMOTE_ERROR"
		errMsg := "宿主返回操作失败"
		errHint := ""
		var details any
		if resp.Error != nil {
			if resp.Error.Code != "" {
				errCode = resp.Error.Code
			}
			if resp.Error.Message != "" {
				errMsg = resp.Error.Message
			}
			errHint = resp.Error.Hint
			details = resp.Error.Details
		}
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     errCode,
			Message:  errMsg,
			Hint:     errHint,
			Details:  details,
		}
	}

	if len(resp.Data) == 0 {
		return json.RawMessage(`{}`), nil
	}
	return resp.Data, nil
}

func (c *execContext) invokeControl(cmdName, method string, params map[string]any) int {
	sockPath, _, _, sockErr := resolveControlSocket(c.Global.Identity)
	if sockErr != nil {
		return c.fail(cmdName, sockErr)
	}
	data, rpcErr := callControlSocket(sockPath, method, params)
	if rpcErr != nil {
		return c.fail(cmdName, rpcErr)
	}
	return c.success(cmdName, data, func(w io.Writer) error {
		return printRawDataHuman(w, cmdName, data)
	})
}

func (c *execContext) handleStatus(args []string) int {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("status", cliErr)
	}
	if len(pos) > 0 {
		return c.fail("status", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("status 不接受多余参数: %v", pos),
			Hint:     "用法: xdial status [--json]",
		})
	}
	return c.invokeControl("status", "status", nil)
}

func (c *execContext) handleConnect(args []string) int {
	fs := flag.NewFlagSet("connect", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("connect", cliErr)
	}
	if len(pos) > 1 {
		return c.fail("connect", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "connect 最多接受 1 个参数: [scenario-id]",
			Hint:     "用法: xdial connect [scenario-id] [--json]",
		})
	}
	var params map[string]any
	if len(pos) == 1 && strings.TrimSpace(pos[0]) != "" {
		params = map[string]any{"scenario_id": pos[0]}
	}
	return c.invokeControl("connect", "connect", params)
}

func (c *execContext) handleDisconnect(args []string) int {
	fs := flag.NewFlagSet("disconnect", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("disconnect", cliErr)
	}
	if len(pos) > 0 {
		return c.fail("disconnect", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("disconnect 不接受多余参数: %v", pos),
			Hint:     "用法: xdial disconnect [--json]",
		})
	}
	return c.invokeControl("disconnect", "disconnect", nil)
}

func (c *execContext) handleSwitch(args []string) int {
	fs := flag.NewFlagSet("switch", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("switch", cliErr)
	}
	if len(pos) != 1 || strings.TrimSpace(pos[0]) == "" {
		return c.fail("switch", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "switch 需要 1 个参数: <scenario-id>",
			Hint:     "用法: xdial switch <scenario-id> [--json]",
		})
	}
	return c.invokeControl("switch", "switch", map[string]any{
		"scenario_id": pos[0],
	})
}

func (c *execContext) handleSelect(args []string) int {
	fs := flag.NewFlagSet("select", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("select", cliErr)
	}
	if len(pos) != 2 || strings.TrimSpace(pos[0]) == "" || strings.TrimSpace(pos[1]) == "" {
		return c.fail("select", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "select 需要 2 个参数: <group-id> <outbound-id>",
			Hint:     "用法: xdial select <group-id> <outbound-id> [--json]",
		})
	}
	return c.invokeControl("select", "select", map[string]any{
		"group_id":    pos[0],
		"outbound_id": pos[1],
	})
}

func (c *execContext) handleURLTest(args []string) int {
	fs := flag.NewFlagSet("urltest", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("urltest", cliErr)
	}
	if len(pos) > 1 {
		return c.fail("urltest", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  "urltest 最多接受 1 个参数: [group-id]",
			Hint:     "用法: xdial urltest [group-id] [--json]",
		})
	}
	var params map[string]any
	if len(pos) == 1 && strings.TrimSpace(pos[0]) != "" {
		params = map[string]any{"group_id": pos[0]}
	}
	return c.invokeControl("urltest", "urltest", params)
}

func (c *execContext) handleLogs(args []string) int {
	fs := flag.NewFlagSet("logs", flag.ContinueOnError)
	limit := fs.Int("limit", 100, "maximum log entries")
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("logs", cliErr)
	}
	if len(pos) > 0 {
		return c.fail("logs", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("logs 不接受多余位置参数: %v", pos),
			Hint:     "用法: xdial logs [--limit <n>] [--json]",
		})
	}
	if *limit <= 0 {
		return c.fail("logs", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("--limit 必须大于 0（当前 %d）", *limit),
			Hint:     "例如: xdial logs --limit 50",
		})
	}
	return c.invokeControl("logs", "logs", map[string]any{
		"limit": *limit,
	})
}

type doctorCheck struct {
	Name   string `json:"name"`
	Status string `json:"status"` // "ok", "warn", "error"
	Detail string `json:"detail"`
	Hint   string `json:"hint,omitempty"`
}

type doctorReport struct {
	HostRunning bool            `json:"host_running"`
	Identity    string          `json:"identity"`
	SocketPath  string          `json:"socket_path"`
	Checks      []doctorCheck   `json:"checks"`
	Host        json.RawMessage `json:"host,omitempty"`
	Hints       []string        `json:"hints,omitempty"`
}

func (c *execContext) handleDoctor(args []string) int {
	fs := flag.NewFlagSet("doctor", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("doctor", cliErr)
	}
	if len(pos) > 0 {
		return c.fail("doctor", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("doctor 不接受多余参数: %v", pos),
			Hint:     "用法: xdial doctor [--json]",
		})
	}

	sockPath, identity, isEnvOverride, sockErr := resolveControlSocket(c.Global.Identity)
	if sockErr != nil {
		return c.fail("doctor", sockErr)
	}

	report := doctorReport{
		Identity:   identity,
		SocketPath: sockPath,
	}

	data, rpcErr := callControlSocket(sockPath, "doctor", nil)
	if rpcErr == nil {
		report.HostRunning = true
		report.Host = data
		report.Checks = append(report.Checks, doctorCheck{
			Name:   "control_socket",
			Status: "ok",
			Detail: fmt.Sprintf("宿主控制服务在线 (%s)", sockPath),
		})
		appendHostDoctorChecks(&report, data)
	} else if rpcErr.ExitCode == ExitHostUnavail {
		report.HostRunning = false
		report.Checks = append(report.Checks, doctorCheck{
			Name:   "control_socket",
			Status: "warn",
			Detail: fmt.Sprintf("宿主控制服务未运行或无法连接 (%s): %s", sockPath, rpcErr.Message),
			Hint:   "请启动 XDial.app（或使用 --identity debug 连接 XDial Debug），之后再执行 `xdial status` 验证连接",
		})
		report.Hints = append(report.Hints,
			"宿主未运行：请打开 XDial 应用，离线命令（config check/compile、explain、sub、import-legacy）仍可直接使用。",
		)
		if isEnvOverride {
			report.Hints = append(report.Hints, fmt.Sprintf("当前通过 XDIAL_SOCKET=%s 指定了自定义 socket 路径。", sockPath))
		}
	} else {
		// Host responded with an RPC error on doctor method itself
		return c.fail("doctor", rpcErr)
	}

	// Local environment checks (always run so doctor provides complete diagnostics)
	report.Checks = append(report.Checks, collectLocalDoctorChecks(report.Identity)...)

	return c.success("doctor", report, func(w io.Writer) error {
		statusLabel := "离线 (宿主未运行)"
		if report.HostRunning {
			statusLabel = "在线"
		}
		fmt.Fprintf(w, "XDial Doctor 诊断 [宿主: %s | 身份: %s]\n", statusLabel, report.Identity)
		fmt.Fprintf(w, "控制 Socket: %s\n\n", report.SocketPath)
		for _, chk := range report.Checks {
			fmt.Fprintf(w, "  [%-5s] %-18s %s\n", strings.ToUpper(chk.Status), chk.Name, chk.Detail)
			if chk.Hint != "" {
				fmt.Fprintf(w, "          提示: %s\n", chk.Hint)
			}
		}
		if len(report.Host) > 0 {
			fmt.Fprintln(w, "\n宿主诊断详情:")
			var pretty map[string]any
			if json.Unmarshal(report.Host, &pretty) == nil {
				b, _ := json.MarshalIndent(pretty, "  ", "  ")
				fmt.Fprintf(w, "  %s\n", string(b))
			} else {
				fmt.Fprintf(w, "  %s\n", string(report.Host))
			}
		}
		if len(report.Hints) > 0 {
			fmt.Fprintln(w, "\n建议:")
			for _, h := range report.Hints {
				fmt.Fprintf(w, "  * %s\n", h)
			}
		}
		return nil
	})
}

func resolveExpectedLibraryVaultPath(home, identity string) string {
	if customHome := os.Getenv("XDIAL_HOME"); customHome != "" {
		return filepath.Join(customHome, "library.enc")
	}
	fileName := "library.enc"
	if identity == "debug" {
		fileName = "library-debug.enc"
	}
	return filepath.Join(home, ".xdial", "v3", fileName)
}

func collectLocalDoctorChecks(identity string) []doctorCheck {
	var checks []doctorCheck
	checks = append(checks, doctorCheck{
		Name:   "cli_environment",
		Status: "ok",
		Detail: fmt.Sprintf("xdial %s, sing-box %s, %s (%s/%s)", Version, detectSingBoxVersion(), runtime.Version(), runtime.GOOS, runtime.GOARCH),
	})

	home, err := os.UserHomeDir()
	if err != nil {
		checks = append(checks, doctorCheck{
			Name:   "home_directory",
			Status: "warn",
			Detail: fmt.Sprintf("无法解析主目录: %v", err),
		})
		return checks
	}

	libEnc := resolveExpectedLibraryVaultPath(home, identity)
	if info, err := os.Stat(libEnc); err == nil {
		checks = append(checks, doctorCheck{
			Name:   "library_vault",
			Status: "ok",
			Detail: fmt.Sprintf("已找到 v3 加密配置库 (%s, %d bytes)", libEnc, info.Size()),
		})
	} else {
		checks = append(checks, doctorCheck{
			Name:   "library_vault",
			Status: "warn",
			Detail: fmt.Sprintf("未发现 v3 加密配置库 (%s)", libEnc),
			Hint:   "首次启动 XDial App 将自动初始化配置库，或用 `xdial init --output library.json` 生成离线配置",
		})
	}

	legacyEnc := filepath.Join(home, ".xdial", "configuration", "profiles.enc")
	if info, err := os.Stat(legacyEnc); err == nil {
		checks = append(checks, doctorCheck{
			Name:   "legacy_vault",
			Status: "ok",
			Detail: fmt.Sprintf("检测到旧版配置库 (%s, %d bytes)", legacyEnc, info.Size()),
			Hint:   "可执行 `xdial import-legacy --dry-run` 只读预览迁移结果",
		})
	}

	return checks
}

func appendHostDoctorChecks(report *doctorReport, hostData json.RawMessage) {
	if len(hostData) == 0 {
		return
	}
	var host struct {
		Checks []struct {
			Name   string `json:"name"`
			OK     bool   `json:"ok"`
			Detail string `json:"detail"`
		} `json:"checks"`
	}
	if err := json.Unmarshal(hostData, &host); err != nil {
		return
	}
	for _, chk := range host.Checks {
		if chk.OK {
			continue
		}
		hint := hostCheckHint(chk.Name)
		report.Checks = append(report.Checks, doctorCheck{
			Name:   "host." + chk.Name,
			Status: "warn",
			Detail: chk.Detail,
			Hint:   hint,
		})
		if hint != "" {
			report.Hints = appendUniqueHint(report.Hints, hint)
		}
	}
}

func hostCheckHint(name string) string {
	switch name {
	case "tunnel_extension_identity":
		return "请在“系统设置 → 通用 → 登录项与扩展 → 网络扩展”中启用 XDial 系统扩展"
	case "last_error_clear":
		return "请通过 xdial status 或 xdial logs 查看并排查最近一次运行错误"
	case "library_bootstrapped":
		return "宿主配置库尚未完成加载，请稍后重试或查看应用日志"
	case "active_scenario_valid":
		return "当前激活场景不存在，请通过 xdial switch <scenario-id> 切换到有效场景"
	default:
		return ""
	}
}

func appendUniqueHint(hints []string, hint string) []string {
	for _, existing := range hints {
		if existing == hint {
			return hints
		}
	}
	return append(hints, hint)
}

func printRawDataHuman(w io.Writer, cmdName string, raw json.RawMessage) error {
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err == nil {
		b, mErr := json.MarshalIndent(obj, "", "  ")
		if mErr == nil {
			_, wErr := fmt.Fprintf(w, "[%s]\n%s\n", cmdName, string(b))
			return wErr
		}
	}
	_, wErr := fmt.Fprintf(w, "[%s]\n%s\n", cmdName, string(raw))
	return wErr
}
