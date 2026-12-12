package compiler

import (
	"context"
	"fmt"
	"net/netip"
	"time"

	"github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/json"
	"github.com/sagernet/sing/common/logger"
	"github.com/sagernet/sing/common/x/list"
	"github.com/sagernet/sing/service"
)

func newCheckBaseContext() context.Context {
	baseCtx := include.Context(context.Background())
	return service.ContextWith[adapter.PlatformInterface](baseCtx, &checkPlatformStub{})
}

// ValidateSingBoxOptions decodes rawJSON strictly against sing-box option.Options (rejecting any
// unknown or mistyped fields) without instantiating live cipher/network state.
func ValidateSingBoxOptions(rawJSON []byte) error {
	baseCtx := newCheckBaseContext()
	if _, err := json.UnmarshalExtendedContext[option.Options](baseCtx, rawJSON); err != nil {
		return fmt.Errorf("decode sing-box config: %w", err)
	}
	return nil
}

// CheckSingBoxConfig decodes rawJSON strictly (disallowing unknown fields) and instantiates
// a real sing-box instance via box.New to verify inbounds, outbounds, endpoints, DNS, and routing.
func CheckSingBoxConfig(rawJSON []byte) error {
	baseCtx := include.Context(context.Background())
	baseCtx = service.ContextWith[adapter.PlatformInterface](baseCtx, &checkPlatformStub{})

	options, err := json.UnmarshalExtendedContext[option.Options](baseCtx, rawJSON)
	if err != nil {
		return fmt.Errorf("decode sing-box config: %w", err)
	}
	if err := checkStartTimeConstraints(options); err != nil {
		return fmt.Errorf("validate sing-box instance: %w", err)
	}

	ctx, cancel := context.WithCancel(service.ExtendContext(baseCtx))
	defer cancel()

	instance, err := box.New(box.Options{
		Context: ctx,
		Options: options,
	})
	if err != nil {
		return fmt.Errorf("validate sing-box instance: %w", err)
	}
	// Endpoints such as WireGuard allocate a gVisor netstack (spawning tcp.processor goroutines)
	// inside box.New, but only register their Close hook onto a Scope during StartStateInitialize
	// (which performs zero network I/O). Run StartStateInitialize on endpoints so Close releases them.
	initScope := adapter.NewScope(ctx, instance.LogFactory().Logger())
	if epMgr := instance.Endpoint(); epMgr != nil {
		for _, ep := range epMgr.Endpoints() {
			_ = ep.Start(adapter.StartStateInitialize, initScope)
		}
	}
	_ = initScope.Close()
	return instance.Close()
}

// checkStartTimeConstraints runs before box.New, including during subscription probes.
func checkStartTimeConstraints(options option.Options) error {
	for i, ob := range options.Outbounds {
		// The REALITY client in sing-box 1.14.8 decodes directly into an 8-byte buffer.
		// Bound the encoded length first. Leave hex syntax checks to sing-box.
		if wrapper, ok := ob.Options.(option.OutboundTLSOptionsWrapper); ok {
			tls := wrapper.TakeOutboundTLSOptions()
			if tls != nil && tls.Enabled && tls.Reality != nil && tls.Reality.Enabled && len(tls.Reality.ShortID) > 16 {
				return fmt.Errorf("outbounds[%d]: REALITY Short ID 最多 16 个十六进制字符", i)
			}
		}
		// NewURLTestGroup only checks interval against idle_timeout during Start.
		if ob.Type != C.TypeURLTest {
			continue
		}
		opts, ok := ob.Options.(*option.URLTestOutboundOptions)
		if !ok || opts == nil {
			continue
		}
		interval := time.Duration(opts.Interval)
		// In 1.14.8 URLTestGroup.Touch passes negative intervals straight to
		// time.NewTicker on the first connection. Only zero selects the default.
		if interval < 0 {
			return fmt.Errorf("outbounds[%d]: 测速间隔不能为负数", i)
		}
		if interval == 0 {
			interval = urlTestIntervalDefault
		}
		idle := time.Duration(opts.IdleTimeout)
		if idle == 0 {
			idle = urlTestIdleTimeoutDefault
		}
		if interval > idle {
			return fmt.Errorf("outbound/urltest[%s]: interval must be less or equal than idle_timeout (测速间隔 %s 超过 idle_timeout %s，引擎启动时会拒绝)", ob.Tag, interval, idle)
		}
	}
	return nil
}

type checkPlatformStub struct{}

var _ adapter.PlatformInterface = (*checkPlatformStub)(nil)

func (*checkPlatformStub) Initialize(adapter.NetworkManager) error { return nil }
func (*checkPlatformStub) UsePlatformAutoDetectInterfaceControl() bool {
	return false
}
func (*checkPlatformStub) AutoDetectInterfaceControl(int) error { return nil }
func (*checkPlatformStub) UsePlatformInterface() bool           { return true }
func (*checkPlatformStub) OpenInterface(*tun.Options, option.TunPlatformOptions) (tun.Tun, error) {
	return nil, nil
}
func (*checkPlatformStub) ProcessPlatformOptions(option.TunPlatformOptions) error { return nil }
func (*checkPlatformStub) UsePlatformDefaultInterfaceMonitor() bool               { return true }
func (*checkPlatformStub) CreateDefaultInterfaceMonitor(logger.Logger) tun.DefaultInterfaceMonitor {
	return &checkInterfaceMonitorStub{}
}
func (*checkPlatformStub) UsePlatformNetworkInterfaces() bool { return true }
func (*checkPlatformStub) NetworkInterfaces() ([]adapter.NetworkInterface, error) {
	return nil, nil
}
func (*checkPlatformStub) UnderNetworkExtension() bool              { return false }
func (*checkPlatformStub) NetworkExtensionIncludeAllNetworks() bool { return false }
func (*checkPlatformStub) ClearDNSCache()                           {}
func (*checkPlatformStub) RequestPermissionForWIFIState() error     { return nil }
func (*checkPlatformStub) ReadWIFIState(context.Context) adapter.WIFIState {
	return adapter.WIFIState{}
}
func (*checkPlatformStub) UsePlatformConnectionOwnerFinder() bool { return false }
func (*checkPlatformStub) FindConnectionOwner(*adapter.FindConnectionOwnerRequest) (*adapter.ConnectionOwner, error) {
	return nil, nil
}
func (*checkPlatformStub) UsePlatformWIFIMonitor() bool                 { return false }
func (*checkPlatformStub) UsePlatformNotification() bool                { return false }
func (*checkPlatformStub) SendNotification(*adapter.Notification) error { return nil }
func (*checkPlatformStub) CancelNotification(string, int32) error       { return nil }
func (*checkPlatformStub) MyInterfaceAddress() []netip.Addr             { return nil }
func (*checkPlatformStub) UsePlatformNeighborResolver() bool            { return false }
func (*checkPlatformStub) StartNeighborMonitor(adapter.NeighborUpdateListener) error {
	return nil
}
func (*checkPlatformStub) CloseNeighborMonitor(adapter.NeighborUpdateListener) error {
	return nil
}
func (*checkPlatformStub) UsePlatformShell() bool    { return false }
func (*checkPlatformStub) CheckPlatformShell() error { return nil }
func (*checkPlatformStub) OpenShellSession(*adapter.PlatformUser, string, []string, string, int32, int32) (adapter.ShellSession, error) {
	return nil, nil
}
func (*checkPlatformStub) LookupUser(string) (*adapter.PlatformUser, error) { return nil, nil }
func (*checkPlatformStub) LookupSFTPServer() (string, error)                { return "", nil }
func (*checkPlatformStub) ReadSystemSSHHostKey() ([]byte, error)            { return nil, nil }
func (*checkPlatformStub) TailscaleHostname() string                        { return "xdial-check" }
func (*checkPlatformStub) UsePlatformBridge() bool                          { return false }
func (*checkPlatformStub) CreateBridge(adapter.BridgeOptions) (adapter.BridgeSession, error) {
	return nil, nil
}

type checkInterfaceMonitorStub struct{}

var _ tun.DefaultInterfaceMonitor = (*checkInterfaceMonitorStub)(nil)

func (*checkInterfaceMonitorStub) Start() error                         { return nil }
func (*checkInterfaceMonitorStub) Close() error                         { return nil }
func (*checkInterfaceMonitorStub) DefaultInterface() *control.Interface { return nil }
func (*checkInterfaceMonitorStub) OverrideAndroidVPN() bool             { return false }
func (*checkInterfaceMonitorStub) AndroidVPNEnabled() bool              { return false }
func (*checkInterfaceMonitorStub) RegisterCallback(tun.DefaultInterfaceUpdateCallback) *list.Element[tun.DefaultInterfaceUpdateCallback] {
	return nil
}
func (*checkInterfaceMonitorStub) UnregisterCallback(*list.Element[tun.DefaultInterfaceUpdateCallback]) {
}
func (*checkInterfaceMonitorStub) RegisterMyInterface(string) {}
func (*checkInterfaceMonitorStub) MyInterfaces() []string     { return nil }
