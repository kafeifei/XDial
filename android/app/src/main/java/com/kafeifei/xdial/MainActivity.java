package com.kafeifei.xdial;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.graphics.drawable.*;
import android.net.Uri;
import android.net.VpnService;
import android.os.*;
import android.provider.Settings;
import android.text.format.Formatter;
import android.view.ViewOutlineProvider;
import android.text.*;
import android.view.*;
import android.view.inputmethod.EditorInfo;
import android.widget.*;

import org.json.*;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.concurrent.Executors;
import java.util.concurrent.ExecutorService;

import static android.view.ViewGroup.LayoutParams.MATCH_PARENT;
import static android.view.ViewGroup.LayoutParams.WRAP_CONTENT;

/** Native host for the shared XDial library and the Android VPN service. */
public final class MainActivity extends Activity {
    private static final int INK = 0xff162d36, SUB = 0xff52696e, TEAL = 0xff195e62,
            MINT = 0xffd8f6e8, WHITE = Color.WHITE, RED = 0xff9e402f;
    private static final int REQUEST_VPN = 71, REQUEST_DOCUMENT = 73;
    private static final int MAX_DOCUMENT = 8 * 1024 * 1024;
    private static final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private static final String[] PAGES = {"连接", "配置", "诊断与设置"};
    private LinearLayout body, tabs;
    private ScrollView scroll;
    private int page;
    private JSONObject library;
    private String selection, lastState, failure;
    private boolean busy, visible, switching, vpnApproved;
    private String pendingSelection;
    private final Set<AlertDialog> dialogs = new HashSet<>();
    private AlertDialog documentDialog;
    private AlertDialog authDialog;
    private TunnelService.Challenge authRequest;
    private String documentSource, replacementID;
    private boolean documentLinesOnly;
    private Uri pendingDocument;
    private final Map<String, String> names = new HashMap<>();
    private TextView traffic, networkInfo, diagnostic;
    private LinearLayout login, enterprise;
    private final Map<String, TextView> groupNotes = new LinkedHashMap<>();
    private final Map<AlertDialog, Runnable> testRefreshers = new HashMap<>();
    private final Map<String, Long> nextGroupTest = new HashMap<>();
    private final Runnable updateCounters = this::refreshCounters;
    private final BroadcastReceiver updates = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) { sync(); }
    };

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        if (state != null) {
            page = state.getInt("page");
            replacementID = state.getString("replacementID");
            documentLinesOnly = state.getBoolean("linesOnly");
            pendingSelection = state.getString("vpnSelection");
            vpnApproved = state.getBoolean("vpnApproved");
        }
        LinearLayout root = column();
        scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        if (Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            root.setOnApplyWindowInsetsListener((v, insets) -> {
                Insets safe = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                v.setPadding(safe.left, safe.top, safe.right, safe.bottom);
                return insets;
            });
        }
        body = column();
        body.setPadding(dp(20), dp(12), dp(20), dp(28));
        scroll.addView(body);
        root.addView(scroll, new LinearLayout.LayoutParams(MATCH_PARENT, 0, 1));
        tabs = row();
        tabs.setBackgroundColor(WHITE);
        tabs.setPadding(dp(12), dp(8), dp(12), dp(8));
        root.addView(tabs);
        setContentView(root);
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putInt("page", page);
        // Keep update intent across picker recreation, never persist a draft or document body.
        state.putString("replacementID", replacementID);
        state.putBoolean("linesOnly", documentLinesOnly);
        state.putString("vpnSelection", pendingSelection);
        state.putBoolean("vpnApproved", vpnApproved);
    }

    private void selectPage(int index) {
        page = index;
        render();
        scroll.scrollTo(0, 0);
    }

    private void renderTabs() {
        tabs.removeAllViews();
        for (int i = 0; i < PAGES.length; i++) {
            int index = i;
            TextView tab = text(PAGES[i], 15, page == i ? TEAL : SUB, page == i);
            tab.setSelected(page == i);
            tab.setGravity(Gravity.CENTER);
            tab.setMinHeight(dp(48));
            tab.setBackground(touch(page == i ? MINT : Color.TRANSPARENT, 24));
            tab.setOnClickListener(v -> selectPage(index));
            tabs.addView(tab, weight());
        }
    }

    @Override protected void onStart() {
        super.onStart();
        visible = true;
        IntentFilter filter = new IntentFilter(getPackageName() + ".STATE");
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(updates, filter, RECEIVER_NOT_EXPORTED);
        else registerReceiver(updates, filter);
        if (pendingDocument != null && library != null) importPendingDocument();
        else if (!busy && documentDialog == null) runStore(() -> null);
        connectIfApproved();
        sync();
    }

    @Override protected void onStop() {
        visible = false;
        unregisterReceiver(updates);
        main.removeCallbacksAndMessages(null);
        super.onStop();
    }

    AlertDialog show(AlertDialog dialog) {
        dialogs.add(dialog);
        dialog.setOnDismissListener(d -> {
            dialogs.remove(dialog);
            testRefreshers.remove(dialog);
            if (dialog == authDialog) {
                authDialog = null;
                authRequest = null;
            }
        });
        dialog.show();
        return dialog;
    }

    @Override protected void onDestroy() {
        for (AlertDialog dialog : new ArrayList<>(dialogs)) dialog.dismiss();
        dialogs.clear();
        testRefreshers.clear();
        documentDialog = null;
        super.onDestroy();
    }

    private void sync() {
        if (!visible) return;
        if ("idle".equals(TunnelService.state) && !TunnelService.loginNotice.isEmpty()) {
            tell(TunnelService.loginNotice);
            TunnelService.loginNotice = "";
        }
        dismissExpiredAuth();
        if (!TunnelService.state.equals(lastState)) render();
        else refreshCounters();
        main.removeCallbacks(check);
        if (transitioning()) main.postDelayed(check, 350);
    }
    private final Runnable check = this::sync;
    private void dismissExpiredAuth() {
        if (authDialog != null && (authRequest != TunnelService.challenge || !active())) {
            authDialog.dismiss();
        }
    }
    private boolean transitioning() {
        return "starting".equals(TunnelService.state) || "stopping".equals(TunnelService.state);
    }
    private boolean active() {
        return transitioning() || "connected".equals(TunnelService.state) || "login".equals(TunnelService.state);
    }
    void tell(String message) { Toast.makeText(this, message, Toast.LENGTH_LONG).show(); }

    @FunctionalInterface interface Operation { String run() throws Exception; }
    void runStore(Operation operation) {
        runStore(operation, false);
    }

    private void runStore(Operation operation, boolean reconnect) {
        runStore(operation, reconnect, null);
    }

    void saveDialog(AlertDialog dialog, Operation operation) {
        edit(() -> {
            setDraftEnabled(dialog, false);
            runStore(operation, false, dialog);
        });
    }

    private void setDraftEnabled(AlertDialog dialog, boolean enabled) {
        dialog.setCancelable(enabled);
        for (int id : new int[]{AlertDialog.BUTTON_NEGATIVE, AlertDialog.BUTTON_POSITIVE, AlertDialog.BUTTON_NEUTRAL}) {
            Button button = dialog.getButton(id);
            if (button != null) button.setEnabled(enabled);
        }
    }

    private void runStore(Operation operation, boolean reconnect, AlertDialog draft) {
        if (busy) return;
        long stopEpoch = TunnelService.stopEpoch;
        if (reconnect) {
            if (!"connected".equals(TunnelService.state)) {
                tell("连接状态已变化，请重新选择");
                return;
            }
            try {
                TunnelService.disconnect(this);
            } catch (RuntimeException e) {
                tell("无法断开当前连接，未切换");
                return;
            }
        }
        switching = reconnect;
        busy = true;
        render();
        worker.execute(() -> {
            String notice = null, issue = null;
            JSONObject data = null;
            try {
                if (reconnect) awaitDisconnect();
                notice = operation.run();
                data = ProfileStore.read(this);
                data.remove("credentials");
            } catch (Exception e) {
                issue = e instanceof IOException ? e.getMessage() : "配置操作失败，请重试";
            }
            String result = notice, error = issue;
            JSONObject snapshot = data;
            runOnUiThread(() -> {
                if (isDestroyed() || isFinishing()) return;
                busy = false;
                switching = false;
                failure = error;
                if (snapshot != null) {
                    library = snapshot.optJSONObject("library");
                    selection = snapshot.optString("selection");
                    indexNames();
                }
                if (reconnect && error == null && stopEpoch == TunnelService.stopEpoch) reconnectAfterSwitch();
                render();
                if (draft != null && draft.isShowing()) {
                    if (error == null) draft.dismiss();
                    else {
                        setDraftEnabled(draft, true);
                        tell(error);
                    }
                }
                if (error != null) scroll.scrollTo(0, 0);
                if (result != null && visible) tell(result);
                importPendingDocument();
                connectIfApproved();
            });
        });
    }

    // The service only publishes idle after libbox, the TUN descriptor and network monitors
    // are closed. Never update the selected exit on a stop request alone.
    private static void awaitDisconnect() throws IOException, InterruptedException {
        long deadline = SystemClock.elapsedRealtime() + 15000;
        while (!"idle".equals(TunnelService.state)) {
            if ("error".equals(TunnelService.state)) throw new IOException("断开失败，未切换");
            if (SystemClock.elapsedRealtime() >= deadline) throw new IOException("断开超时，未切换，请检查 VPN 状态");
            Thread.sleep(100);
        }
    }

    private void reconnectAfterSwitch() {
        if (!visible || !"idle".equals(TunnelService.state)) {
            failure = "已切换，请手动连接";
            return;
        }
        try {
            if (VpnService.prepare(this) == null) startTunnel();
            else failure = "已切换，请重新授权 VPN 后连接";
        } catch (RuntimeException e) {
            failure = "已切换，无法重新连接，请检查 VPN 权限";
        }
    }

    private void power() {
        if ("stopping".equals(TunnelService.state) || switching) return;
        failure = null;
        if (active()) {
            try { TunnelService.disconnect(this); }
            catch (RuntimeException e) { tell("无法断开连接，请检查系统 VPN 设置"); }
        } else if (!busy && library != null && pendingSelection == null) {
            try {
                Intent request = VpnService.prepare(this);
                if (request == null) startTunnel();
                else {
                    pendingSelection = selection;
                    startActivityForResult(request, REQUEST_VPN);
                }
            } catch (RuntimeException e) {
                pendingSelection = null;
                tell("系统未允许使用 VPN");
            }
        }
        sync();
    }

    private void startTunnel() {
        TunnelService.connect(this);
        sync();
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !getPreferences(0).getBoolean("asked", false)) {
            getPreferences(0).edit().putBoolean("asked", true).apply();
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 72);
        }
    }

    @Override protected void onActivityResult(int request, int code, Intent data) {
        super.onActivityResult(request, code, data);
        if (request == REQUEST_DOCUMENT) {
            AlertDialog dialog = documentDialog;
            documentDialog = null;
            if (code != RESULT_OK) { resetDocumentOptions(); return; }
            Uri uri = data == null ? null : data.getData();
            if (uri == null || !ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) {
                resetDocumentOptions();
                tell("无法打开文件，请重新选择");
                return;
            }
            if (dialog != null) dialog.dismiss();
            pendingDocument = uri;
            importPendingDocument();
            return;
        }
        if (request != REQUEST_VPN) return;
        if (code == RESULT_OK) {
            vpnApproved = true;
            connectIfApproved();
        } else {
            pendingSelection = null;
            tell("没有获得 VPN 授权");
        }
    }

    // An approval may return before onStart or before a configuration read after rotation.
    private void connectIfApproved() {
        if (!vpnApproved || !visible || busy) return;
        vpnApproved = false;
        String requested = pendingSelection;
        pendingSelection = null;
        if (active()) return;
        if (requested == null || !requested.equals(selection) || library == null || failure != null) {
            tell("请确认当前配置后重新连接");
            return;
        }
        try {
            if (VpnService.prepare(this) == null) startTunnel();
            else tell("没有获得 VPN 授权");
        } catch (RuntimeException e) {
            tell("无法连接，请检查系统 VPN 设置");
        }
    }

    // After activity recreation, the initial library read may still be running when the
    // picker returns. Consume this one-time grant once the worker is free.
    private void importPendingDocument() {
        if (pendingDocument == null || busy || !visible) return;
        if (library == null) {
            if (failure != null) { pendingDocument = null; resetDocumentOptions(); }
            else runStore(() -> null);
            return;
        }
        Uri uri = pendingDocument;
        String name = documentSource == null ? "" : documentSource;
        String sourceID = replacementID;
        boolean linesOnly = documentLinesOnly;
        pendingDocument = null;
        resetDocumentOptions();
        edit(() -> {
            busy = true;
            render();
            worker.execute(() -> {
                try {
                    String body = readDocument(uri).trim();
                    runOnUiThread(() -> {
                        if (isDestroyed() || isFinishing()) return;
                        busy = false;
                        render();
                        requestImport(null, sourceID, name, body, linesOnly);
                    });
                } catch (IOException e) {
                    runOnUiThread(() -> {
                        if (isDestroyed() || isFinishing()) return;
                        busy = false;
                        failure = e.getMessage();
                        render();
                        scroll.scrollTo(0, 0);
                    });
                }
            });
        });
    }

    private void requestImport(AlertDialog draft, String id, String name, String body, boolean linesOnly) {
        JSONObject existing = id == null ? null : find("sources", id);
        if (id != null && existing == null) { tell("来源已更改，请重新打开"); return; }
        if (id == null && body.regionMatches(true, 0, "https://", 0, 8)) {
            JSONArray sources = items("sources");
            for (int i = 0; i < sources.length(); i++) {
                JSONObject source = sources.optJSONObject(i);
                if (body.equals(source.optString("url"))) { existing = source; break; }
            }
        }
        Operation operation = () -> id == null ? ProfileStore.add(this, name, body, linesOnly)
                : ProfileStore.replaceSource(this, id, body);
        Runnable save = () -> {
            if (draft == null) edit(() -> runStore(operation));
            else saveDialog(draft, operation);
        };
        if (existing == null) save.run();
        else show(new AlertDialog.Builder(this).setTitle("更新「" + existing.optString("name") + "」？")
                .setMessage("保留线路名称和启用状态，其他线路设置会按新内容更新。")
                .setNegativeButton("取消", null).setPositiveButton("更新", (d, which) -> save.run()).create());
    }

    private void resetDocumentOptions() {
        documentSource = null;
        replacementID = null;
        documentLinesOnly = false;
    }

    private String readDocument(Uri uri) throws IOException {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (InputStream input = getContentResolver().openInputStream(uri)) {
            if (input == null) throw new IOException();
            byte[] buffer = new byte[16384];
            while (bytes.size() < MAX_DOCUMENT) {
                int n = input.read(buffer, 0, Math.min(buffer.length, MAX_DOCUMENT - bytes.size()));
                if (n == -1) break;
                bytes.write(buffer, 0, n);
            }
            if (bytes.size() == MAX_DOCUMENT && input.read() != -1) {
                throw new DocumentTooLarge();
            }
        } catch (DocumentTooLarge e) {
            throw new IOException("请选择不超过 8 MB 的配置文件");
        } catch (IOException | RuntimeException e) {
            // Provider errors may include private file names, URIs or content.
            throw new IOException("无法读取文件，请确认文件可用后重新选择");
        }
        String text;
        try {
            text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes.toByteArray())).toString();
        } catch (CharacterCodingException e) {
            throw new IOException("请选择 UTF-8 编码的 YAML 或 TXT 文件");
        }
        if (text.startsWith("\uFEFF")) text = text.substring(1);
        if (text.trim().isEmpty()) throw new IOException("文件内容为空，请选择其他文件");
        return text;
    }

    private static final class DocumentTooLarge extends IOException {}

    JSONArray items(String key) {
        JSONArray list = library == null ? null : library.optJSONArray(key);
        return list == null ? new JSONArray() : list;
    }
    String name(String id) { return names.getOrDefault(id, "不可用"); }

    private static String nameKey(String type, String id) {
        if ("scenarios".equals(type)) return "scenario:" + id;
        if ("rule_sets".equals(type)) return "rule:" + id;
        return id;
    }

    String displayName(String type, JSONObject item) {
        return "sources".equals(type) ? item.optString("name") : name(nameKey(type, item.optString("id")));
    }

    // Duplicated names are common across subscriptions. Disambiguate only in the UI,
    // retaining exact source names and stable references for the next refresh.
    private void indexNames() {
        names.clear();
        names.put("direct", "直连");
        names.put("block", "阻断");
        Map<String, String> sources = new HashMap<>();
        JSONArray sourceList = items("sources");
        for (int i = 0; i < sourceList.length(); i++) {
            JSONObject source = sourceList.optJSONObject(i);
            sources.put(source.optString("id"), source.optString("name"));
        }
        for (String type : new String[]{"lines", "groups", "rule_sets", "scenarios"}) {
            JSONArray list = items(type);
            Map<String, Integer> counts = new HashMap<>();
            for (int i = 0; i < list.length(); i++) counts.merge(list.optJSONObject(i).optString("name"), 1, Integer::sum);
            Set<String> used = new HashSet<>();
            for (int i = 0; i < list.length(); i++) {
                JSONObject item = list.optJSONObject(i);
                String base = item.optString("name");
                if (counts.get(base) > 1) {
                    String source = sources.get(item.optString("source_id"));
                    if (source != null) base += " · " + source;
                }
                String label = base;
                for (int n = 2; !used.add(label); n++) label = base + " " + n;
                names.put(nameKey(type, item.optString("id")), label);
            }
        }
    }
    JSONObject find(String collection, String id) {
        JSONArray entries = items(collection);
        for (int i = 0; i < entries.length(); i++) {
            JSONObject value = entries.optJSONObject(i);
            if (value != null && id.equals(value.optString("id"))) return value;
        }
        return null;
    }
    private String sceneDescription(JSONObject scene) {
        JSONArray rules = scene.optJSONArray("rules");
        int count = rules == null ? 0 : rules.length();
        String target = scene.optString("final_line_id");
        if (count > 0) return count + " 条规则  ·  兜底 " + name(target);
        if ("direct".equals(target)) return "不经过代理";
        if (name(target).equals(scene.optString("name"))) return "全部流量走此线路组";
        return "全部流量走 " + name(target);
    }

    private void render() {
        main.removeCallbacks(updateCounters);
        traffic = networkInfo = diagnostic = null;
        login = enterprise = null;
        groupNotes.clear();
        lastState = TunnelService.state;
        boolean connected = "connected".equals(lastState);
        if (!connected) {
            for (AlertDialog dialog : new ArrayList<>(testRefreshers.keySet())) dialog.dismiss();
            testRefreshers.clear();
            nextGroupTest.clear();
        }
        boolean signingIn = "login".equals(lastState);
        if (signingIn) page = 0;
        tabs.setVisibility(signingIn ? View.GONE : View.VISIBLE);
        renderTabs();
        body.removeAllViews();
        Map<String, String> captions = new HashMap<>();
        for (String type : new String[]{"lines","groups","scenarios"}) {
            JSONArray list = items(type);
            for (int i = 0; i < list.length(); i++) {
                JSONObject item = list.optJSONObject(i);
                String id = item.optString("id");
                boolean scene = type.equals("scenarios");
                captions.put(scene ? "scenario:" + id : "target:" + id, scene
                        ? sceneDescription(item)
                        : type.equals("groups") ? "全局  ·  线路组" : "全局  ·  " + ConfigEditor.protocol(item.optString("type")));
            }
        }
        LinearLayout bar = row();
        ImageView icon = new ImageView(this);
        icon.setImageResource(R.drawable.dial);
        icon.setBackground(solid(TEAL, 9));
        icon.setOutlineProvider(ViewOutlineProvider.BACKGROUND);
        icon.setClipToOutline(true);
        bar.addView(icon, dp(34), dp(34));
        TextView title = text(page == 0 ? "XDial" : PAGES[page], 23, INK, true);
        title.setPadding(dp(10), 0, 0, 0);
        bar.addView(title, weight());
        if (page != 2 && library != null && !signingIn) {
            TextView action = text(busy ? "处理中…" : "＋ 导入", 15, TEAL, true);
            action.setGravity(Gravity.CENTER);
            action.setBackground(touch(0xffe1edeb, 24));
            action.setOnClickListener(v -> edit(() -> importDialog(null)));
            action.setEnabled(!busy);
            bar.addView(action, dp(92), dp(48));
        }
        add(bar, 0);
        if (signingIn) {
            add(text("登录 Tailscale", 23, INK, true), 22);
            add(text("当前未连接 VPN。登录完成或两分钟后会自动结束。", 15, SUB, false), 10);
            networkInfo = text("", 16, TEAL, true);
            add(networkInfo, 20);
            login = loginEntry();
            add(login, 12);
            add(entry("取消登录", "", "›", false, v -> TunnelService.disconnect(this)), 10);
            refreshCounters();
            return;
        }
        if (page != 0) {
            renderFailure();
            if (page == 2) renderSettings();
            else if (library != null) renderConfiguration();
            return;
        }
        if (!active() && library != null && items("lines").length() == 0 && items("scenarios").length() == 1
                && "scenario:default".equals(selection)) {
            renderFailure();
            LinearLayout welcome = column();
            welcome.setPadding(dp(20), dp(26), dp(20), dp(20));
            welcome.setBackground(solid(0xff183740, 24));
            welcome.addView(text("添加第一条线路", 23, WHITE, true));
            TextView guide = text("选择配置文件，或粘贴订阅链接、节点。", 15, MINT, false);
            guide.setPadding(0, dp(10), 0, dp(20));
            welcome.addView(guide);
            welcome.addView(entry("导入线路", "", "›", true, v -> edit(() -> importDialog(null))));
            add(welcome, 22);
            add(entry("手动添加线路", "", "›", false, v -> edit(() -> new ConfigEditor(this).create("lines"))), 14);
            add(entry("默认直连", "不经过代理", "连接", false, v -> power()), 10);
            return;
        }

        LinearLayout hero = column();
        hero.setGravity(Gravity.CENTER_HORIZONTAL);
        hero.setPadding(dp(18), dp(28), dp(18), dp(18));
        hero.setBackground(new GradientDrawable(GradientDrawable.Orientation.TL_BR,
                connected ? new int[]{0xff124f4c,0xff1c3c40} : new int[]{0xff233e49,0xff142d35}));
        ((GradientDrawable) hero.getBackground()).setCornerRadius(dp(28));
        String status = switching ? "正在切换" : connected ? "已连接" : "starting".equals(lastState) ? "正在连接" :
                "stopping".equals(lastState) ? "正在断开" : "error".equals(lastState) ? "连接失败" : "未连接";
        TextView label = text(status, 16, connected ? MINT : 0xffd8e2e6, true);
        label.setGravity(Gravity.CENTER);
        hero.addView(label);
        FrameLayout frame = new FrameLayout(this);
        frame.setBackground(solid(0x16ffffff, 80));
        LinearLayout.LayoutParams ring = new LinearLayout.LayoutParams(dp(124), dp(124));
        ring.setMargins(0, dp(19), 0, dp(16));
        hero.addView(frame, ring);
        View button = new View(this) {
            final Paint pen = new Paint(Paint.ANTI_ALIAS_FLAG);
            @Override protected void onDraw(Canvas canvas) {
                float mid = getWidth() / 2f, radius = dp(19);
                pen.setStrokeCap(Paint.Cap.ROUND);
                pen.setStrokeWidth(dp(4));
                pen.setColor(0xff164148);
                pen.setStyle(Paint.Style.STROKE);
                canvas.drawArc(mid-radius,mid-radius,mid+radius,mid+radius,-55,290,false,pen);
                canvas.drawLine(mid, mid-dp(22), mid,mid-dp(3),pen);
            }
        };
        button.setBackground(touch(connected ? 0xff91efc9 : 0xffeff9f7, 56));
        button.setContentDescription(connected ? "断开" : "starting".equals(lastState) ? "取消连接" : "连接");
        button.setEnabled(!switching && !"stopping".equals(lastState) && (active() || (!busy && library != null)));
        button.setAlpha(button.isEnabled() ? 1f : .58f);
        button.setOnClickListener(v -> power());
        frame.addView(button, new FrameLayout.LayoutParams(dp(102), dp(102), Gravity.CENTER));
        if (connected) {
            traffic = text("", 15, MINT, false);
            traffic.setGravity(Gravity.CENTER);
            traffic.setPadding(0, 0, 0, dp(14));
            hero.addView(traffic);
        }

        String selected = selection == null ? "" : selection;
        String current = selected.startsWith("target:") ? name(selected.substring(7)) : name(selected);
        hero.addView(entry(library == null ? (busy ? "正在读取配置" : "无法读取配置") : current,
                captions.getOrDefault(selection, ""), busy || transitioning() ? "" : "切换", true,
                library == null ? null : v -> choose(null)));
        add(hero, 14);
        renderFailure();
        if (library == null) return;
        if (active()) {
            networkInfo = text("", 15, SUB, false);
            add(networkInfo, 14);
            login = loginEntry();
            enterprise = entry("完成 VPN 认证", "", "继续", false, v -> authentication());
            add(login, 10);
            add(enterprise, 10);
        }
        LinkedHashMap<String, JSONObject> groups = new LinkedHashMap<>();
        if (selected.startsWith("target:")) collectGroups(selected.substring(7), groups);
        else if (selected.startsWith("scenario:")) {
            JSONObject scenario = find("scenarios", selected.substring(9));
            if (scenario != null) {
                collectGroups(scenario.optString("final_line_id"), groups);
                JSONArray rules = scenario.optJSONArray("rules");
                for (int i = 0; rules != null && i < rules.length(); i++) {
                    JSONObject rule = rules.optJSONObject(i);
                    if (rule.optBoolean("enabled", true)) collectGroups(rule.optString("line_id"), groups);
                }
            }
        }
        if (!groups.isEmpty()) add(text("当前线路组", 19, INK, true), 22);
        for (JSONObject group : groups.values()) {
            boolean auto = "urltest".equals(group.optString("mode"));
            JSONArray members = ProfileStore.members(library, group);
            String member = currentMember(group, members);
            LinearLayout groupRow = entry(displayName("groups", group), auto ? "自动测速  ·  " + members.length() + " 条线路" : name(member),
                    auto ? "查看" : "切换", false, v -> {
                        if (auto) groupMembers(group);
                        else choose(group);
                    });
            if (connected) groupNotes.put(group.optString("id"), groupRow.findViewById(android.R.id.text2));
            add(groupRow, 9);
        }
        add(entry("场景与线路", items("scenarios").length() + " 个场景  ·  " + items("lines").length() + " 条线路",
                "管理", false, v -> selectPage(1)), 18);
        refreshCounters();
    }

    private String bytes(long value) { return Formatter.formatShortFileSize(this, Math.max(0L, value)); }

    void signIn(String id) {
        edit(() -> {
            failure = null;
            TunnelService.loginTailscale(this, id);
            selectPage(0);
        });
    }

    private LinearLayout loginEntry() {
        return entry("登录 Tailscale", "", "打开浏览器", false, v -> {
            Uri uri = Uri.parse(TunnelService.tailscaleURL);
            if (!"https".equalsIgnoreCase(uri.getScheme()) || uri.getHost() == null || uri.getUserInfo() != null) {
                tell("登录链接已过期，请重试");
                return;
            }
            try { startActivity(new Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE)); }
            catch (RuntimeException e) { tell("无法打开浏览器"); }
        });
    }

    // Keep the scroll position, focus and open dialogs intact as runtime counters change.
    private void refreshCounters() {
        main.removeCallbacks(updateCounters);
        dismissExpiredAuth();
        if (!visible || page == 1) return;
        testRefreshers.values().forEach(Runnable::run);
        if (networkInfo != null) {
            String status = (TunnelService.networkStatus + "\n" + TunnelService.endpointStatus).trim();
            if ("login".equals(lastState)) {
                if (!TunnelService.networkStatus.isEmpty()) status = TunnelService.networkStatus;
                else if (status.isEmpty()) status = "正在准备登录…";
            }
            networkInfo.setText(status);
            networkInfo.setVisibility(status.isEmpty() ? View.GONE : View.VISIBLE);
            login.setVisibility(TunnelService.tailscaleURL.isEmpty() ? View.GONE : View.VISIBLE);
            if (enterprise != null) enterprise.setVisibility(TunnelService.challenge == null ? View.GONE : View.VISIBLE);
        }
        if (traffic != null) {
            traffic.setVisibility(TunnelService.trafficAvailable ? View.VISIBLE : View.GONE);
            traffic.setText("↓  " + bytes(TunnelService.download) + "/s      ↑  " + bytes(TunnelService.upload) + "/s");
        }
        if (diagnostic != null) {
            String summary = TunnelService.diagnostic;
            if (TunnelService.trafficAvailable) summary = "下载 " + bytes(TunnelService.downloadTotal)
                    + "  ·  上传 " + bytes(TunnelService.uploadTotal) + "\n" + summary;
            diagnostic.setText(summary.trim());
            diagnostic.setVisibility(summary.trim().isEmpty() ? View.GONE : View.VISIBLE);
        }
        groupNotes.forEach((id, note) -> {
            String member = TunnelService.selectedMember(id);
            JSONObject group = find("groups", id);
            if (group == null || note == null || member.isEmpty()) return;
            String mode = "urltest".equals(group.optString("mode")) ? "自动测速  ·  " : "";
            note.setText(mode + name(member) + delay(member));
        });
        if (active()) main.postDelayed(updateCounters, 1000);
    }

    private String delay(String member) {
        int ms = TunnelService.delayMillis(member);
        return ms <= 0 ? "  ·  暂无结果" : "  ·  " + ms + " ms";
    }

    private String currentMember(JSONObject group, JSONArray members) {
        String selected = group.optString("selected");
        if ("connected".equals(TunnelService.state)) {
            String live = TunnelService.selectedMember(group.optString("id"));
            if (!live.isEmpty()) selected = live;
        }
        for (int i = 0; i < members.length(); i++) if (selected.equals(members.optString(i))) return selected;
        return members.optString(0);
    }

    private void collectGroups(String target, Map<String, JSONObject> selected) {
        if (selected.containsKey(target)) return;
        JSONObject group = find("groups", target);
        if (group == null) return;
        selected.put(target, group);
        JSONArray members = ProfileStore.members(library, group);
        if ("selector".equals(group.optString("mode"))) collectGroups(currentMember(group, members), selected);
    }

    private void groupMembers(JSONObject group) {
        JSONArray members = ProfileStore.members(library, group);
        ArrayList<String> ids = new ArrayList<>();
        for (int i = 0; i < members.length(); i++) ids.add(members.optString(i));
        String groupID = group.optString("id");
        ArrayAdapter<String> labels = new ArrayAdapter<>(this, android.R.layout.simple_list_item_1);
        Runnable fill = () -> {
            String current = TunnelService.selectedMember(groupID);
            labels.setNotifyOnChange(false);
            labels.clear();
            for (String id : ids) {
                labels.add((id.equals(current) ? "✓  " : "") + name(id) + delay(id));
            }
            labels.notifyDataSetChanged();
        };
        fill.run();
        AlertDialog.Builder builder = new AlertDialog.Builder(this).setTitle(displayName("groups", group))
                .setAdapter(labels, null).setNegativeButton("关闭", null);
        boolean connected = "connected".equals(TunnelService.state);
        if (connected) builder.setPositiveButton("测速", null);
        AlertDialog dialog = show(builder.create());
        if (connected) testButton(dialog, groupID, ids, fill);
    }

    // libbox acknowledges a request before running the batch. Keep watching its group
    // snapshots for as long as the dialog is visible, even after the retry cooldown.
    private void testButton(AlertDialog dialog, String groupID, List<String> ids, Runnable fill) {
        Button test = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        if (test == null) return;
        int[] previous = new int[ids.size()];
        String[] member = {null};
        Runnable refresh = () -> {
            if (!dialog.isShowing()) return;
            long remaining = nextGroupTest.getOrDefault(groupID, 0L) - SystemClock.elapsedRealtime();
            test.setEnabled(remaining <= 0 && "connected".equals(TunnelService.state));
            test.setText(remaining > 0 ? "再测（" + ((remaining + 999) / 1000) + " 秒）" : "测速");
            String current = TunnelService.selectedMember(groupID);
            boolean changed = !current.equals(member[0]);
            member[0] = current;
            for (int i = 0; i < previous.length; i++) {
                int ms = TunnelService.delayMillis(ids.get(i));
                changed |= previous[i] != ms;
                previous[i] = ms;
            }
            if (changed) fill.run();
        };
        testRefreshers.put(dialog, refresh);
        refresh.run();
        test.setOnClickListener(v -> {
            long now = SystemClock.elapsedRealtime();
            if (!"connected".equals(TunnelService.state) || nextGroupTest.getOrDefault(groupID, 0L) > now) return;
            nextGroupTest.put(groupID, now + 20_000);
            refresh.run();
            worker.execute(() -> {
                try { TunnelService.testGroup(groupID); }
                catch (Exception e) { runOnUiThread(() -> {
                    nextGroupTest.remove(groupID);
                    if (visible && !isDestroyed()) {
                        testRefreshers.values().forEach(Runnable::run);
                        tell("无法提交测速，请检查连接");
                    }
                }); }
            });
        });
    }

    private void renderFailure() {
        String issue = failure != null ? failure : "error".equals(lastState) ? TunnelService.error : null;
        if (!TextUtils.isEmpty(issue)) {
            TextView error = text(issue, 15, RED, false);
            error.setTextIsSelectable(true);
            add(error, 14);
        }
        if (library == null && !busy) {
            add(entry("重新读取配置", "", "重试", false, v -> runStore(() -> null)), 14);
        }
    }

    private void renderConfiguration() {
        add(text("我的配置", 19, INK, true), 21);
        ConfigEditor editor = new ConfigEditor(this);
        String[] types = {"scenarios", "lines", "groups", "rule_sets"};
        String[] titles = {"场景", "线路", "线路组", "规则集"};
        for (int i = 0; i < types.length; i++) {
            String type = types[i], title = titles[i];
            int count = items(type).length();
            add(entry(title, "", count == 0 ? "＋ 新建" : count + "   ›", false, v -> {
                if (count == 0) edit(() -> editor.create(type));
                else editor.list(type, title, null);
            }), 9);
        }
        JSONArray sources = items("sources");
        add(text("来源", 19, INK, true), 21);
        if (sources.length() == 0) {
            add(entry("导入线路", "从文件、订阅链接或文本添加", "›", false,
                    v -> edit(() -> importDialog(null))), 10);
        }
        Map<String, Integer> counts = new HashMap<>();
        JSONArray lines = items("lines");
        for (int i = 0; i < lines.length(); i++) {
            String id = lines.optJSONObject(i).optString("source_id");
            counts.put(id, counts.getOrDefault(id, 0) + 1);
        }
        for (int i = 0; i < sources.length(); i++) {
            JSONObject source = sources.optJSONObject(i);
            JSONArray warnings = source.optJSONArray("import_warnings");
            String subtitle = (source.optString("url").isEmpty() ? "文本" : "订阅") + "  ·  "
                    + counts.getOrDefault(source.optString("id"), 0) + " 条线路";
            if (warnings != null && warnings.length() > 0) subtitle += "  ·  " + warnings.length() + " 条警告";
            add(entry(source.optString("name"), subtitle, "›", false, v -> sourceInfo(source)), 10);
        }
    }

    void edit(Runnable action) {
        if (busy) tell("请稍候");
        else if ("login".equals(TunnelService.state)) tell("请先结束登录");
        else if (active()) tell("请先断开连接");
        else action.run();
    }

    private void choose(JSONObject group) {
        if (busy || transitioning() || "login".equals(TunnelService.state)) { tell("请稍候"); return; }
        ArrayList<String> ids = new ArrayList<>(), choices = new ArrayList<>();
        String selected;
        if (group != null) {
            JSONArray members = ProfileStore.members(library, group);
            selected = currentMember(group, members);
            for (int i = 0; i < members.length(); i++) {
                ids.add(members.optString(i));
                choices.add(name(members.optString(i)) + delay(members.optString(i)));
            }
        } else {
            selected = selection;
            for (String field : new String[]{"scenarios", "groups", "lines"}) {
                JSONArray objects = items(field);
                boolean scene = field.equals("scenarios");
                for (int i = 0; i < objects.length(); i++) {
                    JSONObject item = objects.optJSONObject(i);
                    if (!item.optBoolean("enabled", true)) continue;
                    ids.add((scene ? "scenario:" : "target:") + item.optString("id"));
                    choices.add((scene ? "场景" : field.equals("groups") ? "全局组" : "全局") + "  ·  " + displayName(field, item));
                }
            }
        }
        if (ids.isEmpty()) { tell("暂无可用线路"); return; }
        String current = selected;
        ArrayAdapter<String> adapter = new ArrayAdapter<>(this, android.R.layout.simple_list_item_single_choice, new ArrayList<>(choices));
        AlertDialog.Builder builder = new AlertDialog.Builder(this)
                .setTitle(group == null ? "选择场景或全局出口" : displayName("groups", group))
                .setSingleChoiceItems(adapter, ids.indexOf(selected), null)
                .setNegativeButton("取消", null);
        boolean canTest = group != null && "connected".equals(TunnelService.state);
        if (canTest) builder.setPositiveButton("测速", null);
        AlertDialog dialog = builder.create();
        ArrayList<String> filtered = new ArrayList<>(ids);
        EditText search = choices.size() > 9 ? field("搜索名称", false) : null;
        Runnable fill = () -> {
            String query = search == null ? "" : search.getText().toString().trim().toLowerCase(Locale.ROOT);
            filtered.clear();
            adapter.setNotifyOnChange(false);
            adapter.clear();
            for (int i = 0; i < ids.size(); i++) {
                String label = group == null ? choices.get(i) : name(ids.get(i)) + delay(ids.get(i));
                String searchable = group == null ? label : name(ids.get(i));
                if (searchable.toLowerCase(Locale.ROOT).contains(query)) {
                    filtered.add(ids.get(i));
                    adapter.add(label);
                }
            }
            adapter.notifyDataSetChanged();
            dialog.getListView().clearChoices();
            if (filtered.contains(current)) dialog.getListView().setItemChecked(filtered.indexOf(current), true);
        };
        if (search != null) {
            dialog.setCustomTitle(search);
            search.addTextChangedListener(new TextWatcher() {
                public void beforeTextChanged(CharSequence s,int a,int b,int c) {}
                public void onTextChanged(CharSequence s,int a,int b,int c) {}
                public void afterTextChanged(Editable s) { fill.run(); }
            });
        }
        show(dialog);
        if (search != null) {
            // AlertDialog checks only the content view for editors, not a custom title.
            dialog.getWindow().clearFlags(WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM);
            dialog.getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_HIDDEN);
        }
        if (canTest) testButton(dialog, group.optString("id"), ids, fill);
        dialog.getListView().setOnItemClickListener((parent, view, position, id) -> {
            if (position < 0 || position >= filtered.size()) return;
            String key = filtered.get(position);
            dialog.dismiss();
            if (current.equals(key)) return;
            Operation change = () -> {
                if (group == null) ProfileStore.select(this, key);
                else ProfileStore.chooseMember(this, group.optString("id"), key);
                return null;
            };
            if (busy || transitioning()) { tell("请稍候"); return; }
            if (!active()) {
                runStore(change);
                return;
            }
            if (group != null) {
                String groupID = group.optString("id");
                runStore(() -> {
                    TunnelService.selectMember(groupID, key);
                    try { return change.run(); }
                    catch (Exception e) {
                        try { TunnelService.selectMember(groupID, current); }
                        catch (Exception rollback) { throw new IOException("保存失败，运行中的线路已变化，请断开后重试"); }
                        throw new IOException("未能保存，已切回原线路");
                    }
                });
                return;
            }
            String target = choices.get(ids.indexOf(key));
            show(new AlertDialog.Builder(this).setTitle("切换到「" + target + "」？")
                    .setMessage("将断开当前连接，切换后自动重连。")
                    .setNegativeButton("取消", null)
                    .setPositiveButton("切换", (d, which) -> runStore(change, true))
                    .create());
        });
    }

    EditText field(String hint, boolean multi) {
        EditText input = new EditText(this);
        input.setHint(hint);
        input.setTextSize(16);
        input.setSingleLine(!multi);
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS |
                (multi ? InputType.TYPE_TEXT_FLAG_MULTI_LINE | InputType.TYPE_TEXT_VARIATION_URI : 0));
        input.setImeOptions(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING);
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        input.setSaveEnabled(false);
        input.setPadding(dp(12), dp(14), dp(12), dp(14));
        input.setBackground(solid(0xffeff3f2, 12));
        input.setGravity(Gravity.TOP | Gravity.START);
        if (multi) { input.setMinLines(4); input.setMaxLines(7); }
        return input;
    }

    private void importDialog(String updatingID) {
        LinearLayout inputs = column();
        inputs.setPadding(dp(22), dp(15), dp(22), 0);
        EditText content = field("HTTPS 订阅链接、节点链接或配置文本", true);
        EditText sourceName = field("来源名称（可选）", false);
        inputs.addView(content);
        inputs.addView(new Space(this), 1, dp(10));
        CheckBox linesOnly = new CheckBox(this);
        linesOnly.setText("仅导入线路");
        if (updatingID == null) {
            inputs.addView(sourceName);
            inputs.addView(linesOnly);
        } else {
            content.setHint("新的节点链接或配置文本");
        }
        ScrollView scroll = new ScrollView(this);
        scroll.addView(inputs);
        AlertDialog dialog = new AlertDialog.Builder(this).setTitle(updatingID == null ? "导入线路" : "更新来源").setView(scroll)
                .setNeutralButton("选择文件", null)
                .setNegativeButton("取消", null).setPositiveButton(updatingID == null ? "导入" : "更新", null).create();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.setCanceledOnTouchOutside(false);
        show(dialog);
        dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(v -> {
            // Some file providers report YAML and TXT as generic binary documents.
            Intent picker = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*");
            try {
                startActivityForResult(picker, REQUEST_DOCUMENT);
                documentDialog = dialog;
                documentSource = sourceName.getText().toString().trim();
                documentLinesOnly = linesOnly.isChecked();
                replacementID = updatingID;
            } catch (ActivityNotFoundException | SecurityException e) {
                tell("无法打开文件选择器，请粘贴配置内容");
            }
        });
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String body = content.getText().toString().trim(), title = sourceName.getText().toString().trim();
            if (body.isEmpty()) { content.setError("请填写链接或内容"); return; }
            boolean only = linesOnly.isChecked();
            requestImport(dialog, updatingID, title, body, only);
        });
    }

    private void sourceInfo(JSONObject source) {
        String id = source.optString("id");
        JSONArray warnings = source.optJSONArray("import_warnings");
        boolean linked = !source.optString("url").isEmpty();
        ConfigEditor editor = new ConfigEditor(this);
        ArrayList<String> actions = new ArrayList<>();
        actions.add("查看线路");
        if (warnings != null && warnings.length() > 0) actions.add("查看警告");
        actions.add(linked ? "刷新订阅" : "从文件或文本更新");
        actions.add("重命名");
        actions.add("删除来源");
        show(new AlertDialog.Builder(this).setTitle(source.optString("name"))
                .setItems(actions.toArray(new String[0]), (d, index) -> {
                    switch (actions.get(index)) {
                        case "查看线路": editor.list("lines", "线路", id); break;
                        case "查看警告":
                            StringBuilder details = new StringBuilder();
                            for (int i = 0; i < warnings.length(); i++) {
                                details.append("•  ").append(warnings.optString(i)).append("\n\n");
                            }
                            AlertDialog dialog = new AlertDialog.Builder(this).setTitle("导入警告")
                                    .setMessage(details.toString().trim()).setPositiveButton("关闭", null).create();
                            dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
                            show(dialog);
                            break;
                        case "刷新订阅": edit(() -> runStore(() -> ProfileStore.refresh(this, id))); break;
                        case "从文件或文本更新": edit(() -> importDialog(id)); break;
                        case "重命名": edit(() -> editor.open("sources", source)); break;
                        case "删除来源": editor.remove("sources", source); break;
                    }
                }).setNegativeButton("取消", null).create());
    }

    private void renderSettings() {
        diagnostic = text("", 15, SUB, false);
        add(diagnostic, 16);
        refreshCounters();
        if (library != null) {
            String selected = selection == null ? "" : selection;
            String label = selected.startsWith("target:") ? name(selected.substring(7)) : name(selected);
            add(entry("分流测试", label, "›", false, v -> explain()), 18);
            add(entry("网络与 DNS", "IPv6、远端 DNS", "›", false, v -> edit(() -> new ConfigEditor(this)
                    .settings(library.optJSONObject("settings") == null ? new JSONObject() : library.optJSONObject("settings")))), 10);
        }
        add(text("系统", 19, INK, true), 22);
        add(entry("VPN 设置", "管理连接及系统授权", "›", false, v -> systemSettings(new Intent(Settings.ACTION_VPN_SETTINGS))), 9);
        add(entry("通知", "VPN 连接状态", "›", false, v -> systemSettings(new Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, getPackageName()))), 9);
        add(text("应用", 19, INK, true), 22);
        add(entry("关于 XDial", "Android · ARM64", "›", false, v -> show(new AlertDialog.Builder(this)
                .setTitle("XDial " + appVersion())
                .setMessage("基于 sing-box 1.14.8 和 SFA。\n\n© 2022 nekohasekai · GPL v3 或更新版本")
                .setPositiveButton("关闭", null).create())), 9);
        add(entry("清除本机配置", "", "›", false, v -> edit(() -> show(new AlertDialog.Builder(this)
                .setTitle("清除本机配置？").setMessage("将永久删除这台设备上的全部配置和凭据，请先保留原始订阅。")
                .setNegativeButton("取消", null)
                .setPositiveButton("清除", (d,i) -> edit(() -> runStore(() -> {
                    ProfileStore.clear(this);
                    return "配置已清除";
                }))).create()))), 9);
    }

    private String appVersion() {
        try {
            return getPackageManager().getPackageInfo(getPackageName(), 0).versionName;
        } catch (PackageManager.NameNotFoundException ignored) {
            return "";
        }
    }

    private void systemSettings(Intent intent) {
        try { startActivity(intent); }
        catch (RuntimeException e) { tell("请在系统设置中打开对应选项"); }
    }

    private void explain() {
        LinearLayout layout = column();
        layout.setPadding(dp(20), dp(12), dp(20), 0);
        EditText target = field("输入网址或 IP，如 example.com", false);
        layout.addView(target);
        TextView message = text("", 15, INK, false);
        message.setPadding(0, dp(14), 0, 0);
        layout.addView(message);
        ScrollView scroll = new ScrollView(this);
        scroll.addView(layout);
        AlertDialog dialog = show(new AlertDialog.Builder(this).setTitle("分流测试")
                .setView(scroll).setPositiveButton("测试", null).setNegativeButton("关闭", null).create());
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(button -> {
            String value = target.getText().toString().trim();
            if (value.isEmpty()) { target.setError("请填写网址或 IP"); return; }
            button.setEnabled(false);
            message.setText("正在测试…");
            worker.execute(() -> {
                String result;
                try {
                    JSONObject answer = ProfileStore.explain(this, value);
                    JSONArray remote = answer.optJSONArray("candidate_remote_rule_set_names");
                    result = "出口  ·  " + answer.optString("selected_line_name") + "\n\n"
                            + answer.optString("matched_reason") + "\n" + answer.optString("dns_perspective")
                            + (remote == null || remote.length() == 0 ? "" : "\n\n远程规则集可能优先匹配，以实际连接为准。");
                } catch (Exception e) { result = "无法测试，请检查网址、IP 或当前配置"; }
                String output = result;
                runOnUiThread(() -> {
                    if (!isDestroyed() && dialog.isShowing()) {
                        button.setEnabled(true);
                        message.setText(output);
                    }
                });
            });
        });
    }

    private void authentication() {
        TunnelService.Challenge challenge = TunnelService.challenge;
        if (challenge == null) { tell("认证请求已失效"); return; }
        LinearLayout form = column();
        form.setPadding(dp(20), dp(12), dp(20), dp(8));
        if (!challenge.message.isEmpty()) form.addView(text(challenge.message, 15, SUB, false));
        Map<String, java.util.function.Supplier<String>> fields = new LinkedHashMap<>();
        for (TunnelService.Field field : challenge.fields) {
            TextView label = text(field.label, 14, SUB, false);
            label.setPadding(0, dp(12), 0, dp(4));
            form.addView(label);
            if ("select".equals(field.kind) && !field.options.isEmpty()) {
                ArrayList<String> keys = new ArrayList<>(field.options.keySet());
                Spinner choices = new Spinner(this);
                choices.setAdapter(new ArrayAdapter<>(this, android.R.layout.simple_spinner_dropdown_item,
                        new ArrayList<>(field.options.values())));
                choices.setSelection(Math.max(0, keys.indexOf(field.value)));
                form.addView(choices);
                fields.put(field.key, () -> {
                    int i = choices.getSelectedItemPosition();
                    return i >= 0 && i < keys.size() ? keys.get(i) : field.value;
                });
            } else {
                EditText input = field("", false);
                input.setSaveEnabled(false);
                input.setContentDescription(field.label);
                if ("password".equalsIgnoreCase(field.kind)) {
                    input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
                } else input.setText(field.value);
                form.addView(input);
                fields.put(field.key, () -> input.getText().toString());
            }
        }
        ScrollView scroll = new ScrollView(this);
        scroll.addView(form);
        AlertDialog dialog = new AlertDialog.Builder(this).setTitle("VPN 认证").setView(scroll)
                .setNegativeButton("取消认证", (d, which) -> submitChallenge(challenge, null))
                .setPositiveButton("提交", (d, which) -> {
                    Map<String, String> values = new LinkedHashMap<>();
                    fields.forEach((key, reader) -> values.put(key, reader.get()));
                    submitChallenge(challenge, values);
                }).create();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.setCanceledOnTouchOutside(false);
        authRequest = challenge;
        authDialog = show(dialog);
    }

    private void submitChallenge(TunnelService.Challenge challenge, Map<String, String> values) {
        worker.execute(() -> {
            try { TunnelService.answer(challenge, values); }
            catch (Exception e) { runOnUiThread(() -> tell("认证请求未完成，请重试")); }
            finally { if (values != null) values.clear(); }
        });
    }

    LinearLayout entry(String title, String subtitle, String control, boolean dark, View.OnClickListener tap) {
        LinearLayout line = row(), texts = column();
        line.setPadding(dp(16), dp(14), dp(16), dp(14));
        TextView titleView = text(title, 17, dark ? WHITE : INK, true);
        titleView.setMaxLines(2);
        titleView.setEllipsize(TextUtils.TruncateAt.END);
        texts.addView(titleView);
        if (!subtitle.isEmpty()) {
            TextView note = text(subtitle, 13, dark ? 0xffc3d6d9 : SUB, false);
            note.setId(android.R.id.text2);
            note.setPadding(0, dp(4), 0, 0);
            texts.addView(note);
        }
        line.addView(texts, weight());
        if (!control.isEmpty()) {
            TextView next = text(control, "›".equals(control) ? 24 : 14, dark ? MINT : SUB, false);
            next.setPadding(dp(10), 0, 0, 0);
            line.addView(next);
        }
        line.setBackground(touch(dark ? 0x14ffffff : WHITE, 16));
        if (tap != null) line.setOnClickListener(tap);
        return line;
    }
    int dp(int n) { return Math.round(getResources().getDisplayMetrics().density * n); }
    private GradientDrawable solid(int color, int radius) {
        GradientDrawable box = new GradientDrawable();
        box.setColor(color);
        box.setCornerRadius(dp(radius));
        return box;
    }
    private Drawable touch(int color, int radius) {
        return new RippleDrawable(android.content.res.ColorStateList.valueOf(0x30649c98), solid(color, radius), solid(WHITE, radius));
    }
    LinearLayout column() {
        LinearLayout v = new LinearLayout(this);
        v.setOrientation(LinearLayout.VERTICAL);
        return v;
    }
    private LinearLayout row() {
        LinearLayout v = new LinearLayout(this);
        v.setGravity(Gravity.CENTER_VERTICAL);
        return v;
    }
    private LinearLayout.LayoutParams weight() { return new LinearLayout.LayoutParams(0, WRAP_CONTENT, 1); }
    private TextView text(String label, int size, int color, boolean bold) {
        TextView v = new TextView(this);
        v.setText(label);
        v.setTextSize(size);
        v.setTextColor(color);
        if (bold) v.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        return v;
    }
    private void add(View v, int top) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT);
        params.topMargin = dp(top);
        body.addView(v, params);
    }
}
