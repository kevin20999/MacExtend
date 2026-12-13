package local.macextend.ink;

import android.app.Activity;
import android.content.*;
import android.graphics.*;
import android.hardware.usb.*;
import android.os.*;
import android.util.Log;
import android.view.*;
import android.widget.*;
import java.io.*;

public final class InkActivity extends Activity implements SurfaceHolder.Callback {
    private SurfaceView display;
    private TextView status;
    private ParcelFileDescriptor current;
    private boolean visible;

    private final BroadcastReceiver detached = new BroadcastReceiver() {
        public void onReceive(Context context, Intent intent) {
            if (UsbManager.ACTION_USB_ACCESSORY_DETACHED.equals(intent.getAction())) disconnect();
        }
    };

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().setFlags(WindowManager.LayoutParams.FLAG_SECURE, WindowManager.LayoutParams.FLAG_SECURE);
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY |
            View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION |
            View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN |
            View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
        FrameLayout root = new FrameLayout(this);
        display = new SurfaceView(this);
        display.getHolder().addCallback(this);
        root.addView(display);
        status = new TextView(this);
        status.setBackgroundColor(Color.WHITE);
        status.setTextColor(Color.BLACK);
        status.setTextSize(19);
        status.setGravity(Gravity.CENTER);
        status.setText("Mac 扩展屏\n\n请用 USB 连接 Mac，在 Mac 扩展屏菜单中\n选择「连接文石扩展屏」并允许打开此应用。");
        root.addView(status);
        setContentView(root);
        IntentFilter filter = new IntentFilter(UsbManager.ACTION_USB_ACCESSORY_DETACHED);
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(detached, filter, RECEIVER_NOT_EXPORTED);
        else registerReceiver(detached, filter);
    }

    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        connect();
    }
    @Override protected void onStart() { super.onStart(); visible = true; connect(); }
    @Override protected void onStop() { visible = false; disconnect(); super.onStop(); }
    @Override protected void onDestroy() { unregisterReceiver(detached); super.onDestroy(); }
    public void surfaceCreated(SurfaceHolder h) { connect(); }
    public void surfaceChanged(SurfaceHolder h, int format, int w, int hgt) {}
    public void surfaceDestroyed(SurfaceHolder h) { disconnect(); }

    private void disconnect() {
        if (current == null) return;
        ParcelFileDescriptor previous = current;
        current = null;
        try { previous.close(); } catch (IOException ignored) {}
        display.setKeepScreenOn(false);
        status.setText("已断开连接\n\n请重新插拔 USB 线，再从 Mac 发起连接。");
        status.setVisibility(View.VISIBLE);
    }

    private void connect() {
        if (!visible || current != null || !display.getHolder().getSurface().isValid()) return;
        UsbManager manager = getSystemService(UsbManager.class);
        UsbAccessory[] list = manager.getAccessoryList();
        if (list == null) return;
        for (UsbAccessory accessory : list) {
            if (!"MacExtend".equals(accessory.getManufacturer()) ||
                !"Ink Display".equals(accessory.getModel()) || !"1.0".equals(accessory.getVersion())) continue;
            if (!manager.hasPermission(accessory)) {
                status.setText("请在 USB 提示中允许打开 Mac 扩展屏。");
                return;
            }
            try {
                final ParcelFileDescriptor port = manager.openAccessory(accessory);
                if (port == null) throw new IllegalStateException();
                current = port;
                status.setText("正在接收 Mac 桌面…");
                display.setKeepScreenOn(true);
                new Thread(() -> receive(port), "InkUSB").start();
            } catch (RuntimeException e) { status.setText("无法打开 USB，请重新插拔后再连接。"); }
            return;
        }
    }

    private void receive(ParcelFileDescriptor port) {
        // The ParcelFileDescriptor owns both streams; only close it once.
        try {
            FileInputStream input = new FileInputStream(port.getFileDescriptor());
            // AOA delivers one transfer per read. A large readFully() can bypass
            // BufferedInputStream and exceed the kernel's 16 KiB request limit.
            byte[] transfer = new byte[16384];
            FileOutputStream output = new FileOutputStream(port.getFileDescriptor());
            output.write(new byte[]{'I','N','K','1'});
            byte[] ack = {'A','C','K','1'};
            byte[] bytes = new byte[0];
            BitmapFactory.Options options = new BitmapFactory.Options();
            options.inMutable = true;
            int count = 0;
            while (true) {
                int header = input.read(transfer);
                if (header != 4) throw new IOException("header " + header);
                int length = java.nio.ByteBuffer.wrap(transfer).getInt();
                if (length == -1) break;
                if (length < 0 || length > 8 * 1024 * 1024) throw new IOException("invalid size");
                if (length > 0) {
                    if (bytes.length < length) bytes = new byte[Math.max(length, 512 * 1024)];
                    int received = 0;
                    while (received < length) {
                        int n = input.read(transfer);
                        if (n <= 0 || n > length - received) throw new IOException("invalid transfer " + n);
                        System.arraycopy(transfer, 0, bytes, received, n);
                        received += n;
                    }
                    BitmapFactory.Options bounds = new BitmapFactory.Options(); bounds.inJustDecodeBounds = true;
                    BitmapFactory.decodeByteArray(bytes, 0, length, bounds);
                    if (bounds.outWidth != 1860 || bounds.outHeight != 2480) throw new IOException("invalid bounds");
                    options.inJustDecodeBounds = false;
                    Bitmap image = BitmapFactory.decodeByteArray(bytes, 0, length, options);
                    if (image == null) throw new IOException("invalid image");
                    options.inBitmap = image;
                    SurfaceHolder holder = display.getHolder();
                    Canvas canvas = holder.lockCanvas();
                    if (canvas == null) throw new IOException("surface closed");
                    try {
                        canvas.drawBitmap(image, null, new Rect(0, 0, canvas.getWidth(), canvas.getHeight()), null);
                    } finally { holder.unlockCanvasAndPost(canvas); }
                    if (++count == 1) {
                        Log.i("MacExtendInk", "posted first frame 1860x2480");
                        runOnUiThread(() -> { if (port == current) status.setVisibility(View.GONE); });
                    }
                }
                output.write(ack);
            }
        } catch (IOException | RuntimeException e) {
            Log.i("MacExtendInk", "USB session ended: " + e.getClass().getSimpleName() + " " + e.getMessage());
        } finally {
            runOnUiThread(() -> { if (current == port) disconnect(); });
        }
    }
}
