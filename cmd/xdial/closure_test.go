package main

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// startHangupHost listens on a temp Unix socket and closes every connection as soon as it is
// accepted: a host that is there but breaks off before answering.
func startHangupHost(t *testing.T) string {
	t.Helper()
	sockDir, err := os.MkdirTemp("", "xd-hu-*")
	if err != nil {
		t.Fatal(err)
	}
	sockPath := filepath.Join(sockDir, "control.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix failed: %v", err)
	}
	t.Cleanup(func() {
		_ = ln.Close()
		_ = os.RemoveAll(sockDir)
	})
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			_ = conn.Close()
		}
	}()
	t.Setenv("XDIAL_SOCKET", sockPath)
	return sockPath
}

func doctorCheckNamed(report doctorReport, name string) *doctorCheck {
	for i := range report.Checks {
		if report.Checks[i].Name == name {
			return &report.Checks[i]
		}
	}
	return nil
}

func runDoctorJSON(t *testing.T, args ...string) doctorReport {
	t.Helper()
	code, out, _ := runCLI(t, append(args, "doctor", "--json")...)
	if code != ExitOK {
		t.Fatalf("doctor failed: code=%d out=%s", code, out)
	}
	var report doctorReport
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &report); err != nil {
		t.Fatal(err)
	}
	return report
}

// A connection that was accepted and then broke belongs to a host that is running. Only a socket
// that cannot be connected to at all means "not running" (and exit code 4).
func TestBrokenConnectionIsNotReportedAsHostNotRunning(t *testing.T) {
	startHangupHost(t)

	code, out, _ := runCLI(t, "status", "--json")
	env := mustDecodeEnvelope(t, out)
	if env.Error == nil || (env.Error.Code != "ERR_SOCKET_READ" && env.Error.Code != "ERR_SOCKET_WRITE") {
		t.Fatalf("expected ERR_SOCKET_READ/WRITE for a connection that broke, got %+v", env.Error)
	}
	if code != ExitRuntime {
		t.Fatalf("a broken connection must not use the host-not-running exit code, got %d", code)
	}

	report := runDoctorJSON(t)
	if !report.HostRunning || report.HostResponsive {
		t.Fatalf("expected host_running=true, host_responsive=false, got %+v", report)
	}
	chk := doctorCheckNamed(report, "control_socket")
	if chk == nil || chk.Status != "error" || !strings.Contains(chk.Detail, "通信中断") {
		t.Fatalf("expected a control_socket error check about the broken connection, got %+v", report.Checks)
	}
	if _, human, _ := runCLI(t, "doctor"); !strings.Contains(human, "在运行但无响应") || strings.Contains(human, "宿主未运行") {
		t.Fatalf("doctor must not call a host that broke the connection 'not running', got:\n%s", human)
	}
	// The keychain sync must not read it as "nothing to reload" either.
	if state, _ := requestHostReload("", false); state != hostReloadFailed {
		t.Fatalf("a broken connection is a failed reload, not %q", state)
	}

	t.Setenv("XDIAL_SOCKET", filepath.Join(t.TempDir(), "absent.sock"))
	code, out, _ = runCLI(t, "status", "--json")
	if code != ExitHostUnavail || mustDecodeEnvelope(t, out).Error.Code != "ERR_HOST_UNAVAILABLE" {
		t.Fatalf("a missing host must stay ERR_HOST_UNAVAILABLE / exit 4, got code=%d out=%s", code, out)
	}
	report = runDoctorJSON(t)
	if report.HostRunning || report.HostResponsive {
		t.Fatalf("expected host_running=false for a missing host, got %+v", report)
	}
	if chk := doctorCheckNamed(report, "control_socket"); chk == nil || chk.Status != "warn" {
		t.Fatalf("expected a control_socket warning for a missing host, got %+v", report.Checks)
	}
	if state, _ := requestHostReload("", false); state != hostReloadNotRunning {
		t.Fatalf("a missing host is %q, got %q", hostReloadNotRunning, state)
	}

	// The self-description agrees: exit code 4 is ERR_HOST_UNAVAILABLE only.
	for _, exit := range buildSchemaDoc().ExitCodes {
		mentionsSocketErrors := strings.Contains(exit.Meaning, "ERR_SOCKET_READ") && strings.Contains(exit.Meaning, "ERR_SOCKET_WRITE")
		if exit.Code == ExitHostUnavail && (mentionsSocketErrors || !strings.Contains(exit.Meaning, "ERR_HOST_UNAVAILABLE")) {
			t.Errorf("exit code %d must be documented as ERR_HOST_UNAVAILABLE only, got %q", exit.Code, exit.Meaning)
		}
		if exit.Code == ExitRuntime && !mentionsSocketErrors {
			t.Errorf("exit code %d must document ERR_SOCKET_READ / ERR_SOCKET_WRITE, got %q", exit.Code, exit.Meaning)
		}
	}
}

// import-legacy writes its files first and touches the Keychain last; whichever step fails, the
// envelope says what the earlier steps already did.
func TestImportLegacyTouchesTheKeychainLastAndReportsPartialProgress(t *testing.T) {
	tmp := t.TempDir()
	vaultPath := filepath.Join(tmp, "profiles.enc")
	keyHex := sealLegacyVault(t, vaultPath, "pw-order")
	libOut := filepath.Join(tmp, "out", "library.json")
	credsOut := filepath.Join(tmp, "out", "creds.json")

	exists := func(path string) bool {
		_, err := os.Stat(path)
		return err == nil
	}

	var syncCalls, reloads int
	var filesPresentAtSync bool
	var syncErr *cliError
	origSync := keychainSyncFn
	keychainSyncFn = func(service, account string, incoming model.Credentials) *cliError {
		syncCalls++
		filesPresentAtSync = exists(libOut) && exists(credsOut)
		return syncErr
	}
	t.Cleanup(func() { keychainSyncFn = origSync })
	origReload := hostReloadFn
	hostReloadFn = func(string, bool) (string, string) {
		reloads++
		return hostReloadNotRunning, ""
	}
	t.Cleanup(func() { hostReloadFn = origReload })

	run := func(args ...string) (int, string, string) {
		t.Helper()
		code, out, errOut := runCLI(t, append([]string{"--identity", "release", "import-legacy", "--vault", vaultPath, "--key-hex", keyHex}, args...)...)
		if strings.Contains(out+errOut, "pw-order") {
			t.Fatal("import-legacy leaked a secret")
		}
		return code, out, errOut
	}

	// 1. The Keychain step fails: both files are already there, and the envelope says so.
	syncErr = &cliError{ExitCode: ExitRuntime, Code: "ERR_KEYCHAIN_SYNC", Message: "同步凭据至钥匙串失败", Hint: "确认当前用户登录钥匙串已解锁"}
	code, out, _ := run("--output", libOut, "--credentials-out", credsOut, "--sync-keychain", "--json")
	env := mustDecodeEnvelope(t, out)
	if code != ExitRuntime || env.Error == nil || env.Error.Code != "ERR_KEYCHAIN_SYNC" {
		t.Fatalf("expected ERR_KEYCHAIN_SYNC, got code=%d err=%+v", code, env.Error)
	}
	if syncCalls != 1 || !filesPresentAtSync {
		t.Fatalf("the Keychain must be the last step, after both files are written (calls=%d, files present=%v)", syncCalls, filesPresentAtSync)
	}
	details := errorDetails(t, env)
	if details["written_library"] != libOut || details["written_creds"] != credsOut || details["synced_keychain"] != "" {
		t.Fatalf("the failure envelope must report the completed steps, got %v", details)
	}
	if !strings.Contains(env.Error.Hint, "不会回滚") || !strings.Contains(env.Error.Hint, libOut) || !strings.Contains(env.Error.Hint, "确认当前用户登录钥匙串已解锁") {
		t.Fatalf("the hint must name what is already written and keep the step's own hint, got %q", env.Error.Hint)
	}
	if !exists(libOut) || !exists(credsOut) {
		t.Fatal("the files written before the failing step must stay in place")
	}
	if reloads != 0 {
		t.Fatal("a host must not be told to reload after a sync that failed")
	}
	if _, _, errOut := run("--output", libOut, "--credentials-out", credsOut, "--sync-keychain"); !strings.Contains(errOut, "已写入配置库 "+libOut) {
		t.Fatalf("the plain-text failure must also say what is already written, got:\n%s", errOut)
	}

	// 2. A file cannot be written: the Keychain is never touched, and the file that did land is reported.
	blocker := filepath.Join(tmp, "blocker")
	if err := os.WriteFile(blocker, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	credsOut2 := filepath.Join(tmp, "out2", "creds.json")
	syncCalls, syncErr = 0, nil
	code, out, _ = run("--output", filepath.Join(blocker, "library.json"), "--credentials-out", credsOut2, "--sync-keychain", "--json")
	env = mustDecodeEnvelope(t, out)
	if code != ExitRuntime || env.Error == nil || env.Error.Code != "ERR_IO" {
		t.Fatalf("expected ERR_IO for an unwritable --output, got code=%d err=%+v", code, env.Error)
	}
	if syncCalls != 0 || reloads != 0 {
		t.Fatalf("the Keychain must not be touched once a file write has failed (sync calls=%d, reloads=%d)", syncCalls, reloads)
	}
	details = errorDetails(t, env)
	if details["written_creds"] != credsOut2 || details["written_library"] != "" || details["synced_keychain"] != "" {
		t.Fatalf("the failure envelope must report exactly the completed steps, got %v", details)
	}

	// 3. Everything works: the success envelope carries all three.
	code, out, _ = run("--output", libOut, "--credentials-out", credsOut, "--sync-keychain", "--json")
	if code != ExitOK {
		t.Fatalf("import-legacy failed: code=%d out=%s", code, out)
	}
	var data struct {
		WrittenLibrary string `json:"written_library"`
		WrittenCreds   string `json:"written_creds"`
		SyncedKeychain string `json:"synced_keychain"`
		HostReload     string `json:"host_reload"`
	}
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil {
		t.Fatal(err)
	}
	if data.WrittenLibrary != libOut || data.WrittenCreds != credsOut || data.SyncedKeychain == "" || data.HostReload != hostReloadNotRunning {
		t.Fatalf("unexpected success payload %+v", data)
	}
	if syncCalls != 1 || reloads != 1 {
		t.Fatalf("expected one sync and one reload, got %d / %d", syncCalls, reloads)
	}
}

// XDIAL_SOCKET names a socket, not an install. Which Keychain item to write is asked of the host
// behind that socket, and never guessed when it cannot say.
func TestSyncKeychainNeverGuessesTheIdentityBehindACustomSocket(t *testing.T) {
	tmp := t.TempDir()
	vaultPath := filepath.Join(tmp, "profiles.enc")
	keyHex := sealLegacyVault(t, vaultPath, "pw-identity")
	libOut := filepath.Join(tmp, "library.json")

	var accounts []string
	origSync := keychainSyncFn
	keychainSyncFn = func(service, account string, incoming model.Credentials) *cliError {
		accounts = append(accounts, account)
		return nil
	}
	t.Cleanup(func() { keychainSyncFn = origSync })

	run := func(args ...string) (int, parsedEnvelope) {
		t.Helper()
		code, out, _ := runCLI(t, append(args, "import-legacy", "--vault", vaultPath, "--key-hex", keyHex, "--output", libOut, "--sync-keychain", "--json")...)
		return code, mustDecodeEnvelope(t, out)
	}
	expectIdentityRequired := func(why string, code int, env parsedEnvelope) {
		t.Helper()
		if code != ExitInvalidArg || env.Error == nil || env.Error.Code != "ERR_IDENTITY_REQUIRED" || !strings.Contains(env.Error.Hint, "--identity") {
			t.Fatalf("%s: expected ERR_IDENTITY_REQUIRED asking for --identity, got code=%d err=%+v", why, code, env.Error)
		}
		if len(accounts) != 0 {
			t.Fatalf("%s: no Keychain item may be written, got %v", why, accounts)
		}
		if _, err := os.Stat(libOut); err == nil {
			t.Fatalf("%s: nothing may be written before the identity is known", why)
		}
	}

	// No host behind the socket (TestMain points XDIAL_SOCKET nowhere): nothing is guessed.
	code, env := run()
	expectIdentityRequired("no host", code, env)

	// A host that says which install it is decides the Keychain item.
	var hostIdentity atomic.Value
	hostIdentity.Store("debug")
	host := startFakeHost(t, func(req controlRequest) map[string]any {
		if req.Method == "doctor" {
			data := map[string]any{"phase": "disconnected", "checks": []any{}}
			if id := hostIdentity.Load().(string); id != "" {
				data["identity"] = id
			}
			return okResponse(data)
		}
		return okResponse(map[string]any{"phase": "disconnected", "active_scenario_id": "default"})
	})
	if code, env = run(); code != ExitOK {
		t.Fatalf("import-legacy failed: code=%d err=%+v", code, env.Error)
	}
	if !slices.Equal(accounts, []string{"credentials-v3-debug"}) {
		t.Fatalf("a debug host must get the debug Keychain item, got %v", accounts)
	}
	if got := host.methods(); !slices.Equal(got, []string{"doctor", "reload"}) {
		t.Fatalf("expected the host to be asked for its identity and then to reload, got %v", got)
	}
	if report := runDoctorJSON(t); report.Identity != "debug" {
		t.Fatalf("doctor must report the identity the host gave, got %q", report.Identity)
	}

	hostIdentity.Store("release")
	accounts = nil
	if code, env = run(); code != ExitOK || !slices.Equal(accounts, []string{"credentials-v3"}) {
		t.Fatalf("a release host must get the release Keychain item, got code=%d accounts=%v", code, accounts)
	}

	// An explicit --identity decides the Keychain item as given. The host behind the socket is still
	// asked which install it is before it is told to reload: this one is release, so the debug
	// credentials just synced are not its business and no reload is sent.
	accounts = nil
	before := len(host.recorded())
	code, env = run("--identity", "debug")
	if code != ExitOK || !slices.Equal(accounts, []string{"credentials-v3-debug"}) {
		t.Fatalf("--identity debug must be used as given, got code=%d accounts=%v", code, accounts)
	}
	if got := host.methods()[before:]; !slices.Equal(got, []string{"doctor"}) {
		t.Fatalf("a host of another install must be asked but not reloaded, got %v", got)
	}
	var payload struct {
		HostReload       string `json:"host_reload"`
		HostReloadDetail string `json:"host_reload_detail"`
	}
	if err := json.Unmarshal(env.Data, &payload); err != nil {
		t.Fatal(err)
	}
	if payload.HostReload != hostReloadFailed || !strings.Contains(payload.HostReloadDetail, "背后是 release 宿主") || !strings.Contains(payload.HostReloadDetail, "xdial --identity debug reload") {
		t.Fatalf("a mismatched host must be reported as a failed reload with the reason, got %+v", payload)
	}

	// The same install: asked, then reloaded.
	before = len(host.recorded())
	if code, env = run("--identity", "release"); code != ExitOK {
		t.Fatalf("import-legacy --identity release failed: %+v", env.Error)
	}
	if got := host.methods()[before:]; !slices.Equal(got, []string{"doctor", "reload"}) {
		t.Fatalf("a matching host must be asked and then reloaded, got %v", got)
	}

	// A host too old to report its identity cannot answer the question either.
	hostIdentity.Store("")
	accounts = nil
	if err := os.Remove(libOut); err != nil {
		t.Fatal(err)
	}
	code, env = run()
	expectIdentityRequired("host without identity", code, env)
	report := runDoctorJSON(t)
	if report.Identity != "custom" {
		t.Fatalf("doctor must not invent an identity, got %q", report.Identity)
	}
	if chk := doctorCheckNamed(report, "library_vault"); chk == nil || chk.Status != "warn" || !strings.Contains(chk.Hint, "--identity") {
		t.Fatalf("doctor must say it cannot pick a library file without an identity, got %+v", chk)
	}

	// With --identity the sync goes ahead, but a host that cannot say which install it is is not
	// reloaded on a guess.
	before = len(host.recorded())
	code, env = run("--identity", "release")
	if code != ExitOK {
		t.Fatalf("import-legacy --identity release failed: %+v", env.Error)
	}
	if got := host.methods()[before:]; !slices.Equal(got, []string{"doctor"}) {
		t.Fatalf("a host without an identity must not be reloaded, got %v", got)
	}
	payload.HostReload, payload.HostReloadDetail = "", ""
	if err := json.Unmarshal(env.Data, &payload); err != nil {
		t.Fatal(err)
	}
	if payload.HostReload != hostReloadFailed || !strings.Contains(payload.HostReloadDetail, "无法确认") {
		t.Fatalf("expected a failed reload explaining the unknown identity, got %+v", payload)
	}
}

// A host that has not loaded its library says so in status; every summary and doctor put that first.
func TestLibraryNotLoadedIsTheFirstThingReported(t *testing.T) {
	const reason = "配置库解密失败：钥匙串里的密钥不匹配"
	var loaded atomic.Value // nil = an older host that does not send the fields
	loaded.Store("failed")
	statusData := func() map[string]any {
		data := map[string]any{
			"phase": "disconnected", "active_scenario_id": "default", "active_scenario_name": "默认",
			"applied_scenario_id": nil, "has_pending_changes": false,
		}
		switch loaded.Load().(string) {
		case "failed":
			data["library_loaded"], data["library_error"] = false, reason
		case "loaded":
			data["library_loaded"], data["library_error"] = true, nil
		}
		return data
	}
	startFakeHost(t, func(req controlRequest) map[string]any {
		state := loaded.Load().(string)
		switch req.Method {
		case "status", "reload", "disconnect":
			return okResponse(statusData())
		case "doctor":
			ok, detail := state != "failed", "配置库已加载"
			if !ok {
				detail = reason
			}
			return okResponse(map[string]any{
				"identity": "release", "phase": "disconnected",
				"checks": []any{map[string]any{"name": "library_bootstrapped", "ok": ok, "detail": detail}},
			})
		}
		if state == "failed" {
			return failResponse("library_not_loaded", "配置库尚未加载，无法执行该操作："+reason, "")
		}
		return okResponse(statusData())
	})

	for _, cmd := range []string{"status", "reload", "disconnect"} {
		code, out, _ := runCLI(t, cmd)
		if code != ExitOK {
			t.Fatalf("%s failed: code=%d out=%s", cmd, code, out)
		}
		first, rest, _ := strings.Cut(out, "\n")
		if first != "!! 配置库未加载："+reason {
			t.Fatalf("%s: the first line must say the library is not loaded and why, got:\n%s", cmd, out)
		}
		if !strings.Contains(rest, "xdial reload") || !strings.Contains(rest, "XDial 应用里") || !strings.Contains(rest, "连接状态: disconnected") {
			t.Fatalf("%s: expected the way out and the usual summary after the headline, got:\n%s", cmd, out)
		}
	}

	// --json passes the two fields through untouched.
	code, out, _ := runCLI(t, "status", "--json")
	var data map[string]any
	if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil || code != ExitOK {
		t.Fatalf("status --json failed: code=%d err=%v", code, err)
	}
	if data["library_loaded"] != false || data["library_error"] != reason {
		t.Fatalf("status --json must pass library_loaded / library_error through, got %v", data)
	}

	// Anything that needs the library is refused by the host; the CLI keeps its code and says what to do.
	code, out, _ = runCLI(t, "connect", "--json")
	env := mustDecodeEnvelope(t, out)
	if code != ExitRuntime || env.Error == nil || env.Error.Code != "ERR_REMOTE_ERROR" ||
		errorDetails(t, env)["remote_code"] != "library_not_loaded" || !strings.Contains(env.Error.Hint, "xdial reload") {
		t.Fatalf("expected library_not_loaded with a way out, got code=%d err=%+v", code, env.Error)
	}

	report := runDoctorJSON(t)
	if report.LibraryLoaded == nil || *report.LibraryLoaded || report.LibraryError != reason {
		t.Fatalf("doctor must report library_loaded=false with the reason, got %+v", report)
	}
	chk := doctorCheckNamed(report, "host.library_bootstrapped")
	if chk == nil || chk.Status != "error" || chk.Detail != "配置库未加载："+reason || !strings.Contains(chk.Hint, "xdial reload") {
		t.Fatalf("expected an error check for the unloaded library, got %+v", chk)
	}
	if _, human, _ := runCLI(t, "doctor"); !strings.HasPrefix(human, "!! 配置库未加载："+reason) {
		t.Fatalf("doctor must lead with the unloaded library, got:\n%s", human)
	}

	// Loaded, and hosts that predate the fields: no headline, nothing in doctor.
	for _, state := range []string{"loaded", "legacy"} {
		loaded.Store(state)
		if _, out, _ := runCLI(t, "status"); strings.Contains(out, "配置库未加载") || !strings.HasPrefix(out, "连接状态: ") {
			t.Fatalf("%s host: status must not claim the library is unloaded, got:\n%s", state, out)
		}
		report := runDoctorJSON(t)
		if report.LibraryLoaded != nil || report.LibraryError != "" || doctorCheckNamed(report, "host.library_bootstrapped") != nil {
			t.Fatalf("%s host: doctor must not report an unloaded library, got %+v", state, report)
		}
	}

	// The self-description documents both fields and the host error code.
	fields := statusDataFields()
	for _, key := range []string{"library_loaded", "library_error"} {
		if fields[key] == "" {
			t.Errorf("status data fields must document %q", key)
		}
	}
	if !strings.Contains(buildSchemaDoc().ControlProtocol.RemoteErrorMapping, "library_not_loaded") {
		t.Error("control_protocol must list the host error code library_not_loaded")
	}
}

// Checking or compiling a library with a Tailscale line must not create that line's state
// directories, and the compiled output keeps the real paths rather than the ones used to check it.
func TestConfigCheckAndCompileLeaveNoTailscaleDirectories(t *testing.T) {
	dir := t.TempDir()
	t.Chdir(dir)
	const lib = `{"schema_version":1,"lines":[{"id":"ts-x","name":"TS","type":"tailscale"}],` +
		`"scenarios":[{"id":"default","name":"默认","final_line_id":"ts-x"}],"settings":{"active_scenario_id":"default"}}`
	if err := os.WriteFile("lib.json", []byte(lib), 0o600); err != nil {
		t.Fatal(err)
	}
	workDir := filepath.Join(dir, "work")
	if err := os.Mkdir(workDir, 0o700); err != nil {
		t.Fatal(err)
	}

	stateDirectory := func(out string) string {
		t.Helper()
		var data struct {
			Config struct {
				Endpoints []struct {
					StateDirectory string `json:"state_directory"`
				} `json:"endpoints"`
			} `json:"sing_box_config"`
		}
		if err := json.Unmarshal(mustDecodeEnvelope(t, out).Data, &data); err != nil {
			t.Fatal(err)
		}
		if len(data.Config.Endpoints) != 1 {
			t.Fatalf("expected one endpoint in the compiled configuration, got %d", len(data.Config.Endpoints))
		}
		return data.Config.Endpoints[0].StateDirectory
	}

	if code, out, _ := runCLI(t, "config", "check", "lib.json", "--json"); code != ExitOK {
		t.Fatalf("config check failed: code=%d out=%s", code, out)
	}
	code, out, _ := runCLI(t, "config", "compile", "lib.json", "--json")
	if code != ExitOK {
		t.Fatalf("config compile failed: code=%d out=%s", code, out)
	}
	if got := stateDirectory(out); got != filepath.Join("tailscale", "ts-x") {
		t.Fatalf("the compiled configuration must keep its own state directory, got %q", got)
	}
	code, out, _ = runCLI(t, "config", "compile", "lib.json", "--working-dir", workDir, "--json")
	if code != ExitOK {
		t.Fatalf("config compile --working-dir failed: code=%d out=%s", code, out)
	}
	if got := stateDirectory(out); got != filepath.Join(workDir, "tailscale", "ts-x") {
		t.Fatalf("the compiled configuration must keep the --working-dir state directory, got %q", got)
	}

	for _, where := range []string{dir, workDir} {
		entries, err := os.ReadDir(where)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			if entry.Name() != "lib.json" && entry.Name() != "work" {
				t.Errorf("config check/compile left %q behind in %s", entry.Name(), where)
			}
		}
	}
}
