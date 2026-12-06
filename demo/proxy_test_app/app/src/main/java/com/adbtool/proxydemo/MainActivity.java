package com.adbtool.proxydemo;

import android.app.Activity;
import android.graphics.Color;
import android.graphics.Typeface;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.io.BufferedReader;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.io.PrintWriter;
import java.io.StringWriter;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class MainActivity extends Activity {

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());

    private TextView proxyStatusView;
    private EditText urlInput;
    private TextView resultView;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setFitsSystemWindows(true);
        root.setPadding(dp(16), dp(16), dp(16), dp(16));
        root.setBackgroundColor(Color.parseColor("#F5F7FA"));

        TextView title = new TextView(this);
        title.setText("ADB Tool Proxy Test Demo");
        title.setTextSize(20);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setTextColor(Color.parseColor("#111827"));
        root.addView(title);

        TextView subtitle = new TextView(this);
        subtitle.setText("Trusts: system CA + bundled company_ca ONLY (ignores user CA)");
        subtitle.setTextSize(12);
        subtitle.setTextColor(Color.parseColor("#4B5563"));
        subtitle.setPadding(0, dp(4), 0, dp(10));
        root.addView(subtitle);

        proxyStatusView = new TextView(this);
        proxyStatusView.setTextSize(13);
        proxyStatusView.setTypeface(Typeface.MONOSPACE);
        proxyStatusView.setBackgroundColor(Color.parseColor("#E0F2FE"));
        proxyStatusView.setTextColor(Color.parseColor("#0C4A6E"));
        proxyStatusView.setPadding(dp(10), dp(8), dp(10), dp(8));
        root.addView(proxyStatusView);
        refreshProxyInfo();

        // Quick action row 1
        LinearLayout row1 = makeButtonRow();
        row1.addView(makeActionButton("HTTP GET", v ->
                sendRequest("GET", "http://httpbin.org/get?from=adb_tool_demo", null)));
        row1.addView(makeActionButton("HTTPS GET", v ->
                sendRequest("GET", "https://httpbin.org/get?from=adb_tool_demo", null)));
        root.addView(row1);

        // Quick action row 2
        LinearLayout row2 = makeButtonRow();
        row2.addView(makeActionButton("HTTPS POST JSON", v -> {
            String json = "{\"app\":\"proxy_demo\",\"ts\":" + System.currentTimeMillis() + ",\"hello\":\"world\"}";
            sendRequest("POST", "https://httpbin.org/post", json);
        }));
        row2.addView(makeActionButton("Check mitm.it", v ->
                sendRequest("GET", "http://mitm.it/", null)));
        root.addView(row2);

        // Custom URL bar
        urlInput = new EditText(this);
        urlInput.setText("https://api.github.com/zen");
        urlInput.setHint("https://...");
        urlInput.setSingleLine(true);
        urlInput.setTextSize(13);
        LinearLayout.LayoutParams inputLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        inputLp.topMargin = dp(8);
        root.addView(urlInput, inputLp);

        LinearLayout row3 = makeButtonRow();
        row3.addView(makeActionButton("Send Custom GET", v ->
                sendRequest("GET", urlInput.getText().toString().trim(), null)));
        row3.addView(makeActionButton("Refresh Proxy", v -> refreshProxyInfo()));
        root.addView(row3);

        // Crash test row (for verifying ADB Tool auto crash watcher)
        LinearLayout crashRow = makeButtonRow();
        crashRow.addView(makeDangerButton("Java Crash", v -> triggerJavaCrash()));
        crashRow.addView(makeDangerButton("Thread Crash", v -> triggerWorkerCrash()));
        crashRow.addView(makeDangerButton("ANR (8s)", v -> triggerAnr()));
        root.addView(crashRow);

        // Result output
        ScrollView scrollView = new ScrollView(this);
        LinearLayout.LayoutParams scrollLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f);
        scrollLp.topMargin = dp(10);

        resultView = new TextView(this);
        resultView.setTypeface(Typeface.MONOSPACE);
        resultView.setTextSize(12);
        resultView.setTextColor(Color.parseColor("#E5E7EB"));
        resultView.setBackgroundColor(Color.parseColor("#111827"));
        resultView.setPadding(dp(12), dp(12), dp(12), dp(12));
        resultView.setTextIsSelectable(true);
        resultView.setText("Tap a button above to send a test request...");

        scrollView.addView(resultView);
        root.addView(scrollView, scrollLp);

        setContentView(root);
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        executor.shutdownNow();
    }

    private void refreshProxyInfo() {
        String httpHost = System.getProperty("http.proxyHost");
        String httpPort = System.getProperty("http.proxyPort");
        String httpsHost = System.getProperty("https.proxyHost");
        String httpsPort = System.getProperty("https.proxyPort");
        String httpProxy = (httpHost != null && !httpHost.isEmpty()) ? (httpHost + ":" + httpPort) : "(none)";
        String httpsProxy = (httpsHost != null && !httpsHost.isEmpty()) ? (httpsHost + ":" + httpsPort) : "(none)";
        proxyStatusView.setText("System HTTP Proxy : " + httpProxy + "\nSystem HTTPS Proxy: " + httpsProxy);
    }

    private void sendRequest(String method, String urlStr, String jsonBody) {
        if (urlStr == null || urlStr.isEmpty()) {
            resultView.setText("URL is empty.");
            return;
        }
        refreshProxyInfo();
        resultView.setText("Requesting " + method + " " + urlStr + " ...");

        executor.execute(() -> {
            long startMs = System.currentTimeMillis();
            HttpURLConnection conn = null;
            try {
                URL url = new URL(urlStr);
                conn = (HttpURLConnection) url.openConnection();
                conn.setRequestMethod(method);
                conn.setConnectTimeout(15000);
                conn.setReadTimeout(15000);
                conn.setRequestProperty("User-Agent", "ADB-Tool-Proxy-Demo/1.0");
                conn.setRequestProperty("Accept", "application/json, text/plain, */*");

                if (jsonBody != null) {
                    conn.setDoOutput(true);
                    conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
                    byte[] outBytes = jsonBody.getBytes(StandardCharsets.UTF_8);
                    try (OutputStream os = conn.getOutputStream()) {
                        os.write(outBytes);
                    }
                }

                int code = conn.getResponseCode();
                String msg = conn.getResponseMessage();
                long elapsed = System.currentTimeMillis() - startMs;

                InputStream is = (code >= 400) ? conn.getErrorStream() : conn.getInputStream();
                StringBuilder body = new StringBuilder();
                if (is != null) {
                    try (BufferedReader br = new BufferedReader(new InputStreamReader(is, StandardCharsets.UTF_8))) {
                        String line;
                        while ((line = br.readLine()) != null) {
                            body.append(line).append('\n');
                            if (body.length() > 8192) {
                                body.append("...(truncated)");
                                break;
                            }
                        }
                    }
                }

                StringBuilder sb = new StringBuilder();
                sb.append("URL: ").append(method).append(' ').append(urlStr).append('\n');
                sb.append("Status: ").append(code).append(' ').append(msg)
                        .append("  (").append(elapsed).append(" ms)\n");
                sb.append("\n--- Response Headers ---\n");
                for (Map.Entry<String, List<String>> entry : conn.getHeaderFields().entrySet()) {
                    if (entry.getKey() != null) {
                        sb.append(entry.getKey()).append(": ")
                                .append(String.join(", ", entry.getValue())).append('\n');
                    }
                }
                sb.append("\n--- Response Body ---\n").append(body);

                String output = sb.toString();
                mainHandler.post(() -> resultView.setText(output));
            } catch (Exception e) {
                long elapsed = System.currentTimeMillis() - startMs;
                StringWriter sw = new StringWriter();
                e.printStackTrace(new PrintWriter(sw));
                String errText = "FAILED after " + elapsed + " ms\nURL: " + method + " " + urlStr
                        + "\n\nError: " + e.getClass().getName() + ": " + e.getMessage()
                        + "\n\n" + sw;
                mainHandler.post(() -> resultView.setText(errText));
            } finally {
                if (conn != null) {
                    conn.disconnect();
                }
            }
        });
    }

    private void triggerJavaCrash() {
        Log.i("ProxyDemo", "User tapped Java Crash button (intentional test crash)");
        String nothing = null;
        //noinspection ConstantConditions
        nothing.length();
    }

    private void triggerWorkerCrash() {
        Log.i("ProxyDemo", "User tapped Thread Crash button (intentional worker thread crash)");
        Thread t = new Thread(() -> {
            RuntimeException cause = new IllegalArgumentException("Simulated invalid payload from proxy demo");
            throw new IllegalStateException("Intentional background thread crash for ADB Tool watcher test", cause);
        }, "ProxyDemo-CrashWorker");
        t.start();
    }

    private void triggerAnr() {
        Log.i("ProxyDemo", "User tapped ANR button — blocking main thread for 8s; tap screen to trigger ANR");
        resultView.setText("Blocking main thread for 8s... Tap screen repeatedly to trigger ANR.");
        mainHandler.post(() -> {
            try {
                Thread.sleep(8000);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        });
    }

    private LinearLayout makeButtonRow() {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(8);
        row.setLayoutParams(lp);
        return row;
    }

    private Button makeActionButton(String text, android.view.View.OnClickListener listener) {
        Button btn = new Button(this);
        btn.setText(text);
        btn.setAllCaps(false);
        btn.setTextSize(12);
        btn.setOnClickListener(listener);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        lp.leftMargin = dp(4);
        lp.rightMargin = dp(4);
        btn.setLayoutParams(lp);
        return btn;
    }

    private Button makeDangerButton(String text, android.view.View.OnClickListener listener) {
        Button btn = makeActionButton(text, listener);
        btn.setTextColor(Color.parseColor("#B91C1C"));
        return btn;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }
}
