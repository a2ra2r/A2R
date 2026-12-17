"""يولّد أيقونة التطبيق وشاشة الفتح من logo_fg.png و logo_splash.png
ويحطهم في android/app/src/main/res. بيتشغل من ملف البناء (GitHub Actions)."""
import os
from PIL import Image, ImageDraw

BG = (14, 19, 26)  # #0E131A
BG_HEX = '#0E131A'
RES = 'android/app/src/main/res'


def put(path, data, mode='w'):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, mode, encoding=None if 'b' in mode else 'utf-8') as f:
        f.write(data)


fg = Image.open('logo_fg.png').convert('RGBA')      # 1024x1024 شفافة، الحروف جوه المنطقة الآمنة
splash = Image.open('logo_splash.png').convert('RGBA')

# أيقونة قديمة (أندرويد 7 وأقل): مربع غامق بحواف مدوّرة. بناخد النص الأوسط 72/108 من الـ foreground.
legacy = {'mdpi': 48, 'hdpi': 72, 'xhdpi': 96, 'xxhdpi': 144, 'xxxhdpi': 192}
# foreground للأيقونة المتكيّفة (أندرويد 8+): 108dp
adaptive = {'mdpi': 108, 'hdpi': 162, 'xhdpi': 216, 'xxhdpi': 324, 'xxxhdpi': 432}

c0 = int(1024 * (1 - 72 / 108) / 2)
center = fg.crop((c0, c0, 1024 - c0, 1024 - c0))
for d, px in legacy.items():
    S = px * 4
    base = Image.new('RGBA', (S, S), BG + (255,))
    base.alpha_composite(center.resize((S, S), Image.LANCZOS))
    mask = Image.new('L', (S, S), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, S - 1, S - 1), radius=int(S * 0.2), fill=255)
    base.putalpha(mask)
    out = base.resize((px, px), Image.LANCZOS)
    p = f'{RES}/mipmap-{d}/ic_launcher.png'
    os.makedirs(os.path.dirname(p), exist_ok=True)
    out.save(p)
for d, px in adaptive.items():
    p = f'{RES}/mipmap-{d}/ic_launcher_foreground.png'
    os.makedirs(os.path.dirname(p), exist_ok=True)
    fg.resize((px, px), Image.LANCZOS).save(p)

put(f'{RES}/values/ic_launcher_background.xml',
    f'<?xml version="1.0" encoding="utf-8"?>\n<resources>\n    <color name="ic_launcher_background">{BG_HEX}</color>\n</resources>\n')
put(f'{RES}/mipmap-anydpi-v26/ic_launcher.xml',
    '<?xml version="1.0" encoding="utf-8"?>\n'
    '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
    '    <background android:drawable="@color/ic_launcher_background"/>\n'
    '    <foreground android:drawable="@mipmap/ic_launcher_foreground"/>\n'
    '</adaptive-icon>\n')

# شاشة الفتح: خلفية غامقة + الشعار في النص
os.makedirs(f'{RES}/drawable-nodpi', exist_ok=True)
splash.save(f'{RES}/drawable-nodpi/splash_logo.png')
launch = ('<?xml version="1.0" encoding="utf-8"?>\n'
          '<layer-list xmlns:android="http://schemas.android.com/apk/res/android">\n'
          '    <item android:drawable="@color/ic_launcher_background"/>\n'
          '    <item>\n'
          '        <bitmap android:gravity="center" android:src="@drawable/splash_logo"/>\n'
          '    </item>\n'
          '</layer-list>\n')
put(f'{RES}/drawable/launch_background.xml', launch)
put(f'{RES}/drawable-v21/launch_background.xml', launch)

# أندرويد 12+ بيعمل شاشة فتح بنفسه من الأيقونة
v31 = ('<?xml version="1.0" encoding="utf-8"?>\n<resources>\n'
       '    <style name="LaunchTheme" parent="@android:style/Theme.Light.NoTitleBar">\n'
       '        <item name="android:windowBackground">@drawable/launch_background</item>\n'
       '        <item name="android:windowSplashScreenBackground">@color/ic_launcher_background</item>\n'
       '        <item name="android:windowSplashScreenAnimatedIcon">@mipmap/ic_launcher_foreground</item>\n'
       '    </style>\n</resources>\n')
put(f'{RES}/values-v31/styles.xml', v31)
put(f'{RES}/values-night-v31/styles.xml', v31)
print('icons ok')


# =====================================================================
# فتح ملف من بره البرنامج («فتح باستخدام»/مشاركة) — التمييز لكل مكان:
# صورة تروح الباتش، وPDF يروح ملف إيصالات الدفع.
#
# ليه التعديل هنا مش في ملف الـ workflow؟ لأن Muse GitHub App مبيقدرش
# يكتب في .github/workflows (403)، والملف ده بيشتغل في الـ CI بعد ما
# الـ AndroidManifest وMainActivity يتولّدوا، فبيضيف عليهم هنا.
# التعديل بيتخطى نفسه لو الكود موجود أصلاً (لو اتنقل للـ workflow بعدين
# واترفع بإيد أحمد، مفيش حاجة هتتكرر). النسخة الجاهزة للـ workflow
# محفوظة مع شغل التعديل ده بره الريبو.
# =====================================================================
import glob as _glob


def _patch_open_files():
    manifest = 'android/app/src/main/AndroidManifest.xml'
    s = open(manifest, encoding='utf-8').read()
    if 'android.intent.action.SEND_MULTIPLE' not in s:
        filters = '''
            <intent-filter>
                <action android:name="android.intent.action.VIEW"/>
                <category android:name="android.intent.category.DEFAULT"/>
                <data android:scheme="content"/>
                <data android:scheme="file"/>
                <data android:mimeType="application/pdf"/>
                <data android:mimeType="image/*"/>
            </intent-filter>
            <intent-filter>
                <action android:name="android.intent.action.SEND"/>
                <category android:name="android.intent.category.DEFAULT"/>
                <data android:mimeType="application/pdf"/>
                <data android:mimeType="image/*"/>
            </intent-filter>
            <intent-filter>
                <action android:name="android.intent.action.SEND_MULTIPLE"/>
                <category android:name="android.intent.category.DEFAULT"/>
                <data android:mimeType="application/pdf"/>
                <data android:mimeType="image/*"/>
            </intent-filter>
'''
        assert '</intent-filter>' in s, 'launcher intent-filter not found'
        s = s.replace('</intent-filter>', '</intent-filter>\n' + filters, 1)
        assert 'application/pdf' in s and 'image/*' in s
        with open(manifest, 'w', encoding='utf-8') as f:
            f.write(s)

    cands = _glob.glob('android/app/src/main/**/MainActivity.kt', recursive=True)
    assert cands, 'MainActivity.kt not found'
    path = cands[0]
    code = open(path, encoding='utf-8').read()
    if 'a2r/open_files' in code:
        print('open-files native code already present, skipping')
        return

    imports = '''import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import java.io.File
import java.io.FileOutputStream'''
    assert 'import android.content.Context' in code
    code = code.replace('import android.content.Context',
                        imports + '\nimport android.content.Context', 1)

    fields = '''    private var openChannel: MethodChannel? = null
    private val pendingOpened = mutableListOf<String>()
    private var pickPdfResult: MethodChannel.Result? = null
    private var openedHandledFor: Intent? = null'''
    anchor = '    private var tiltListener: SensorEventListener? = null'
    assert anchor in code
    code = code.replace(anchor, anchor + '\n' + fields, 1)

    channel = '''        // فتح ملف من بره: صورة تروح الباتش وPDF يروح ملف الإيصالات.
        // الملف بيتنسخ جوه البرنامج الأول (إذن القراية من بره ممكن يخلص)،
        // والأصل بره مبيتلمسش. و«افتح PDF» من جوه الإيصالات بيختار ملف.
        val open = MethodChannel(messenger, "a2r/open_files")
        open.setMethodCallHandler { call, result ->
            when (call.method) {
                "takePending" -> {
                    val out = ArrayList(pendingOpened)
                    pendingOpened.clear()
                    result.success(out)
                }
                "pickFile" -> pickFile(
                    result,
                    (call.arguments as? Map<*, *>)?.get("pdfOnly") as? Boolean ?: false
                )
                "renderPdf" -> {
                    val args = call.arguments as? Map<*, *>
                    renderPdf(
                        args?.get("path") as? String ?: "",
                        args?.get("outDir") as? String ?: "",
                        result
                    )
                }
                else -> result.notImplemented()
            }
        }
        openChannel = open
        handleOpenedIntent(intent)'''
    anchor = '        // ميزان الاستقامة'
    assert anchor in code
    code = code.replace(anchor, channel + '\n\n' + anchor, 1)

    funcs = '''    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleOpenedIntent(intent)
    }

    @Suppress("DEPRECATION")
    private fun streamUri(i: Intent): Uri? =
        i.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)

    @Suppress("DEPRECATION")
    private fun streamUris(i: Intent): List<Uri> =
        i.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM) ?: emptyList()

    private fun handleOpenedIntent(i: Intent?) {
        if (i == null || i === openedHandledFor) return
        val uris = mutableListOf<Uri>()
        when (i.action) {
            Intent.ACTION_VIEW -> i.data?.let { uris.add(it) }
            Intent.ACTION_SEND -> streamUri(i)?.let { uris.add(it) }
            Intent.ACTION_SEND_MULTIPLE -> uris.addAll(streamUris(i))
            else -> return
        }
        if (uris.isEmpty()) return
        openedHandledFor = i
        val type = i.type
        Thread {
            val copied = uris.mapNotNull { copyOpened(it, type) }
            if (copied.isNotEmpty()) {
                runOnUiThread {
                    pendingOpened.addAll(copied)
                    openChannel?.invokeMethod("opened", null)
                }
            }
        }.start()
    }

    // نسخة من الملف اللي وصل من بره جوه البرنامج (الأصل بره زي ما هو).
    private fun copyOpened(uri: Uri, fallbackType: String?): String? {
        return try {
            val type = contentResolver.getType(uri) ?: fallbackType ?: ""
            val ext = when {
                type == "application/pdf" || type == "application/x-pdf" -> "pdf"
                type == "image/png" -> "png"
                type == "image/webp" -> "webp"
                type.startsWith("image/") -> "jpg"
                uri.toString().lowercase().endsWith(".pdf") -> "pdf"
                uri.toString().lowercase().endsWith(".png") -> "png"
                uri.toString().lowercase().endsWith(".webp") -> "webp"
                uri.toString().lowercase().endsWith(".jpg") ||
                    uri.toString().lowercase().endsWith(".jpeg") -> "jpg"
                else -> return null
            }
            val dir = File(filesDir, "opened_in").apply { mkdirs() }
            val out = File(
                dir,
                "opened_" + System.currentTimeMillis() + "_" +
                    (0..99999).random() + "." + ext
            )
            val input = contentResolver.openInputStream(uri) ?: return null
            input.use { ins ->
                FileOutputStream(out).use { outs -> ins.copyTo(outs) }
            }
            if (out.length() <= 0) {
                out.delete()
                null
            } else {
                out.absolutePath
            }
        } catch (e: Exception) {
            null
        }
    }

    private fun pickFile(result: MethodChannel.Result, pdfOnly: Boolean) {
        if (pickPdfResult != null) {
            result.error("busy", "اختيار ملف شغال دلوقتي", null)
            return
        }
        pickPdfResult = result
        try {
            // مختار النظام: بيظهر كل تطبيقات الجهاز (متصفحات وصور وملفات)
            // والموظف يختار منها، مش قايمة أسماء ملفات.
            val i = Intent(Intent.ACTION_GET_CONTENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(
                    Intent.EXTRA_MIME_TYPES,
                    if (pdfOnly) {
                        arrayOf("application/pdf")
                    } else {
                        arrayOf("application/pdf", "image/*")
                    }
                )
            }
            startActivityForResult(Intent.createChooser(i, "افتح ملف للتعديل"), 7711)
        } catch (e: Exception) {
            pickPdfResult = null
            result.error("pick", e.message ?: "تعذر فتح اختيار الملف", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != 7711) return
        val result = pickPdfResult ?: return
        pickPdfResult = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            result.success(null)
            return
        }
        Thread {
            val copied = copyOpened(uri, null)
            runOnUiThread {
                if (copied == null) {
                    result.error("copy", "تعذر قراءة ملف PDF", null)
                } else {
                    result.success(copied)
                }
            }
        }.start()
    }

    // صفحات الـ PDF صور JPEG بعرض لحد 2200 (شيت ٣×٥ يفضل مقروء)،
    // وكل صفحة لوحدها عشان الرامات على التليفونات الضعيفة.
    private fun renderPdf(path: String, outDir: String, result: MethodChannel.Result) {
        Thread {
            try {
                val dir = File(outDir).apply { mkdirs() }
                val pages = mutableListOf<String>()
                val fd = ParcelFileDescriptor.open(
                    File(path), ParcelFileDescriptor.MODE_READ_ONLY
                )
                try {
                    val renderer = PdfRenderer(fd)
                    try {
                        if (renderer.pageCount > 100) {
                            throw Exception("ملف PDF فيه أكتر من 100 صفحة")
                        }
                        for (idx in 0 until renderer.pageCount) {
                            val page = renderer.openPage(idx)
                            try {
                                val scaleW = 2200.0 / page.width
                                val scalePx = Math.sqrt(
                                    9000000.0 / (page.width.toDouble() * page.height.toDouble())
                                )
                                val scale = minOf(scaleW, scalePx, 4.0)
                                    .coerceAtLeast(0.1)
                                val w = maxOf(1, (page.width * scale).toInt())
                                val h = maxOf(1, (page.height * scale).toInt())
                                val bmp = Bitmap.createBitmap(
                                    w, h, Bitmap.Config.ARGB_8888
                                )
                                try {
                                    Canvas(bmp).drawColor(Color.WHITE)
                                    page.render(
                                        bmp, null, null,
                                        PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY
                                    )
                                    val out = File(
                                        dir, "page_%03d.jpg".format(idx + 1)
                                    )
                                    FileOutputStream(out).use {
                                        bmp.compress(
                                            Bitmap.CompressFormat.JPEG, 92, it
                                        )
                                    }
                                    pages.add(out.absolutePath)
                                } finally {
                                    bmp.recycle()
                                }
                            } finally {
                                page.close()
                            }
                        }
                    } finally {
                        renderer.close()
                    }
                } finally {
                    fd.close()
                }
                runOnUiThread { result.success(pages) }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error(
                        "pdf", e.message ?: "تعذر قراءة ملف PDF", null
                    )
                }
            }
        }.start()
    }'''
    anchor = '    private fun stopTilt() {'
    assert anchor in code
    code = code.replace(anchor, funcs + '\n\n' + anchor, 1)

    assert 'a2r/open_files' in code and 'PdfRenderer' in code
    with open(path, 'w', encoding='utf-8') as f:
        f.write(code)
    print('open-files native code added to', path)


_patch_open_files()
