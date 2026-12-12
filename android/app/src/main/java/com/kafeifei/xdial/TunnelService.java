// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from https://github.com/SagerNet/sing-box-for-android (VPNService,
// BoxService, PlatformInterfaceWrapper). Copyright (C) 2022 by nekohasekai.
package com.kafeifei.xdial;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.VpnService;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.util.Log;

import io.nekohasekai.libbox.*;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.util.Arrays;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public final class TunnelService extends VpnService implements PlatformInterface, CommandServerHandler {
    private static final String CHANNEL = "tunnel";
    private static final String STOP = "com.kafeifei.xdial.STOP";
    private static final int NOTIFICATION_ID = 1;
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor();
    private static boolean initialized;

    public static volatile String state = "idle";
    public static volatile String error = "";

    public static void connect(Context context) {
        if (!state.equals("idle") && !state.equals("error")) return;
        error = "";
        state = "starting";
        try {
            context.startForegroundService(new Intent(context, TunnelService.class));
        } catch (RuntimeException e) {
            publish(context, "error", "无法启动 VPN，请检查系统权限");
        }
    }

    public static void disconnect(Context context) {
        if (!state.equals("connected") && !state.equals("starting")) return;
        context.startService(new Intent(context, TunnelService.class).setAction(STOP));
    }

    private static void publish(Context context, String next, String message) {
        error = message;
        state = next;
        context.sendBroadcast(new Intent("com.kafeifei.xdial.STATE").setPackage(context.getPackageName()));
    }

    private final Handler main = new Handler(Looper.getMainLooper());
    private volatile CommandServer server;
    private volatile ParcelFileDescriptor tun;
    private Underlay underlay;
    private volatile boolean closing;
    private boolean started;

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent == null || STOP.equals(intent.getAction())) {
            finishSession("");
        } else if (!started && !closing) {
            started = true;
            try {
                getSystemService(NotificationManager.class).createNotificationChannel(
                        new NotificationChannel(CHANNEL, "VPN 连接", NotificationManager.IMPORTANCE_LOW));
                startForeground(NOTIFICATION_ID, notification("正在连接…"));
                publish(this, "starting", "");
                WORKER.execute(this::startTunnel);
            } catch (RuntimeException e) {
                finishSession("无法启动 VPN，请检查系统权限");
            }
        }
        return START_NOT_STICKY;
    }

    private Notification notification(String title) {
        int flags = PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE;
        PendingIntent open = PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class), flags);
        PendingIntent stop = PendingIntent.getService(this, 1, new Intent(this, TunnelService.class).setAction(STOP), flags);
        return new Notification.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_vpn)
                .setContentTitle("XDial")
                .setContentText(title)
                .setContentIntent(open)
                .addAction(new Notification.Action.Builder(null, "断开", stop).build())
                .setShowWhen(false).setOnlyAlertOnce(true).setOngoing(true)
                .build();
    }

    private void setup() throws Exception {
        if (initialized) return;
        SetupOptions setup = new SetupOptions();
        // libbox snapshots the unredacted configuration under BasePath. Keep that
        // path read-only. We invoke the service in process, without a command socket.
        setup.setBasePath(getApplicationInfo().nativeLibraryDir);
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
            String config = ProfileStore.compile(this);
            if (closing) return;
            failure = "无法建立 VPN，请检查网络和线路设置";
            underlay = new Underlay(getSystemService(ConnectivityManager.class));
            server = Libbox.newCommandServer(this, this);
            if (closing) return;
            server.startOrReloadService(config, new OverrideOptions());
            if (tun == null) throw new IOException("TUN missing");
            main.post(() -> {
                if (closing) return;
                publish(this, "connected", "");
                getSystemService(NotificationManager.class).notify(NOTIFICATION_ID, notification("已连接"));
            });
        } catch (Exception | LinkageError e) {
            if (closing) return;
            // Never log raw native errors. They can contain credentials or URLs.
            Log.w("XDial", failure + " (" + e.getClass().getSimpleName() + ")");
            String reason = prepare(this) != null ? "请先允许 XDial 建立 VPN 连接" : failure;
            main.post(() -> finishSession(reason));
        }
    }

    // Main thread owns the lifecycle. libbox may wait on downloads during startup.
    // CloseService is safe to call concurrently and interrupts those downloads.
    private void finishSession(String failure) {
        if (closing) return;
        closing = true;
        boolean interruptedStart = state.equals("starting") && failure.isEmpty();
        publish(this, "stopping", "");
        CommandServer starting = server;
        if (interruptedStart && starting != null) {
            new Thread(() -> closeService(starting), "XDial-cancel").start();
        }
        WORKER.execute(() -> {
            if (server != null) {
                closeService(server);
                server.close();
                server = null;
            }
            if (tun != null) {
                try { tun.close(); } catch (IOException ignored) {}
                tun = null;
            }
            if (underlay != null) underlay.stop();
            main.post(() -> {
                stopForeground(STOP_FOREGROUND_REMOVE);
                stopSelf();
                publish(this, failure.isEmpty() ? "idle" : "error", failure);
            });
        });
    }

    private static void closeService(CommandServer server) {
        try { server.closeService(); } catch (Exception ignored) {}
    }

    @Override public void onRevoke() { main.post(() -> finishSession("")); }
    @Override public void onDestroy() {
        finishSession("");
        super.onDestroy();
    }

    @Override public boolean usePlatformAutoDetectInterfaceControl() { return true; }
    @Override public void autoDetectInterfaceControl(int fd) throws IOException {
        if (!protect(fd)) throw new IOException("VPN socket protection failed");
    }

    @Override public int openTun(TunOptions options) throws Exception {
        if (closing || prepare(this) != null) throw new IOException("VPN permission missing");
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
        tun = builder.establish();
        if (tun == null) throw new IOException("VPN permission revoked");
        return tun.getFd(); // libbox duplicates the FD, this service owns the original
    }

    @Override public void startDefaultInterfaceMonitor(InterfaceUpdateListener listener) { underlay.start(listener); }
    @Override public void closeDefaultInterfaceMonitor(InterfaceUpdateListener listener) { underlay.stop(); }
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

    @Override public void serviceStop() { main.post(() -> finishSession("")); }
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
