package main

import (
	"bufio"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// startRawHost answers every control request with reply verbatim (it need not be JSON).
func startRawHost(t *testing.T, reply string) {
	t.Helper()
	sockDir, err := os.MkdirTemp("", "xd-raw-*")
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
	t.Setenv("XDIAL_SOCKET", sockPath)
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				if _, err := bufio.NewReader(c).ReadBytes('\n'); err != nil {
					return
				}
				_, _ = c.Write([]byte(reply))
			}(conn)
		}
	}()
}

// doctor is what people run when the host misbehaves: a garbled reply or a business error from the
// host used to make doctor itself fail. It now reports a running but unresponsive host, keeps the
// local checks and exits 0.
func TestDoctorSurvivesGarbledAndFailedHostReplies(t *testing.T) {
	for _, tc := range []struct {
		name       string
		reply      string
		wantCode   string
		wantDetail string
	}{
		{"garbled", "this is not json\n", "ERR_PROTOCOL_INVALID", "解析宿主 JSON 响应失败"},
		{"business error", `{"ok":false,"error":{"code":"doctor_failed","message":"宿主内部错误","hint":""}}` + "\n", "ERR_REMOTE_ERROR", "宿主错误码 doctor_failed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			startRawHost(t, tc.reply)
			report := runDoctorJSON(t)
			if !report.HostRunning || report.HostResponsive {
				t.Fatalf("expected host_running=true, host_responsive=false, got %+v", report)
			}
			chk := doctorCheckNamed(report, "control_socket")
			if chk == nil || chk.Status != "error" || chk.Code != tc.wantCode || !strings.Contains(chk.Detail, tc.wantDetail) {
				t.Fatalf("expected a control_socket error with code %s, got %+v", tc.wantCode, chk)
			}
			if len(report.Checks) < 2 {
				t.Fatalf("the local checks must still run, got %+v", report.Checks)
			}
			code, human, _ := runCLI(t, "doctor")
			if code != ExitOK || !strings.Contains(human, "在运行但无响应") {
				t.Fatalf("human doctor must succeed and say the host is unresponsive, got code=%d:\n%s", code, human)
			}
		})
	}
}
