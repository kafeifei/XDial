// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from https://github.com/SagerNet/sing-box-for-android (VPNService,
// BoxService, PlatformInterfaceWrapper). Copyright (C) 2022 by nekohasekai.
package com.kafeifei.xdial;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ServiceInfo;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.VpnService;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.os.PowerManager;
import android.os.SystemClock;
import android.system.Os;
import android.util.Log;

import io.nekohasekai.libbox.*;

import java.io.File;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.URI;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public final class TunnelService extends VpnService implements PlatformInterface, CommandServerHandler {
    private static final String CHANNEL = "tunnel";
    private static final String STOP = "com.kafeifei.xdial.STOP";
    private static final String SESSION = "session";
    private static final String LOGIN = "login";
    private static final int NOTIFICATION_ID = 1;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor();
    private static boolean initialized;

    // MAIN owns the lifecycle. A stop may arrive before Android delivers the
    // start intent, and an old notification may still be in the shade.
    private static String requested = "";
    private static TunnelService current;
    private static volatile RuntimeStatus live;
    public static volatile long stopEpoch;
    public static volatile String state = "idle";
    public static volatile String error = "";
    public static volatile String networkStatus = "";
    public static volatile String diagnostic = "";
    public static volatile String endpointStatus = "";
    public static volatile String tailscaleURL = "";
    public static volatile String loginNotice = "";
    public static volatile Challenge challenge;
    public static volatile boolean trafficAvailable;
    public static volatile long upload, download, uploadTotal, downloadTotal;

    public static final class Challenge {
        public final String endpoint, id, message;
        public final List<Field> fields;

        Challenge(String endpoint, String id, String message, List<Field> fields) {
            this.endpoint = endpoint;
            this.id = id;
            this.message = message;
            this.fields = Collections.unmodifiableList(fields);
        }
    }

    public static final class Field {
        public final String key, label, kind, value;
        public final Map<String, String> options;

        Field(String key, String label, String kind, String value, Map<String, String> options) {
            this.key = key;
            this.label = label;
            this.kind = kind;
            this.value = value;
            this.options = Collections.unmodifiableMap(options);
        }
    }

    public static int delayMillis(String memberID) {
        RuntimeStatus reader = live;
        return reader == null ? 0 : reader.delays.getOrDefault(memberID, 0);
    }

    public static String selectedMember(String groupID) {
        RuntimeStatus reader = live;
        return reader == null ? "" : reader.selected.getOrDefault(groupID, "");
    }

    private static RuntimeStatus requireLive() throws IOException {
        RuntimeStatus reader = live;
        if (reader == null || !"connected".equals(state)) throw new IOException("请先连接");
        if (reader.connecting || reader.retrying) throw new IOException("正在恢复实时状态，请稍后重试");
        return reader;
    }

    public static void testGroup(String groupID) throws IOException {
        requireLive().test(groupID);
    }

    public static void selectMember(String groupID, String memberID) throws IOException {
        requireLive().select(groupID, memberID);
    }

    public static void answer(Challenge prompt, Map<String, String> values) throws IOException {
        requireLive().answer(prompt, values);
    }

    public static void connect(Context context) {
        request(context, null);
    }

    // A browser cannot sign in through an as-yet unauthenticated global exit.
    // Run only the selected endpoint, with no TUN, before the user connects.
    public static void loginTailscale(Context context, String lineID) {
        if (lineID != null && !lineID.isEmpty()) request(context, lineID);
    }

    private static void request(Context context, String loginID) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            MAIN.post(() -> request(context.getApplicationContext(), loginID));
            return;
        }
        if (current != null || !requested.isEmpty() || (!state.equals("idle") && !state.equals("error"))) return;
        loginNotice = "";
        requested = UUID.randomUUID().toString();
        publish(context, loginID == null ? "starting" : "login", "");
        try {
            context.startForegroundService(new Intent(context, TunnelService.class)
                    .putExtra(SESSION, requested).putExtra(LOGIN, loginID));
        } catch (RuntimeException e) {
            requested = "";
            publish(context, "error", loginID == null ? "无法启动 VPN，请检查系统权限" : "无法开始登录，请重试");
        }
    }

    public static void disconnect(Context context) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            MAIN.post(() -> disconnect(context.getApplicationContext()));
            return;
        }
        if (current != null) current.finishSession("");
        else if (!requested.isEmpty()) publish(context, "stopping", "");
    }

    private static void publish(Context context, String next, String message) {
        error = message;
        state = next;
        context.sendBroadcast(new Intent("com.kafeifei.xdial.STATE").setPackage(context.getPackageName()));
    }

    void statusChanged() {
        if (current == this && !closing) publish(this, state, error);
    }

    void dispatch(RuntimeStatus source, Runnable update) {
        MAIN.post(() -> {
            if (current == this && live == source && !closing) update.run();
        });
    }

    private volatile CommandServer server;
    private volatile ParcelFileDescriptor tun;
    private Underlay underlay;
    private IdleReceiver idleReceiver;
    private volatile boolean closing;
    private boolean opening;
    private String session;
    private String loginLine;
    private long releaseDeadline;
    private final Runnable awaitRelease = () -> networkChanged(session);
    private final Runnable expireLogin = () -> finishSession("登录超时，请重试");
    private File control;

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        String token = intent == null ? null : intent.getStringExtra(SESSION);
        if (intent != null && STOP.equals(intent.getAction())) {
            if (token != null && token.equals(session) && current == this) externalStop("");
        } else if (current == null && !requested.isEmpty() && requested.equals(token)) {
            current = this;
            session = token;
            loginLine = intent.getStringExtra(LOGIN);
            requested = "";
            closing = opening = false;
            try {
                getSystemService(NotificationManager.class).createNotificationChannel(
                        new NotificationChannel(CHANNEL, "VPN 连接", NotificationManager.IMPORTANCE_LOW));
                Notification first = notification(loginLine == null ? "正在连接…" : "正在准备登录 Tailscale…");
                // No VPN authorisation is required for the bounded, no-TUN sign-in.
                if (Build.VERSION.SDK_INT >= 34) {
                    startForeground(NOTIFICATION_ID, first, loginLine == null
                            ? ServiceInfo.FOREGROUND_SERVICE_TYPE_SYSTEM_EXEMPTED
                            : ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE);
                } else {
                    startForeground(NOTIFICATION_ID, first);
                }
                if (loginLine != null) MAIN.postDelayed(expireLogin, 120_000);
                if (state.equals("stopping")) {
                    finishSession("");
                } else {
                    releaseDeadline = SystemClock.elapsedRealtime() + 15_000;
                    underlay = new Underlay(getSystemService(ConnectivityManager.class), loginLine != null,
                            () -> MAIN.post(() -> networkChanged(token)));
                    underlay.watch();
                    networkChanged(token);
                }
            } catch (RuntimeException e) {
                finishSession(loginLine == null ? "无法启动 VPN，请检查系统权限" : "无法开始登录，请重试");
            }
        }
        if (current == null && requested.isEmpty()) stopSelfResult(startId);
        return START_NOT_STICKY;
    }

    private Notification notification(String title) {
        int flags = PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE;
        PendingIntent open = PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class), flags);
        Intent intent = new Intent(this, TunnelService.class).setAction(STOP).putExtra(SESSION, session);
        PendingIntent stop = PendingIntent.getService(this, session.hashCode(), intent, flags);
        return new Notification.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_vpn)
                .setContentTitle("XDial")
                .setContentText(title)
                .setContentIntent(open)
                .addAction(new Notification.Action.Builder(null, loginLine == null ? "断开" : "取消登录", stop).build())
                .setShowWhen(false).setOnlyAlertOnce(true).setOngoing(true)
                .build();
    }

    private void refreshNotification() {
        String title = !networkStatus.isEmpty() ? networkStatus
                : challenge != null || !tailscaleURL.isEmpty() ? "请打开 XDial 完成登录"
                : loginLine != null ? "等待 Tailscale 登录"
                : state.equals("connected") ? "已连接" : "正在连接…";
        getSystemService(NotificationManager.class).notify(NOTIFICATION_ID, notification(title));
    }

    // Doze can suspend the device without any change to the physical network.
    // Tie each callback to the server it observed, including during a fast restart.
    private final class IdleReceiver extends BroadcastReceiver implements Runnable {
        private final CommandServer owner = server;
        private final PowerManager power = getSystemService(PowerManager.class);
        private boolean paused; // WORKER only

        @Override public void onReceive(Context context, Intent intent) {
            if (this == idleReceiver && !closing) WORKER.execute(this);
        }

        @Override public void run() {
            if (closing || server != owner) return;
            boolean idle = power.isDeviceIdleMode();
            if (idle == paused) return;
            if (idle) owner.pause();
            else owner.wake();
            paused = idle;
        }
    }

    private void watchIdle() {
        IdleReceiver receiver = new IdleReceiver();
        if (receiver.power == null) return;
        IntentFilter filter = new IntentFilter(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED);
        try {
            if (Build.VERSION.SDK_INT >= 33) registerReceiver(receiver, filter, RECEIVER_NOT_EXPORTED);
            else registerReceiver(receiver, filter);
        } catch (SecurityException e) {
            Log.w("XDial", "Device idle monitoring unavailable");
            return;
        }
        idleReceiver = receiver;
        WORKER.execute(receiver); // Already in Doze when startup completed.
    }

    // Each reader belongs to one running service. Never forward raw log lines,
    // native errors, authentication URLs or credentials to a notification.
    private static final class RuntimeStatus implements CommandClientHandler,
            OpenConnectStatusHandler, TailscaleStatusHandler {
        final TunnelService service;
        final CommandClient client;
        private OpenConnectStatusSubscription openConnect;
        private TailscaleStatusSubscription tailscale;
        volatile Map<String, Integer> delays = Collections.emptyMap();
        volatile Map<String, String> selected = Collections.emptyMap();
        private String enterprise = "", tailnet = "";
        private volatile boolean retrying, connecting = true;
        private long retryMillis = 1000;

        RuntimeStatus(TunnelService service) {
            this.service = service;
            CommandClientOptions options = new CommandClientOptions();
            if (service.loginLine == null) {
                options.addCommand(Libbox.CommandStatus);
                options.addCommand(Libbox.CommandGroup);
                options.setStatusInterval(1_000_000_000L);
            }
            client = Libbox.newCommandClient(this, options);
        }

        void start() {
            try {
                if (service.closing) return;
                client.connect();
                if (service.loginLine == null) openConnect = client.subscribeOpenConnectStatus(this);
                tailscale = client.subscribeTailscaleStatus(this);
            } catch (Exception e) {
                // Losing the command stream does not imply the VPN itself failed.
                disconnected("");
            } finally {
                connecting = false;
            }
        }

        void close() {
            try { if (openConnect != null) openConnect.close(); } catch (Exception ignored) {}
            try { if (tailscale != null) tailscale.close(); } catch (Exception ignored) {}
            disconnectClient();
        }

        void disconnectClient() {
            try { client.disconnect(); } catch (Exception ignored) {}
        }

        void test(String group) throws IOException {
            try { client.urlTest(group); }
            catch (Exception e) { throw new IOException("测速失败，请检查线路组和网络"); }
        }

        void select(String group, String member) throws IOException {
            try { client.selectOutbound(group, member); }
            catch (Exception e) { throw new IOException("切换失败，请检查成员是否可用"); }
        }

        void answer(Challenge prompt, Map<String, String> values) throws IOException {
            if (prompt == null || prompt != challenge) throw new IOException("认证请求已失效");
            try {
                if (values == null) {
                    client.cancelOpenConnectAuthChallenge(prompt.endpoint, prompt.id);
                } else {
                    OpenConnectFormValues response = Libbox.newOpenConnectFormValues();
                    values.forEach(response::add);
                    client.submitOpenConnectAuthResponse(prompt.endpoint, prompt.id,
                            Libbox.newOpenConnectAuthFormResponse(response));
                }
            } catch (Exception e) { throw new IOException("认证请求未完成，请重试"); }
        }

        @Override public void writeStatus(StatusMessage message) {
            service.dispatch(this, () -> {
                if (retrying) return;
                retryMillis = 1000;
                upload = message.getUplink();
                download = message.getDownlink();
                uploadTotal = message.getUplinkTotal();
                downloadTotal = message.getDownlinkTotal();
                trafficAvailable = message.getTrafficAvailable();
                diagnostic = "活动连接  " + message.getConnectionsIn();
            });
        }

        @Override public void writeGroups(OutboundGroupIterator groups) {
            Map<String, String> choices = new LinkedHashMap<>();
            Map<String, Integer> measurements = new LinkedHashMap<>();
            while (groups != null && groups.hasNext()) {
                OutboundGroup group = groups.next();
                choices.put(group.getTag(), group.getSelected());
                OutboundGroupItemIterator items = group.getItems();
                while (items != null && items.hasNext()) {
                    OutboundGroupItem member = items.next();
                    if (member.getURLTestDelay() > 0) measurements.put(member.getTag(), member.getURLTestDelay());
                }
            }
            selected = choices;
            delays = measurements;
        }

        private static Challenge form(String endpoint, OpenConnectAuthChallenge request) {
            List<Field> fields = new ArrayList<>();
            OpenConnectAuthFormFieldIterator inputs = request.getForm().fields();
            while (inputs != null && inputs.hasNext()) {
                OpenConnectAuthFormField input = inputs.next();
                Map<String, String> choices = new LinkedHashMap<>();
                OpenConnectAuthFormChoiceIterator options = input.options();
                while (options != null && options.hasNext()) {
                    OpenConnectAuthFormChoice option = options.next();
                    choices.put(option.getValue(), option.getLabel().isEmpty() ? option.getValue() : option.getLabel());
                }
                String key = input.getSubmissionKey().isEmpty() ? input.getName() : input.getSubmissionKey();
                String kind = choices.isEmpty() ? input.getKind() : "select";
                String label = input.getLabel().isEmpty() ? input.getName() : input.getLabel();
                fields.add(new Field(key, label, kind, "password".equalsIgnoreCase(kind) ? "" : input.getValue(), choices));
            }
            return new Challenge(endpoint, request.getID(), request.getMessage(), fields);
        }

        @Override public void onStatusUpdate(OpenConnectStatusUpdate status) {
            List<String> states = new ArrayList<>();
            Challenge pending = null;
            OpenConnectEndpointStatusIterator endpoints = status.endpoints();
            while (endpoints != null && endpoints.hasNext()) {
                OpenConnectEndpointStatus ep = endpoints.next();
                OpenConnectAuthChallenge auth = ep.getAuthChallenge();
                if (auth != null && auth.getForm() != null) {
                    if (pending == null) pending = form(ep.getEndpointTag(), auth);
                    states.add("企业 VPN 需要认证");
                } else if (auth != null && auth.getBrowser() != null) {
                    states.add("暂不支持此网关的网页登录");
                } else if ("error".equals(ep.getState())) states.add("企业 VPN 连接失败");
                else if ("connected".equals(ep.getState())) states.add("企业 VPN 已连接");
                else states.add("企业 VPN 正在连接");
            }
            Challenge next = pending;
            service.dispatch(this, () -> {
                if (retrying) return;
                Challenge prior = challenge;
                // Repeated endpoint snapshots must not invalidate a form the user is filling in.
                if (prior == null || next == null || !prior.id.equals(next.id) || !prior.endpoint.equals(next.endpoint)) {
                    challenge = next;
                }
                enterprise = String.join("\n", states);
                updateEndpoints();
            });
        }

        private static boolean loginURL(String url) {
            try {
                URI uri = new URI(url);
                return "https".equalsIgnoreCase(uri.getScheme()) && uri.getHost() != null && uri.getUserInfo() == null;
            } catch (Exception ignored) { return false; }
        }

        @Override public void onStatusUpdate(TailscaleStatusUpdate status) {
            List<String> states = new ArrayList<>();
            String link = "";
            TailscaleEndpointStatusIterator endpoints = status.endpoints();
            while (endpoints != null && endpoints.hasNext()) {
                TailscaleEndpointStatus ep = endpoints.next();
                boolean login = service.loginLine != null;
                if (login && !service.loginLine.equals(ep.getEndpointTag())) continue;
                if ("Running".equals(ep.getBackendState()) && login) {
                    service.dispatch(this, () -> {
                        loginNotice = "Tailscale 已登录";
                        service.finishSession("");
                    });
                    return;
                }
                if ("Running".equals(ep.getBackendState())) states.add("Tailscale 已连接");
                else if (loginURL(ep.getAuthURL())) {
                    if (link.isEmpty()) link = ep.getAuthURL();
                    states.add(login ? "请在浏览器完成登录" : "Tailscale 需要登录，若无法打开网页请断开后在线路里登录");
                } else if ("NeedsMachineAuth".equals(ep.getBackendState())) states.add("Tailscale 等待设备批准");
                else if ("Stopped".equals(ep.getBackendState())) states.add("Tailscale 已停止");
                else states.add(login ? "正在准备登录 Tailscale…" : "Tailscale 正在连接");
            }
            String url = link;
            service.dispatch(this, () -> {
                if (retrying) return;
                tailscaleURL = url;
                tailnet = String.join("\n", states);
                updateEndpoints();
            });
        }

        private void updateEndpoints() {
            String next = (enterprise + "\n" + tailnet).trim();
            if (endpointStatus.equals(next)) return;
            endpointStatus = next;
            service.refreshNotification();
            service.statusChanged();
        }

        @Override public void onError(String ignored) { disconnected(""); }
        @Override public void disconnected(String ignored) {
            service.dispatch(this, () -> {
                if (retrying) return;
                retrying = true;
                trafficAvailable = false;
                challenge = null;
                tailscaleURL = endpointStatus = "";
                diagnostic = "正在恢复实时状态…";
                if (service.loginLine != null) endpointStatus = diagnostic;
                service.refreshNotification();
                service.statusChanged();
                long delay = retryMillis;
                MAIN.postDelayed(() -> WORKER.execute(() -> {
                    if (live != this || service.closing) return;
                    RuntimeStatus next = new RuntimeStatus(service);
                    next.retryMillis = Math.min(30_000, delay * 2);
                    live = next;
                    close();
                    next.start();
                }), delay);
            });
        }

        @Override public void connected() {}
        @Override public void clearLogs() {}
        @Override public void setDefaultLogLevel(int level) {}
        @Override public void writeLogs(LogIterator messages) {}
        @Override public void writeOutbounds(OutboundGroupItemIterator items) {}
        @Override public void initializeClashMode(StringIterator modes, String mode) {}
        @Override public void updateClashMode(String mode) {}
        @Override public void writeConnectionEvents(ConnectionEvents events) {}
    }

    // Keep the virtual interface established during underlay loss. libbox's
    // interface monitor pauses and resumes its own connections on changes.
    private void networkChanged(String token) {
        if (current != this || token == null || !token.equals(session) || closing) return;
        MAIN.removeCallbacks(awaitRelease);
        if (underlay.anotherVPN()) {
            finishSession("请先断开系统 VPN，再登录 Tailscale");
            return;
        }
        Network path = underlay.current();
        String message = path == null ? "等待网络恢复" : "";
        if (path != null && !opening && loginLine == null) {
            // Android may still advertise the previous VPN briefly after its
            // file descriptor closed. Do not open another TUN over that network.
            ConnectivityManager cm = getSystemService(ConnectivityManager.class);
            Network active = cm.getActiveNetwork();
            NetworkCapabilities caps = active == null ? null : cm.getNetworkCapabilities(active);
            if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                if (SystemClock.elapsedRealtime() >= releaseDeadline) {
                    finishSession("系统尚未释放上一条 VPN，请稍后重试");
                    return;
                }
                MAIN.postDelayed(awaitRelease, 250);
                message = "等待系统释放 VPN";
            }
        }
        if (tun != null) {
            try { setUnderlyingNetworks(path == null ? new Network[0] : new Network[]{path}); }
            catch (SecurityException e) {
                externalStop("VPN 授权已撤销，请重新连接");
                return;
            } catch (IllegalArgumentException ignored) {
                // The path disappeared in flight. Its onLost callback follows.
            }
        }
        if (!networkStatus.equals(message)) {
            networkStatus = message;
            refreshNotification();
            statusChanged();
        }
        if (message.isEmpty() && !opening) {
            opening = true;
            WORKER.execute(this::startTunnel);
        }
    }

    private void setup() throws Exception {
        // The command socket lives only in a private, non-backed-up directory.
        // A previous process may have died with it still read-only.
        control = new File(getNoBackupFilesDir(), "control");
        if (!control.isDirectory() && !control.mkdir()) throw new IOException("Control directory unavailable");
        Os.chmod(control.getAbsolutePath(), 0700);
        if (initialized) return;
        SetupOptions setup = new SetupOptions();
        setup.setBasePath(control.getAbsolutePath());
        setup.setCommandServerSecret(UUID.randomUUID().toString());
        setup.setWorkingPath(getNoBackupFilesDir().getAbsolutePath());
        setup.setTempPath(getCacheDir().getAbsolutePath());
        setup.setCrashReportSource("Android");
        setup.setFixAndroidStack(true);
        setup.setLogMaxLines(100);
        Libbox.setup(setup);
        initialized = true;
    }

    private void startTunnel() {
        String failure = "无法初始化 VPN";
        try {
            if (closing) return;
            setup();
            failure = "无法加载场景，请检查线路和订阅";
            String config = loginLine == null ? ProfileStore.compile(this) : ProfileStore.compileLogin(this, loginLine);
            if (closing) return;
            failure = "无法启动本机状态服务";
            server = Libbox.newCommandServer(this, this);
            server.start();
            // libbox attempts to write an unredacted configuration.json under
            // BasePath on start. Seal it after binding, before giving it secrets.
            Os.chmod(control.getAbsolutePath(), 0500);
            if (control.canWrite() || new File(control, "configuration.json").exists()) {
                throw new IOException("Control directory not sealed");
            }
            if (closing) return;
            failure = "无法建立 VPN，请检查网络和线路设置";
            server.startOrReloadService(config, new OverrideOptions());
            if (closing) return;
            if (loginLine == null && tun == null) throw new IOException("TUN missing");
            failure = "无法获取 VPN 运行状态";
            RuntimeStatus reader = new RuntimeStatus(this);
            live = reader;
            reader.start();
            MAIN.post(() -> {
                if (current != this || closing || live != reader) return;
                networkChanged(session);
                if (closing) return;
                if (loginLine == null) watchIdle();
                publish(this, loginLine == null ? "connected" : "login", "");
                refreshNotification();
            });
        } catch (Exception | LinkageError e) {
            if (closing) return;
            // Never log raw native errors. They can contain credentials or URLs.
            Log.w("XDial", failure + " (" + e.getClass().getSimpleName() + ")");
            String reason = loginLine != null ? "无法登录 Tailscale，请检查网络和线路设置"
                    : authorized() ? failure : "请先允许 XDial 建立 VPN 连接";
            MAIN.post(() -> finishSession(reason));
        }
    }

    private void externalStop(String reason) {
        if (current != this) return;
        ++stopEpoch;
        finishSession(reason);
    }

    // MAIN owns transitions and WORKER serializes resource creation/destruction.
    // CloseService can run concurrently to cancel a pending rule-set download.
    private void finishSession(String failure) {
        if (closing || current != this) return;
        closing = true;
        if (idleReceiver != null) {
            try { unregisterReceiver(idleReceiver); } catch (IllegalArgumentException ignored) {}
            idleReceiver = null;
        }
        MAIN.removeCallbacks(expireLogin);
        MAIN.removeCallbacks(awaitRelease);
        publish(this, "stopping", "");
        CommandServer starting = server;
        RuntimeStatus pending = live;
        if (pending != null && pending.connecting) {
            new Thread(pending::disconnectClient, "XDial-cancel-client").start();
        } else if (pending == null && starting != null) {
            new Thread(() -> closeService(starting), "XDial-cancel").start();
        }
        WORKER.execute(() -> {
            RuntimeStatus reader = live;
            live = null;
            if (reader != null) reader.close();
            if (server != null) {
                closeService(server);
                try { Os.chmod(control.getAbsolutePath(), 0700); } catch (Exception ignored) {}
                server.close();
                server = null;
            }
            if (tun != null) {
                try { tun.close(); } catch (IOException ignored) {}
                tun = null;
            }
            if (underlay != null) underlay.stop();
            MAIN.post(() -> {
                if (current != this) return;
                stopForeground(STOP_FOREGROUND_REMOVE);
                stopSelf();
                current = null;
                session = null;
                underlay = null;
                networkStatus = diagnostic = endpointStatus = tailscaleURL = "";
                trafficAvailable = false;
                upload = download = uploadTotal = downloadTotal = 0;
                challenge = null;
                publish(this, failure.isEmpty() ? "idle" : "error", failure);
            });
        });
    }

    private static void closeService(CommandServer server) {
        try { server.closeService(); } catch (Exception ignored) {}
    }

    private boolean authorized() {
        try { return prepare(this) == null; }
        catch (RuntimeException e) { return false; }
    }

    @Override public void onTimeout(int startId) {
        if (loginLine != null) expireLogin.run();
    }

    @Override public void onTimeout(int startId, int type) {
        if (loginLine != null) expireLogin.run();
    }

    @Override public void onRevoke() { MAIN.post(() -> externalStop("VPN 授权已撤销，请重新连接")); }
    @Override public void onDestroy() {
        externalStop("");
        super.onDestroy();
    }

    @Override public boolean usePlatformAutoDetectInterfaceControl() { return true; }
    @Override public void autoDetectInterfaceControl(int fd) throws IOException {
        if (loginLine == null && !protect(fd)) throw new IOException("VPN socket protection failed");
    }

    @Override public int openTun(TunOptions options) throws Exception {
        if (loginLine != null || closing || !authorized()) throw new IOException("VPN permission missing");
        Builder builder = new Builder().setSession("XDial").setMtu(options.getMTU());
        if (Build.VERSION.SDK_INT >= 29) builder.setMetered(false);
        for (RoutePrefixIterator addresses : new RoutePrefixIterator[]{options.getInet4Address(), options.getInet6Address()}) {
            while (addresses.hasNext()) {
                RoutePrefix ip = addresses.next();
                builder.addAddress(ip.address(), ip.prefix());
            }
        }
        if (!options.getAutoRoute() || Libbox.DNSModeDisabled.equals(options.getDNSMode().getValue())) {
            throw new IOException("Missing VPN routes or DNS");
        }
        StringIterator dns = options.getDNSServerAddress();
        if (!dns.hasNext()) throw new IOException("Missing DNS server");
        while (dns.hasNext()) builder.addDnsServer(dns.next());
        // libbox computes the effective ranges, including route exclusions, on every Android version.
        for (RoutePrefixIterator routes : new RoutePrefixIterator[]{options.getInet4RouteRange(), options.getInet6RouteRange()}) {
            while (routes.hasNext()) {
                RoutePrefix ip = routes.next();
                builder.addRoute(ip.address(), ip.prefix());
            }
        }
        Network path = underlay.current();
        builder.setUnderlyingNetworks(path == null ? new Network[0] : new Network[]{path});
        if (closing || tun != null) throw new IOException("VPN no longer requested");
        tun = builder.establish();
        if (tun == null) throw new IOException("VPN permission revoked");
        return tun.getFd(); // libbox duplicates the FD, this service owns the original
    }

    @Override public void startDefaultInterfaceMonitor(InterfaceUpdateListener listener) { underlay.start(listener); }
    @Override public void closeDefaultInterfaceMonitor(InterfaceUpdateListener listener) { underlay.detach(); }
    @Override public NetworkInterfaceIterator getInterfaces() { return underlay.interfaces(); }
    @Override public LocalDNSTransport localDNSTransport() { return underlay; }

    @Override public ConnectionOwner findConnectionOwner(int protocol, String source, int port, String dest, int destPort) throws Exception {
        ConnectionOwner owner;
        if (Build.VERSION.SDK_INT >= 29) {
            int uid = getSystemService(ConnectivityManager.class).getConnectionOwnerUid(protocol,
                    new InetSocketAddress(source, port), new InetSocketAddress(dest, destPort));
            if (uid < 0) throw new IOException("Unknown connection owner");
            owner = new ConnectionOwner();
            owner.setUserId(uid);
        } else {
            owner = Libbox.findConnectionOwner(protocol, source, port, dest, destPort);
        }
        String[] names = getPackageManager().getPackagesForUid(owner.getUserId());
        if (names != null && names.length > 0) {
            owner.setUserName(names[0]);
            owner.setAndroidPackageNames(Underlay.strings(Arrays.asList(names)));
        }
        return owner;
    }

    @Override public void serviceStop() { MAIN.post(() -> externalStop("")); }
    @Override public boolean underNetworkExtension() { return false; }
    @Override public boolean includeAllNetworks() { return false; }
    @Override public WIFIState readWIFIState() { return null; }
    @Override public void clearDNSCache() {}
    @Override public void registerMyInterface(String name) {}
    @Override public String tailscaleHostname() { return Build.MODEL; }
    @Override public void writeDebugMessage(String message) {}
    @Override public void sendNotification(io.nekohasekai.libbox.Notification notification) {}
    @Override public void cancelNotification(String id, int type) {}
    @Override public SystemProxyStatus getSystemProxyStatus() { return new SystemProxyStatus(); }

    // No root, shell access, LAN discovery, or external management support.
    @Override public boolean usePlatformBridge() { return false; }
    @Override public boolean usePlatformShell() { return false; }
    @Override public void startNeighborMonitor(NeighborUpdateListener listener) { throw unsupported(); }
    @Override public void closeNeighborMonitor(NeighborUpdateListener listener) {}
    @Override public void checkPlatformShell() { throw unsupported(); }
    @Override public BridgeSession createBridge(BridgeOptions options) { throw unsupported(); }
    @Override public ShellSession openShellSession(PlatformUser user, String command, StringIterator env, String term, int rows, int cols) { throw unsupported(); }
    @Override public PlatformUser lookupUser(String name) { throw unsupported(); }
    @Override public String lookupSFTPServer() { throw unsupported(); }
    @Override public String readSystemSSHHostKey() { throw unsupported(); }
    @Override public void serviceReload() { throw unsupported(); }
    @Override public void setSystemProxyEnabled(boolean enabled) { throw unsupported(); }
    @Override public void triggerNativeCrash() { throw unsupported(); }
    @Override public int connectSSHAgent() { throw unsupported(); }
    private static UnsupportedOperationException unsupported() { return new UnsupportedOperationException("Unsupported on Android"); }
}
