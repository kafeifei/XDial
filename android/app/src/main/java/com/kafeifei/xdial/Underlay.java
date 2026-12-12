// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from SagerNet/sing-box-for-android DefaultNetworkListener, DefaultNetworkMonitor,
// PlatformInterfaceWrapper and LocalResolver. Copyright (C) 2022 by nekohasekai.
package com.kafeifei.xdial;

import android.net.ConnectivityManager;
import android.net.DnsResolver;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.RouteInfo;
import android.os.Build;
import android.os.CancellationSignal;
import android.os.Handler;
import android.os.HandlerThread;
import android.system.OsConstants;

import io.nekohasekai.libbox.ExchangeContext;
import io.nekohasekai.libbox.InterfaceUpdateListener;
import io.nekohasekai.libbox.Libbox;
import io.nekohasekai.libbox.LocalDNSTransport;
import io.nekohasekai.libbox.NetworkInterface;
import io.nekohasekai.libbox.NetworkInterfaceIterator;
import io.nekohasekai.libbox.StringIterator;

import java.io.IOException;
import java.net.Inet4Address;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;

/** Monitor the best physical network, never the VPN itself. Only libbox's
 * 'local' resolver uses it. Remote DNS stays on the route chosen by XDial. */
final class Underlay extends ConnectivityManager.NetworkCallback implements LocalDNSTransport {
    private final ConnectivityManager cm;
    private final boolean loginOnly;
    private final Runnable changed;
    private Network candidate;
    private LinkProperties links;
    private NetworkCapabilities capabilities;
    private volatile LinkProperties activeLinks;
    private boolean blocked;
    private volatile boolean otherVPN;
    private volatile Network network;
    private String interfaceName = "";
    private int interfaceIndex = -1;
    private boolean metered;
    private final HandlerThread thread = new HandlerThread("XDial-network");
    private Handler handler;
    private int interfaceRetries;
    private boolean retryPending;
    private final Runnable retryInterface = () -> {
        synchronized (Underlay.this) {
            retryPending = false;
            update();
        }
    };
    private InterfaceUpdateListener listener;
    private boolean registered;

    Underlay(ConnectivityManager cm, boolean loginOnly, Runnable changed) {
        this.cm = cm;
        this.loginOnly = loginOnly;
        this.changed = changed;
    }

    Network current() { return network; }
    boolean anotherVPN() { return otherVPN; }

    // Start watching before starting libbox. Do not open a VPN while there
    // is no physical route and do not close it on a temporary network loss.
    synchronized void watch() {
        thread.start();
        handler = new Handler(thread.getLooper());
        NetworkRequest request = new NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build();
        if (loginOnly) {
            // Sign-in has no TUN and must use the same network as the browser.
            cm.registerDefaultNetworkCallback(this, handler);
        } else if (Build.VERSION.SDK_INT >= 31) {
            cm.registerBestMatchingNetworkCallback(request, this, handler);
        } else {
            cm.requestNetwork(request, this, handler);
        }
        registered = true;
    }

    synchronized void start(InterfaceUpdateListener listener) {
        if (!registered) return;
        this.listener = listener;
        listener.updateDefaultInterface(interfaceName, interfaceIndex, metered, false);
    }

    synchronized void detach() {
        listener = null;
    }

    synchronized void stop() {
        cancelInterfaceRetry();
        listener = null;
        candidate = null;
        activeLinks = links = null;
        capabilities = null;
        network = null;
        if (registered) {
            registered = false;
            try { cm.unregisterNetworkCallback(this); } catch (IllegalArgumentException ignored) {}
        }
        thread.quitSafely();
    }

    private static boolean physical(NetworkCapabilities caps) {
        return caps != null && !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET);
    }

    private static java.net.NetworkInterface device(LinkProperties link) {
        if (link == null || link.getInterfaceName() == null) return null;
        try {
            java.net.NetworkInterface dev = java.net.NetworkInterface.getByName(link.getInterfaceName());
            return dev != null && dev.getIndex() > 0 ? dev : null;
        } catch (IOException ignored) {
            return null; // interface vanished between callback and lookup
        }
    }

    private void cancelInterfaceRetry() {
        if (retryPending) handler.removeCallbacks(retryInterface);
        retryPending = false;
        interfaceRetries = 0;
    }

    // onAvailable is followed by capabilities and link snapshots on Android 8+.
    // A synchronous lookup from one of these callbacks may observe a different
    // network generation, e.g. when a phone leaves Wi-Fi for mobile data.
    private void update() {
        if (!registered) return;
        otherVPN = loginOnly && capabilities != null && capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN);
        boolean ready = !blocked && candidate != null && physical(capabilities)
                && links != null && !links.getLinkAddresses().isEmpty();
        java.net.NetworkInterface dev = ready ? device(links) : null;
        // The framework can announce an address before the kernel exposes the
        // interface index. No further callback is guaranteed for this network.
        if (ready && dev == null) {
            if (!retryPending && interfaceRetries < 10) {
                interfaceRetries++;
                retryPending = handler.postDelayed(retryInterface, 100);
            }
        } else {
            cancelInterfaceRetry();
        }
        if (dev == null) {
            if (network == null) {
                if (otherVPN) changed.run();
                return;
            }
            network = null;
            activeLinks = null;
            interfaceName = "";
            interfaceIndex = -1;
            metered = false;
        } else {
            boolean nextMetered = !capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED);
            if (candidate.equals(network) && interfaceName.equals(dev.getName()) && interfaceIndex == dev.getIndex()) {
                boolean readdressed = !links.getLinkAddresses().equals(activeLinks.getLinkAddresses())
                        || !links.getDnsServers().equals(activeLinks.getDnsServers())
                        || !links.getRoutes().equals(activeLinks.getRoutes())
                        || links.isPrivateDnsActive() != activeLinks.isPrivateDnsActive();
                if (!readdressed && nextMetered == metered) return;
                // libbox otherwise de-duplicates updates on the same interface.
                if (readdressed && listener != null) listener.updateDefaultInterface("", -1, false, false);
            }
            network = candidate;
            activeLinks = links;
            interfaceName = dev.getName();
            interfaceIndex = dev.getIndex();
            metered = nextMetered;
        }
        if (listener != null) listener.updateDefaultInterface(interfaceName, interfaceIndex, metered, false);
        changed.run();
    }

    @Override public synchronized void onAvailable(Network next) {
        if (!registered || next.equals(candidate)) return;
        candidate = next;
        links = null;
        capabilities = null;
        blocked = false;
        update();
    }

    @Override public synchronized void onBlockedStatusChanged(Network next, boolean isBlocked) {
        if (!next.equals(candidate) || blocked == isBlocked) return;
        blocked = isBlocked;
        update();
    }

    @Override public synchronized void onLinkPropertiesChanged(Network next, LinkProperties link) {
        if (!next.equals(candidate)) return;
        links = link;
        update();
    }

    @Override public synchronized void onCapabilitiesChanged(Network next, NetworkCapabilities caps) {
        if (!next.equals(candidate)) return;
        capabilities = caps;
        update();
    }

    @Override public synchronized void onLost(Network old) {
        if (!old.equals(candidate)) return;
        candidate = null;
        links = null;
        capabilities = null;
        update();
    }

    static StringIterator strings(List<String> values) {
        return new StringIterator() {
            private int index = 0;
            @Override public int len() { return values.size() - index; }
            @Override public boolean hasNext() { return index < values.size(); }
            @Override public String next() { return values.get(index++); }
        };
    }

    private static String unscoped(InetAddress ip) {
        String host = ip.getHostAddress();
        int zone = host.indexOf('%');
        return zone == -1 ? host : host.substring(0, zone);
    }

    @SuppressWarnings("deprecation") // libbox requires a synchronous snapshot of all interfaces.
    NetworkInterfaceIterator interfaces() {
        List<NetworkInterface> entries = new ArrayList<>();
        for (Network net : cm.getAllNetworks()) {
            NetworkCapabilities caps = cm.getNetworkCapabilities(net);
            if (!physical(caps)) continue;
            LinkProperties link = cm.getLinkProperties(net);
            java.net.NetworkInterface dev = device(link);
            if (dev == null) continue;
            NetworkInterface entry = new NetworkInterface();
            entry.setName(dev.getName());
            entry.setIndex(dev.getIndex());
            entry.setFlags(OsConstants.IFF_UP | OsConstants.IFF_RUNNING);
            entry.setMTU(Build.VERSION.SDK_INT >= 29 && link.getMtu() > 0 ? link.getMtu() : 1500);
            entry.setMetered(!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED));
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) entry.setType(Libbox.InterfaceTypeWIFI);
            else if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) entry.setType(Libbox.InterfaceTypeCellular);
            else if (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) entry.setType(Libbox.InterfaceTypeEthernet);
            else entry.setType(Libbox.InterfaceTypeOther);
            List<String> addresses = new ArrayList<>(), dns = new ArrayList<>(), gateways = new ArrayList<>();
            for (LinkAddress ip : link.getLinkAddresses()) {
                addresses.add(unscoped(ip.getAddress()) + "/" + ip.getPrefixLength());
            }
            for (InetAddress ip : link.getDnsServers()) dns.add(unscoped(ip));
            for (RouteInfo route : link.getRoutes()) {
                InetAddress gateway = route.getGateway();
                if (route.isDefaultRoute() && gateway != null && !gateway.isAnyLocalAddress()) {
                    gateways.add(unscoped(gateway));
                }
            }
            entry.setAddresses(strings(addresses));
            entry.setDNSServer(strings(dns));
            entry.setGateway(strings(gateways));
            entries.add(entry);
        }
        Iterator<NetworkInterface> iterator = entries.iterator();
        return new NetworkInterfaceIterator() {
            @Override public boolean hasNext() { return iterator.hasNext(); }
            @Override public NetworkInterface next() { return iterator.next(); }
        };
    }

    // Only cache a local answer for the path on which the request began.
    // Android can finish a DNS request after DHCP changed the resolver or
    // the default path moved to another network, even with the same netId.
    private void checkPath(LinkProperties start) throws IOException {
        if (start == null || start != activeLinks) throw new IOException("Underlying network changed");
    }

    @Override public boolean raw() { return Build.VERSION.SDK_INT >= 29; }

    @Override public void exchange(ExchangeContext context, byte[] message) throws Exception {
        if (Build.VERSION.SDK_INT < 29) throw new UnsupportedOperationException();
        LinkProperties start = activeLinks;
        Network path = network;
        if (path == null || start == null) throw new IOException("No underlying network");
        CancellationSignal signal = new CancellationSignal();
        CompletableFuture<byte[]> result = new CompletableFuture<>();
        context.onCancel(() -> {
            signal.cancel();
            result.cancel(false);
        });
        DnsResolver.getInstance().rawQuery(path, message, DnsResolver.FLAG_NO_RETRY,
                Runnable::run, signal, new DnsResolver.Callback<byte[]>() {
                    @Override public void onAnswer(byte[] answer, int code) { result.complete(answer); }
                    @Override public void onError(DnsResolver.DnsException error) { result.completeExceptionally(error); }
                });
        try {
            byte[] answer = result.get(15, TimeUnit.SECONDS);
            checkPath(start);
            context.rawSuccess(answer);
        } finally {
            signal.cancel();
        }
    }

    @Override public void lookup(ExchangeContext context, String family, String domain) throws Exception {
        LinkProperties start = activeLinks;
        Network path = network;
        if (path == null || start == null) throw new IOException("No underlying network");
        List<String> values = new ArrayList<>();
        try {
            for (InetAddress ip : path.getAllByName(domain)) {
                if (family.equals("ip4") && !(ip instanceof Inet4Address)) continue;
                if (family.equals("ip6") && !(ip instanceof Inet6Address)) continue;
                values.add(unscoped(ip));
            }
            checkPath(start);
            context.success(String.join("\n", values));
        } catch (UnknownHostException e) {
            checkPath(start);
            context.errorCode(3);
        }
    }
}
