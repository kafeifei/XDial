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
    private volatile Network network;
    private final HandlerThread thread = new HandlerThread("XDial-network");
    private InterfaceUpdateListener listener;
    private boolean registered;

    Underlay(ConnectivityManager cm) {
        this.cm = cm;
    }

    synchronized void start(InterfaceUpdateListener listener) {
        this.listener = listener;
        thread.start();
        Handler handler = new Handler(thread.getLooper());
        NetworkRequest request = new NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build();
        if (Build.VERSION.SDK_INT >= 31) {
            cm.registerBestMatchingNetworkCallback(request, this, handler);
        } else {
            cm.requestNetwork(request, this, handler);
        }
        registered = true;
        // Bootstrap synchronously before libbox opens the TUN.
        Network active = cm.getActiveNetwork();
        if (active != null && physical(cm.getNetworkCapabilities(active))) {
            update(active, cm.getLinkProperties(active));
        }
    }

    synchronized void stop() {
        listener = null;
        network = null;
        if (registered) {
            registered = false;
            cm.unregisterNetworkCallback(this);
        }
        thread.quitSafely();
    }

    private static boolean physical(NetworkCapabilities caps) {
        return caps != null && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET);
    }

    private static java.net.NetworkInterface device(LinkProperties link) {
        if (link == null || link.getInterfaceName() == null) return null;
        try {
            return java.net.NetworkInterface.getByName(link.getInterfaceName());
        } catch (IOException ignored) {
            return null; // interface vanished between callback and lookup
        }
    }

    private void update(Network next, LinkProperties link) {
        if (listener == null) return;
        java.net.NetworkInterface dev = device(link);
        NetworkCapabilities caps = cm.getNetworkCapabilities(next);
        if (dev == null || !physical(caps)) return;
        network = next;
        listener.updateDefaultInterface(dev.getName(), dev.getIndex(),
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED), false);
    }

    @Override public synchronized void onAvailable(Network next) {
        update(next, cm.getLinkProperties(next));
    }

    @Override public synchronized void onLinkPropertiesChanged(Network next, LinkProperties link) {
        update(next, link);
    }

    @Override public synchronized void onCapabilitiesChanged(Network next, NetworkCapabilities caps) {
        update(next, cm.getLinkProperties(next));
    }

    @Override public synchronized void onLost(Network old) {
        if (!old.equals(network) || listener == null) return;
        network = null;
        listener.updateDefaultInterface("", -1, false, false);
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

    private Network requireNetwork() throws IOException {
        Network current = network;
        if (current == null) throw new IOException("No underlying network");
        return current;
    }

    @Override public boolean raw() { return Build.VERSION.SDK_INT >= 29; }

    @Override public void exchange(ExchangeContext context, byte[] message) throws Exception {
        if (Build.VERSION.SDK_INT < 29) throw new UnsupportedOperationException();
        CancellationSignal signal = new CancellationSignal();
        CompletableFuture<byte[]> result = new CompletableFuture<>();
        context.onCancel(() -> {
            signal.cancel();
            result.cancel(false);
        });
        DnsResolver.getInstance().rawQuery(requireNetwork(), message, DnsResolver.FLAG_NO_RETRY,
                Runnable::run, signal, new DnsResolver.Callback<byte[]>() {
                    @Override public void onAnswer(byte[] answer, int code) { result.complete(answer); }
                    @Override public void onError(DnsResolver.DnsException error) { result.completeExceptionally(error); }
                });
        try {
            context.rawSuccess(result.get(15, TimeUnit.SECONDS));
        } finally {
            signal.cancel();
        }
    }

    @Override public void lookup(ExchangeContext context, String family, String domain) throws Exception {
        List<String> values = new ArrayList<>();
        try {
            for (InetAddress ip : requireNetwork().getAllByName(domain)) {
                if (family.equals("ip4") && !(ip instanceof Inet4Address)) continue;
                if (family.equals("ip6") && !(ip instanceof Inet6Address)) continue;
                values.add(unscoped(ip));
            }
            context.success(String.join("\n", values));
        } catch (UnknownHostException e) {
            context.errorCode(3);
        }
    }
}
