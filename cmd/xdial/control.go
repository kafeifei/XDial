package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const (
	// hostProcessingTimeout mirrors the per-request deadline the host enforces in
	// ControlSocketServer.processLineBlocking. CLI deadlines must stay above it, otherwise the CLI
	// gives up first and misreports a busy host as "not running".
	hostProcessingTimeout = 30 * time.Second
	maxControlRespBytes   = 16 << 20 // 16 MiB
	// maxControlReqBytes mirrors ControlSocketServer.maxRequestBytes.
	maxControlReqBytes = 8 << 20 // 8 MiB
)

// controlTimeout is how long the CLI waits for one request/response round trip, whatever the method:
// the host bounds every request by hostProcessingTimeout itself, so all the CLI has to do is outlast
// that. A variable (not a constant) so tests can shorten it.
var controlTimeout = 35 * time.Second

func isTimeoutError(err error) bool {
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}

func formatSeconds(d time.Duration) string {
	return strconv.FormatFloat(d.Seconds(), 'f', -1, 64)
}

// hostTimeoutError reports a host that accepted the connection but did not answer in time.
// It deliberately uses ExitRuntime instead of ExitHostUnavail: the host IS running.
func hostTimeoutError(timeout time.Duration, details map[string]any) *cliError {
	if details == nil {
		details = map[string]any{}
	}
	details["timeout_seconds"] = timeout.Seconds()
	return &cliError{
		ExitCode: ExitRuntime,
		Code:     "ERR_HOST_TIMEOUT",
		Message:  fmt.Sprintf("宿主在 %s 秒内没有响应（宿主在运行但可能卡住）", formatSeconds(timeout)),
		Hint:     "请查看 XDial 应用是否无响应，必要时退出并重新打开应用后重试；`xdial doctor` 可查看本地诊断",
		Details:  details,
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

// hostIdentityFromDoctor reads the install identity ("release" or "debug") a host reports in its
// doctor payload. Hosts that predate the field, or report anything else, yield "".
func hostIdentityFromDoctor(doctorData json.RawMessage) string {
	var host struct {
		Identity string `json:"identity"`
	}
	if err := json.Unmarshal(doctorData, &host); err != nil {
		return ""
	}
	switch host.Identity {
	case "release", "debug":
		return host.Identity
	}
	return ""
}

// queryHostIdentity asks the host behind sockPath which install it is.
func queryHostIdentity(sockPath string) (string, *cliError) {
	data, rpcErr := callControlSocket(sockPath, "doctor", nil)
	if rpcErr != nil {
		return "", rpcErr
	}
	identity := hostIdentityFromDoctor(data)
	if identity == "" {
		return "", &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_PROTOCOL_INVALID",
			Message:  "宿主的 doctor 响应里没有 identity（运行中的 XDial 应用版本过旧）",
		}
	}
	return identity, nil
}

// resolveHostIdentity resolves which host install ("release" or "debug") the CLI is acting on for
// things that differ per install, such as the credentials Keychain item: the explicit --identity,
// else whichever host is detected, else release. A socket given through XDIAL_SOCKET says nothing
// about the install behind it, so its host is asked; when it cannot answer nothing is guessed and
// the caller has to pass --identity.
func resolveHostIdentity(identityFlag string) (string, *cliError) {
	if identityFlag != "" {
		return identityFlag, nil
	}
	sockPath, resolvedID, isEnvOverride, sockErr := resolveControlSocket("")
	if sockErr != nil {
		return "", sockErr
	}
	if !isEnvOverride {
		return resolvedID, nil
	}
	identity, queryErr := queryHostIdentity(sockPath)
	if queryErr != nil {
		return "", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_IDENTITY_REQUIRED",
			Message:  fmt.Sprintf("XDIAL_SOCKET 指定了自定义控制 socket (%s)，但无法向它的宿主确认安装身份（release / debug）: %s", sockPath, queryErr.Message),
			Hint:     "请显式加 --identity release 或 --identity debug 后重试",
			Details:  map[string]any{"socket_path": sockPath, "cause_code": queryErr.Code},
		}
	}
	return identity, nil
}

func callControlSocket(sockPath string, method string, params map[string]any) (json.RawMessage, *cliError) {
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
	if len(reqBytes) >= maxControlReqBytes {
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_REQUEST_TOO_LARGE",
			Message:  fmt.Sprintf("控制请求 %d 字节，超过宿主单次请求上限 %d MiB", len(reqBytes), maxControlReqBytes>>20),
			Hint:     "请精简配置库（例如把超大的内联规则集改为远程规则集）后重试",
		}
	}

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

	timeout := controlTimeout
	_ = conn.SetDeadline(time.Now().Add(timeout))

	if _, wErr := conn.Write(reqBytes); wErr != nil {
		if isTimeoutError(wErr) {
			return nil, hostTimeoutError(timeout, nil)
		}
		// The connection was accepted, so a host is there: this is not "host not running".
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_SOCKET_WRITE",
			Message:  fmt.Sprintf("向宿主发送请求失败: %v", wErr),
			Hint:     "宿主接受了连接但在收到请求前断开（可能正在退出或重启），请稍后重试",
		}
	}

	return parseControlResponse(conn, timeout)
}

func parseControlResponse(r io.Reader, timeout time.Duration) (json.RawMessage, *cliError) {
	reader := bufio.NewReader(io.LimitReader(r, maxControlRespBytes+1))
	line, rErr := reader.ReadBytes('\n')
	if len(line) > maxControlRespBytes {
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_SOCKET_READ",
			Message:  "控制端响应超过 16 MiB 上限",
			Hint:     "请减少单次查询返回量（例如使用 logs --limit 限制条数）",
		}
	}
	if rErr != nil && (rErr != io.EOF || len(line) == 0) {
		if isTimeoutError(rErr) {
			return nil, hostTimeoutError(timeout, nil)
		}
		return nil, &cliError{
			ExitCode: ExitRuntime,
			Code:     "ERR_SOCKET_READ",
			Message:  fmt.Sprintf("读取宿主响应失败: %v", rErr),
			Hint:     "宿主在返回响应前关闭了连接（可能正在退出或重启），请稍后重试",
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
		return nil, remoteCLIError(resp.Error)
	}

	if len(resp.Data) == 0 {
		return json.RawMessage(`{}`), nil
	}
	return resp.Data, nil
}

// remoteCLIError wraps a failure reported by the host. Every host business error surfaces as
// ERR_REMOTE_ERROR so callers can rely on the code set declared in `xdial schema`; the host's own
// code (select_failed, scenario_not_found, ...) is preserved in details.remote_code.
func remoteCLIError(remote *errorBody) *cliError {
	out := &cliError{
		ExitCode: ExitRuntime,
		Code:     "ERR_REMOTE_ERROR",
		Message:  "宿主返回操作失败",
	}
	if remote == nil {
		return out
	}
	details := map[string]any{"remote_code": remote.Code}
	if remote.Details != nil {
		details["remote_details"] = remote.Details
	}
	// The host's own watchdog fired: it is running but its main thread did not finish in time.
	if remote.Code == "request_timeout" {
		if remote.Message != "" {
			details["remote_message"] = remote.Message
		}
		timeoutErr := hostTimeoutError(hostProcessingTimeout, details)
		if remote.Hint != "" {
			timeoutErr.Hint = remote.Hint + "；" + timeoutErr.Hint
		}
		return timeoutErr
	}
	if remote.Message != "" {
		out.Message = remote.Message
	}
	out.Hint = remote.Hint
	if remote.Code == "unknown_method" {
		out.Hint = "运行中的 XDial 应用版本不支持该命令，请更新应用后重试"
	}
	if remote.Code == "library_not_loaded" && out.Hint == "" {
		out.Hint = libraryNotLoadedHint
	}
	out.Details = details
	return out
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

func (c *execContext) handleReload(args []string) int {
	fs := flag.NewFlagSet("reload", flag.ContinueOnError)
	pos, cliErr := parseCommandArgs(fs, args)
	if cliErr != nil {
		return c.fail("reload", cliErr)
	}
	if len(pos) > 0 {
		return c.fail("reload", &cliError{
			ExitCode: ExitInvalidArg,
			Code:     "ERR_INVALID_ARGS",
			Message:  fmt.Sprintf("reload 不接受多余参数: %v", pos),
			Hint:     "用法: xdial reload [--json]",
		})
	}
	return c.invokeControl("reload", "reload", nil)
}

// Outcomes of asking a running host to reload its library and credentials.
const (
	hostReloadDone       = "reloaded"
	hostReloadNotRunning = "host_not_running"
	hostReloadFailed     = "failed"
)

// hostReloadFn is a variable so tests never talk to a real host.
var hostReloadFn = requestHostReload

// requestHostReload asks the host of the given identity to re-read library.enc and the keychain.
// A host that is not running is a normal outcome, not an error.
//
// verifyIdentity is set when identity was given explicitly (--identity) rather than reported by the
// host. XDIAL_SOCKET names a socket, not an install, so the host behind it is then asked which
// install it is first: reloading another install's host would be reported as done while the host
// that holds the synced credentials in memory keeps the old ones and writes them back on its next
// save.
func requestHostReload(identity string, verifyIdentity bool) (state string, detail string) {
	sockPath, _, isEnvOverride, sockErr := resolveControlSocket(identity)
	if sockErr != nil {
		return hostReloadFailed, sockErr.Message
	}
	if isEnvOverride && verifyIdentity && identity != "" {
		hostIdentity, queryErr := queryHostIdentity(sockPath)
		switch {
		case queryErr != nil && queryErr.Code == "ERR_HOST_UNAVAILABLE":
			return hostReloadNotRunning, ""
		case queryErr != nil:
			return hostReloadFailed, fmt.Sprintf("无法确认 XDIAL_SOCKET (%s) 背后的宿主是 release 还是 debug（%s），没有发送重载；请取消 XDIAL_SOCKET 后执行 `xdial --identity %s reload`", sockPath, queryErr.Message, identity)
		case hostIdentity != identity:
			return hostReloadFailed, fmt.Sprintf("XDIAL_SOCKET (%s) 背后是 %s 宿主，而凭据同步到的是 %s 的钥匙串项，没有向它发送重载；请取消 XDIAL_SOCKET 后执行 `xdial --identity %s reload`", sockPath, hostIdentity, identity, identity)
		}
	}
	if _, rpcErr := callControlSocket(sockPath, "reload", nil); rpcErr != nil {
		if rpcErr.Code == "ERR_HOST_UNAVAILABLE" {
			return hostReloadNotRunning, ""
		}
		return hostReloadFailed, rpcErr.Message
	}
	return hostReloadDone, ""
}

type doctorCheck struct {
	Name   string `json:"name"`
	Status string `json:"status"` // "ok", "warn", "error"
	Detail string `json:"detail"`
	Hint   string `json:"hint,omitempty"`
	// Code is the CLI error code behind a failed control_socket check (ERR_HOST_TIMEOUT, ...).
	Code string `json:"code,omitempty"`
}

type doctorReport struct {
	// HostRunning is false only when the control socket could not be connected to at all.
	HostRunning bool `json:"host_running"`
	// HostResponsive is false when the host accepted the connection but gave no usable answer
	// (it timed out, or the connection broke before the response arrived).
	HostResponsive bool   `json:"host_responsive"`
	Identity       string `json:"identity"`
	SocketPath     string `json:"socket_path"`
	// LibraryLoaded is false when the host reports that its library is not loaded, with the reason
	// in LibraryError. It is omitted when the host did not answer or says the library is loaded.
	LibraryLoaded *bool           `json:"library_loaded,omitempty"`
	LibraryError  string          `json:"library_error,omitempty"`
	Checks        []doctorCheck   `json:"checks"`
	Host          json.RawMessage `json:"host,omitempty"`
	Hints         []string        `json:"hints,omitempty"`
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
		report.HostResponsive = true
		report.Host = data
		// A socket given through XDIAL_SOCKET does not say which install is behind it; the host does.
		if isEnvOverride && c.Global.Identity == "" {
			if hostIdentity := hostIdentityFromDoctor(data); hostIdentity != "" {
				report.Identity = hostIdentity
			}
		}
		report.Checks = append(report.Checks, doctorCheck{
			Name:   "control_socket",
			Status: "ok",
			Detail: fmt.Sprintf("宿主控制服务在线 (%s)", sockPath),
		})
		appendHostDoctorChecks(&report, data)
	} else if rpcErr.Code == "ERR_SOCKET_WRITE" || rpcErr.Code == "ERR_SOCKET_READ" {
		// The connection was accepted and then broke: a host is there, it just did not answer.
		report.HostRunning = true
		report.HostResponsive = false
		report.Checks = append(report.Checks, doctorCheck{
			Name:   "control_socket",
			Status: "error",
			Detail: fmt.Sprintf("宿主控制服务已连接但通信中断 (%s): %s", sockPath, rpcErr.Message),
			Hint:   "宿主在运行但没有答复（可能正在退出或重启）：请稍后再执行 `xdial doctor`，持续出现时退出并重新打开 XDial 应用",
			Code:   rpcErr.Code,
		})
		report.Hints = append(report.Hints,
			"宿主进程在运行但没有答复：可能正在退出或重启，请稍后重试；持续出现时退出并重新打开 XDial 应用。",
		)
		if isEnvOverride {
			report.Hints = append(report.Hints, fmt.Sprintf("当前通过 XDIAL_SOCKET=%s 指定了自定义 socket 路径。", sockPath))
		}
	} else if rpcErr.Code == "ERR_HOST_TIMEOUT" {
		// Connected but no answer: the host process is alive, so do not report it as "not running".
		report.HostRunning = true
		report.HostResponsive = false
		report.Checks = append(report.Checks, doctorCheck{
			Name:   "control_socket",
			Status: "error",
			Detail: fmt.Sprintf("宿主控制服务已连接但没有响应 (%s): %s", sockPath, rpcErr.Message),
			Hint:   "宿主在运行但可能卡住：请查看 XDial 应用是否无响应，必要时退出并重新打开应用后再执行 `xdial doctor`",
			Code:   rpcErr.Code,
		})
		report.Hints = append(report.Hints,
			"宿主进程在运行但没有响应：请查看 XDial 应用是否卡住，必要时退出并重新打开应用。",
		)
		if isEnvOverride {
			report.Hints = append(report.Hints, fmt.Sprintf("当前通过 XDIAL_SOCKET=%s 指定了自定义 socket 路径。", sockPath))
		}
	} else if rpcErr.Code == "ERR_HOST_UNAVAILABLE" {
		// Only a connection that could not be made at all means nothing is listening.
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
		// The host answered, but not with a usable doctor report: a garbled reply
		// (ERR_PROTOCOL_INVALID) or a business error (ERR_REMOTE_ERROR, e.g. an older or broken
		// host). A host is there and did not answer the question, so report it as running but not
		// responsive and still collect the local checks; doctor is the command people run exactly
		// when something like this happens.
		report.HostRunning = true
		report.HostResponsive = false
		detail := fmt.Sprintf("宿主控制服务已连接，但没有给出可用的诊断答复 (%s): %s", sockPath, rpcErr.Message)
		if details, ok := rpcErr.Details.(map[string]any); ok {
			if remoteCode, ok := details["remote_code"].(string); ok && remoteCode != "" {
				detail += fmt.Sprintf("（宿主错误码 %s）", remoteCode)
			}
		}
		report.Checks = append(report.Checks, doctorCheck{
			Name:   "control_socket",
			Status: "error",
			Detail: detail,
			Hint:   "宿主在运行但答复无法使用：确认运行中的 XDial 应用与命令行版本一致，必要时退出并重新打开应用后再执行 `xdial doctor`",
			Code:   rpcErr.Code,
		})
		report.Hints = append(report.Hints,
			"宿主进程在运行但没有给出可用答复：可能是应用版本与命令行不一致，或宿主内部出错；退出并重新打开 XDial 应用后重试。",
		)
		if isEnvOverride {
			report.Hints = append(report.Hints, fmt.Sprintf("当前通过 XDIAL_SOCKET=%s 指定了自定义 socket 路径。", sockPath))
		}
	}

	// Local environment checks (always run so doctor provides complete diagnostics)
	report.Checks = append(report.Checks, collectLocalDoctorChecks(report.Identity)...)

	return c.success("doctor", report, func(w io.Writer) error {
		statusLabel := "离线 (宿主未运行)"
		if report.HostRunning && report.HostResponsive {
			statusLabel = "在线"
		} else if report.HostRunning {
			statusLabel = "在运行但无响应"
		}
		if report.LibraryLoaded != nil && !*report.LibraryLoaded {
			fmt.Fprintf(w, "!! %s\n   %s\n\n", libraryNotLoadedHeadline(report.LibraryError), libraryNotLoadedHint)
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

// resolveLegacyVaultPath mirrors BuildIdentity.legacyProfilesPath: the host looks for the legacy
// vault under XDIAL_HOME when that override is set, so the CLI must look in the same place.
func resolveLegacyVaultPath(home string) string {
	if customHome := os.Getenv("XDIAL_HOME"); customHome != "" {
		return filepath.Join(customHome, "configuration", "profiles.enc")
	}
	return filepath.Join(home, ".xdial", "configuration", "profiles.enc")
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
	if identity != "release" && identity != "debug" && os.Getenv("XDIAL_HOME") == "" {
		// Which file to look at depends on the install, and a custom socket does not reveal it.
		checks = append(checks, doctorCheck{
			Name:   "library_vault",
			Status: "warn",
			Detail: "通过 XDIAL_SOCKET 指定了自定义控制 socket，且未能向宿主确认安装身份，无法判断该检查哪一份加密配置库",
			Hint:   "请加 --identity release 或 --identity debug 后重新执行 `xdial doctor`",
		})
	} else if info, err := os.Stat(libEnc); err == nil {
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

	legacyEnc := resolveLegacyVaultPath(home)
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
		check := doctorCheck{
			Name:   "host." + chk.Name,
			Status: "warn",
			Detail: chk.Detail,
			Hint:   hint,
		}
		if chk.Name == hostCheckLibraryLoaded {
			// Without its library the host refuses everything but status / doctor / logs / reload /
			// disconnect, so this is the finding that explains all the others.
			check.Status = "error"
			check.Detail = libraryNotLoadedHeadline(chk.Detail)
			report.LibraryLoaded = boolPtr(false)
			report.LibraryError = chk.Detail
		}
		report.Checks = append(report.Checks, check)
		if hint != "" {
			report.Hints = appendUniqueHint(report.Hints, hint)
		}
	}
}

// hostCheckLibraryLoaded is the host doctor check that reports whether the library is loaded.
const hostCheckLibraryLoaded = "library_bootstrapped"

// libraryNotLoadedHint is what to do about a host that has not loaded its library.
const libraryNotLoadedHint = "执行 `xdial reload` 让宿主重新加载，或在 XDial 应用里按提示恢复配置库"

func libraryNotLoadedHeadline(reason string) string {
	reason = strings.TrimSpace(reason)
	if reason == "" {
		reason = "宿主没有给出原因"
	}
	return "配置库未加载：" + reason
}

func boolPtr(v bool) *bool {
	return &v
}

func hostCheckHint(name string) string {
	switch name {
	case "tunnel_extension_identity":
		return "请在“系统设置 → 通用 → 登录项与扩展 → 网络扩展”中启用 XDial 系统扩展"
	case "last_error_clear":
		return "请通过 xdial status 或 xdial logs 查看并排查最近一次运行错误"
	case hostCheckLibraryLoaded:
		return libraryNotLoadedHint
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

// statusSummaryLines renders the headline of a status-shaped payload (status, connect, disconnect,
// switch and reload all return one). It spells out the two scenario IDs because they mean different
// things: active_scenario_id is what the user SELECTED, applied_scenario_id is what the tunnel RUNS.
// Returns nil when the payload is not status-shaped.
func statusSummaryLines(raw json.RawMessage) []string {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil {
		return nil
	}
	var st struct {
		Phase      *string `json:"phase"`
		ActiveID   *string `json:"active_scenario_id"`
		ActiveName string  `json:"active_scenario_name"`
		AppliedID  *string `json:"applied_scenario_id"`
		Pending    bool    `json:"has_pending_changes"`
		// Hosts that predate library_loaded do not send it; they count as loaded.
		LibraryLoaded *bool   `json:"library_loaded"`
		LibraryError  *string `json:"library_error"`
	}
	if err := json.Unmarshal(raw, &st); err != nil || st.Phase == nil || st.ActiveID == nil {
		return nil
	}

	// While the library is not loaded the scenarios and groups below describe a placeholder, so this
	// has to be the first thing the reader sees.
	var lines []string
	if st.LibraryLoaded != nil && !*st.LibraryLoaded {
		reason := ""
		if st.LibraryError != nil {
			reason = *st.LibraryError
		}
		lines = append(lines,
			"!! "+libraryNotLoadedHeadline(reason),
			"   "+libraryNotLoadedHint+"；在此之前下面的场景与线路组只是占位内容，不是你的配置",
		)
	}

	selected := *st.ActiveID
	if st.ActiveName != "" {
		selected = fmt.Sprintf("%s（%s）", *st.ActiveID, st.ActiveName)
	}
	applied := "无（隧道未连接）"
	if _, reported := fields["applied_scenario_id"]; !reported {
		applied = "未知（运行中的 XDial 应用版本未提供该字段）"
	} else if st.AppliedID != nil && *st.AppliedID != "" {
		applied = *st.AppliedID
	}

	lines = append(lines,
		fmt.Sprintf("连接状态: %s", *st.Phase),
		fmt.Sprintf("选中场景 (active_scenario_id): %s", selected),
		fmt.Sprintf("已生效场景 (applied_scenario_id): %s", applied),
	)
	if st.Pending {
		lines = append(lines, "注意: 选中的场景或配置尚未生效，隧道仍在运行旧配置；执行 `xdial connect` 应用")
	}
	return lines
}

func printRawDataHuman(w io.Writer, cmdName string, raw json.RawMessage) error {
	if summary := statusSummaryLines(raw); len(summary) > 0 {
		for _, line := range summary {
			if _, err := fmt.Fprintln(w, line); err != nil {
				return err
			}
		}
		if _, err := fmt.Fprintln(w); err != nil {
			return err
		}
	}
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
