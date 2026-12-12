package com.kafeifei.xdial;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.graphics.drawable.*;
import android.net.VpnService;
import android.os.*;
import android.view.ViewOutlineProvider;
import android.text.*;
import android.view.*;
import android.view.inputmethod.EditorInfo;
import android.widget.*;

import org.json.*;
import java.io.IOException;
import java.util.*;
import java.util.concurrent.Executors;
import java.util.concurrent.ExecutorService;

import static android.view.ViewGroup.LayoutParams.MATCH_PARENT;
import static android.view.ViewGroup.LayoutParams.WRAP_CONTENT;

/** Native host for the shared XDial library and the Android VPN service. */
public final class MainActivity extends Activity {
    private static final int INK = 0xff162d36, SUB = 0xff52696e, TEAL = 0xff195e62,
            MINT = 0xffd8f6e8, WHITE = Color.WHITE, RED = 0xff9e402f;
    private static final int REQUEST_VPN = 71;
    private static final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private LinearLayout body;
    private JSONObject library;
    private String selection, lastState, failure;
    private boolean busy, visible;
    private final Map<String, String> names = new HashMap<>();
    private final BroadcastReceiver updates = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) { sync(); }
    };

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        if (Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            scroll.setOnApplyWindowInsetsListener((v, insets) -> {
                Insets safe = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                v.setPadding(safe.left, safe.top, safe.right, safe.bottom);
                return insets;
            });
        }
        body = column();
        body.setPadding(dp(20), dp(12), dp(20), dp(28));
        scroll.addView(body);
        setContentView(scroll);
    }

    @Override protected void onStart() {
        super.onStart();
        visible = true;
        IntentFilter filter = new IntentFilter(getPackageName() + ".STATE");
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(updates, filter, RECEIVER_NOT_EXPORTED);
        else registerReceiver(updates, filter);
        if (!busy) runStore(() -> null);
    }

    @Override protected void onStop() {
        visible = false;
        unregisterReceiver(updates);
        main.removeCallbacksAndMessages(null);
        super.onStop();
    }

    private void sync() {
        if (!visible) return;
        if (!TunnelService.state.equals(lastState)) render();
        main.removeCallbacks(check);
        if (transitioning()) main.postDelayed(check, 350);
    }
    private final Runnable check = this::sync;
    private boolean transitioning() {
        return "starting".equals(TunnelService.state) || "stopping".equals(TunnelService.state);
    }
    private boolean active() {
        return transitioning() || "connected".equals(TunnelService.state);
    }
    private void tell(String message) { Toast.makeText(this, message, Toast.LENGTH_LONG).show(); }

    @FunctionalInterface private interface Operation { String run() throws Exception; }
    private void runStore(Operation operation) {
        if (busy) return;
        busy = true;
        render();
        worker.execute(() -> {
            String notice = null, issue = null;
            JSONObject data = null;
            try {
                notice = operation.run();
                data = ProfileStore.read(this);
                data.remove("credentials");
            } catch (Exception e) {
                issue = e instanceof IOException ? e.getMessage() : "配置操作失败，请重试";
            }
            String result = notice, error = issue;
            JSONObject snapshot = data;
            runOnUiThread(() -> {
                if (isDestroyed()) return;
                busy = false;
                failure = error;
                if (snapshot != null) {
                    library = snapshot.optJSONObject("library");
                    selection = snapshot.optString("selection");
                }
                render();
                if (result != null && visible) tell(result);
            });
        });
    }

    private void power() {
        if (transitioning()) return;
        if (active()) {
            TunnelService.disconnect(this);
        } else if (!busy && library != null) {
            try {
                Intent request = VpnService.prepare(this);
                if (request != null) startActivityForResult(request, REQUEST_VPN);
                else startTunnel();
            } catch (RuntimeException e) { tell("系统未允许使用 VPN"); }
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
        if (request != REQUEST_VPN) return;
        if (code == RESULT_OK) startTunnel();
        else tell("没有获得 VPN 授权");
    }

    private JSONArray items(String key) {
        JSONArray list = library == null ? null : library.optJSONArray(key);
        return list == null ? new JSONArray() : list;
    }
    private String name(String id) { return names.getOrDefault(id, "不可用"); }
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
        lastState = TunnelService.state;
        boolean connected = "connected".equals(lastState);
        body.removeAllViews();
        names.clear();
        names.put("direct", "直连");
        names.put("block", "阻断");
        Map<String, String> captions = new HashMap<>();
        for (String type : new String[]{"lines","groups","scenarios"}) {
            JSONArray list = items(type);
            for (int i = 0; i < list.length(); i++) {
                JSONObject item = list.optJSONObject(i);
                String id = item.optString("id");
                boolean scene = type.equals("scenarios");
                names.put(scene ? "scenario:" + id : id, item.optString("name"));
                captions.put(scene ? "scenario:" + id : "target:" + id, scene
                        ? sceneDescription(item)
                        : type.equals("groups") ? "全局  ·  线路组" : "全局  ·  " + item.optString("type").toUpperCase(Locale.ROOT));
            }
        }
        LinearLayout bar = row();
        ImageView icon = new ImageView(this);
        icon.setImageResource(R.drawable.dial);
        icon.setBackground(solid(TEAL, 9));
        icon.setOutlineProvider(ViewOutlineProvider.BACKGROUND);
        icon.setClipToOutline(true);
        bar.addView(icon, dp(34), dp(34));
        TextView title = text("XDial", 24, INK, true);
        title.setPadding(dp(10), 0, 0, 0);
        bar.addView(title, weight());
        TextView menu = text("•••", 19, INK, true);
        menu.setContentDescription("更多操作");
        menu.setGravity(Gravity.CENTER);
        menu.setBackground(touch(Color.TRANSPARENT, 24));
        menu.setOnClickListener(this::more);
        bar.addView(menu, dp(48), dp(48));
        add(bar, 0);

        LinearLayout hero = column();
        hero.setGravity(Gravity.CENTER_HORIZONTAL);
        hero.setPadding(dp(18), dp(28), dp(18), dp(18));
        hero.setBackground(new GradientDrawable(GradientDrawable.Orientation.TL_BR,
                connected ? new int[]{0xff124f4c,0xff1c3c40} : new int[]{0xff233e49,0xff142d35}));
        ((GradientDrawable) hero.getBackground()).setCornerRadius(dp(28));
        String status = connected ? "已连接" : "starting".equals(lastState) ? "正在连接" :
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
        button.setContentDescription(connected ? "断开" : "连接");
        button.setEnabled(!transitioning() && (connected || (!busy && library != null)));
        button.setAlpha(button.isEnabled() ? 1f : .58f);
        button.setOnClickListener(v -> power());
        frame.addView(button, new FrameLayout.LayoutParams(dp(102), dp(102), Gravity.CENTER));

        String selected = selection == null ? "" : selection;
        String current = selected.startsWith("target:") ? name(selected.substring(7)) : name(selected);
        hero.addView(entry(library == null ? (busy ? "正在读取配置" : "无法读取配置") : current,
                captions.getOrDefault(selection, ""), active() ? "" : "切换", true,
                library == null ? null : v -> edit(() -> choose(null))));
        add(hero, 14);
        String issue = failure != null ? failure : "error".equals(lastState) ? TunnelService.error : null;
        if (!TextUtils.isEmpty(issue)) {
            TextView error = text(issue, 15, RED, false);
            error.setTextIsSelectable(true);
            add(error, 14);
        }
        JSONArray sources = items("sources");
        LinearLayout head = row();
        head.addView(text("来源", 19, INK, true), weight());
        TextView action = text(busy ? "处理中…" : "＋ 导入", 15, TEAL, true);
        action.setGravity(Gravity.CENTER);
        action.setBackground(touch(0xffe1edeb, 24));
        action.setOnClickListener(v -> edit(this::importDialog));
        action.setEnabled(!busy && library != null);
        head.addView(action, dp(92), dp(46));
        add(head, 21);
        if (sources.length() == 0 && library != null) {
            add(entry("还没有线路", "导入订阅链接或粘贴节点，开始使用。", "›", false,
                    v -> edit(this::importDialog)), 10);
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
        JSONArray groups = items("groups");
        if (groups.length() > 0) add(text("线路组", 19, INK, true), 22);
        for (int i = 0; i < groups.length(); i++) {
            JSONObject group = groups.optJSONObject(i);
            boolean auto = "urltest".equals(group.optString("mode"));
            JSONArray members = ProfileStore.members(library, group);
            String member = group.optString("selected");
            if (member.isEmpty()) member = members.optString(0);
            add(entry(group.optString("name"), auto ? "自动测速" : name(member),
                    auto ? members.length() + " 条" : "›", false, auto ? null : v -> edit(() -> choose(group))), 9);
        }
    }

    private void edit(Runnable action) {
        if (busy) tell("请稍候");
        else if (active()) tell("请先断开连接");
        else action.run();
    }

    private void choose(JSONObject group) {
        ArrayList<String> ids = new ArrayList<>(), choices = new ArrayList<>();
        String selected;
        if (group != null) {
            JSONArray members = ProfileStore.members(library, group);
            selected = group.optString("selected");
            if (selected.isEmpty()) selected = members.optString(0);
            for (int i = 0; i < members.length(); i++) {
                ids.add(members.optString(i));
                choices.add(name(members.optString(i)));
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
                    choices.add((scene ? "场景" : field.equals("groups") ? "全局组" : "全局") + "  ·  " + item.optString("name"));
                }
            }
        }
        if (ids.isEmpty()) { tell("暂无可用线路"); return; }
        String current = selected;
        ArrayAdapter<String> adapter = new ArrayAdapter<>(this, android.R.layout.simple_list_item_single_choice, new ArrayList<>(choices));
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(group == null ? "选择场景或全局出口" : group.optString("name"))
                .setSingleChoiceItems(adapter, ids.indexOf(selected), null)
                .setNegativeButton("取消", null).create();
        ArrayList<String> filtered = new ArrayList<>(ids);
        if (choices.size() > 9) {
            EditText search = field("搜索名称", false);
            dialog.setCustomTitle(search);
            search.addTextChangedListener(new TextWatcher() {
                public void beforeTextChanged(CharSequence s,int a,int b,int c) {}
                public void onTextChanged(CharSequence s,int a,int b,int c) {}
                public void afterTextChanged(Editable s) {
                    String query = s.toString().trim().toLowerCase(Locale.ROOT);
                    filtered.clear();
                    adapter.clear();
                    for (int i = 0; i < ids.size(); i++) {
                        if (choices.get(i).toLowerCase(Locale.ROOT).contains(query)) {
                            filtered.add(ids.get(i));
                            adapter.add(choices.get(i));
                        }
                    }
                    dialog.getListView().clearChoices();
                    if (filtered.contains(current)) dialog.getListView().setItemChecked(filtered.indexOf(current), true);
                }
            });
        }
        dialog.show();
        dialog.getListView().setOnItemClickListener((parent, view, position, id) -> {
            String key = filtered.get(position);
            dialog.dismiss();
            if (current.equals(key)) return;
            edit(() -> runStore(() -> {
                if (group == null) ProfileStore.select(this, key);
                else ProfileStore.chooseMember(this, group.optString("id"), key);
                return null;
            }));
        });
    }

    private EditText field(String hint, boolean multi) {
        EditText input = new EditText(this);
        input.setHint(hint);
        input.setTextSize(16);
        input.setSingleLine(!multi);
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS |
                (multi ? InputType.TYPE_TEXT_FLAG_MULTI_LINE | InputType.TYPE_TEXT_VARIATION_URI : 0));
        input.setImeOptions(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING);
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        input.setPadding(dp(12), dp(14), dp(12), dp(14));
        input.setBackground(solid(0xffeff3f2, 12));
        input.setGravity(Gravity.TOP | Gravity.START);
        if (multi) { input.setMinLines(4); input.setMaxLines(7); }
        return input;
    }

    private void importDialog() {
        LinearLayout inputs = column();
        inputs.setPadding(dp(22), dp(15), dp(22), 0);
        EditText content = field("HTTPS 订阅链接、节点链接或配置文本", true);
        EditText sourceName = field("来源名称（可选）", false);
        inputs.addView(content);
        inputs.addView(new Space(this), 1, dp(10));
        inputs.addView(sourceName);
        ScrollView scroll = new ScrollView(this);
        scroll.addView(inputs);
        AlertDialog dialog = new AlertDialog.Builder(this).setTitle("导入线路").setView(scroll)
                .setNegativeButton("取消", null).setPositiveButton("导入", null).create();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String body = content.getText().toString().trim(), title = sourceName.getText().toString().trim();
            if (body.isEmpty()) { content.setError("请填写链接或内容"); return; }
            dialog.dismiss();
            edit(() -> runStore(() -> ProfileStore.add(this, title, body)));
        });
    }

    private void sourceInfo(JSONObject source) {
        String id = source.optString("id");
        JSONArray lines = items("lines"), warnings = source.optJSONArray("import_warnings");
        StringBuilder details = new StringBuilder();
        if (warnings != null && warnings.length() > 0) {
            for (int i = 0; i < warnings.length(); i++) details.append("⚠  ").append(warnings.optString(i)).append("\n\n");
        }
        for (int i = 0; i < lines.length(); i++) {
            JSONObject line = lines.optJSONObject(i);
            if (!id.equals(line.optString("source_id"))) continue;
            details.append(line.optString("name")).append("  ·  ").append(line.optString("type").toUpperCase(Locale.ROOT));
            if (!line.optBoolean("enabled", true)) details.append("  ·  已停用");
            details.append("\n");
        }
        AlertDialog.Builder builder = new AlertDialog.Builder(this).setTitle(source.optString("name"))
                .setMessage(details.toString().trim()).setNegativeButton("关闭", null);
        if (!source.optString("url").isEmpty()) {
            builder.setPositiveButton("刷新", (d, i) -> edit(() -> runStore(() -> ProfileStore.refresh(this, id))));
        }
        AlertDialog dialog = builder.create();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.show();
    }

    private void more(View anchor) {
        PopupMenu popup = new PopupMenu(this, anchor);
        popup.getMenu().add("关于 XDial").setOnMenuItemClickListener(item -> {
            new AlertDialog.Builder(this).setTitle("XDial 3.0.0 预览版")
                    .setMessage("Android · ARM64\n\n使用 XDial 的场景与订阅核心，网络服务基于 sing-box 1.14.8 和 SFA。\n\n© 2022 nekohasekai · GPL v3 或更新版本")
                    .setPositiveButton("关闭", null).show();
            return true;
        });
        popup.getMenu().add("清除本机配置…").setOnMenuItemClickListener(item -> {
            edit(() -> new AlertDialog.Builder(this).setTitle("清除本机配置？")
                    .setMessage("将删除这台设备上的全部来源、线路和密码。")
                    .setNegativeButton("取消", null)
                    .setPositiveButton("清除", (d,i) -> runStore(() -> { ProfileStore.clear(this); return "配置已清除"; }))
                    .show());
            return true;
        });
        popup.show();
    }

    private LinearLayout entry(String title, String subtitle, String control, boolean dark, View.OnClickListener tap) {
        LinearLayout line = row(), texts = column();
        line.setPadding(dp(16), dp(14), dp(16), dp(14));
        TextView titleView = text(title, 17, dark ? WHITE : INK, true);
        titleView.setMaxLines(2);
        titleView.setEllipsize(TextUtils.TruncateAt.END);
        texts.addView(titleView);
        if (!subtitle.isEmpty()) {
            TextView note = text(subtitle, 13, dark ? 0xffc3d6d9 : SUB, false);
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
    private int dp(int n) { return Math.round(getResources().getDisplayMetrics().density * n); }
    private GradientDrawable solid(int color, int radius) {
        GradientDrawable box = new GradientDrawable();
        box.setColor(color);
        box.setCornerRadius(dp(radius));
        return box;
    }
    private Drawable touch(int color, int radius) {
        return new RippleDrawable(android.content.res.ColorStateList.valueOf(0x30649c98), solid(color, radius), solid(WHITE, radius));
    }
    private LinearLayout column() {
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
