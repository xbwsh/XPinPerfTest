import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.res.Configuration;
import android.content.res.Resources;
import android.content.res.XmlResourceParser;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.AdaptiveIconDrawable;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.ColorDrawable;
import android.os.Looper;
import android.util.Base64;
import android.util.TypedValue;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.lang.reflect.Method;
import java.util.Locale;
import org.json.JSONObject;
import org.xmlpull.v1.XmlPullParser;

public final class XPinAppCatalog {
    public static void main(String[] packages) throws Exception {
        Looper.prepareMainLooper();
        Class<?> activityThread = Class.forName("android.app.ActivityThread");
        Method systemMain = activityThread.getMethod("systemMain");
        Object thread = systemMain.invoke(null);
        Context system = (Context) activityThread.getMethod("getSystemContext").invoke(thread);
        for (String packageName : packages) {
            try {
                System.out.println("XPIN_APP " + describe(system, packageName));
            } catch (Exception exception) {
                System.err.println(packageName + ": " + exception.getClass().getSimpleName());
            }
        }
    }

    private static JSONObject describe(Context system, String packageName) throws Exception {
        Context app = system.createPackageContext(packageName, 0);
        Configuration config = new Configuration(app.getResources().getConfiguration());
        config.setLocale(Locale.SIMPLIFIED_CHINESE);
        Context localized = app.createConfigurationContext(config);
        ApplicationInfo info = app.getApplicationInfo();
        JSONObject result = new JSONObject().put("id", packageName);

        CharSequence label = info.loadLabel(system.getPackageManager());
        if (info.nonLocalizedLabel == null && info.labelRes != 0) {
            try {
                label = localized.getText(info.labelRes);
            } catch (RuntimeException ignored) {
                // The system package manager's label remains available as a fallback.
            }
        }
        result.put("name", label.toString());
        try {
            PackageInfo packageInfo = system.getPackageManager().getPackageInfo(packageName, 0);
            long versionCode = android.os.Build.VERSION.SDK_INT >= 28
                ? packageInfo.getLongVersionCode() : packageInfo.versionCode;
            String versionName = packageInfo.versionName;
            if (versionName != null && !versionName.isEmpty()) {
                result.put("version", versionName + "(" + versionCode + ")");
            } else {
                result.put("version", String.valueOf(versionCode));
            }
        } catch (Exception ignored) {
            // Version is auxiliary metadata; keep the name and icon available.
        }
        try {
            Drawable drawable = info.icon != 0 ? loadIcon(localized, info.icon) : null;
            if (drawable != null) {
                Bitmap bitmap = Bitmap.createBitmap(48, 48, Bitmap.Config.ARGB_8888);
                drawable.setBounds(0, 0, bitmap.getWidth(), bitmap.getHeight());
                drawable.draw(new Canvas(bitmap));
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                if (bitmap.compress(Bitmap.CompressFormat.PNG, 100, bytes)) {
                    result.put("icon", Base64.encodeToString(bytes.toByteArray(), Base64.NO_WRAP));
                }
                bitmap.recycle();
            }
        } catch (Exception ignored) {
            // Preserve the application label when the icon cannot be rendered.
        }
        return result;
    }

    private static Drawable loadIcon(Context context, int id) throws Exception {
        try {
            return context.getDrawable(id);
        } catch (Resources.NotFoundException exception) {
            // Some vendor frameworks expect an app process when caching drawable resources.
            return decodeResource(context.getResources(), id, 0);
        }
    }

    private static Drawable decodeResource(Resources resources, int id, int depth) throws Exception {
        if (id == 0 || depth > 8) return null;
        TypedValue value = new TypedValue();
        resources.getValue(id, value, true);
        if (value.type >= TypedValue.TYPE_FIRST_COLOR_INT && value.type <= TypedValue.TYPE_LAST_COLOR_INT) {
            return new ColorDrawable(value.data);
        }
        if (value.string == null) return null;
        if (!value.string.toString().endsWith(".xml")) {
            try (InputStream stream = resources.openRawResource(id)) {
                Bitmap bitmap = BitmapFactory.decodeStream(stream);
                return bitmap == null ? null : new BitmapDrawable(resources, bitmap);
            }
        }

        try (XmlResourceParser parser = resources.getXml(id)) {
            int event;
            do {
                event = parser.next();
            } while (event != XmlPullParser.START_TAG && event != XmlPullParser.END_DOCUMENT);
            if (event == XmlPullParser.END_DOCUMENT) return null;
            if (!"adaptive-icon".equals(parser.getName())) {
                return Drawable.createFromXmlInner(resources, parser, parser);
            }
            Drawable foreground = null;
            Drawable background = null;
            int root = parser.getDepth();
            while ((event = parser.next()) != XmlPullParser.END_DOCUMENT) {
                if (event == XmlPullParser.END_TAG && parser.getDepth() == root) break;
                if (event != XmlPullParser.START_TAG || parser.getDepth() != root + 1) continue;
                int drawable = parser.getAttributeResourceValue("http://schemas.android.com/apk/res/android", "drawable", 0);
                if ("foreground".equals(parser.getName())) foreground = decodeResource(resources, drawable, depth + 1);
                if ("background".equals(parser.getName())) background = decodeResource(resources, drawable, depth + 1);
            }
            if (foreground == null && background == null) return null;
            return new AdaptiveIconDrawable(background, foreground);
        }
    }
}
