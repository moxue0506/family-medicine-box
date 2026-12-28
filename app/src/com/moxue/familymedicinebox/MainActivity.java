package com.moxue.familymedicinebox;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.MediaStore;
import android.webkit.JavascriptInterface;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Toast;

import org.json.JSONObject;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.ColorMatrix;
import android.graphics.ColorMatrixColorFilter;
import android.graphics.Matrix;
import android.graphics.Paint;
import android.util.Base64;
import com.googlecode.tesseract.android.TessBaseAPI;

import java.io.File;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;

public class MainActivity extends Activity {
    private WebView web;
    private ValueCallback<Uri[]> fileCallback;
    private Uri cameraUri;
    private String pendingExport;
    private static final int REQ_FILE = 1, REQ_EXPORT = 2, REQ_IMPORT = 3, REQ_NOTIF = 4;

    public class Bridge {
        @JavascriptInterface
        public String storeGet(String key) {
            try {
                File f = new File(getFilesDir(), key + ".json");
                if (!f.exists()) return "";
                return new String(java.nio.file.Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8);
            } catch (Exception e) { return ""; }
        }
        @JavascriptInterface
        public boolean storeSet(String key, String value) {
            try {
                File tmp = new File(getFilesDir(), key + ".tmp");
                java.nio.file.Files.write(tmp.toPath(), value.getBytes(StandardCharsets.UTF_8));
                return tmp.renameTo(new File(getFilesDir(), key + ".json"));
            } catch (Exception e) { return false; }
        }
        private Bitmap preprocess(Bitmap src) {
            int maxSide = Math.max(src.getWidth(), src.getHeight());
            float scale = 2000f / maxSide;
            int w = Math.max(1, Math.round(src.getWidth() * scale));
            int h = Math.max(1, Math.round(src.getHeight() * scale));
            Bitmap scaled = Bitmap.createScaledBitmap(src, w, h, true);
            Bitmap out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
            Canvas canvas = new Canvas(out);
            Paint paint = new Paint();
            // 灰度化 + 对比度拉伸（1.4 倍，亮度偏移 -30）
            ColorMatrix gray = new ColorMatrix();
            gray.setSaturation(0);
            ColorMatrix contrast = new ColorMatrix(new float[]{
                1.4f,0,0,0,-30, 0,1.4f,0,0,-30, 0,0,1.4f,0,-30, 0,0,0,1,0});
            contrast.preConcat(gray);
            paint.setColorFilter(new ColorMatrixColorFilter(contrast));
            canvas.drawBitmap(scaled, 0, 0, paint);
            if (scaled != src) scaled.recycle();
            return out;
        }
        private Bitmap rotate(Bitmap src, float degrees) {
            Matrix m = new Matrix();
            m.postRotate(degrees);
            return Bitmap.createBitmap(src, 0, 0, src.getWidth(), src.getHeight(), m, true);
        }
        private String ocrOnce(TessBaseAPI api, Bitmap bmp, int psm) {
            try {
                api.setPageSegMode(psm);
                api.setImage(bmp);
                String t = api.getUTF8Text();
                return t == null ? "" : t.trim();
            } catch (Exception e) { return ""; }
        }
        @JavascriptInterface
        public void recognize(final String base64, final String callbackId) {
            new Thread(() -> {
                String text = "";
                try {
                    String b64 = base64;
                    int comma = b64.indexOf(',');
                    if (comma >= 0) b64 = b64.substring(comma + 1);
                    byte[] bytes = Base64.decode(b64, Base64.DEFAULT);
                    Bitmap bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.length);
                    if (bmp == null) throw new Exception("图片解码失败");
                    File dir = new File(getFilesDir(), "tessdata");
                    if (!dir.exists()) dir.mkdirs();
                    for (String lang : new String[]{"chi_sim", "eng"}) {
                        File model = new File(dir, lang + ".traineddata");
                        if (!model.exists() || model.length() == 0) {
                            try (InputStream in = getAssets().open("tessdata/" + lang + ".traineddata");
                                 OutputStream out = new java.io.FileOutputStream(model)) {
                                byte[] buf = new byte[8192]; int n;
                                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                            }
                        }
                    }
                    TessBaseAPI api = new TessBaseAPI();
                    if (!api.init(getFilesDir().getAbsolutePath(), "chi_sim+eng")) {
                        api.recycle();
                        throw new Exception("识别引擎初始化失败");
                    }
                    Bitmap pre = preprocess(bmp);
                    StringBuilder sb = new StringBuilder();
                    // 原图：AUTO 与 SPARSE 取文字更多者
                    String a = ocrOnce(api, pre, TessBaseAPI.PageSegMode.PSM_AUTO);
                    String b = ocrOnce(api, pre, TessBaseAPI.PageSegMode.PSM_SPARSE_TEXT);
                    sb.append(a.length() >= b.length() ? a : b);
                    // 竖排药名：顺/逆时针 90° 各识别一次，合并
                    for (float deg : new float[]{90f, -90f}) {
                        Bitmap rot = rotate(pre, deg);
                        String t = ocrOnce(api, rot, TessBaseAPI.PageSegMode.PSM_SPARSE_TEXT);
                        if (!t.isEmpty()) sb.append("\n").append(t);
                        rot.recycle();
                    }
                    api.recycle();
                    pre.recycle();
                    bmp.recycle();
                    text = sb.toString().trim();
                } catch (Exception e) {
                    text = "__OCR_ERROR__:" + (e.getMessage() == null ? e.toString() : e.getMessage());
                }
                final String result = text;
                runOnUiThread(() -> web.evaluateJavascript(
                    "window.onOcrResult(" + JSONObject.quote(callbackId) + "," + JSONObject.quote(result) + ")", null));
            }).start();
        }
        @JavascriptInterface
        public void scheduleReminders(String json) {
            ReminderScheduler.saveAndSchedule(MainActivity.this, json);
        }
        @JavascriptInterface
        public void exportData(final String json) {
            runOnUiThread(() -> {
                pendingExport = json;
                Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT);
                i.addCategory(Intent.CATEGORY_OPENABLE);
                i.setType("application/json");
                i.putExtra(Intent.EXTRA_TITLE, "家庭药箱备份.json");
                startActivityForResult(i, REQ_EXPORT);
            });
        }
        @JavascriptInterface
        public void importData() {
            runOnUiThread(() -> {
                Intent i = new Intent(Intent.ACTION_OPEN_DOCUMENT);
                i.addCategory(Intent.CATEGORY_OPENABLE);
                i.setType("*/*");
                startActivityForResult(i, REQ_IMPORT);
            });
        }
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        web = new WebView(this);
        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setAllowFileAccess(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        web.setWebViewClient(new WebViewClient());
        web.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback,
                                             FileChooserParams params) {
                fileCallback = callback;
                showPhotoChooser();
                return true;
            }
        });
        web.addJavascriptInterface(new Bridge(), "AndroidBridge");
        setContentView(web);
        if (savedInstanceState == null) web.loadUrl("file:///android_asset/index.html");
        else web.restoreState(savedInstanceState);

        ReminderScheduler.ensureChannel(this);
        ReminderScheduler.scheduleNext(this);
        if (Build.VERSION.SDK_INT >= 33 &&
                checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{android.Manifest.permission.POST_NOTIFICATIONS}, REQ_NOTIF);
        }
    }

    private void showPhotoChooser() {
        new AlertDialog.Builder(this)
                .setTitle("添加图片")
                .setItems(new String[]{"拍照", "从相册选择"}, (d, which) -> {
                    if (which == 0) {
                        try {
                            File f = new File(getCacheDir(), "photo_" + System.currentTimeMillis() + ".jpg");
                            cameraUri = Uri.parse("content://" + getPackageName() + ".photos/" + f.getName());
                            Intent i = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
                            i.putExtra(MediaStore.EXTRA_OUTPUT, cameraUri);
                            i.addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION | Intent.FLAG_GRANT_READ_URI_PERMISSION);
                            startActivityForResult(i, REQ_FILE);
                        } catch (Exception e) {
                            Toast.makeText(this, "无法打开相机", Toast.LENGTH_SHORT).show();
                            deliverFile(null);
                        }
                    } else {
                        Intent i = new Intent(Intent.ACTION_GET_CONTENT);
                        i.setType("image/*");
                        i.addCategory(Intent.CATEGORY_OPENABLE);
                        startActivityForResult(i, REQ_FILE);
                    }
                })
                .setOnCancelListener(d -> deliverFile(null))
                .show();
    }

    private void deliverFile(Uri[] uris) {
        if (fileCallback != null) {
            fileCallback.onReceiveValue(uris);
            fileCallback = null;
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_FILE) {
            if (resultCode != RESULT_OK) { deliverFile(null); return; }
            Uri uri = (data != null && data.getData() != null) ? data.getData() : cameraUri;
            deliverFile(uri != null ? new Uri[]{uri} : null);
        } else if (requestCode == REQ_EXPORT) {
            if (resultCode == RESULT_OK && data != null && data.getData() != null && pendingExport != null) {
                try (OutputStream os = getContentResolver().openOutputStream(data.getData())) {
                    os.write(pendingExport.getBytes(StandardCharsets.UTF_8));
                    Toast.makeText(this, "备份已导出", Toast.LENGTH_SHORT).show();
                } catch (Exception e) {
                    Toast.makeText(this, "导出失败：" + e.getMessage(), Toast.LENGTH_LONG).show();
                }
            }
            pendingExport = null;
        } else if (requestCode == REQ_IMPORT) {
            if (resultCode == RESULT_OK && data != null && data.getData() != null) {
                try (InputStream is = getContentResolver().openInputStream(data.getData())) {
                    byte[] buf = new byte[is.available()];
                    int off = 0, n;
                    java.io.ByteArrayOutputStream baos = new java.io.ByteArrayOutputStream();
                    while ((n = is.read(buf)) > 0) baos.write(buf, 0, n);
                    String text = baos.toString("UTF-8");
                    web.evaluateJavascript("window.onImportData(" + JSONObject.quote(text) + ")", null);
                } catch (Exception e) {
                    Toast.makeText(this, "导入失败：" + e.getMessage(), Toast.LENGTH_LONG).show();
                }
            }
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        super.onSaveInstanceState(outState);
        web.saveState(outState);
    }

    @Override
    public void onBackPressed() {
        web.evaluateJavascript(
                "(function(){var m=document.getElementById('modal');if(m&&m.innerHTML){m.innerHTML='';return 'closed'}return 'exit'})()",
                value -> {
                    if (value == null || value.contains("exit")) finish();
                });
    }
}
