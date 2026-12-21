import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:camera/camera.dart' as cam;
import 'package:flutter/foundation.dart' show compute, listEquals;
import 'package:flutter/gestures.dart' show LongPressGestureRecognizer;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart' as mlt;
import 'package:image_picker/image_picker.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

// =====================================================================
//  إعدادات عامة
// =====================================================================

/// الأسماء والوحدات بتتبني جوه التطبيق من ملف data.xlsx وقت البناء (assets/data.json).
const kVersion = String.fromEnvironment('APP_VERSION', defaultValue: 'dev');
const kImageQualityRevision = 'receipt-q5-smooth';

const kTagFont = 0.05; // حجم خط الورقة (نسبة من عرض الصورة)
const kTagTop = 0.03; // بُعد ورقة الباتش عن أعلى الصورة
/// تصغير ورقة بيانات إيصالات الدفع (الباتش مش متأثر): الخط والهوامش بالنسبة دي.
const kReceiptTagScale = 1.0;
const kTagMinScale = 0.05; // أصغر حجم لورقة الباتش (نسبة من عرض الصورة)
const kBandPad = 0.02; // المسافة البيضاء حوالين الورقة في إيصالات الدفع
const kReceiptScanMode = ScannerMode.base; // قص فقط، والتحسين بيتعمل من التطبيق
const kBatchTagW = 0.7; // عرض الورقة في شريط الباتش (نسبة من عرض الصورة)
const kBatchBorder = 0.006; // سمك الإطار الأسود حوالين ورقة الباتش (نسبة من عرض الورقة)
const kBandGapNear = 0.004; // المسافة بين الورقة وصورة الباتش (الورقة لازقة في الصورة)
const kBandMaxScale = 1.3; // أقصى حجم للورقة في الشريط (أكتر من 1.0 = أعرض من الصورة وبتزيد هوامش بيضا على الجنب)
enum PerfMode { lite, balanced, pro }

/// الدقة الافتراضية لمعاينة الإيصال (نفس وضع balanced).
const kMaxSide = 1400;

/// سجل أخطاء بسيط في ملف (في مجلد منفصل عن الصور فمبيتمسحش مع التنظيف).
/// بيتبعت من زرار "إرسال سجل الأخطاء" في الإعدادات.
class AppLog {
  static File? _f;
  static const _max = 200 * 1024;

  static Future<void> init() async {
    try {
      final d = await getApplicationSupportDirectory();
      _f = File('${d.path}/a2r_log.txt');
    } catch (_) {}
  }

  static void e(String where, Object err, [StackTrace? st]) {
    final top = (st?.toString() ?? '')
        .split('\n')
        .where((l) => l.trim().isNotEmpty)
        .take(4)
        .join('\n');
    _write('[ERR] $where: $err${top.isEmpty ? '' : '\n$top'}');
  }

  /// علامة بتتكتب فورًا (متزامنة) عشان لو التطبيق اتقفل فجأة نعرف كان فين.
  static void i(String msg) => _write('[INF] $msg');

  static void _write(String line) {
    final f = _f;
    if (f == null) return;
    try {
      f.writeAsStringSync('${DateTime.now().toIso8601String()} v$kVersion $line\n',
          mode: FileMode.append);
      if (f.lengthSync() > _max) {
        final t = f.readAsStringSync();
        f.writeAsStringSync(t.substring(t.length ~/ 2));
      }
    } catch (_) {}
  }

  static Future<void> share(BuildContext context) async {
    final f = _f;
    if (f == null || !f.existsSync() || f.lengthSync() == 0) {
      snack(context, 'السجل فاضي');
      return;
    }
    try {
      await Share.shareXFiles([XFile(f.path)]);
    } catch (_) {
      if (context.mounted) snack(context, 'تعذر إرسال السجل');
    }
  }
}

/// مستوى الدقة اللي الموظف اختاره: 0 تلقائي (حسب وضع الأداء)، 1..4 من kResLevels.
int gResLevel = 0;

/// Receipt quality is independent of global performance/resolution preferences.
/// Persisted per image and passed explicitly to capture and export.
/// بدون تصغير تلقائي: الباتش والإيصالات بتتحفظ وتتعدّل وتتبعت بدقة الأصل.
const kNoResizeSide = 100000;

class ImageQualityProfile {
  final String id;
  final int maxSide;
  final int jpegQuality;
  const ImageQualityProfile(this.id, this.maxSide, this.jpegQuality);
  static const receipts = ImageQualityProfile('receipts-v1', kNoResizeSide, 100);
  static const detailedCapture = ImageQualityProfile('camera-detail-v1', 3200, 92);
  static const batch = ImageQualityProfile('batch-v1', kNoResizeSide, 100);
}

// Per-shot handoff only. Persisted on the image as soon as ingest consumes it.
final _captureProfiles = <String, ImageQualityProfile>{};
void _rememberCaptureProfile(String path, ImageQualityProfile profile) {
  if (_captureProfiles.length >= 8) _captureProfiles.remove(_captureProfiles.keys.first);
  _captureProfiles[path] = profile;
}

/// (رقم، الاسم، الرقم المختصر، أقصى ضلع بالبكسل)
const kResLevels = <(int, String, String, int)>[
  (1, 'صغيرة', '720p', 1000),
  (2, 'متوسطة', '1080p', 1600),
  (3, 'عالية', '4K', 2400),
  (4, 'أعلى', 'أقصى دقة', 3200),
];

String resShort(int l) => l <= 0 || l > kResLevels.length ? 'تلقائي' : kResLevels[l - 1].$3;

int getMaxSide(PerfMode mode, {ImageQualityProfile? profile}) =>
    profile?.maxSide ?? _getMaxSideBase(mode);

int _getMaxSideBase(PerfMode mode) {
  if (gResLevel > 0 && gResLevel <= kResLevels.length) {
    final v = kResLevels[gResLevel - 1].$4;
    return mode == PerfMode.lite ? math.min(v, 1400) : v;
  }
  switch (mode) {
    case PerfMode.lite:
      return 800;
    case PerfMode.balanced:
      return 1400;
    case PerfMode.pro:
      return 2400;
  }
}

// =====================================================================
//  البيانات (افتراضية مدمجة + تحديث من GitHub)
// =====================================================================

class Unit {
  final int num;
  final String name;
  final String tid;
  final List<String> buildings;
  const Unit(this.num, this.name, this.tid, [this.buildings = const []]);

  factory Unit.fromJson(Map<String, dynamic> j) => Unit(
        double.parse(j['num'].toString().trim()).toInt(),
        (j['name'] as String).trim(),
        j['tid'].toString().trim(),
        ((j['buildings'] as List?) ?? const []).map((e) => e.toString()).toList(),
      );

  /// اسم الوحدة للملفات: بدون همزات/أقواس، والمسافات نقط
  String get slug => name
      .replaceAll(RegExp('[أإآ]'), 'ا')
      .replaceAll(RegExp(r'[()\\/:*?"<>|]'), ' ')
      .trim()
      .split(RegExp(r'[\s.]+'))
      .join('.');
}

class Session {
  final String name;
  final Unit unit;
  final String? building;
  Session(this.name, this.unit, this.building);

  String get date {
    final n = DateTime.now();
    return '${n.day.toString().padLeft(2, '0')}/${n.month.toString().padLeft(2, '0')}/${n.year}';
  }

  /// مثال: 8.المنتزه.1.يوم.14.11
  String get pdfName {
    final n = DateTime.now();
    return '${unit.num}.${unit.slug}.يوم.${n.day}.${n.month}';
  }

  String get batchName => '${unit.num}';

  /// البيانات اللي بتتكتب على الورقة (عشان نعرف لو الحساب اتغيّر بعد ما الـ PDF اتعمل)
  String get who => '$name|${unit.name}|${unit.tid}|${building ?? ''}';
}

const _defNames = <String>[
  'خالد محمد',
  'محمد السيد دندن',
  'احمد وليد',
  'محمد زكريا',
  'احمد مصطفى',
  'زياد أحمد',
  'مصطفى محمد',
  'ادهم ماهر',
  'احمد سعيد',
  'عبدالله محمد',
  'محمد مجدى',
  'سماح جمال',
  'امير حسين',
  'كريم صبرى',
  'احمد مجدى',
  'عمر فتحى',
  'محمد احمد',
  'احمد جابر',
  'باسم محمد',
  'باسم مصطفى',
  'احمد رمضان',
];

const _abis = ['تحت', 'فوق', 'المركز الزكي'];
const _borg = ['برج العرب', 'محرم بيك', 'ابيس', 'الرحلات', 'المنتزه'];
const _montaza = ['الاداري تحت', 'الاداري فوق', 'المركز الزكي'];
const _moharam = ['محرم بيك', 'محرم بيك 1', 'محرم بيك 2'];
const _agami = ['العجمي', 'الملاكي'];
const _qabbari = ['النقل'];

const _defUnits = <Unit>[
  Unit(1, 'أبيس 1', '50335710', _abis),
  Unit(2, 'أبيس 2', '50335993', _abis),
  Unit(3, 'أبيس 3', '50335987', _abis),
  Unit(4, 'برج العرب 1', '50325716', _borg),
  Unit(5, 'برج العرب 2', '50335998', _borg),
  Unit(6, 'برج العرب 3', '50335994', _borg),
  Unit(7, 'برج العرب 4', '50335711', _borg),
  Unit(8, 'المنتزه 1', '50382298', _montaza),
  Unit(9, 'المنتزه 2', '50382315', _montaza),
  Unit(10, 'المنتزه 3', '50383712', _montaza),
  Unit(11, 'محرم بك 1', '50382306', _moharam),
  Unit(12, 'محرم بك 2', '50382316', _moharam),
  Unit(13, 'العجمي 1', '50382308', _agami),
  Unit(14, 'العجمي 2', '50383706', _agami),
  Unit(15, 'أبيس (احتياطي)', '50325765', _abis),
  Unit(16, 'برج العرب (احتياطي 1)', '50322364', _borg),
  Unit(17, 'برج العرب (احتياطي 2)', '50322361', _borg),
  Unit(18, 'المنتزه (احتياطي)', '50382150', _montaza),
  Unit(19, 'محرم بك (احتياطي)', '50381092', _moharam),
  Unit(20, 'العجمي (احتياطي)', '50381077', _agami),
  Unit(21, 'القباري', '50382300', _qabbari),
  Unit(22, 'مصطفى كامل', '50383702'),
  Unit(23, 'مديرية الأمن', '50382312'),
  Unit(24, 'ميناء الإسكندرية', '50383699'),
  Unit(25, 'خدمات مصر', '50383700'),
];

/// البيانات الحالية: بتبدأ بالمدمجة وبعدين بتتحمّل من ملف الإكسل (assets/data.json).
/// لو الملف فيه غلط، التطبيق يكمل بالبيانات المدمجة.
class AppData {
  static List<String> names = List.of(_defNames);
  static List<Unit> units = List.of(_defUnits);
  static final ValueNotifier<int> rev = ValueNotifier(0);
  static final ValueNotifier<String> status = ValueNotifier('بيانات مدمجة');

  static bool _apply(String raw) {
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final n = (j['names'] as List)
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final u = (j['units'] as List)
          .map((e) => Unit.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
      if (n.isEmpty || u.isEmpty) return false;
      if (u.any((x) => x.name.isEmpty || x.tid.isEmpty)) return false;
      names = n;
      units = u;
      rev.value++;
      return true;
    } catch (e, st) {
      AppLog.e('_apply', e, st);
      return false;
    }
  }

  /// بيحمّل البيانات من ملف الإكسل اللي اتحوّل وقت البناء. لو فيه مشكلة بيكمل بالبيانات المدمجة.
  static Future<void> load() async {
    try {
      final raw = await rootBundle.loadString('assets/data.json');
      if (_apply(raw)) status.value = 'بيانات من ملف الإكسل';
    } catch (e, st) {
      AppLog.e('load', e, st);
    }
  }
}

// =====================================================================
//  أدوات الصور (خفيفة على الذاكرة)
// =====================================================================

// الفلتر بيتخزن بالرقم (index) في الإعدادات وفي EditParams: الأربعة الأولانيين مايتحركوش من مكانهم،
// وأي فلتر جديد بيتضاف في الآخر بس، عشان الصور والإعدادات القديمة تفضل شغالة.
enum ScanFilter {
  original,
  enhance,
  bw,
  receipt,
  gray,
  lighten,
  magic,
  document,
  sharpen,
  thermal,
  receiptBw,
  auto,
  clean,
  adaptive, // Append only: existing saved filter indices stay valid.
  gentle, // Fast color-preserving enhancement, append only.
  sheetAuto, // تحسين الشيت: تصوير مايل/إضاءة ضعيفة (أقوى من «إيصال»)، append only.
}

/// ترتيب وأسماء الفلاتر في الشاشة (الإيصالات الأول لأنها الأهم).
// الفلاتر الظاهرة في شاشة التعديل. (enhance وmagic وgray وbw اتخفّوا من القايمة: مكررين أو ضعاف
// للإيصالات، لكن لسه موجودين في الكود عشان الصور والإعدادات القديمة اللي اتخزنت بأرقامهم تفضل شغالة)
const kFilterOrder = <ScanFilter>[
  ScanFilter.receipt,
  ScanFilter.thermal,
  ScanFilter.receiptBw,
  ScanFilter.adaptive,
  ScanFilter.sheetAuto,
  ScanFilter.original,
  ScanFilter.gentle,
  ScanFilter.clean,
  ScanFilter.auto,
  ScanFilter.document,
  ScanFilter.lighten,
  ScanFilter.sharpen,
];

const kFilterLabels = <ScanFilter, String>{
  ScanFilter.original: 'أصلي',
  ScanFilter.gentle: 'تحسين خفيف',
  ScanFilter.receipt: 'إيصال',
  ScanFilter.thermal: 'حراري باهت',
  ScanFilter.receiptBw: 'فوتوكوبي',
  ScanFilter.auto: 'ضبط مستويات',
  ScanFilter.adaptive: 'تلقائي · إيصال / حراري / فوتوكوبي',
  ScanFilter.enhance: 'تحسين',
  ScanFilter.magic: 'ألوان',
  ScanFilter.document: 'مستند',
  ScanFilter.bw: 'أ/س',
  ScanFilter.gray: 'رمادي',
  ScanFilter.lighten: 'تفتيح',
  ScanFilter.sharpen: 'حدة',
  ScanFilter.clean: 'تنضيف',
  ScanFilter.sheetAuto: 'تحسين الشيت',
};

/// فلاتر الإيصال: بتعدي على _cleanJob (تقدير لون الورق وقسمة الصورة عليه) قبل أي مصفوفة ألوان.
bool isCleanFilter(ScanFilter f) =>
    f == ScanFilter.receipt ||
    f == ScanFilter.thermal ||
    f == ScanFilter.receiptBw ||
    f == ScanFilter.clean ||
    f == ScanFilter.sheetAuto;

/// الحراري الباهت وإيصال الأبيض والأسود بيستخدموا منحنى أقوى عشان الكتابة الخفيفة متختفيش.
bool usesThermalClean(ScanFilter f) => f == ScanFilter.thermal || f == ScanFilter.receiptBw;

/// قوة الحدة الفعلية: فلتر "حدة" بيضمن حد أدنى حتى لو السلايدر على صفر.
double effSharpness(ScanFilter f, double s) => f == ScanFilter.sharpen ? math.max(s, 0.7) : s;

/// شريط الفلاتر (بيتمرر أفقياً) ومشترك بين المحرر وشاشة الإيصالات.
class FilterBar extends StatelessWidget {
  final ScanFilter selected;
  final ValueChanged<ScanFilter>? onChanged;
  final ScanFilter? automaticChoice;
  const FilterBar({super.key, required this.selected, required this.onChanged, this.automaticChoice});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          for (final f in kFilterOrder)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 6),
              child: ChoiceChip(
                label: Text(f == ScanFilter.adaptive && automaticChoice != null
                    ? 'تلقائي: ${kFilterLabels[automaticChoice]}'
                    : (kFilterLabels[f] ?? f.name)),
                selected: f == selected,
                onSelected: onChanged == null ? null : (_) => onChanged!(f),
              ),
            ),
        ],
      ),
    );
  }
}

String errText(Object e) {
  if (e is FileSystemException && (e.osError?.errorCode == 28)) {
    return 'مساحة التليفون ممتلئة، امسح ملفات وجرب تاني';
  }
  final s = e.toString();
  return s.startsWith('Exception: ') ? s.substring(11) : s;
}

/// بايتات ByteData بالظبط (من غير ما نسحب باقي الـ buffer لو الـ view مش كل الـ buffer).
Uint8List _bytesOf(ByteData bd) => bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);

Future<ui.Image> _imageFromRgba(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// مصفوفة الألوان على الـ CPU (من غير رسم GPU) عشان الصورة متتشوهش.
Uint8List _matrixJob(Map<String, dynamic> a) {
  final src = a['src'] as Uint8List;
  final m = (a['m'] as List).cast<double>();
  final out = Uint8List(src.length);
  double cl(double v) => v < 0 ? 0 : (v > 255 ? 255 : v);
  for (var i = 0; i + 3 < src.length; i += 4) {
    final r = src[i].toDouble(), g = src[i + 1].toDouble(), b = src[i + 2].toDouble();
    out[i] = cl(m[0] * r + m[1] * g + m[2] * b + m[4]).round();
    out[i + 1] = cl(m[5] * r + m[6] * g + m[7] * b + m[9]).round();
    out[i + 2] = cl(m[10] * r + m[11] * g + m[12] * b + m[14]).round();
    out[i + 3] = 255;
  }
  return out;
}

/// حدة (Unsharp 3x3) على الـ CPU في Isolate. k من 0 لـ 1.
Uint8List _sharpenJob(Map<String, dynamic> a) {
  final src = a['src'] as Uint8List;
  final w = a['w'] as int, h = a['h'] as int;
  final k = ((a['k'] as num).toDouble() * 0.8).clamp(0.0, 0.9).toDouble();
  final out = Uint8List.fromList(src);
  final row = w * 4;
  for (var y = 1; y < h - 1; y++) {
    for (var x = 1; x < w - 1; x++) {
      final i = (y * w + x) * 4;
      for (var c = 0; c < 3; c++) {
        final j = i + c;
        final v = src[j] * (1 + 4 * k) - k * (src[j - 4] + src[j + 4] + src[j - row] + src[j + row]);
        out[j] = v < 0 ? 0 : (v > 255 ? 255 : v.round());
      }
    }
  }
  return out;
}

/// Save only already-observed state. Never await on the capture path.
void _rememberDiagnostic(String key, String value) {
  unawaited(SharedPreferences.getInstance().then((p) async {
    await p.setString(key, value);
  }).catchError((Object e, StackTrace st) {AppLog.e('diagnostic', e, st);}));
}

final _adaptiveCache = <String, ScanFilter>{};
/// Conservative per-image selection on a small preview. No OCR or network.
ScannerMode receiptScannerMode(ScanFilter filter,bool full) =>
    filter == ScanFilter.adaptive ? ScannerMode.base : (full ? ScannerMode.full : ScannerMode.base);

const automaticReceiptFilters = <ScanFilter>{ScanFilter.receipt, ScanFilter.thermal, ScanFilter.receiptBw, ScanFilter.sheetAuto};
/// One tiny-sample histogram. Select only the three receipt treatments requested.
ScanFilter chooseImageFilter(Uint8List rgba, int w, int h) {
  final hist=List<int>.filled(256,0);
  var n=0,colored=0,dark=0,ink=0;
  final x0=(w*.12).floor(),x1=(w*.88).ceil();
  final y0=(h*.12).floor(),y1=(h*.88).ceil();
  for(var y=y0;y<y1;y++)for(var x=x0;x<x1;x++) {
    final i=(y*w+x)*4;if(i+2>=rgba.length)continue;
    final r=rgba[i],g=rgba[i+1],b=rgba[i+2];
    final lum=(r*54+g*183+b*19)>>8;hist[lum]++;
    if(math.max(r,math.max(g,b))-math.min(r,math.min(g,b))>38)colored++;
    if(lum<120)dark++;if(lum<210)ink++;n++;
  }
  if(n<16)return ScanFilter.receipt;
  final low=_histPct(hist,n,.08),mid=_histPct(hist,n,.50),high=_histPct(hist,n,.92);
  // إضاءة ضعيفة فعلاً/ظل تقيل: «تحسين الشيت» الأقوى (تطبيع محلي أوسع + تباين وحدة أعلى).
  // الأصل بيتحفظ دايماً (baseOf) والموظف يقدر يغيّر الفلتر أو يقارن بالأصل قبل الحفظ.
  if(mid<150 || high<185)return ScanFilter.sheetAuto;
  // Warm/shadowed receipts need local paper normalization, not a mild RGB tint.
  if(colored/n>.07 || mid<170 || high<205)return ScanFilter.receipt;
  // Faint ink: use the thermal curve, without the harder photocopy threshold.
  if(high-low<65 || (dark/n<.015 && ink/n>.015))return ScanFilter.thermal;
  // Neutral bright paper with genuinely dark strokes suits photocopy.
  if(mid>218 && dark/n>=.015)return ScanFilter.receiptBw;
  return ScanFilter.receipt;
}

Future<ScanFilter> resolveImageFilter(String path) async {
  final cached = _adaptiveCache[path];
  if (cached != null) return cached;
  final sw = Stopwatch()..start();
  try {
    final bytes = (_hotImgPath == path ? _hotImgBytes : null) ?? await File(path).readAsBytes();
    final sz = await imageSize(bytes);
    final width = math.max(1, (sz.w * math.min(1.0, 160 / math.max(sz.w,sz.h))).round());
    final img = await decodeImage(bytes, maxWidth: width);
    final w = img.width, h = img.height;
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    final choice = bd == null ? ScanFilter.receipt : chooseImageFilter(_bytesOf(bd),w,h);
    if (_adaptiveCache.length >= 32) _adaptiveCache.remove(_adaptiveCache.keys.first);
    _adaptiveCache[path] = choice;
    AppLog.i('filter-select choice=${choice.name} sample=${w}x$h ${sw.elapsedMilliseconds}ms');
    return choice;
  } catch (e,st) {
    AppLog.e('filter-select',e,st);
    return ScanFilter.receipt;
  }
}

/// مستويات "التحسين التلقائي": أدنى قيمة للحبر، وأعلى قيمة لكل قناة (لون الورق) من نسخة مصغرة جداً (160px).
/// بيرجّع [أدنى، أعلى R، أعلى G، أعلى B] أو null.
Future<List<double>?> autoLevelsOf(Uint8List bytes) async {
  try {
    final img = await decodeImage(bytes, maxWidth: 160);
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    if (bd == null) return null;
    final px = _bytesOf(bd);
    final n = px.length ~/ 4;
    if (n < 16) return null;
    final hl = List<int>.filled(256, 0);
    final hc = List.generate(3, (_) => List<int>.filled(256, 0));
    for (var i = 0; i < n; i++) {
      final r = px[i * 4], g = px[i * 4 + 1], b = px[i * 4 + 2];
      hl[(r * 54 + g * 183 + b * 19) >> 8]++;
      hc[0][r]++;
      hc[1][g]++;
      hc[2][b]++;
    }
    int pct(List<int> h, double p) {
      final target = (n * p).floor();
      var acc = 0;
      for (var t = 0; t < 256; t++) {
        acc += h[t];
        if (acc >= target) return t;
      }
      return 255;
    }

    final lo = pct(hl, 0.01).clamp(0, 90).toInt();
    final out = <double>[lo.toDouble()];
    for (var c = 0; c < 3; c++) {
      out.add(pct(hc[c], 0.85).clamp(lo + 70, 255).toDouble());
    }
    return out;
  } catch (e, st) {
    AppLog.e('autoLevelsOf', e, st);
    return null;
  }
}

/// قص الهوامش البيضاء الفاضية (بعد تنضيف الإيصال). بيرجّع {out, w, h}، أو {w: 0} لو مفيش داعي للقص.
Map<String, dynamic> _trimJob(Map<String, dynamic> a) {
  final src = a['src'] as Uint8List;
  final w = a['w'] as int, h = a['h'] as int;
  final rows = List<int>.filled(h, 0), cols = List<int>.filled(w, 0);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      // حساسية أعلى للكتابة الحرارية الرمادية الخفيفة عند أطراف الإيصال.
      if (src[i] + src[i + 1] + src[i + 2] < 3 * 248) {
        rows[y]++;
        cols[x]++;
      }
    }
  }
  var y0 = 0, y1 = h - 1, x0 = 0, x1 = w - 1;
  while (y0 < h && rows[y0] < 2) {
    y0++;
  }
  while (y1 > y0 && rows[y1] < 2) {
    y1--;
  }
  while (x0 < w && cols[x0] < 2) {
    x0++;
  }
  while (x1 > x0 && cols[x1] < 2) {
    x1--;
  }
  if (y0 >= y1 || x0 >= x1) return <String, dynamic>{'w': 0};
  final px = math.max(6, (w * 0.03).round()), py = math.max(6, (h * 0.02).round());
  x0 = math.max(0, x0 - px);
  x1 = math.min(w - 1, x1 + px);
  y0 = math.max(0, y0 - py);
  y1 = math.min(h - 1, y1 + py);
  final nw = x1 - x0 + 1, nh = y1 - y0 + 1;
  // لو الناتج صغير جداً (الصورة فاضية تقريباً) أو مفيش هوامش تستاهل: منقصش
  if (nw < w * 0.2 || nh < h * 0.1 || nw * nh > w * h * 0.97) return <String, dynamic>{'w': 0};
  final out = Uint8List(nw * nh * 4);
  for (var y = 0; y < nh; y++) {
    final s = ((y + y0) * w + x0) * 4;
    out.setRange(y * nw * 4, (y + 1) * nw * 4, src, s);
  }
  return <String, dynamic>{'out': out, 'w': nw, 'h': nh};
}

Uint8List _rotateJob(Map<String, dynamic> a) {
  final src = a['src'] as Uint8List;
  final w = a['w'] as int, h = a['h'] as int, t = a['t'] as int;
  final ow = t.isOdd ? h : w, oh = t.isOdd ? w : h;
  final out = Uint8List(ow * oh * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var nx = 0, ny = 0;
      if (t == 1) {
        nx = h - 1 - y;
        ny = x;
      } else if (t == 2) {
        nx = w - 1 - x;
        ny = h - 1 - y;
      } else {
        nx = y;
        ny = w - 1 - x;
      }
      final si = (y * w + x) * 4, di = (ny * ow + nx) * 4;
      out[di] = src[si];
      out[di + 1] = src[si + 1];
      out[di + 2] = src[si + 2];
      out[di + 3] = 255;
    }
  }
  return out;
}

Future<ui.Image> decodeImage(Uint8List b, {int? maxWidth}) async {
  final c = await ui.instantiateImageCodec(b, targetWidth: maxWidth);
  final f = await c.getNextFrame();
  c.dispose();
  return f.image;
}

/// حماية الرامات في موبايلات الكاميرا العالية (48 ميجا وأكتر): أي صورة فوق ٢٤ ميجابكسل بتتصغّر
/// لـ ٢٤ ميجا بالظبط (نفس النسبة). اللي تحت كده مبيتلمسش خالص. ٢٤ ميجا = حوالي 5657×4243،
/// أكبر من الصورة المجمّعة (١٦ ميجا) ومن مقاس واتساب HD (4096)، فالأرقام الصغيرة بتفضل زي ما هي.
const kMaxImagePixels = 24000000;

/// العرض المطلوب عشان الصورة متعديش [maxPx]، أو null لو مش محتاجة تصغير.
int? capWidthFor(int w, int h, [int maxPx = kMaxImagePixels]) {
  if (w <= 0 || h <= 0 || w * h <= maxPx) return null;
  return math.max(1, (w * math.sqrt(maxPx / (w * h))).floor());
}

/// الضلع الأصغر المطلوب (لـ FlutterImageCompress) عشان الصورة متعديش [maxPx].
int? capShortSideFor(int w, int h, [int maxPx = kMaxImagePixels]) {
  if (w <= 0 || h <= 0 || w * h <= maxPx) return null;
  return math.max(1, (math.min(w, h) * math.sqrt(maxPx / (w * h))).floor());
}

/// فك صورة كاملة، بس لو فوق ٢٤ ميجا بتتفك على ٢٤ ميجا (بدل ما تقفل التطبيق من قلة الرام).
Future<ui.Image> decodeImageCapped(Uint8List b) async {
  int? cw;
  try {
    final sz = await imageSize(b);
    cw = capWidthFor(sz.w, sz.h);
    if (cw != null) AppLog.i('decode cap ${sz.w}x${sz.h} -> w$cw');
  } catch (_) {}
  return decodeImage(b, maxWidth: cw);
}

/// أبعاد الصورة من غير ما نفك ضغطها (سريع وبيوفر ذاكرة).
Future<({int w, int h})> imageSize(Uint8List bytes) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final d = await ui.ImageDescriptor.encoded(buf);
    final r = (w: d.width, h: d.height);
    d.dispose();
    return r;
  } finally {
    buf.dispose();
  }
}

Future<void> logImageQuality(String stage, Uint8List bytes,
    {ImageQualityProfile? profile}) async {
  try {
    final sz = await imageSize(bytes);
    AppLog.i('quality $kImageQualityRevision $stage ${sz.w}x${sz.h} '
        '${bytes.lengthInBytes}B profile=${profile?.id ?? "standard"}');
  } catch (e, st) {
    AppLog.e('quality.$stage', e, st);
  }
}

Future<double> imageAspect(String path) async {
  final s = await imageSize(await File(path).readAsBytes());
  return s.h / s.w;
}

/// مصفوفة الألوان النهائية: الفلتر الأساسي + تباين وسطوع (نفس المصفوفة للمعاينة وللحفظ).
/// y = k * (w·rgb + t0 - 127.5) + 127.5 + سطوع.  lv = مستويات "التلقائي": [أدنى، أعلى R، أعلى G، أعلى B].
List<double> editMatrix(ScanFilter f, double contrast, double brightness, [List<double>? lv]) {
  late List<List<double>> w;
  late List<double> t0; // إزاحة لكل قناة (R,G,B)
  const lr = 0.2126, lg = 0.7152, lb = 0.0722;

  List<List<double>> sat(double s, double c) => [
        [c * (lr * (1 - s) + s), c * lg * (1 - s), c * lb * (1 - s)],
        [c * lr * (1 - s), c * (lg * (1 - s) + s), c * lb * (1 - s)],
        [c * lr * (1 - s), c * lg * (1 - s), c * (lb * (1 - s) + s)],
      ];

  switch (f) {
    case ScanFilter.adaptive: // Resolved before preview/render; identity is the safe fallback.
    case ScanFilter.original:
    case ScanFilter.receipt: // المعالجة الحقيقية في _cleanJob، والمصفوفة هنا للتباين والسطوع بس
    case ScanFilter.sheetAuto:
    case ScanFilter.thermal:
    case ScanFilter.clean:
    case ScanFilter.sharpen: // الحدة بتتطبق في _sharpenJob
      w = [
        [1.0, 0.0, 0.0],
        [0.0, 1.0, 0.0],
        [0.0, 0.0, 1.0],
      ];
      t0 = [0.0, 0.0, 0.0];
      break;
    case ScanFilter.gentle:
      w = [[1.08, 0.0, 0.0], [0.0, 1.08, 0.0], [0.0, 0.0, 1.08]];
      t0 = List<double>.filled(3, -7.0);
      break;
    case ScanFilter.enhance:
      {
        const c = 1.3;
        w = [
          [c, 0.0, 0.0],
          [0.0, c, 0.0],
          [0.0, 0.0, c],
        ];
        t0 = List<double>.filled(3, 127.5 * (1 - c) + 10);
        break;
      }
    case ScanFilter.bw:
      {
        // أبيض وأسود عالي التباين (مناسب للإيصالات الحرارية الباهتة)
        const c = 1.7;
        const r = lr * c, g = lg * c, b = lb * c;
        w = [
          [r, g, b],
          [r, g, b],
          [r, g, b],
        ];
        t0 = List<double>.filled(3, 127.5 * (1 - c) + 40);
        break;
      }
    case ScanFilter.gray:
      w = [
        [lr, lg, lb],
        [lr, lg, lb],
        [lr, lg, lb],
      ];
      t0 = [0.0, 0.0, 0.0];
      break;
    case ScanFilter.lighten:
      {
        const c = 1.1;
        w = [
          [c, 0.0, 0.0],
          [0.0, c, 0.0],
          [0.0, 0.0, c],
        ];
        t0 = List<double>.filled(3, 38.0);
        break;
      }
    case ScanFilter.magic:
      {
        // ألوان أنشط وتباين أعلى
        const c = 1.2;
        w = sat(1.4, c);
        t0 = List<double>.filled(3, 127.5 * (1 - c) + 12);
        break;
      }
    case ScanFilter.document:
      {
        // ألوان أهدى وورق أنصع ونص أغمق
        const c = 1.35;
        w = sat(0.75, c);
        t0 = List<double>.filled(3, 127.5 * (1 - c) + 22);
        break;
      }
    case ScanFilter.receiptBw:
      // Photocopy tone and grayscale are applied once inside _cleanJob.
      w = sat(1.0, 1.0);
      t0 = List<double>.filled(3, 0.0);
      break;
    case ScanFilter.auto:
      {
        final l = (lv != null && lv.length == 4) ? lv : const <double>[0.0, 255.0, 255.0, 255.0];
        final lo = l[0];
        double sc(int c) => 255 / math.max(40.0, l[1 + c] - lo);
        w = [
          [sc(0), 0.0, 0.0],
          [0.0, sc(1), 0.0],
          [0.0, 0.0, sc(2)],
        ];
        t0 = [-sc(0) * lo, -sc(1) * lo, -sc(2) * lo];
        break;
      }
  }
  final k = 1 + contrast;
  return [
    for (var i = 0; i < 3; i++) ...[
      k * w[i][0],
      k * w[i][1],
      k * w[i][2],
      0.0,
      k * (t0[i] - 127.5) + 127.5 + brightness * 100,
    ],
    0.0, 0.0, 0.0, 1.0, 0.0, // صف الشفافية: ColorFilter.matrix لازم 20 رقم وإلا التطبيق يقفل
  ];
}

/// فلتر "إيصال": بيقسم الصورة بلاطات، يقدّر لون الورق في كل بلاطة (أفتح 20%)،
/// ويقسم الصورة عليه. النتيجة: ورق أبيض متساوي، الأزرق/الظلال بتروح، الحبر يفضل واضح.
/// بيشتغل في Isolate.
Uint8List _cleanJob(Map<String, dynamic> a) {
  final src = a['src'] as Uint8List;
  final w = a['w'] as int, h = a['h'] as int;
  final gray = a['gray'] as bool;
  final photocopy = (a['photocopy'] as bool?) ?? false;
  final th = (a['th'] as bool?) ?? false; // Thermal paper: finer background grid and its own smooth curve.
  final plain = (a['plain'] as bool?) ?? false; // تنضيف بس: إزالة ظلال وإضاءة من غير منحنى ألوان
  // «تحسين الشيت»: بلاطات أكبر (خلفية أنعم فالظل المتدرج بيروح من غير هالة حوالين الإيصالات)
  // + تقدير ورق أفتح + منحنى تباين وحدة أقوى. اتعاير محلياً على صفحات حقيقية مُضعّفة صناعياً
  // (إضاءة ضعيفة/ظل/دفء/ضبابية): تباين وحدة أعلى من «إيصال» بحوالي ٨-١٠٪.
  final sheet = (a['sheet'] as bool?) ?? false;
  final bs = math.max(th ? 12 : 16, (math.max(w, h) / (th ? 48 : (sheet ? 24 : 40))).round());
  final gw = (w + bs - 1) ~/ bs, gh = (h + bs - 1) ~/ bs;
  final bg = List.generate(3, (_) => List<double>.filled(gw * gh, 255.0));
  final hist = List<int>.filled(256, 0);

  for (var gy = 0; gy < gh; gy++) {
    for (var gx = 0; gx < gw; gx++) {
      final x0 = gx * bs, y0 = gy * bs;
      final x1 = math.min(w, x0 + bs), y1 = math.min(h, y0 + bs);
      hist.fillRange(0, 256, 0);
      for (var y = y0; y < y1; y++) {
        var i = (y * w + x0) * 4;
        for (var x = x0; x < x1; x++, i += 4) {
          hist[(src[i] * 54 + src[i + 1] * 183 + src[i + 2] * 19) >> 8]++;
        }
      }
      final target = ((x1 - x0) * (y1 - y0) * (sheet ? 0.85 : 0.8)).floor();
      var acc = 0, thr = 255;
      for (var t = 0; t < 256; t++) {
        acc += hist[t];
        if (acc >= target) {
          thr = t;
          break;
        }
      }
      var sr = 0, sg = 0, sb = 0, n = 0;
      for (var y = y0; y < y1; y++) {
        var i = (y * w + x0) * 4;
        for (var x = x0; x < x1; x++, i += 4) {
          if (((src[i] * 54 + src[i + 1] * 183 + src[i + 2] * 19) >> 8) >= thr) {
            sr += src[i];
            sg += src[i + 1];
            sb += src[i + 2];
            n++;
          }
        }
      }
      if (n > 0) {
        final k = gy * gw + gx;
        bg[0][k] = sr / n;
        bg[1][k] = sg / n;
        bg[2][k] = sb / n;
      }
    }
  }

  List<double> blur(List<double> g) {
    final o = List<double>.filled(g.length, 0);
    for (var y = 0; y < gh; y++) {
      for (var x = 0; x < gw; x++) {
        var s = 0.0;
        for (var dy = -1; dy <= 1; dy++) {
          for (var dx = -1; dx <= 1; dx++) {
            final yy = (y + dy).clamp(0, gh - 1).toInt();
            final xx = (x + dx).clamp(0, gw - 1).toInt();
            s += g[yy * gw + xx];
          }
        }
        o[y * gw + x] = s / 9;
      }
    }
    return o;
  }

  for (var c = 0; c < 3; c++) {
    bg[c] = blur(blur(bg[c]));
  }

  // One smooth tone curve after local paper normalization. No stacked
  // thermal + threshold curve, and no discontinuity around pale strokes.
  final wp = th ? 242.0 : (plain ? 255.0 : (sheet ? 235.0 : 238.0));
  final gam = photocopy ? 1.25 : (th ? 1.65 : (plain ? 1.0 : (sheet ? 1.35 : 1.25)));
  final black = photocopy ? 45.0 : 0.0;
  final lut = List<int>.generate(256, (i) {
    final t = ((i - black) / (wp - black)).clamp(0.0, 1.0);
    return (255.0 * math.pow(t, gam)).round().clamp(0, 255).toInt();
  });

  final cx0 = List<int>.filled(w, 0), cx1 = List<int>.filled(w, 0);
  final ctx = List<double>.filled(w, 0);
  for (var x = 0; x < w; x++) {
    final fx = ((x + 0.5) / bs - 0.5).clamp(0.0, gw - 1.0).toDouble();
    cx0[x] = fx.floor();
    cx1[x] = math.min(gw - 1, cx0[x] + 1);
    ctx[x] = fx - cx0[x];
  }

  final out = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    final fy = ((y + 0.5) / bs - 0.5).clamp(0.0, gh - 1.0).toDouble();
    final y0 = fy.floor();
    final y1 = math.min(gh - 1, y0 + 1);
    final ty = fy - y0;
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      final tx = ctx[x];
      final a0 = y0 * gw + cx0[x], a1 = y0 * gw + cx1[x];
      final b0 = y1 * gw + cx0[x], b1 = y1 * gw + cx1[x];
      // حساب القنوات مباشرة بدون إنشاء List أو دالة محلية لكل بكسل.
      final paperR = (bg[0][a0] * (1 - tx) + bg[0][a1] * tx) * (1 - ty) +
          (bg[0][b0] * (1 - tx) + bg[0][b1] * tx) * ty;
      final paperG = (bg[1][a0] * (1 - tx) + bg[1][a1] * tx) * (1 - ty) +
          (bg[1][b0] * (1 - tx) + bg[1][b1] * tx) * ty;
      final paperB = (bg[2][a0] * (1 - tx) + bg[2][a1] * tx) * (1 - ty) +
          (bg[2][b0] * (1 - tx) + bg[2][b1] * tx) * ty;
      var vr = src[i] * 255 / (paperR < 40 ? 40 : paperR);
      var vg = src[i + 1] * 255 / (paperG < 40 ? 40 : paperG);
      var vb = src[i + 2] * 255 / (paperB < 40 ? 40 : paperB);
      if (vr > 255) vr = 255;
      if (vg > 255) vg = 255;
      if (vb > 255) vb = 255;
      int r, g, b;
      if (photocopy) {
        final lum = ((vr * 54 + vg * 183 + vb * 19) / 256).round().clamp(0, 255);
        r = g = b = lut[lum];
      } else {
        r = lut[vr.round()]; g = lut[vg.round()]; b = lut[vb.round()];
        if (gray) {
          final l = (r * 54 + g * 183 + b * 19) >> 8;
          r = g = b = l;
        }
      }
      out[i] = r;
      out[i + 1] = g;
      out[i + 2] = b;
      out[i + 3] = 255;
    }
  }

  // حدة ذكية تحسّن النص وتمنع تشويش الورق الأبيض
  final k = th ? 0.30 : (plain ? 0.15 : (sheet ? 0.45 : 0.35));
  final cp = Uint8List.fromList(out);
  final row = w * 4;
  for (var y = 1; y < h - 1; y++) {
    for (var x = 1; x < w - 1; x++) {
      final i = (y * w + x) * 4;
      if (th && cp[i] > 246 && cp[i + 1] > 246 && cp[i + 2] > 246) continue;
      for (var c = 0; c < 3; c++) {
        final j = i + c;
        final v = cp[j] * (1 + 4 * k) - k * (cp[j - 4] + cp[j + 4] + cp[j - row] + cp[j + row]);
        out[j] = v < 0 ? 0 : (v > 255 ? 255 : v.round());
      }
    }
  }
  return out;
}

/// بتطبّق فلتر الإيصال على ui.Image وبترجّع صورة جديدة (الأصلية مبتتمسحش).
Future<ui.Image> cleanUiImage(ui.Image img,
    {bool gray = false, bool thermal = false, bool plain = false, bool photocopy = false,
     bool sheet = false}) async {
  final w = img.width, h = img.height;
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (bd == null) throw Exception('تعذر قراءة الصورة');
  final rgba = await compute(_cleanJob, <String, dynamic>{
    'src': bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes),
    'plain': plain,
    'w': w,
    'h': h,
    'gray': gray,
    'th': thermal,
    'photocopy': photocopy,
    'sheet': sheet,
  });
  final comp = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, comp.complete);
  return comp.future;
}

Future<Uint8List> applyFilter(Uint8List bytes, ScanFilter f,
    {ImageQualityProfile? profile}) async {
  if (f == ScanFilter.adaptive) {
    try {
    // Byte-based callers do not have a path. Select on a tiny decode first.
    final sz = await imageSize(bytes);
    final width = math.max(1, (sz.w * math.min(1.0, 160 / math.max(sz.w,sz.h))).round());
    final sample = await decodeImage(bytes, maxWidth: width);
    final bd = await sample.toByteData(format: ui.ImageByteFormat.rawRgba);
    final choice = bd == null ? ScanFilter.receipt : chooseImageFilter(_bytesOf(bd),sample.width,sample.height);
    sample.dispose();
    return await applyFilter(bytes, choice, profile: profile);
    } catch (e,st) {
      AppLog.e('filter-select.bytes',e,st);
      return bytes;
    }
  }
  if (f == ScanFilter.original) return bytes;
  try {
    final img = await decodeImageCapped(bytes);
    final w = img.width, h = img.height;
    ui.Image out;
    if (isCleanFilter(f)) {
      final c = await cleanUiImage(img, thermal: usesThermalClean(f),
          plain: f == ScanFilter.clean, photocopy: f == ScanFilter.receiptBw,
          sheet: f == ScanFilter.sheetAuto);
      out = c;
    } else {
      final raw = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (raw == null) throw Exception('تعذر قراءة الصورة');
      final lv = f == ScanFilter.auto ? await autoLevelsOf(bytes) : null;
      var rgba = await compute(
          _matrixJob, <String, dynamic>{'src': _bytesOf(raw), 'm': editMatrix(f, 0, 0, lv)});
      if (f == ScanFilter.sharpen) {
        rgba = await compute(
            _sharpenJob, <String, dynamic>{'src': rgba, 'w': w, 'h': h, 'k': effSharpness(f, 0)});
      }
      out = await _imageFromRgba(rgba, w, h);
    }
    final bd = await out.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    out.dispose();
    return await FlutterImageCompress.compressWithList(
      _bytesOf(bd!),
      minWidth: w,
      minHeight: h,
      quality: await Store.jpegQuality(profile: profile),
      format: CompressFormat.jpeg,
    );
  } catch (e, st) {
    AppLog.e('applyFilter', e, st);
    return bytes; // لو الفلتر فشل (ذاكرة) نكمل بالصورة الأصلية
  }
}

/// فحص جودة الصورة (Isolate). اتعاير على صور باتش حقيقية مع اهتزاز/ضبابية صناعية:
/// - الحدة: لكل مربع فيه كتابة في نص الصورة (70%) بنقيس نسبة طاقة المشتقة التانية للأولى
///   (مش متأثرة بالتباين ولا الإضاءة)، والضبابية بتنزّلها. بناخد ربيع المربعات الأحدّ.
/// - الاهتزاز في اتجاه واحد: طاقة الحواف الأفقية مقابل الرأسية بتختل جامد.
/// - اللمعة: بقعة محروقة (≥250) جوه ورقة مش محروقة كلها.
Map<String, dynamic> _qualityJob(Map<String, dynamic> a) {
  final px = a['px'] as Uint8List;
  final w = a['w'] as int, h = a['h'] as int;
  final lum = Float32List(w * h);
  final hist = List<int>.filled(256, 0);
  for (var i = 0; i < w * h; i++) {
    final l = (px[i * 4] * 54 + px[i * 4 + 1] * 183 + px[i * 4 + 2] * 19) >> 8;
    lum[i] = l.toDouble();
    hist[l]++;
  }
  var acc = 0, p90 = 255;
  for (var t = 0; t < 256; t++) {
    acc += hist[t];
    if (acc >= w * h * 0.9) {
      p90 = t;
      break;
    }
  }
  final x0 = (w * 0.15).floor(), y0 = (h * 0.15).floor();
  final x1 = (w * 0.85).floor(), y1 = (h * 0.85).floor();
  const tile = 48;
  final ratios = <double>[];
  var ex = 0.0, ey = 0.0;
  for (var ty = y0; ty + tile <= y1; ty += tile) {
    for (var tx = x0; tx + tile <= x1; tx += tile) {
      var s = 0.0, s2 = 0.0;
      for (var y = ty; y < ty + tile; y++) {
        for (var x = tx; x < tx + tile; x++) {
          final v = lum[y * w + x];
          s += v;
          s2 += v * v;
        }
      }
      const n = tile * tile;
      final sd = math.sqrt(math.max(0.0, s2 / n - (s / n) * (s / n)));
      if (sd < 14) continue; // مربع فاضي (ورق أبيض أو خلفية سادة)
      var dx2 = 0.0, dy2 = 0.0, dxx2 = 0.0, dyy2 = 0.0;
      var ndx = 0, ndy = 0, ndxx = 0, ndyy = 0;
      for (var y = ty; y < ty + tile; y++) {
        final r = y * w;
        for (var x = tx; x < tx + tile; x++) {
          final c = lum[r + x];
          if (x + 1 < tx + tile) { final d = lum[r + x + 1] - c; dx2 += d * d; ndx++; }
          if (y + 1 < ty + tile) { final d = lum[r + w + x] - c; dy2 += d * d; ndy++; }
          if (x > tx && x + 1 < tx + tile) {
            final d = 2 * c - lum[r + x - 1] - lum[r + x + 1]; dxx2 += d * d; ndxx++;
          }
          if (y > ty && y + 1 < ty + tile) {
            final d = 2 * c - lum[r - w + x] - lum[r + w + x]; dyy2 += d * d; ndyy++;
          }
        }
      }
      final mdx = dx2 / ndx, mdy = dy2 / ndy;
      ex += mdx;
      ey += mdy;
      final rx = (dxx2 / ndxx) / math.max(1e-6, mdx);
      final ry = (dyy2 / ndyy) / math.max(1e-6, mdy);
      ratios.add(math.min(rx, ry));
    }
  }
  double? sharp;
  double? aniso;
  if (ratios.length >= 4) {
    ratios.sort();
    sharp = ratios[(ratios.length * 0.75).floor()];
    aniso = math.min(ex, ey) / math.max(1e-6, math.max(ex, ey));
  }
  // اللمعة: نسبة البكسلات المحروقة في نص الصورة، بشرط إن الورقة نفسها مش بيضا محروقة كلها
  final rh = List<int>.filled(256, 0);
  var rn = 0, sat = 0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      final v = lum[y * w + x].toInt();
      rh[v]++;
      rn++;
      if (v >= 250) sat++;
    }
  }
  var p75 = 255;
  acc = 0;
  for (var t = 0; t < 256; t++) {
    acc += rh[t];
    if (acc >= rn * 0.75) {
      p75 = t;
      break;
    }
  }
  final satFrac = rn == 0 ? 0.0 : sat / rn;
  // تفاوت الظل: متوسط سطوع أرباع نص الصورة. ظل إيد/موبايل على جزء من الشيت
  // بينزّل ربع عن الباقي جامد، بينما الكتابة لوحدها متعملش فرق بالحجم ده.
  final qSum = List<double>.filled(4, 0);
  final qCnt = List<int>.filled(4, 0);
  final mx = (x0 + x1) ~/ 2, my = (y0 + y1) ~/ 2;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      final qi = (y >= my ? 2 : 0) + (x >= mx ? 1 : 0);
      qSum[qi] += lum[y * w + x];
      qCnt[qi]++;
    }
  }
  var quadMin = 255.0, quadMax = 0.0;
  for (var i = 0; i < 4; i++) {
    if (qCnt[i] == 0) continue;
    final m = qSum[i] / qCnt[i];
    if (m < quadMin) quadMin = m;
    if (m > quadMax) quadMax = m;
  }
  return <String, dynamic>{
    'p90': p90,
    'sharp': sharp,
    'aniso': aniso,
    'tiles': ratios.length,
    'sat': satFrac,
    'p75': p75,
    'quadMin': quadMin,
    'quadMax': quadMax,
  };
}

/// قرار التحذير من نتيجة الفحص (منفصل عشان يتجرّب لوحده).
String? qualityVerdict(Map<String, dynamic> r, {bool sheet = false}) {
  final p90 = r['p90'] as int;
  final sharp = (r['sharp'] as num?)?.toDouble();
  final aniso = (r['aniso'] as num?)?.toDouble();
  final sat = (r['sat'] as num).toDouble();
  final p75 = r['p75'] as int;
  if (p90 < 130) return 'الإضاءة ضعيفة، صوّر في مكان أنور';
  if (sharp != null && sharp < 0.42) {
    return 'الصورة مش حادة (مهزوزة أو الفوكس مش مظبوط). ثبّت إيدك واضغط على الورقة للفوكس وصوّر تاني';
  }
  if (aniso != null && aniso < 0.26) {
    return 'الصورة مهزوزة (الإيد اتحركت وقت التصوير). ثبّت الموبايل وصوّر تاني';
  }
  if (sat >= 0.01 && sat < 0.6 && p75 < 240) {
    return 'في لمعة على الورقة ممكن تمسح أرقام. ميّل الموبايل شوية أو اطفي الكشاف وصوّر تاني';
  }
  // ظل على جزء من الشيت (لصور الإيصالات بس، عشان مكتب غامق في صورة باتش مينبّهش على الفاضي).
  // تنبيه بس: «تحسين الشيت» بيعالج أغلبه، والموظف يقدر يكمّل زي ما هو.
  if (sheet) {
    final qMin = (r['quadMin'] as num?)?.toDouble();
    final qMax = (r['quadMax'] as num?)?.toDouble();
    if (qMin != null && qMax != null && qMax - qMin > 70 && qMin < 150 && qMax > 200) {
      return 'في ظل على جزء من الشيت. لو الأرقام باينة كمّل، وفلتر «تحسين الشيت» هيظبطه، أو صوّر من غير ما إيدك/الموبايل يعملوا ظل';
    }
  }
  return null;
}

/// تنبيه دقة الشيت: أصغر ضلع أقل من كده الأرقام الصغيرة في ١٠-١٥ إيصال بتضعف في العدّ.
/// null = الدقة كفاية. تنبيه بس، مبيمنعش الحفظ ولا الإرسال.
String? sheetResolutionHint(int w, int h) {
  if (w <= 0 || h <= 0) return null;
  if (math.min(w, h) >= 1300) return null;
  return 'دقة الصورة قليلة ($w×$h) والأرقام الصغيرة ممكن متتقراش. قرّب الموبايل من الشيت أو صوّر بكاميرا A2R بأقصى دقة';
}

/// إرشاد تأطير حي من أركان الورقة المكتشفة (TL,TR,BR,BL كنسب 0..1 من المعاينة).
/// [aspect] = عرض المعاينة/طولها عشان زاوية الميل تتحسب صح. بيرجّع إرشاد واحد
/// بالأولوية (حافة مقصوصة ← بعيد ← منظور/ميل ← لفّة) أو null لو التأطير تمام.
/// إرشاد بس: مبيمنعش التصوير ولا التصوير التلقائي.
String? sheetGuideHint(List<Offset>? q, {double aspect = 0.5}) {
  if (q == null || q.length != 4) return null;
  var minX = 1.0, minY = 1.0, maxX = 0.0, maxY = 0.0;
  for (final o in q) {
    minX = math.min(minX, o.dx);
    minY = math.min(minY, o.dy);
    maxX = math.max(maxX, o.dx);
    maxY = math.max(maxY, o.dy);
  }
  if (minX < 0.02 || minY < 0.02 || maxX > 0.98 || maxY > 0.98) {
    return 'الورقة لازقة في حرف الشاشة — بعّد الموبايل سنة عشان الحواف متتقصش';
  }
  final topW = (q[1] - q[0]).distance, botW = (q[2] - q[3]).distance;
  final leftH = (q[3] - q[0]).distance, rightH = (q[2] - q[1]).distance;
  final wAvg = (topW + botW) / 2;
  if (wAvg < 0.62) {
    return 'قرّب الموبايل شوية وخلّي الشيت يملأ الإطار — كده الأرقام هتطلع أوضح';
  }
  double ratio(double a, double b) =>
      (math.max(a, b) - math.min(a, b)) / math.max(0.01, math.max(a, b));
  if (ratio(topW, botW) > 0.12 || ratio(leftH, rightH) > 0.12) {
    return 'الموبايل مايل على الورقة — خلّيه موازي للمكتب ووسّط الشيت في الإطار';
  }
  final ang = math.atan2(q[1].dy - q[0].dy, (q[1].dx - q[0].dx) * aspect).abs();
  if (ang > 0.07) {
    return 'الشيت ملفوف سنة — عدّله أو لفّ الموبايل عشان الصفوف تبقى مستقيمة';
  }
  return null;
}

/// فحص سريع بعد التصوير داخل Isolate (بدون تجميد الواجهة): بيرجّع رسالة تحذير أو null لو الصورة تمام.
/// بيتعمل على نسخة لحد 1200 بكسل (مش 400) عشان الكلام الصغير في الإيصال يبان لو مهزوز.
Future<String?> qualityWarning(String path, {bool sheet = false}) async {
  try {
    final raw = await File(path).readAsBytes();
    final sz = await imageSize(raw);
    if (sheet) {
      final res = sheetResolutionHint(sz.w, sz.h);
      if (res != null) return res;
    }
    final img = await decodeImage(raw, maxWidth: sz.w > 1200 ? 1200 : null);
    final w = img.width, h = img.height;
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    if (bd == null || w < 16 || h < 16) return null;
    final r = await compute(_qualityJob, <String, dynamic>{
      'px': _bytesOf(bd),
      'w': w,
      'h': h,
    });
    AppLog.i('quality ${w}x$h p90=${r['p90']} sharp=${(r['sharp'] as num?)?.toStringAsFixed(2)} '
        'aniso=${(r['aniso'] as num?)?.toStringAsFixed(2)} tiles=${r['tiles']} '
        'sat=${((r['sat'] as num) * 100).toStringAsFixed(1)}% p75=${r['p75']}');
    return qualityVerdict(r, sheet: sheet);
  } catch (e, st) {
    AppLog.e('qualityWarning', e, st);
    return null;
  }
}

Future<bool> _decodesOk(Uint8List b) async {
  try {
    final s = await imageSize(b);
    return s.w > 0 && s.h > 0;
  } catch (e, st) {
    AppLog.e('_decodesOk', e, st);
    return false;
  }
}

/// كاش مؤقت في الرام لآخر صورة اتصوّرت عشان شاشة التعديل تعرضها فوراً بدون إعادة قراءة من الذاكرة.
String? _hotImgPath;
Uint8List? _hotImgBytes;

Uint8List? _takeHotBytes(String path) {
  if (_hotImgPath == path && _hotImgBytes != null) {
    final b = _hotImgBytes;
    _hotImgPath = null;
    _hotImgBytes = null;
    return b;
  }
  return null;
}

/// بينسخ المصدر لمجلد التطبيق الدائم ويضيفه للمحفوظات (مسح يدوي بس) لما التحويل يفشل.
Future<void> _retainFailedCapture(String src) async {
  try {
    final dir = (await Store.dir()).path;
    var keep = src;
    if (!src.startsWith(dir)) {
      final dot = src.lastIndexOf('.');
      final ext = dot > src.lastIndexOf('/') ? src.substring(dot) : '.jpg';
      keep = '$dir/capture_${DateTime.now().microsecondsSinceEpoch}$ext';
      await File(src).copy(keep);
    }
    final p = await SharedPreferences.getInstance();
    final a = p.getStringList('archive') ?? [];
    if (!a.contains(keep)) a.add(keep);
    await p.setStringList('archive', a);
  } catch (e, st) {
    AppLog.e('retainFailedCapture', e, st);
  }
}

bool _isJpegHeader(Uint8List b) => b.length > 100 && b[0] == 0xFF && b[1] == 0xD8;

/// نسخ الصورة من مكان الماسح المؤقت لمكان ثابت كـ JPEG واحد مضغوط (مرة واحدة بس).
/// وبعدها بيتطبق الفلتر لو الموظف اختاره.
Future<String> persistImage(String src, String name,
    {ScanFilter filter = ScanFilter.original,
    bool applyNow = true,
    bool keepOriginal = false,
    ImageQualityProfile? profile}) async {
  final automaticFilter = filter == ScanFilter.adaptive;
  if (automaticFilter) filter = await resolveImageFilter(src);
  final swPersist = Stopwatch()..start();
  final capturedProfile = _captureProfiles.remove(src);
  profile ??= capturedProfile;
  final mode = await Store.perfMode();
  final maxSide = getMaxSide(mode, profile: profile);
  Uint8List? bytes;
  int? srcCapSide; // لو المصدر فوق ٢٤ ميجا: الضلع الأصغر اللي يخليه ٢٤ ميجا
  // Receipt input keeps its real source JPEG. Filtering/cropping encodes once later.
  if (keepOriginal || profile != null) {
    // صور ماسح جوجل بتيجي مقصوصة ومعدولة جاهزة: نحفظها بأصلها بدون إعادة ضغط أو تصغير عشان متقلش جودتها
    try {
      final raw = await File(src).readAsBytes();
      if (_isJpegHeader(raw)) {
        final sz = await imageSize(raw);
        srcCapSide = capShortSideFor(sz.w, sz.h);
        if (sz.w > 0 && sz.h > 0 && srcCapSide == null &&
            (profile != null || math.max(sz.w, sz.h) <= 4096)) {
          bytes = raw;
          await logImageQuality('source-preserved', raw, profile: profile);
        }
      }
    } catch (e, st) {
      AppLog.e('persistImage.orig', e, st);
    }
  }
  if (bytes == null) {
    try {
      if (srcCapSide == null && !(keepOriginal || profile != null)) {
        // المسار العادي: بنعرف المقاس من الهيدر بس (من غير فك الصورة)
        try {
          final hdr = await File(src).readAsBytes();
          final sz = await imageSize(hdr);
          srcCapSide = capShortSideFor(sz.w, sz.h);
        } catch (_) {}
      }
      final side = srcCapSide == null ? maxSide : math.min(maxSide, srcCapSide);
      bytes = await FlutterImageCompress.compressWithFile(
        src,
        minWidth: side,
        minHeight: side,
        quality: await Store.jpegQuality(profile: profile),
        format: CompressFormat.jpeg,
        keepExif: false,
      );
    } catch (e, st) {
      AppLog.e('persistImage', e, st);
    }
  }
  AppLog.i('t persist.compress ${swPersist.elapsedMilliseconds}ms');
  if (bytes != null && !_isJpegHeader(bytes)) bytes = null;
  if (bytes == null) {
    try {
      final raw = await File(src).readAsBytes();
      final rsz = await imageSize(raw);
      final cw = capWidthFor(rsz.w, rsz.h);
      final img = await decodeImage(raw,
          maxWidth: cw == null ? maxSide : math.min(cw, maxSide));
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      final w = img.width, h = img.height;
      img.dispose();
      bytes = await FlutterImageCompress.compressWithList(
        _bytesOf(bd!),
        minWidth: w,
        minHeight: h,
        quality: await Store.jpegQuality(profile: profile),
        format: CompressFormat.jpeg,
      );
    } catch (e, st) {
      AppLog.e('persistImage', e, st);
    }
  }
  if (bytes == null || !_isJpegHeader(bytes)) {
    // اللقطة متضيعش: بنحفظ المصدر في مجلد التطبيق (ويظهر تحت «ملفاتي») قبل ما نبلّغ بالفشل
    await _retainFailedCapture(src);
    throw Exception('الصورة دي ماتحوّلتش لـ JPEG، الأصل اتحفظ تحت «ملفاتي». جرّب تاني أو افتحه من هناك');
  }
  await logImageQuality('ingest', bytes, profile: profile);
  final f = File('${(await Store.dir()).path}/$name');
  if (profile != null) await Store.setQualityProfile(f.path, profile);
  if (filter != ScanFilter.original) {
    // نسخة من غير فلتر عشان التعديل بعد كده يبقى ممكن يرجّع الأصلي (بدون flush لعدم تعطيل الواجهة)
    // Receipt ingest keeps one source file until the first final render.
    // Standard/legacy images retain their existing base-file behavior.
    if (profile == null) await File(Store.baseOf(f.path)).writeAsBytes(bytes);
    await Store.setEdit(f.path, EditParams(filter: automaticFilter ? ScanFilter.adaptive : filter));
    if (profile != null && !applyNow) await Store.setEditPending(f.path, true);
  }
  final tFilter = swPersist.elapsedMilliseconds;
  // applyNow=false: بنحفظ الصورة من غير فلتر (شاشة التعديل بتطبّقه على المعاينة) عشان الانتقال يبقى فوري
  if (applyNow) {
    // Receipt sources remain untouched until the final crop/filter render.
    if (profile != null && filter != ScanFilter.original) {
      await f.writeAsBytes(bytes);
      final rendered = await renderEditedPage(f.path, 'ingest_', EditParams(filter: filter));
      final renderedBase = File(Store.baseOf(rendered));
      if (await renderedBase.exists()) await renderedBase.rename(Store.baseOf(f.path));
      await File(rendered).rename(f.path);
      await Store.del(rendered);
    } else {
      bytes = await applyFilter(bytes, filter, profile: profile);
      await f.writeAsBytes(bytes);
    }
  } else {
    _hotImgPath = f.path;
    _hotImgBytes = bytes;
    await f.writeAsBytes(bytes);
  }
  AppLog.i('t persist.filter ${swPersist.elapsedMilliseconds - tFilter}ms total ${swPersist.elapsedMilliseconds}ms');
  return f.path;
}

// =====================================================================
//  ورقة البيانات
// =====================================================================

String _isoLtr(String s) => '\u2066$s\u2069';

TextPainter _tp(String t, double fs, TextDirection d) => TextPainter(
      text: TextSpan(
          text: t,
          style: TextStyle(color: Colors.black, fontSize: fs, fontWeight: FontWeight.bold)),
      textDirection: d,
    )..layout();

class Tag {
  final Uint8List png;
  final double w, h;
  Tag(this.png, this.w, this.h);
}

/// مكان وحجم الورقة. كل الأرقام نسب من عرض الصورة.
class TagPos {
  final double cx, cy, s;
  const TagPos(this.cx, this.cy, this.s);

  static TagPos initial(Tag ref) {
    final s0 = ref.w / 1000;
    return TagPos(0.5, kTagTop + s0 * ref.h / ref.w / 2, s0);
  }

  TagPos copyWith({double? cx, double? cy, double? s}) =>
      TagPos(cx ?? this.cx, cy ?? this.cy, s ?? this.s);

  String encode() => '$cx,$cy,$s';

  static TagPos? decode(String? v) {
    if (v == null) return null;
    final p = v.split(',');
    if (p.length != 3) return null;
    final a = double.tryParse(p[0]), b = double.tryParse(p[1]), c = double.tryParse(p[2]);
    if (a == null || b == null || c == null) return null;
    if (!a.isFinite || !b.isFinite || !c.isFinite) return null;
    return TagPos(a.clamp(0.0, 1.0).toDouble(), b.clamp(0.0, 10.0).toDouble(),
        c.clamp(kTagMinScale, 1.0).toDouble());
  }
}

/// بتتأكد إن الورقة كلها جوه الصورة، حتى لو مكانها المحفوظ كان لصورة بأبعاد تانية.
TagPos fitTagPos(TagPos p, Tag t, double aspect) {
  final th = p.s * t.h / t.w; // ارتفاع الورقة كنسبة من عرض الصورة
  final cx = p.cx.clamp(p.s / 2, 1 - p.s / 2).toDouble();
  final cy = th >= aspect ? aspect / 2 : p.cy.clamp(th / 2, aspect - th / 2).toDouble();
  return p.copyWith(cx: cx, cy: cy);
}

/// ورقة الباتش: في أسفل الصورة خالص وبعرض الصورة كلها، وبتتكيف تلقائياً مع أي حجم أو أبعاد للصورة.
/// [aspect] = ارتفاع الصورة ÷ عرضها.
TagPos bottomTagPos(Tag t, double aspect) {
  final th = t.h / t.w; // ارتفاع الورقة كنسبة من عرضها
  final sc = th >= aspect ? aspect / th : 1.0; // لو الصورة قصيرة جداً بنصغّر الورقة عشان تفضل جوه الصورة
  return TagPos(0.5, aspect - sc * th / 2, sc);
}

/// فحص إن صورة الورقة سليمة: الورقة أبيض وأسود بس، فأي ألوان كتير أو غياب الأبيض = تشويه من الرسم.
Future<bool> _tagLooksOk(Uint8List png) async {
  try {
    final img = await decodeImage(png);
    final w = img.width, h = img.height;
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    if (bd == null) return false;
    final px = _bytesOf(bd);
    var total = 0, color = 0, white = 0;
    for (var i = 0; i < w * h; i++) {
      final j = i * 4;
      if (px[j + 3] < 200) continue;
      total++;
      final r = px[j], g = px[j + 1], b = px[j + 2];
      final mx = math.max(r, math.max(g, b)), mn = math.min(r, math.min(g, b));
      if (mx - mn > 60) color++;
      if (mn > 200) white++;
    }
    if (total == 0) return false;
    return color / total < 0.005 && white / total > 0.15;
  } catch (e, st) {
    AppLog.e('_tagLooksOk', e, st);
    return true;
  }
}

/// بترسم الورقة وتتأكد إنها سليمة، ولو طلعت مشوّهة بتعيد الرسم (لحد 3 مرات).
Future<Tag> receiptTag(double w, Session s, {bool batch = false, String? pageLabel}) async {
  late Tag t;
  for (var i = 0; i < 3; i++) {
    t = await _renderTag(w, s, batch: batch, pageLabel: pageLabel);
    if (await _tagLooksOk(t.png)) return t;
    AppLog.i('tag garbled, retry ${i + 1}');
  }
  return t;
}

Future<Tag> _renderTag(double w, Session s, {bool batch = false, String? pageLabel}) async {
  final fs = w * kTagFont * (batch ? 1.0 : kReceiptTagScale);
  final unitLine = s.building == null ? s.unit.name : '${s.unit.name} - ${s.building}';
  final l1 = _tp('${s.name}  |  $unitLine', fs, TextDirection.rtl);
  final baseL2 = batch ? _isoLtr(s.date) : '${_isoLtr('TID: ${s.unit.tid}')}  |  ${_isoLtr(s.date)}';
  final l2 = _tp(baseL2, fs, TextDirection.rtl);
  // رقم الصفحة بترتيبها: سطر لوحده بخط متوسط (أكبر من سطور البيانات) جوه ورقة البيانات
  final l3 = pageLabel == null ? null : _tp(_isoLtr(pageLabel), fs * 1.5, TextDirection.ltr);
  final pad = fs * (batch ? 0.6 : 0.3);
  final gap = fs * (batch ? 0.25 : 0.12);
  final textW = math.max(l1.width, l2.width);
  // رقم الصفحة في جنب الورقة (شمال) بدل سطر زيادة، فارتفاع الورقة زي ما هو
  final numW = l3 == null ? 0.0 : l3.width + pad * 2;
  final cw = batch ? (textW + pad * 2 + numW).clamp(0.0, w * 0.96).toDouble() : w * 0.96;
  final ch = l1.height + l2.height + gap + pad * 2;
  final rec = ui.PictureRecorder();
  final c = Canvas(rec, Rect.fromLTWH(0, 0, cw, ch));
  // الإطار بيتحط جوه حدود الصورة بنص سمكه، عشان يظهر كامل من الأربع اتجاهات (من غير ما يتقص)
  final sw = w * (batch ? kBatchBorder : 0.004);
  final inset = batch ? sw / 2 : 0.0;
  final rr = RRect.fromRectAndRadius(
      Rect.fromLTWH(inset, inset, cw - inset * 2, ch - inset * 2), Radius.circular(fs * 0.5));
  c.drawRRect(rr, Paint()..color = Colors.white);
  c.drawRRect(
      rr,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw
        ..color = Colors.black);
  final tx0 = numW; // البيانات في باقي العرض
  l1.paint(c, Offset(tx0 + (cw - tx0 - l1.width) / 2, pad));
  l2.paint(c, Offset(tx0 + (cw - tx0 - l2.width) / 2, pad + l1.height + gap));
  if (l3 != null) {
    l3.paint(c, Offset((numW - l3.width) / 2, (ch - l3.height) / 2));
    c.drawLine(Offset(numW, ch * 0.18), Offset(numW, ch * 0.82),
        Paint()..color = Colors.black..strokeWidth = math.max(1.0, sw * 0.6));
  }
  final img = await rec.endRecording().toImage(cw.ceil(), ch.ceil());
  final bd = await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  return Tag(_bytesOf(bd!), cw, ch);
}

/// ورقة الباتش بحجم الشريط. w = عرض الصورة بالبكسل.
Future<Tag> batchBandTag(Session s, double w) async {
  final k = await Store.bandScale();
  final r = await receiptTag(1000, s, batch: true);
  return receiptTag(1000 * (w * k) / r.w, s, batch: true);
}

/// تركيب الباتش بيتم كله على الـ CPU (Isolate) من غير رسم GPU، لأن الرسم الكبير على GPU
/// كان بيطلّع صورة مشوّهة (ألوان وبلاطات) على الموبايلات الضعيفة.
Uint8List _composeJob(Map<String, dynamic> a) {
  final img = a['img'] as Uint8List;
  final iw = a['iw'] as int, ih = a['ih'] as int;
  final tag = a['tag'] as Uint8List;
  final tw = a['tw'] as int, th = a['th'] as int;
  final ow = a['ow'] as int, oh = a['oh'] as int;
  final ix = a['ix'] as int, iy = a['iy'] as int;
  final tx = a['tx'] as int, ty = a['ty'] as int;
  final out = Uint8List(ow * oh * 4)..fillRange(0, ow * oh * 4, 255);
  final sx0 = math.max(0, -ix), sx1 = math.min(iw, ow - ix);
  if (sx1 > sx0) {
    for (var y = 0; y < ih; y++) {
      final dy = y + iy;
      if (dy < 0 || dy >= oh) continue;
      out.setRange((dy * ow + ix + sx0) * 4, (dy * ow + ix + sx1) * 4, img, (y * iw + sx0) * 4);
    }
  }
  for (var y = 0; y < th; y++) {
    final dy = y + ty;
    if (dy < 0 || dy >= oh) continue;
    for (var x = 0; x < tw; x++) {
      final dx = x + tx;
      if (dx < 0 || dx >= ow) continue;
      final si = (y * tw + x) * 4, di = (dy * ow + dx) * 4;
      final al = tag[si + 3];
      if (al == 0) continue;
      if (al == 255) {
        out[di] = tag[si];
        out[di + 1] = tag[si + 1];
        out[di + 2] = tag[si + 2];
      } else {
        // الألوان من rawRgba بتيجي premultiplied
        final k = 1 - al / 255;
        for (var c = 0; c < 3; c++) {
          final v = tag[si + c] + out[di + c] * k;
          out[di + c] = v > 255 ? 255 : v.round();
        }
      }
      out[di + 3] = 255;
    }
  }
  return out;
}

/// متوسط السطوع (عينات) لفحص إن الصورة النهائية مش مشوّهة.
double _meanLum(Uint8List px, int w, int h) {
  final n = w * h;
  final step = math.max(1, n ~/ 20000) | 1;
  var sum = 0.0, cnt = 0;
  for (var i = 0; i < n; i += step) {
    final j = i * 4;
    sum += (px[j] * 54 + px[j + 1] * 183 + px[j + 2] * 19) >> 8;
    cnt++;
  }
  return cnt == 0 ? 0.0 : sum / cnt;
}

Future<double?> _jpegMeanLum(Uint8List jpg) async {
  try {
    final img = await decodeImage(jpg, maxWidth: 96);
    final w = img.width, h = img.height;
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    if (bd == null) return null;
    return _meanLum(bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes), w, h);
  } catch (e, st) {
    AppLog.e('_jpegMeanLum', e, st);
    return null;
  }
}

/// تركيب مباشر بصيغة BMP 24 بت (من غير نسخة RGBA كاملة تانية ولا ضغط PNG): الصورة + الورقة، صف صف.
/// بيرجّع BMP جاهز للضغط JPEG ومتوسط السطوع بنفس عينات _meanLum.
Map<String, dynamic> _composeBmpJob(Map<String, dynamic> a) {
  final img = a['img'] as Uint8List;
  final iw = a['iw'] as int, ih = a['ih'] as int;
  final tag = a['tag'] as Uint8List;
  final tw = a['tw'] as int, th = a['th'] as int;
  final ow = a['ow'] as int, oh = a['oh'] as int;
  final ix = a['ix'] as int, iy = a['iy'] as int;
  final tx = a['tx'] as int, ty = a['ty'] as int;
  final rowBytes = ((ow * 3 + 3) ~/ 4) * 4;
  final dataSize = rowBytes * oh;
  final bmp = Uint8List(54 + dataSize);
  final hd = ByteData.view(bmp.buffer);
  bmp[0] = 0x42;
  bmp[1] = 0x4D;
  hd.setUint32(2, 54 + dataSize, Endian.little);
  hd.setUint32(10, 54, Endian.little);
  hd.setUint32(14, 40, Endian.little);
  hd.setInt32(18, ow, Endian.little);
  hd.setInt32(22, oh, Endian.little); // موجب = الصفوف من تحت لفوق
  hd.setUint16(26, 1, Endian.little);
  hd.setUint16(28, 24, Endian.little);
  hd.setUint32(34, dataSize, Endian.little);
  final row = Uint8List(ow * 4);
  final sx0 = math.max(0, -ix), sx1 = math.min(iw, ow - ix);
  final n = ow * oh;
  final step = math.max(1, n ~/ 20000) | 1;
  var lumSum = 0.0, lumCnt = 0;
  for (var y = 0; y < oh; y++) {
    row.fillRange(0, row.length, 255);
    final sy = y - iy;
    if (sy >= 0 && sy < ih && sx1 > sx0) {
      row.setRange((ix + sx0) * 4, (ix + sx1) * 4, img, (sy * iw + sx0) * 4);
    }
    final ty0 = y - ty;
    if (ty0 >= 0 && ty0 < th) {
      for (var x = 0; x < tw; x++) {
        final dx = x + tx;
        if (dx < 0 || dx >= ow) continue;
        final si = (ty0 * tw + x) * 4, di = dx * 4;
        final al = tag[si + 3];
        if (al == 0) continue;
        if (al == 255) {
          row[di] = tag[si];
          row[di + 1] = tag[si + 1];
          row[di + 2] = tag[si + 2];
        } else {
          final k = 1 - al / 255;
          for (var c = 0; c < 3; c++) {
            final v = tag[si + c] + row[di + c] * k;
            row[di + c] = v > 255 ? 255 : v.round();
          }
        }
      }
    }
    var o = 54 + (oh - 1 - y) * rowBytes;
    for (var x = 0, j = 0; x < ow; x++, j += 4) {
      bmp[o++] = row[j + 2];
      bmp[o++] = row[j + 1];
      bmp[o++] = row[j];
    }
    // عينات السطوع: نفس الفهارس i = y*ow + x اللي بتقبل القسمة على step
    final base = y * ow;
    var x0 = (step - base % step) % step;
    for (var x = x0; x < ow; x += step) {
      final j = x * 4;
      lumSum += (row[j] * 54 + row[j + 1] * 183 + row[j + 2] * 19) >> 8;
      lumCnt++;
    }
  }
  return {'bmp': bmp, 'lum': lumCnt == 0 ? 0.0 : lumSum / lumCnt};
}

/// بيركّب الصورة والورقة ويطلّع JPEG بنفس الأبعاد من غير أي تصغير. المسار الأساسي BMP (أقل ذاكرة)،
/// ولو فشل ضغطه بيرجع للمسار القديم (PNG) بنفس الأبعاد. لو الناتج مشوّه بنفشل بدل ما نصغّر أو نبعت صورة بايظة.
Future<Uint8List> _composeEncode(ui.Image img, Tag tag,
    {required int ow, required int oh, required int ix, required int iy, required int tx, required int ty,
    required int q, required String label}) async {
  final iw = img.width, ih = img.height;
  final tImg = await decodeImage(tag.png);
  final tw = tImg.width, th = tImg.height;
  final imgBd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final tagBd = await tImg.toByteData(format: ui.ImageByteFormat.rawRgba);
  img.dispose();
  tImg.dispose();
  if (imgBd == null || tagBd == null) throw Exception('تعذر قراءة الصورة');
  final args = <String, dynamic>{
    'img': imgBd.buffer.asUint8List(imgBd.offsetInBytes, imgBd.lengthInBytes),
    'iw': iw,
    'ih': ih,
    'tag': tagBd.buffer.asUint8List(tagBd.offsetInBytes, tagBd.lengthInBytes),
    'tw': tw,
    'th': th,
    'ow': ow,
    'oh': oh,
    'ix': ix,
    'iy': iy,
    'tx': tx,
    'ty': ty,
  };
  try {
    final r = await compute(_composeBmpJob, args);
    final jpg = await FlutterImageCompress.compressWithList(
      r['bmp'] as Uint8List,
      minWidth: ow,
      minHeight: oh,
      quality: q,
      format: CompressFormat.jpeg,
    );
    final got = await _jpegMeanLum(jpg);
    final want = r['lum'] as double;
    AppLog.i('$label bmp ${ow}x$oh ${jpg.length ~/ 1024}KB lum want=${want.toStringAsFixed(0)} got=${got?.toStringAsFixed(0)}');
    if (_isJpegHeader(jpg) && got != null && (got - want).abs() < 25) return jpg;
  } catch (e, st) {
    AppLog.e('$label.bmp', e, st);
  }
  // المسار القديم (PNG) بنفس الأبعاد الكاملة، من غير تصغير
  final rgba = await compute(_composeJob, args);
  final comp = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, ow, oh, ui.PixelFormat.rgba8888, comp.complete);
  final outImg = await comp.future;
  final pngBd = await outImg.toByteData(format: ui.ImageByteFormat.png);
  outImg.dispose();
  if (pngBd == null) throw Exception('تعذر حفظ الصورة');
  final want = _meanLum(rgba, ow, oh);
  final jpg = await FlutterImageCompress.compressWithList(
    pngBd.buffer.asUint8List(pngBd.offsetInBytes, pngBd.lengthInBytes),
    minWidth: ow,
    minHeight: oh,
    quality: q,
    format: CompressFormat.jpeg,
  );
  final got = await _jpegMeanLum(jpg);
  if (_isJpegHeader(jpg) && got != null && (got - want).abs() < 25) return jpg;
  throw Exception('الصورة النهائية طلعت مشوّهة، الأصل محفوظ. جرّب تاني أو وضع الأداء Lite');
}


/// صورة الباتش + الورقة. layout 1: شريط أبيض تحت الصورة (الصورة كاملة من غير تغطية)،
/// layout 2: الورقة فوق الصورة في المكان اللي الموظف اختاره.
Future<Uint8List> composeBatch(String path, Session s) async {
  final src = await File(path).readAsBytes();
  if (await Store.tagHidden(path)) return src; // من غير ورقة جديدة (أو صفحة ملف زي ما هي)
  final layout = await Store.batchLayout();
  final sz = await imageSize(src);
  final profile = await Store.qualityProfile(path);
  final maxSide = getMaxSide(await Store.perfMode(), profile: profile);
  final img = await decodeImage(src, maxWidth: sz.w > maxSide ? maxSide : null);
  final iw = img.width, ih = img.height;
  final w = iw.toDouble(), h = ih.toDouble();
  final Tag tag;
  final Offset tagAt;
  int imgY = 0, imgX = 0;
  final int oh;
  int ow = iw;
  if (layout == 2) {
    final ref = await receiptTag(1000, s, batch: true);
    final pos = fitTagPos(await Store.pos(path) ?? bottomTagPos(ref, h / w), ref, h / w);
    tag = await receiptTag(1000 * (w * pos.s) / ref.w, s, batch: true);
    tagAt = Offset(pos.cx * w - tag.w / 2, pos.cy * w - tag.h / 2);
    oh = ih;
  } else {
    tag = await batchBandTag(s, w);
    final pad = w * kBandPad; // الهامش الخارجي
    final gap = w * kBandGapNear; // الهامش اللي بين الورقة والصورة (صغير)
    final band = tag.h + pad + gap;
    ow = math.max(iw, tag.w.ceil());
    imgX = ((ow - iw) / 2).round();
    tagAt = Offset((ow - tag.w) / 2, h + gap);
    imgY = 0;
    oh = ih + band.ceil();
  }
  final q = await Store.jpegQuality(profile: profile);
  return _composeEncode(img, tag,
      ow: ow, oh: oh, ix: imgX, iy: imgY, tx: tagAt.dx.round(), ty: tagAt.dy.round(), q: q, label: 'batchImg');
}

/// صورة الإيصال النهائية للمشاركة: نفس صفحة الـ PDF (شريط أبيض فيه الورقة فوق الإيصال).
/// من غير ورقة (إخفاء الورقة) بترجع الصورة زي ما هي.
/// تركيب وش وضهر البطاقة على ورقة واحدة بيضا (فوق بعض بالطول، بنفس العرض).
/// بيركّب صور الباتشات جنب بعض في صورة واحدة (نفس الطول، فاصل أبيض، شريط أبيض تحت للورقة).
/// بيرجّع مسار الصورة المجمّعة (JPEG بجودة الباتش) + التخطيط (مكان الورقة).
/// لو الرامات مكفتش بيصغّر ويحاول تاني (12 ← 6 ← 3 ميجابكسل، والوضع الخفيف 6 ← 3 ← 1.5) بدل ما التطبيق يقع.
/// RGBA → BMP 24 بت (من غير شفافية) علشان FlutterImageCompress يضغطه JPEG. بيشتغل في Isolate.
Uint8List _rgbaToBmp(Map<String, dynamic> a) {
  final px = a['px'] as Uint8List;
  final w = a['w'] as int, h = a['h'] as int;
  final rowBytes = ((w * 3 + 3) ~/ 4) * 4;
  final dataSize = rowBytes * h;
  final bmp = Uint8List(54 + dataSize);
  final hd = ByteData.view(bmp.buffer);
  bmp[0] = 0x42;
  bmp[1] = 0x4D;
  hd.setUint32(2, 54 + dataSize, Endian.little);
  hd.setUint32(10, 54, Endian.little);
  hd.setUint32(14, 40, Endian.little);
  hd.setInt32(18, w, Endian.little);
  hd.setInt32(22, h, Endian.little);
  hd.setUint16(26, 1, Endian.little);
  hd.setUint16(28, 24, Endian.little);
  hd.setUint32(34, dataSize, Endian.little);
  for (var y = 0; y < h; y++) {
    var o = 54 + (h - 1 - y) * rowBytes;
    var j = y * w * 4;
    for (var x = 0; x < w; x++, j += 4) {
      bmp[o++] = px[j + 2];
      bmp[o++] = px[j + 1];
      bmp[o++] = px[j];
    }
  }
  return bmp;
}

/// عدد الصفوف البيضا الفاضية تحت الورقة في صورة باتش (RGBA صغيرة). بنقف عند أول صف فيه كتابة/ألوان.
/// صف «فاضي» = تقريباً كله أبيض (أقل من 0.6% بكسلات غامقة). أقصى حاجة 35% من الطول، وبنسيب هامش صغير.
int batchWhiteBottomRows(Uint8List px, int w, int h) {
  if (w <= 0 || h <= 0 || px.length < w * h * 4) return 0;
  final maxDark = math.max(1, (w * 0.006).round());
  var rows = 0;
  for (var y = h - 1; y >= 0; y--) {
    var dark = 0;
    var o = y * w * 4;
    for (var x = 0; x < w; x++, o += 4) {
      final m = math.min(px[o], math.min(px[o + 1], px[o + 2]));
      if (m < 190) dark++;
    }
    if (dark > maxDark) break;
    rows++;
  }
  final keepMargin = (h * 0.015).ceil();
  rows = math.max(0, rows - keepMargin);
  return math.min(rows, (h * 0.35).floor());
}

/// نسبة الطول اللي بنحتفظ بيها من كل صورة باتش (من فوق) بعد شيل الأبيض الفاضي تحت الورقة.
Future<double> _batchKeepFrac(String path) async {
  try {
    final bytes = await File(path).readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes, targetWidth: 160);
    final fr = await codec.getNextFrame();
    codec.dispose();
    final im = fr.image;
    try {
      final bd = await im.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) return 1;
      final cut = batchWhiteBottomRows(_bytesOf(bd), im.width, im.height);
      if (im.height <= 0) return 1;
      return ((im.height - cut) / im.height).clamp(0.65, 1.0).toDouble();
    } finally {
      im.dispose();
    }
  } catch (e) {
    AppLog.i('batch keepFrac failed: $e');
    return 1;
  }
}

Future<(String, BatchMergeLayout)> buildBatchComposite(List<String> parts, {double tagRatio = 0}) async {
  final sizes = <(int, int)>[];
  final keep = <double>[];
  for (final f in parts) {
    final s = await imageSize(await File(f).readAsBytes());
    // الأبيض الفاضي تحت الورقة بيتشال من الصورة المجمّعة بس (صورة الباتش نفسها مش بتتغير)،
    // علشان الورقة (البيانات) تقعد تحت الباتشات على طول من غير مساحة فاضية كبيرة.
    final k = await _batchKeepFrac(f);
    keep.add(k);
    sizes.add((s.w, math.max(1, (s.h * k).round())));
  }
  Object? last;
  final lite = await Store.perfMode() == PerfMode.lite; // الموبايلات الضعيفة: من الأول أصغر
  for (final cap in lite ? const [6000000, 3000000, 1500000] : const [12000000, 6000000, 3000000]) {
    final l = batchMergeLayout(sizes, tagRatio: tagRatio, maxPixels: cap);
    try {
      // التركيب على المعالج (CPU) مش كارت الشاشة: كارت الشاشة في موبايلات كتير بيطلّع الصورة الكبيرة مشوشة
      final canvas = Uint8List(l.w * l.h * 4)..fillRange(0, l.w * l.h * 4, 255);
      for (var i = 0; i < parts.length; i++) {
        final t = l.tiles[i];
        final fullH = math.max(t.h, (t.h / keep[i]).round()); // الصورة كاملة، وبننسخ الجزء اللي فوق بس
        final codec = await ui.instantiateImageCodec(await File(parts[i]).readAsBytes(), targetWidth: t.w, targetHeight: fullH);
        final fr = await codec.getNextFrame();
        codec.dispose();
        final im = fr.image;
        try {
          final bd = await im.toByteData(format: ui.ImageByteFormat.rawRgba);
          if (bd == null) throw Exception('تعذر دمج الباتشات');
          final px = _bytesOf(bd);
          final iw = im.width, ih = math.min(math.min(im.height, t.h), l.h - t.y);
          final cw = math.min(iw, l.w - t.x);
          for (var y = 0; y < ih; y++) {
            canvas.setRange(((t.y + y) * l.w + t.x) * 4, ((t.y + y) * l.w + t.x + cw) * 4, px, y * iw * 4);
          }
        } finally {
          im.dispose();
        }
      }
      final bmp = await compute(_rgbaToBmp, {'px': canvas, 'w': l.w, 'h': l.h});
      final jpg = await FlutterImageCompress.compressWithList(bmp,
          minWidth: l.w,
          minHeight: l.h,
          quality: await Store.jpegQuality(profile: ImageQualityProfile.batch),
          format: CompressFormat.jpeg);
      if (!_isJpegHeader(jpg)) throw Exception('تعذر دمج الباتشات');
      final f = File('${(await Store.dir()).path}/batch_${DateTime.now().microsecondsSinceEpoch}.jpg');
      await f.writeAsBytes(jpg, flush: true);
      await Store.setQualityProfile(f.path, ImageQualityProfile.batch);
      await Store.setPosFor(f.path, TagPos(l.tagCx, l.tagCy, l.tagS));
      AppLog.i('batch composite ${parts.length} parts ${l.w}x${l.h} ${jpg.length ~/ 1024}KB');
      return (f.path, l);
    } catch (e, st) {
      last = e;
      AppLog.e('batch.composite.$cap', e, st);
    }
  }
  throw Exception(last == null ? 'تعذر دمج الباتشات' : errText(last));
}


// =====================================================================
//  شيت الإيصالات ٣×٥: إضافة إيصال جوه نفس الصورة / مسح إيصال منها
// =====================================================================
// الصفحة صورة شيت فيها لحد ١٥ إيصال (٣ أعمدة × ٥ صفوف، زي دليل التصوير).
// «ضيف إيصال جوه الصورة المحددة» بيحط الإيصال الجديد في أول خانة فاضية،
// و«امسح إيصال من الصورة» بيبيّض الخانة اللي الموظف يختارها. النسخة اللي
// قبل التعديل بتروح «ملفاتي» (الأرشيف) ومبتتمسحش.
const kSheetCols = 3;
const kSheetRows = 5;

/// مستطيل خانة في الشيت بالبكسل. col من الشمال (0..2)، row من فوق (0..4).
({int x, int y, int w, int h}) sheetCellRect(int w, int h, int col, int row) {
  final x0 = (w * col / kSheetCols).round();
  final x1 = (w * (col + 1) / kSheetCols).round();
  final y0 = (h * row / kSheetRows).round();
  final y1 = (h * (row + 1) / kSheetRows).round();
  return (x: x0, y: y0, w: math.max(1, x1 - x0), h: math.max(1, y1 - y0));
}

/// نسبة البكسلات الغامقة جوه الخانة (من غير حوافها، عشان خطوط الشيت/الإيصالات
/// اللي جنبها متتحسبش). خانة فاضية على ورقة بيضا نسبتها قريبة من صفر.
double sheetCellDarkRatio(Uint8List rgba, int w, int h, int col, int row) {
  if (w <= 0 || h <= 0 || rgba.length < w * h * 4) return 1;
  final c = sheetCellRect(w, h, col, row);
  final ix = math.max(1, (c.w * 0.12).round());
  final iy = math.max(1, (c.h * 0.12).round());
  final x0 = c.x + ix, x1 = c.x + c.w - ix;
  final y0 = c.y + iy, y1 = c.y + c.h - iy;
  if (x1 <= x0 || y1 <= y0) return 1;
  final stepX = math.max(1, (x1 - x0) ~/ 160);
  final stepY = math.max(1, (y1 - y0) ~/ 160);
  var dark = 0, total = 0;
  for (var y = y0; y < y1; y += stepY) {
    var o = (y * w + x0) * 4;
    for (var x = x0; x < x1; x += stepX, o += stepX * 4) {
      total++;
      final m = math.min(rgba[o], math.min(rgba[o + 1], rgba[o + 2]));
      if (m < 180) dark++;
    }
  }
  return total == 0 ? 1 : dark / total;
}

/// أول خانة فاضية في الشيت (صف صف من فوق، وجوّه الصف من اليمين لليسار زي
/// ترتيب القراية العربي). null = الشيت مليان ١٥ إيصال.
({int col, int row})? sheetFirstEmptyCell(Uint8List rgba, int w, int h) {
  for (var row = 0; row < kSheetRows; row++) {
    for (var col = kSheetCols - 1; col >= 0; col--) {
      if (sheetCellDarkRatio(rgba, w, h, col, row) < 0.003) {
        return (col: col, row: row);
      }
    }
  }
  return null;
}

Future<({Uint8List rgba, int w, int h})> _sheetRgba(String path) async {
  final img = await decodeImageCapped(await File(path).readAsBytes());
  try {
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (bd == null) throw Exception('تعذر قراءة الصورة');
    return (rgba: Uint8List.fromList(_bytesOf(bd)), w: img.width, h: img.height);
  } finally {
    img.dispose();
  }
}

Future<String> _writeSheetJpeg(Uint8List rgba, int w, int h,
    {String? outPath, String prefix = 'r_'}) async {
  final bmp = await compute(_rgbaToBmp, {'px': rgba, 'w': w, 'h': h});
  final jpg = await FlutterImageCompress.compressWithList(bmp,
      minWidth: w, minHeight: h, quality: 95, format: CompressFormat.jpeg);
  if (!_isJpegHeader(jpg)) throw Exception('تعذر حفظ الصورة بعد التعديل');
  final out = outPath ??
      '${(await Store.dir()).path}/$prefix${DateTime.now().microsecondsSinceEpoch}.jpg';
  await File(out).writeAsBytes(jpg, flush: true);
  await Store.setQualityProfile(out, ImageQualityProfile.receipts);
  await FileImage(File(out)).evict();
  return out;
}

void _sheetFillCell(Uint8List rgba, int w, int h, int col, int row) {
  final c = sheetCellRect(w, h, col, row);
  for (var y = c.y; y < c.y + c.h && y < h; y++) {
    var o = (y * w + c.x) * 4;
    for (var x = 0; x < c.w && c.x + x < w; x++, o += 4) {
      rgba[o] = 255;
      rgba[o + 1] = 255;
      rgba[o + 2] = 255;
      rgba[o + 3] = 255;
    }
  }
}

/// بيحط صورة إيصال في أول خانة فاضية من صورة الشيت ويرجّع مسار الصورة الجديدة.
/// null = مفيش خانة فاضية (الشيت مليان). الصورة الأصلية مبتتلمسش.
Future<String?> addReceiptIntoSheetImage(String pagePath, String receiptPath,
    {String? outPath, String prefix = 'r_'}) async {
  Store.working++;
  try {
    final page = await _sheetRgba(pagePath);
    final cell = sheetFirstEmptyCell(page.rgba, page.w, page.h);
    if (cell == null) return null;
    final c = sheetCellRect(page.w, page.h, cell.col, cell.row);
    final padX = math.max(2, (c.w * 0.03).round());
    final padY = math.max(2, (c.h * 0.03).round());
    final boxW = math.max(1, c.w - padX * 2);
    final boxH = math.max(1, c.h - padY * 2);
    // الإيصال بيتصغّر على قد الخانة بس (نفس النسبة، من غير قص) على المعالج.
    final rBytes = await File(receiptPath).readAsBytes();
    final rSize = await imageSize(rBytes);
    if (rSize.w <= 0 || rSize.h <= 0) throw Exception('صورة الإيصال مش مقروءة');
    final scale = math.min(boxW / rSize.w, boxH / rSize.h);
    final tw = math.max(1, (rSize.w * scale).round());
    final th = math.max(1, (rSize.h * scale).round());
    final codec = await ui.instantiateImageCodec(rBytes, targetWidth: tw, targetHeight: th);
    final fr = await codec.getNextFrame();
    codec.dispose();
    final rim = fr.image;
    try {
      final bd = await rim.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) throw Exception('تعذر قراءة صورة الإيصال');
      final px = _bytesOf(bd);
      _sheetFillCell(page.rgba, page.w, page.h, cell.col, cell.row);
      final ox = c.x + (c.w - rim.width) ~/ 2;
      final oy = c.y + (c.h - rim.height) ~/ 2;
      for (var y = 0; y < rim.height; y++) {
        final dy = oy + y;
        if (dy < 0 || dy >= page.h) continue;
        final cw = math.min(rim.width, page.w - ox);
        if (cw <= 0) continue;
        page.rgba.setRange((dy * page.w + ox) * 4, (dy * page.w + ox + cw) * 4, px,
            y * rim.width * 4);
      }
    } finally {
      rim.dispose();
    }
    final out = await _writeSheetJpeg(page.rgba, page.w, page.h, outPath: outPath, prefix: prefix);
    AppLog.i('sheet add cell ${cell.col},${cell.row} ${page.w}x${page.h}');
    return out;
  } finally {
    Store.working--;
  }
}


/// بيحط الإيصال في المكان والحجم اللي الموظف اختارهم بالسحب (cx/cy مركز
/// الإيصال وw عرضه، كلها نسب من الصفحة النهائية). لو [expanded] الصفحة
/// بتكبر على جنب (عمود جديد على الشمال) والإيصال بييجي فيه، والصفحة
/// الأصلية بتتزاح يمين زي ما هي من غير ما تتقص ولا تصغر.
Future<String> addReceiptAtPlacement(String pagePath, String receiptPath,
    {required double cx,
    required double cy,
    required double w,
    required bool expanded,
    String? outPath,
    String prefix = 'r_'}) async {
  Store.working++;
  try {
    final page = await _sheetRgba(pagePath);
    final finalW = expanded ? (page.w * 4 / 3).round() : page.w;
    final canvas = Uint8List(finalW * page.h * 4)
      ..fillRange(0, finalW * page.h * 4, 255);
    final xOff = finalW - page.w;
    for (var y = 0; y < page.h; y++) {
      canvas.setRange((y * finalW + xOff) * 4, (y * finalW + xOff + page.w) * 4,
          page.rgba, y * page.w * 4);
    }
    final rBytes = await File(receiptPath).readAsBytes();
    final rSize = await imageSize(rBytes);
    if (rSize.w <= 0 || rSize.h <= 0) throw Exception('صورة الإيصال مش مقروءة');
    final tw = math.max(1, (w.clamp(0.03, 1.0) * finalW).round());
    final th = math.max(1, (tw * rSize.h / rSize.w).round());
    final codec =
        await ui.instantiateImageCodec(rBytes, targetWidth: tw, targetHeight: th);
    final fr = await codec.getNextFrame();
    codec.dispose();
    final rim = fr.image;
    try {
      final bd = await rim.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) throw Exception('تعذر قراءة صورة الإيصال');
      final px = _bytesOf(bd);
      final ox = (cx.clamp(0.0, 1.0) * finalW - rim.width / 2).round();
      final oy = (cy.clamp(0.0, 1.0) * page.h - rim.height / 2).round();
      // أبيض تحت الإيصال الأول عشان ميبانش اللي تحته من حوافه
      for (var y = math.max<int>(0, oy); y < math.min<int>(page.h, oy + rim.height); y++) {
        var o = (y * finalW + math.max<int>(0, ox)) * 4;
        for (var x = math.max<int>(0, ox); x < math.min<int>(finalW, ox + rim.width); x++, o += 4) {
          canvas[o] = 255;
          canvas[o + 1] = 255;
          canvas[o + 2] = 255;
          canvas[o + 3] = 255;
        }
      }
      for (var y = 0; y < rim.height; y++) {
        final dy = oy + y;
        if (dy < 0 || dy >= page.h) continue;
        final sx = ox < 0 ? -ox : 0;
        final dx = math.max<int>(0, ox);
        final cw = math.min<int>(rim.width - sx, finalW - dx);
        if (cw <= 0) continue;
        canvas.setRange((dy * finalW + dx) * 4, (dy * finalW + dx + cw) * 4, px,
            (y * rim.width + sx) * 4);
      }
    } finally {
      rim.dispose();
    }
    final out = await _writeSheetJpeg(canvas, finalW, page.h, outPath: outPath, prefix: prefix);
    AppLog.i('sheet place cx=$cx cy=$cy w=$w expanded=$expanded ${finalW}x${page.h}');
    return out;
  } finally {
    Store.working--;
  }
}

/// بيمسح إيصال من خانة في الشيت (بيبيّض الخانة) ويرجّع مسار الصورة الجديدة.
/// الصورة الأصلية مبتتلمسش.
Future<String> clearSheetCell(String pagePath, int col, int row,
    {String? outPath, String prefix = 'r_'}) async {
  Store.working++;
  try {
    final page = await _sheetRgba(pagePath);
    _sheetFillCell(page.rgba, page.w, page.h, col, row);
    final out = await _writeSheetJpeg(page.rgba, page.w, page.h, outPath: outPath, prefix: prefix);
    AppLog.i('sheet clear cell $col,$row ${page.w}x${page.h}');
    return out;
  } finally {
    Store.working--;
  }
}

Future<Uint8List> composeIdCard(String frontPath, String backPath) async {
  final f = await decodeImageCapped(await File(frontPath).readAsBytes());
  final b = await decodeImageCapped(await File(backPath).readAsBytes());
  try {
    // بدقة الأصل من غير تصغير: العرض = أعرض وش + هوامش، والطول = الاتنين + فاصل صغير
    final inner = math.max(f.width, b.width).toDouble();
    final m = (inner * 0.03).roundToDouble(), gap = (inner * 0.03).roundToDouble();
    final w = inner + 2 * m;
    final h = m + f.height + gap + b.height + m;
    final rec = ui.PictureRecorder();
    final c = Canvas(rec);
    c.drawRect(Rect.fromLTWH(0, 0, w, h), Paint()..color = const Color(0xFFFFFFFF));
    c.drawImage(f, Offset((w - f.width) / 2, m), Paint());
    c.drawImage(b, Offset((w - b.width) / 2, m + f.height + gap), Paint());
    // خط فاصل خفيف بين الوش والضهر
    final ly = m + f.height + gap / 2;
    c.drawLine(Offset(m, ly), Offset(w - m, ly), Paint()
      ..color = const Color(0xFFE0E0E0)
      ..strokeWidth = math.max(2.0, inner / 600));
    final img = await rec.endRecording().toImage(w.round(), h.round());
    final bd = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (bd == null) throw Exception('تعذر تركيب صورة البطاقة');
    return _bytesOf(bd);
  } finally {
    f.dispose();
    b.dispose();
  }
}

/// أقصى ضلع لنسخة الواتساب: 1600 (مقاس واتساب العادي) — التطبيق يصغّر بمرشح جيد ويطبّق
/// المستويات والحدة على النسخة، فتوصل واضحة حتى من غير ما الموظف يختار HD.
const kWaMaxSide = 1600;

/// نسخة إرسال واتساب في Isolate: تصغير بمتوسط المساحة (لو أكبر من kWaMaxSide بس) + اختياريًا
/// مستويات تلقائية (سحق الحبر وقص الورق)، والحدة بس لو حصل تصغير. الأصل لا يُمس.
/// نفس نتيجة _waCopyCore، ولو a['bmp'] == true والصورة كلها معتمة بيرجّع BMP 24 بت جاهز للضغط بدل RGBA
/// (من غير ترميز PNG تقيل). نفس البكسلات بالظبط. لو فيها شفافية بيرجّع RGBA زي الأول.
Map<String, dynamic> _waCopyJob(Map<String, dynamic> a) {
  final r = _waCopyCore(a);
  if (a['bmp'] != true) return r;
  final px = r['rgba'] as Uint8List;
  final w = r['w'] as int, h = r['h'] as int;
  for (var i = 3; i < px.length; i += 4) {
    if (px[i] != 255) return r;
  }
  final rowBytes = ((w * 3 + 3) ~/ 4) * 4;
  final dataSize = rowBytes * h;
  final bmp = Uint8List(54 + dataSize);
  final hd = ByteData.view(bmp.buffer);
  bmp[0] = 0x42;
  bmp[1] = 0x4D;
  hd.setUint32(2, 54 + dataSize, Endian.little);
  hd.setUint32(10, 54, Endian.little);
  hd.setUint32(14, 40, Endian.little);
  hd.setInt32(18, w, Endian.little);
  hd.setInt32(22, h, Endian.little);
  hd.setUint16(26, 1, Endian.little);
  hd.setUint16(28, 24, Endian.little);
  hd.setUint32(34, dataSize, Endian.little);
  for (var y = 0; y < h; y++) {
    var o = 54 + (h - 1 - y) * rowBytes;
    var j = y * w * 4;
    for (var x = 0; x < w; x++, j += 4) {
      bmp[o++] = px[j + 2];
      bmp[o++] = px[j + 1];
      bmp[o++] = px[j];
    }
  }
  return {'bmp': bmp, 'lum': _meanLum(px, w, h), 'w': w, 'h': h};
}

Map<String, dynamic> _waCopyCore(Map<String, dynamic> a) {
  final src = a['src'] as Uint8List;
  final sw = a['sw'] as int, sh = a['sh'] as int;
  final enhance = a['enhance'] as bool;
  final cap = (a['max'] as int?) ?? kWaMaxSide;
  final k = math.min(1.0, cap / math.max(sw, sh));
  final ow = math.max(8, (sw * k).round()), oh = math.max(8, (sh * k).round());
  final out = Uint8List(ow * oh * 4);
  for (var y = 0; y < oh; y++) {
    final sy0 = y / k, sy1 = (y + 1) / k;
    final iy0 = sy0.floor(), iy1 = math.min(sh, sy1.ceil());
    for (var x = 0; x < ow; x++) {
      final sx0 = x / k, sx1 = (x + 1) / k;
      final ix0 = sx0.floor(), ix1 = math.min(sw, sx1.ceil());
      double r = 0, g = 0, b = 0, al = 0, acc = 0;
      for (var yy = iy0; yy < iy1; yy++) {
        final wy = math.min(sy1, yy + 1.0) - math.max(sy0, yy.toDouble());
        if (wy <= 0) continue;
        for (var xx = ix0; xx < ix1; xx++) {
          final wx = math.min(sx1, xx + 1.0) - math.max(sx0, xx.toDouble());
          if (wx <= 0) continue;
          final wgt = wx * wy;
          final si = (yy * sw + xx) * 4;
          r += src[si] * wgt;
          g += src[si + 1] * wgt;
          b += src[si + 2] * wgt;
          al += src[si + 3] * wgt;
          acc += wgt;
        }
      }
      final di = (y * ow + x) * 4;
      out[di] = (r / acc).round();
      out[di + 1] = (g / acc).round();
      out[di + 2] = (b / acc).round();
      out[di + 3] = (al / acc).round();
    }
  }
  if (!enhance) return {'rgba': out, 'w': ow, 'h': oh};
  // مستويات تلقائية من هيستوجرام اللمعان: سحق الحبر وقص الورق
  final hist = List<int>.filled(256, 0);
  for (var i = 0; i < ow * oh; i++) {
    final p = i * 4;
    hist[(out[p] * 77 + out[p + 1] * 150 + out[p + 2] * 29) >> 8]++;
  }
  int pctl(double q) {
    var acc = 0;
    final t = (ow * oh * q).round();
    for (var i = 0; i < 256; i++) {
      acc += hist[i];
      if (acc >= t) return i;
    }
    return 255;
  }

  final lo = math.max(0, pctl(0.02) - 30);
  final hi = math.min(255, math.max(lo + 30, pctl(0.90) + 25));
  final scale = 255.0 / (hi - lo);
  for (var i = 0; i < ow * oh; i++) {
    final p = i * 4;
    for (var c = 0; c < 3; c++) {
      final v = (out[p + c] - lo) * scale;
      out[p + c] = v < 0 ? 0 : (v > 255 ? 255 : v.round());
    }
  }
  // حدة معتدلة بس لو الصورة اتصغرت (تعويض التصغير). من غير تصغير الحدة التانية بتعمل هالات حوالين الأرقام
  // فوق فلتر التعديل اللي اتطبق قبل كده.
  if (k >= 1.0) return {'rgba': out, 'w': ow, 'h': oh};
  final blur = Uint8List(ow * oh * 3);
  for (var y = 0; y < oh; y++) {
    for (var x = 0; x < ow; x++) {
      var r = 0, g = 0, b = 0, n = 0;
      for (var dy = -1; dy <= 1; dy++) {
        final yy = y + dy;
        if (yy < 0 || yy >= oh) continue;
        for (var dx = -1; dx <= 1; dx++) {
          final xx = x + dx;
          if (xx < 0 || xx >= ow) continue;
          final si = (yy * ow + xx) * 4;
          r += out[si];
          g += out[si + 1];
          b += out[si + 2];
          n++;
        }
      }
      final di = (y * ow + x) * 3;
      blur[di] = r ~/ n;
      blur[di + 1] = g ~/ n;
      blur[di + 2] = b ~/ n;
    }
  }
  const amt = 0.9, thr = 2;
  for (var i = 0; i < ow * oh; i++) {
    final p = i * 4, q = i * 3;
    for (var c = 0; c < 3; c++) {
      final diff = out[p + c] - blur[q + c];
      if (diff.abs() > thr) {
        final v = out[p + c] + (amt * diff).round();
        out[p + c] = v < 0 ? 0 : (v > 255 ? 255 : v);
      }
    }
  }
  return {'rgba': out, 'w': ow, 'h': oh};
}

int _waSeq = 0;

/// نسخة الإرسال للواتساب: نفس الصورة بمقاس واتساب وجودة جيدة، ولو enhance بتحسين مستند.
/// عند أي فشل نرجع مسار الأصل كما هو (الإرسال لا يتعطل أبدًا بسبب النسخة).
/// fullRes: من غير تصغير وجودة 100، وأي فشل بيرمي استثناء (مبنرجعش ملف تاني بدل المطلوب).
Future<String> waShareCopy(String path, {required bool enhance, bool fullRes = false}) async {
  try {
    final dir = (await Store.dir()).path;
    // Keep every prepared attachment alive until the share operation has
    // consumed the entire group. Preparing the system photo must not delete
    // the batch copy created by the preceding call.
    final raw = await File(path).readAsBytes();
    final sz = await imageSize(raw);
    // من غير تحسين ومن غير تصغير: نبعت الأصل زي ما هو (مفيش أي إعادة ضغط تقلل الجودة)
    if (!enhance && (fullRes || math.max(sz.w, sz.h) <= kWaMaxSide)) return path;
    final img = await decodeImage(raw, maxWidth: capWidthFor(sz.w, sz.h));
    final w = img.width, h = img.height;
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    if (bd == null) {
      if (fullRes) throw Exception('تعذر قراءة الصورة');
      return path;
    }
    final srcBytes = _bytesOf(bd);
    final args = <String, dynamic>{
      'src': srcBytes,
      'sw': w,
      'sh': h,
      'enhance': enhance,
      'max': fullRes ? kNoResizeSide : kWaMaxSide,
    };
    Uint8List? jpg;
    // المسار الأساسي: BMP (نفس البكسلات من غير ترميز PNG كامل الحجم). لو فشل أو الناتج مشوّه بنرجع للمسار القديم (PNG) بنفس الأبعاد والجودة.
    try {
      final r = await compute(_waCopyJob, <String, dynamic>{...args, 'bmp': true});
      final bmp = r['bmp'] as Uint8List?;
      if (bmp != null) {
        final bw = r['w'] as int, bh = r['h'] as int;
        final j = await FlutterImageCompress.compressWithList(bmp,
            minWidth: bw, minHeight: bh, quality: fullRes ? 100 : 95, format: CompressFormat.jpeg);
        final got = await _jpegMeanLum(j);
        final want = r['lum'] as double;
        AppLog.i('waCopy bmp ${bw}x$bh ${j.length ~/ 1024}KB lum want=${want.toStringAsFixed(0)} got=${got?.toStringAsFixed(0)}');
        if (_isJpegHeader(j) && got != null && (got - want).abs() < 25) jpg = j;
      }
    } catch (e, st) {
      AppLog.e('waCopy.bmp', e, st);
    }
    if (jpg == null) {
      final res = await compute(_waCopyJob, args);
      final rgba = res['rgba'] as Uint8List;
      final ow = res['w'] as int, oh = res['h'] as int;
      // الضاغط محتاج صورة مشفّرة (PNG)، مش بكسلات خام: قبل كده كان بيفشل وبيرجع الأصل من غير التحسين
      final comp = Completer<ui.Image>();
      ui.decodeImageFromPixels(rgba, ow, oh, ui.PixelFormat.rgba8888, comp.complete);
      final outImg = await comp.future;
      final pngBd = await outImg.toByteData(format: ui.ImageByteFormat.png);
      outImg.dispose();
      if (pngBd == null) {
        if (fullRes) throw Exception('تعذر تجهيز نسخة الإرسال');
        return path;
      }
      jpg = await FlutterImageCompress.compressWithList(
        pngBd.buffer.asUint8List(pngBd.offsetInBytes, pngBd.lengthInBytes),
        minWidth: ow,
        minHeight: oh,
        quality: fullRes ? 100 : 95,
        format: CompressFormat.jpeg,
      );
      if (!_isJpegHeader(jpg)) {
        if (fullRes) throw Exception('نسخة الإرسال طلعت غير سليمة');
        return path;
      }
    }
    final f = File('${dir}/wa_${DateTime.now().microsecondsSinceEpoch}_${_waSeq++}.jpg');
    await f.writeAsBytes(jpg, flush: true);
    AppLog.i('waCopy ${w}x$h ${jpg.length ~/ 1024}KB enhance=$enhance');
    return f.path;
  } catch (e, st) {
    AppLog.e('waCopy', e, st);
    if (fullRes) rethrow;
    return path;
  }
}

// ───── شريط صورة السيستم (A2R SYS) ─────
// كود الوحدة بالإنجليزي بالترمنل (نفس جدول الكونسول v96 و POS2). بيتكتب في شريط أبيض تحت صورة السيستم
// علشان POS2 يعرف الماكينة من غير ما يعتمد على قراءة رقم الترمنل من صورة الشاشة (رقم واحد غلط = ماكينة تانية).
const Map<String, String> kUnitCodeByTid = {
  '50335710': 'ABIS-1',
  '50335993': 'ABIS-2',
  '50335987': 'ABIS-3',
  '50325716': 'BORG-1',
  '50335998': 'BORG-2',
  '50335994': 'BORG-3',
  '50335711': 'BORG-4',
  '50382298': 'MONTAZA-1',
  '50382315': 'MONTAZA-2',
  '50383712': 'MONTAZA-3',
  '50382306': 'MOHARRAM-1',
  '50382316': 'MOHARRAM-2',
  '50382308': 'AGAMY-1',
  '50383706': 'AGAMY-2',
  '50382300': 'QABBARY',
  '50383702': 'MKAMEL',
  '50382312': 'AMN',
  '50383699': 'PORT',
  '50383700': 'KHADAMAT',
  '50325765': 'ABIS-S',
  '50322364': 'BORG-S1',
  '50322361': 'BORG-S2',
  '50382150': 'MONTAZA-S',
  '50381092': 'MOHARRAM-S',
  '50381077': 'AGAMY-S',
};

// احتياطي لو الترمنل اتغير في data.xlsx: بالاسم بعد التوحيد (أ/ا، ة/ه، ى/ي، المسافات والأقواس)
const Map<String, String> _kUnitCodeByName = {
  'ابيس1': 'ABIS-1',
  'ابيس2': 'ABIS-2',
  'ابيس3': 'ABIS-3',
  'برجالعرب1': 'BORG-1',
  'برجالعرب2': 'BORG-2',
  'برجالعرب3': 'BORG-3',
  'برجالعرب4': 'BORG-4',
  'المنتزه1': 'MONTAZA-1',
  'المنتزه2': 'MONTAZA-2',
  'المنتزه3': 'MONTAZA-3',
  'محرمبك1': 'MOHARRAM-1',
  'محرمبك2': 'MOHARRAM-2',
  'العجمي1': 'AGAMY-1',
  'العجمي2': 'AGAMY-2',
  'القباري': 'QABBARY',
  'مصطفيكامل': 'MKAMEL',
  'مديريهالامن': 'AMN',
  'ميناءالاسكندريه': 'PORT',
  'خدماتمصر': 'KHADAMAT',
  'مجمعخدماتمصر': 'KHADAMAT',
  'ابيساحتياطي': 'ABIS-S',
  'برجالعرباحتياطي1': 'BORG-S1',
  'برجالعرباحتياطي2': 'BORG-S2',
  'المنتزهاحتياطي': 'MONTAZA-S',
  'محرمبكاحتياطي': 'MOHARRAM-S',
  'العجمياحتياطي': 'AGAMY-S',
};

String _unitNameKey(String n) => n
    .replaceAll(RegExp('[أإآ]'), 'ا')
    .replaceAll('ة', 'ه')
    .replaceAll('ى', 'ي')
    .replaceAll(RegExp(r'[\s()\-_.]+'), '');

String unitLatinCode(Unit u) => kUnitCodeByTid[u.tid] ?? _kUnitCodeByName[_unitNameKey(u.name)] ?? '';

/// نص الشريط: A2R SYS 50383702 MKAMEL 23.11.2026
String sysStripText(Unit u, DateTime d) {
  final code = unitLatinCode(u);
  final dt = '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}.${d.year}';
  return ['A2R', 'SYS', u.tid, if (code.isNotEmpty) code, dt].join(' ');
}

int _tidDigitDiff(String a, String b) {
  if (a.length != b.length) return 99;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) d++;
  }
  return d;
}

/// أرقام الترمنل (50xxxxxx) في نص صورة السيستم، متساهل مع غلطات الـ OCR (O/0 ، I/l/1 ، S/5).
List<String> sysPhotoTids(String text) {
  final out = <String>[];
  final re = RegExp(r'(?<![0-9A-Za-z])([5S][0Oo][0-9OoIlS|]{6})(?![0-9A-Za-z])');
  for (final m in re.allMatches(text)) {
    final t = m
        .group(1)!
        .replaceAll(RegExp('[Oo]'), '0')
        .replaceAll(RegExp('[Il|]'), '1')
        .replaceAll('S', '5');
    if (RegExp(r'^50\d{6}$').hasMatch(t) && !out.contains(t)) out.add(t);
  }
  return out;
}

/// تنبيه بس (عمره ما يمنع الإرسال): الترمنل المقروء من صورة السيستم مختلف عن الوحدة المختارة.
/// لو الفرق رقم واحد بس بنعتبره غلطة قراءة (زي 50383702 تتقرا 50383700) ومش بننبّه.
/// M2/F9: ملاحظة لما قراءة الترمنل من صورة السيستم متكملش (مهلة أو خطأ) — مش تنبيه ومبتوقفش حاجة.
const kSysTidUnread = 'مقدرناش نقرا رقم الترمنل من صورة السيستم دلوقتي. بص عليه بعينك قبل الإرسال';

String? sysTidWarning(List<String> read, Unit sel, List<Unit> units) {
  if (read.isEmpty) return null;
  if (read.any((t) => _tidDigitDiff(t, sel.tid) <= 1)) return null;
  final t = read.first;
  Unit? other;
  for (final u in units) {
    if (u.tid == t) other = u;
  }
  final what = other == null ? t : '${other.name} · $t';
  return 'رقم الترمنل في صورة السيستم ($what) مختلف عن الوحدة المختارة (${sel.name} · ${sel.tid}). '
      'اتأكد إنك مختار الوحدة الصح وصورت سيستم نفس الماكينة — لو كله صح كمّل عادي';
}

/// نسخة واتساب لصورة السيستم + شريط أبيض تحتها فيه A2R SYS والترمنل والكود والتاريخ.
/// الشريط بيتضاف تحت الصورة (مش فوقها)، والصورة نفسها بنفس بكسلاتها من غير تصغير.
/// B6: عند أي فشل الدالة بترمي خطأ، و sendBatchFile بيوقف الإرسال كله بدل ما يبعت نسخة أقل جودة
/// (مقصود: مفيش صورة بجودة أقل تتبعت من غير ما الموظف يعرف). الملفات المحفوظة زي ما هي.
Future<String> sysShareCopy(String path, Session s) async {
  try {
    final dir = (await Store.dir()).path;
    final raw = await File(path).readAsBytes();
    final sz = await imageSize(raw);
    // من غير تصغير: صورة السيستم بتتبعت بمقاسها المخزّن (إلا لو فوق ٢٤ ميجا: بتتفك على ٢٤ ميجا)
    final src = await decodeImage(raw, maxWidth: capWidthFor(sz.w, sz.h));
    final w = src.width, h = src.height;
    final text = sysStripText(s.unit, DateTime.now());
    TextPainter mk(double f) => TextPainter(
          text: TextSpan(
            text: text,
            style: TextStyle(
              color: const Color(0xFF000000),
              fontSize: f,
              fontWeight: FontWeight.w700,
              fontFamily: 'monospace',
              letterSpacing: f * 0.08,
              height: 1.0,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
    // الخط كبير على قد عرض الصورة (حوالي 92%) علشان يتقري حتى بعد ضغط واتساب العادي
    var fs = math.max(18.0, w / 16.0);
    var tp = mk(fs);
    if (tp.width > w * 0.92) {
      fs = fs * (w * 0.92) / tp.width;
      tp = mk(fs);
    }
    final pad = math.max(8.0, fs * 0.5);
    final band = (tp.height + pad * 2).ceil();
    final oh = h + band;
    // الشريط بس بيترسم (صغير)، والصورة الكاملة بتتركّب صف صف من غير نسخ RGBA/PNG كاملة زيادة
    final rec = ui.PictureRecorder();
    final c = Canvas(rec);
    c.drawRect(Rect.fromLTWH(0, 0, w.toDouble(), band.toDouble()), Paint()..color = const Color(0xFFFFFFFF));
    c.drawRect(Rect.fromLTWH(0, 0, w.toDouble(), math.max(1.0, fs * 0.06)),
        Paint()..color = const Color(0xFF000000));
    tp.paint(c, Offset((w - tp.width) / 2, pad));
    final pic = rec.endRecording();
    final stripImg = await pic.toImage(w, band);
    pic.dispose();
    final stripPng = await stripImg.toByteData(format: ui.ImageByteFormat.png);
    stripImg.dispose();
    if (stripPng == null) throw Exception('تعذر تجهيز صورة السيستم بالجودة الكاملة');
    final jpg = await _composeEncode(src, Tag(_bytesOf(stripPng), w.toDouble(), band.toDouble()),
        ow: w, oh: oh, ix: 0, iy: 0, tx: 0, ty: h, q: 100, label: 'sysCopy');
    final f = File('$dir/wa_sys_${DateTime.now().microsecondsSinceEpoch}_${_waSeq++}.jpg');
    await f.writeAsBytes(jpg, flush: true);
    AppLog.i('sysCopy ${sz.w}x${sz.h} -> ${w}x$oh strip="$text" ${jpg.length ~/ 1024}KB');
    return f.path;
  } catch (e, st) {
    AppLog.e('sysCopy', e, st);
    rethrow;
  }
}

Future<Uint8List> composeReceiptImage(String path, Session s, {String? pageLabel}) async {
  final src = await File(path).readAsBytes();
  if (await Store.tagHidden(path)) return src;
  final sz = await imageSize(src);
  final maxSide = getMaxSide(await Store.perfMode(), profile: ImageQualityProfile.receipts);
  final img = await decodeImage(src, maxWidth: sz.w > maxSide ? maxSide : null);
  final iw = img.width, ih = img.height;
  final tag = await receiptTag(iw.toDouble(), s, pageLabel: pageLabel);
  final pad = iw * kBandPad;
  final band = (tag.h + pad * 2).ceil();
  final oh = ih + band;
  final q = await Store.jpegQuality(profile: ImageQualityProfile.receipts);
  final jpg = await _composeEncode(img, tag,
      ow: iw, oh: oh, ix: 0, iy: band, tx: ((iw - tag.w) / 2).round(), ty: pad.round(), q: q, label: 'receiptImg');
  await logImageQuality('share-photo', jpg, profile: ImageQualityProfile.receipts);
  return jpg;
}
/// حجم الـ PDF: الصورة بتتحط بنفس الوضوح لكن بحجم أقل.
/// - أطول ضلع لحد 3200 بكسل (صورة الكاميرا 4080 → 3200)، وأصغر من كده بتفضل بأبعادها.
/// - JPEG جودة 88 بدل نسخة التعديل (جودة 100) أو صورة الكاميرا الكاملة.
/// - لو النسخة الجديدة مش أخف بـ10% على الأقل أو فيها أي مشكلة: بنحط الأصل زي ما هو.
/// الصورة المحفوظة نفسها (للتعديل والمشاركة) مبتتغيرش.
const kPdfMaxSide = 3200;
const kPdfJpegQuality = 88;
Future<Uint8List> pdfPageJpeg(Uint8List bytes) async {
  try {
    final sz = await imageSize(bytes);
    if (sz.w <= 0 || sz.h <= 0) return bytes;
    final long = math.max(sz.w, sz.h), short = math.min(sz.w, sz.h);
    final k = long > kPdfMaxSide ? kPdfMaxSide / long : 1.0;
    // flutter_image_compress بيصغّر بنسبة min(w/minW, h/minH)، فالضلع الصغير هو اللي بيحدد النسبة
    final side = math.max(1, (short * k).round());
    final c = await FlutterImageCompress.compressWithList(bytes,
        minWidth: side, minHeight: side, quality: kPdfJpegQuality, format: CompressFormat.jpeg);
    if (!_isJpegHeader(c) || c.length >= bytes.length * 0.9) return bytes;
    final nz = await imageSize(c);
    if (math.min(nz.w, nz.h) < side - 2) return bytes; // اتصغّرت أكتر من المطلوب: نرجع للأصل
    final a = await _jpegMeanLum(bytes), b = await _jpegMeanLum(c);
    if (a == null || b == null || (a - b).abs() >= 25) return bytes;
    return c;
  } catch (e, st) {
    AppLog.e('pdf.fit', e, st);
    return bytes;
  }
}

/// PDF الإيصالات: كل صفحة = جزء أبيض فيه الورقة + صورة الإيصال (بنفس الوضوح وحجم أقل، شوف pdfPageJpeg).
Future<File> buildReceiptsPdf(Session s, List<String> receipts,
    {bool? forceCompact, void Function(int done, int total)? onProgress}) async {
  Store.working++;
  try {
    final doc = pw.Document();
    const pageW = 595.0;
    final pad = pageW * kBandPad;
    final compact = forceCompact ?? false;
    final swPdf = Stopwatch()..start();
    for (var i = 0; i < receipts.length; i++) {
      onProgress?.call(i, receipts.length);
      var bytes = await File(receipts[i]).readAsBytes();
      if (compact) {
        // PDF مضغوط: نسخة أصغر (أقل ضلع ~2200 وجودة 78) لو طلعت أخف وسليمة، وإلا بنستخدم الأصلية
        try {
          // صورة فيها ١٥ إيصال: الضغط لـ 720 هيمسح الأرقام، فبنخلّي دقة أعلى بكتير
          final c = await FlutterImageCompress.compressWithList(bytes,
              minWidth: 2200,
              minHeight: 2200,
              quality: 78,
              format: CompressFormat.jpeg);
          if (c.isNotEmpty && c.length < bytes.length && await _decodesOk(c)) bytes = c;
        } catch (e, st) {
          AppLog.e('pdf.compact', e, st);
        }
      } else {
        bytes = await pdfPageJpeg(bytes);
      }
      await logImageQuality(compact ? 'pdf-compact' : 'pdf-fit', bytes,
          profile: ImageQualityProfile.receipts);
      final sz = await imageSize(bytes);
      final imgH = pageW * sz.h / sz.w;
      final hide = await Store.tagHidden(receipts[i]);
      Tag? pTag;
      pw.MemoryImage? pTagImg;
      var tw = 0.0, th = 0.0, bandH = 0.0;
      if (!hide) {
        pTag = await receiptTag(1000, s, pageLabel: '${i + 1} / ${receipts.length}');
        pTagImg = pw.MemoryImage(pTag.png);
        tw = pageW * pTag.w / 1000;
        th = pageW * pTag.h / 1000;
        bandH = th + pad * 2;
      }
      final pageH = (hide ? 0.0 : bandH) + imgH + 1;
      final image = pw.MemoryImage(bytes);
      doc.addPage(pw.Page(
        pageFormat: PdfPageFormat(pageW, pageH),
        margin: pw.EdgeInsets.zero,
        build: (_) => pw.Column(children: [
          if (!hide && pTagImg != null)
            pw.Container(
              width: pageW,
              height: bandH,
              alignment: pw.Alignment.center,
              child: pw.Image(pTagImg, width: tw, height: th),
            ),
          pw.Image(image, width: pageW, height: imgH),
        ]),
      ));
      await Future.delayed(Duration.zero); // نسيب الواجهة تتنفس على التليفونات الضعيفة
    }
    onProgress?.call(receipts.length, receipts.length);
    final dir = await Store.dir();
    final suffix = compact ? '_compact' : '';
    // R1: كل PDF بيتعمل في فولدر داخلي لوحده، فـ PDF جديد لنفس الوحدة في نفس اليوم مبيكتبش أبداً فوق
    // PDF جلسة قديمة محفوظة في «ملفاتي». اسم الملف اللي بيتبعت زي ما هو بالظبط (POS2 بيتعرف من المحتوى).
    final sub = Directory('${dir.path}/pdfs/${DateTime.now().microsecondsSinceEpoch}');
    await sub.create(recursive: true);
    final file = File('${sub.path}/${s.pdfName}$suffix.pdf');
    await file.writeAsBytes(await doc.save(), flush: true);
    AppLog.i('t pdf compact=$compact ${swPdf.elapsedMilliseconds}ms ${await file.length()}B');
    return file;
  } finally {
    Store.working--;
  }
}

// =====================================================================
//  التخزين
// =====================================================================

String _dayKey() {
  final n = DateTime.now();
  return '${n.year}-${n.month}-${n.day}';
}

// >>> SLOTS — منطق "ملفاتي" (دالّة صافية من غير ملفات ولا إعدادات، عشان تتجرّب لوحدها)
/// كل باتش/إيصالات قديمة بتتحفظ هنا كـ "جلسة" (نفس مفاتيح الإعدادات بتاعتها بالظبط)
/// ومبتتمسحش غير لما الموظف يمسحها بإيده. الأحدث الأول.
class SavedSlots {
  static const rcKeys = <String>['draft', 'pdfPath', 'pdfTime', 'pdfImgs', 'rcSentAt', 'rcSentImgs', 'pdfWho', 'extOriginReceipts'];
  static const biKeys = <String>[
    'batchImg', 'batchSentAt', 'bi_count', 'bi_pi', 'bi_col', 'bi_total', 'systemImg',
    'bt_count', 'bt_pi', 'bt_col', 'bt_total', // الأرقام اللي الموظف كتبها للباتش ده (بتتحفظ وهو بيكتب)
    'batchParts', 'batchPartsOrd', 'extOriginBatch', // صور الباتشات لوحدها لما يكون في أكتر من باتش في الصورة المجمّعة
  ];
  static const listKeys = <String>{'draft', 'pdfImgs', 'rcSentImgs', 'batchParts'};
  static const intKeys = <String>{'pdfTime', 'rcSentAt', 'batchSentAt', 'savedAt'};
  static List<String> keysOf(bool batch) => batch ? biKeys : rcKeys;

  static List<String> strList(Object? v) =>
      v is List ? [for (final e in v) if (e is String && e.isNotEmpty) e] : <String>[];

  static bool hasContent(Map<String, Object?> s, bool batch) {
    if (batch) return s['batchImg'] is String;
    return strList(s['draft']).isNotEmpty || s['pdfPath'] is String;
  }

  /// كل الملفات اللي الجلسة دي محتاجاها (عشان التنظيف ميمسحهاش).
  static Set<String> files(Map<String, Object?> s) => {
        ...strList(s['draft']),
        ...strList(s['pdfImgs']),
        ...strList(s['rcSentImgs']),
        ...strList(s['batchParts']),
        for (final k in ['pdfPath', 'batchImg', 'systemImg'])
          if (s[k] is String) s[k] as String,
      };

  static Map<String, Object?> _only(Map<String, Object?> s, bool batch) => {
        for (final k in keysOf(batch))
          if (s[k] != null) k: listKeys.contains(k) ? strList(s[k]) : s[k],
      };

  /// الجلسة الحالية تتنقل لأول "ملفاتي" (لو فيها حاجة) والحالية تبقى فاضية.
  static ({Map<String, Object?> cur, List<Map<String, Object?>> saved}) stash(
      Map<String, Object?> cur, List<Map<String, Object?>> saved, bool batch, int now) {
    final out = [for (final x in saved) Map<String, Object?>.from(x)];
    if (hasContent(cur, batch)) out.insert(0, {..._only(cur, batch), 'savedAt': now});
    return (cur: <String, Object?>{}, saved: out);
  }

  /// فتح جلسة محفوظة للتعديل: الحالية (لو فيها حاجة) تتحفظ مكانها، ومفيش حاجة بتضيع.
  static ({Map<String, Object?> cur, List<Map<String, Object?>> saved}) reopen(
      Map<String, Object?> cur, List<Map<String, Object?>> saved, int i, bool batch, int now) {
    if (i < 0 || i >= saved.length) return (cur: cur, saved: saved);
    final rest = [for (final x in saved) Map<String, Object?>.from(x)];
    final item = rest.removeAt(i);
    final st = stash(cur, rest, batch, now);
    return (cur: _only(item, batch), saved: st.saved);
  }

  /// بيشيل الملفات اللي اتمسحت من على التليفون، ويشيل الجلسة لو مبقاش فيها حاجة.
  static List<Map<String, Object?>> prune(
      List<Map<String, Object?>> saved, bool batch, bool Function(String) exists) {
    final out = <Map<String, Object?>>[];
    for (final s0 in saved) {
      final s = Map<String, Object?>.from(s0);
      for (final k in listKeys) {
        if (s[k] != null) s[k] = strList(s[k]).where(exists).toList();
      }
      for (final k in ['pdfPath', 'batchImg', 'systemImg']) {
        final v = s[k];
        if (v != null && (v is! String || !exists(v))) s.remove(k);
      }
      if (!batch && s['pdfPath'] == null) {
        s.remove('pdfTime');
        s.remove('pdfImgs');
      }
      if (!batch && strList(s['rcSentImgs']).isEmpty) {
        s.remove('rcSentAt');
        s.remove('rcSentImgs');
      }
      if (hasContent(s, batch)) out.add(s);
    }
    return out;
  }

  static List<Map<String, Object?>> decode(String? raw) => tryDecode(raw) ?? [];

  /// زي decode بس بيرجّع null لو النص موجود ومش مقروء (عشان منكتبش فوق قايمة بايظة ولا ننضف ملفاتها).
  static List<Map<String, Object?>>? tryDecode(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final l = jsonDecode(raw);
      if (l is! List) return null;
      return [
        for (final e in l)
          if (e is Map)
            {
              for (final en in e.entries)
                if (en.key is String && en.value != null)
                  en.key as String: listKeys.contains(en.key)
                      ? strList(en.value)
                      : (intKeys.contains(en.key) && en.value is num
                          ? (en.value as num).toInt()
                          : en.value),
            }
      ];
    } catch (_) {
      return null;
    }
  }

  static String encode(List<Map<String, Object?>> l) => jsonEncode(l);
}
// <<< SLOTS

class Store {
  static const pdfLife = Duration(hours: 24);

  /// (قديم) مدة الاحتفاظ بعد الإرسال — مبقتش مستخدمة: الملفات بتفضل لحد ما تتمسح بالإيد.
  static const sentLife = Duration(hours: 12);
  static int working = 0; // عدد العمليات الشغالة (بتمنع التنظيف أثناءها)
  static Future<SharedPreferences> get _p => SharedPreferences.getInstance();

  static Future<Directory> dir() async {
    final base = await getApplicationDocumentsDirectory();
    final d = Directory('${base.path}/a2r');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  static Future<void> del(String path) async {
    _adaptiveCache.remove(path);
    if (_hotImgPath == path) {
      _hotImgPath = null;
      _hotImgBytes = null;
    }
    final sink = Zone.current[#a2rTrash];
    if (sink is TrashSink) {
      // مسح بإيد الموظف: الملف بيروح سلة المحذوفات (٧ أيام) بدل المسح النهائي
      await sink.take(path);
      return;
    }
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
      final bf = File(baseOf(path));
      if (await bf.exists()) await bf.delete();
      final p = await _p;
      await p.remove('pos:$path');
      await p.remove('edit:$path');
      await p.remove('notag:$path');
      await p.remove('asis:$path');
      await p.remove('tagwas:$path');
      await p.remove('enh:$path');
      await p.remove('ocr:$path');
      await p.remove('quality:$path');
      await p.remove('pendingEdit:$path');
      final kept = p.getStringList('kept');
      if (kept != null && kept.remove(path)) await p.setStringList('kept', kept);
      final arch = p.getStringList('archive');
      if (arch != null && arch.remove(path)) await p.setStringList('archive', arch);
    } catch (e, st) {
      AppLog.e('del', e, st);
    }
  }

  // --- إعدادات الموظف ---

  static Future<PerfMode> perfMode() async {
    final i = (await _p).getInt('perfMode') ?? 1;
    return PerfMode.values[i.clamp(0, 2)];
  }

  static Future<void> setPerfMode(PerfMode m) async => (await _p).setInt('perfMode', m.index);

  /// وضع الماسح: 0 تلقائي، 1 قص بس، 2 قص + فلتر، 3 كامل
  static Future<int> scanSetting() async => ((await _p).getInt('scanMode') ?? 0).clamp(0, 3);
  static Future<void> setScanSetting(int v) async => (await _p).setInt('scanMode', v);

  /// محرك التصوير: 0 كاميرا A2R المخصصة، 1 ماسح جوجل (ML Kit) — الافتراضي ماسح جوجل
  /// محرك التصوير الافتراضي للتطبيق كله (والباتش): 1 ماسح جوجل (الافتراضي)، 0 كاميرا A2R. من الإعدادات بس.
  static Future<int> scanEngine() async {
    final p = await _p;
    // مرة واحدة: النسخ القديمة كانت بتغيّر المحرك العام لما تختار كاميرا A2R في إيصالات الدفع، فبنرجّعه لماسح جوجل
    if (p.getBool('engMig1') != true) {
      await p.setInt('scanEngine', 1);
      await p.setBool('engMig1', true);
    }
    return (p.getInt('scanEngine') ?? 1).clamp(0, 2);
  }

  static Future<void> setScanEngine(int v) async => (await _p).setInt('scanEngine', v);

  /// محرك التصوير بتاع إيصالات الدفع بس (اختيارك في أول الملف). مبيأثرش على الباتش ولا على باقي التطبيق.
  /// 2 = ماسح جوجل الكامل (قص + تحسين زي CamScanner)، 1 = ماسح جوجل قص بس، 0 = كاميرا A2R.
  static Future<int> scanEngineReceipts() async {
    final p = await _p;
    // مرة واحدة: الوضع الكامل بقى الافتراضي لإيصالات الدفع (اللي اختار كاميرا A2R بيفضل زي ما هو)
    if (p.getBool('engMig2') != true) {
      if ((p.getInt('scanEngineR') ?? 1) == 1) await p.setInt('scanEngineR', 2);
      await p.setBool('engMig2', true);
    }
    return (p.getInt('scanEngineR') ?? 2).clamp(0, 2);
  }

  static Future<void> setScanEngineReceipts(int v) async => (await _p).setInt('scanEngineR', v);

  /// جودة الصورة: 0 صغيرة، 1 عادية، 2 عالية
  static Future<int> qualitySetting() async => ((await _p).getInt('jpegQ') ?? 1).clamp(0, 2);
  static Future<void> setQualitySetting(int v) async => (await _p).setInt('jpegQ', v);

  /// دقة الصورة: 0 تلقائي (حسب وضع الأداء)، 1 صغيرة 720p، 2 متوسطة 1080p، 3 عالية 4K، 4 أعلى
  static Future<int> resSetting() async => ((await _p).getInt('resLevel') ?? 0).clamp(0, kResLevels.length);
  static Future<void> setResSetting(int v) async {
    gResLevel = v.clamp(0, kResLevels.length);
    await (await _p).setInt('resLevel', gResLevel);
  }

  static Future<int> jpegQuality({ImageQualityProfile? profile}) async {
    final b = await _jpegQualityBase();
    return profile == null ? b : math.max(b, profile.jpegQuality);
  }

  static Future<int> _jpegQualityBase() async {
    switch (await qualitySetting()) {
      case 0:
        return 65;
      case 2:
        return 92;
      default:
        return (await perfMode()) == PerfMode.pro ? 90 : 82;
    }
  }

  /// شيل الصورة من المسودة من غير ما نمسح الملف (عشان "تراجع").
  // cam: تعديلات قايمة المسودة بتتنفّذ واحدة ورا التانية، عشان حفظ لقطة ومسح لقطة في نفس الوقت ميضيّعوش تعديل بعض
  static Future<void> _draftTail = Future<void>.value();
  static Future<void> _draftLocked(Future<void> Function() f) {
    final r = _draftTail.then((_) => f());
    _draftTail = r.then((_) {}, onError: (_) {});
    return r;
  }

  static Future<void> unlistFromDraft(String path) => _draftLocked(() => _unlistFromDraftRaw(path));

  static Future<void> _unlistFromDraftRaw(String path) async {
    final l = await draft();
    l.remove(path);
    await (await _p).setStringList('draft', l);
  }

  static Future<void> relistInDraft(String path, int index) => _draftLocked(() => _relistInDraftRaw(path, index));

  static Future<void> _relistInDraftRaw(String path, int index) async {
    if (!File(path).existsSync()) return;
    final l = await draft();
    if (!l.contains(path)) l.insert(index.clamp(0, l.length), path);
    await (await _p).setStringList('draft', l);
  }

  static Future<ScanFilter> filter() async {
    final p = await _p;
    // New automatic policy is the default once, then explicit manual choices persist.
    if (p.getBool('adaptiveReceiptV2') != true) {
      await p.setInt('filter', ScanFilter.adaptive.index);
      await p.setBool('adaptiveFilterV1', true);
      await p.setBool('adaptiveReceiptV2', true);
    }
    final i = p.getInt('filter') ?? ScanFilter.adaptive.index;
    return ScanFilter.values[i.clamp(0, ScanFilter.values.length - 1)];
  }

  static Future<void> setFilter(ScanFilter f) async => (await _p).setInt('filter', f.index);

  /// المظهر: 0 داكن (الافتراضي)، 1 زي النظام، 2 فاتح
  static Future<int> themeSetting() async => ((await _p).getInt('themeMode') ?? 0).clamp(0, 2).toInt();
  static Future<void> setThemeSetting(int v) async => (await _p).setInt('themeMode', v);

  /// اللون: 0 ذهبي (الافتراضي)، 1 فضي، 2 أزرق
  static Future<int> paletteSetting() async =>
      ((await _p).getInt('palette') ?? 0).clamp(0, AppPalette.values.length - 1).toInt();
  static Future<void> setPaletteSetting(int v) async => (await _p).setInt('palette', v);

  /// القص التلقائي: 0 ذكي (الافتراضي)، 1 مستطيل دايماً، 2 منظور دايماً
  static Future<int> autoCropSetting() async =>
      ((await _p).getInt('autoCrop') ?? 0).clamp(0, 2).toInt();
  static Future<void> setAutoCropSetting(int v) async => (await _p).setInt('autoCrop', v);

  static Future<bool> continuous() async => (await _p).getBool('continuous') ?? true;
  static Future<void> setContinuous(bool v) async => (await _p).setBool('continuous', v);

  /// قص الهوامش البيضاء الفاضية بعد تعديل الإيصال (مقفول افتراضياً)
  static Future<bool> trimMargins() async => (await _p).getBool('trim') ?? false;
  static Future<void> setTrimMargins(bool v) async => (await _p).setBool('trim', v);

  /// حجم الـ PDF: 0 كما هو، 1 مضغوط
  static Future<int> pdfSize() async => ((await _p).getInt('pdfSize') ?? 0).clamp(0, 1).toInt();
  static Future<void> setPdfSize(int v) async => (await _p).setInt('pdfSize', v);

  /// إعداد مفضل لكل فلتر: [تباين، سطوع، حدة]
  static Future<List<double>?> favOf(ScanFilter f) async {
    try {
      final s = (await _p).getString('fav:${f.name}');
      if (s == null) return null;
      final l = [for (final e in (jsonDecode(s) as List)) (e as num).toDouble()];
      return l.length == 3 ? l : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> setFav(ScanFilter f, List<double>? v) async {
    final p = await _p;
    if (v == null) {
      await p.remove('fav:${f.name}');
    } else {
      await p.setString('fav:${f.name}', jsonEncode(v));
    }
  }

  static Future<bool> autoEdit() async => (await _p).getBool('autoEdit') ?? false;
  static Future<void> setAutoEdit(bool v) async => (await _p).setBool('autoEdit', v);

  /// ورقة الباتش بقت على الصورة بس (الشريط تحت وفوق اتلغوا)، فالقيمة دايماً 2.
  static Future<int> batchLayout() async => 2;
  static Future<void> setBatchLayout(int v) async => (await _p).setInt('batchLayout', v);

  /// حجم الورقة في وضع الشريط (نسبة من عرض الصورة)
  static Future<double> bandScale() async =>
      ((await _p).getDouble('bandScale2') ?? kBatchTagW).clamp(0.3, kBandMaxScale).toDouble();
  static Future<void> setBandScale(double v) async => (await _p).setDouble('bandScale2', v);

  // --- مكان وحجم الورقة ---
  static Future<TagPos?> pos(String path) async =>
      TagPos.decode((await _p).getString('pos:$path'));

  static Future<TagPos> assignPos(String path, Tag ref, bool batch) async {
    final p = await _p;
    var v = TagPos.decode(p.getString('pos:$path'));
    if (v == null) {
      v = TagPos.decode(p.getString(batch ? 'lastPos_b' : 'lastPos_r')) ?? TagPos.initial(ref);
      await p.setString('pos:$path', v.encode());
    }
    return v;
  }

  /// مكان الورقة لصورة باتش: بيتحفظ للصورة دي، وكمان كأساس للباتشات الجاية.
  /// اللي بيتحفظ هو المسافة من أسفل الصورة (مش من فوق) عشان المكان يتكيف مع أي ارتفاع للصورة.
  static Future<void> saveBatchPos(String path, TagPos v, double aspect) async {
    final p = await _p;
    await p.setString('pos:$path', v.encode());
    await p.setString('lastBot_b', '${v.cx},${aspect - v.cy},${v.s}');
  }

  /// آخر مكان ظبطه الموظف للورقة، متحوّل لصورة بالارتفاع ده (null لو لسه محدش حركها).
  static Future<TagPos?> lastBatchPos(double aspect) async {
    final v = (await _p).getString('lastBot_b')?.split(',');
    if (v == null || v.length != 3) return null;
    final a = double.tryParse(v[0]), b = double.tryParse(v[1]), c = double.tryParse(v[2]);
    if (a == null || b == null || c == null || !a.isFinite || !b.isFinite || !c.isFinite) return null;
    return TagPos(a.clamp(0.0, 1.0).toDouble(), aspect - b, c.clamp(kTagMinScale, 1.0).toDouble());
  }

  /// بيحفظ مكان الورقة لصورة واحدة بس من غير ما يغيّر المكان الافتراضي المحفوظ للباتشات الجاية.
  static Future<void> setPosFor(String path, TagPos v) async =>
      (await _p).setString('pos:$path', v.encode());

  static Future<void> savePos(String path, TagPos v, bool batch) async {
    final p = await _p;
    await p.setString('pos:$path', v.encode());
    await p.setString(batch ? 'lastPos_b' : 'lastPos_r', v.encode());
  }

  // --- صورة الباتش ---
  static Future<String?> batchImg() async {
    final v = (await _p).getString('batchImg');
    if (v == null || !File(v).existsSync()) return null;
    return v;
  }

  /// [fresh] = true لما تكون صورة باتش جديدة (تصوير/معرض)، false لما تكون نتيجة تعديل نفس الباتش.
  /// الباتش الجديد بعد باتش اتبعت بيبدأ من الأول (علامة الإرسال وبيانات الباتش القديمة بتتصفّر).
  /// keepSystem (B7 «صوّر الورقة بس»): باتش جديد بس صورة السيستم الحالية بتفضل معاه.
  static Future<void> setBatchImg(String path, {bool fresh = false, bool keepSystem = false}) async {
    final p = await _p;
    final old = p.getString('batchImg');
    if (old != null && old != path) {
      if (fresh && File(old).existsSync()) {
        // cam: باتش جديد مبيمسحش القديم، بيروح للأرشيف (المسح يدوي بس)
        final arch = p.getStringList('archive') ?? [];
        if (!arch.contains(old)) arch.add(old);
        await p.setStringList('archive', arch);
      } else {
        await del(old);
      }
    }
    await p.setString('batchImg', path);
    if (fresh) await _retireParts(p, keep: path);
    if (fresh && old != path) {
      for (final k in kBatchTypedKeys) {
        await p.remove(k); // صورة باتش جديدة: الأرقام بتتقرا من جديد
      }
    }
    // باتش جديد من الكاميرا/المعرض: صورة السيستم القديمة متتعادلش معاه
    if (fresh && old != null && old != path && !keepSystem) await _clearSystemPhoto(p, archive: true);
    if (fresh && p.getInt('batchSentAt') != null) await _resetBatchMeta(p, archive: true);
  }

  // --- باتشات كتير في صورة واحدة ---
  /// صور الباتشات لوحدها (بالترتيب). أقل من 2 = باتش واحد عادي.
  static Future<List<String>> batchParts() async {
    final l = (await _p).getStringList('batchParts') ?? [];
    return l.where((e) => File(e).existsSync()).toList();
  }

  static Future<void> setBatchParts(List<String> l, {bool? manualOrder}) async {
    final p = await _p;
    if (l.length < 2) {
      await p.remove('batchParts');
      await p.remove('batchPartsOrd');
      return;
    }
    await p.setStringList('batchParts', l);
    if (manualOrder != null) {
      if (manualOrder) {
        await p.setString('batchPartsOrd', 'manual');
      } else {
        await p.remove('batchPartsOrd');
      }
    }
  }

  /// الموظف رتّب الباتشات بإيده (الترتيب التلقائي برقم الباتش بيقف).
  static Future<bool> batchPartsManual() async => (await _p).getString('batchPartsOrd') == 'manual';

  /// الصورة المجمّعة (أو صورة الباتش الوحيد اللي فاضل) بتبقى صورة الباتش الحالية.
  /// القديمة بتتمسح بس لو مش واحدة من صور الباتشات (الصورة المجمّعة القديمة نسخة متحسبة).
  /// مبتصفّرش الأرقام اللي الموظف كتبها ولا صورة السيستم.
  static Future<void> setBatchComposite(String path) async {
    final p = await _p;
    final old = p.getString('batchImg');
    final parts = p.getStringList('batchParts') ?? [];
    await p.setString('batchImg', path);
    if (old != null && old != path && !parts.contains(old)) {
      final arch = p.getStringList('archive') ?? [];
      if (!arch.contains(old)) await del(old);
    }
  }

  /// باتش جديد/إعادة أخذ: صور الباتشات القديمة بتروح للأرشيف (المسح يدوي بس).
  static Future<void> _retireParts(SharedPreferences p, {String? keep}) async {
    final l = p.getStringList('batchParts') ?? [];
    for (final f in l) {
      if (f != keep) await _archivePath(p, f);
    }
    await p.remove('batchParts');
    await p.remove('batchPartsOrd');
  }

  static Future<void> _resetBatchMeta(SharedPreferences p, {bool archive = false}) async {
    await p.remove('batchSentAt');
    for (final k in ['bi_count', 'bi_pi', 'bi_col', 'bi_total', ...kBatchTypedKeys]) {
      await p.remove(k);
    }
    await _clearSystemPhoto(p, archive: archive);
  }

  /// صورة السيستم المرفقة بالباتش الحالي (بتتبعت معاه كصورة مستقلة بنفس الوصف).
  static Future<String?> systemPhoto() async {
    final p = await _p;
    final s = p.getString('systemImg');
    if (s != null && !File(s).existsSync()) {
      await p.remove('systemImg');
      return null;
    }
    return s;
  }

  static Future<void> archivePath(String path) async => _archivePath(await _p, path);

  static Future<void> setSystemPhoto(String path) async {
    final p = await _p;
    final old = p.getString('systemImg');
    if (old != null && old != path) await _archivePath(p, old); // cam: القديمة للأرشيف مش بتتمسح
    await p.setString('systemImg', path);
  }

  /// cam: بينقل ملف للأرشيف من غير ما يمسحه (المسح يدوي بس من شاشة الأرشيف).
  static Future<void> _archivePath(SharedPreferences p, String path) async {
    if (!File(path).existsSync()) return;
    final arch = p.getStringList('archive') ?? [];
    if (!arch.contains(path)) arch.add(path);
    await p.setStringList('archive', arch);
  }

  static Future<void> _clearSystemPhoto(SharedPreferences p, {bool archive = false}) async {
    final old = p.getString('systemImg');
    if (old != null) {
      if (archive) {
        await _archivePath(p, old);
      } else {
        await del(old);
      }
    }
    await p.remove('systemImg');
  }

  /// cam: إعادة أخذ للباتش: الصورة والسيستم بيروحوا للأرشيف مش بيتمسحوا.
  static Future<void> retireBatchImg() async {
    final p = await _p;
    final old = p.getString('batchImg');
    if (old != null) await _archivePath(p, old);
    await _retireParts(p);
    await p.remove('batchImg');
    await _resetBatchMeta(p, archive: true);
  }

  /// cam: الـPDF المتبعت بيتنقل لأرشيف بإسم فيه الوقت بدل ما يتمسح أو يتكتب فوقه.
  static Future<void> _archiveSentPdf(SharedPreferences p, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    final dir = (await dir_()).path;
    final base = path.split('/').last;
    final pre = p.getInt('rcSentAt') != null ? 'sent' : 'pdf';
    final dst = '$dir/${pre}_${DateTime.now().millisecondsSinceEpoch}_$base';
    await f.rename(dst);
    final arch = p.getStringList('archive') ?? [];
    arch.add(dst);
    await p.setStringList('archive', arch);
  }

  static Future<Directory> dir_() => dir();

  static Future<void> clearBatchImg() async {
    final p = await _p;
    final old = p.getString('batchImg');
    if (old != null) await del(old);
    for (final f in p.getStringList('batchParts') ?? const <String>[]) {
      await del(f);
    }
    await p.remove('batchParts');
    await p.remove('batchPartsOrd');
    await p.remove('batchImg');
    await _resetBatchMeta(p);
  }

  /// بعد إرسال الباتش: الصورة وبياناتها بيفضلوا ١٢ ساعة (قابلين للتعديل وإعادة الإرسال).
  static Future<void> afterBatchSent([String? tid]) async {
    final p = await _p;
    await p.setInt('batchSentAt', DateTime.now().millisecondsSinceEpoch);
    await setFlag('batch');
    if (tid != null && tid.isNotEmpty) {
      // B9: «اتبعت النهارده» لكل ماكينة لوحدها (وحدة تانية النهارده متتحسبش مكرر)
      final day = _dayKey();
      final cur = p.getString('batchSentTids') ?? '';
      final parts = cur.split('|');
      final set = parts.length == 2 && parts[0] == day ? parts[1].split(',').where((e) => e.isNotEmpty).toSet() : <String>{};
      set.add(tid);
      await p.setString('batchSentTids', '$day|${set.join(',')}');
    }
  }

  /// B9: الباتش بتاع الماكينة دي اتبعت النهارده؟
  static Future<bool> batchSentToday(String tid) async {
    final cur = (await _p).getString('batchSentTids') ?? '';
    final parts = cur.split('|');
    if (parts.length != 2 || parts[0] != _dayKey()) return false;
    return parts[1].split(',').contains(tid);
  }

  /// B8: آخر تنبيه ترمنل لصورة سيستم معيّنة (بيتعرض تاني قبل الإرسال). null = مفيش تنبيه.
  static Future<void> setSysTidWarn(String path, String? w) async {
    final p = await _p;
    if (w == null) {
      await p.remove('sysTidWarn');
    } else {
      await p.setString('sysTidWarn', jsonEncode({'p': path, 'w': w}));
    }
  }

  static Future<String?> sysTidWarn(String path) async {
    try {
      final raw = (await _p).getString('sysTidWarn');
      if (raw == null) return null;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      return m['p'] == path ? m['w'] as String? : null;
    } catch (_) {
      return null;
    }
  }

  /// وقت إرسال الباتش (null لو لسه متبعتش).
  static Future<DateTime?> batchSentAt() async {
    final p = await _p;
    final t = p.getInt('batchSentAt');
    if (t == null || p.getString('batchImg') == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(t);
  }

  // --- صور الإيصالات ---
  static Future<void> setDraft(List<String> l) async => (await _p).setStringList('draft', l);

  static Future<List<String>> pdfImgs() async => (await _p).getStringList('pdfImgs') ?? [];

  static Future<List<String>> draft() async {
    final l = (await _p).getStringList('draft') ?? [];
    return l.where((e) => File(e).existsSync()).toList();
  }

  static Future<void> addToDraft(String path) => _draftLocked(() => _addToDraftRaw(path));

  static Future<void> _addToDraftRaw(String path) async {
    final l = await draft();
    final p = await _p;
    if (l.isEmpty) {
      // مسودة جديدة بعد ما اتمسح كل حاجة: متفضلش علامة "اتبعت" قديمة
      await p.remove('rcSentAt');
      await p.remove('rcSentImgs');
    }
    l.add(path);
    await p.setStringList('draft', l);
  }

  static Future<void> removeFromDraft(String path) => _draftLocked(() => _removeFromDraftRaw(path));

  static Future<void> _removeFromDraftRaw(String path) async {
    final l = await draft();
    l.remove(path);
    await del(path);
    await (await _p).setStringList('draft', l);
  }

  static Future<void> clearDraft() async {
    for (final e in await draft()) {
      await del(e);
    }
    final p = await _p;
    await p.setStringList('draft', []);
    await p.remove('rcSentAt');
    await p.remove('rcSentImgs');
  }

  // --- نسخة الصورة الأصلية + إعدادات التعديل (تعديل غير مدمّر) ---
  static String baseOf(String path) => path.replaceFirst(RegExp(r'\.jpg$'), '_base.jpg');

  /// صورة معلّم عليها "من غير ورقة". الصورة الجديدة دايماً بتبدأ بالورقة.
  static Future<bool> noTag(String path) async => (await _p).getBool('notag:$path') ?? false;

  static Future<void> setNoTag(String path, bool v) async {
    final p = await _p;
    if (v) {
      await p.setBool('notag:$path', true);
    } else {
      await p.remove('notag:$path');
    }
  }

  /// صفحة/صورة جاية من ملف اتفتح للتعديل: تظهر زي ما هي في الملف بالظبط،
  /// من غير ما البرنامج يضيف عليها ورقة جديدة (شريط العنوان اللي في الملف
  /// يفضل زي ما هو ومبيتكررش). الإضافة بتبقى على الصفحة الجديدة اللي
  /// الموظف يضيفها بس. لو عايز يظهر الورقة عليها يقدر من زرار الورقة.
  static Future<bool> asIs(String path) async => (await _p).getBool('asis:$path') ?? false;

  static Future<void> setAsIs(String path, bool v) async {
    final p = await _p;
    if (v) {
      await p.setBool('asis:$path', true);
    } else {
      await p.remove('asis:$path');
    }
  }

  /// الورقة متتضافش على الصورة دي: يا الموظف قفلها، يا هي صفحة ملف مفتوح زي ما هي.
  static Future<bool> tagHidden(String path) async =>
      await noTag(path) || await asIs(path);

  /// إظهار ورقة البيانات بإيد الموظف (زرار الورقة تبديل إظهار/إخفاء).
  /// حالة الصفحة قبل الإظهار بتتحفظ («asis» صفحة ملف زي ما هي / «notag»
  /// الموظف كان قافلها)، فالدوسة التانية تشيل الورقة وترجّع الصفحة زي ما
  /// كانت بالظبط: صفحة الملف ترجع «زي ما هي» من غير تحذير «من غير ورقة».
  static Future<void> showTag(String path) async {
    final p = await _p;
    if (await tagHidden(path)) {
      await p.setString('tagwas:$path', await asIs(path) ? 'asis' : 'notag');
    }
    await setAsIs(path, false);
    await setNoTag(path, false);
  }

  /// إخفاء ورقة البيانات بالدوسة التانية: بترجع لحالتها قبل الإظهار لو
  /// متسجلة، وغير كده الموظف قفل ورقة صفحته بنفسه (تحذير الإرسال يفضل).
  static Future<void> hideTag(String path) async {
    final p = await _p;
    final was = p.getString('tagwas:$path');
    await p.remove('tagwas:$path');
    if (was == 'asis') {
      await setAsIs(path, true); // صفحة ملف: ترجع زي ما كانت بالظبط
      await setNoTag(path, false);
    } else {
      await setAsIs(path, false);
      await setNoTag(path, true);
    }
  }

  /// حالة «قبل الإظهار» بتتنقل للمسار الجديد بعد تعديل الصورة، فالدوسة
  /// التانية بعد التعديل ترجّع الصفحة زي ما كانت برضه.
  static Future<void> carryTagWas(String old, String neu) async {
    if (old == neu) return;
    final p = await _p;
    final was = p.getString('tagwas:$old');
    if (was != null) await p.setString('tagwas:$neu', was);
  }

  /// صورة متحسّنة من ماسح جوجل الكامل: منطبّقش عليها فلتر الإيصال تاني (منع التحسين المزدوج).
  static Future<bool> enhanced(String path) async => (await _p).getBool('enh:$path') ?? false;

  static Future<void> setEnhanced(String path, bool v) async {
    final p = await _p;
    if (v) {
      await p.setBool('enh:$path', true);
    } else {
      await p.remove('enh:$path');
    }
  }

  static Future<bool> editPending(String path) async =>
      (await _p).getBool('pendingEdit:$path') ?? false;

  static Future<void> setEditPending(String path, bool value) async =>
      (await _p).setBool('pendingEdit:$path', value);

  static Future<ImageQualityProfile?> qualityProfile(String path) async {
    final p = await _p;
    if (p.getString('quality:$path') == ImageQualityProfile.detailedCapture.id) {
      return ImageQualityProfile.detailedCapture;
    }
    if (p.getString('quality:$path') == ImageQualityProfile.receipts.id) {
      return ImageQualityProfile.receipts;
    }
    if (p.getString('quality:$path') == ImageQualityProfile.batch.id) {
      return ImageQualityProfile.batch;
    }
    // Existing receipt drafts and PDFs get the receipt profile on first use.
    if ((p.getStringList('draft') ?? []).contains(path) ||
        (p.getStringList('pdfImgs') ?? []).contains(path) ||
        (p.getStringList('rcSentImgs') ?? []).contains(path)) {
      await p.setString('quality:$path', ImageQualityProfile.receipts.id);
      return ImageQualityProfile.receipts;
    }
    return null;
  }

  static Future<void> setQualityProfile(String path, ImageQualityProfile profile) async =>
      (await _p).setString('quality:$path', profile.id);

  /// نص الصورة المقروء بالـ OCR (بيتخزن أول مرة قراءة عشان البحث يبقى سريع).
  static Future<String?> ocrText(String path) async => (await _p).getString('ocr:$path');

  static Future<void> setOcrText(String path, String t) async =>
      (await _p).setString('ocr:$path', t);

  // --- الأرشيف: صور متعلّم عليها "احتفظ بيها" بتتنقل هنا بدل المسح بعد ١٢ ساعة من الإرسال ---
  static Future<List<String>> archive() async {
    final l = (await _p).getStringList('archive') ?? [];
    return l.where((e) => File(e).existsSync()).toList();
  }

  static Future<bool> isKept(String path) async =>
      ((await _p).getStringList('kept') ?? []).contains(path);

  /// تعليم/إلغاء تعليم صورة "احتفظ بيها". بيتطبق لما تتبعت وتعدّي ١٢ ساعة.
  static Future<void> setKept(String path, bool v) async {
    final p = await _p;
    final l = p.getStringList('kept') ?? [];
    if (v && !l.contains(path)) {
      l.add(path);
      await p.setStringList('kept', l);
    } else if (!v && l.remove(path)) {
      await p.setStringList('kept', l);
    }
  }

  /// مسح صورة من الأرشيف نهائياً.
  /// مسح الباتش المفتوح بإيد الموظف: بيروح السلة، ولو اترجّع بيظهر في «ملفاتي».
  static Future<void> trashCurrentBatch() async {
    final p = await _p;
    final cur = _readCur(p, true);
    await Trash.run('batch', Trash.titleOf(cur, true), cur, () async {
      await keptToArchive(true);
      await clearBatchImg();
    });
  }

  /// مسح صور الإيصالات المفتوحة بإيد الموظف (الـ PDF مش جزء منها، ليه زرار لوحده).
  static Future<void> trashCurrentDraft() async {
    final p = await _p;
    final cur = <String, Object?>{
      for (final k in ['draft', 'rcSentAt', 'rcSentImgs'])
        if (_readCur(p, false)[k] != null) k: _readCur(p, false)[k],
    };
    await Trash.run('receipts', Trash.titleOf(cur, false), cur, () async {
      await keptToArchive(false);
      await clearDraft();
    });
  }

  /// مسح ملف محفوظ لوحده (الأرشيف) بإيد الموظف → السلة.
  static Future<void> trashArchived(String path) =>
      Trash.run('file', Trash.fileTitle(path), null, () => unarchive(path));

  static Future<void> unarchive(String path) async {
    final p = await _p;
    final l = p.getStringList('archive') ?? [];
    if (l.remove(path)) await p.setStringList('archive', l);
    await del(path);
  }

  static Future<EditParams?> editOf(String path) async =>
      EditParams.decode((await _p).getString('edit:$path'));

  static Future<void> setEdit(String path, EditParams e) async =>
      (await _p).setString('edit:$path', e.encode());

  /// بعد تعديل إيصال: الصورة الجديدة تاخد مكان القديمة في نفس الترتيب.
  static Future<void> replaceInDraft(String old, String neu) => _draftLocked(() => _replaceInDraftRaw(old, neu));

  static Future<void> _replaceInDraftRaw(String old, String neu) async {
    final l = await draft();
    final i = l.indexOf(old);
    if (i < 0) {
      l.add(neu);
    } else {
      l[i] = neu;
    }
    final p = await _p;
    await p.setStringList('draft', l);
    if (await noTag(old)) await setNoTag(neu, true); // الاختيار يفضل بعد التعديل
    if (await asIs(old)) await setAsIs(neu, true); // صفحة الملف تفضل زي ما هي بعد التعديل
    await carryTagWas(old, neu);
    if (await enhanced(old)) await setEnhanced(neu, true);
    final profile = await qualityProfile(old);
    if (profile != null) await setQualityProfile(neu, profile);
    // لو الصورة كانت من اللي اتبعتوا: الصورة المعدّلة تاخد مكانها في قايمة "اتبعت"
    final sent = p.getStringList('rcSentImgs');
    if (sent != null && sent.contains(old)) {
      await p.setStringList('rcSentImgs', [for (final x in sent) x == old ? neu : x]);
    }
    // الـ PDF القديم مبقاش مظبوط بعد التعديل
    if ((p.getStringList('pdfImgs') ?? []).contains(old)) await clearPdf();
    await del(old);
  }

  /// زي replaceInDraft بس الصورة القديمة بتروح «ملفاتي» (الأرشيف) بدل المسح:
  /// إضافة/مسح إيصال جوه صورة شيت، والنسخة اللي قبل التعديل تفضل موجودة.
  static Future<void> replaceInDraftArchiving(String old, String neu) =>
      _draftLocked(() async {
        final l = await draft();
        final i = l.indexOf(old);
        if (i < 0) {
          l.add(neu);
        } else {
          l[i] = neu;
        }
        final p = await _p;
        await p.setStringList('draft', l);
        if (await noTag(old)) await setNoTag(neu, true);
        if (await asIs(old)) await setAsIs(neu, true);
        await carryTagWas(old, neu);
        if (await enhanced(old)) await setEnhanced(neu, true);
        final profile = await qualityProfile(old);
        if (profile != null) await setQualityProfile(neu, profile);
        final sent = p.getStringList('rcSentImgs');
        if (sent != null && sent.contains(old)) {
          await p.setStringList('rcSentImgs', [for (final x in sent) x == old ? neu : x]);
        }
        if ((p.getStringList('pdfImgs') ?? []).contains(old)) await clearPdf();
        await archivePath(old); // القديمة في «ملفاتي»، المسح يدوي بس
      });

  // --- ملف الـ PDF (يفضل 24 ساعة) ---
  static Future<({File file, DateTime time})?> pdf() async {
    final p = await _p;
    final path = p.getString('pdfPath');
    final t = p.getInt('pdfTime');
    if (path == null || t == null) return null;
    final time = DateTime.fromMillisecondsSinceEpoch(t);
    // الـ PDF بيفضل لحد ما الموظف يمسحه بإيده (مفيش مسح بالوقت)
    if (!File(path).existsSync()) {
      await clearPdf();
      return null;
    }
    return (file: File(path), time: time);
  }

  static Future<void> setPdf(File f, List<String> imgs, [String? who]) async {
    final p = await _p;
    final old = p.getString('pdfPath');
    if (old != null && old != f.path) await _archiveSentPdf(p, old); // cam: أي PDF بيتبدّل بيتحفظ
    await p.setString('pdfPath', f.path);
    await p.setInt('pdfTime', DateTime.now().millisecondsSinceEpoch);
    await p.setStringList('pdfImgs', imgs);
    if (who != null) {
      await p.setString('pdfWho', who);
    } else {
      await p.remove('pdfWho');
    }
  }

  /// تغيير الحساب: لو PDF الإيصالات اتعمل النهارده ولسه ماتبعتش، وبيانات الحساب اتغيّرت
  /// (الاسم/الوحدة/المبنى) ← يتعمل تاني بالبيانات الجديدة على الورقة. القديم (الغلط) بيتمسح.
  /// اللي اتبعت أو من يوم تاني بيفضل زي ما هو.
  static bool _pdfRefreshing = false;
  static Future<bool> refreshPdfForAccount(Session s) async {
    if (_pdfRefreshing) return false;
    _pdfRefreshing = true;
    try {
      final p = await _p;
      final path = p.getString('pdfPath');
      final t = p.getInt('pdfTime');
      if (path == null || t == null || !File(path).existsSync()) return false;
      if (p.getInt('rcSentAt') != null) return false; // اتبعت
      final made = DateTime.fromMillisecondsSinceEpoch(t);
      final n = DateTime.now();
      if (made.year != n.year || made.month != n.month || made.day != n.day) return false;
      final who = p.getString('pdfWho');
      if (who == null) {
        // PDF من النسخة القديمة: نعتبره بالحساب الحالي
        await p.setString('pdfWho', s.who);
        return false;
      }
      if (who == s.who) return false;
      final imgs = (p.getStringList('pdfImgs') ?? []).where((e) => File(e).existsSync()).toList();
      if (imgs.isEmpty) return false;
      final f = await buildReceiptsPdf(s, imgs);
      await p.remove('pdfPath'); // الغلط مبيتحفظش في «ملفاتي»
      await setPdf(f, imgs, s.who);
      if (path != f.path) await del(path);
      AppLog.i('pdf rebuilt after account change');
      return true;
    } catch (e, st) {
      AppLog.e('refreshPdfForAccount', e, st);
      return false;
    } finally {
      _pdfRefreshing = false;
    }
  }

  static Future<void> clearPdf() async {
    final p = await _p;
    final old = p.getString('pdfPath');
    if (old != null) await _archiveSentPdf(p, old); // cam: أي PDF بيتنضّف بيتحفظ في الأرشيف
    await p.remove('pdfPath');
    await p.remove('pdfTime');
    await p.remove('pdfImgs');
    await p.remove('pdfWho');
  }

  /// بعد إرسال الإيصالات: الصور والـ PDF بيفضلوا ١٢ ساعة (قابلين للتعديل وإعادة الإرسال).
  static Future<void> afterPdfSent() async {
    final p = await _p;
    final used = (p.getStringList('pdfImgs') ?? []).where((e) => File(e).existsSync()).toList();
    if (used.isNotEmpty) {
      await p.setInt('rcSentAt', DateTime.now().millisecondsSinceEpoch);
      await p.setStringList('rcSentImgs', used);
    }
    await setFlag('receipts');
  }

  /// وقت إرسال الإيصالات (null لو مفيش إيصالات متبعتة محتفظ بيها).
  static Future<DateTime?> receiptsSentAt() async {
    final p = await _p;
    final t = p.getInt('rcSentAt');
    if (t == null) return null;
    final sent = (p.getStringList('rcSentImgs') ?? []).where((e) => File(e).existsSync());
    if (sent.isEmpty) {
      await p.remove('rcSentAt');
      await p.remove('rcSentImgs');
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(t);
  }

  /// بيمسح الإيصالات اللي اتبعتت بس (الصور اللي لسه متبعتتش بتفضل) مع الـ PDF بتاعها.
  static Future<void> discardSentReceipts() async {
    final p = await _p;
    final sent = p.getStringList('rcSentImgs') ?? [];
    final left = await draft();
    final arch = p.getStringList('archive') ?? [];
    for (final u in sent) {
      // cam: «ابدأ جديد» مبيمسحش المتبعت، بينقله للأرشيف (المسح يدوي بس)
      if (File(u).existsSync() && !arch.contains(u)) arch.add(u);
      left.remove(u);
    }
    await p.setStringList('archive', arch);
    await p.setStringList('draft', left);
    await clearPdf(); // قبل ما نمسح علامة الإرسال، عشان الـPDF المتبعت يتحفظ
    await p.remove('rcSentAt');
    await p.remove('rcSentImgs');
  }

  /// كان بيمسح الباتش والإيصالات بعد ١٢ ساعة من الإرسال. دلوقتي كل حاجة بتفضل في "ملفاتي"
  /// لحد ما الموظف يمسحها بإيده، فالدالة مبقتش بتمسح حاجة.
  static Future<void> expireSent() async {}

  // --- علامة ✓ (بتتصفّر كل يوم جديد) ---
  static Future<bool> flag(String k) async {
    final p = await _p;
    if (p.getString('flagDay') != _dayKey()) {
      await p.setString('flagDay', _dayKey());
      await p.setBool('f_batch', false);
      await p.setBool('f_receipts', false);
    }
    return p.getBool('f_$k') ?? false;
  }

  static Future<void> setFlag(String k) async {
    await flag(k);
    await (await _p).setBool('f_$k', true);
  }

  // --- سجل الإرسال (بيفضل ٣٠ يوم، ومبيتمسحش مع تنظيف الصور) ---
  static const logKeep = Duration(days: 30);
  static const _logMax = 300;

  static Future<List<SendLogEntry>> readLog() async {
    final raw = (await _p).getString('sendLog');
    if (raw == null) return [];
    try {
      final l = <SendLogEntry>[];
      for (final e in jsonDecode(raw) as List) {
        try {
          l.add(SendLogEntry.fromJson(Map<String, dynamic>.from(e as Map)));
        } catch (_) {}
      }
      final cut = DateTime.now().subtract(logKeep);
      l.removeWhere((e) => e.time.isBefore(cut));
      l.sort((a, b) => b.time.compareTo(a.time));
      return l;
    } catch (e, st) {
      AppLog.e('readLog', e, st);
      return [];
    }
  }

  /// [kind]: batch | receipts. بيتسجل بعد ما الإرسال يتأكد بس.
  static Future<void> addLog(Session s, String kind, String detail) async {
    try {
      final l = await readLog();
      l.insert(
          0,
          SendLogEntry(
              time: DateTime.now(),
              kind: kind,
              name: s.name,
              unit: s.unit.name,
              building: s.building,
              detail: detail));
      if (l.length > _logMax) l.removeRange(_logMax, l.length);
      await (await _p).setString('sendLog', jsonEncode([for (final e in l) e.toJson()]));
    } catch (e, st) {
      AppLog.e('addLog', e, st);
    }
  }

  static Future<void> clearLog() async => (await _p).remove('sendLog');

  /// قبل مسح الباتش/الإيصالات الحالية بالإيد: الصور المعلّم عليها "احتفظ بيها" تروح للأرشيف بدل المسح.
  static Future<void> keptToArchive(bool batch) async {
    final p = await _p;
    final arch = p.getStringList('archive') ?? [];
    final moved = <String>[];
    if (batch) {
      final bi = p.getString('batchImg');
      if (bi != null && await isKept(bi)) moved.add(bi);
    } else {
      for (final x in await draft()) {
        if (await isKept(x)) moved.add(x);
      }
    }
    if (moved.isEmpty) return;
    final sink = Zone.current[#a2rTrash];
    for (final f in moved) {
      if (!arch.contains(f)) arch.add(f);
      await setKept(f, false);
      if (sink is TrashSink) sink.archived.add(f);
    }
    await p.setStringList('archive', arch);
    if (batch) {
      await p.remove('batchImg');
    } else {
      for (final k in ['draft', 'pdfImgs', 'rcSentImgs']) {
        final l = p.getStringList(k);
        if (l != null) await p.setStringList(k, l.where((e) => !moved.contains(e)).toList());
      }
    }
  }

  // --- ملفاتي: الباتشات والإيصالات القديمة (بتفضل لحد ما الموظف يمسحها بإيده) ---
  static String _savedKey(bool batch) => batch ? 'savedBatches' : 'savedReceipts';

  static Map<String, Object?> _readCur(SharedPreferences p, bool batch) {
    final m = <String, Object?>{};
    for (final k in SavedSlots.keysOf(batch)) {
      final Object? v = SavedSlots.listKeys.contains(k)
          ? p.getStringList(k)
          : (SavedSlots.intKeys.contains(k) ? p.getInt(k) : p.getString(k));
      if (v != null) m[k] = v;
    }
    return m;
  }

  static Future<void> _writeCur(SharedPreferences p, Map<String, Object?> m, bool batch) async {
    for (final k in SavedSlots.keysOf(batch)) {
      final v = m[k];
      if (v == null) {
        if (k == 'draft') {
          await p.setStringList(k, []);
        } else {
          await p.remove(k);
        }
      } else if (SavedSlots.listKeys.contains(k)) {
        await p.setStringList(k, SavedSlots.strList(v));
      } else if (v is int) {
        await p.setInt(k, v);
      } else {
        await p.setString(k, v.toString());
      }
    }
  }

  static Future<void> _writeSaved(
      SharedPreferences p, bool batch, List<Map<String, Object?>> l) async {
    final k = _savedKey(batch);
    if (l.isEmpty) {
      await p.remove(k);
      await p.remove('$k.bak');
    } else {
      final enc = SavedSlots.encode(l);
      await p.setString(k, enc);
      await p.setString('$k.bak', enc); // آخر نسخة سليمة، لو الأصلية باظت
    }
  }

  /// قراية قايمة «ملفاتي» بأمان: لو باظت بنرجع لآخر نسخة سليمة (.bak). ولو الاتنين بايظين
  /// النص البايظ بيتحفظ في .bad (مبيتكتبش فوقه) والتنظيف الجاي مبيمسحش ولا ملف (بيحطها في ملفاتي).
  static Future<List<Map<String, Object?>>> _loadSaved(SharedPreferences p, bool batch) async {
    final k = _savedKey(batch);
    final raw = p.getString(k);
    final l = SavedSlots.tryDecode(raw);
    if (l != null) return l;
    AppLog.i('saved $k unreadable (${raw?.length ?? 0} chars)');
    if (p.getString('$k.bad') == null && raw != null) await p.setString('$k.bad', raw);
    final bakRaw = p.getString('$k.bak');
    final bak = SavedSlots.tryDecode(bakRaw);
    if (bak != null && bakRaw != null && bakRaw.isNotEmpty) {
      await p.setString(k, bakRaw);
      return bak;
    }
    await p.setBool('savedRescue', true);
    await p.remove(k);
    return [];
  }

  /// الباتشات/الإيصالات المحفوظة في "ملفاتي"، الأحدث الأول.
  static Future<List<Map<String, Object?>>> saved(bool batch) async {
    final p = await _p;
    final raw = await _loadSaved(p, batch);
    final l = SavedSlots.prune(raw, batch, (f) => File(f).existsSync());
    if (jsonEncode(l) != jsonEncode(raw)) await _writeSaved(p, batch, l);
    return l;
  }

  /// رجوع باتش/إيصالات من السلة: بترجع في «ملفاتي» مكانها حسب وقت حفظها.
  static Future<void> restoreSlot(bool batch, Map<String, Object?> slot) async {
    final p = await _p;
    final l = await saved(batch);
    final s = SavedSlots.tryDecode(jsonEncode([slot]));
    if (s == null || s.isEmpty) return;
    final it = s.first;
    it['savedAt'] ??= DateTime.now().millisecondsSinceEpoch;
    l.add(it);
    l.sort((a, b) => ((b['savedAt'] as int?) ?? 0).compareTo((a['savedAt'] as int?) ?? 0));
    final pr = SavedSlots.prune(l, batch, (f) => File(f).existsSync());
    await _writeSaved(p, batch, pr);
  }

  /// قبل ما نفتح باتش/إيصالات جديدة: اللي شغالين عليه يتحفظ في "ملفاتي" (اتبعت أو لأ).
  static Future<void> stashCurrent(bool batch) async {
    final p = await _p;
    final st = SavedSlots.stash(
        _readCur(p, batch), await saved(batch), batch, DateTime.now().millisecondsSinceEpoch);
    await _applySlotOp(p, batch, st.saved, st.cur);
  }

  /// النقل بين الشاشة و«ملفاتي» خطوة واحدة: الحالة الجديدة كلها بتتكتب الأول في مفتاح واحد
  /// (slotOp)، وبعدين بتتطبق، وبعدين المفتاح بيتشال. لو التطبيق اتقفل في النص، أول ما يفتح
  /// بيكمّل نفس النقلة (recoverSlotOp) فمفيش حاجة بتضيع ولا بتتكرر.
  static Future<void> _applySlotOp(SharedPreferences p, bool batch,
      List<Map<String, Object?>> saved, Map<String, Object?> cur) async {
    await p.setString('slotOp', jsonEncode({'b': batch, 's': saved, 'c': cur}));
    await _writeSaved(p, batch, saved);
    await _writeCur(p, cur, batch);
    await p.remove('slotOp');
  }

  static Future<void> recoverSlotOp() async {
    final p = await _p;
    final raw = p.getString('slotOp');
    if (raw == null) return;
    try {
      final j = jsonDecode(raw);
      if (j is Map && j['b'] is bool) {
        final batch = j['b'] as bool;
        final saved = SavedSlots.tryDecode(jsonEncode(j['s'] ?? []));
        final cur = SavedSlots.tryDecode(jsonEncode([j['c'] ?? {}]));
        if (saved != null && cur != null && cur.isNotEmpty) {
          AppLog.i('slotOp: finishing interrupted move');
          await _writeSaved(p, batch, saved);
          await _writeCur(p, cur.first, batch);
        }
      }
    } catch (e, st) {
      AppLog.e('slotOp', e, st);
    }
    await p.remove('slotOp');
  }

  /// فتح واحد من "ملفاتي" للتعديل (اللي كان مفتوح بيتحفظ مكانه).
  static Future<void> reopenSaved(bool batch, int i) async {
    final p = await _p;
    final st = SavedSlots.reopen(_readCur(p, batch), await saved(batch), i, batch,
        DateTime.now().millisecondsSinceEpoch);
    await _applySlotOp(p, batch, st.saved, st.cur);
  }

  /// مسح واحد من "ملفاتي" بإيد الموظف. الصور المعلّم عليها "احتفظ بيها" بتروح للأرشيف بدل المسح.
  static Future<void> deleteSaved(bool batch, int i) async {
    final l0 = await saved(batch);
    if (i < 0 || i >= l0.length) return;
    final it = l0[i];
    await Trash.run(batch ? 'batch' : 'receipts', Trash.titleOf(it, batch), it,
        () => _deleteSavedRaw(batch, i));
  }

  static Future<void> _deleteSavedRaw(bool batch, int i) async {
    final p = await _p;
    final l = await saved(batch);
    if (i < 0 || i >= l.length) return;
    final item = l.removeAt(i);
    await _writeSaved(p, batch, l);
    final inUse = <String>{
      ...await draft(),
      ...await pdfImgs(),
      ...(p.getStringList('rcSentImgs') ?? []),
      if (p.getString('batchImg') != null) p.getString('batchImg')!,
      ...(p.getStringList('batchParts') ?? const <String>[]),
      if (p.getString('systemImg') != null) p.getString('systemImg')!,
      if (p.getString('pdfPath') != null) p.getString('pdfPath')!,
      for (final s in [...l, ...await saved(!batch)]) ...SavedSlots.files(s),
    };
    final arch = p.getStringList('archive') ?? [];
    var archChanged = false;
    for (final f in SavedSlots.files(item)) {
      if (inUse.contains(f) || arch.contains(f)) continue;
      if (f != item['pdfPath'] && f != item['systemImg'] && await isKept(f)) {
        arch.add(f);
        archChanged = true;
        await setKept(f, false);
        final sink = Zone.current[#a2rTrash];
        if (sink is TrashSink) sink.archived.add(f);
      } else {
        await del(f);
      }
    }
    if (archChanged) await p.setStringList('archive', arch);
  }

  /// مسح أي ملفات مؤقتة مش تابعة لمسودة أو PDF شغّال. مبتشتغلش لو فيه عملية شغالة.
  static Future<void> cleanup() async {
    if (working > 0) return;
    await recoverSlotOp();
    try {
      await Trash.purge();
    } catch (e, st) {
      AppLog.e('trash.purge', e, st);
    }
    final p0 = await _p;
    // قوايم «ملفاتي» بتتقري الأول (لو باظت ومفيش نسخة سليمة بيتعلّم savedRescue)
    await saved(true);
    await saved(false);
    final scanRaw = p0.getString(ScanDocs.key);
    final scanBad = scanRaw != null && scanRaw.isNotEmpty && ScanDocs.decodeList(scanRaw).isEmpty &&
        !RegExp(r'^\s*\[\s*\]\s*$').hasMatch(scanRaw);
    final rescue = (p0.getBool('savedRescue') ?? false) || scanBad;
    final keep = <String>{...await draft(), ...await pdfImgs(), ...await archive()};
    final bi = await batchImg();
    if (bi != null) keep.add(bi);
    keep.addAll(await batchParts()); // صور الباتشات لوحدها (الصورة المجمّعة متكوّنة منها)
    // cam: صفحات السكانر وصورة السيستم متتمسحش في التنضيف التلقائي
    final pp = await _p;
    keep.addAll(pp.getStringList('scanPages') ?? []);
    keep.addAll(await ScanDocs.files()); // مستندات السكانر (مسح يدوي بس)
    final sysI = pp.getString('systemImg');
    if (sysI != null) keep.add(sysI);
    final pdfPath = (await pdf())?.file.path;
    if (pdfPath != null) keep.add(pdfPath);
    keep.addAll((await _p).getStringList('rcSentImgs') ?? []);
    for (final b in [true, false]) {
      for (final s in await saved(b)) {
        keep.addAll(SavedSlots.files(s));
      }
    }
    keep.addAll(keep.map(baseOf).toList());
    final orphans = <String>[];
    await for (final e in (await dir()).list()) {
      if (working > 0) return;
      if (e is File && !keep.contains(e.path)) {
        try {
          if (DateTime.now().difference(e.lastModifiedSync()) < const Duration(minutes: 2)) {
            continue;
          }
        } catch (_) {
          continue;
        }
        orphans.add(e.path);
      }
    }
    if (rescue) {
      // القايمة اتبوظت: مفيش ولا ملف يتمسح. الصور والـ PDF يتحطوا في «ملفاتي» كملفات لوحدهم.
      final arch = p0.getStringList('archive') ?? [];
      var n = 0;
      for (final f in orphans) {
        final low = f.toLowerCase();
        if (low.endsWith('_base.jpg')) continue;
        if (!(low.endsWith('.jpg') || low.endsWith('.jpeg') || low.endsWith('.png') || low.endsWith('.pdf'))) continue;
        if (!arch.contains(f)) {
          arch.add(f);
          n++;
        }
      }
      await p0.setStringList('archive', arch);
      await p0.remove('savedRescue');
      if (n > 0) await p0.setInt('savedRescueCount', n);
      AppLog.i('cleanup: rescue mode, $n files kept in archive, nothing deleted');
      return;
    }
    if (orphans.isEmpty || working > 0) return;
    // الملفات اللي ملهاش صاحب بتروح السلة (٧ أيام) بدل المسح على طول
    await Trash.run('auto', 'ملفات اتنضّفت تلقائي', null, () async {
      for (final f in orphans) {
        await del(f);
      }
    });
  }
}

// =====================================================================
//  سلة المحذوفات: أي مسح بإيد الموظف من «ملفاتي» بيروح هنا ٧ أيام وبعدين بيتمسح نهائي.
// =====================================================================

/// بيستلم الملفات اللي Store.del بيمسحها جوه Trash.run (بدل المسح النهائي).
class TrashSink {
  final String id;
  final Directory dir;
  final files = <Map<String, String>>[]; // {o: المسار الأصلي, t: مكانه في السلة}
  final archived = <String>[]; // صور «احتفظ بيها» اللي المسح ودّاها الأرشيف
  final wasKept = <String>[];
  final wasArch = <String>[];
  Future<void> Function()? onChange;
  TrashSink(this.id, this.dir);

  Future<void> take(String path) async {
    for (final src in <String>{path, Store.baseOf(path)}) {
      final f = File(src);
      if (!await f.exists()) continue;
      if (!await dir.exists()) await dir.create(recursive: true);
      final t = '${dir.path}/${files.length}_${src.split('/').last}';
      await Trash.moveFile(src, t);
      files.add({'o': src, 't': t});
    }
    final p = await SharedPreferences.getInstance();
    final kept = p.getStringList('kept');
    if (kept != null && kept.remove(path)) {
      await p.setStringList('kept', kept);
      wasKept.add(path);
    }
    final arch = p.getStringList('archive');
    if (arch != null && arch.remove(path)) {
      await p.setStringList('archive', arch);
      wasArch.add(path);
    }
    await onChange?.call();
  }
}

class Trash {
  static const life = Duration(days: 7);
  static const autoCapBytes = 300 * 1024 * 1024; // التنضيف التلقائي مياخدش أكتر من كده في السلة
  static const key = 'trash';
  static const _perPathKeys = ['pos:', 'edit:', 'notag:', 'asis:', 'tagwas:', 'enh:', 'ocr:', 'quality:', 'pendingEdit:'];

  static Future<Directory> root() async => Directory('${(await Store.dir()).path}/.trash');

  /// نقل ملف: rename (لحظي) ولو مانفعش نسخ + تأكيد الحجم + مسح الأصل.
  static Future<void> moveFile(String a, String b) async {
    try {
      await File(a).rename(b);
      return;
    } catch (_) {}
    final src = File(a);
    final c = await src.copy(b);
    if (await c.length() != await src.length()) {
      await c.delete();
      throw Exception('نسخ الملف ماكملش');
    }
    await src.delete();
  }

  static List<Map<String, Object?>>? _decode(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final j = jsonDecode(raw);
      if (j is! List) return null;
      return [for (final e in j) if (e is Map) e.map((k, v) => MapEntry(k.toString(), v as Object?))];
    } catch (_) {
      return null;
    }
  }

  static List<Map<String, String>> filesOf(Map<String, Object?> e) => [
        if (e['files'] is List)
          for (final f in e['files'] as List)
            if (f is Map && f['o'] is String && f['t'] is String)
              {'o': f['o'] as String, 't': f['t'] as String},
      ];

  static List<String> strs(Object? v) => SavedSlots.strList(v);

  /// الأحدث الأول.
  static Future<List<Map<String, Object?>>> list() async {
    final l = _decode((await SharedPreferences.getInstance()).getString(key)) ?? [];
    l.sort((a, b) => ((b['at'] as num?) ?? 0).compareTo((a['at'] as num?) ?? 0));
    return l;
  }

  static Future<void> _save(SharedPreferences p, List<Map<String, Object?>> l) async {
    if (l.isEmpty) {
      await p.remove(key);
    } else {
      await p.setString(key, jsonEncode(l));
    }
  }

  static Future<int> count() async => (await list()).length;

  static String titleOf(Map<String, Object?> s, bool batch) {
    if (batch) {
      final n = strs(s['batchParts']).length;
      return n > 1 ? 'باتش ($n باتشات)' : 'باتش';
    }
    final n = strs(s['draft']).length;
    return n > 0 ? 'إيصالات الدفع ($n صورة)' : 'إيصالات الدفع';
  }

  static String fileTitle(String path) =>
      path.toLowerCase().endsWith('.pdf') ? 'ملف PDF محفوظ' : 'صورة محفوظة';

  /// بيشغّل [body] (مسح بإيد الموظف) والملفات اللي بتتمسح جواه بتروح السلة.
  /// بيرجّع رقم المدخل في السلة (عشان «رجّع» في الرسالة)، أو null لو مفيش حاجة اتمسحت.
  static Future<String?> run(String kind, String title, Map<String, Object?>? slot,
      Future<void> Function() body) async {
    final p = await SharedPreferences.getInstance();
    final now = DateTime.now();
    var id = '${now.millisecondsSinceEpoch}_${math.Random().nextInt(1 << 30)}';
    final prior = <Map<String, String>>[];
    if (kind == 'auto') {
      // التنضيف التلقائي: مدخل واحد لكل يوم
      for (final e in _decode(p.getString(key)) ?? <Map<String, Object?>>[]) {
        final at = DateTime.fromMillisecondsSinceEpoch(((e['at'] as num?) ?? 0).toInt());
        if (e['kind'] == 'auto' && at.year == now.year && at.month == now.month && at.day == now.day) {
          id = e['id'].toString();
          prior.addAll(filesOf(e));
        }
      }
    }
    final sink = TrashSink(id, Directory('${(await root()).path}/$id'));
    sink.files.addAll(prior);
    Future<void> persist() async {
      final l = _decode(p.getString(key));
      if (l == null) return; // قايمة السلة بايظة: منكتبش فوقها (الملفات نفسها في فولدر السلة)
      l.removeWhere((e) => e['id'] == id);
      l.add({
        'id': id,
        'at': now.millisecondsSinceEpoch,
        'kind': kind,
        'title': title,
        'files': sink.files,
        'slot': ?slot,
        'archived': sink.archived,
        'wasKept': sink.wasKept,
        'wasArch': sink.wasArch,
      });
      await _save(p, l);
    }

    sink.onChange = persist;
    await runZoned(body, zoneValues: {#a2rTrash: sink});
    if (sink.files.isEmpty && sink.archived.isEmpty) return null;
    await persist();
    return id;
  }

  /// رجوع حاجة من السلة لمكانها (الباتش/الإيصالات بترجع في «ملفاتي»).
  static Future<bool> restore(String id) async {
    final p = await SharedPreferences.getInstance();
    final l = _decode(p.getString(key));
    if (l == null) return false;
    final i = l.indexWhere((e) => e['id'] == id);
    if (i < 0) return false;
    final e = l[i];
    final kind = e['kind']?.toString() ?? '';
    final back = <String>[];
    for (final f in filesOf(e)) {
      try {
        if (await File(f['t']!).exists()) {
          if (!await File(f['o']!).exists()) await moveFile(f['t']!, f['o']!);
        }
        if (await File(f['o']!).exists()) back.add(f['o']!);
      } catch (err, st) {
        AppLog.e('trash.restore', err, st);
      }
    }
    final kept = p.getStringList('kept') ?? [];
    for (final f in strs(e['wasKept'])) {
      if (!kept.contains(f)) kept.add(f);
    }
    await p.setStringList('kept', kept);
    final arch = p.getStringList('archive') ?? [];
    for (final f in strs(e['wasArch'])) {
      if (!arch.contains(f) && back.contains(f)) arch.add(f);
    }
    final slot = e['slot'];
    if (slot is Map && (kind == 'batch' || kind == 'receipts')) {
      for (final f in strs(e['archived'])) {
        arch.remove(f);
        if (!kept.contains(f)) kept.add(f);
      }
      await p.setStringList('kept', kept);
      await Store.restoreSlot(kind == 'batch', Map<String, Object?>.from(slot));
    } else if (kind == 'file' || kind == 'auto') {
      for (final f in back) {
        final low = f.toLowerCase();
        if (low.endsWith('_base.jpg')) continue;
        if (!arch.contains(f)) arch.add(f);
      }
    }
    await p.setStringList('archive', arch);
    l.removeAt(i);
    await _save(p, l);
    await _rmDir(id);
    return true;
  }

  static Future<void> _rmDir(String id) async {
    try {
      final d = Directory('${(await root()).path}/$id');
      if (await d.exists()) await d.delete(recursive: true);
    } catch (e, st) {
      AppLog.e('trash.rm', e, st);
    }
  }

  static Future<void> _forget(SharedPreferences p, Map<String, Object?> e) async {
    for (final f in filesOf(e)) {
      try {
        final t = File(f['t']!);
        if (await t.exists()) await t.delete();
      } catch (_) {}
      if (await File(f['o']!).exists()) continue; // اسم اتاخد تاني: إعداداته مش بتاعة الملف ده
      for (final k in _perPathKeys) {
        await p.remove('$k${f['o']}');
      }
    }
    await _rmDir(e['id'].toString());
  }

  /// مسح نهائي لحاجة واحدة من السلة (بإيد الموظف).
  static Future<void> deleteForever(String id) async {
    final p = await SharedPreferences.getInstance();
    final l = _decode(p.getString(key));
    if (l == null) return;
    final i = l.indexWhere((e) => e['id'] == id);
    if (i < 0) return;
    await _forget(p, l.removeAt(i));
    await _save(p, l);
  }

  static Future<void> emptyAll() async {
    final p = await SharedPreferences.getInstance();
    final l = _decode(p.getString(key));
    if (l == null) return;
    for (final e in l) {
      await _forget(p, e);
    }
    await _save(p, []);
  }

  /// بيشتغل مع التنضيف أول ما التطبيق يفتح: اللي عدّى عليه ٧ أيام بيتمسح نهائي.
  static Future<void> purge({DateTime? now}) async {
    final p = await SharedPreferences.getInstance();
    final l = _decode(p.getString(key));
    if (l == null) {
      AppLog.i('trash list unreadable — nothing purged');
      return;
    }
    final t = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final cut = t - life.inMilliseconds;
    final keep = <Map<String, Object?>>[];
    for (final e in l) {
      if (((e['at'] as num?) ?? 0) < cut) {
        await _forget(p, e);
      } else {
        keep.add(e);
      }
    }
    // التنضيف التلقائي ميزوّدش عن autoCapBytes (الأقدم يتمسح الأول)
    keep.sort((a, b) => ((b['at'] as num?) ?? 0).compareTo((a['at'] as num?) ?? 0));
    var autoBytes = 0;
    final out = <Map<String, Object?>>[];
    for (final e in keep) {
      if (e['kind'] == 'auto') {
        var sz = 0;
        for (final f in filesOf(e)) {
          try {
            sz += await File(f['t']!).length();
          } catch (_) {}
        }
        if (autoBytes + sz > autoCapBytes && autoBytes > 0) {
          await _forget(p, e);
          continue;
        }
        autoBytes += sz;
      }
      out.add(e);
    }
    await _save(p, out);
    // فولدرات في السلة ملهاش مدخل (التطبيق اتقفل وسط مسح) بتتمسح بعد نفس المدة
    try {
      final r = await root();
      if (await r.exists()) {
        final ids = {for (final e in out) e['id'].toString()};
        await for (final d in r.list()) {
          if (d is! Directory) continue;
          final id = d.path.split('/').last;
          if (ids.contains(id)) continue;
          final ms = int.tryParse(id.split('_').first) ?? 0;
          if (ms < cut) await d.delete(recursive: true);
        }
      }
    } catch (e, st) {
      AppLog.e('trash.orphans', e, st);
    }
  }
}

/// رسالة «اتنقل لسلة المحذوفات» وفيها «رجّع».
void trashSnack(BuildContext context, String? id, VoidCallback after) {
  if (id == null) return;
  final m = ScaffoldMessenger.of(context);
  m.hideCurrentSnackBar();
  m.showSnackBar(SnackBar(
    content: const Text('اتنقل لسلة المحذوفات (بيتمسح نهائي بعد ٧ أيام)', textDirection: TextDirection.rtl),
    duration: const Duration(seconds: 6),
    persist: false, // يختفي لوحده بعد مدته، ميفضلش ثابت
    action: SnackBarAction(
        label: 'رجّع',
        onPressed: () async {
          await Trash.restore(id);
          after();
        }),
  ));
}

class TrashScreen extends StatefulWidget {
  const TrashScreen({super.key});
  @override
  State<TrashScreen> createState() => _TrashScreenState();
}

class _TrashScreenState extends State<TrashScreen> {
  List<Map<String, Object?>> items = [];
  bool loading = true;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final l = await Trash.list();
    if (!mounted) return;
    setState(() {
      items = l;
      loading = false;
    });
  }

  String _left(Map<String, Object?> e) {
    final at = DateTime.fromMillisecondsSinceEpoch(((e['at'] as num?) ?? 0).toInt());
    final d = Trash.life.inDays - DateTime.now().difference(at).inDays;
    String two(int v) => v.toString().padLeft(2, '0');
    final when = '${at.day}/${at.month} ${two(at.hour)}:${two(at.minute)}';
    return 'اتمسح $when • ${d <= 1 ? 'هيتمسح نهائي النهارده أو بكرة' : 'هيتمسح نهائي بعد $d أيام'}';
  }

  String? _thumb(Map<String, Object?> e) {
    for (final f in Trash.filesOf(e)) {
      final t = f['t']!.toLowerCase();
      if ((t.endsWith('.jpg') || t.endsWith('.jpeg') || t.endsWith('.png')) && !t.endsWith('_base.jpg')) {
        if (File(f['t']!).existsSync()) return f['t'];
      }
    }
    return null;
  }

  Future<void> _do(Future<void> Function() f) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await f();
    } finally {
      if (mounted) setState(() => busy = false);
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('سلة المحذوفات'),
          actions: [
            if (items.isNotEmpty)
              TextButton(
                onPressed: busy
                    ? null
                    : () async {
                        if (!await askYesNo(context, 'تفضية السلة؟',
                            'كل اللي في السلة هيتمسح نهائي ومش هيرجع.',
                            yes: 'امسح الكل', no: 'إلغاء')) {
                          return;
                        }
                        await _do(Trash.emptyAll);
                      },
                child: const Text('فضّي السلة'),
              ),
          ],
        ),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : items.isEmpty
                ? const Center(child: Text('السلة فاضية'))
                : ListView(
                    padding: const EdgeInsets.all(12),
                    children: [
                      const Padding(
                        padding: EdgeInsets.only(bottom: 8),
                        child: Text('اللي بتمسحه من «ملفاتي» بيفضل هنا ٧ أيام وتقدر ترجّعه، وبعدين بيتمسح نهائي.',
                            style: TextStyle(fontSize: 12, color: Colors.grey)),
                      ),
                      for (final e in items)
                        Card(
                          key: ValueKey('trash:${e['id']}'),
                          shape: kCardShape,
                          child: ListTile(
                            leading: Builder(builder: (_) {
                              final th = _thumb(e);
                              if (th == null) {
                                return Icon(
                                    e['kind'] == 'auto' ? Icons.cleaning_services_rounded : Icons.insert_drive_file_rounded,
                                    size: 36);
                              }
                              return ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.file(File(th), width: 48, height: 48, fit: BoxFit.cover, cacheWidth: 150),
                              );
                            }),
                            title: Text(e['title']?.toString() ?? ''),
                            subtitle: Text(_left(e)),
                            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                              IconButton(
                                  tooltip: 'رجّع',
                                  icon: const Icon(Icons.restore_rounded),
                                  onPressed: busy
                                      ? null
                                      : () => _do(() async {
                                            final ok = await Trash.restore(e['id'].toString());
                                            if (!context.mounted) return;
                                            snack(context, ok ? 'رجع مكانه في «ملفاتي»' : 'مقدرتش أرجّعه');
                                          })),
                              IconButton(
                                  tooltip: 'امسح نهائي',
                                  icon: const Icon(Icons.delete_forever_rounded, color: Colors.red),
                                  onPressed: busy
                                      ? null
                                      : () async {
                                          if (!await askYesNo(context, 'مسح نهائي؟', 'مش هيرجع تاني.',
                                              yes: 'امسح', no: 'إلغاء')) {
                                            return;
                                          }
                                          await _do(() => Trash.deleteForever(e['id'].toString()));
                                        }),
                            ]),
                          ),
                        ),
                    ],
                  ),
      ),
    );
  }
}

// =====================================================================
//  الكاميرا والمشاركة
// =====================================================================

Future<bool> askYesNo(BuildContext context, String title, String body,
    {String yes = 'تمام', String no = 'لا'}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (c) => Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(no)),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(yes)),
        ],
      ),
    ),
  );
  return r ?? false;
}


// >>> FILESEARCH — بحث «ملفاتي» بالاسم والتاريخ (دوال صافية عشان تتجرّب لوحدها)
/// تطبيع بحث الملفات: همزات/تاء مربوطة/ألف مقصورة واحد، والأرقام العربية
/// (٠١٢٣) والفارسية (۰۱۲۳) بتتحول لأرقام عادية، والإنجليزي صغير.
String fileSearchNorm(String s) {
  var out = s
      .toLowerCase()
      .replaceAll(RegExp('[أإآ]'), 'ا')
      .replaceAll('ة', 'ه')
      .replaceAll('ى', 'ي')
      .replaceAll('ؤ', 'و')
      .replaceAll('ئ', 'ي');
  const ar = '٠١٢٣٤٥٦٧٨٩';
  const fa = '۰۱۲۳۴۵۶۷۸۹';
  for (var i = 0; i < 10; i++) {
    out = out.replaceAll(ar[i], '$i').replaceAll(fa[i], '$i');
  }
  return out.replaceAll(RegExp(r'\s+'), ' ').trim();
}

const _kMonthNames = <String>[
  'يناير', 'فبراير', 'مارس', 'أبريل', 'مايو', 'يونيو',
  'يوليو', 'أغسطس', 'سبتمبر', 'أكتوبر', 'نوفمبر', 'ديسمبر',
];

/// كل صيغ التاريخ اللي ممكن الموظف يكتبها: 2026-12-19 / 19/12/2026 /
/// 19/12 / 19-12 / «19 ديسمبر» / النهارده / امبارح.
String fileSearchDateText(DateTime t, {DateTime? now}) {
  String two(int v) => v.toString().padLeft(2, '0');
  final d = two(t.day), m = two(t.month), y = '${t.year}';
  final n = now ?? DateTime.now();
  final today = DateTime(n.year, n.month, n.day);
  final day = DateTime(t.year, t.month, t.day);
  final diff = today.difference(day).inDays;
  final rel = diff == 0 ? 'النهارده اليوم' : (diff == 1 ? 'امبارح' : '');
  return '$y-$m-$d $d/$m/$y $d/$m $d-$m-$y $d-$m ${t.day} ${_kMonthNames[t.month - 1]} ${_kMonthNames[t.month - 1]} $y $rel';
}

/// ملف يطابق البحث؟ الاسم + أي تاريخ من تواريخه، وكل كلمة في البحث لازم
/// تكون موجودة. [day] = يوم معين مختار من التقويم (لازم تاريخ يقع فيه).
bool fileSearchMatch(String name, List<DateTime> dates, String query, DateTime? day) {
  if (day != null &&
      !dates.any((t) => t.year == day.year && t.month == day.month && t.day == day.day)) {
    return false;
  }
  final words = fileSearchNorm(query).split(' ').where((w) => w.isNotEmpty);
  if (words.isEmpty) return true;
  final hay =
      fileSearchNorm('$name ${dates.map((t) => fileSearchDateText(t)).join(' ')}');
  return words.every(hay.contains);
}
// <<< FILESEARCH

// >>> DUPIMG — كشف الصورة المكررة بمحتواها قبل الحفظ (دوال صافية للتجربة)
// الكشف على محتوى الصورة نفسه، مش اسم الملف ولا نسخة طبق الأصل بس:
// نفس الورقة لو اتصورت مرتين (إضاءة/مكان/حجم مختلفين شوية، أو اتفلترت
// أو اتقصت) بتتقارن بصمتها البصرية: شبكة سطوع ١٢×١٢ للصورة كلها،
// وشبكة تانية لمحتوى الورقة بس بعد قص الفراغ اللي حواليه وتطبيع الإضاءة.
const kDupGrid = 12; // شبكة الصورة كلها
const kDupContentGrid = 16; // شبكة محتوى الورقة (أدق، عشان إيصالات شبه بعض متتلخبطش)
const kDupWholeDistance = 0.14; // نفس الصورة/فلتر مختلف
const kDupContentDistance = 0.26; // نفس المحتوى متصور تاني

/// بصمة النسخة طبق الأصل (نفس البايتات بالظبط).
String dupExactHash(Uint8List b) {
  var h1 = 0x811c9dc5;
  var h2 = 0x01000193 ^ b.length;
  for (final x in b) {
    h1 = ((h1 ^ x) * 0x01000193) & 0xffffffff;
    h2 = ((h2 * 33) ^ x) & 0xffffffff;
  }
  return '${b.length}:$h1:$h2';
}

/// شبكة سطوع مطبّعة (متوسط صفر وانحراف واحد) من بكسلات RGBA مصغّرة.
/// [trimContent]: الشبكة على حدود المحتوى الغامق بس (الورقة) من غير
/// الفراغ اللي حواليها، فاختلاف مكان الورقة في الكادر ميبوّظش المقارنة.
/// بيرجّع الشبكة ونسبة الطول للعرض بتاعة المنطقة اللي اتاخدت منها.
/// شبكة فاضية = صورة سادة مفيهاش محتوى يتقارن (النسخة طبق الأصل بس).
({List<double> grid, double aspect}) dupGridFromRgba(Uint8List px, int w, int h,
    {bool trimContent = false, int gridN = kDupGrid}) {
  if (w <= 0 || h <= 0 || px.length < w * h * 4) {
    return (grid: const <double>[], aspect: 0);
  }
  final lum = List<double>.filled(w * h, 0);
  for (var i = 0; i < w * h; i++) {
    final j = i * 4;
    lum[i] = (px[j] * 54 + px[j + 1] * 183 + px[j + 2] * 19) / 256;
  }
  // تنعيم خفيف: نفس الورقة متصورة تاني بتتحرك سنة، والخطوط الرفيعة
  // من غير تنعيم بتقفز بين خلايا الشبكة وتبوّظ المقارنة.
  final blurR = (w ~/ 40).clamp(1, 5);
  for (var pass = 0; pass < 2; pass++) {
    // أفقي وبعدين رأسي (نفس النتيجة وأسرع بكتير من مربع كامل)
    var src = List<double>.of(lum);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        var s2 = 0.0, c2 = 0;
        for (var dx = -blurR; dx <= blurR; dx++) {
          final xx = x + dx;
          if (xx < 0 || xx >= w) continue;
          s2 += src[y * w + xx];
          c2++;
        }
        lum[y * w + x] = s2 / c2;
      }
    }
    src = List<double>.of(lum);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        var s2 = 0.0, c2 = 0;
        for (var dy = -blurR; dy <= blurR; dy++) {
          final yy = y + dy;
          if (yy < 0 || yy >= h) continue;
          s2 += src[yy * w + x];
          c2++;
        }
        lum[y * w + x] = s2 / c2;
      }
    }
  }
  var x0 = 0, y0 = 0, x1 = w, y1 = h;
  if (trimContent) {
    // حد أوتسو بين الحبر والورق من هيستوجرام السطوع
    final hist = List<int>.filled(256, 0);
    for (final v in lum) {
      hist[v.clamp(0, 255).toInt()]++;
    }
    var sumAll = 0.0;
    for (var i = 0; i < 256; i++) {
      sumAll += i * hist[i];
    }
    var sumB = 0.0, wB = 0, best = -1.0, thr = 170;
    for (var i = 0; i < 256; i++) {
      wB += hist[i];
      if (wB == 0) continue;
      final wF = w * h - wB;
      if (wF == 0) break;
      sumB += i * hist[i];
      final mB = sumB / wB, mF = (sumAll - sumB) / wF;
      final between = wB * wF * (mB - mF) * (mB - mF);
      if (between > best) {
        best = between;
        thr = i;
      }
    }
    final xs = <int>[], ys = <int>[];
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        if (lum[y * w + x] <= thr) {
          xs.add(x);
          ys.add(y);
        }
      }
    }
    final frac = xs.length / (w * h);
    if (frac > 0.003 && frac < 0.70) {
      xs.sort();
      ys.sort();
      // حدود قوية: بنشيل أبعد ٠٫٢٪ من النقط عشان نقطة شاذة متوسّعش الحدود
      int at(List<int> l, double q) =>
          l[(l.length * q).floor().clamp(0, l.length - 1)];
      final bx0 = at(xs, 0.002), bx1 = at(xs, 0.998) + 1;
      final by0 = at(ys, 0.002), by1 = at(ys, 0.998) + 1;
      if (bx1 - bx0 >= w * 0.2 && by1 - by0 >= h * 0.2) {
        x0 = bx0;
        x1 = bx1;
        y0 = by0;
        y1 = by1;
      }
    }
  }
  final g = List<double>.filled(gridN * gridN, 0);
  for (var gy = 0; gy < gridN; gy++) {
    final ry0 = y0 + (y1 - y0) * gy ~/ gridN;
    final ry1 = math.max(ry0 + 1, y0 + (y1 - y0) * (gy + 1) ~/ gridN);
    for (var gx = 0; gx < gridN; gx++) {
      final rx0 = x0 + (x1 - x0) * gx ~/ gridN;
      final rx1 = math.max(rx0 + 1, x0 + (x1 - x0) * (gx + 1) ~/ gridN);
      var s = 0.0, c = 0;
      for (var y = ry0; y < ry1 && y < h; y++) {
        for (var x = rx0; x < rx1 && x < w; x++) {
          s += lum[y * w + x];
          c++;
        }
      }
      g[gy * gridN + gx] = c == 0 ? 0 : s / c;
    }
  }
  // تنعيم الشبكة نفسها مع جيرانها (إزاحة صغيرة في التصوير متغيّرش النتيجة)
  final raw = List<double>.of(g);
  for (var gy = 0; gy < gridN; gy++) {
    for (var gx = 0; gx < gridN; gx++) {
      var s2 = raw[gy * gridN + gx] * 4, c2 = 4;
      for (var dy = -1; dy <= 1; dy++) {
        for (var dx = -1; dx <= 1; dx++) {
          if (dx == 0 && dy == 0) continue;
          final xx = gx + dx, yy = gy + dy;
          if (xx < 0 || xx >= gridN || yy < 0 || yy >= gridN) continue;
          s2 += raw[yy * gridN + xx];
          c2++;
        }
      }
      g[gy * gridN + gx] = s2 / c2;
    }
  }
  final mean = g.reduce((a, b) => a + b) / g.length;
  var varSum = 0.0;
  for (final v in g) {
    varSum += (v - mean) * (v - mean);
  }
  final std = math.sqrt(varSum / g.length);
  final aspect = (y1 - y0) / (x1 - x0);
  if (std < 2) return (grid: const <double>[], aspect: aspect);
  return (grid: [for (final v in g) (v - mean) / std], aspect: aspect);
}

/// متوسط الفرق المطلق بين شبكتين مطبّعتين. ٩٩٩ = مفيش مقارنة.
double dupGridDistance(List<double> a, List<double> b) {
  if (a.isEmpty || a.length != b.length) return 999;
  var s = 0.0;
  for (var i = 0; i < a.length; i++) {
    s += (a[i] - b[i]).abs();
  }
  return s / a.length;
}

/// تدوير الشبكة ٩٠° مع عقارب الساعة (نفس الورقة متصورة مقلوبة/بالعرض).
List<double> dupRotateGrid(List<double> g) {
  final n = math.sqrt(g.length).round();
  if (g.length != n * n) return g;
  return [
    for (var y = 0; y < n; y++)
      for (var x = 0; x < n; x++) g[(n - 1 - x) * n + y]
  ];
}

/// أقرب مسافة بين شبكتين في الأربع اتجاهات.
double dupGridMinDistance(List<double> a, List<double> b) {
  var best = dupGridDistance(a, b);
  var r = b;
  for (var i = 0; i < 3 && best > 0; i++) {
    r = dupRotateGrid(r);
    best = math.min(best, dupGridDistance(a, r));
  }
  return best;
}

bool _dupAspectOk(double a, double b, double tol) {
  if (a <= 0 || b <= 0) return false;
  bool close(double x, double y) => (x - y).abs() / math.max(x, y) <= tol;
  return close(a, b) || close(a, 1 / b); // متصورة بالعرض بدل الطول
}

/// نفس المحتوى؟ يا شبكة الصورة كلها قريبة قوي (نفس الصورة/فلتر)،
/// يا شبكة محتوى الورقة قريبة (نفس الورقة متصورة تاني).
bool dupVisualMatch(
    double aAspect, List<double> aWhole, double aContentAspect, List<double> aContent,
    double bAspect, List<double> bWhole, double bContentAspect, List<double> bContent) {
  final wholeOk = _dupAspectOk(aAspect, bAspect, 0.04) &&
      dupGridMinDistance(aWhole, bWhole) <= kDupWholeDistance;
  final contentOk = _dupAspectOk(aContentAspect, bContentAspect, 0.08) &&
      dupGridMinDistance(aContent, bContent) <= kDupContentDistance;
  return wholeOk || contentOk;
}
// <<< DUPIMG

class _DupFp {
  final int size;
  String? hash; // بيتحسب بس لو الحجم طابق صورة جديدة (للنسخة طبق الأصل)
  final double aspect;
  final List<double> whole;
  final double contentAspect;
  final List<double> content;
  _DupFp(this.size, this.hash, this.aspect, this.whole, this.contentAspect, this.content);
}

final _dupFpCache = <String, _DupFp?>{};

/// بصمة محتوى صورة من نسخة مصغّرة (من غير ما نقرا الملف كله في الرام).
Future<_DupFp?> _dupFingerprint(String path) async {
  try {
    final f = File(path);
    final st = await f.stat();
    if (st.size <= 0) return null;
    final key = '$path|${st.size}|${st.modified.millisecondsSinceEpoch}';
    if (_dupFpCache.containsKey(key)) return _dupFpCache[key];
    _DupFp? fp;
    final buf = await ui.ImmutableBuffer.fromFilePath(path);
    try {
      final codec = await ui.instantiateImageCodecWithSize(buf,
          getTargetSize: (w, h) {
        final scale = math.min(160 / w, math.min(480 / h, 1.0));
        return ui.TargetImageSize(width: math.max(1, (w * scale).round()));
      });
      final frame = await codec.getNextFrame();
      codec.dispose();
      final img = frame.image;
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      final iw = img.width, ih = img.height;
      img.dispose();
      if (bd != null) {
        final px = _bytesOf(bd);
        final whole = dupGridFromRgba(px, iw, ih);
        final content =
            dupGridFromRgba(px, iw, ih, trimContent: true, gridN: kDupContentGrid);
        fp = _DupFp(st.size, null, whole.aspect, whole.grid, content.aspect, content.grid);
      }
    } catch (e, st2) {
      AppLog.e('dupFp.decode', e, st2);
    }
    if (_dupFpCache.length >= 96) _dupFpCache.remove(_dupFpCache.keys.first);
    _dupFpCache[key] = fp;
    return fp;
  } catch (e, st) {
    AppLog.e('dupFp', e, st);
    return null;
  }
}

Future<String?> _dupHashOf(String path, _DupFp fp) async {
  if (fp.hash != null) return fp.hash;
  try {
    fp.hash = dupExactHash(await File(path).readAsBytes());
  } catch (e, st) {
    AppLog.e('dupHash', e, st);
  }
  return fp.hash;
}

/// بيدوّر على صورة بنفس المحتوى في [existing] (وبيقارن بأصل كل صورة
/// المحفوظ جنبها كمان، عشان المعدّلة/المقصوصة تتكشف). exact = نفس
/// البايتات بالظبط، غير كده نفس المحتوى متصور/محفوظ تاني.
Future<({String path, bool exact})?> findDuplicateImage(
    String candidate, Iterable<String> existing,
    {bool exactOnly = false}) async {
  final cand = await _dupFingerprint(candidate);
  if (cand == null) return null;
  String? candHash;
  ({String path, bool exact})? near;
  for (final p in existing) {
    if (p == candidate || p.toLowerCase().endsWith('.pdf')) continue;
    for (final q in [p, Store.baseOf(p)]) {
      if (q == candidate) continue;
      final fp = await _dupFingerprint(q);
      if (fp == null) continue;
      if (fp.size == cand.size) {
        candHash ??= await _dupHashOf(candidate, cand);
        final h = await _dupHashOf(q, fp);
        if (candHash != null && h == candHash) return (path: p, exact: true);
      }
      if (!exactOnly &&
          near == null &&
          dupVisualMatch(cand.aspect, cand.whole, cand.contentAspect, cand.content,
              fp.aspect, fp.whole, fp.contentAspect, fp.content)) {
        near = (path: p, exact: false);
      }
    }
  }
  return near;
}

Widget _dupThumb(String path, String label) => Column(children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.file(File(path),
            height: 110,
            width: double.infinity,
            fit: BoxFit.cover,
            cacheWidth: 300,
            errorBuilder: (ctx, err, stack) => const SizedBox(
                height: 110, child: Icon(Icons.image_not_supported_rounded))),
      ),
      const SizedBox(height: 4),
      Text(label,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
    ]);

/// قبل حفظ صورة جديدة: لو محتواها موجود أصلًا في [where] بننبّه تنبيه
/// واضح بصور الاتنين، والموظف يختار يكمل ويحفظها كمان أو يلغي.
/// بيرجّع true = كمّل واحفظ، false = إلغاء ومتحفظش.
/// [exactOnly] لأماكن الشكل فيها متشابه قصداً (وش وضهر البطاقة).
Future<bool> confirmImageNotDuplicate(
    BuildContext context, String candidate, Iterable<String> existing,
    {required String where, bool exactOnly = false}) async {
  try {
    final dup = await findDuplicateImage(candidate, existing, exactOnly: exactOnly);
    if (dup == null) return true;
    if (!context.mounted) return false;
    final go = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: const Row(children: [
            Icon(Icons.warning_amber_rounded, color: Colors.orange),
            SizedBox(width: 8),
            Expanded(child: Text('صورة مكررة')),
          ]),
          content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(dup.exact
                    ? 'نفس الصورة بالظبط موجودة أصلًا في $where.'
                    : 'نفس محتوى الصورة موجود أصلًا في $where — شكلها اتصورت أو اتحفظت قبل كده، حتى لو الملف مختلف.'),
                const SizedBox(height: 12),
                Row(children: [
                  Expanded(child: _dupThumb(dup.path, 'الموجودة')),
                  const SizedBox(width: 12),
                  Expanded(child: _dupThumb(candidate, 'الجديدة')),
                ]),
                const SizedBox(height: 12),
                const Text('تحفظ الجديدة كمان ولا تلغي؟',
                    style: TextStyle(fontWeight: FontWeight.bold)),
              ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('إلغاء')),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('كمّل واحفظها')),
          ],
        ),
      ),
    );
    return go ?? false;
  } catch (e, st) {
    AppLog.e('dupCheck', e, st);
    return true; // الكشف نفسه لو عطّل مبيمنعش الحفظ
  }
}

/// بيتطلب أول ما التطبيق يفتح. الكاميرا بس: المعرض بيشتغل من منتقي الصور بتاع النظام من غير إذن.
Future<void> requestAllPermissions() async {
  try {
    await Permission.camera.request();
  } catch (e, st) {
    AppLog.e('requestAllPermissions', e, st);
  }
}

Future<bool> ensureCamera(BuildContext context) async {
  var st = await Permission.camera.status;
  if (st.isGranted) return true;
  st = await Permission.camera.request();
  if (st.isGranted) return true;
  if (!context.mounted) return false;
  final go = await askYesNo(context, 'محتاج إذن الكاميرا',
      'من غير الإذن التطبيق مش هيقدر يصوّر. افتح الإعدادات > الأذونات > الكاميرا واختار "السماح".',
      yes: 'افتح الإعدادات', no: 'إلغاء');
  if (go) await openAppSettings();
  return false;
}

Future<List<String>> simplePick(BuildContext context,
    {bool multi = false, ImageQualityProfile? profile}) async {
  final src = await showModalBottomSheet<ImageSource>(
    context: context,
    builder: (c) => SafeArea(
      child: Wrap(children: [
        ListTile(
            leading: const Icon(Icons.photo_camera_rounded),
            title: const Text('الكاميرا'),
            onTap: () => Navigator.pop(c, ImageSource.camera)),
        ListTile(
            leading: const Icon(Icons.photo_library_rounded),
            title: const Text('المعرض'),
            onTap: () => Navigator.pop(c, ImageSource.gallery)),
      ]),
    ),
  );
  if (src == null) return [];
  try {
    final picker = ImagePicker();
    if (src == ImageSource.gallery && multi) {
      final xs = await picker.pickMultiImage(); // الأصل من غير تصغير أو إعادة ضغط
      return xs.map((e) => e.path).toList();
    }
    final x = await picker.pickImage(source: src); // الأصل من غير تصغير أو إعادة ضغط
    return x == null ? [] : [x.path];
  } catch (e, st) {
    AppLog.e('simplePick', e, st);
    if (context.mounted) snack(context, 'تعذر فتح الكاميرا أو المعرض');
    return [];
  }
}

/// لو أندرويد قفل التطبيق وهو في الكاميرا (رامات قليلة)، الصورة بتترجع هنا بعد ما التطبيق يفتح تاني.
Future<void> markPickTarget(String t) async {
  try {
    await (await SharedPreferences.getInstance()).setString('pickTarget', t);
  } catch (e, st) {
    AppLog.e('markPickTarget', e, st);
  }
}

/// B2: بعد ما المنتقي يرجع (اتصور أو اتلغى) العلامة بتتمسح، عشان صورة قديمة متتحسبش على شاشة غلط.
Future<void> clearPickTarget() async {
  try {
    await (await SharedPreferences.getInstance()).remove('pickTarget');
  } catch (e, st) {
    AppLog.e('clearPickTarget', e, st);
  }
}

Future<void> stashLostPick() async {
  try {
    final r = await ImagePicker().retrieveLostData();
    if (r.isEmpty || r.file == null) return;
    final d = Directory('${(await Store.dir()).path}/lost');
    await d.create(recursive: true);
    final f = await File(r.file!.path)
        .copy('${d.path}/${DateTime.now().microsecondsSinceEpoch}.jpg');
    await (await SharedPreferences.getInstance()).setString('lostPick', f.path);
  } catch (e, st) {
    AppLog.e('stashLostPick', e, st);
  }
}

/// بترجّع مسار الصورة الضايعة لو كانت تابعة للشاشة دي (مرة واحدة بس).
Future<String?> takeLostPick(String target) async {
  try {
    final p = await SharedPreferences.getInstance();
    final path = p.getString('lostPick');
    if (path == null || p.getString('pickTarget') != target) return null;
    await p.remove('lostPick');
    return await File(path).exists() ? path : null;
  } catch (e, st) {
    AppLog.e('takeLostPick', e, st);
    return null;
  }
}

/// كل التصوير (كاميرا أو معرض) بيعدي على ماسح المستندات (قص).
/// لو الماسح مش شغال على الموبايل بيتحول للكاميرا العادية تلقائياً.
List<Offset>? _shotQuad; // آخر تحديد حي وقت الضغط على زر التصوير (اقتراح فوري لشاشة التعديل، بيتستخدم مرة واحدة)
bool _lastScanManual = false; // آخر تصوير اتعمل بالكاميرا العادية (من غير ماسح ML Kit) فمحتاج شاشة القص
bool _scannerFailed = false; // فشل الماسح في الجلسة دي (بيتصفّر لما التطبيق يتقفل)

Future<List<String>> _manualPick(BuildContext context,
    {bool multi = false, ImageQualityProfile? profile}) async {
  final r = await simplePick(context, multi: multi, profile: profile);
  _lastScanManual = r.isNotEmpty;
  return r;
}

const _engineOpts = <(int, String, String)>[
  (2, 'ماسح جوجل الكامل', 'قص وتحسين من جوجل، وإعادة تصوير من شاشة الماسح'),
  (1, 'ماسح جوجل', 'قص ذكي بالذكاء الاصطناعي، والتحسين بيتعمل من التطبيق'),
  (0, 'كاميرا A2R', 'كاميرا التطبيق المخصصة مع القص اليدوي/التلقائي'),
];

const _qualOpts = <(int, String, String)>[
  (0, 'صغيرة', 'ملف أخف وأسرع في الإرسال'),
  (1, 'عادية', 'متوازنة (الافتراضي)'),
  (2, 'عالية', 'أوضح وحجم أكبر'),
];

const _resOpts = <(int, String, String)>[
  (0, 'تلقائي', 'حسب وضع الأداء (الافتراضي)'),
  (1, 'صغيرة · 720p', 'أخف ملف وأسرع إرسال'),
  (2, 'متوسطة · 1080p', 'متوازنة'),
  (3, 'عالية · 4K', 'أوضح تفاصيل وحجم أكبر'),
  (4, 'أعلى · أقصى دقة', 'أكبر دقة ممكنة، ممكن يبطّأ على الموبايلات الضعيفة'),
];

bool _scanBusy = false; // يمنع فتح الماسح مرتين (الضغط المزدوج كان بيقفل التطبيق)
/// آخر صور رجعت من ماسح جوجل: هل اتعملها تحسين الوضع الكامل؟ (متحسّمة = ميتحطش عليها فلتر تاني)
bool _lastScanEnhanced = false;

/// retryFailed (السكانر بس): يجرّب ماسح جوجل تاني حتى لو فشل قبل كده، بدل قفل الـ ٣ أيام.
/// الباتش والإيصالات مبيبعتوهاش، فسلوكهم زي ما هو.
Future<List<String>> scanImages(BuildContext context, int limit,
    {ScannerMode mode = ScannerMode.base,
    bool camFallback = false,
    ImageQualityProfile? profile,
    bool retryFailed = false}) async {
  if (_scanBusy) return [];
  _scanBusy = true;
  try {
    return await _scanImagesImpl(context, limit,
        mode: mode, camFallback: camFallback, profile: profile, retryFailed: retryFailed);
  } finally {
    _scanBusy = false;
  }
}

Future<List<String>> _scanImagesImpl(BuildContext context, int limit,
    {ScannerMode mode = ScannerMode.base,
    bool camFallback = false,
    ImageQualityProfile? profile,
    bool retryFailed = false}) async {
  _lastScanManual = false;
  _lastScanEnhanced = false;
  if (!await ensureCamera(context)) return [];
  if (!context.mounted) return [];
  final perf = await Store.perfMode();
  if ((_scannerFailed && !retryFailed) || perf == PerfMode.lite) {
    return _manualPick(context, multi: limit > 1, profile: profile);
  }
  Object? lastErr;

  // بيرجّع قائمة الصور، أو قائمة فاضية لو المستخدم لغى، أو null لو الماسح فشل.
  Future<List<String>?> tryScan(ScannerMode m) async {
    // ماسح جوجل: الوضع الأساسي (base) قص بس عشان يرجّع الصورة الأصلية من غير فلتر مزدوج،
    // والوضع الكامل (full) قص + تحسين من جوجل نفسها زي CamScanner.
    final scanner = DocumentScanner(
      options: DocumentScannerOptions(mode: m, pageLimit: limit, isGalleryImport: true),
    );
    try {
      final r = await scanner.scanDocument();
      _rememberDiagnostic('lastScannerDiagnostic', 'آخر محاولة: اشتغل (${m.name})');
      return List<String>.from(r.images ?? const []);
    } catch (e) {
      if (e.toString().toLowerCase().contains('cancel')) return const <String>[];
      lastErr = e;
      _rememberDiagnostic('lastScannerDiagnostic', 'آخر محاولة: غير متاح أو فشلت. بديل A2R أو المعرض موجود');
      AppLog.e('scanImages.$m', e, StackTrace.current);
      return null;
    } finally {
      scanner.close();
    }
  }

  var usedMode = mode;
  var imgs = await tryScan(mode);
  if (imgs == null && mode != ScannerMode.base) {
    // الوضع الكامل ممكن يكون مش مدعوم على الموبايل ده (خدمات جوجل قديمة أو رامات قليلة): نرجع للأساسي
    usedMode = ScannerMode.base;
    imgs = await tryScan(usedMode);
  }
  if (imgs != null && imgs.isNotEmpty && usedMode != ScannerMode.base) _lastScanEnhanced = true;
  if (imgs != null) {
    AppLog.i('scanner requested=$mode used=$usedMode pages=${imgs.length}');
    return imgs;
  }
  if (!context.mounted) return [];
  _scannerFailed = true;
  try {
    (await SharedPreferences.getInstance())
        .setInt('scannerFailedAt', DateTime.now().millisecondsSinceEpoch);
  } catch (e, st) {
    AppLog.e('scanImages.prefs', e, st);
  }
  if (!context.mounted) return [];
  if (camFallback) {
    // الطالب بيحول لكاميرا A2R بنفسه: نرجّع فاضي من غير ما نفتح المعرض
    snack(context, 'ماسح جوجل مش متاح على الموبايل ده، هنستخدم كاميرا A2R');
    return [];
  }
  await showDialog<void>(
    context: context,
    builder: (c) => Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: const Text('الماسح مش شغال على الموبايل ده'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('هنفتح الكاميرا العادية وبعدها شاشة القص. سبب المشكلة:'),
            const SizedBox(height: 8),
            SelectableText('$lastErr', textDirection: TextDirection.ltr, style: const TextStyle(fontSize: 12)),
          ]),
        ),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('تمام'))],
      ),
    ),
  );
  if (!context.mounted) return [];
  return _manualPick(context, multi: limit > 1, profile: profile);
}

/// قايمة المشاركة العادية: الموظف يختار واتساب أو أي تطبيق.
bool _shareBusy = false;

Future<bool> shareFiles(BuildContext context, List<String> paths, {String? text}) async {
  if (_shareBusy) return false;
  _shareBusy = true;
  try {
    if (text != null) await Clipboard.setData(ClipboardData(text: text));
    final r = await Share.shareXFiles(paths.map((p) => XFile(p)).toList(), text: text);
    if (text != null && context.mounted) {
      snack(context, 'الوصف اتنسخ، لو مظهرش في الواتساب الصقه');
    }
    if (r.status == ShareResultStatus.success) return true;
    if (r.status == ShareResultStatus.dismissed) return false;
    if (!context.mounted) return false;
    return await askYesNo(context, 'تم الإرسال؟', 'لو بعت الملف فعلاً اضغط "تم".',
        yes: 'تم', no: 'لا');
  } catch (e, st) {
    AppLog.e('shareFiles', e, st);
    if (context.mounted) snack(context, 'تعذر فتح قائمة المشاركة');
    return false;
  } finally {
    _shareBusy = false;
  }
}

// =====================================================================
//  وصف الباتش (واتساب)
// =====================================================================

class BatchInfo {
  final String count, piasters, collected, total;
  const BatchInfo(this.count, this.piasters, this.collected, this.total);
}

/// أرقام عربية/فارسية ← إنجليزي، وفاصلة عشرية موحّدة
String _digits(String s) {
  const ar = '٠١٢٣٤٥٦٧٨٩', fa = '۰۱۲۳۴۵۶۷۸۹';
  final b = StringBuffer();
  for (final ch in s.trim().split('')) {
    final i = ar.indexOf(ch), j = fa.indexOf(ch);
    b.write(i >= 0 ? i : (j >= 0 ? j : ch));
  }
  var t = b.toString().replaceAll(' ', '').replaceAll('٫', '.').replaceAll('،', ',');
  t = t.contains(',') && t.contains('.') ? t.replaceAll(',', '') : t.replaceAll(',', '.');
  return t;
}

/// نتيجة قراءة ورقة إغلاق الباتش من الصورة (أي قيمة ممكن تكون null لو متقرتش)
class BatchOcr {
  final String? count, total;
  final int parts; // عدد الأوراق اللي اتجمعت (1 = ورقة واحدة)
  final int missing; // عدد الأوراق اللي اتشافت بس متقرتش كويس
  final String detail; // تفاصيل الجمع لما يكون في أكتر من ورقة
  final List<String> tids; // أرقام الماكينات المقروءة من الورقة
  final String? receiptDate; // تاريخ الباتش المقروء من الورقة (DD/MM/YYYY)
  final bool dateIsToday; // هل تاريخ الورقة يطابق تاريخ النهارده
  final bool isReprint; // هل مكتوب عليها REPRINT
  final bool isSummaryReport; // هل مكتوب عليها SUMMARY REPORT (سمري مش إغلاق باتش)
  final bool isBatchClosed; // هل مكتوب عليها BATCH CLOSED SUCCESSFULLY
  final bool hasText; // هل الـ OCR قرأ نص من الورقة
  final List<String> sheetCounts, sheetTotals; // عدد/إجمالي كل ورقة لما يكون في أكتر من ورقة في الصورة
  final List<String> batchNos; // أرقام الباتش المقروءة (BATCH NO)
  const BatchOcr(
    this.count,
    this.total, {
    this.parts = 1,
    this.missing = 0,
    this.detail = '',
    this.tids = const [],
    this.receiptDate,
    this.dateIsToday = true,
    this.isReprint = false,
    this.isSummaryReport = false,
    this.isBatchClosed = false,
    this.hasText = false,
    this.sheetCounts = const [],
    this.sheetTotals = const [],
    this.batchNos = const [],
  });

  BatchOcr withMeta({
    List<String>? tids,
    String? receiptDate,
    bool? dateIsToday,
    bool? isReprint,
    bool? isSummaryReport,
    bool? isBatchClosed,
    bool? hasText,
    List<String>? batchNos,
  }) =>
      BatchOcr(
        count,
        total,
        parts: parts,
        missing: missing,
        detail: detail,
        tids: tids ?? this.tids,
        receiptDate: receiptDate ?? this.receiptDate,
        dateIsToday: dateIsToday ?? this.dateIsToday,
        isReprint: isReprint ?? this.isReprint,
        isSummaryReport: isSummaryReport ?? this.isSummaryReport,
        isBatchClosed: isBatchClosed ?? this.isBatchClosed,
        hasText: hasText ?? this.hasText,
        sheetCounts: sheetCounts,
        sheetTotals: sheetTotals,
        batchNos: batchNos ?? this.batchNos,
      );
}

// (?!\d): 8 أرقام بس، عشان جزء من رقم التاجر (MERCHANT ID 12 رقم زي 001147023084) ميتحسبش ماكينة
final RegExp _ocrTidKw = RegExp(r'(?:terminal|tid)\s*(?:id)?\s*[:#\-]?\s*(\d{8})(?!\d)', caseSensitive: false);
final RegExp _ocrBatchNo = RegExp(r'batch\s*(?:no|n0|number|#)\.?\s*[:#\-]?\s*(\d{3,6})(?!\d)', caseSensitive: false);
final RegExp _ocrTid50 = RegExp(r'(?<!\d)(50\d{6})(?!\d)');
final RegExp _ocrDateIso = RegExp(r'(?<!\d)(20\d{2})[-/.](\d{1,2})[-/.](\d{1,2})(?!\d)');
final RegExp _ocrDateDmy = RegExp(r'(?<!\d)(\d{1,2})[-/.](\d{1,2})[-/.](20\d{2})(?!\d)');
final RegExp _ocrReprint = RegExp(r'reprint|duplicate', caseSensitive: false);
final RegExp _ocrSummaryReport = RegExp(r'summary\s*(?:report)?', caseSensitive: false);
final RegExp _ocrBatchClosed = RegExp(r'batch\s*closed\s*success\w*', caseSensitive: false);

BatchOcr _attachBatchMeta(BatchOcr base, List<String> rows) {
  final joined = rows.join('\n');
  final tidSet = <String>{};
  for (final m in _ocrTidKw.allMatches(joined)) {
    tidSet.add(m.group(1)!);
  }
  for (final m in _ocrTid50.allMatches(joined)) {
    tidSet.add(m.group(1)!);
  }
  final nos = <String>[];
  for (final m in _ocrBatchNo.allMatches(joined)) {
    final v = m.group(1)!.padLeft(6, '0');
    if (!nos.contains(v)) nos.add(v);
  }
  String? rDate;
  var isToday = true;
  final now = DateTime.now();
  final mIso = _ocrDateIso.firstMatch(joined);
  final mDmy = _ocrDateDmy.firstMatch(joined);
  int? y, mo, d;
  if (mIso != null) {
    y = int.tryParse(mIso.group(1)!);
    mo = int.tryParse(mIso.group(2)!);
    d = int.tryParse(mIso.group(3)!);
  } else if (mDmy != null) {
    d = int.tryParse(mDmy.group(1)!);
    mo = int.tryParse(mDmy.group(2)!);
    y = int.tryParse(mDmy.group(3)!);
  }
  if (y != null && mo != null && d != null && mo >= 1 && mo <= 12 && d >= 1 && d <= 31) {
    rDate = '${d.toString().padLeft(2, '0')}/${mo.toString().padLeft(2, '0')}/$y';
    isToday = (y == now.year && mo == now.month && d == now.day);
  }
  return base.withMeta(
    tids: tidSet.toList(),
    receiptDate: rDate,
    dateIsToday: isToday,
    isReprint: _ocrReprint.hasMatch(joined),
    isSummaryReport: _ocrSummaryReport.hasMatch(joined),
    isBatchClosed: _ocrBatchClosed.hasMatch(joined),
    hasText: rows.isNotEmpty,
    batchNos: nos,
  );
}

/// نفس [_attachBatchMeta] (للاختبارات): الماكينة/التاريخ/رقم الباتش من صفوف النص.
BatchOcr batchMetaOfRows(BatchOcr base, List<String> rows) => _attachBatchMeta(base, rows);

/// تحذيرات ذكية لمطابقة ورقة الباتش: لازم يكون مكتوب عليها BATCH CLOSED SUCCESSFULLY
/// غير كده (زي SUMMARY REPORT أو REPRINT أو أي إيصال تاني) يطلع تنبيه فوري.
List<String> batchOcrWarnings(BatchOcr r, Session s) {
  final w = <String>[];
  if (r.isSummaryReport) {
    w.add('الورقة دي SUMMARY REPORT (سمري) ومش إغلاق باتش صحيح!');
  }
  if (r.isReprint) {
    w.add('الورقة مكتوب عليها REPRINT (إعادة طباعة) وليست إغلاق باتش أصلي!');
  }
  if (r.hasText && !r.isBatchClosed && !r.isSummaryReport) {
    w.add('لم يتم العثور على جملة "BATCH CLOSED SUCCESSFULLY" — اتأكد إن الورقة إغلاق باتش صحيح');
  }
  if (r.tids.isNotEmpty && !r.tids.contains(s.unit.tid)) {
    w.add('رقم الماكينة في الصورة (${r.tids.join('، ')}) مختلف عن الوحدة المختارة (${s.unit.name} · ${s.unit.tid})');
  }
  if (r.receiptDate != null && !r.dateIsToday) {
    w.add('تاريخ الباتش في الصورة (${r.receiptDate}) مختلف عن تاريخ النهارده (${s.date})');
  }
  return w;
}

final RegExp _ocrDec = RegExp(r'(?<![\d.,])\d[\d,]*[.,]\d{2}(?![\d.,])');
final RegExp _ocrCountKw =
    RegExp(r'count|cnt|txn|trans|no\.?\s*of|number|qty|عدد', caseSensitive: false);
final RegExp _ocrTotalKw =
    RegExp(r'total|amount|amt|sum|sales?|net|egp|اجمالي|إجمالي|مبلغ', caseSensitive: false);
final RegExp _ocrInt = RegExp(r'(?<![\d.,:/\-])\d{1,6}(?![\d.,:/\-])');

double? _ocrNum(String raw) {
  var t = raw;
  final m = RegExp(r'[.,](\d{2})$').firstMatch(t);
  if (m == null) return null;
  final intPart = t.substring(0, m.start).replaceAll(RegExp(r'[.,]'), '');
  return double.tryParse('$intPart.${m.group(1)}');
}

/// بيحلل أسطر النص (كل سطر = صف واحد من الورقة) ويطلع عدد المعاملات والإجمالي
BatchOcr _parseGeneric(List<String> rowsRaw) {
  final rows = rowsRaw;
  // أرقام عربية ← إنجليزي من غير ما نمس الفواصل
  String norm(String r) {
    const ar = '٠١٢٣٤٥٦٧٨٩', fa = '۰۱۲۳۴۵۶۷۸۹';
    final b = StringBuffer();
    for (final ch in r.split('')) {
      final i = ar.indexOf(ch), j = fa.indexOf(ch);
      b.write(i >= 0 ? i : (j >= 0 ? j : (ch == '٫' ? '.' : ch)));
    }
    return b.toString();
  }

  final rs = rows.map(norm).toList();

  // --- الإجمالي: أكبر رقم بكسور في الصفوف اللي فيها كلمة total/amount، وإلا أكبر رقم بكسور في الورقة
  double? best;
  int? bestRow;
  void scan(bool onlyKw) {
    for (var i = 0; i < rs.length; i++) {
      if (onlyKw && !_ocrTotalKw.hasMatch(rs[i])) continue;
      for (final m in _ocrDec.allMatches(rs[i])) {
        final v = _ocrNum(m.group(0)!);
        if (v != null && (best == null || v > best!)) {
          best = v;
          bestRow = i;
        }
      }
    }
  }

  scan(true);
  if (best == null) scan(false);

  // --- العدد
  String? count;
  var sawCountLabel = false;
  String? firstInt(String r) {
    final cleaned = r.replaceAll(_ocrDec, ' ');
    final matches = _ocrInt.allMatches(cleaned).toList();
    if (matches.length != 1) return null; // Split digits or several counts: ask, do not guess.
    final m = matches.single;
    if ((m.start > 0 && RegExp(r'[A-Za-z0-9]').hasMatch(cleaned[m.start - 1])) ||
        (m.end < cleaned.length && RegExp(r'[A-Za-z0-9]').hasMatch(cleaned[m.end]))) return null;
    return m.group(0);
  }

  for (var i = 0; i < rs.length && count == null; i++) {
    if (!_ocrCountKw.hasMatch(rs[i])) continue;
    sawCountLabel = true;
    count = firstInt(rs[i]);
    // القيمة ممكن تكون في السطر اللي بعده
    if (count == null && !RegExp(r'\d').hasMatch(rs[i]) && i + 1 < rs.length) {
      final nx = rs[i + 1];
      if (!_ocrCountKw.hasMatch(nx) && !_ocrTotalKw.hasMatch(nx)) count = firstInt(nx);
    }
  }
  // لو مفيش كلمة عدد: رقم صحيح قبل الإجمالي في نفس الصف
  if (count == null && !sawCountLabel && bestRow != null) {
    final r = rs[bestRow!];
    final dm = _ocrDec.firstMatch(r);
    if (dm != null) {
      count = firstInt(r.substring(0, dm.start));
    }
  }

  return BatchOcr(
    count == null ? null : '${int.parse(count)}',
    best == null ? null : best!.toStringAsFixed(2),
  );
}

final RegExp _ocrParen = RegExp(r'[(\[{]([^)\]}\r\n]*)[)\]}]');
final RegExp _ocrWholeCount = RegExp(r'^[0-9OoIl]{1,6}$');
final RegExp _ocrGrand = RegExp(r'grand', caseSensitive: false);
final RegExp _ocrEnd = RegExp(r'thank|hotline|nbe', caseSensitive: false);

/// ورقة NBE واحدة: من سطر GRAND TOTALS لحد سطر THANK. العدد بين أقواس (015) والمبلغ جنبه.
/// أي قيمة متقرتش بترجع null.
BatchOcr _parseGrandBlock(List<String> rows, int from, int to) {
  final counts = <String>{};
  var uncertainCount = false;
  double? best;
  for (var i = from; i < to; i++) {
    final r = rows[i];
    if (_ocrEnd.hasMatch(r)) break;
    final matches = _ocrParen.allMatches(r).toList();
    if (RegExp(r'[(\[{]').hasMatch(r) && matches.isEmpty) uncertainCount = true;
    for (final m in matches) {
      final token = m.group(1)!.trim();
      if (!_ocrWholeCount.hasMatch(token)) {
        uncertainCount = true; // Never accept 11 from (11B) or (11 8).
        continue;
      }
      final d = token.replaceAll(RegExp(r'[Oo]'), '0').replaceAll(RegExp(r'[Il]'), '1');
      counts.add('${int.parse(d)}');
    }
    for (final m in _ocrDec.allMatches(r)) {
      final v = _ocrNum(m.group(0)!);
      if (v != null && (best == null || v > best)) best = v;
    }
  }
  // Repeated Sale/Total counts must agree. A missing/ambiguous count stays empty.
  final count = !uncertainCount && counts.length == 1 ? counts.single : null;
  return BatchOcr(count, best?.toStringAsFixed(2));
}

/// كل ورقة في الصفوف دي (ممكن أكتر من ورقة فوق بعض): كل GRAND TOTALS ليه عدد وإجمالي.
List<BatchOcr> parseBatchSheets(List<String> rows) {
  final gis = <int>[
    for (var i = 0; i < rows.length; i++)
      if (_ocrGrand.hasMatch(rows[i])) i
  ];
  return [
    for (var k = 0; k < gis.length; k++)
      _parseGrandBlock(rows, gis[k], k + 1 < gis.length ? gis[k + 1] : rows.length)
  ];
}

/// جمع الأوراق: العدد والإجمالي (بالقروش عشان مفيش خطأ في الكسور).
BatchOcr sumBatchSheets(List<BatchOcr> sheets) {
  var n = 0, cents = 0, parts = 0, missing = 0;
  final cs = <String>[], ts = <String>[];
  for (final x in sheets) {
    if (x.count == null || x.total == null) {
      missing++;
      continue;
    }
    n += int.parse(x.count!);
    cents += (double.parse(x.total!) * 100).round();
    parts++;
    cs.add(x.count!);
    ts.add(x.total!);
  }
  if (parts == 0) return BatchOcr(null, null, missing: missing);
  return BatchOcr('$n', (cents / 100).toStringAsFixed(2),
      parts: parts,
      missing: missing,
      detail: parts > 1 ? 'العدد ${cs.join(' + ')} - الإجمالي ${ts.join(' + ')}' : '',
      sheetCounts: parts > 1 ? cs : const [],
      sheetTotals: parts > 1 ? ts : const []);
}

/// صفوف نص الباتش (ورقة أو أكتر فوق بعض). لو مفيش GRAND TOTALS واضح بنرجع للطريقة العامة.
BatchOcr parseBatchRows(List<String> rows) {
  final sheets = parseBatchSheets(rows);
  if (sheets.length > 1) return sumBatchSheets(sheets);
  final a = sheets.isEmpty ? const BatchOcr(null, null) : sheets.first;
  // Do not revive a rejected GRAND TOTALS count via the generic fallback.
  if (sheets.isNotEmpty) return a;
  final g = _parseGeneric(rows);
  return BatchOcr(a.count ?? g.count, a.total ?? g.total);
}

/// قراءة صورة الباتش بـ ML Kit وتجميع النص في صفوف حسب الموقع الرأسي.
/// لو في أكتر من ورقة باتش في الصورة (جنب بعض أو فوق بعض) بيقرا كل ورقة لوحدها ويجمعهم.
/// قراءة سطور النص الخام من صورة بـ ML Kit (المحرك بيقفل بعد كل قراءة).
Future<List<mlt.TextLine>> _ocrLinesOf(String path) async {
  final rec = mlt.TextRecognizer(script: mlt.TextRecognitionScript.latin);
  try {
    final res = await rec.processImage(mlt.InputImage.fromFilePath(path));
    final lines = <mlt.TextLine>[];
    for (final b in res.blocks) {
      lines.addAll(b.lines);
    }
    return lines;
  } finally {
    await rec.close();
  }
}

/// تجميع سطور ML Kit اللي على نفس المستوى في سطر نصي واحد (فوق لتحت، ومن الشمال لليمين).
List<String> _ocrRowsOfLines(List<mlt.TextLine> ls) {
  ls.sort((a, b) => a.boundingBox.center.dy.compareTo(b.boundingBox.center.dy));
  final groups = <List<mlt.TextLine>>[];
  double? cy, ch;
  for (final l in ls) {
    final c = l.boundingBox.center.dy, h = l.boundingBox.height;
    if (cy != null && ch != null && (c - cy).abs() < math.max(ch, h) * 0.6) {
      groups.last.add(l);
      cy = (cy + c) / 2;
    } else {
      groups.add([l]);
      cy = c;
      ch = h;
    }
  }
  final out = <String>[];
  for (final g in groups) {
    g.sort((a, b) => a.boundingBox.left.compareTo(b.boundingBox.left));
    out.add(g.map((l) => l.text).join(' '));
  }
  return out;
}

/// استخراج كل نص الصورة سطور مرتبة زي الورقة (للبحث في الإيصالات واستخراج النص).
Future<List<String>> readAllTextRows(String path) async {
  final lines = await _ocrLinesOf(path);
  if (lines.isEmpty) return <String>[];
  return _ocrRowsOfLines(lines);
}

// >>> OCRBOOST — قراءة تانية من نسخة مؤقتة (مكبّرة/متنضفة من الظل) لما الأولى تفوّت العدد أو الإجمالي.
// النسخة دي للقراءة بس: بتتعمل في الكاش وبتتمسح على طول، وصورة الباتش اللي بتتبعت مبتتلمسش.

/// عرض النسخة المكبّرة: الصور الصغيرة بس (أطول ضلع أقل من 1400) بتتكبّر لحد ×2 (أقصى أطول ضلع 2400).
/// بيرجّع نفس العرض لو الصورة مش محتاجة تكبير.
int ocrBoostWidth(int w, int h) {
  final long = math.max(w, h);
  if (w <= 0 || h <= 0 || long >= 1400) return w;
  final k = math.min(2.0, 2400 / long);
  return (w * k).round();
}

/// بتملا العدد/الإجمالي الفاضيين بس من القراءة التانية. لو الأولى مقرتش أي نص خالص بناخد التانية كلها.
/// لو عدد الأوراق مختلف بين القراءتين منخلطش (الأرقام ممكن تكون من أوراق مختلفة).
BatchOcr mergeOcrSecondRead(BatchOcr a, BatchOcr b) {
  if (a.count != null && a.total != null) return a;
  if (b.count == null && b.total == null) return a;
  if (!a.hasText && a.count == null && a.total == null) return b;
  if (a.parts != b.parts) return a;
  return BatchOcr(
    a.count ?? b.count,
    a.total ?? b.total,
    parts: a.parts,
    missing: a.missing,
    detail: a.detail,
    tids: a.tids.isNotEmpty ? a.tids : b.tids,
    receiptDate: a.receiptDate ?? b.receiptDate,
    dateIsToday: a.receiptDate != null ? a.dateIsToday : b.dateIsToday,
    isReprint: a.isReprint || b.isReprint,
    isSummaryReport: a.isSummaryReport || b.isSummaryReport,
    isBatchClosed: a.isBatchClosed || b.isBatchClosed,
    hasText: a.hasText || b.hasText,
    sheetCounts: a.sheetCounts,
    sheetTotals: a.sheetTotals,
    batchNos: a.batchNos.isNotEmpty ? a.batchNos : b.batchNos,
  );
}

/// نسخة مؤقتة للقراءة بس (PNG في الكاش): تكبير للصور الصغيرة و/أو تنضيف الظل (فلتر الإيصال رمادي).
/// null = مفيش داعي (صورة كبيرة ومن غير تنضيف) أو حصل خطأ.
Future<String?> ocrBoostCopy(String path, {required bool clean}) async {
  ui.Image? img, out;
  try {
    final bytes = await File(path).readAsBytes();
    final sz = await imageSize(bytes);
    final tw = ocrBoostWidth(sz.w, sz.h);
    if (!clean && tw == sz.w) return null;
    img = await decodeImage(bytes, maxWidth: tw == sz.w ? null : tw);
    final w = img.width, h = img.height;
    if (clean) {
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) return null;
      final rgba = await compute(_cleanJob, <String, dynamic>{
        'src': _bytesOf(bd),
        'w': w,
        'h': h,
        'gray': true,
      });
      out = await _imageFromRgba(rgba, w, h);
    }
    final png = await (out ?? img).toByteData(format: ui.ImageByteFormat.png);
    if (png == null) return null;
    final d = await getTemporaryDirectory();
    final f = File('${d.path}/ocrboost_${DateTime.now().microsecondsSinceEpoch}.png');
    await f.writeAsBytes(_bytesOf(png), flush: true);
    return f.path;
  } catch (e, st) {
    AppLog.e('ocrBoostCopy', e, st);
    return null;
  } finally {
    img?.dispose();
    out?.dispose();
  }
}

/// قراءة الباتش: أول قراءة زي ما هي من الصورة نفسها. لو العدد أو الإجمالي فاتوا، قراءة تانية من نسخة
/// مؤقتة مكبّرة (لو الصورة صغيرة) وبعدين من نسخة متنضفة من الظل، في حدود ~14 ثانية علشان المهلة الكلية.
Future<BatchOcr> readBatchInfo(String path) async {
  final sw = Stopwatch()..start();
  var r = await _readBatchInfoOnce(path);
  if (r.count != null && r.total != null) return r;
  for (final clean in const [false, true]) {
    final left = 14000 - sw.elapsedMilliseconds;
    if (left < 1500) break;
    String? tmp;
    try {
      tmp = await ocrBoostCopy(path, clean: clean).timeout(Duration(milliseconds: left));
      if (tmp == null) continue;
      final left2 = 14000 - sw.elapsedMilliseconds;
      if (left2 < 1000) break;
      final b = await _readBatchInfoOnce(tmp).timeout(Duration(milliseconds: left2));
      final m = mergeOcrSecondRead(r, b);
      AppLog.i('batch ocr boost clean=$clean: ${b.count} / ${b.total} -> ${m.count} / ${m.total}');
      r = m;
      if (r.count != null && r.total != null) break;
    } catch (e) {
      AppLog.i('batch ocr boost failed: $e');
    } finally {
      if (tmp != null) {
        try {
          await File(tmp).delete();
        } catch (_) {}
      }
    }
  }
  return r;
}
// <<< OCRBOOST

Future<BatchOcr> _readBatchInfoOnce(String path) async {
  final lines = await _ocrLinesOf(path);
  {
    List<String> toRows(List<mlt.TextLine> ls) => _ocrRowsOfLines(ls);

    // قراءة الصورة كلها (بتغطي الورقة الواحدة، والأوراق اللي فوق بعض)
    final allRows = toRows(List.of(lines));
    AppLog.i('batch ocr rows: ${allRows.join(' || ')}');
    final whole = parseBatchRows(allRows);

    // لو في أكتر من ورقة جنب بعض: نفصلهم بالفراغ الأفقي بينهم ونقرا كل واحدة لوحدها ونجمع
    final spans = lines.map((l) => [l.boundingBox.left, l.boundingBox.right]).toList()
      ..sort((a, b) => a[0].compareTo(b[0]));
    final segs = <List<double>>[];
    for (final sp in spans) {
      if (segs.isNotEmpty && sp[0] <= segs.last[1]) {
        segs.last[1] = math.max(segs.last[1], sp[1]);
      } else {
        segs.add([sp[0], sp[1]]);
      }
    }
    if (segs.length > 1) {
      final found = <BatchOcr>[];
      var broken = false;
      for (final sg in segs) {
        final ls = lines
            .where((l) => l.boundingBox.center.dx >= sg[0] && l.boundingBox.center.dx <= sg[1])
            .toList();
        if (ls.length < 6) continue;
        for (final x in parseBatchSheets(toRows(ls))) {
          if (x.count == null || x.total == null) {
            broken = true; // الورقة اتقسمت بالغلط، نعتمد على القراءة الكاملة
          } else {
            found.add(x);
          }
        }
      }
      if (!broken && found.isNotEmpty) {
        final r = sumBatchSheets(found);
        AppLog.i('batch ocr segments: ${r.parts} parts ${r.count} / ${r.total}');
        if (r.parts >= whole.parts) return _attachBatchMeta(r, allRows);
      }
    }
    return _attachBatchMeta(whole, allRows);
  }
}

// >>> BATCHPARTS — باتشات كتير (كل باتش في صورة لوحده) بتتجمع في صورة واحدة
/// مكان صورة باتش واحدة جوه الصورة المجمّعة (بالبكسل).
class BatchTile {
  final int x, y, w, h;
  const BatchTile(this.x, this.y, this.w, this.h);
}

/// تخطيط الصورة المجمّعة: الباتشات جنب بعض بنفس الطول (من الشمال لليمين بالترتيب)،
/// أكتر من 3 ← صف تاني (الصفوف متوازنة: 4 = 2+2، 5 = 3+2)، فاصل أبيض بينهم،
/// وشريط أبيض تحت للورقة (مكانها tagCx/tagCy/tagS بنفس وحدات TagPos: نسبة من العرض).
class BatchMergeLayout {
  final int w, h;
  final List<BatchTile> tiles;
  final double tagCx, tagCy, tagS;
  const BatchMergeLayout(this.w, this.h, this.tiles, this.tagCx, this.tagCy, this.tagS);
}

/// [sizes] = (عرض، طول) كل صورة. [tagRatio] = طول الورقة ÷ عرضها (0 = من غير شريط للورقة).
/// الطول المشترك = أقصر صورة (من غير تكبير)، وبيصغر كله لو البكسلات عدّت [maxPixels] (حماية الرامات).
BatchMergeLayout batchMergeLayout(List<(int, int)> sizes,
    {double tagRatio = 0, int maxPixels = 16000000, int perRow = 3, int maxSide = 4096}) {
  final n = sizes.length;
  if (n == 0) return const BatchMergeLayout(1, 1, [], 0.5, 0.5, 1);
  final rows = (n + perRow - 1) ~/ perRow;
  final per = (n + rows - 1) ~/ rows;
  var hh = sizes.map((e) => e.$2).reduce(math.min).toDouble();
  if (hh < 1) hh = 1;
  BatchMergeLayout build(double rh) {
    final gap = math.max(8, (rh * 0.03).round());
    final r = rh.round().clamp(1, 1 << 30).toInt();
    final ws = [for (final s in sizes) math.max(1, (s.$1 * rh / math.max(1, s.$2)).round())];
    final rowW = <int>[];
    for (var k = 0; k < rows; k++) {
      var t = gap;
      for (var i = k * per; i < math.min(n, (k + 1) * per); i++) {
        t += ws[i] + gap;
      }
      rowW.add(t);
    }
    final w = rowW.reduce(math.max);
    final tiles = <BatchTile>[];
    for (var k = 0; k < rows; k++) {
      var x = ((w - rowW[k]) / 2).round() + gap;
      final y = gap + k * (r + gap);
      for (var i = k * per; i < math.min(n, (k + 1) * per); i++) {
        tiles.add(BatchTile(x, y, ws[i], r));
        x += ws[i] + gap;
      }
    }
    final papersH = gap + rows * (r + gap);
    var tagS = 1.0, band = 0;
    if (tagRatio > 0) {
      final tagW = math.min(w - 2.0 * gap, rh * 0.75);
      tagS = (tagW / w).clamp(0.05, 1.0).toDouble();
      band = (tagS * w * tagRatio).ceil() + gap;
    }
    final h = papersH + band;
    final tagCy = tagRatio > 0 ? (papersH + (band - gap) / 2) / w : h / w;
    return BatchMergeLayout(w, h, tiles, 0.5, tagCy, tagS);
  }

  var l = build(hh);
  final px = l.w.toDouble() * l.h;
  if (px > maxPixels) l = build(hh * math.sqrt(maxPixels / px) * 0.995);
  // أقصى ضلع 4096: كروت شاشة كتير مبتقدرش تعمل صورة أكبر من كده (بتطلع الصورة بايظة/مشوشة)
  for (var k = 0; k < 4 && math.max(l.w, l.h) > maxSide; k++) {
    final cur = l.tiles.isEmpty ? hh : l.tiles.first.h.toDouble();
    l = build(cur * maxSide / math.max(l.w, l.h) * 0.99);
  }
  return l;
}

/// نتيجة قراءة كل الباتشات مع بعض.
class BatchMergeRead {
  final String? count, total; // null = في باتش مش واضح (الخانات تفضل فاضية)
  final int slips; // عدد أوراق الباتش كلها (صورة ممكن يبقى فيها أكتر من ورقة)
  final String detail; // «العدد a + b - الإجمالي x + y»
  final List<int> unclear; // أرقام الباتشات (1..n) اللي متقرتش كويس
  const BatchMergeRead(this.count, this.total, this.slips, this.detail, this.unclear);
}

/// بيجمع قراءة كل صورة باتش (كل صورة اتقرت لوحدها بنفس قراءة الباتش العادية، فلو فيها
/// كذا ورقة اتقسمت واتجمعت جوه). كله أو مفيش: أي صورة مش واضحة ← العدد والإجمالي فاضيين.
BatchMergeRead combineBatchPhotos(List<BatchOcr?> rs) {
  final unclear = <int>[];
  final cs = <String>[], ts = <String>[];
  for (var i = 0; i < rs.length; i++) {
    final r = rs[i];
    if (r == null || r.count == null || r.total == null || r.missing > 0) {
      unclear.add(i + 1);
      continue;
    }
    if (r.sheetCounts.isNotEmpty && r.sheetCounts.length == r.sheetTotals.length) {
      cs.addAll(r.sheetCounts);
      ts.addAll(r.sheetTotals);
    } else {
      cs.add(r.count!);
      ts.add(r.total!);
    }
  }
  final detail = cs.isEmpty ? '' : 'العدد ${cs.join(' + ')} - الإجمالي ${ts.join(' + ')}';
  if (unclear.isNotEmpty || cs.isEmpty) {
    return BatchMergeRead(null, null, cs.length, detail, unclear.isEmpty ? [for (var i = 0; i < rs.length; i++) i + 1] : unclear);
  }
  var n = 0, cents = 0;
  for (var i = 0; i < cs.length; i++) {
    n += int.parse(cs[i]);
    cents += (double.parse(ts[i]) * 100).round();
  }
  return BatchMergeRead('$n', (cents / 100).toStringAsFixed(2), cs.length, detail, const []);
}

/// ملاحظة الشاشة لما يكون في أكتر من صورة باتش (نفس صياغة قراءة كذا ورقة في صورة واحدة).
String batchMergeNote(BatchMergeRead m) {
  if (m.unclear.isNotEmpty) {
    return 'الباتش رقم ${m.unclear.join('، ')} مش واضح في الصورة — اكتب الأرقام بإيدك وراجعهم من الصورة';
  }
  return 'اتقرا ${m.slips} أوراق باتش في الصورة واتجمعوا (${m.detail}). راجع القيم قبل الإرسال';
}

/// تنبيهات بين الباتشات وبعض (تنبيه بس، مبيمنعش الإرسال):
/// نفس رقم الباتش متصور مرتين، ماكينات مختلفة، تواريخ مختلفة.
List<String> batchMergeWarnings(List<BatchOcr?> rs) {
  final w = <String>[];
  final seen = <String, List<int>>{};
  for (var i = 0; i < rs.length; i++) {
    final r = rs[i];
    if (r == null) continue;
    for (final no in r.batchNos) {
      seen.putIfAbsent(no, () => []).add(i + 1);
    }
  }
  seen.forEach((no, at) {
    if (at.length > 1) w.add('نفس الباتش (رقم $no) متصور مرتين: باتش ${at.join(' و ')}');
  });
  final tidSets = <int, Set<String>>{};
  for (var i = 0; i < rs.length; i++) {
    final t = {for (final x in rs[i]?.tids ?? const <String>[]) if (x.startsWith('50')) x};
    if (t.isNotEmpty) tidSets[i + 1] = t;
  }
  var diffTid = false;
  final ks = tidSets.keys.toList();
  for (var a = 0; a < ks.length && !diffTid; a++) {
    for (var b = a + 1; b < ks.length; b++) {
      if (tidSets[ks[a]]!.intersection(tidSets[ks[b]]!).isEmpty) {
        diffTid = true;
        break;
      }
    }
  }
  if (diffTid) {
    w.add('الباتشات من ماكينات مختلفة (${[for (final k in ks) 'باتش $k: ${tidSets[k]!.join('/')}'].join('، ')})');
  }
  final dates = <int, String>{
    for (var i = 0; i < rs.length; i++)
      if (rs[i]?.receiptDate != null) i + 1: rs[i]!.receiptDate!,
  };
  if (dates.values.toSet().length > 1) {
    w.add('تواريخ الباتشات مختلفة (${[for (final e in dates.entries) 'باتش ${e.key}: ${e.value}'].join('، ')})');
  }
  return w;
}

/// ترتيب تلقائي برقم الباتش (أصغر رقم الأول). null = مش كل الباتشات رقمها اتقرا (نسيب الترتيب).
List<int>? batchMergeOrder(List<BatchOcr?> rs) {
  final keys = <int>[];
  for (final r in rs) {
    final nos = r?.batchNos ?? const <String>[];
    if (nos.isEmpty) return null;
    keys.add(nos.map(int.parse).reduce(math.min));
  }
  final idx = [for (var i = 0; i < rs.length; i++) i];
  idx.sort((a, b) {
    final c = keys[a].compareTo(keys[b]);
    return c != 0 ? c : a.compareTo(b);
  });
  return idx;
}

/// تحذيرات كل صورة باتش (نفس تحذيرات الباتش العادي) متجمّعة: نفس الرسالة لكذا باتش بتظهر مرة واحدة.
List<String> groupPartWarnings(List<List<String>> per) {
  final order = <String>[];
  final at = <String, List<int>>{};
  for (var i = 0; i < per.length; i++) {
    for (final m in per[i]) {
      if (!at.containsKey(m)) order.add(m);
      at.putIfAbsent(m, () => []).add(i + 1);
    }
  }
  return [for (final m in order) 'باتش ${at[m]!.join('، ')}: $m'];
}
// <<< BATCHPARTS

String batchCaption(Session s, BatchInfo i) => [
      'الاسم: ${s.name}',
      'الوحده : ${s.unit.name}',
      if (s.building != null) 'اسم المبني : ${s.building}',
      'عدد المعاملات : ${i.count}',
      'عدد القروش الفاصله: ${i.piasters}',
      'عدد المعاملات المجمعه : ${i.collected}',
      'الاجمالي: ${i.total}',
    ].join('\n');

Future<BatchInfo?> askBatchInfo(BuildContext context, String img, Session s) async {
  final p = await SharedPreferences.getInstance();
  final init = BatchInfo(p.getString('bi_count') ?? '', p.getString('bi_pi') ?? '',
      p.getString('bi_col') ?? '', p.getString('bi_total') ?? '');
  if (!context.mounted) return null;
  final r = await Navigator.of(context).push<BatchInfo>(
    MaterialPageRoute(
      builder: (c) => Directionality(
          textDirection: TextDirection.rtl, child: _BatchInfoSheet(init: init, img: img, session: s)),
    ),
  );
  if (r != null) await rememberBatchInfo(r);
  return r;
}

/// أرقام الباتش الحالي زي ما الموظف كتبها (B3/B4/B5): بتتحفظ وهو بيكتب، وبتفضل بعد القص/الفلتر،
/// وبعد ما أندرويد يقفل التطبيق، ولما الباتش يتفتح تاني من «ملفاتي». الـ OCR مبيكتبش فوقها.
const kBatchTypedKeys = <String>['bt_count', 'bt_pi', 'bt_col', 'bt_total'];

/// null لكل خانة متكتبتش. باتش متبعت قديم (من غير bt_*) بيرجع بالأرقام اللي اتبعتت.
Future<({String? count, String? pi, String? col, String? total})> loadTypedBatchInfo() async {
  final p = await SharedPreferences.getInstance();
  String? g(String k) => p.getString(k);
  final sent = p.getInt('batchSentAt') != null;
  return (
    count: g('bt_count') ?? (sent ? g('bi_count') : null),
    pi: g('bt_pi') ?? (sent ? g('bi_pi') : null),
    col: g('bt_col') ?? (sent ? g('bi_col') : null),
    total: g('bt_total') ?? (sent ? g('bi_total') : null),
  );
}

Future<void> saveTypedBatchInfo({String? count, String? pi, String? col, String? total}) async {
  final p = await SharedPreferences.getInstance();
  Future<void> put(String k, String? v) async {
    if (v != null) await p.setString(k, v);
  }
  await put('bt_count', count);
  await put('bt_pi', pi);
  await put('bt_col', col);
  await put('bt_total', total);
}

Future<void> rememberBatchInfo(BatchInfo r) async {
  final p = await SharedPreferences.getInstance();
  await p.setString('bi_count', r.count);
  await p.setString('bi_pi', r.piasters);
  await p.setString('bi_col', r.collected);
  await p.setString('bi_total', r.total);
}

/// صورة بتتكبّر وتتصغّر بإصبعين، ونقرتين بتكبّر عند مكان النقر (ونقرتين تاني بترجّع).
class _ZoomImage extends StatefulWidget {
  final String path;
  const _ZoomImage({required this.path});
  @override
  State<_ZoomImage> createState() => _ZoomImageState();
}

class _ZoomImageState extends State<_ZoomImage> {
  final _tc = TransformationController();
  Offset _tap = Offset.zero;
  static const _zoom = 2.5;

  @override
  void dispose() {
    _tc.dispose();
    super.dispose();
  }

  void _toggle(Size size) {
    if (_tc.value.getMaxScaleOnAxis() > 1.05) {
      _tc.value = Matrix4.identity();
    } else {
      final tx = (-_tap.dx * (_zoom - 1)).clamp(-size.width * (_zoom - 1), 0.0).toDouble();
      final ty = (-_tap.dy * (_zoom - 1)).clamp(-size.height * (_zoom - 1), 0.0).toDouble();
      _tc.value = Matrix4(_zoom, 0, 0, 0, 0, _zoom, 0, 0, 0, 0, 1, 0, tx, ty, 0, 1);
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (ctx, cons) {
        final size = Size(cons.maxWidth, cons.maxHeight);
        return Container(
          color: Colors.black,
          child: Stack(fit: StackFit.expand, children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onDoubleTapDown: (d) => _tap = d.localPosition,
              onDoubleTap: () => _toggle(size),
              child: InteractiveViewer(
                transformationController: _tc,
                minScale: 1,
                maxScale: 8,
                child: Center(
                  child: Image.file(
                    File(widget.path),
                    fit: BoxFit.contain,
                    cacheWidth: 2200,
                    filterQuality: FilterQuality.medium,
                    errorBuilder: (_, __, ___) =>
                        const Center(child: Text('تعذر عرض الصورة', style: TextStyle(color: Colors.white))),
                  ),
                ),
              ),
            ),
            const Positioned(
              left: 0,
              right: 0,
              bottom: 4,
              child: IgnorePointer(
                child: Text('إصبعين للتكبير والتصغير - نقرتين للتقريب',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54, fontSize: 11)),
              ),
            ),
          ]),
        );
      });
}

class _BatchInfoSheet extends StatefulWidget {
  final BatchInfo init;
  final String img;
  final Session session;
  const _BatchInfoSheet({required this.init, required this.img, required this.session});
  @override
  State<_BatchInfoSheet> createState() => _BatchInfoSheetState();
}

class _BatchInfoSheetState extends State<_BatchInfoSheet> {
  late final c1 = TextEditingController(); // New photo: never prefill an old count.
  late final c2 =
      TextEditingController(text: widget.init.piasters.isEmpty ? '0' : widget.init.piasters);
  late final c3 =
      TextEditingController(text: widget.init.collected.isEmpty ? '0' : widget.init.collected);
  late final c4 = TextEditingController(); // New photo: never prefill an old total.
  String? err;
  bool reading = true, d1 = false, d4 = false;
  String? note;
  List<String> alerts = const [];
  String? sysImg; // صورة السيستم المرفقة بالباتش (إجباري قبل الإرسال)
  bool sysBusy = false;
  String? sysWarn; // تنبيه بس: الترمنل في صورة السيستم مختلف عن الوحدة المختارة (مبيمنعش الإرسال)

  @override
  void initState() {
    super.initState();
    _restoreTyped().whenComplete(_ocr); // الأرقام المحفوظة الأول، وبعدها الـ OCR (مبيكتبش فوقها)
    Store.systemPhoto().then((s) {
      if (mounted && s != null) {
        setState(() => sysImg = s);
        _checkSysTid(s);
      }
    });
  }

  /// تصوير أو اختيار صورة السيستم: بتتحفظ زي ما هي من غير فلاتر ولا دمج.
  /// الضغطة التانية على نفس الزرار بتبدّل الصورة (إعادة التصوير).
  Future<void> _pickSystem(ImageSource src) async {
    if (sysBusy) return;
    setState(() => sysBusy = true);
    try {
      // B2: لو أندرويد قفل التطبيق في كاميرا النظام، الصورة بترجع كصورة سيستم (مش باتش جديد)
      await markPickTarget('system');
      final XFile? x;
      try {
        x = await ImagePicker().pickImage(source: src); // الأصل زي ما اتصور
      } finally {
        await clearPickTarget();
      }
      if (x == null || !mounted) return;
      final dest =
          '${(await Store.dir()).path}/system_${DateTime.now().microsecondsSinceEpoch}.jpg';
      await File(x.path).copy(dest);
      await Store.setSystemPhoto(dest);
      if (mounted) {
        setState(() {
          sysImg = dest;
          sysWarn = null;
        });
        _checkSysTid(dest); // في الخلفية: مبيأخرش التصوير
      }
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) setState(() => sysBusy = false);
    }
  }

  /// قراءة رقم الترمنل من صورة السيستم في الخلفية ومقارنته بالوحدة المختارة. تنبيه بس.
  Future<void> _checkSysTid(String path) async {
    try {
      final lines = await _ocrLinesOf(path).timeout(const Duration(seconds: 20));
      final tids = sysPhotoTids(lines.map((l) => l.text).join('\n'));
      if (!mounted || sysImg != path) return;
      final w = sysTidWarning(tids, widget.session.unit, AppData.units);
      AppLog.i('sys tid read=${tids.join(',')} unit=${widget.session.unit.tid} warn=${w != null}');
      if (w != null) HapticFeedback.vibrate();
      unawaited(Store.setSysTidWarn(path, w)); // B8: التنبيه بيتكرر تاني قبل الإرسال
      setState(() => sysWarn = w);
    } catch (e) {
      AppLog.i('sys tid ocr failed: $e');
      // M2/F9: الفحص مخلصش (مهلة/خطأ): ملاحظة بس، مش تنبيه ومبتوقفش الإرسال
      if (mounted && sysImg == path && sysWarn == null) {
        setState(() => sysWarn = kSysTidUnread);
      }
    }
  }

  void _previewSystem() {
    final s = sysImg;
    if (s == null) return;
    Navigator.push(context,
        MaterialPageRoute(builder: (_) => ZoomPage(child: Image.file(File(s)))));
  }

  bool _restored = false;
  Timer? _saveT;

  Future<void> _restoreTyped() async {
    try {
      final t = await loadTypedBatchInfo();
      if (!mounted) return;
      setState(() {
        if (t.count != null && t.count!.isNotEmpty) {
          c1.text = t.count!;
          d1 = true;
          _restored = true;
        }
        if (t.total != null && t.total!.isNotEmpty) {
          c4.text = t.total!;
          d4 = true;
          _restored = true;
        }
        if (t.pi != null) c2.text = t.pi!;
        if (t.col != null) c3.text = t.col!;
      });
    } catch (e, st) {
      AppLog.e('batch.restoreTyped', e, st);
    }
  }

  /// بيحفظ اللي الموظف كتبه بس (العدد والإجمالي لو كتبهم بإيده، والقروش والمجمعة).
  void _saveSoon() {
    _saveT?.cancel();
    _saveT = Timer(const Duration(milliseconds: 400), () {
      saveTypedBatchInfo(
          count: d1 ? c1.text : null, pi: c2.text, col: c3.text, total: d4 ? c4.text : null);
    });
  }

  Future<void> _ocr() async {
    BatchOcr? r;
    try {
      r = await readBatchInfo(widget.img).timeout(const Duration(seconds: 25));
    } catch (e) {
      AppLog.i('batch ocr failed: $e');
    }
    if (!mounted) return;
    final ws = r == null ? const <String>[] : batchOcrWarnings(r, widget.session);
    if (ws.isNotEmpty) HapticFeedback.vibrate();
    setState(() {
      reading = false;
      alerts = ws;
      if (!d1) c1.text = r?.count ?? ''; // Failed/ambiguous read must stay empty.
      if (!d4) c4.text = r?.total ?? '';
      if (r?.count == null && r?.total == null) {
        note = 'معرفتش أقرا الأرقام من الصورة، اكتبها بإيدك';
      } else if (r?.count == null || r?.total == null) {
        note = 'اتقرا جزء بس من الصورة، كمّل الباقي وراجع القيم';
      } else if ((r?.missing ?? 0) > 0) {
        note = 'في ورقة باتش مش واضحة في الصورة، الإجمالي والعدد ممكن يكونوا ناقصين. راجعهم من الصورة';
      } else if ((r?.parts ?? 1) > 1) {
        note = 'اتقرا ${r!.parts} أوراق باتش في الصورة واتجمعوا (${r!.detail}). راجع القيم قبل الإرسال';
      } else {
        note = 'اتقرا من الصورة، راجع القيم قبل الإرسال';
      }
      if (_restored) note = 'الأرقام اللي كتبتها قبل كده اترجعت. راجعها قبل الإرسال';
    });
  }

  @override
  void dispose() {
    c1.dispose();
    c2.dispose();
    c3.dispose();
    _saveT?.cancel();
    if (d1 || d4) {
      // آخر حاجة اتكتبت قبل ما الشاشة تتقفل
      saveTypedBatchInfo(count: d1 ? c1.text : null, pi: c2.text, col: c3.text, total: d4 ? c4.text : null);
    }
    c4.dispose();
    super.dispose();
  }

  Future<void> _ok() async {
    if (sysImg == null) {
      return setState(() => err = 'صوّر أو اختار صورة السيستم الأول');
    }
    final count = _digits(c1.text), pi = _digits(c2.text);
    final col = _digits(c3.text), tot = _digits(c4.text);
    bool isInt(String s) => RegExp(r'^\d+$').hasMatch(s);
    if (!isInt(count)) return setState(() => err = 'اكتب عدد المعاملات (أرقام بس)');
    if (pi.isNotEmpty && !isInt(pi)) {
      return setState(() => err = 'عدد القروش الفاصلة لازم يكون رقم');
    }
    if (col.isNotEmpty && !isInt(col)) {
      return setState(() => err = 'عدد المعاملات المجمعة لازم يكون رقم');
    }
    final t = double.tryParse(tot);
    if (t == null || t < 0) return setState(() => err = 'اكتب الإجمالي صح (مثال 28107.19)');
    if (alerts.isNotEmpty) {
      final go = await confirmWarnings(context, alerts, title: 'تنبيه في ورقة الباتش', go: 'متابعة برضه');
      if (!go || !mounted) return;
    }
    Navigator.pop(
        context,
        BatchInfo('${int.parse(count)}', pi.isEmpty ? '0' : '${int.parse(pi)}',
            col.isEmpty ? '0' : '${int.parse(col)}', t.toStringAsFixed(2)));
  }

  Widget _f(TextEditingController c, String label,
          {bool dec = false, bool selectAll = false, VoidCallback? onEdit}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: c,
          onChanged: onEdit == null ? null : (_) => onEdit(),
          // الخانة اللي قيمتها 0 تتحدد كلها أول ما تدوس عليها، فأي رقم بتكتبه يحل محل الصفر
          onTap: selectAll
              ? () => c.selection = TextSelection(baseOffset: 0, extentOffset: c.text.length)
              : null,
          keyboardType: TextInputType.numberWithOptions(decimal: dec),
          decoration: InputDecoration(labelText: label, border: kFieldBorder),
        ),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('بيانات الباتش')),
        body: LayoutBuilder(builder: (ctx, cons) {
          // الصورة فوق (قابلة للتكبير) والخانات تحتها ظاهرة طول الوقت
          return Column(children: [
            Expanded(child: _ZoomImage(path: widget.img)),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: cons.maxHeight * 0.6),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                child: SafeArea(
                  top: false,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    if (reading)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 10),
                        child: Row(children: [
                          SizedBox(
                              width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                          SizedBox(width: 10),
                          Expanded(child: Text('جاري قراءة الأرقام من صورة الباتش...')),
                        ]),
                      )
                    else if (note != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(note!, style: const TextStyle(color: Colors.grey, fontSize: 13)),
                      ),
                    if (alerts.isNotEmpty)
                      Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.red.withAlpha(28),
                          border: Border.all(color: Colors.redAccent.withAlpha(170)),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final a in alerts)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 4),
                                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  const Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 17),
                                  const SizedBox(width: 6),
                                  Expanded(child: Text(a, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600))),
                                ]),
                              ),
                          ],
                        ),
                      ),
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Expanded(child: _f(c1, 'عدد المعاملات', onEdit: () {
                        d1 = true;
                        _saveSoon();
                      })),
                      const SizedBox(width: 10),
                      Expanded(child: _f(c4, 'الإجمالي', dec: true, onEdit: () {
                        d4 = true;
                        _saveSoon();
                      })),
                    ]),
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Expanded(child: _f(c2, 'القروش الفاصلة', selectAll: true, onEdit: _saveSoon)),
                      const SizedBox(width: 10),
                      Expanded(child: _f(c3, 'المعاملات المجمعة', selectAll: true, onEdit: _saveSoon)),
                    ]),
                    Row(children: [
                      Expanded(
                          child: OutlinedButton.icon(
                        onPressed: sysBusy ? null : () => _pickSystem(ImageSource.camera),
                        icon: const Icon(Icons.add_a_photo_rounded, size: 18),
                        label: const Text('صوّر السيستم',
                            style: TextStyle(fontSize: 12.5)),
                      )),
                      const SizedBox(width: 8),
                      Expanded(
                          child: OutlinedButton.icon(
                        onPressed: sysBusy ? null : () => _pickSystem(ImageSource.gallery),
                        icon: const Icon(Icons.photo_library_rounded, size: 18),
                        label: const Text('معرض'),
                      )),
                      const SizedBox(width: 8),
                      Expanded(
                          child: OutlinedButton.icon(
                        onPressed: sysImg == null || sysBusy ? null : _previewSystem,
                        icon: const Icon(Icons.visibility_rounded, size: 18),
                        label: Text(sysImg == null ? 'معاينة' : '✓ معاينة'),
                      )),
                    ]),
                    if (sysWarn != null)
                      Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(top: 8),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.orange.withAlpha(30),
                          border: Border.all(color: Colors.orange.withAlpha(190)),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          const Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 18),
                          const SizedBox(width: 6),
                          Expanded(
                              child: Text(sysWarn!,
                                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600))),
                        ]),
                      ),
                    const SizedBox(height: 10),
                    if (err != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(err!, style: const TextStyle(color: Colors.red)),
                      ),
                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: FilledButton(
                          onPressed: sysImg == null ? null : _ok,
                          child: const Text('متابعة للإرسال')),
                    ),
                  ]),
                ),
              ),
            ),
          ]);
        }),
      );
}

// =====================================================================
//  تنبيه قبل الإرسال
// =====================================================================

/// بيعرض دايلوج تحميل أثناء تنفيذ [job] وبيقفله لما يخلص.
Future<T> _runWithProgress<T>(BuildContext context, String text, Future<T> Function() job) async {
  final nav = Navigator.of(context, rootNavigator: true);
  unawaited(showDialog<void>(
    context: context,
    barrierDismissible: false,
    useRootNavigator: true,
    builder: (_) => Directionality(
      textDirection: TextDirection.rtl,
      child: PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(children: [
            const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
            const SizedBox(width: 16),
            Expanded(child: Text(text)),
          ]),
        ),
      ),
    ),
  ));
  try {
    return await job();
  } finally {
    nav.pop();
  }
}

/// لو فيه تحذيرات يعرضها ويسأل: نكمل ولا نرجع. من غير تحذيرات بيكمّل علطول.
/// الخروج بالضغط بره الدايلوج = رجوع (آمن).
Future<bool> confirmWarnings(BuildContext context, List<String> warnings,
    {String title = 'راجع قبل الإرسال', String go = 'ابعت برضه'}) async {
  if (warnings.isEmpty) return true;
  final r = await showDialog<bool>(
    context: context,
    builder: (c) => Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: Row(children: [
          const Icon(Icons.warning_amber_rounded, color: Colors.orange),
          const SizedBox(width: 8),
          Expanded(child: Text(title)),
        ]),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final w in warnings)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 2),
                    child: Icon(Icons.circle, size: 8, color: Colors.orange),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(w)),
                ]),
              ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('رجوع')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(go)),
        ],
      ),
    ),
  );
  return r ?? false;
}

/// فحص الباتش قبل الإرسال. بيرجّع true لو نكمل.
Future<bool> preSendCheckBatch(BuildContext context, Session s, String img) async {
  if (!File(img).existsSync()) {
    snack(context, 'صورة الباتش مش موجودة');
    return false;
  }
  final w = <String>[];
  try {
    final q = await _runWithProgress<String?>(context, 'بنراجع صورة الباتش...', () => qualityWarning(img));
    if (q != null) w.add('صورة الباتش: $q');
    if (await Store.noTag(img)) w.add('ورقة البيانات (الاسم والوحدة) مخفية في صورة الباتش');
    if (await Store.batchSentToday(s.unit.tid)) {
      w.add('الباتش بتاع الماكينة دي اتبعت النهارده قبل كده. لو بتبعت نسخة معدّلة تمام، غير كده اتأكد إنه مش مكرر');
    }
    final sys = await Store.systemPhoto();
    if (sys != null) {
      final tw = await Store.sysTidWarn(sys);
      if (tw != null) w.add('صورة السيستم: $tw'); // B8: تنبيه بس، "كمّل" بيبعت عادي
    }
  } catch (e, st) {
    AppLog.e('preSendCheckBatch', e, st);
  }
  if (!context.mounted) return false;
  return confirmWarnings(context, w);
}

/// فحص إيصالات الدفع قبل الإرسال. بيرجّع true لو نكمل.
Future<bool> preSendCheckReceipts(BuildContext context, Session s, List<String> imgs) async {
  final w = <String>[];
  try {
    final blur = <String, List<int>>{};
    final hidden = <int>[];
    await _runWithProgress<void>(context, 'بنراجع الإيصالات...', () async {
      for (var i = 0; i < imgs.length; i++) {
        final q = await qualityWarning(imgs[i], sheet: true);
        if (q != null) blur.putIfAbsent(q, () => []).add(i + 1);
        if (await Store.noTag(imgs[i])) hidden.add(i + 1);
        await Future<void>.delayed(Duration.zero); // عشان الدايلوج يفضل بيتحرك
      }
    });
    blur.forEach((msg, nums) => w.add('صفحة ${nums.join('، ')}: $msg'));
    if (hidden.isNotEmpty) {
      w.add('إيصال رقم ${hidden.join('، ')}: من غير ورقة البيانات (الاسم والوحدة)');
    }
    if (await Store.flag('receipts')) {
      w.add('إيصالات الدفع اتبعتت النهارده قبل كده. لو بتبعت نسخة معدّلة تمام، غير كده اتأكد إنها مش مكررة');
    }
  } catch (e, st) {
    AppLog.e('preSendCheckReceipts', e, st);
  }
  if (!context.mounted) return false;
  return confirmWarnings(context, w);
}

Future<bool> sendBatchFile(BuildContext context, Session s, String img, {BatchInfo? info}) async {
  if (info != null) {
    await rememberBatchInfo(info);
  } else {
    info = await askBatchInfo(context, img, s);
  }
  if (info == null || !context.mounted) return false;
  final caption = batchCaption(s, info);
  Store.working++;
  File out;
  try {
    final bytes = await composeBatch(img, s);
    out = File('${(await Store.dir()).path}/${s.batchName}.jpg');
    await out.writeAsBytes(bytes, flush: true);
  } finally {
    Store.working--;
  }
  if (!context.mounted) return false;
  final sys = await Store.systemPhoto();
  // نسخ مضبوطة لواتساب: الباتش بتحسين مستند، وصورة السيستم تصغير جيد فقط (زي ما اتصورت) + شريط تحتها
  // بالجودة الكاملة من غير تصغير؛ لو التجهيز فشل مبنبعتش حاجة تانية بدالها، والملفات المحفوظة زي ما هي
  final String outShare;
  final String? sysShare;
  try {
    outShare = await waShareCopy(out.path, enhance: true, fullRes: true);
    // صورة السيستم + شريط A2R SYS تحتها (الترمنل وكود الوحدة) علشان POS2 يعرف الماكينة صح
    sysShare = sys == null ? null : await sysShareCopy(sys, s);
  } catch (e) {
    if (context.mounted) {
      snack(context, 'ما اتبعتش حاجة: تجهيز الصورة بالجودة الكاملة فشل (${errText(e)}). الملفات المحفوظة زي ما هي');
    }
    return false;
  }
  // صورة السيستم الأول والباتش آخر صورة: واتساب بيحط الوصف تحت آخر صورة في الاختيار
  final ok = await shareFiles(context, [if (sysShare != null) sysShare, outShare],
      text: caption);
  if (ok) {
    await Store.afterBatchSent(s.unit.tid);
    await Store.addLog(s, 'batch', 'عدد المعاملات ${info.count} - الإجمالي ${info.total}');
  }
  return ok;
}

// =====================================================================
//  عناصر العرض
// =====================================================================

class TaggedImage extends StatelessWidget {
  final String path;
  final Tag tag;
  final TagPos pos;
  final double? aspect;
  final ValueChanged<TagPos>? onChanged;
  final bool showTag;
  final double zoom;
  const TaggedImage(
      {super.key,
      required this.path,
      required this.tag,
      required this.pos,
      this.aspect,
      this.onChanged,
      this.showTag = true,
      this.zoom = 1});

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (ctx, cons) {
        var cw = cons.maxWidth;
        double? ch;
        if (aspect != null) {
          ch = cw * aspect!;
          if (cons.hasBoundedHeight && ch > cons.maxHeight) {
            ch = cons.maxHeight;
            cw = ch / aspect!;
          }
        }
        final dw = cw * pos.s;
        final dh = dw * tag.h / tag.w;
        Widget t = Image.memory(tag.png,
            width: dw, height: dh, fit: BoxFit.fill, gaplessPlayback: true);
        if (onChanged != null) {
          t = _TagDrag(
            pos: pos,
            cw: cw,
            maxCy: aspect ?? 3,
            zoom: zoom,
            onChanged: onChanged!,
            child: DecoratedBox(
                decoration: BoxDecoration(border: Border.all(color: Colors.blue, width: 2)),
                child: t),
          );
        }
        Widget err(BuildContext _, Object __, StackTrace? ___) =>
            const Center(child: Text('تعذر عرض الصورة'));
        final img = ch != null
            ? Image.file(File(path),
                width: cw, height: ch, fit: BoxFit.fill, cacheWidth: 1000, errorBuilder: err)
            : Image.file(File(path),
                width: cw, fit: BoxFit.fitWidth, cacheWidth: 1000, errorBuilder: err);
        final stack = Stack(clipBehavior: Clip.hardEdge, children: [
          img,
          if (showTag)
            Positioned(
                left: pos.cx * cw - dw / 2,
                top: pos.cy * cw - dh / 2,
                width: dw,
                height: dh,
                child: t),
        ]);
        return Center(
            child: ch != null
                ? SizedBox(width: cw, height: ch, child: stack)
                : SizedBox(width: cw, child: stack));
      });
}

class _TagDrag extends StatefulWidget {
  final TagPos pos;
  final double cw, maxCy;
  final double zoom; // تكبير العرض (محفوظ للتوافق: فلتر الحركة بيتحول لإحداثيات الورقة تلقائياً)
  final ValueChanged<TagPos> onChanged;
  final Widget child;
  const _TagDrag(
      {required this.pos,
      required this.cw,
      required this.maxCy,
      required this.onChanged,
      required this.child,
      this.zoom = 1});
  @override
  State<_TagDrag> createState() => _TagDragState();
}

class _TagDragState extends State<_TagDrag> {
  double startS = 0.3;

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onScaleStart: (_) => startS = widget.pos.s,
        onScaleUpdate: (d) {
          final p = widget.pos;
          final s = (startS * d.scale).clamp(kTagMinScale, 1.0).toDouble();
          final cx = (p.cx + d.focalPointDelta.dx / widget.cw).clamp(0.0, 1.0).toDouble();
          final cy =
              (p.cy + d.focalPointDelta.dy / widget.cw).clamp(0.0, widget.maxCy).toDouble();
          widget.onChanged(TagPos(cx, cy, s));
        },
        child: widget.child,
      );
}

/// شاشة استخراج النص: تقرأ نص الصورة بالـ OCR (أول مرة بس، بعدين من الكاش) وتعرضه للنسخ أو المشاركة.
Future<void> showOcrTextSheet(BuildContext context, String path,
    {String title = 'النص المستخرج'}) async {
  var text = await Store.ocrText(path);
  if (text == null && context.mounted) {
    text = await _runWithProgress(context, 'بنقرأ النص من الصورة…', () async {
      final t = (await readAllTextRows(path)).join('\n');
      await Store.setOcrText(path, t);
      return t;
    });
  }
  if (!context.mounted || text == null) return;
  final display = text.trim().isEmpty ? 'مفيش نص مقروء في الصورة دي' : text;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Flexible(
            child: SingleChildScrollView(
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: SelectableText(display, textDirection: TextDirection.ltr),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
              child: FilledButton.tonalIcon(
                icon: const Icon(Icons.copy_rounded),
                label: const Text('نسخ'),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: text!));
                  if (ctx.mounted) Navigator.pop(ctx);
                  if (context.mounted) snack(context, 'النص اتنسخ');
                },
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton.icon(
                icon: const Icon(Icons.share_rounded),
                label: const Text('مشاركة'),
                onPressed: () => Share.share(text!),
              ),
            ),
          ]),
        ]),
      ),
    ),
  );
}

/// عارض صورة بالتكبير (نقرتين/قرصة). لو [pages] فيها أكتر من صورة،
/// السحب بصباع يمين وشمال بيفتح باقي صور الملف (والتكبير شغال على كل صورة).
class ZoomPage extends StatefulWidget {
  final Widget child;
  final List<Widget>? pages; // كل صور الملف بالترتيب (اختياري)
  final int initialIndex;
  /// معاينة حية (صفحات الإيصالات): الصفحة بتتبني من الحالة الحالية كل مرة،
  /// فأي تغيير من أدوات الصفحة (ورقة/تعديل/مسح) يبان فيها على طول.
  final Widget Function(int index)? pageBuilder;
  final int Function()? livePageCount;
  /// أدوات الصفحة تحت الصفحة المفتوحة (نفس أدوات كارت الصفحة بره).
  /// refresh: يعيد بناء المعاينة بعد أي تغيير، ولو مفيش صفحات بيقفلها.
  final Widget Function(BuildContext context, int index, VoidCallback refresh)?
      bottomBarBuilder;
  const ZoomPage(
      {super.key,
      required this.child,
      this.pages,
      this.initialIndex = 0,
      this.pageBuilder,
      this.livePageCount,
      this.bottomBarBuilder});
  @override
  State<ZoomPage> createState() => _ZoomPageState();
}

class _ZoomPageState extends State<ZoomPage> {
  late final PageController _pc;
  late int _idx;

  int get _count => widget.livePageCount?.call() ?? widget.pages?.length ?? 1;

  /// بعد تغيير من أدوات الصفحة: المعاينة تتحدّث، ولو الصفحات خلصت تتقفل
  /// وترجع للقايمة (رسالة التراجع عن المسح بتفضل ظاهرة هناك).
  void _refresh() {
    if (!mounted) return;
    final n = _count;
    if (n <= 0) {
      Navigator.of(context).pop();
      return;
    }
    final target = _idx.clamp(0, n - 1);
    setState(() => _idx = target);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _pc.hasClients && (_pc.page?.round() ?? target) != target) {
        _pc.jumpToPage(target);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    final n = _count;
    _idx = n <= 0 ? 0 : widget.initialIndex.clamp(0, n - 1);
    _pc = PageController(initialPage: _idx);
  }

  @override
  void dispose() {
    _pc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pages = widget.pages;
    final count = _count;
    final idx = count <= 0 ? 0 : _idx.clamp(0, count - 1);
    final live = widget.pageBuilder != null;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: count > 0 && (count > 1 || live)
            ? Text('${idx + 1} / $count', textDirection: TextDirection.ltr)
            : null,
      ),
      body: count <= 0
          ? const SizedBox.shrink()
          : (count > 1 || live)
              ? PageView.builder(
                  controller: _pc,
                  itemCount: count,
                  onPageChanged: (i) => setState(() => _idx = i),
                  itemBuilder: (_, i) => _ZoomChild(
                      child: widget.pageBuilder?.call(i) ?? pages![i]),
                )
              : _ZoomChild(child: widget.child),
      bottomNavigationBar: widget.bottomBarBuilder == null || count <= 0
          ? null
          : SafeArea(
              child: Container(
                  color: Colors.black,
                  child: widget.bottomBarBuilder!(context, idx, _refresh))),
    );
  }
}

class _ZoomChild extends StatefulWidget {
  final Widget child;
  const _ZoomChild({required this.child});
  @override
  State<_ZoomChild> createState() => _ZoomChildState();
}

class _ZoomChildState extends State<_ZoomChild> {
  final _tc = TransformationController();
  Offset _tap = Offset.zero;
  bool _zoomed = false; // متكبرة: السحب بيحرّك الصورة، طبيعية: السحب بيقلّب صور الملف
  static const _zoom = 2.5;

  @override
  void dispose() {
    _tc.dispose();
    super.dispose();
  }

  /// نقرتين: لو متكبرة ترجع للحجم الطبيعي، ولو طبيعية تكبّر عند مكان النقر.
  void _toggle() {
    if (_tc.value.getMaxScaleOnAxis() > 1.05) {
      _tc.value = Matrix4.identity();
      setState(() => _zoomed = false);
    } else {
      final tx = -_tap.dx * (_zoom - 1), ty = -_tap.dy * (_zoom - 1);
      _tc.value = Matrix4(_zoom, 0, 0, 0, 0, _zoom, 0, 0, 0, 0, 1, 0, tx, ty, 0, 1);
      setState(() => _zoomed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, cons) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTapDown: (d) => _tap = d.localPosition,
        onDoubleTap: _toggle,
        child: InteractiveViewer(
          transformationController: _tc,
          minScale: 1,
          maxScale: 6,
          panEnabled: _zoomed,
          onInteractionUpdate: (_) {
            final z = _tc.value.getMaxScaleOnAxis() > 1.05;
            if (z != _zoomed) setState(() => _zoomed = z);
          },
          // الصفحة كلها باينة من غير قص: تتظبط على عرض الشاشة وطولها
          child: SizedBox(
            width: cons.maxWidth,
            height: cons.maxHeight,
            child: FittedBox(fit: BoxFit.contain, child: SizedBox(width: cons.maxWidth, child: widget.child)),
          ),
        ),
      );
    });
  }
}

class ReceiptPreview extends StatelessWidget {
  final String path;
  final Tag tag;
  final int cacheWidth;
  final bool showTag;
  final bool bottom; // الشريط تحت الصورة بدل فوقها
  /// لو متحدد: الورقة بنسبة من عرض الصورة (زي ما بتتركب في الباتش) وملزوقة في الصورة،
  /// والـ tag بيكون نسخة مرجعية بتتكبّر وتتصغّر فوراً من غير إعادة رسم.
  final double? bandScale;
  const ReceiptPreview(
      {super.key,
      required this.path,
      required this.tag,
      this.cacheWidth = kMaxSide,
      this.showTag = true,
      this.bottom = false,
      this.bandScale});
  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (ctx, cons) {
        final k = bandScale;
        final full = cons.maxWidth;
        // عرض الصورة نفسها: لو الورقة أعرض من الصورة (k > 1) الصورة بتتوسّط بهوامش بيضا
        final cw = k == null ? full : full / math.max(1.0, k);
        Widget errW(BuildContext _, Object __, StackTrace? ___) =>
            const SizedBox(height: 120, child: Center(child: Text('تعذر عرض الصورة')));
        final pic = Image.file(File(path),
            width: cw, fit: BoxFit.fitWidth, cacheWidth: cacheWidth, errorBuilder: errW);
        if (k == null) {
          final band = Container(
            width: cw,
            color: Colors.white,
            padding: EdgeInsets.symmetric(vertical: cw * kBandPad),
            alignment: Alignment.center,
            child: Image.memory(tag.png,
                width: cw * tag.w / 1000, height: cw * tag.h / 1000, fit: BoxFit.fill),
          );
          return Column(
              mainAxisSize: MainAxisSize.min,
              children: bottom ? [pic, if (showTag) band] : [if (showTag) band, pic]);
        }
        final tw = cw * k;
        final th = tw * tag.h / tag.w;
        final pad = cw * kBandPad, gap = cw * kBandGapNear;
        final band = Container(
          width: full,
          color: Colors.white,
          padding: EdgeInsets.only(top: bottom ? gap : pad, bottom: bottom ? pad : gap),
          alignment: Alignment.center,
          child: Image.memory(tag.png,
              width: tw, height: th, fit: BoxFit.fill, gaplessPlayback: true),
        );
        final picBox = Container(
            width: full, color: Colors.white, alignment: Alignment.center, child: pic);
        return Column(
            mainAxisSize: MainAxisSize.min,
            children: bottom
                ? [picBox, if (showTag) band]
                : [if (showTag) band, picBox]);
      });
}

/// تنبيه تحت الشاشة بيختفي لوحده بعد ٣ ثواني. تنبيه واحد بس في المرة:
/// الجديد يبدّل القديم على طول، فمفيش طابور تنبيهات يفضل ظاهر.
void snack(BuildContext context, String m) {
  final messenger = ScaffoldMessenger.of(context);
  messenger.clearSnackBars();
  messenger.showSnackBar(
      SnackBar(content: Text(m), duration: const Duration(seconds: 3)));
}

/// الألوان المتاحة. الشعار أبيض فمحتاج خلفية غامقة (dark) في كل لون.
enum AppPalette { gold, silver, blue }

class Pal {
  final String name;
  final Color seed, accent, dark, mid, bg, onAccent;
  const Pal(this.name, this.seed, this.accent, this.dark, this.mid, this.bg, this.onAccent);
}

const kPalettes = <AppPalette, Pal>{
  AppPalette.gold: Pal('ذهبي', Color(0xFFC9A227), Color(0xFFE3B94A), Color(0xFF15120B),
      Color(0xFF4A3A12), Color(0xFF0D0C09), Color(0xFF15120B)),
  AppPalette.silver: Pal('فضي', Color(0xFF8E9AA8), Color(0xFFD3DAE3), Color(0xFF14171C),
      Color(0xFF3C444F), Color(0xFF0C0D10), Color(0xFF14171C)),
  AppPalette.blue: Pal('أزرق', Color(0xFF0B5FA5), Color(0xFF1EC8A5), Color(0xFF0E131A),
      Color(0xFF0B5FA5), Color(0xFF0A0E13), Colors.white),
};

/// اللون الحالي (الافتراضي ذهبي).
final ValueNotifier<AppPalette> appPalette = ValueNotifier(AppPalette.gold);
Pal get pal => kPalettes[appPalette.value]!;
Color get kAccent => pal.accent;
Color get kBrandDark => pal.dark;

const kFieldBorder = OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(14)));
const kCardShape = RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(18)));

Widget appLogo({double height = 36}) => Image.asset(
      'assets/logo.png',
      height: height,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => Text('A2R',
          style: TextStyle(
              color: Colors.white,
              fontSize: height * 0.8,
              fontWeight: FontWeight.w900,
              letterSpacing: 3)),
    );

// =====================================================================
//  التطبيق
// =====================================================================

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  OpenedFiles.init(); // فتح صورة/PDF من بره («فتح باستخدام»/مشاركة)
  await AppLog.init();
  FlutterError.onError = (d) {
    FlutterError.presentError(d);
    AppLog.e('flutter', d.exception, d.stack);
  };
  ui.PlatformDispatcher.instance.onError = (err, st) {
    AppLog.e('async', err, st);
    return true;
  };
  await AppData.load();
  try {
    appThemeMode.value = _themeOf(await Store.themeSetting());
    appPalette.value = AppPalette.values[await Store.paletteSetting()];
    autoCropMode = await Store.autoCropSetting();
  } catch (_) {}
  try {
    final sp = await SharedPreferences.getInstance();
    if (sp.getBool('apply_guard') == true) {
      await sp.setBool('apply_safe', true);
      await sp.setBool('apply_guard', false);
      AppLog.i('التطبيق اتقفل أثناء حفظ التعديل، اتفعّل الوضع الآمن مؤقتاً');
    } else if (sp.getBool('apply_safe') == true) {
      // نفك الوضع الآمن القديم عشان ميفضلش مقلل الجودة للأبد
      await sp.setBool('apply_safe', false);
    }
    if (sp.getBool('det_guard') == true) {
      await sp.setBool('det_off', true);
      await sp.setBool('det_guard', false);
      AppLog.i('الكشف الأصلي قفل التطبيق المرة اللي فاتت، اتوقف واتحوّل للكشف البسيط');
    }
    gResLevel = (sp.getInt('resLevel') ?? 0).clamp(0, kResLevels.length);
    final t = sp.getInt('scannerFailedAt') ?? 0;
    // B17: كانت بتقفل ماسح جوجل ٣ أيام بعد غلطة واحدة؛ دلوقتي ١٠ دقايق بس وبعدها يتجرّب تاني
    _scannerFailed = DateTime.now().millisecondsSinceEpoch - t < 10 * 60 * 1000;
  } catch (e, st) {
    AppLog.e('main', e, st);
  }
  await stashLostPick();
  String? resume;
  try {
    final sp = await SharedPreferences.getInstance();
    final lp = sp.getString('lostPick');
    if (lp != null && File(lp).existsSync()) resume = sp.getString('pickTarget');
  } catch (e, st) {
    AppLog.e('main.resume', e, st);
  }
  runApp(A2RApp(resumeTarget: resume));
}

ThemeData _theme(Brightness b) {
  final p = pal;
  final dark = b == Brightness.dark;
  final cs = ColorScheme.fromSeed(seedColor: p.seed, brightness: b);
  RoundedRectangleBorder rr(double r) =>
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(r));
  return ThemeData(
    useMaterial3: true,
    colorScheme: cs,
    scaffoldBackgroundColor: dark ? p.bg : null,
    appBarTheme: AppBarTheme(
      backgroundColor: p.dark,
      foregroundColor: Colors.white,
      surfaceTintColor: Colors.transparent,
      centerTitle: true,
      elevation: 0,
      iconTheme: IconThemeData(color: p.accent),
      actionsIconTheme: IconThemeData(color: p.accent),
      titleTextStyle:
          const TextStyle(color: Colors.white, fontSize: 19, fontWeight: FontWeight.bold),
      systemOverlayStyle: SystemUiOverlayStyle.light,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 48),
        shape: rr(14),
        textStyle: const TextStyle(fontWeight: FontWeight.bold),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 46),
        shape: rr(14),
        side: BorderSide(color: dark ? p.accent.withAlpha(120) : cs.outline),
      ),
    ),
    chipTheme: const ChipThemeData(shape: StadiumBorder()),
    snackBarTheme: SnackBarThemeData(behavior: SnackBarBehavior.floating, shape: rr(14)),
    bottomSheetTheme: const BottomSheetThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(26))),
    ),
    dividerTheme: DividerThemeData(color: cs.outlineVariant),
  );
}

/// المظهر: الافتراضي داكن. الإعدادات: 0 داكن، 1 زي النظام، 2 فاتح.
final ValueNotifier<ThemeMode> appThemeMode = ValueNotifier(ThemeMode.dark);

ThemeMode _themeOf(int i) =>
    i == 1 ? ThemeMode.system : (i == 2 ? ThemeMode.light : ThemeMode.dark);

class A2RApp extends StatelessWidget {
  final String? resumeTarget;
  const A2RApp({super.key, this.resumeTarget});
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: Listenable.merge([appThemeMode, appPalette]),
        builder: (_, __) => MaterialApp(
          title: 'A2R',
          debugShowCheckedModeBanner: false,
          theme: _theme(Brightness.light),
          darkTheme: _theme(Brightness.dark),
          themeMode: appThemeMode.value,
          // اللغة حسب لغة التليفون: عربي لو التليفون عربي، وغير كده إنجليزي (واتجاه الشاشة بيتبع اللغة)
          supportedLocales: const [Locale('ar'), Locale('en')],
          localeResolutionCallback: (l, supported) =>
              (l != null && l.languageCode == 'ar') ? const Locale('ar') : const Locale('en'),
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: LoginScreen(resumeTarget: resumeTarget),
        ),
      );
}

class LoginScreen extends StatefulWidget {
  final String? resumeTarget; // 'batch' أو 'receipts' لو التطبيق اتقفل أثناء التصوير
  const LoginScreen({super.key, this.resumeTarget});
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  String? name;
  String? unitName;
  String? building;

  @override
  void initState() {
    super.initState();
    OpenedFiles.signal.addListener(_onOpenedFile);
    _load();
  }

  @override
  void dispose() {
    OpenedFiles.signal.removeListener(_onOpenedFile);
    super.dispose();
  }

  /// ملف اتفتح بـ A2R والبرنامج على واجهة البداية: لو الاسم والوحدة
  /// متظبطين بندخل على طول والملف بيفتح من غير ما يدوس «ابدأ».
  /// لو لسه متظبطوش، واجهة البداية بتفضل والملف مستني لحد ما يدخل.
  void _onOpenedFile() => unawaited(_openFileDirect());

  Future<void> _openFileDirect() async {
    if (!_ready || _starting || !mounted) return;
    if (!(ModalRoute.of(context)?.isCurrent ?? false)) return;
    if (await OpenedFiles.checkEarly() && mounted && !_starting &&
        (ModalRoute.of(context)?.isCurrent ?? false)) {
      _start();
    }
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    String? nz(String? v) => (v == null || v.isEmpty) ? null : v;
    if (!mounted) return;
    setState(() {
      name = nz(p.getString('name'));
      unitName = nz(p.getString('unit'));
      building = nz(p.getString('building'));
    });
    unawaited(_openFileDirect()); // البرنامج اتفتح على ملف: يدخل على طول
    final rt = widget.resumeTarget;
    if (rt != null && _ready) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _resume(rt);
      });
    }
  }

  /// أندرويد قفل التطبيق وهو في الكاميرا (رامات قليلة): نرجّع الموظف لنفس الشاشة بدل شاشة الدخول.
  void _resume(String target) {
    if (_starting) return;
    _starting = true;
    final u = _unit;
    final n = _name;
    if (u == null || n == null) return;
    final b = _needsBuilding ? _building : (u.buildings.length == 1 ? u.buildings.first : null);
    final s = Session(n, u, b);
    final nav = Navigator.of(context);
    nav.push(MaterialPageRoute(
        settings: const RouteSettings(name: 'main'),
        builder: (_) => MainScreen(session: s)));
    nav.push(MaterialPageRoute(
        builder: (_) => target == 'batch' || target == 'system'
            ? BatchScreen(session: s) // system: صورة السيستم بترجع للباتش المفتوح (مش باتش جديد)
            : target == 'scanner'
                ? ScanDocScreen(session: s)
                : ReceiptsScreen(session: s)));
  }

  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('name', name ?? '');
    await p.setString('unit', unitName ?? '');
    await p.setString('building', building ?? '');
  }

  // قيم سليمة حتى لو البيانات اتغيرت من GitHub
  String? get _name => AppData.names.contains(name) ? name : null;
  Unit? get _unit {
    for (final u in AppData.units) {
      if (u.name == unitName) return u;
    }
    return null;
  }

  bool get _needsBuilding => _unit != null && _unit!.buildings.length > 1;
  String? get _building =>
      (_needsBuilding && _unit!.buildings.contains(building)) ? building : null;
  bool get _ready => _name != null && _unit != null && (!_needsBuilding || _building != null);

  bool _starting = false;

  void _start() {
    if (_starting) return;
    _starting = true;
    final u = _unit!;
    final b = _needsBuilding ? _building : (u.buildings.length == 1 ? u.buildings.first : null);
    name = _name;
    building = _building;
    _save();
    Navigator.push(
            context,
            MaterialPageRoute(
                settings: const RouteSettings(name: 'main'),
                builder: (_) => MainScreen(session: Session(name!, u, b))))
        .then((_) => _starting = false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: ValueListenableBuilder<int>(
          valueListenable: AppData.rev,
          builder: (context, _, __) {
            final u = _unit;
            return SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                    minHeight: MediaQuery.of(context).size.height -
                        MediaQuery.of(context).padding.vertical -
                        48),
                child: Column(children: [
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    decoration: BoxDecoration(
                      color: kBrandDark,
                      border: Border.all(color: kAccent.withAlpha(120), width: 1.5),
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: appLogo(height: 120),
                  ),
                  const SizedBox(height: 32),
                  DropdownButtonFormField<String>(
                    value: _name,
                    isExpanded: true,
                    decoration: const InputDecoration(
                        labelText: 'الاسم',
                        prefixIcon: Icon(Icons.person_rounded), border: kFieldBorder),
                    items: AppData.names
                        .map((n) => DropdownMenuItem(value: n, child: Text(n)))
                        .toList(),
                    onChanged: (v) => setState(() => name = v),
                  ),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<String>(
                    value: u?.name,
                    isExpanded: true,
                    decoration: const InputDecoration(
                        labelText: 'الوحدة',
                        prefixIcon: Icon(Icons.location_on_rounded), border: kFieldBorder),
                    items: AppData.units
                        .map((x) => DropdownMenuItem(value: x.name, child: Text(x.name)))
                        .toList(),
                    onChanged: (v) => setState(() {
                      unitName = v;
                      building = null;
                    }),
                  ),
                  if (_needsBuilding) ...[
                    const SizedBox(height: 16),
                    DropdownButtonFormField<String>(
                      key: ValueKey(u!.name),
                      value: _building,
                      isExpanded: true,
                      decoration: const InputDecoration(
                          labelText: 'المبنى',
                          prefixIcon: Icon(Icons.apartment_rounded), border: kFieldBorder),
                      items: u.buildings
                          .map((b) => DropdownMenuItem(value: b, child: Text(b)))
                          .toList(),
                      onChanged: (v) => setState(() => building = v),
                    ),
                  ],
                  const SizedBox(height: 32),
                  SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: FilledButton(
                      onPressed: _ready ? _start : null,
                      child: const Text('ابدأ', style: TextStyle(fontSize: 20)),
                    ),
                  ),
                  const SizedBox(height: 16),
                  ValueListenableBuilder<String>(
                    valueListenable: AppData.status,
                    builder: (_, st, __) => Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Flexible(
                            child: Text('$st  •  v$kVersion',
                                style: const TextStyle(fontSize: 12, color: Colors.grey))),
                      ],
                    ),
                  ),
                ]),
              ),
            );
          },
        ),
      ),
    );
  }
}

// =====================================================================
//  شاشة الإعدادات
// =====================================================================

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  PerfMode mode = PerfMode.balanced;
  int qual = 1, theme = 0, crop = 0, engine = 1, receiptEngine = 2, res = 0;
  bool trim = false, slow = false;
  String cameraDiagnostic = 'لم تُفتح كاميرا A2R بعد';
  String scannerDiagnostic = 'لم يُجرّب ماسح جوجل بعد';
  AppPalette palSel = AppPalette.gold;
  bool loaded = false;

  static const _perfOpts = <(PerfMode, String, String)>[
    (PerfMode.lite, 'اقتصادي (Lite)', 'دقة أقل وبدون كشف حي، للتليفونات القديمة'),
    (PerfMode.balanced, 'متوازن (Balanced)', 'الوضع الافتراضي'),
    (PerfMode.pro, 'احترافي (Pro)', 'أعلى جودة، للتليفونات القوية بس'),
  ];

  // Presets affect processing/JPEG settings, never disable receipt protection.
  static const _presets = <(PerfMode, int)>[
    (PerfMode.lite, 0), (PerfMode.balanced, 1), (PerfMode.pro, 2),
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final m = await Store.perfMode();
    final en = await Store.scanEngine();
    final re = await Store.scanEngineReceipts();
    final q = await Store.qualitySetting();
    final rs = await Store.resSetting();
    final tr = await Store.trimMargins();
    final th = await Store.themeSetting();
    final pl = await Store.paletteSetting();
    final cr = await Store.autoCropSetting();
    var sl = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      sl = prefs.getBool('camSlow') ?? false;
      cameraDiagnostic = prefs.getString('lastCameraDiagnostic') ?? cameraDiagnostic;
      scannerDiagnostic = prefs.getString('lastScannerDiagnostic') ?? scannerDiagnostic;
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      mode = m;
      engine = en;
      receiptEngine = re;
      qual = q;
      res = rs;
      trim = tr;
      theme = th;
      palSel = AppPalette.values[pl];
      crop = cr;
      slow = sl;
      loaded = true;
    });
  }

  /// 0 خفيف جداً، 1 متوازن، 2 أعلى جودة، -1 مخصص
  int get _preset {
    for (var i = 0; i < _presets.length; i++) {
      final p = _presets[i];
      if (mode == p.$1 && qual == p.$2 && res == 0) return i;
    }
    return -1;
  }

  Future<void> _setPreset(int i) async {
    final p = _presets[i];
    setState(() {mode = p.$1; qual = p.$2; res = 0; slow = false;});
    await Store.setPerfMode(p.$1);
    await Store.setQualitySetting(p.$2);
    await Store.setResSetting(0);
    await (await SharedPreferences.getInstance()).remove('camSlow');
    if (i == 0 && mounted) snack(context, 'وضع خفيف للمعاينة والمعالجة. جودة الإيصالات المحمية محفوظة');
  }

  Future<void> _setMode(PerfMode v) async {
    setState(() => mode = v);
    await Store.setPerfMode(v);
  }

  Future<void> _setEngine(int v) async {
    setState(() => engine = v);
    await Store.setScanEngine(v);
  }

  Future<void> _setReceiptEngine(int v) async {
    setState(() => receiptEngine = v);
    await Store.setScanEngineReceipts(v);
  }

  Future<void> _setQual(int v) async {
    setState(() => qual = v);
    await Store.setQualitySetting(v);
  }

  Future<void> _setRes(int v) async {
    setState(() {res = v; slow = false;});
    await Store.setResSetting(v);
    try {
      (await SharedPreferences.getInstance()).remove('camSlow'); // اختيار الموظف بيلغي التنزيل التلقائي
    } catch (_) {}
  }

  Future<void> _setTheme(int v) async {
    setState(() => theme = v);
    await Store.setThemeSetting(v);
    appThemeMode.value = _themeOf(v);
  }

  Future<void> _setCrop(int v) async {
    setState(() => crop = v);
    autoCropMode = v;
    await Store.setAutoCropSetting(v);
  }

  Future<void> _setPalette(AppPalette v) async {
    setState(() => palSel = v);
    await Store.setPaletteSetting(v.index);
    appPalette.value = v;
  }

  Future<void> _reset() async {
    if (!await askYesNo(context, 'إعادة الضبط؟', 'إعدادات الصفحة دي والفلتر الافتراضي هترجع للافتراضي. الصور والمسودات والحساب وسجل الإرسال مش هيتمسحوا.',
        yes: 'إعادة ضبط', no: 'إلغاء')) {
      return;
    }
    await _setPreset(1);
    setState(() => trim = false);
    await Store.setTrimMargins(false);
    await _setEngine(1);
    await _setReceiptEngine(2);
    await Store.setFilter(ScanFilter.adaptive);
    await (await SharedPreferences.getInstance()).setBool('adaptiveFilterV1', true);
    await Store.setAutoEdit(false);
    await Store.setPdfSize(0);
    await _setTheme(0);
    await _setPalette(AppPalette.gold);
    await _setCrop(0);
    if (mounted) snack(context, 'اتعمل إعادة ضبط');
  }

  // ---------- عناصر ----------

  Widget _sec(String t, {String? sub}) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 22, 4, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(t, style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: kAccent)),
          if (sub != null)
            Text(sub, style: const TextStyle(fontSize: 12, color: Colors.grey)),
        ]),
      );

  /// أيقونة التليفون الضعيف: تليفون وفوقه ورقة شجر (خفيف).
  Widget _weakIcon() => SizedBox(
        width: 32,
        height: 32,
        child: Stack(clipBehavior: Clip.none, children: [
          Center(child: Icon(Icons.phone_android_rounded, size: 30, color: kAccent)),
          Positioned(right: -3, bottom: -3, child: Icon(Icons.eco_rounded, size: 16, color: kAccent)),
        ]),
      );

  Widget _presetCard(
      {required Widget icon,
      required String title,
      required String sub,
      required bool on,
      required VoidCallback onTap}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: on ? kAccent.withAlpha(28) : cs.surfaceContainerHigh,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: on ? kAccent : cs.outlineVariant, width: on ? 1.6 : 1),
        ),
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(children: [
              Container(
                width: 52,
                height: 52,
                alignment: Alignment.center,
                decoration: BoxDecoration(shape: BoxShape.circle, color: kAccent.withAlpha(30)),
                child: icon,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 2),
                  Text(sub, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                ]),
              ),
              if (on) Icon(Icons.check_circle_rounded, color: kAccent),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _paletteRow() {
    final cs = Theme.of(context).colorScheme;
    return Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
      for (final pp in AppPalette.values)
        InkResponse(
          onTap: () => _setPalette(pp),
          radius: 40,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 50,
              height: 50,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: kPalettes[pp]!.accent,
                border: Border.all(color: pp == palSel ? cs.onSurface : Colors.transparent, width: 3),
              ),
              child: pp == palSel ? Icon(Icons.check_rounded, color: kPalettes[pp]!.onAccent) : null,
            ),
            const SizedBox(height: 6),
            Text(kPalettes[pp]!.name, style: const TextStyle(fontSize: 12)),
          ]),
        ),
    ]);
  }

  Widget _radioGroup<T>(List<(T, String, String)> opts, T cur, ValueChanged<T> on) => Column(children: [
        for (final o in opts)
          RadioListTile<T>(
            dense: true,
            title: Text(o.$2),
            subtitle: Text(o.$3),
            value: o.$1,
            groupValue: cur,
            onChanged: (v) => on(v as T),
          ),
      ]);

  Widget _sub(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
        child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: Text(t, style: const TextStyle(fontWeight: FontWeight.bold))),
      );

  @override
  Widget build(BuildContext context) {
    final cur = _preset;
    return Scaffold(
      appBar: AppBar(title: const Text('الإعدادات')),
      body: !loaded
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              child: ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), children: [
                if (slow && cur != 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Card(
                      shape: kCardShape,
                      color: Colors.orange.withAlpha(30),
                      child: ListTile(
                        leading: const Icon(Icons.hourglass_bottom_rounded, color: Colors.orange),
                        title: const Text('الكاميرا بطيئة على تليفونك؟'),
                        subtitle: const Text('جرّب وضع التليفون الضعيف تحت'),
                      ),
                    ),
                  ),
                _sec('نمط الاستخدام', sub: 'للمعاينة والصور العادية. الإيصالات تحتفظ بجودتها المحمية'),
                _presetCard(
                  icon: _weakIcon(),
                  title: 'تليفون ضعيف جداً',
                  sub: 'معاينة أخف وبدون كشف حي. الإيصالات تفضل بجودتها المحمية',
                  on: cur == 0,
                  onTap: () => _setPreset(0),
                ),
                _presetCard(
                  icon: Icon(Icons.balance_rounded, size: 28, color: kAccent),
                  title: 'متوازن',
                  sub: 'الافتراضي: أداء كويس وجودة مناسبة',
                  on: cur == 1,
                  onTap: () => _setPreset(1),
                ),
                _presetCard(
                  icon: Icon(Icons.diamond_rounded, size: 28, color: kAccent),
                  title: 'أعلى جودة',
                  sub: 'أوضح صورة وأكبر حجم، للتليفونات القوية',
                  on: cur == 2,
                  onTap: () => _setPreset(2),
                ),
                if (cur == -1)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4),
                    child: Text('إعداداتك الحالية مخصصة (من قسم متقدم)',
                        style: TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
                _sec('المظهر'),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<int>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(
                          value: 0, label: Text('داكن'), icon: Icon(Icons.dark_mode_rounded)),
                      ButtonSegment(
                          value: 1, label: Text('النظام'), icon: Icon(Icons.brightness_auto_rounded)),
                      ButtonSegment(
                          value: 2, label: Text('فاتح'), icon: Icon(Icons.light_mode_rounded)),
                    ],
                    selected: {theme},
                    onSelectionChanged: (v) => _setTheme(v.first),
                  ),
                ),
                const SizedBox(height: 16),
                _paletteRow(),
                _sec('التصوير'),
                Card(
                  shape: kCardShape,
                  child: Column(children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        const Text('القص التلقائي', style: TextStyle(fontWeight: FontWeight.bold)),
                        const SizedBox(height: 2),
                        Text(
                            crop == 0
                                ? 'يحافظ على منظور الورقة الصحيح. لو الحدود مش مؤكدة يسيب الصورة كاملة للتعديل اليدوي'
                                : (crop == 1
                                    ? 'مستطيل مستقيم دايماً، من غير ميلان'
                                    : 'أربع أركان حرة مع تصحيح المنظور'),
                            style: const TextStyle(fontSize: 12, color: Colors.grey)),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: SegmentedButton<int>(
                            showSelectedIcon: false,
                            segments: const [
                              ButtonSegment(value: 0, label: Text('ذكي')),
                              ButtonSegment(value: 1, label: Text('مستطيل')),
                              ButtonSegment(value: 2, label: Text('منظور')),
                            ],
                            selected: {crop},
                            onSelectionChanged: (v) => _setCrop(v.first),
                          ),
                        ),
                      ]),
                    ),
                    SwitchListTile(
                      title: const Text('قص الهوامش البيضاء تلقائياً'),
                      subtitle: const Text('في فلاتر الإيصال: بيشيل البياض الفاضي حوالين الإيصال'),
                      value: trim,
                      onChanged: (v) {
                        setState(() => trim = v);
                        Store.setTrimMargins(v);
                      },
                    ),
                  ]),
                ),
                _sec('متقدم'),
                Card(
                  shape: kCardShape,
                  clipBehavior: Clip.antiAlias,
                  child: ExpansionTile(
                    shape: const Border(),
                    collapsedShape: const Border(),
                    leading: const Icon(Icons.tune_rounded),
                    title: const Text('إعدادات متقدمة'),
                    subtitle: const Text('الأداء وكاميرا الباتش والإيصالات وجودة الصور العادية'),
                    children: [
                      _sub('الأداء'),
                      _radioGroup<PerfMode>(_perfOpts, mode, _setMode),
                      const Divider(),
                      _sub('كاميرا الباتش'),
                      const Padding(padding: EdgeInsets.symmetric(horizontal: 16), child: Text('الوضع الاقتصادي يستخدم كاميرا A2R بدل جوجل. لو جوجل فشل، التطبيق يوفّر البديل.', style: TextStyle(fontSize: 12))),
                      _radioGroup<int>(const [
                        (1, 'ماسح جوجل الأساسي', 'قص من جوجل، والتحسين من التطبيق'),
                        (0, 'كاميرا A2R', 'كاميرا التطبيق مع القص والفلاتر'),
                      ], engine == 0 ? 0 : 1, _setEngine),
                      const Divider(),
                      _sub('كاميرا إيصالات الدفع'),
                      _radioGroup<int>(_engineOpts, receiptEngine, _setReceiptEngine),

                      const Divider(),
                      _sub('جودة الصور العادية'),
                      const Padding(padding: EdgeInsets.symmetric(horizontal: 16),
                        child: Text('الإيصالات والصور عالية التفاصيل لها حد جودة محمي. الاختيار المنخفض هنا لا يقلل جودة أصل الإيصال.', style: TextStyle(fontSize: 12))),
                      _radioGroup<int>(_qualOpts, qual, _setQual),
                      const Divider(),
                      _sub('دقة الصورة'),
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 0, 16, 4),
                        child: Text(
                            'للصور العادية: كاميرا A2R تطلب الدقة المختارة حسب دعم الجهاز. الإيصالات والجودة الأعلى تستخدم دقتها المحمية. ماسح جوجل يتحكم في دقة الالتقاط بنفسه.',
                            style: TextStyle(fontSize: 12)),
                      ),
                      _radioGroup<int>(_resOpts, res, _setRes),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Card(shape: kCardShape, child: ExpansionTile(
                  leading: const Icon(Icons.info_outline_rounded),
                  title: const Text('معلومات الجهاز والتصوير'),
                  subtitle: const Text('آخر حالة مسجلة، من غير تشغيل الكاميرا أو فحص جديد'),
                  children: [
                    ListTile(title: const Text('النظام كما يبلّغه الجهاز'),
                      subtitle: Text('${Platform.operatingSystem}: ${Platform.operatingSystemVersion}')),
                    ListTile(title: const Text('كاميرا A2R'), subtitle: Text(cameraDiagnostic)),
                    ListTile(title: const Text('ماسح جوجل'), subtitle: Text(scannerDiagnostic)),
                    const Padding(padding: EdgeInsets.fromLTRB(16, 0, 16, 16),
                      child: Text('حالة جوجل دي آخر محاولة، مش ضمان إنه متاح دلوقتي. النسخة الأصغر للـ PDF بتتعمل من شاشة الملف، والأصل بيفضل محفوظ.', style: TextStyle(fontSize: 12))),
                  ],
                )),
                const SizedBox(height: 16),
                // ضغطة طويلة ثانيتين (مخفية، لأحمد بس): نسخة تجريبية متنشرتش لسه
                RawGestureDetector(
                  key: const ValueKey('updateBtn'),
                  gestures: {
                    LongPressGestureRecognizer:
                        GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                      () => LongPressGestureRecognizer(duration: const Duration(seconds: 2)),
                      (g) => g.onLongPress = () => AppUpdate.testerCheck(context),
                    ),
                  },
                  child: OutlinedButton.icon(
                    onPressed: () => AppUpdate.manualCheck(context),
                    icon: const Icon(Icons.system_update_rounded),
                    label: const Text('دوّر على تحديث'),
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () => AppLog.share(context),
                  icon: const Icon(Icons.bug_report_rounded),
                  label: const Text('إرسال سجل الأخطاء'),
                ),
                const SizedBox(height: 8),
                TextButton.icon(
                  onPressed: _reset,
                  icon: const Icon(Icons.restart_alt_rounded),
                  label: const Text('إعادة الضبط للافتراضي'),
                ),
                const SizedBox(height: 8),
                Center(
                    child: Text('v$kVersion',
                        style: const TextStyle(fontSize: 11, color: Colors.grey))),
              ]),
            ),
    );
  }
}

// =====================================================================
//  التحديث من جوه التطبيق (آخر Release على GitHub)
// =====================================================================

/// الـ repo بتاع التطبيق نفسه: منه بنعرف آخر نسخة وننزّل الـ APK.
const kUpdateRepo = 'a2ra2r/A2R';
const _kUpdateChannel = MethodChannel('a2r/update');

/// رقم N من "v1.N" أو "1.N" (نفس ترقيم الـ workflow). أي شكل تاني = null.
int? a2rVersionNumber(String v) {
  final m = RegExp(r'^v?1\.(\d+)$').firstMatch(v.trim());
  return m == null ? null : int.tryParse(m.group(1)!);
}

/// true لو نسخة GitHub أحدث من المتثبتة. المقارنة على N كرقم (1.170 > 1.99).
/// لو رقم النسخة المتثبتة مش معروف (dev) بنعتبرها أقدم بس في الفحص اليدوي.
bool a2rIsNewer(String remote, String local, {bool unknownLocalIsOld = false}) {
  final r = a2rVersionNumber(remote);
  if (r == null) return false;
  final l = a2rVersionNumber(local);
  if (l == null) return unknownLocalIsOld;
  return r > l;
}

class AppRelease {
  final String tag;
  final String? apkUrl;
  final String pageUrl;
  final int size;
  const AppRelease(
      {required this.tag, required this.apkUrl, required this.pageUrl, this.size = 0});
}


// ===== استكمال تحميل التحديث (updresume) =====
// الملف بينزل في مكان ثابت وظاهر: مجلد Download لو الإذن يسمح، وإلا مجلد
// التطبيق الخارجي (Android/data/<pkg>/files/updates) — واسم الملف فيه رقم النسخة.
// الحالة (النسخة/الرابط/الحجم/اللي نزل/المسار) بتتحفظ في SharedPreferences
// كل 256KB على الأقل، والاستكمال بـ HTTP Range؛ لو السيرفر تجاهل الـ Range
// بنعيد تنزيل الملف ده بس من الأول. الخروج من التطبيق = وقف آمن، والرجوع
// بيعرض «تثبيت» لو الملف كامل أو «استكمال التحميل X%» لو ناقص.
class _UpdDl {
  static const String _prefix = 'A2R';

  static String fileName(String tag) =>
      '$_prefix-${tag.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')}.apk';

  static Future<({String tag, String url, int total, int got, String path, bool done})?>
      _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final tag = p.getString('updDlTag') ?? '';
      final path = p.getString('updDlPath') ?? '';
      if (tag.isEmpty || path.isEmpty) return null;
      return (
        tag: tag,
        url: p.getString('updDlUrl') ?? '',
        total: p.getInt('updDlTotal') ?? 0,
        got: p.getInt('updDlGot') ?? 0,
        path: path,
        done: p.getBool('updDlDone') ?? false,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> _save(String tag, String url, int total, int got,
      String path, bool done) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('updDlTag', tag);
      await p.setString('updDlUrl', url);
      await p.setInt('updDlTotal', total);
      await p.setInt('updDlGot', got);
      await p.setString('updDlPath', path);
      await p.setBool('updDlDone', done);
    } catch (_) {}
  }

  static Future<void> _clear({bool deleteFiles = true}) async {
    final s = await _load();
    if (deleteFiles && s != null) {
      for (final f in [File(s.path), File('${s.path}.part')]) {
        try {
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
    }
    try {
      final p = await SharedPreferences.getInstance();
      for (final k in [
        'updDlTag',
        'updDlUrl',
        'updDlTotal',
        'updDlGot',
        'updDlPath',
        'updDlDone'
      ]) {
        await p.remove(k);
      }
    } catch (_) {}
  }

  /// مجلد التنزيل: Download العام لو نقدر نكتب فيه فعلاً (بنجرّب)،
  /// وإلا مجلد التطبيق الخارجي الظاهر في مدير الملفات.
  static Future<Directory> _dir() async {
    try {
      final dl = Directory('/storage/emulated/0/Download');
      if (dl.existsSync()) {
        final probe = File('${dl.path}/.a2r_upd_probe');
        probe.writeAsBytesSync(const [1], flush: true);
        probe.deleteSync();
        return dl;
      }
    } catch (_) {}
    Directory? base;
    try {
      base = await getExternalStorageDirectory();
    } catch (_) {}
    base ??= await getApplicationDocumentsDirectory();
    final d = Directory('${base.path}/updates');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  static bool _isApk(File f) {
    try {
      if (!f.existsSync() || f.lengthSync() < 1024 * 1024) return false;
      final raf = f.openSync();
      final head = raf.readSync(2);
      raf.closeSync();
      return head.length == 2 && head[0] == 0x50 && head[1] == 0x4B; // PK
    } catch (_) {
      return false;
    }
  }

  /// حالة ملف نسخة معينة على الموبايل دلوقتي (كامل؟ نزل منه قد إيه؟).
  static Future<({bool done, int got, int total, String? path})> status(
      String tag, String? url, int size) async {
    final s = await _load();
    var total = size > 0 ? size : 0;
    if (s != null && s.tag == tag) {
      if (total == 0) total = s.total;
      final f = File(s.path);
      if (f.existsSync()) {
        final len = f.lengthSync();
        if ((total == 0 || len == total) && _isApk(f)) {
          return (done: true, got: len, total: total > 0 ? total : len, path: f.path);
        }
      }
      final part = File('${s.path}.part');
      if (part.existsSync() && (url == null || s.url.isEmpty || s.url == url)) {
        return (done: false, got: part.lengthSync(), total: total, path: s.path);
      }
      return (done: false, got: 0, total: total, path: s.path);
    }
    // مفيش حالة محفوظة للنسخة دي: يمكن الملف الكامل موجود في Download/المجلد الخارجي
    try {
      final d = await _dir();
      final f = File('${d.path}/${fileName(tag)}');
      if (f.existsSync() && (total == 0 || f.lengthSync() == total) && _isApk(f)) {
        return (done: true, got: f.lengthSync(), total: total > 0 ? total : f.lengthSync(), path: f.path);
      }
      final part = File('${f.path}.part');
      if (part.existsSync()) {
        return (done: false, got: part.lengthSync(), total: total, path: f.path);
      }
    } catch (_) {}
    return (done: false, got: 0, total: total, path: null);
  }

  /// لو المحفوظ أقدم من [tag] (في نسخة أحدث منه) نمسحه قبل عرض الجديد.
  /// [newer] = (أ، ب) → أ أحدث من ب.
  static Future<void> pruneOlderThan(
      String tag, bool Function(String, String) newer) async {
    final s = await _load();
    if (s != null && s.tag != tag && newer(tag, s.tag)) await _clear();
  }

  /// لو المحفوظ بقى هو المتثبت (أو أقدم) نمسحه — التحديث خلص خلاص.
  static Future<void> pruneInstalled(
      String local, bool Function(String, String) newer) async {
    final s = await _load();
    if (s != null && !newer(s.tag, local)) await _clear();
  }

  /// المحفوظ على الموبايل (للعرض من غير نت لو GitHub مش واصل).
  static Future<({String tag, String url, int total, bool done, int got})?>
      stored() async {
    final s = await _load();
    if (s == null || s.url.isEmpty) return null;
    final st = await status(s.tag, s.url, s.total);
    if (!st.done && st.got <= 0) return null;
    return (tag: s.tag, url: s.url, total: st.total, done: st.done, got: st.got);
  }

  /// تنزيل/استكمال. بيرجع الملف الكامل، أو file=null مع اللي نزل لحد دلوقتي
  /// (وقف/إلغاء/فشل) والملف الناقص فاضل مكانه للاستكمال.
  static Future<({File? file, int got, int total})> download({
    required String tag,
    required String url,
    required int size,
    required void Function(double?) onProgress,
    required bool Function() isCancelled,
    required void Function(HttpClient) onClient,
  }) async {
    final s = await _load();
    String finalPath;
    var total = size > 0 ? size : 0;
    if (s != null && s.tag == tag) {
      finalPath = s.path;
      if (total == 0) total = s.total;
    } else {
      finalPath = '${(await _dir()).path}/${fileName(tag)}';
    }
    final out = File(finalPath);
    final part = File('$finalPath.part');
    // كامل من قبل؟ نرجّعه على طول من غير أي تنزيل
    if (out.existsSync() &&
        (total == 0 || out.lengthSync() == total) &&
        _isApk(out)) {
      final len = out.lengthSync();
      await _save(tag, url, total > 0 ? total : len, len, finalPath, true);
      onProgress(1);
      return (file: out, got: len, total: total > 0 ? total : len);
    }
    var got = part.existsSync() ? part.lengthSync() : 0;
    if (got > 0 && s != null && s.tag == tag && s.url.isNotEmpty && s.url != url) {
      try {
        part.deleteSync();
      } catch (_) {}
      got = 0; // رابط مختلف = ملف مختلف، منبدأش عليه
    }
    if (total > 0 && got > total) {
      try {
        part.deleteSync();
      } catch (_) {}
      got = 0;
    }
    await _save(tag, url, total, got, finalPath, false);
    if (total > 0 && got == total && got > 0) {
      if (!_isApk(part)) throw 'not apk';
      if (out.existsSync()) out.deleteSync();
      final f = await part.rename(finalPath);
      await _save(tag, url, total, got, finalPath, true);
      onProgress(1);
      return (file: f, got: got, total: total);
    }
    onProgress(total > 0 ? got / total : null);
    final hc = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..userAgent = 'A2R-app-updater';
    onClient(hc);
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final rq = await hc.getUrl(Uri.parse(url));
        if (got > 0) rq.headers.set(HttpHeaders.rangeHeader, 'bytes=$got-');
        final rs = await rq.close().timeout(const Duration(seconds: 30));
        if (rs.statusCode == 416 && got > 0) {
          // السيرفر بيقول مفيش بعد اللي عندنا
          try {
            await rs.drain<void>();
          } catch (_) {}
          if (total > 0 && got == total && _isApk(part)) break;
          try {
            part.deleteSync();
          } catch (_) {}
          got = 0;
          continue;
        }
        if (rs.statusCode != 200 && rs.statusCode != 206) {
          try {
            await rs.drain<void>();
          } catch (_) {}
          throw 'http ${rs.statusCode}';
        }
        final append = got > 0 && rs.statusCode == 206;
        if (got > 0 && !append) got = 0; // السيرفر تجاهل Range → الملف ده من الأول
        final cr = rs.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        final crm = RegExp(r'/(\d+)\s*$').firstMatch(cr);
        if (crm != null) {
          total = int.parse(crm.group(1)!);
        } else if (rs.contentLength > 0) {
          total = append ? got + rs.contentLength : rs.contentLength;
        }
        await _save(tag, url, total, got, finalPath, false);
        final sink = part.openWrite(
            mode: append ? FileMode.append : FileMode.write);
        var lastSaved = got;
        try {
          await for (final chunk in rs.timeout(const Duration(seconds: 60))) {
            if (isCancelled()) break;
            sink.add(chunk);
            got += chunk.length;
            onProgress(total > 0 ? (got / total).clamp(0.0, 1.0) : null);
            if (got - lastSaved >= 256 * 1024) {
              await sink.flush();
              await _save(tag, url, total, got, finalPath, false);
              lastSaved = got;
            }
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
        await _save(tag, url, total, got, finalPath, false);
        break;
      }
    } catch (e) {
      // أي فشل في النص: الحالة والملف الناقص بيتحفظوا للاستكمال
      try {
        got = part.existsSync() ? part.lengthSync() : got;
      } catch (_) {}
      await _save(tag, url, total, got, finalPath, false);
      rethrow;
    } finally {
      hc.close(force: true);
    }
    if (isCancelled()) return (file: null, got: got, total: total);
    if ((total > 0 && got != total) || got < 1024 * 1024) {
      return (file: null, got: got, total: total);
    }
    if (!_isApk(part)) throw 'not apk';
    if (out.existsSync()) out.deleteSync();
    final f = await part.rename(finalPath);
    await _save(tag, url, total > 0 ? total : got, got, finalPath, true);
    onProgress(1);
    return (file: f, got: got, total: total > 0 ? total : got);
  }
}


// ===== شريط التحديث الثابت في الشاشة الرئيسية (زي A2R Contacts) =====
// الحالة في الذاكرة بس: ✕ بيخفي الشريط للفتحة دي، والملف والحالة المحفوظة
// مبيتمسوش، فبيرجع يظهر الفتحة الجاية (الاسترجاع قبل فحص GitHub، حتى من غير نت).
class UpdBannerState {
  final AppRelease r;
  final bool downloading;
  final bool ready;
  final bool partial;
  final double? progress;
  final int received;
  final int total;
  final String? error;
  final VoidCallback? onCancel;
  const UpdBannerState(this.r,
      {this.downloading = false,
      this.ready = false,
      this.partial = false,
      this.progress,
      this.received = 0,
      this.total = 0,
      this.error,
      this.onCancel});
}

final ValueNotifier<UpdBannerState?> updBanner = ValueNotifier(null);

String _updMb(int b) => '${(b / 1048576).toStringAsFixed(1)} ميجا';

/// نفس شكل UpdateBanner في A2R Contacts: عنوان + ✕، وزر تثبيت/استكمال/تحديث.
class UpdateBanner extends StatelessWidget {
  final UpdBannerState s;
  final VoidCallback onGo;
  final VoidCallback onBrowser;
  final VoidCallback onClose;
  const UpdateBanner(
      {super.key,
      required this.s,
      required this.onGo,
      required this.onBrowser,
      required this.onClose});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final background = cs.primaryContainer;
    final foreground = cs.onPrimaryContainer;
    final String title;
    if (s.downloading) {
      final percent =
          s.progress == null ? null : '${(s.progress! * 100).round()}%';
      title = percent == null
          ? 'بينزل التحديث ${s.r.tag}…'
          : 'بينزل التحديث ${s.r.tag}… $percent من الحجم';
    } else if (s.ready) {
      title = 'التحديث ${s.r.tag} اتنزل';
    } else if (s.partial) {
      final percent =
          s.total > 0 ? '${((s.received * 100) ~/ s.total).clamp(0, 100)}%' : '';
      title = 'التحديث ${s.r.tag} نزل منه $percent';
    } else {
      title = 'فيه نسخة جديدة ${s.r.tag}';
    }
    final sizeLine = s.total > 0
        ? '${_updMb(s.received)} من ${_updMb(s.total)}'
        : _updMb(s.received);
    return Container(
      color: background,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                s.downloading
                    ? Icons.downloading
                    : (s.ready
                        ? Icons.check_circle_outline
                        : Icons.system_update),
                size: 16,
                color: foreground,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: foreground,
                  ),
                ),
              ),
              InkWell(
                onTap: s.downloading ? null : onClose,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.close,
                    size: 16,
                    color: s.downloading
                        ? foreground.withAlpha(120)
                        : foreground,
                  ),
                ),
              ),
            ],
          ),
          if (s.downloading) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: s.progress,
                minHeight: 5,
              ),
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: Text(
                    sizeLine,
                    style: TextStyle(fontSize: 11, color: foreground),
                  ),
                ),
                TextButton(
                  onPressed: s.onCancel,
                  child: Text(
                    'إلغاء',
                    style: TextStyle(fontSize: 12, color: foreground),
                  ),
                ),
              ],
            ),
          ] else if (s.ready) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                FilledButton(
                  onPressed: onGo,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(96, 36),
                  ),
                  child: const Text('تثبيت'),
                ),
                const SizedBox(width: 8),
                if (s.error != null)
                  TextButton(
                    onPressed: onBrowser,
                    child: Text(
                      'فتح في المتصفح',
                      style: TextStyle(fontSize: 12, color: foreground),
                    ),
                  ),
              ],
            ),
            if (s.error != null) ...[
              const SizedBox(height: 4),
              Text(
                s.error!,
                style: TextStyle(fontSize: 11, color: foreground),
              ),
            ],
          ] else if (s.partial) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                FilledButton(
                  onPressed: onGo,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(96, 36),
                  ),
                  child: Text(s.total > 0
                      ? 'استكمال التحميل ${((s.received * 100) ~/ s.total).clamp(0, 100)}%'
                      : 'استكمال التحميل'),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: onBrowser,
                  child: Text(
                    'فتح في المتصفح',
                    style: TextStyle(fontSize: 12, color: foreground),
                  ),
                ),
              ],
            ),
            if (s.error != null) ...[
              const SizedBox(height: 4),
              Text(
                s.error!,
                style: TextStyle(fontSize: 11, color: foreground),
              ),
            ],
          ] else ...[
            if (s.error != null) ...[
              const SizedBox(height: 4),
              Text(s.error!,
                  style: const TextStyle(fontSize: 11, color: Colors.red)),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: onGo,
                child: Text(
                  s.error == null ? 'تحديث' : 'حاول تاني',
                  style: TextStyle(fontSize: 12, color: foreground),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// الشريط في عمود الشاشة الرئيسية (بعرض العمود كله)، زي Contacts.
Widget updBannerWidget() => ValueListenableBuilder<UpdBannerState?>(
      valueListenable: updBanner,
      builder: (context, s, _) => s == null
          ? const SizedBox.shrink()
          : UpdateBanner(
              s: s,
              onGo: () => AppUpdate.bannerGo(context),
              onBrowser: () => AppUpdate.bannerBrowser(context),
              onClose: AppUpdate.bannerClose,
            ),
    );

class AppUpdate {
  static DateTime? _lastCheck;
  static String? _skippedTag; // «بعدين»: مش هنسأل تاني لحد ما التطبيق يتفتح من جديد
  static AppRelease? _pending;
  static bool _checking = false;
  static bool _dialogOpen = false;
  static bool _downloading = false;
  static String? _dialogShownTag; // نافذة التحديث ظهرت للنسخة دي في الفتحة دي

  static HttpClient _client() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..userAgent = 'A2R-app/$kVersion';

  /// فحص الملف الكامل قبل ما نقول «تثبيت» وبقبل التثبيت نفسه (زي Contacts):
  /// نفس الحزمة + versionCode أحدث + نفس التوقيع، من الكود الأصلي في build-apk.yml.
  /// لو المعالج الأصلي مش موجود (build-apk.yml لسه مترفعش) بنكتفي بفحص
  /// الحجم وPK اللي موجود، وأندرويد نفسه بيرفض التوقيع المختلف وقت التثبيت.
  static Future<bool> _verifyApk(String path) async {
    try {
      final r =
          await _kUpdateChannel.invokeMethod('verifyApk', {'path': path});
      if (r is Map) return r['ok'] == true;
      return true;
    } on MissingPluginException {
      return true;
    } catch (_) {
      return true;
    }
  }

  static void _showBanner(UpdBannerState s, {bool force = false}) {
    if (!force && s.r.tag == _skippedTag) return; // ✕ للفتحة دي بس
    updBanner.value = s;
  }

  /// ✕: إخفاء للفتحة دي بس (في الذاكرة) — الملف والحالة مبيتمسوش،
  /// فالشريط بيرجع الفتحة الجاية من الاسترجاع.
  static void bannerClose() {
    final s = updBanner.value;
    if (s != null) _skippedTag = s.r.tag;
    updBanner.value = null;
  }

  static Future<void> bannerGo(BuildContext context) async {
    final s = updBanner.value;
    if (s == null || _downloading) return;
    await _install(context, s.r, fromBanner: true);
  }

  static Future<void> bannerBrowser(BuildContext context) async {
    final s = updBanner.value;
    if (s == null) return;
    await _offerBrowser(context, s.r, 'فتح في المتصفح');
  }

  /// حالة الشريط من اللي نازل على الموبايل: كامل (بعد فحص الحزمة/التوقيع)
  /// = «تثبيت»، ناقص = «استكمال التحميل X%»، مفيش = نسخة جديدة.
  static Future<void> _refreshBanner(AppRelease r,
      {bool force = false}) async {
    if (_downloading) return;
    final st = await _UpdDl.status(r.tag, r.apkUrl, r.size);
    if (st.done && st.path != null) {
      if (await _verifyApk(st.path!)) {
        _showBanner(
            UpdBannerState(r,
                ready: true, received: st.got, total: st.total),
            force: force);
        return;
      }
      // الملف الكامل طلع مش صالح: نمسحه علشان ميعرضش «تثبيت» تاني (زي Contacts)
      await _UpdDl._clear();
      _showBanner(
          UpdBannerState(r,
              total: r.size, error: 'الملف اللي نزل مش صالح، نزّله تاني.'),
          force: force);
      return;
    }
    _showBanner(
        UpdBannerState(r,
            partial: st.got > 0, received: st.got, total: st.total),
        force: force);
  }

  /// زرار العرض حسب اللي نازل على الموبايل: تثبيت / استكمال X% / حدّث (أو جرّبها للتجريبي).
  /// ولو في نسخة أحدث من المحفوظة، المحفوظة بتتمسح الأول.
  static Future<({String btn, String extra})> _offerLabel(
      AppRelease r, String freshBtn) async {
    final st = await _UpdDl.status(r.tag, r.apkUrl, r.size);
    final pct = st.total > 0 ? (st.got * 100 ~/ st.total) : 0;
    if (st.done) {
      return (
        btn: 'تثبيت',
        extra: '\nالنسخة نزلت خلاص وموجودة على الموبايل — دوس «تثبيت» على طول.'
      );
    }
    if (st.got > 0) {
      return (
        btn: 'استكمال التحميل $pct%',
        extra: '\nنزل منها $pct% قبل كده — هنكمل من مكان ما وقف، مش من الأول.'
      );
    }
    return (btn: freshBtn, extra: '');
  }

  /// طلب واحد بس للـ API (من غير تسجيل دخول). لو فشل: صفحة releases/latest وبنقرا التاج من التحويل.
  static Future<AppRelease?> fetchLatest() async {
    final c = _client();
    try {
      try {
        final req = await c.getUrl(Uri.parse('https://api.github.com/repos/$kUpdateRepo/releases/latest'));
        req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
        final res = await req.close().timeout(const Duration(seconds: 20));
        final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
        if (res.statusCode == 200) {
          final j = jsonDecode(body);
          if (j is Map) {
            final tag = (j['tag_name'] ?? '').toString();
            String? apk;
            var size = 0;
            final assets = j['assets'];
            if (assets is List) {
              for (final a in assets) {
                if (a is! Map) continue;
                final name = (a['name'] ?? '').toString();
                final u = (a['browser_download_url'] ?? '').toString();
                if (!name.toLowerCase().endsWith('.apk') || u.isEmpty) continue;
                apk = u;
                size = a['size'] is int ? a['size'] as int : 0;
                if (name == 'A2R.apk') break;
              }
            }
            if (tag.isNotEmpty) {
              final page = (j['html_url'] ?? '').toString();
              return AppRelease(
                  tag: tag,
                  apkUrl: apk,
                  size: size,
                  pageUrl: page.isEmpty ? 'https://github.com/$kUpdateRepo/releases/latest' : page);
            }
          }
        }
      } catch (e) {
        AppLog.i('update api: $e');
      }
      final req = await c.getUrl(Uri.parse('https://github.com/$kUpdateRepo/releases/latest'));
      req.followRedirects = false;
      final res = await req.close().timeout(const Duration(seconds: 20));
      final loc = res.headers.value(HttpHeaders.locationHeader) ?? '';
      await res.drain<void>().catchError((_) {});
      final m = RegExp(r'/releases/tag/([^/?#]+)').firstMatch(loc);
      if (m == null) return null;
      final tag = Uri.decodeComponent(m.group(1)!);
      return AppRelease(
          tag: tag,
          apkUrl: 'https://github.com/$kUpdateRepo/releases/download/$tag/A2R.apk',
          pageUrl: 'https://github.com/$kUpdateRepo/releases/tag/$tag');
    } finally {
      c.close(force: true);
    }
  }

  /// فحص هادي: أول ما التطبيق يفتح، وبعد كده مرة كل ~6 ساعات بالكتير وهو مفتوح.
  /// زي Contacts: الاسترجاع الأول (اللي نزل قبل كده يظهر في الشريط حتى لو
  /// مفيش نت)، وبعده فحص GitHub — ولو في أحدث من المحفوظ هو اللي يتعرض،
  /// وملف القديم بيتمسح وقت ما تنزيل الجديد يبدأ (في _install) مش قبل كده.
  static Future<void> autoCheck() async {
    if (!Platform.isAndroid || _checking || _downloading) return;
    _checking = true;
    try {
      if (a2rVersionNumber(kVersion) != null) {
        await _UpdDl.pruneInstalled(kVersion, (a, b) => a2rIsNewer(a, b));
      }
      final st = await _UpdDl.stored();
      if (st != null && a2rIsNewer(st.tag, kVersion)) {
        final rel = AppRelease(
            tag: st.tag,
            apkUrl: st.url,
            size: st.total,
            pageUrl: 'https://github.com/$kUpdateRepo/releases/tag/${st.tag}');
        _pending = rel;
        await _refreshBanner(rel);
      }
      final now = DateTime.now();
      final last = _lastCheck;
      if (last != null && now.difference(last) < const Duration(hours: 6)) {
        return;
      }
      _lastCheck = now;
      final r = await fetchLatest();
      if (r != null && r.apkUrl != null && a2rIsNewer(r.tag, kVersion)) {
        if (st != null && a2rIsNewer(st.tag, r.tag)) {
          // المحفوظ أحدث من المنشور (تجريبي مثلاً): هو اللي يفضل معروض
          await _refreshBanner(_pending!);
        } else {
          _pending = r;
          await _refreshBanner(r);
        }
      } else if (r != null && st == null) {
        _pending = null;
        if (!_downloading) updBanner.value = null; // على آخر نسخة
      }
      // GitHub مش واصل: شريط المحفوظ اللي ظهر من الاسترجاع بيفضل زي ما هو
    } catch (e, st) {
      AppLog.e('update.check', e, st);
    } finally {
      _checking = false;
    }
  }

  /// الشريط ثابت في عمود الشاشة الرئيسية بكل خياراته زي ما هو، وفوقه
  /// نافذة تحديث واضحة في النص (زي CAM/زي الأول) مرة واحدة للنسخة في
  /// الفتحة دي، عشان محدش يفوّت إن في تحديث في الجزء اللي فوق.
  static Future<void> maybeOffer(BuildContext context,
      {bool busy = false}) async {
    final r = _pending;
    if (r == null || _downloading) return;
    await _refreshBanner(r);
    if (busy || !context.mounted) return;
    if (ModalRoute.of(context)?.isCurrent != true) return; // وسط شغل: الشريط بس
    await _showUpdateDialog(context);
  }

  /// نافذة التحديث الواضحة: نفس خيارات الشريط (تحديث/استكمال/تثبيت +
  /// فتح في المتصفح لو الشريط بيعرّضه) و«بعدين» بيقفل النافذة بس
  /// والشريط يفضل ظاهر بخياراته. مرة واحدة للنسخة في الفتحة دي
  /// (إلا الفحص اليدوي force)، و✕ الشريط بيمنعها للفتحة دي.
  static Future<void> _showUpdateDialog(BuildContext context,
      {bool force = false}) async {
    final s = updBanner.value;
    if (s == null || s.downloading || _downloading || _dialogOpen) return;
    if (!force && (s.r.tag == _dialogShownTag || s.r.tag == _skippedTag)) {
      return;
    }
    _dialogShownTag = s.r.tag;
    final String goLabel;
    final String body;
    if (s.ready) {
      goLabel = 'تثبيت';
      body = 'التحديث ${s.r.tag} اتنزل وموجود على الموبايل. دوس «تثبيت» وهيتثبت فوق النسخة اللي عندك v$kVersion، وشغلك وملفاتك بيفضلوا زي ما هما.';
    } else if (s.partial) {
      final pct =
          s.total > 0 ? ((s.received * 100) ~/ s.total).clamp(0, 100) : 0;
      goLabel = s.total > 0 ? 'استكمال التحميل $pct%' : 'استكمال التحميل';
      body = 'في تحديث جديد ${s.r.tag} (اللي عندك v$kVersion)، ونزل منه $pct% قبل كده. هنكمّل التحميل من مكان ما وقف، مش من الأول.';
    } else {
      goLabel = s.error == null ? 'تحديث' : 'حاول تاني';
      body = 'في تحديث جديد ${s.r.tag} (اللي عندك v$kVersion). دوس «$goLabel» وهيتنزّل قدامك بالنسبة، وبعدين يتثبت فوق النسخة اللي عندك وشغلك وملفاتك بيفضلوا زي ما هما.';
    }
    _dialogOpen = true;
    String? choice;
    try {
      choice = await showDialog<String>(
        context: context,
        builder: (c) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            icon: Icon(
                s.ready
                    ? Icons.check_circle_outline
                    : Icons.system_update_rounded,
                size: 40),
            title: Text(s.ready
                ? 'التحديث ${s.r.tag} اتنزل'
                : 'في تحديث جديد ${s.r.tag}',
                textAlign: TextAlign.center),
            content: Text(
                s.error == null ? body : '$body\n${s.error}',
                textAlign: TextAlign.center),
            actionsAlignment: MainAxisAlignment.center,
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, 'later'),
                  child: const Text('بعدين')),
              if (s.ready && s.error != null || s.partial)
                TextButton(
                    onPressed: () => Navigator.pop(c, 'browser'),
                    child: const Text('فتح في المتصفح')),
              FilledButton(
                  onPressed: () => Navigator.pop(c, 'go'),
                  child: Text(goLabel)),
            ],
          ),
        ),
      );
    } finally {
      _dialogOpen = false;
    }
    if (!context.mounted) return;
    if (choice == 'go') {
      await bannerGo(context);
    } else if (choice == 'browser') {
      await bannerBrowser(context);
    }
    // «بعدين»/قفل النافذة: الشريط يفضل ظاهر فوق بكل خياراته زي ما هو
  }

  /// زرار «دوّر على تحديث» في الإعدادات.
  static Future<void> manualCheck(BuildContext context) async {
    if (_downloading || _dialogOpen) return;
    final nav = Navigator.of(context, rootNavigator: true);
    _dialogOpen = true;
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => const Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          content: Row(children: [
            SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
            SizedBox(width: 16),
            Expanded(child: Text('بندوّر على تحديث...')),
          ]),
        ),
      ),
    ));
    AppRelease? r;
    try {
      r = await fetchLatest();
      _lastCheck = DateTime.now();
    } catch (e, st) {
      AppLog.e('update.manual', e, st);
    }
    nav.pop();
    _dialogOpen = false;
    if (!context.mounted) return;
    if (r == null) {
      // من غير نت: لو في تحديث نازل خلاص/بيتنزّل على الموبايل نعرضه (تثبيت/استكمال)
      final st = await _UpdDl.stored();
      if (st != null &&
          a2rIsNewer(st.tag, kVersion, unknownLocalIsOld: true) &&
          context.mounted) {
        final rel = AppRelease(
            tag: st.tag,
            apkUrl: st.url,
            size: st.total,
            pageUrl: 'https://github.com/$kUpdateRepo/releases/tag/${st.tag}');
        _pending = rel;
        _skippedTag = null; // فحص يدوي = الشريط يرجع يظهر حتى لو اتقفل بـ ✕
        await _refreshBanner(rel, force: true);
        if (context.mounted) await _showUpdateDialog(context, force: true);
        return;
      }
      snack(context, 'مقدرناش نوصل لـ GitHub دلوقتي. اتأكد من النت وجرّب تاني');
      return;
    }
    if (a2rVersionNumber(kVersion) != null) {
      await _UpdDl.pruneInstalled(kVersion, (a, b) => a2rIsNewer(a, b));
    }
    if (!a2rIsNewer(r.tag, kVersion, unknownLocalIsOld: true)) {
      snack(context, 'إنت على آخر نسخة v$kVersion');
      return;
    }
    if (r.apkUrl == null) {
      snack(context, 'في نسخة ${r.tag} بس ملف التثبيت لسه مش جاهز. جرّب كمان شوية');
      return;
    }
    _pending = r;
    _skippedTag = null; // فحص يدوي = الشريط يرجع يظهر حتى لو اتقفل بـ ✕
    await _refreshBanner(r, force: true);
    if (context.mounted) await _showUpdateDialog(context, force: true);
  }

  /// أحدث نسخة تجريبية (pre-release) فيها A2R.apk وأحدث من المتثبتة، من رد الـ API بتاع قايمة النسخ.
  /// التحديث العادي عمره ما بيشوف التجريبي (بيقرا releases/latest بس، وGitHub بيستبعد التجريبي منها).
  static AppRelease? pickPreRelease(Object? json, String local) {
    if (json is! List) return null;
    AppRelease? best;
    for (final j in json) {
      if (j is! Map || j['prerelease'] != true || j['draft'] == true) continue;
      final tag = (j['tag_name'] ?? '').toString();
      String? apk;
      var size = 0;
      final assets = j['assets'];
      if (assets is List) {
        for (final a in assets) {
          if (a is! Map) continue;
          final name = (a['name'] ?? '').toString();
          final u = (a['browser_download_url'] ?? '').toString();
          if (!name.toLowerCase().endsWith('.apk') || u.isEmpty) continue;
          apk = u;
          size = a['size'] is int ? a['size'] as int : 0;
          if (name == 'A2R.apk') break;
        }
      }
      if (apk == null || !a2rIsNewer(tag, local, unknownLocalIsOld: true)) continue;
      if (best != null && !a2rIsNewer(tag, best.tag)) continue;
      final page = (j['html_url'] ?? '').toString();
      best = AppRelease(
          tag: tag,
          apkUrl: apk,
          size: size,
          pageUrl: page.isEmpty ? 'https://github.com/$kUpdateRepo/releases' : page);
    }
    return best;
  }

  /// ok=false: مقدرناش نوصل لـ GitHub.
  static Future<({bool ok, AppRelease? r})> fetchPreRelease() async {
    final c = _client();
    try {
      final req = await c.getUrl(Uri.parse('https://api.github.com/repos/$kUpdateRepo/releases?per_page=30'));
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final res = await req.close().timeout(const Duration(seconds: 20));
      final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) return (ok: false, r: null);
      return (ok: true, r: pickPreRelease(jsonDecode(body), kVersion));
    } catch (e) {
      AppLog.i('prerelease: $e');
      return (ok: false, r: null);
    } finally {
      c.close(force: true);
    }
  }

  /// ضغطة طويلة مخفية (ثانيتين) على «دوّر على تحديث»: لأحمد بس عشان يجرّب النسخة قبل ما ينشرها.
  /// مبيظهرش لوحده أبداً، ومبيغيّرش التحديث العادي.
  static Future<void> testerCheck(BuildContext context) async {
    if (_downloading || _dialogOpen) return;
    final nav = Navigator.of(context, rootNavigator: true);
    _dialogOpen = true;
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => const Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          content: Row(children: [
            SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
            SizedBox(width: 16),
            Expanded(child: Text('بندوّر على نسخة تجريبية...')),
          ]),
        ),
      ),
    ));
    final got = await fetchPreRelease();
    nav.pop();
    _dialogOpen = false;
    if (!context.mounted) return;
    if (!got.ok) {
      snack(context, 'مقدرناش نوصل لـ GitHub دلوقتي. اتأكد من النت وجرّب تاني');
      return;
    }
    final r = got.r;
    if (r == null) {
      snack(context, 'مفيش نسخة تجريبية أحدث');
      return;
    }
    final lbl = await _offerLabel(r, 'جرّبها');
    if (!context.mounted) return;
    _dialogOpen = true;
    try {
      final go = await askYesNo(context, 'نسخة تجريبية ${r.tag} — جرّبها؟',
          'النسخة اللي عندك v$kVersion. دي لسه متنشرتش للموظفين. بتتثبت فوق القديم وشغلك وملفاتك بيفضلوا زي ما هما.${lbl.extra}',
          yes: lbl.btn, no: 'لا');
      if (go && context.mounted) await _install(context, r);
    } finally {
      _dialogOpen = false;
    }
  }

  static Future<void> _install(BuildContext context, AppRelease r,
      {bool fromBanner = false}) async {
    final url = r.apkUrl;
    if (url == null) return;
    _downloading = true;
    await _UpdDl.pruneOlderThan(r.tag, (a, b) => a2rIsNewer(a, b));
    final st = await _UpdDl.status(r.tag, url, r.size);
    File? apk = st.done && st.path != null ? File(st.path!) : null;
    var got = st.got;
    var total = st.total;
    var cancelled = false;
    if (apk == null) {
      final progress =
          ValueNotifier<double?>(total > 0 ? got / total : null);
      HttpClient? client;
      final nav = Navigator.of(context, rootNavigator: true);
      if (fromBanner) {
        // التنزيل بيبان في الشريط نفسه (زي Contacts) و✕ مقفول وهو بينزل
        var lastPct = -1;
        void showDl(double? v) {
          final pct = v == null ? -1 : (v * 100).round();
          if (pct == lastPct) return;
          lastPct = pct;
          updBanner.value = UpdBannerState(r,
              downloading: true,
              progress: v,
              received: total > 0 && v != null ? (v * total).round() : got,
              total: total,
              onCancel: () {
                cancelled = true;
                client?.close(force: true);
              });
        }

        showDl(progress.value);
        progress.addListener(() => showDl(progress.value));
      }
      // نافذة تحميل واضحة في النص زي CAM/زي الأول، والشريط بيحدّث حالته
      // تحتها بكل خياراته زي ما هو.
      {
        unawaited(showDialog<void>(
        context: context,
        useRootNavigator: true,
        barrierDismissible: false,
        builder: (c) => PopScope(
          canPop: false,
          child: Directionality(
            textDirection: TextDirection.rtl,
            child: AlertDialog(
              title: Text('بننزّل ${r.tag}'),
              content: ValueListenableBuilder<double?>(
                valueListenable: progress,
                builder: (context, v, child) => Column(mainAxisSize: MainAxisSize.min, children: [
                  LinearProgressIndicator(value: v),
                  const SizedBox(height: 10),
                  Text(v == null ? 'استنى شوية...' : '${(v * 100).round()}%',
                      style: const TextStyle(
                          fontSize: 20, fontWeight: FontWeight.bold)),
                  if (total > 0 && v != null) ...[
                    const SizedBox(height: 4),
                    Text('${_updMb((v * total).round())} من ${_updMb(total)}'),
                  ],
                ]),
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    cancelled = true; // وقف آمن: اللي نزل بيتحفظ وبيتكمل بعدين
                    client?.close(force: true);
                  },
                  child: const Text('وقف واستكمل بعدين'),
                ),
              ],
            ),
          ),
        ),
        ));
      }
      try {
        final res = await _UpdDl.download(
          tag: r.tag,
          url: url,
          size: r.size,
          onProgress: (p) => progress.value = p,
          isCancelled: () => cancelled,
          onClient: (c) => client = c,
        );
        apk = res.file;
        got = res.got;
        total = res.total;
      } catch (e, st2) {
        if (!cancelled) AppLog.e('update.download', e, st2);
        final st3 = await _UpdDl.status(r.tag, url, r.size);
        got = st3.got;
        total = st3.total;
        apk = st3.done && st3.path != null ? File(st3.path!) : null;
      } finally {
        nav.pop(); // قفل نافذة التحميل
        progress.dispose();
      }
    }
    _downloading = false;
    if (!context.mounted) return;
    final pct = total > 0 ? (got * 100 ~/ total) : 0;
    if (cancelled || apk == null) {
      if (fromBanner) {
        // اللي نزل محفوظ والشريط بيقول وقف عند كام % (زي Contacts)
        updBanner.value = UpdBannerState(r,
            partial: got > 0,
            received: got,
            total: total,
            error: got > 0
                ? 'التنزيل وقف عند $pct% — دوس «استكمال التحميل» وهنكمّل من مكان ما وقف.'
                : 'مش قادر ينزل التحديث، جرّب تاني.');
        return;
      }
      if (cancelled) {
        snack(context,
            'وقفنا التحميل عند $pct% — دوس «دوّر على تحديث» وهيكمل من مكانه');
        return;
      }
      if (got > 0) {
        snack(context,
            'التحميل وقف عند $pct% — دوس «دوّر على تحديث» وهيكمل من مكانه');
        return;
      }
      await _offerBrowser(context, r, 'التنزيل ماكملش');
      return;
    }
    // قبل التثبيت: نفس الحزمة + أحدث + نفس التوقيع (زي Contacts)
    if (!await _verifyApk(apk.path)) {
      await _UpdDl._clear();
      if (fromBanner) {
        updBanner.value = UpdBannerState(r,
            total: r.size, error: 'الملف اللي نزل مش صالح، نزّله تاني.');
        return;
      }
      if (context.mounted) {
        snack(context, 'الملف اللي نزل مش صالح، نزّله تاني من «دوّر على تحديث»');
      }
      return;
    }
    if (fromBanner) {
      // كامل وجاهز: الشريط بيقول «اتنزل» + «تثبيت» ويفضل لو التثبيت ماكملش
      updBanner.value =
          UpdBannerState(r, ready: true, received: got, total: total);
    }
    if (!context.mounted) return;
    await _openInstaller(context, apk, r);
  }

  static Future<void> _openInstaller(BuildContext context, File apk, AppRelease r) async {
    try {
      // أندرويد 8+: لازم «السماح بتثبيت تطبيقات من المصدر ده» لـ A2R (أول مرة بس).
      final st = await Permission.requestInstallPackages.status;
      if (!st.isGranted) {
        if (!context.mounted) return;
        final ok = await askYesNo(context, 'إذن تثبيت التحديث',
            'أول مرة بس: هتفتح صفحة «تثبيت تطبيقات غير معروفة». فعّل «السماح من المصدر ده» لـ A2R وارجع بزرار الرجوع، والتثبيت هيكمل.',
            yes: 'افتح', no: 'بعدين');
        if (!ok) return;
        await Permission.requestInstallPackages.request();
      }
      final res = await OpenFilex.open(apk.path, type: 'application/vnd.android.package-archive');
      if (res.type != ResultType.done) throw StateError('${res.type}: ${res.message}');
    } catch (e, st) {
      AppLog.e('update.install', e, st);
      if (context.mounted) await _offerBrowser(context, r, 'شاشة التثبيت مفتحتش');
    }
  }

  /// لو التنزيل أو التثبيت فشل (زي TLS على تليفونات قديمة): نفتح رابط التحديث في المتصفح.
  static Future<void> _offerBrowser(BuildContext context, AppRelease r, String title) async {
    final go = await askYesNo(context, title,
        'تقدر تنزّل التحديث ${r.tag} من المتصفح وتثبّته من التنزيلات.',
        yes: 'افتح في المتصفح', no: 'بعدين');
    if (!go) return;
    final url = r.apkUrl ?? r.pageUrl;
    try {
      final ok = await _kUpdateChannel.invokeMethod<bool>('openUrl', url);
      if (ok == true) return;
    } catch (e, st) {
      AppLog.e('update.browser', e, st);
    }
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) snack(context, 'مقدرناش نفتح المتصفح. الرابط اتنسخ: افتح المتصفح والصقه');
  }
}

// =====================================================================
//  الشاشة الرئيسية
// =====================================================================


// =====================================================================
//  فتح ملف من بره البرنامج («فتح باستخدام» / مشاركة) — بيفتح على طول من
//  غير واجهة بداية ولا سؤال، والبرنامج بيفهم لوحده:
//  صورة → الباتش على طول، وPDF → ملف إيصالات الدفع على التعديل على طول.
//  صفحات الملف تظهر زي ما هي بالظبط من غير إضافة عليها، والإضافة على
//  الصفحة الجديدة اللي الموظف يضيفها بس.
// =====================================================================
class OpenedFiles {
  static const _ch = MethodChannel('a2r/open_files');

  /// بيزيد لما ملف يوصل والبرنامج شغال، عشان الشاشة الرئيسية تفتحه.
  static final ValueNotifier<int> signal = ValueNotifier<int>(0);

  static void init() {
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'opened') signal.value++;
      return null;
    });
  }

  /// ملفات وصلت قبل ما الشاشة الرئيسية تفتح (واجهة البداية لسه ظاهرة).
  static final List<OpenedFile> _early = [];

  /// في ملف مستني يتفتح؟ بيتنقل للانتظار هنا عشان الشاشة الرئيسية تاخده
  /// بعد ما واجهة البداية تتخطى، ومفيش حاجة بتضيع.
  static Future<bool> checkEarly() async {
    _early.addAll(await takePending());
    return _early.isNotEmpty;
  }

  /// كل الملفات المستنية (اللي وصلت بدري + اللي وصلت دلوقتي).
  static Future<List<OpenedFile>> takeAll() async {
    final out = [..._early, ...await takePending()];
    _early.clear();
    return out.where((e) => e.path.isNotEmpty && File(e.path).existsSync()).toList();
  }

  static bool isPdf(String path) => path.toLowerCase().endsWith('.pdf');

  /// الملفات اللي وصلت من بره ولسه متفتحتش (نسخ جوه البرنامج، الأصل بره زي ما هو).
  static Future<List<OpenedFile>> takePending() async {
    try {
      final r = await _ch.invokeListMethod<Object?>('takePending');
      return [
        for (final e in r ?? const <Object?>[])
          if (OpenedFile.fromMap(e) case final f?)
            if (f.path.isNotEmpty && File(f.path).existsSync()) f
      ];
    } catch (e, st) {
      // نسخة قديمة من غير القناة دي: مفيش ملفات جاية، والبرنامج يكمل عادي.
      AppLog.e('opened.takePending', e, st);
      return const [];
    }
  }

  /// اختيار ملف من جوه البرنامج بمختار النظام: بيظهر كل التطبيقات اللي على
  /// الجهاز (متصفحات، صور، ملفات) والموظف يختار منها، مش قايمة أسماء ملفات.
  /// [pdfOnly] لملف الإيصالات (PDF بس)، وغير كده PDF وصور والتمييز بالمكان:
  /// صورة للباتش وPDF للإيصالات. بيرجّع مسار نسخة جوه البرنامج أو null لو لغى.
  static Future<OpenedFile?> pickFile({bool pdfOnly = false}) async {
    final r = await _ch.invokeMethod<Object?>('pickFile', {'pdfOnly': pdfOnly});
    final f = OpenedFile.fromMap(r);
    return (f == null || f.path.isEmpty) ? null : f;
  }

  /// صفحات الـ PDF صور JPEG (الترجمة بتحصل في النيتف بـ PdfRenderer).
  static Future<List<String>> _renderPdf(String pdfPath) async {
    final dir = Directory(
        '${(await Store.dir()).path}/pdf_pages_${DateTime.now().microsecondsSinceEpoch}');
    await dir.create(recursive: true);
    final r = await _ch.invokeListMethod<String>(
        'renderPdf', {'path': pdfPath, 'outDir': dir.path});
    final pages = (r ?? const <String>[]).where((e) => File(e).existsSync()).toList();
    if (pages.isEmpty) throw Exception('الملف ده مفيهوش صفحات مقروءة');
    return pages;
  }

  /// نسخة الملف اللي وصلت من بره بتروح «ملفاتي» لو مفتحناهاش، ومبتتمسحش.
  static Future<void> archiveCopy(String path) async {
    try {
      final f = File(path);
      if (!await f.exists()) return;
      final base = path.split('/').last;
      final dst =
          '${(await Store.dir()).path}/opened_${DateTime.now().microsecondsSinceEpoch}_$base';
      await f.copy(dst);
      await Store.archivePath(dst);
      await f.delete();
    } catch (e, st) {
      AppLog.e('opened.archiveCopy', e, st);
    }
  }

  /// PDF (أو أكتر) → صور صفحات محفوظة جاهزة تبقى صفحات ملف إيصالات.
  /// على النجاح نسخ الـ PDF المؤقتة بتتمسح (الأصل بره البرنامج زي ما هو)،
  /// وعلى الفشل بتروح «ملفاتي» ومفيش حاجة بتضيع.
  static Future<List<String>> pdfPagesToReceiptImages(List<String> pdfPaths) async {
    Store.working++;
    final out = <String>[];
    try {
      for (final pdf in pdfPaths) {
        final pages = await _renderPdf(pdf);
        for (final pg in pages) {
          final saved = await persistImage(
              pg, 'r_${DateTime.now().microsecondsSinceEpoch}.jpg',
              filter: ScanFilter.original,
              applyNow: false,
              keepOriginal: true,
              profile: ImageQualityProfile.receipts);
          await Store.setEnhanced(saved, true); // صفحة جاهزة: مفيش فلتر تلقائي عليها
          await Store.setAsIs(saved, true); // صفحة الملف زي ما هي: مفيش ورقة جديدة عليها
          out.add(saved);
          await Store.del(pg); // صورة الصفحة المؤقتة اتحفظت خلاص في المسودة
        }
      }
      for (final pdf in pdfPaths) {
        await Store.del(pdf); // نسخة مؤقتة، الأصل بره البرنامج متلمسش
      }
      return out;
    } catch (e, st) {
      AppLog.e('opened.pdfPages', e, st);
      for (final pdf in pdfPaths) {
        await archiveCopy(pdf);
      }
      for (final x in out) {
        await Store.archivePath(x); // الصفحات اللي اتجهزت متضيعش
      }
      rethrow;
    } finally {
      Store.working--;
    }
  }

  /// ملف أو صورة من مختار النظام → صفحات سكانر محفوظة زي ما هي بالظبط
  /// (PDF: كل صفحة صفحة سكانر، صورة: صفحة واحدة)، من غير فلتر ولا قص تلقائي.
  /// على الفشل النسخة بتروح «ملفاتي» ومفيش حاجة بتضيع.
  static Future<List<String>> fileToScanPages(String picked) async {
    Store.working++;
    final out = <String>[];
    try {
      if (isPdf(picked)) {
        final pages = await _renderPdf(picked);
        for (final pg in pages) {
          final saved = await persistImage(
              pg, 'scan_${DateTime.now().microsecondsSinceEpoch}.jpg',
              filter: ScanFilter.original,
              applyNow: false,
              keepOriginal: true,
              profile: ImageQualityProfile.receipts);
          await Store.setEnhanced(saved, true); // صفحة جاهزة: مفيش فلتر تلقائي عليها
          out.add(saved);
          await Store.del(pg);
        }
        await Store.del(picked); // نسخة مؤقتة، الأصل بره البرنامج متلمسش
      } else {
        final saved = await persistImage(
            picked, 'scan_${DateTime.now().microsecondsSinceEpoch}.jpg',
            filter: ScanFilter.original,
            applyNow: false,
            keepOriginal: true,
            profile: ImageQualityProfile.receipts);
        await Store.setEnhanced(saved, true);
        out.add(saved);
        await Store.del(picked);
      }
      return out;
    } catch (e, st) {
      AppLog.e('opened.fileToScanPages', e, st);
      await archiveCopy(picked);
      for (final x in out) {
        await Store.archivePath(x);
      }
      rethrow;
    } finally {
      Store.working--;
    }
  }

  /// صورة (أو أكتر) من بره → صور باتش محفوظة بنفس طريقة صورة الباتش من المعرض.
  static Future<List<String>> imagesToBatchImages(List<String> paths) async {
    Store.working++;
    final out = <String>[];
    try {
      for (final x in paths) {
        final saved = await persistImage(
            x, 'batch_${DateTime.now().microsecondsSinceEpoch}.jpg',
            filter: ScanFilter.adaptive,
            applyNow: false,
            profile: ImageQualityProfile.batch);
        await Store.setAsIs(saved, true); // الصورة زي ما هي: مفيش ورقة جديدة عليها
        out.add(saved);
      }
      for (final x in paths) {
        await Store.del(x); // نسخة مؤقتة، الأصل بره البرنامج متلمسش
      }
      return out;
    } catch (e, st) {
      AppLog.e('opened.batchImages', e, st);
      for (final x in paths) {
        await archiveCopy(x);
      }
      for (final x in out) {
        await Store.archivePath(x);
      }
      rethrow;
    } finally {
      Store.working--;
    }
  }
}


/// ملف وصل من بره البرنامج: نسخة مؤقتة جوه البرنامج + عنوان الأصل بره
/// (URI) واسمه ونوعه، عشان الحفظ يرجع على نفس الملف في مكانه.
class OpenedFile {
  final String path; // نسخة الشغل جوه البرنامج
  final String uri; // عنوان الأصل بره (فاضي لو ملف داخلي)
  final String name;
  final String mime;
  const OpenedFile({required this.path, this.uri = '', this.name = '', this.mime = ''});
  bool get isPdf =>
      mime == 'application/pdf' || path.toLowerCase().endsWith('.pdf') ||
      name.toLowerCase().endsWith('.pdf');
  static OpenedFile? fromMap(Object? v) {
    if (v is String) {
      return v.isEmpty ? null : OpenedFile(path: v, name: v.split('/').last);
    }
    if (v is Map) {
      String g(String k) => (v[k] ?? '').toString();
      if (g('path').isEmpty && g('uri').isEmpty) return null;
      return OpenedFile(path: g('path'), uri: g('uri'), name: g('name'), mime: g('mime'));
    }
    return null;
  }
}

/// أصل ملف اتفتح من بره (واتساب/مختار النظام) ولسه شغالين عليه:
/// الحفظ على نفس الملف بيكتب فوق الأصل بنفس الـ URI، وإنشاء جديد
/// بيفتح مختار النظام. [snap] بصمة الحالة آخر مرة اتحفظت/اتفتحت،
/// وأي اختلاف عنها = تعديل لسه متحفظش على الأصل.
class ExternalOrigin {
  String uri;
  String name;
  String mime;
  String snap;
  ExternalOrigin({required this.uri, required this.name, this.mime = '', this.snap = ''});
  bool get isPdf => mime == 'application/pdf' || name.toLowerCase().endsWith('.pdf');
  String toJson() => jsonEncode({'u': uri, 'n': name, 'm': mime, 's': snap});
  static ExternalOrigin? fromJson(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final j = jsonDecode(raw);
      // ملف اتفتح من زرار الفولدر/من بره ولسه عنوانه مش معانا: الاسم لوحده
      // كفاية عشان يتعرف إنه ملف خارجي، والحفظ هيطلب اختيار نفس الملف مرة واحدة
      if (j is! Map ||
          ((j['u'] ?? '').toString().isEmpty && (j['n'] ?? '').toString().isEmpty)) {
        return null;
      }
      return ExternalOrigin(
          uri: j['u'].toString(),
          name: (j['n'] ?? '').toString(),
          mime: (j['m'] ?? '').toString(),
          snap: (j['s'] ?? '').toString());
    } catch (_) {
      return null;
    }
  }

  static String keyOf(bool batch) => batch ? 'extOriginBatch' : 'extOriginReceipts';
  static Future<ExternalOrigin?> load(bool batch) async =>
      fromJson((await SharedPreferences.getInstance()).getString(keyOf(batch)));
  static Future<void> store(bool batch, ExternalOrigin? o) async {
    final p = await SharedPreferences.getInstance();
    if (o == null) {
      await p.remove(keyOf(batch));
    } else {
      await p.setString(keyOf(batch), o.toJson());
    }
  }
}

class ExternalSaveError implements Exception {
  final String message;
  final bool offerNew; // ينفع نعرض «إنشاء ملف جديد» بديل
  const ExternalSaveError(this.message, {this.offerNew = false});
  @override
  String toString() => message;
}

/// نتيجة الحفظ على نفس الملف: اتحفظ، أو المستخدم اختار ملف جديد،
/// أو وقف من غير حفظ (إلغاء/ملف تاني/فشل) ومفيش حفظ صامت حصل.
enum ExternalSameOutcome { saved, wantNew, aborted }

/// حفظ تعديل ملف مفتوح من بره: على نفس الملف في مكانه، أو ملف جديد
/// بمختار النظام. مفيش حفظ صامت في مكان تاني أبداً.
class ExternalSave {
  static String fileSnap(String path) {
    try {
      final f = File(path);
      if (!f.existsSync()) return '$path#missing';
      final st = f.statSync();
      return '$path#${st.size}#${st.modified.millisecondsSinceEpoch}';
    } catch (_) {
      return '$path#err';
    }
  }

  static String snapOf(List<String> paths, [String extra = '']) =>
      '${[for (final p in paths) fileSnap(p)].join('|')}#$extra';

  /// بصمة شاملة لأي تعديل: ملف الصورة ونسختها الأصلية وكل إعدادات التعديل
  /// المتسجلة عليها (فلتر/تدوير/زاوية/تباين/سطوع/حدة/مستويات/فلتر منطقة
  /// في edit، ولسه مش مرسوم pendingEdit، وورقة البيانات notag/asis،
  /// والتحسين الجاهز enh، ومكان الورقة pos، والجودة) + مفاتيح عامة
  /// [prefKeys] + [extra] من الشاشة (ترتيب/اختيار فلتر/علامات...).
  /// كده أي تعديل ولو بسيط بيغيّر البصمة ويظهر اختيار الحفظ، مش بس
  /// القص والمسح والإضافة اللي بيغيّروا مسار الملف أو عدد الصفحات.
  static Future<String> snapOfAsync(List<String> paths,
      [String extra = '', List<String> prefKeys = const []]) async {
    final p = await SharedPreferences.getInstance();
    String perPath(String path) => [
          fileSnap(path),
          fileSnap(Store.baseOf(path)),
          p.getString('edit:$path') ?? '',
          p.getBool('pendingEdit:$path') ?? false,
          p.getBool('notag:$path') ?? false,
          p.getBool('asis:$path') ?? false,
          p.getBool('enh:$path') ?? false,
          p.getString('pos:$path') ?? '',
          p.getString('quality:$path') ?? '',
        ].join(',');
    final globals = [for (final k in prefKeys) '$k=${p.get(k)}'].join(',');
    return 'v2:${[for (final path in paths) perPath(path)].join('|')}#$extra#$globals';
  }

  static String extOf(String name, String mime, String fallback) {
    final n = name.toLowerCase();
    for (final e in ['pdf', 'png', 'jpg', 'jpeg', 'webp']) {
      if (n.endsWith('.$e')) return e == 'jpeg' ? 'jpg' : e;
    }
    return switch (mime) {
      'application/pdf' => 'pdf',
      'image/png' => 'png',
      'image/webp' => 'webp',
      'image/jpeg' => 'jpg',
      _ => fallback,
    };
  }

  static String mimeOfExt(String ext) => switch (ext) {
        'pdf' => 'application/pdf',
        'png' => 'image/png',
        'webp' => 'image/webp',
        _ => 'image/jpeg',
      };

  /// اسم مقترح للملف الجديد: نفس اسم الأصل + «معدّل» (يقدر يغيّره في المختار).
  static String suggestedName(ExternalOrigin o, String ext) {
    var base = o.name.trim();
    base = base.replaceAll(RegExp(r'\.[^.]+$'), '');
    if (base.isEmpty) base = 'ملف';
    return '$base معدّل.$ext';
  }

  /// الصورة المعدّلة طالعة JPEG؛ لو الأصل PNG بنحوّلها PNG عشان الامتداد
  /// والنوع يفضلوا صح في نفس الملف.
  static Future<Uint8List> asFormat(Uint8List jpg, String ext) async {
    if (ext == 'webp') {
      final sz = await imageSize(jpg);
      return FlutterImageCompress.compressWithList(jpg,
          minWidth: sz.w, minHeight: sz.h, quality: 92, format: CompressFormat.webp);
    }
    if (ext != 'png') return jpg;
    final img = await decodeImage(jpg);
    try {
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      if (bd == null) throw const ExternalSaveError('تعذر تجهيز الصورة بصيغة PNG');
      return bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
    } finally {
      img.dispose();
    }
  }

  /// PDF بصفحات الصور زي ما هي بالظبط (كل صفحة على مقاس صورتها، من غير
  /// ورقة ولا هوامش جديدة) — للحفظ على ملف PDF الأصلي من السكانر.
  static Future<Uint8List> plainPdf(List<Uint8List> pageBytes) async {
    final doc = pw.Document();
    for (final raw in pageBytes) {
      final bytes = await pdfPageJpeg(raw);
      final sz = await imageSize(bytes);
      const w = 595.0;
      final h = sz.w > 0 ? w * sz.h / sz.w : w;
      final image = pw.MemoryImage(bytes);
      doc.addPage(pw.Page(
        pageFormat: PdfPageFormat(w, h),
        margin: pw.EdgeInsets.zero,
        build: (_) => pw.Image(image, width: w, height: h),
      ));
      await Future.delayed(Duration.zero);
    }
    return doc.save();
  }

  static Future<bool> canWrite(String uri, [String name = '']) async {
    if (uri.isEmpty) return false;
    try {
      return await OpenedFiles._ch
              .invokeMethod<bool>('canWrite', {'uri': uri, 'name': name}) ??
          false;
    } catch (e, st) {
      AppLog.e('extSave.canWrite', e, st);
      return false;
    }
  }

  /// كتابة ملف جاهز فوق عنوان بره. error فاضية = نجاح، وpermission يعني
  /// الفشل سببه إذن الكتابة (العنوان جاي قراية بس من تطبيق تاني).
  static Future<({String? error, bool permission})> writeUri(String uri, String path,
      [String name = '']) async {
    try {
      final r = await OpenedFiles._ch.invokeMapMethod<String, Object?>(
          'writeUri', {'uri': uri, 'path': path, 'name': name});
      if (r?['ok'] == true) return (error: null, permission: false);
      return (
        error: (r?['error'] ?? 'تعذر الكتابة على الملف').toString(),
        permission: r?['code'] == 'permission'
      );
    } catch (e, st) {
      AppLog.e('extSave.writeUri', e, st);
      return (error: errText(e), permission: false);
    }
  }

  /// إذن الوصول لكل الملفات: من غيره النظام مش بيوري التطبيق ملفات
  /// التطبيقات التانية، فمكان الأصلي ما بيتعرفش والمختار بيفتح «الأحدث»
  /// والملف مش بينهم. بالإذن ده مرة واحدة الحفظ بيبقى مباشر.
  static Future<bool> allFilesAccess() async {
    try {
      return await OpenedFiles._ch.invokeMethod<bool>('allFilesAccess') ?? false;
    } catch (e, st) {
      AppLog.e('extSave.allFiles', e, st);
      return false;
    }
  }

  static Future<bool> requestAllFiles() async {
    try {
      return await OpenedFiles._ch.invokeMethod<bool>('requestAllFiles') ?? false;
    } catch (e, st) {
      AppLog.e('extSave.requestAllFiles', e, st);
      return false;
    }
  }

  /// اختيار نفس الملف الأصلي مرة واحدة من مختار النظام
  /// (ACTION_OPEN_DOCUMENT بإذن كتابة ثابت) لما العنوان اللي وصل من
  /// تطبيق تاني (POS2/واتساب) يكون قراية بس. النيتف بيتأكد إن المختار
  /// هو الأصلي نفسه (عنوان/مسار/اسم وحجم) قبل ما يرجّع status ok،
  /// وdifferent يعني اختار ملف تاني، وcancelled يعني لغى،
  /// وnotWritable يعني المكان المختار منه مدّاش إذن كتابة.
  static Future<({String status, String uri, String name, String mime})> pickSameFile(
      ExternalOrigin o) async {
    var mime = o.mime;
    if (!mime.contains('/') || mime.endsWith('/*')) {
      final ext = extOf(o.name, '', '');
      mime = ext.isEmpty ? '' : mimeOfExt(ext);
    }
    final r = await OpenedFiles._ch.invokeMapMethod<String, Object?>(
        'pickSameFile', {'uri': o.uri, 'name': o.name, 'mime': mime});
    String g(String k) => (r?[k] ?? '').toString();
    return (
      status: g('status').isEmpty ? 'cancelled' : g('status'),
      uri: g('uri'),
      name: g('name'),
      mime: g('mime')
    );
  }

  /// حفظ على نفس الملف: لو إذن الكتابة موجود نكتب على طول، ولو العنوان
  /// قراية بس نطلب اختيار نفس الملف مرة واحدة من مختار النظام بإذن
  /// كتابة ثابت، وبعدها نكتب فوقه في مكانه ونحدّث عنوان الأصل
  /// ([persistOrigin]) عشان الحفظ الجاي يبقى مباشر. اختيار ملف تاني
  /// أو الإلغاء = رسالة واضحة ومفيش أي حفظ، لا على الأصلي ولا غيره.
  static Future<ExternalSameOutcome> saveSameInteractive(
      BuildContext context, ExternalOrigin o, String tmpPath,
      {required Future<void> Function() persistOrigin}) async {
    if (await canWrite(o.uri, o.name)) {
      final w = await writeUri(o.uri, tmpPath, o.name);
      if (w.error == null) return ExternalSameOutcome.saved;
      if (!w.permission) {
        if (!context.mounted) return ExternalSameOutcome.aborted;
        final wantNew = await askExternalNewInstead(
            context,
            'تعذر الحفظ على نفس الملف',
            'حاولنا نكتب فوق «${o.name}» في مكانه ومعرفناش: ${w.error}\nمفيش حاجة اتحفظت في مكان تاني. تقدر تعمل ملف جديد بالتعديل وتختار مكانه بنفسك.');
        return wantNew ? ExternalSameOutcome.wantNew : ExternalSameOutcome.aborted;
      }
      // الفشل إذن كتابة: نكمل لاختيار نفس الملف مرة واحدة
    }
    var title = 'محتاجين إذن كتابة على نفس الملف';
    var body =
        '«${o.name}» اتفتح من تطبيق تاني بإذن قراية بس، فمش هنقدر نكتب فوقه على طول.\nاسمح بالوصول لكل الملفات مرة واحدة وهنلاقي الملف في مكانه ونحفظ فوقه مباشر من غير ما تدوّر عليه في المختار. أو اختار نفس الملف «${o.name}» مرة واحدة من المختار عشان يدّينا إذن كتابة ثابت.';
    while (true) {
      if (!context.mounted) return ExternalSameOutcome.aborted;
      final granted = await allFilesAccess();
      if (!context.mounted) return ExternalSameOutcome.aborted;
      final choice = await askExternalPickSame(context, title, body,
          showAllFiles: !granted);
      if (choice == 'new') return ExternalSameOutcome.wantNew;
      if (choice == 'allfiles') {
        final opened = await requestAllFiles();
        if (!opened) {
          title = 'معرفناش نفتح صفحة الإذن';
          body =
              'افتح إعدادات التطبيق واسمح بـ«الوصول لكل الملفات»، أو اختار نفس الملف «${o.name}» من المختار. مفيش حاجة اتحفظت لسه.';
          continue;
        }
        if (context.mounted) {
          snack(context, 'فعّل «السماح بالوصول لإدارة كل الملفات» وارجع، وهنحفظ على طول');
        }
        // نستنى رجوعه من الإعدادات بالإذن، وبعدها نحفظ مباشر
        var saved = false;
        for (var i = 0; i < 180; i++) {
          await Future.delayed(const Duration(seconds: 1));
          if (!context.mounted) return ExternalSameOutcome.aborted;
          if (await canWrite(o.uri, o.name)) {
            final w = await writeUri(o.uri, tmpPath, o.name);
            if (w.error == null) {
              saved = true;
              break;
            }
            if (!w.permission) break;
          }
          if (await allFilesAccess()) {
            // الإذن اتفعّل بس الملف لسه مش باين: نكمل للحوار والمختار
            // هيفتح على مكانه بعد البحث في التخزين
            await Future.delayed(const Duration(seconds: 2));
            if (await canWrite(o.uri, o.name)) {
              final w = await writeUri(o.uri, tmpPath, o.name);
              if (w.error == null) saved = true;
            }
            break;
          }
        }
        if (saved) return ExternalSameOutcome.saved;
        title = 'لسه محتاجين إذن كتابة على نفس الملف';
        body =
            'لو فعّلت إذن الوصول لكل الملفات اختار نفس الملف «${o.name}» من المختار، والمفروض يفتح على مكانه على طول. أو اعمل ملف جديد بالتعديل. مفيش حاجة اتحفظت لسه.';
        continue;
      }
      if (choice != 'pick') {
        if (context.mounted) snack(context, 'مفيش حاجة اتحفظت على «${o.name}»');
        return ExternalSameOutcome.aborted;
      }
      ({String status, String uri, String name, String mime}) picked;
      try {
        picked = await pickSameFile(o);
      } catch (e, st) {
        AppLog.e('extSave.pickSame', e, st);
        if (context.mounted) {
          snack(context, 'تعذر فتح مختار النظام: ${errText(e)} (مفيش حاجة اتحفظت)');
        }
        return ExternalSameOutcome.aborted;
      }
      if (picked.status == 'cancelled') {
        title = 'لغيت اختيار نفس الملف';
        body =
            'مفيش حاجة اتحفظت على «${o.name}» ولا في مكان تاني. لو عايز تحفظ فوقه في مكانه اختار نفس الملف من مختار النظام، أو اعمل ملف جديد بالتعديل.';
        continue;
      }
      if (picked.status == 'different') {
        title = 'ده مش نفس الملف الأصلي';
        body =
            'الملف اللي اخترته${picked.name.isEmpty ? '' : ' «${picked.name}»'} مش مطابق للأصلي «${o.name}»، فمحفظناش عليه ولا على الأصلي. اختار نفس الملف «${o.name}» بالظبط، أو اعمل ملف جديد بالتعديل.';
        continue;
      }
      if (picked.status != 'ok' || picked.uri.isEmpty) {
        title = 'الملف ده لسه مش قابل للكتابة';
        body =
            'اخترت «${o.name}» بس المكان اللي اخترته منه مدّاش إذن كتابة، فمفيش حاجة اتحفظت. جرّب تختار نفس الملف من «الملفات» أو من مكانه الأصلي، أو اعمل ملف جديد بالتعديل.';
        continue;
      }
      // نفس الملف وبإذن كتابة ثابت: نحدّث عنوان الأصل ونحفظه قبل الكتابة،
      // عشان الحفظ الجاي يبقى مباشر حتى لو الكتابة دي فشلت لسبب تاني
      o.uri = picked.uri;
      if (picked.name.isNotEmpty) o.name = picked.name;
      if (picked.mime.isNotEmpty) o.mime = picked.mime;
      await persistOrigin();
      final w = await writeUri(o.uri, tmpPath, o.name);
      if (w.error == null) return ExternalSameOutcome.saved;
      if (!context.mounted) return ExternalSameOutcome.aborted;
      final wantNew = await askExternalNewInstead(
          context,
          'تعذر الحفظ على نفس الملف',
          'اخترت نفس الملف «${o.name}» وخدنا إذن الكتابة، بس الكتابة فوقه فشلت: ${w.error}\nمفيش حاجة اتحفظت في مكان تاني، والحفظ الجاي على نفس الملف هيبقى مباشر. تقدر تعمل ملف جديد بالتعديل دلوقتي.');
      return wantNew ? ExternalSameOutcome.wantNew : ExternalSameOutcome.aborted;
    }
  }

  /// إنشاء ملف جديد بمختار النظام (الموظف يختار المكان والاسم بنفسه).
  /// null = لغى الاختيار، ومفيش حاجة اتحفظت في أي مكان.
  static Future<OpenedFile?> createFile(String name, String mime) async {
    final r = await OpenedFiles._ch
        .invokeMethod<Object?>('createFile', {'name': name, 'mime': mime});
    return OpenedFile.fromMap(r);
  }
}


// =====================================================================
//  التراجع العام: لقطات حالة الشاشة (ملفات + إعدادات) خطوة خطوة
// =====================================================================

/// تاريخ تراجع/إعادة عام: كل خطوة بصمتها، والدوسة بترجع خطوة واحدة.
/// تعديل جديد بعد التراجع بيلغي الإعادة (زي أي محرر).
class A2RUndoHistory<T> {
  A2RUndoHistory(this.fpOf, {this.cap = 15});
  final String Function(T) fpOf;
  final int cap;
  final List<T> _s = [];
  int _i = -1;
  T? get current => _i >= 0 && _i < _s.length ? _s[_i] : null;
  bool get canUndo => _i > 0;
  bool get canRedo => _i >= 0 && _i < _s.length - 1;
  int get length => _s.length;

  /// بيضيف خطوة لو بصمتها مختلفة عن الحالية. true = اتضافت فعلاً.
  bool push(T v) {
    final cur = current;
    if (cur != null && fpOf(cur) == fpOf(v)) return false;
    _s.removeRange(_i + 1, _s.length);
    _s.add(v);
    while (_s.length > cap) {
      _s.removeAt(0);
    }
    _i = _s.length - 1;
    return true;
  }

  T? undo() {
    if (!canUndo) return null;
    _i--;
    return _s[_i];
  }

  T? redo() {
    if (!canRedo) return null;
    _i++;
    return _s[_i];
  }
}

/// لقطة حالة شاشة: نسخ من الملفات (في كاش التراجع) + قيم الإعدادات
/// المرتبطة بيها، عشان الرجوع يبقى لنفس الحالة بالظبط (نفس المسارات
/// ونفس وقت تعديل الملفات، فبصمة «اتعدّل ولسه متحفظش» ترجع زي الأصل
/// وشريط الحفظ يختفي لو رجعنا للحالة الأصلية).
class UndoSnap {
  final String fp;
  final Map<String, Object?> prefs; // قيمة null = المفتاح مكانش موجود
  final Map<String, String> files; // المسار الأصلي -> نسخة الكاش
  final Map<String, int> mtimes; // المسار الأصلي -> وقت تعديله وقت اللقطة
  final Map<String, String> extra;
  const UndoSnap(this.fp, this.prefs, this.files, this.mtimes,
      [this.extra = const {}]);
}

/// مراقب تراجع لشاشة واحدة: بيلقط الحالة أول ما تجهز (الأساس)، وبعد
/// كل تعديل يستقر بيلقط خطوة جديدة. التراجع/الإعادة بيرجّعوا اللقطة
/// والشاشة تعيد تحميل حالتها منها. مفيش لقط أثناء عملية شغالة (busy)
/// عشان منلقطش حالة في النص.
class ScreenUndo {
  ScreenUndo({
    required this.fingerprint,
    required this.capture,
    required this.restore,
    required this.isBusy,
    required this.onChanged,
    this.onError,
  });
  final Future<String> Function() fingerprint;
  final Future<UndoSnap> Function(String fp) capture;
  final Future<void> Function(UndoSnap snap) restore;
  final bool Function() isBusy;
  final void Function() onChanged;
  final void Function(String msg)? onError;

  final _hist = A2RUndoHistory<UndoSnap>((s) => s.fp);
  bool _working = false;
  String? _pendingFp;
  Timer? _deb;

  bool get canUndo => _hist.canUndo || _pendingFp != null;
  bool get canRedo => _hist.canRedo && _pendingFp == null;
  bool get working => _working;

  void dispose() => _deb?.cancel();

  /// بتتنادى دورياً من الشاشة (مع فحص الحفظ الخارجي). أول حالة مستقرة
  /// هي الأساس، وأي تغيير بعدها بيتلقط بعد ما يستقر لحظة.
  Future<void> tick() async {
    if (_working || isBusy()) return;
    try {
      final fp = await fingerprint();
      if (fp == _hist.current?.fp) {
        if (_pendingFp != null) {
          _pendingFp = null;
          onChanged();
        }
        return;
      }
      if (_hist.current == null) {
        await _push(fp); // الأساس: حالة الفتح
        return;
      }
      if (_pendingFp == fp) return;
      _pendingFp = fp;
      onChanged(); // زرار التراجع ينوّر على طول
      _deb?.cancel();
      _deb = Timer(const Duration(milliseconds: 800), () async {
        if (_working || isBusy()) return;
        try {
          final fp2 = await fingerprint();
          if (fp2 != _hist.current?.fp) await _push(fp2);
        } catch (e, st) {
          AppLog.e('undo.tick', e, st);
        } finally {
          _pendingFp = null;
          onChanged();
        }
      });
    } catch (e, st) {
      AppLog.e('undo.tick', e, st);
    }
  }

  /// لقطة متأكدة: لو الحالة اتغيّرت وهي بتتلقط (تعديل سريع ورا
  /// تعديل) بنعيد اللقط على الحالة الجديدة، عشان مفيش خطوة تتسجل
  /// بمحتوى حالة تانية والتراجع يبان إنه معملش حاجة.
  Future<UndoSnap> _captureStable(String fp) async {
    var cur = fp;
    UndoSnap? snap;
    for (var i = 0; i < 3; i++) {
      snap = await capture(cur);
      final fp2 = await fingerprint();
      if (fp2 == cur) return snap;
      cur = fp2;
    }
    final s = snap!;
    return UndoSnap(cur, s.prefs, s.files, s.mtimes, s.extra);
  }

  Future<void> _push(String fp) async {
    _working = true;
    try {
      final snap = await _captureStable(fp);
      if (_hist.push(snap)) onChanged();
    } finally {
      _working = false;
    }
  }

  /// قبل التراجع/الإعادة: لو في تعديل لسه متلقطش بنلقطه الأول، عشان
  /// الإعادة ترجّعه زي ما هو ومفيش تعديل يضيع.
  Future<void> _capturePending() async {
    final fp = await fingerprint();
    if (fp != _hist.current?.fp) {
      final snap = await _captureStable(fp);
      _hist.push(snap);
    }
    _pendingFp = null;
  }

  Future<void> undo() async {
    if (_working || isBusy()) return;
    _deb?.cancel();
    _working = true;
    try {
      await _capturePending();
      final target = _hist.undo();
      if (target == null) return;
      try {
        await restore(target);
      } catch (e, st) {
        _hist.redo(); // الرجوع فشل: نفضل على الخطوة الحالية
        AppLog.e('undo.restore', e, st);
        onError?.call('تعذر التراجع: ${errText(e)}');
        return;
      }
      HapticFeedback.selectionClick();
      onChanged();
    } catch (e, st) {
      AppLog.e('undo.undo', e, st);
      onError?.call('تعذر التراجع: ${errText(e)}');
    } finally {
      _working = false;
      onChanged();
    }
  }

  Future<void> redo() async {
    if (_working || isBusy()) return;
    _deb?.cancel();
    _working = true;
    try {
      await _capturePending(); // تعديل جديد بعد تراجع بيلغي الإعادة
      final target = _hist.redo();
      if (target == null) return;
      try {
        await restore(target);
      } catch (e, st) {
        _hist.undo();
        AppLog.e('undo.restore', e, st);
        onError?.call('تعذرت الإعادة: ${errText(e)}');
        return;
      }
      HapticFeedback.selectionClick();
      onChanged();
    } catch (e, st) {
      AppLog.e('undo.redo', e, st);
      onError?.call('تعذرت الإعادة: ${errText(e)}');
    } finally {
      _working = false;
      onChanged();
    }
  }

  static bool _pruned = false;

  static Future<Directory> _cacheDir() async {
    final d = Directory('${(await Store.dir()).path}/undo_cache');
    if (!await d.exists()) await d.create(recursive: true);
    if (!_pruned) {
      _pruned = true;
      // كاش التراجع بتاع جلسات قديمة بيتمسح بعد ٣ أيام (التراجع نفسه
      // عايش في الذاكرة طول ما الشاشة مفتوحة بس)
      try {
        final cutoff = DateTime.now().subtract(const Duration(days: 3));
        await for (final e in d.list()) {
          if (e is File && e.lastModifiedSync().isBefore(cutoff)) {
            await e.delete();
          }
        }
      } catch (_) {}
    }
    return d;
  }

  static String _cacheName(String path, int size, int mtime) {
    var h = 0x811c9dc5;
    final key = '$path|$size|$mtime';
    for (final c in key.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    final dot = path.lastIndexOf('.');
    final ext = dot > 0 ? path.substring(dot) : '';
    return '${h.toRadixString(16)}$ext';
  }

  /// لقطة: نسخ الملفات (واصل كل صورة _base) لكاش التراجع + قيم
  /// [prefKeys] وإعدادات كل ملف (فلتر/ورقة/مكانها...). أصل الملف
  /// الخارجي (extOrigin) مش بيتلقط أبداً: التراجع ميرجّعش بصمة حفظ قديمة.
  static Future<UndoSnap> snap(String fp, List<String> paths,
      List<String> prefKeys,
      {List<String> extraFiles = const [],
      Map<String, String> extra = const {}}) async {
    final p = await SharedPreferences.getInstance();
    final prefs = <String, Object?>{};
    void take(String k) {
      final v = p.get(k);
      prefs[k] = v is List ? [for (final e in v) if (e is String) e] : v;
    }

    for (final k in prefKeys) {
      take(k);
    }
    for (final path in paths) {
      for (final pre in Trash._perPathKeys) {
        take('$pre$path');
      }
    }
    final dir = await _cacheDir();
    final files = <String, String>{};
    final mtimes = <String, int>{};
    final all = <String>{
      ...paths,
      for (final path in paths) Store.baseOf(path),
      ...extraFiles,
    };
    await Future.wait([
      for (final path in all)
        () async {
          final f = File(path);
          if (!await f.exists()) return;
          final st = await f.stat();
          final mt = st.modified.millisecondsSinceEpoch;
          final dst = File('${dir.path}/${_cacheName(path, st.size, mt)}');
          if (!await dst.exists() || await dst.length() != st.size) {
            await f.copy(dst.path);
          }
          files[path] = dst.path;
          mtimes[path] = mt;
        }()
    ]);
    return UndoSnap(fp, prefs, files, mtimes, extra);
  }

  /// تطبيق لقطة: الملفات ترجع لمساراتها (بوقت تعديلها الأصلي) والإعدادات
  /// ترجع لقيمها. [cleanPaths] ملفات الحالة الحالية اللي مش في اللقطة:
  /// إعداداتها بتتشال عشان متلزقش في حالة مرجوعة.
  static Future<void> applySnap(UndoSnap s,
      {List<String> cleanPaths = const []}) async {
    for (final e in s.files.entries) {
      final orig = File(e.key);
      final mt = s.mtimes[e.key];
      if (await orig.exists() &&
          mt != null &&
          (await orig.stat()).modified.millisecondsSinceEpoch == mt) {
        continue; // الملف زي ما هو بالظبط
      }
      final cache = File(e.value);
      if (!await cache.exists()) {
        throw Exception('نسخة التراجع من «${e.key.split('/').last}» مش موجودة');
      }
      await orig.parent.create(recursive: true);
      await cache.copy(orig.path);
      if (mt != null) {
        await orig.setLastModified(DateTime.fromMillisecondsSinceEpoch(mt));
      }
      await FileImage(orig).evict();
    }
    final p = await SharedPreferences.getInstance();
    for (final path in cleanPaths) {
      for (final pre in Trash._perPathKeys) {
        final k = '$pre$path';
        if (!s.prefs.containsKey(k)) await p.remove(k);
      }
    }
    for (final e in s.prefs.entries) {
      final v = e.value;
      if (v == null) {
        await p.remove(e.key);
      } else if (v is String) {
        await p.setString(e.key, v);
      } else if (v is bool) {
        await p.setBool(e.key, v);
      } else if (v is int) {
        await p.setInt(e.key, v);
      } else if (v is double) {
        await p.setDouble(e.key, v);
      } else if (v is List<String>) {
        await p.setStringList(e.key, v);
      }
    }
  }
}

/// زرارين التراجع والإعادة (سهمين) جنب أدوات الصفحة.
List<Widget> undoRedoButtons(ScreenUndo u, {required bool busy}) => [
      IconButton(
        tooltip: 'تراجع',
        icon: const Icon(Icons.undo_rounded),
        onPressed: (busy || u.working || !u.canUndo) ? null : () => unawaited(u.undo()),
      ),
      IconButton(
        tooltip: 'إعادة',
        icon: const Icon(Icons.redo_rounded),
        onPressed: (busy || u.working || !u.canRedo) ? null : () => unawaited(u.redo()),
      ),
    ];

/// شريط بيظهر أول ما ملف مفتوح من بره يتعدّل: حفظ على نفس الملف أو ملف جديد.
Widget externalSaveBar(
    {required String name,
    required bool busy,
    required VoidCallback onSame,
    required VoidCallback onNew}) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
    child: Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            const Icon(Icons.save_rounded, size: 20),
            const SizedBox(width: 8),
            Expanded(
                child: Text('الملف اتعدّل ولسه متحفظش: $name',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis)),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: busy ? null : onSame,
                icon: busy
                    ? const SizedBox(
                        width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.save_rounded, size: 18),
                label: const Text('حفظ على نفس الملف'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: busy ? null : onNew,
                icon: const Icon(Icons.note_add_rounded, size: 18),
                label: const Text('إنشاء ملف جديد'),
              ),
            ),
          ]),
        ]),
      ),
    ),
  );
}

/// سؤال الحفظ عند الخروج وفي تعديل لسه متحفظش على الأصل.
/// بيرجّع 'same' أو 'new' أو 'exit' (خروج من غير حفظ) أو null (إلغاء/فضل).
Future<String?> askExternalSave(BuildContext context, String name) {
  return showDialog<String>(
    context: context,
    builder: (c) => Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: const Text('حفظ التعديلات؟'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('عدّلت على «$name» والتعديل لسه متحفظش على الملف الأصلي.'),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: () => Navigator.pop(c, 'same'),
              icon: const Icon(Icons.save_rounded, size: 18),
              label: const Text('حفظ على نفس الملف'),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => Navigator.pop(c, 'new'),
              icon: const Icon(Icons.note_add_rounded, size: 18),
              label: const Text('إنشاء ملف جديد'),
            ),
          ),
          const SizedBox(height: 4),
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            TextButton(
                onPressed: () => Navigator.pop(c, 'exit'),
                child: const Text('خروج من غير حفظ')),
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('إلغاء')),
          ]),
        ]),
      ),
    ),
  );
}

/// الأصل مش قابل للكتابة (أو الحفظ عليه مش نافع): رسالة واضحة واختيار
/// إنشاء جديد، من غير ما نحفظ في مكان تاني من ورانا. true = إنشاء جديد.
Future<bool> askExternalNewInstead(BuildContext context, String title, String body) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (c) => Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('إلغاء')),
          FilledButton.icon(
            onPressed: () => Navigator.pop(c, true),
            icon: const Icon(Icons.note_add_rounded, size: 18),
            label: const Text('إنشاء ملف جديد'),
          ),
        ],
      ),
    ),
  );
  return r == true;
}

/// العنوان اللي وصل قراية بس: شرح واختيار نفس الملف مرة واحدة من مختار
/// النظام عشان إذن كتابة ثابت، أو ملف جديد، أو إلغاء من غير أي حفظ.
/// بيرجّع 'pick' أو 'new' أو null (إلغاء).
Future<String?> askExternalPickSame(BuildContext context, String title, String body,
    {bool showAllFiles = false}) {
  return showDialog<String>(
    context: context,
    builder: (c) => Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: Text(title),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(body),
          const SizedBox(height: 16),
          if (showAllFiles) ...[
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => Navigator.pop(c, 'allfiles'),
                icon: const Icon(Icons.folder_special_rounded, size: 18),
                label: const Text('اسمح بالوصول لكل الملفات (مرة واحدة)'),
              ),
            ),
            const SizedBox(height: 8),
          ],
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: () => Navigator.pop(c, 'pick'),
              icon: const Icon(Icons.folder_open_rounded, size: 18),
              label: const Text('اختيار نفس الملف'),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => Navigator.pop(c, 'new'),
              icon: const Icon(Icons.note_add_rounded, size: 18),
              label: const Text('إنشاء ملف جديد'),
            ),
          ),
          const SizedBox(height: 4),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(onPressed: () => Navigator.pop(c), child: const Text('إلغاء')),
          ),
        ]),
      ),
    ),
  );
}

class MainScreen extends StatefulWidget {
  final Session session;
  const MainScreen({super.key, required this.session});
  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  List<String> draft = [];
  List<String> saved = []; // cam: الملفات المحفوظة (اللي اتبدّلت أو اتبعتت) تحت «ملفاتي»
  int scanCount = 0;
  String? batchImg;
  ({File file, DateTime time})? pdf;
  bool batchSent = false;
  bool receiptsSent = false;
  DateTime? batchSentAt; // لو الباتش اتبعت وسايبينه ١٢ ساعة للتعديل
  DateTime? receiptsSentAt; // نفس الكلام للإيصالات
  List<Map<String, Object?>> savedB = []; // باتشات قديمة في "ملفاتي" (الأحدث الأول)
  List<Map<String, Object?>> savedR = []; // إيصالات قديمة في "ملفاتي"
  List<ScanDoc> scanDocs = []; // مستندات السكانر (للبحث بالاسم والتاريخ في "ملفاتي")
  int trashN = 0; // عدد اللي في سلة المحذوفات
  bool busy = false;
  final _filesSearchCtrl = TextEditingController(); // بحث "ملفاتي" بالاسم أو التاريخ
  String _filesQ = '';
  DateTime? _filesDay; // يوم معين من التقويم

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    OpenedFiles.signal.addListener(_onOpenedSignal);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_checkOpenedFiles()); // ملف مفتوح: يفتح على طول
    });
    _init();
  }

  @override
  void dispose() {
    OpenedFiles.signal.removeListener(_onOpenedSignal);
    WidgetsBinding.instance.removeObserver(this);
    _filesSearchCtrl.dispose();
    super.dispose();
  }

  void _onOpenedSignal() => unawaited(_checkOpenedFiles());

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_onResume());
  }

  Future<void> _onResume() async {
    // مفيش مسح بالوقت: كل حاجة بتفضل في "ملفاتي" لحد ما تتمسح بالإيد
    await _reload();
    unawaited(_checkOpenedFiles()); // ملف اتفتح بـ A2R والبرنامج كان شغال
    unawaited(_checkUpdate());
  }

  /// فحص التحديث (هادي، مرة كل ~6 ساعات بالكتير) وبعده بنعرضه لو الشاشة الرئيسية فاضية.
  Future<void> _checkUpdate() async {
    await AppUpdate.autoCheck();
    if (mounted) unawaited(AppUpdate.maybeOffer(context, busy: busy));
  }

  /// وقت مختصر: "النهارده 14:05" أو "24/11 14:05".
  String _when(DateTime t) {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final hm = '${two(t.hour)}:${two(t.minute)}';
    if (t.year == n.year && t.month == n.month && t.day == n.day) return 'النهارده $hm';
    return '${t.day}/${t.month} $hm';
  }

  Future<void> _init() async {
    await requestAllPermissions();
    try {
      await Store.cleanup();
    } catch (e, st) {
      AppLog.e('_init', e, st);
    }
    await _reload();
    final pr = await SharedPreferences.getInstance();
    final rescued = pr.getInt('savedRescueCount');
    if (rescued != null) {
      await pr.remove('savedRescueCount');
      if (mounted) {
        snack(context, 'قايمة «ملفاتي» كانت بايظة، فمفيش حاجة اتمسحت: الصور القديمة ($rescued) اتحطت في «ملفاتي» كملفات لوحدها');
      }
    }
    unawaited(_checkOpenedFiles()); // البرنامج اتفتح على صورة/PDF من بره
    unawaited(_checkUpdate());
  }

  bool _openingFiles = false;

  /// ملف وصل من بره («فتح باستخدام»/مشاركة): بيفتح على طول من غير سؤال —
  /// صورة تروح الباتش، وPDF يروح ملف الإيصالات على التعديل.
  /// اللي كان مفتوح في نفس المكان بيتحفظ في «ملفاتي» الأول.
  Future<void> _checkOpenedFiles() async {
    if (_openingFiles || !mounted) return;
    final paths = await OpenedFiles.takeAll();
    if (paths.isEmpty || !mounted) return;
    _openingFiles = true;
    try {
      final images = paths.where((e) => !e.isPdf).toList();
      final pdfs = paths.where((e) => e.isPdf).toList();
      if (images.isNotEmpty) await _importBatchImages(images);
      if (pdfs.isNotEmpty && mounted) await _importExternalPdfs(pdfs);
    } finally {
      _openingFiles = false;
    }
    if (mounted) unawaited(_checkOpenedFiles()); // ملف تاني وصل واحنا بنفتح الأول
  }

  Future<T> _withOpenedProgress<T>(String text, Future<T> Function() fn) async {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          content: Row(children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Expanded(child: Text(text)),
          ]),
        ),
      ),
    );
    try {
      return await fn();
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
  }

  void _backToMain() =>
      Navigator.of(context).popUntil((r) => r.settings.name == 'main' || r.isFirst);

  /// صورة من بره = باتش: صورة واحدة تبقى صورة الباتش، وأكتر من صورة يبقوا
  /// باتشات جنب بعض (زي «ضيف باتش») وينفع تضيف صورة باتش تانية من جوه.
  Future<void> _importBatchImages(List<OpenedFile> files,
      {bool external = true}) async {
    List<String> imgs;
    try {
      imgs = await _withOpenedProgress('بنفتح الصورة في الباتش…',
          () => OpenedFiles.imagesToBatchImages([for (final f in files) f.path]));
    } catch (e) {
      if (mounted) snack(context, 'تعذر فتح الصورة في الباتش: ${errText(e)} (الملف في «ملفاتي»)');
      return;
    }
    // ملف واحد من بره (زرار الفولدر/فتح باستخدام/مشاركة) له أصل نرجع
    // نحفظ عليه حتى لو عنوانه موصلش (الحفظ هيطلب اختيار نفس الملف مرة
    // واحدة)؛ أكتر من صورة مفيش ملف واحد نكتب فوقه، وملف «ملفاتي»
    // الداخلي مش ملف خارجي
    final origin = external && files.length == 1
        ? ExternalOrigin(
            uri: files.single.uri,
            name: files.single.name.isEmpty
                ? files.single.path.split('/').last
                : files.single.name,
            mime: files.single.mime)
        : null;
    await _openBatchImages(imgs, origin: origin);
  }

  /// فتح صور باتش محفوظة جاهزة: اللي كان مفتوح يروح «ملفاتي» الأول،
  /// صورة واحدة تبقى صورة الباتش وأكتر يبقوا باتشات جنب بعض.
  Future<void> _openBatchImages(List<String> imgs, {ExternalOrigin? origin}) async {
    if (!mounted || imgs.isEmpty) return;
    _backToMain();
    await Store.stashCurrent(true); // الباتش اللي كان مفتوح يروح «ملفاتي»
    await ExternalOrigin.store(true, origin);
    if (imgs.length == 1) {
      await Store.setBatchImg(imgs.single, fresh: true);
    } else {
      final t = await receiptTag(1000, widget.session, batch: true);
      final (comp, _) =
          await buildBatchComposite(imgs, tagRatio: t.w <= 0 ? 0.3 : t.h / t.w);
      // الصور جاية من ملف زي ما هي: المجمّعة كمان من غير ورقة جديدة لحد ما يضيفها بنفسه
      var allAsIs = true;
      for (final x in imgs) {
        if (!await Store.asIs(x)) allAsIs = false;
      }
      if (allAsIs) await Store.setAsIs(comp, true);
      await Store.setBatchParts(imgs);
      await Store.setBatchComposite(comp);
      final pr = await SharedPreferences.getInstance();
      for (final k in ['bi_count', 'bi_pi', 'bi_col', 'bi_total', ...kBatchTypedKeys]) {
        await pr.remove(k); // باتش جديد: الأرقام بتتقرا من جديد
      }
    }
    if (!mounted) return;
    snack(context, imgs.length == 1
        ? 'الصورة اتفتحت في الباتش'
        : '${imgs.length} صور اتفتحوا في الباتش');
    await _open(BatchScreen(session: widget.session));
  }

  /// PDF وصل من بره («فتح باستخدام»/مشاركة) أو من زرار الفولدر: بيفتح
  /// ملف إيصالات على التعديل على طول، من غير سؤال.
  Future<void> _importExternalPdfs(List<OpenedFile> files) => _importReceiptPdfs(files);

  /// PDF من بره = ملف إيصالات: كل صفحة فيه تبقى صفحة في ملف الإيصالات،
  /// وينفع تضيف/تمسح إيصال من جوه بعد ما يفتح.
  Future<void> _importReceiptPdfs(List<OpenedFile> files,
      {bool external = true}) async {
    List<String> pages;
    try {
      pages = await _withOpenedProgress('بنفتح ملف PDF في الإيصالات…',
          () => OpenedFiles.pdfPagesToReceiptImages([for (final f in files) f.path]));
    } catch (e) {
      if (mounted) {
        snack(context, 'تعذر فتح ملف PDF: ${errText(e)} (الملف في «ملفاتي»)');
      }
      return;
    }
    if (!mounted || pages.isEmpty) return;
    _backToMain();
    await Store.stashCurrent(false); // الإيصالات اللي كانت مفتوحة تروح «ملفاتي»
    await ExternalOrigin.store(
        false,
        external && files.length == 1
            ? ExternalOrigin(
                uri: files.single.uri,
                name: files.single.name.isEmpty
                    ? files.single.path.split('/').last
                    : files.single.name,
                mime: files.single.mime)
            : null);
    for (final pg in pages) {
      await Store.addToDraft(pg);
    }
    if (!mounted) return;
    snack(context, 'ملف الإيصالات اتفتح (${pages.length} صفحة)');
    await _open(ReceiptsScreen(session: widget.session));
  }

  Future<void> _reload() async {
    if (await Store.refreshPdfForAccount(widget.session) && mounted) {
      snack(context, 'ملف PDF الإيصالات اتعمل تاني بالبيانات الجديدة');
    }
    final d = await Store.draft();
    final f = await Store.pdf();
    final bi = await Store.batchImg();
    final b = await Store.flag('batch');
    final r = await Store.flag('receipts');
    final bs = await Store.batchSentAt();
    final rs = await Store.receiptsSentAt();
    final sv = await Store.archive();
    sv.sort((a, b) {
      try {
        return File(b).lastModifiedSync().compareTo(File(a).lastModifiedSync());
      } catch (_) {
        return 0;
      }
    });
    final sd = await ScanDocs.all();
    final sc = sd.length;
    final sb = await Store.saved(true);
    final sr = await Store.saved(false);
    final tn = await Trash.count();
    if (!mounted) return;
    setState(() {
      trashN = tn;
      saved = sv;
      scanCount = sc;
      scanDocs = sd;
      savedB = sb;
      savedR = sr;
      draft = d;
      pdf = f;
      batchImg = bi;
      batchSent = b;
      receiptsSent = r;
      batchSentAt = bs;
      receiptsSentAt = rs;
    });
    // لو في تحديث مستني وكنا وسط شغل، بيظهر لما نرجع للرئيسية
    unawaited(AppUpdate.maybeOffer(context, busy: busy));
  }

  String _savedKind(String path) {
    final n = path.split('/').last;
    if (n.toLowerCase().endsWith('.pdf')) return n.startsWith('sent_') ? 'ملف PDF متبعت' : 'ملف PDF';
    if (n.startsWith('batch')) return 'باتش محفوظ';
    if (n.startsWith('scan')) return 'سكانر محفوظ';
    if (n.startsWith('r_')) return 'إيصال محفوظ';
    return 'صورة محفوظة';
  }

  String _savedDate(String path) {
    try {
      final t = File(path).lastModifiedSync();
      return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
    } catch (_) {
      return '';
    }
  }

  Widget _savedCard(String path) {
    final pdfFile = path.toLowerCase().endsWith('.pdf');
    return Card(
      key: ValueKey('saved:$path'),
      shape: kCardShape,
      child: ListTile(
        leading: pdfFile
            ? const Icon(Icons.picture_as_pdf_rounded, size: 36, color: Colors.red)
            : ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(File(path),
                    width: 48, height: 48, fit: BoxFit.cover, cacheWidth: 150),
              ),
        title: Text(_savedKind(path)),
        subtitle: Text('${_savedDate(path)}\n${path.split('/').last}',
            maxLines: 2, overflow: TextOverflow.ellipsis),
        onTap: () => pdfFile
            ? OpenFilex.open(path)
            : Navigator.push(context, MaterialPageRoute(builder: (_) {
                final pics = [
                  for (final x in saved)
                    if (!x.toLowerCase().endsWith('.pdf')) x
                ];
                return ZoomPage(
                    initialIndex: pics.indexOf(path),
                    pages: [for (final x in pics) Image.file(File(x))],
                    child: Image.file(File(path)));
              })),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          _editMark(busy ? null : () => _editSavedFile(path)),
          IconButton(
              tooltip: 'مشاركة',
              icon: const Icon(Icons.share_rounded),
              onPressed: () => shareFiles(context, [path])),
          IconButton(
              tooltip: 'مسح',
              icon: const Icon(Icons.delete_rounded, color: Colors.red),
              onPressed: () async {
                if (!await askYesNo(context, 'مسح الملف؟',
                    'هيروح سلة المحذوفات، وتقدر ترجّعه خلال ٧ أيام.',
                    yes: 'امسح', no: 'إلغاء')) {
                  return;
                }
                final n0 = await Trash.count();
                await Store.trashArchived(path);
                if (mounted) await _afterTrash(n0);
              }),
        ]),
      ),
    );
  }

  Future<void> _showSettings() async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen()));
    if (mounted) _reload();
  }

  bool _opening = false;

  Future<void> _open(Widget screen) async {
    if (_opening) return;
    _opening = true;
    try {
      await Navigator.push(context, MaterialPageRoute(builder: (_) => screen));
    } finally {
      _opening = false;
    }
    _reload();
  }

  /// زرار الباتش: دايماً باتش جديد فاضي. اللي كان مفتوح (اتبعت أو لأ) بيتحفظ في "ملفاتي".
  Future<void> _newBatch() async {
    if (_opening) return;
    await Store.stashCurrent(true);
    if (!mounted) return;
    await _open(BatchScreen(session: widget.session, fresh: true));
  }

  /// زرار إيصالات الدفع: دايماً إيصالات جديدة فاضية. اللي كانت مفتوحة بتتحفظ في "ملفاتي".
  Future<void> _openReceipts() async {
    if (_opening) return;
    await Store.stashCurrent(false);
    if (!mounted) return;
    await _open(ReceiptsScreen(session: widget.session));
  }

  /// فتح الإيصالات الحالية زي ما هي (من "ملفاتي").
  Future<void> _editReceipts() async {
    await _open(ReceiptsScreen(session: widget.session));
  }

  /// علامة التعديل اللي جنب كل ملف في «ملفاتي» (نفس شكل الشاشة، زرار بس).
  Widget _editMark(VoidCallback? onPressed) => IconButton(
      tooltip: 'تعديل', icon: const Icon(Icons.edit_rounded), onPressed: onPressed);

  /// نسخة مؤقتة من ملف في «ملفاتي» عشان يتفتح للتعديل والأصل يفضل مكانه.
  Future<String> _copyForEdit(String path) async {
    final base = path.split('/').last;
    final dst =
        '${(await Store.dir()).path}/opened_${DateTime.now().microsecondsSinceEpoch}_$base';
    await File(path).copy(dst);
    return dst;
  }

  /// تعديل ملف محفوظ في «ملفاتي»: PDF يروح ملف الإيصالات، وصورة تروح الباتش.
  Future<void> _editSavedFile(String path) async {
    if (busy || _openingFiles) return;
    final copy = await _copyForEdit(path);
    if (!mounted) return;
    final f = OpenedFile(path: copy, name: path.split('/').last);
    if (OpenedFiles.isPdf(path)) {
      await _importReceiptPdfs([f], external: false);
    } else {
      await _importBatchImages([f], external: false);
    }
  }

  /// تعديل ملف PDF الحالي: لو صوره هي اللي مفتوحة نفتح الإيصالات زي ما هي،
  /// ولو لأ صفحاته بتتفتح ملف إيصالات للتعديل (واللي كان مفتوح يروح «ملفاتي»).
  Future<void> _editCurrentPdf() async {
    final f = pdf;
    if (f == null || busy || _openingFiles) return;
    final used = await Store.pdfImgs();
    final same = draft.isNotEmpty &&
        used.length == draft.length &&
        [for (var i = 0; i < draft.length; i++) used[i] == draft[i]]
            .every((e) => e);
    if (same) {
      await _editReceipts();
      return;
    }
    final copy = await _copyForEdit(f.file.path);
    if (!mounted) return;
    await _importReceiptPdfs(
        [OpenedFile(path: copy, name: f.file.path.split('/').last)],
        external: false);
  }

  /// «افتح ملف للتعديل» (زرار الفولدر شمال «ملفاتي»): مختار النظام بيظهر كل تطبيقات
  /// الجهاز (متصفحات وصور وملفات)، والبرنامج بيفهم لوحده من غير سؤال:
  /// صورة تروح الباتش وPDF يروح ملف الإيصالات (اللي كان مفتوح يتحفظ في
  /// «ملفاتي» الأول).
  Future<void> _pickFileForEdit() async {
    if (busy || _openingFiles) return;
    OpenedFile? picked;
    try {
      picked = await OpenedFiles.pickFile();
    } catch (e, st) {
      AppLog.e('main.pickFileForEdit', e, st);
      if (mounted) snack(context, 'تعذر فتح اختيار الملف');
      return;
    }
    if (picked == null || !mounted) return;
    if (picked.isPdf) {
      await _importExternalPdfs([picked]);
    } else {
      await _importBatchImages([picked]);
    }
  }

  /// فتح باتش/إيصالات قديمة من "ملفاتي" للتعديل أو إعادة الإرسال.
  Future<void> _openSaved(bool batch, int i) async {
    if (_opening) return;
    await Store.reopenSaved(batch, i);
    if (!mounted) return;
    await _open(batch
        ? BatchScreen(session: widget.session)
        : ReceiptsScreen(session: widget.session));
  }

  Future<void> _trashSaved(bool batch, int i) async {
    if (!await askYesNo(
        context,
        batch ? 'مسح الباتش ده؟' : 'مسح الإيصالات دي؟',
        batch
            ? 'الباتش وصورة السيستم بتاعته هيروحوا سلة المحذوفات، وتقدر ترجّعهم خلال ٧ أيام.'
            : 'الصور والـ PDF بتوعها هيروحوا سلة المحذوفات، وتقدر ترجّعهم خلال ٧ أيام.',
        yes: 'امسح',
        no: 'إلغاء')) {
      return;
    }
    final n0 = await Trash.count();
    await Store.deleteSaved(batch, i);
    await _afterTrash(n0);
  }

  /// الباتشات والإيصالات القديمة مع بعض، الأحدث الأول.
  List<(bool, int)> _savedOrder() {
    int t(Map<String, Object?> m) => (m['savedAt'] as int?) ?? 0;
    final l = <(bool, int, int)>[
      for (var i = 0; i < savedB.length; i++) (true, i, t(savedB[i])),
      for (var i = 0; i < savedR.length; i++) (false, i, t(savedR[i])),
    ]..sort((a, b) => b.$3.compareTo(a.$3));
    return [for (final e in l) (e.$1, e.$2)];
  }

  Widget _sessionCard(Map<String, Object?> it, bool batch, int i) {
    final imgs = batch
        ? [if (it['batchImg'] is String) it['batchImg'] as String]
        : SavedSlots.strList(it['draft']);
    final sentMs = it[batch ? 'batchSentAt' : 'rcSentAt'];
    final savedMs = it['savedAt'];
    final hasPdf = !batch && it['pdfPath'] is String;
    final when = sentMs is int
        ? 'اتبعت ✓ ${_when(DateTime.fromMillisecondsSinceEpoch(sentMs))}'
        : 'لسه متبعتش${savedMs is int ? ' - ${_when(DateTime.fromMillisecondsSinceEpoch(savedMs))}' : ''}';
    final title = batch
        ? 'باتش قديم${it['bi_total'] is String && (it['bi_total'] as String).isNotEmpty ? ' - ${it['bi_total']}' : ''}'
        : 'إيصالات قديمة (${imgs.length} صورة${hasPdf ? ' + PDF' : ''})';
    return Card(
      shape: kCardShape,
      child: ListTile(
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: imgs.isEmpty
              ? const SizedBox(
                  width: 48,
                  height: 48,
                  child: Icon(Icons.picture_as_pdf_rounded, size: 36, color: Colors.red))
              : Image.file(File(imgs.first),
                  width: 48, height: 48, fit: BoxFit.cover, cacheWidth: 150),
        ),
        title: Text(title),
        subtitle: Text('$when - اضغط للتعديل'),
        onTap: busy ? null : () => _openSaved(batch, i),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          _editMark(busy ? null : () => _openSaved(batch, i)),
          IconButton(
              tooltip: 'مسح',
              icon: const Icon(Icons.delete_rounded, color: Colors.red),
              onPressed: busy ? null : () => _trashSaved(batch, i)),
        ]),
      ),
    );
  }

  DateTime? _fileDateOf(String path) {
    try {
      return File(path).lastModifiedSync();
    } catch (_) {
      return null;
    }
  }

  List<DateTime> _datesOf(Iterable<DateTime?> l) =>
      [for (final t in l) ?t];

  bool _matchFile(String name, List<DateTime> dates) =>
      fileSearchMatch(name, dates, _filesQ, _filesDay);

  String _sessionName(Map<String, Object?> it, bool batch) {
    final files = SavedSlots.files(it).map((p) => p.split('/').last).join(' ');
    return batch
        ? 'باتش قديم ${it['bi_total'] ?? ''} $files'
        : 'إيصالات قديمة ايصالات $files';
  }

  List<DateTime> _sessionDates(Map<String, Object?> it, bool batch) => _datesOf([
        if (it['savedAt'] is int)
          DateTime.fromMillisecondsSinceEpoch(it['savedAt'] as int),
        if (it[batch ? 'batchSentAt' : 'rcSentAt'] is int)
          DateTime.fromMillisecondsSinceEpoch(
              it[batch ? 'batchSentAt' : 'rcSentAt'] as int),
        if (it['pdfTime'] is int)
          DateTime.fromMillisecondsSinceEpoch(it['pdfTime'] as int),
        ...SavedSlots.files(it).map(_fileDateOf),
      ]);

  Future<void> _pickFilesDay() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _filesDay ?? now,
      firstDate: DateTime(now.year - 5),
      lastDate: DateTime(now.year + 1, 12, 31),
      helpText: 'ابحث بيوم معين',
      cancelText: 'إلغاء',
      confirmText: 'بحث',
    );
    if (picked != null && mounted) setState(() => _filesDay = picked);
  }

  /// كارت مستند سكانر في نتايج بحث "ملفاتي" (بيظهر بس وقت البحث).
  Widget _scanDocCard(ScanDoc d) {
    final first = d.pages.isEmpty ? null : d.pages.first.path;
    final t = DateTime.fromMillisecondsSinceEpoch(d.updated);
    void open() => _open(ScanDocScreen(docId: d.id, session: widget.session));
    return Card(
      key: ValueKey('scan:${d.id}'),
      shape: kCardShape,
      child: ListTile(
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: first != null && File(first).existsSync()
              ? Image.file(File(first),
                  width: 48, height: 48, fit: BoxFit.cover, cacheWidth: 150)
              : const SizedBox(
                  width: 48,
                  height: 48,
                  child: Icon(Icons.document_scanner_rounded, size: 32)),
        ),
        title: Text(d.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text('سكانر · ${d.pages.length} صفحة - ${_when(t)}'),
        onTap: busy ? null : open,
        trailing: _editMark(busy ? null : open),
      ),
    );
  }

  Future<void> _sendBatch() async {
    final b = batchImg;
    if (b == null) return;
    setState(() => busy = true);
    try {
      if (!await preSendCheckBatch(context, widget.session, b)) return;
      if (!mounted) return;
      final ok = await sendBatchFile(context, widget.session, b);
      if (ok) {
        HapticFeedback.mediumImpact();
        await _reload();
      }
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _trashBatch() async {
    if (!await askYesNo(context, 'مسح صورة الباتش؟',
        'الصورة هتروح سلة المحذوفات، وتقدر ترجّعها خلال ٧ أيام.',
        yes: 'امسح', no: 'إلغاء')) {
      return;
    }
    final n0 = await Trash.count();
    await Store.trashCurrentBatch();
    await _afterTrash(n0);
  }

  Future<void> _openPdf() async {
    final f = pdf;
    if (f == null) return;
    try {
      final r = await OpenFilex.open(f.file.path);
      if (r.type != ResultType.done && mounted) {
        snack(context, 'مفيش تطبيق يفتح ملفات PDF على التليفون');
      }
    } catch (e, st) {
      AppLog.e('_openPdf', e, st);
      if (mounted) snack(context, 'تعذر فتح الملف');
    }
  }

  Future<void> _sendPdf() async {
    if (await Store.refreshPdfForAccount(widget.session)) await _reload();
    final f = pdf;
    if (f == null) return;
    final used = <String>[];
    for (final x in await Store.pdfImgs()) {
      if (await File(x).exists()) used.add(x);
    }
    if (!mounted) return;
    if (!await preSendCheckReceipts(context, widget.session, used)) return;
    if (!mounted) return;
    if (used.isEmpty) {
      // مفيش صور نعرضها: مشاركة الـ PDF مباشرة زي الأول
      final ok = await shareFiles(context, [f.file.path]);
      if (ok) {
        HapticFeedback.mediumImpact();
        await Store.afterPdfSent();
        await Store.addLog(widget.session, 'receipts', 'PDF');
        await _reload();
      }
      return;
    }
    await Navigator.push<bool>(
        context,
        MaterialPageRoute(
            builder: (_) =>
                PdfResultScreen(session: widget.session, pdf: f.file, imgs: used)));
    if (mounted) await _reload();
  }

  Future<void> _trashPdf() async {
    if (!await askYesNo(context, 'مسح ملف الـ PDF؟', 'الملف هيتمسح من التطبيق.',
        yes: 'امسح', no: 'إلغاء')) {
      return;
    }
    await Store.clearPdf();
    await _reload();
  }

  Future<void> _trashDraft() async {
    if (!await askYesNo(context, 'مسح صور الإيصالات؟',
        'الصور هتروح سلة المحذوفات، وتقدر ترجّعها خلال ٧ أيام.',
        yes: 'امسح', no: 'إلغاء')) {
      return;
    }
    final n0 = await Trash.count();
    await Store.trashCurrentDraft();
    await _afterTrash(n0);
  }

  /// بعد أي مسح: رسالة فيها «رجّع» لآخر حاجة راحت السلة.
  Future<void> _afterTrash(int before) async {
    final l = await Trash.list();
    await _reload();
    if (!mounted || l.isEmpty) return;
    final at = ((l.first['at'] as num?) ?? 0).toInt();
    if (DateTime.now().millisecondsSinceEpoch - at > 15000) return;
    trashSnack(context, l.first['id']?.toString(), () {
      if (mounted) _reload();
    });
  }

  Widget _big(IconData icon, String label, VoidCallback onTap, {required bool sent, bool compact = false}) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHigh,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: kAccent.withAlpha(110), width: 1.2),
      ),
      child: InkWell(
        onTap: onTap,
        child: compact
            ? Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Row(children: [
                  Container(
                    width: 38, height: 38,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      color: kAccent.withAlpha(32),
                      border: Border.all(color: kAccent.withAlpha(100)),
                    ),
                    child: Icon(icon, size: 22, color: kAccent),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                      child: Semantics(
                    label: '$label: ${sent ? "تم الإرسال" : "لم يُرسل"}',
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                      Text(label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                      Text(sent ? 'تم الإرسال' : 'لم يُرسل',
                          style: TextStyle(
                              fontSize: 10,
                              color: sent ? Colors.green.shade400 : cs.onSurfaceVariant)),
                    ]),
                  )),
                ]),
              )
            : ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 158),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 13),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Semantics(
                label: '$label: ${sent ? "تم الإرسال" : "لم يُرسل"}',
                child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(sent ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                      color: sent ? Colors.green.shade400 : cs.onSurfaceVariant, size: 16),
                  const SizedBox(width: 4),
                  Flexible(child: Text(sent ? 'تم الإرسال' : 'لم يُرسل',
                      style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant))),
                ]),
              ),
              const SizedBox(height: 10),
              Container(
                width: 52, height: 52,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  color: kAccent.withAlpha(32),
                  border: Border.all(color: kAccent.withAlpha(100)),
                ),
                child: Icon(icon, size: 29, color: kAccent),
              ),
              const SizedBox(height: 10),
              Text(label, textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    final unitLine = s.building == null ? s.unit.name : '${s.unit.name} - ${s.building}';
    final pf = pdf;
    final bi = batchImg;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leadingWidth: 56,
        leading: IconButton(
          tooltip: 'الإعدادات',
          icon: const Icon(Icons.settings_rounded),
          onPressed: _showSettings,
        ),
        title: appLogo(height: 40),
        centerTitle: true,
        toolbarHeight: 68,
        actions: [
          SizedBox(width: 56, child: PopupMenuButton<String>(
            tooltip: 'المزيد',
            icon: const Icon(Icons.more_horiz_rounded),
            onSelected: (value) {
              if (value == 'history') _open(const SendLogScreen());
              if (value == 'account') Navigator.pop(context);
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'history', child: Text('سجل الإرسال')),
              PopupMenuItem(value: 'account', child: Text('تغيير الحساب')),
            ],
          )),
        ],
      ),
      body: LayoutBuilder(builder: (ctx, bc) {
        // شاشة قصيرة: الجزء الثابت بيصغّر (مضغوط) بدل ما كله يتحرك، عشان «ملفاتي» تفضل ظاهرة.
        final compact = bc.maxHeight < 700;
        final top = <Widget>[
        updBannerWidget(),
        if (busy) const LinearProgressIndicator(),
        Container(
          padding: EdgeInsets.all(compact ? 9 : 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(compact ? 16 : 22),
            gradient: LinearGradient(
              begin: Alignment.topRight,
              end: Alignment.bottomLeft,
              colors: [kBrandDark, pal.mid],
            ),
            border: Border.all(color: kAccent.withAlpha(110), width: 1.2),
          ),
          child: DefaultTextStyle.merge(
            style: const TextStyle(color: Colors.white, fontSize: 16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.person_rounded, color: kAccent),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(s.name,
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
              ]),
              SizedBox(height: compact ? 2 : 6),
              Row(children: [
                Icon(Icons.location_on_rounded, color: kAccent),
                const SizedBox(width: 8),
                Expanded(child: Text(unitLine)),
              ]),
              SizedBox(height: compact ? 2 : 6),
              Wrap(spacing: 7, runSpacing: 3, crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Icon(Icons.calendar_today_rounded, color: kAccent, size: 18),
                  Text(s.date, textDirection: TextDirection.ltr,
                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  Text('تاريخ التليفون، اتأكد إنه صح',
                    style: TextStyle(fontSize: 10, color: Colors.white.withAlpha(200))),
                ],
              ),
            ]),
          ),
        ),
        SizedBox(height: compact ? 8 : 14),
        IntrinsicHeight(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(
              child: _big(Icons.receipt_long_rounded, 'الباتش',
                  _newBatch, sent: batchSent, compact: compact)),
          const SizedBox(width: 12),
          Expanded(
              child: _big(
                  Icons.payments_rounded, 'إيصالات الدفع', _openReceipts, sent: receiptsSent, compact: compact)),
        ])),
        SizedBox(height: compact ? 8 : 12),
        Card(
          shape: kCardShape,
          child: ListTile(
            dense: compact,
            visualDensity: compact ? VisualDensity.compact : null,
            leading: Icon(Icons.document_scanner_rounded, color: kAccent),
            title: const Text('سكانر', style: TextStyle(fontWeight: FontWeight.bold)),
            subtitle: const Text('مستند أو بطاقة وش وضهر، تصدير PDF أو صور'),
            onTap: () async {
              // الضغطة بتفتح رئيسية السكانر (بحث + أدوات + «الأخيرة»). القديم بيفضل لحد ما تمسحه بإيدك.
              await _open(ScannerHome(session: widget.session));
              if (mounted) _reload();
            },
          ),
        ),
        ];
        final searching = _filesQ.trim().isNotEmpty || _filesDay != null;
        final hasFiles = draft.isNotEmpty ||
            pf != null ||
            bi != null ||
            saved.isNotEmpty ||
            scanCount > 0 ||
            savedB.isNotEmpty ||
            savedR.isNotEmpty ||
            trashN > 0;
        final showBatch = bi != null &&
            _matchFile('الباتش ${s.batchName}.jpg باتش',
                _datesOf([_fileDateOf(bi), batchSentAt]));
        final showDraft = draft.isNotEmpty &&
            _matchFile('إيصالات الدفع ايصالات',
                _datesOf([receiptsSentAt, ...draft.map(_fileDateOf)]));
        final showPdf = pf != null &&
            _matchFile(pf.file.path.split('/').last,
                _datesOf([pf.time, receiptsSentAt]));
        final shownSessions = [
          for (final e in _savedOrder())
            if (_matchFile(_sessionName(e.$1 ? savedB[e.$2] : savedR[e.$2], e.$1),
                _sessionDates(e.$1 ? savedB[e.$2] : savedR[e.$2], e.$1)))
              e
        ];
        final shownScanDocs = searching
            ? [
                for (final d in scanDocs)
                  if (_matchFile(
                      'سكانر ${d.name}',
                      _datesOf([
                        DateTime.fromMillisecondsSinceEpoch(d.updated),
                        DateTime.fromMillisecondsSinceEpoch(d.created),
                      ])))
                    d
              ]
            : const <ScanDoc>[];
        final shownSaved = [
          for (final sp in saved)
            if (_matchFile('${_savedKind(sp)} ${sp.split('/').last}',
                _datesOf([_fileDateOf(sp)])))
              sp
        ];
        final hasSearchable = draft.isNotEmpty ||
            pf != null ||
            bi != null ||
            saved.isNotEmpty ||
            scanCount > 0 ||
            savedB.isNotEmpty ||
            savedR.isNotEmpty;
        final shownCount = (showBatch ? 1 : 0) +
            (showDraft ? 1 : 0) +
            (showPdf ? 1 : 0) +
            shownSessions.length +
            shownScanDocs.length +
            shownSaved.length +
            (!searching && scanCount > 0 ? 1 : 0) +
            (!searching && trashN > 0 ? 1 : 0);
        final files = <Widget>[
        const SizedBox(height: 24),
        Row(children: [
          const Text('ملفاتي',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          const Spacer(),
          IconButton(
            tooltip: 'افتح ملف للتعديل',
            icon: const Icon(Icons.folder_open_rounded),
            onPressed: busy ? null : _pickFileForEdit,
          ),
        ]),
        if (hasSearchable) ...[
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _filesSearchCtrl,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'ابحث بالاسم أو التاريخ',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: _filesQ.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'مسح البحث',
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () => setState(() {
                                _filesSearchCtrl.clear();
                                _filesQ = '';
                              })),
                  filled: true,
                  fillColor:
                      Theme.of(context).colorScheme.surfaceContainerHighest,
                  isDense: true,
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide.none),
                ),
                onChanged: (v) => setState(() => _filesQ = v),
              ),
            ),
            IconButton(
              tooltip: 'بحث بيوم معين',
              icon: Icon(Icons.calendar_month_rounded,
                  color: _filesDay == null ? null : kAccent),
              onPressed: _pickFilesDay,
            ),
          ]),
          if (_filesDay != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: InputChip(
                  avatar: const Icon(Icons.calendar_month_rounded, size: 18),
                  label: Text(
                      'يوم ${_filesDay!.day}/${_filesDay!.month}/${_filesDay!.year}'),
                  onDeleted: () => setState(() => _filesDay = null),
                ),
              ),
            ),
          if (searching)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('نتايج البحث: $shownCount',
                  style: const TextStyle(fontSize: 12, color: Colors.grey)),
            ),
        ],
        if (hasFiles) ...[
          const SizedBox(height: 8),
          if (showBatch)
            Card(
      shape: kCardShape,
              child: ListTile(
                leading: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.file(File(bi),
                      width: 48, height: 48, fit: BoxFit.cover, cacheWidth: 150),
                ),
                title: Text('الباتش - ${s.batchName}.jpg'),
                subtitle: Text(batchSentAt == null
                    ? 'اضغط للمعاينة'
                    : 'اتبعت ✓ ${_when(batchSentAt!)} - اضغط للتعديل'),
                onTap: () => _open(BatchScreen(session: s)),
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  _editMark(busy ? null : () => _open(BatchScreen(session: s))),
                  IconButton(
                      tooltip: 'إرسال',
                      icon: const Icon(Icons.send_rounded),
                      onPressed: busy ? null : _sendBatch),
                  IconButton(
                      tooltip: 'مسح',
                      icon: const Icon(Icons.delete_rounded, color: Colors.red),
                      onPressed: busy ? null : _trashBatch),
                ]),
              ),
            ),
          if (showDraft)
            Card(
      shape: kCardShape,
              child: ListTile(
                leading: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.file(File(draft.first),
                      width: 48, height: 48, fit: BoxFit.cover, cacheWidth: 150),
                ),
                title: Text('إيصالات الدفع (${draft.length} صورة)'),
                subtitle: Text(receiptsSentAt == null
                    ? 'اضغط للمعاينة أو لتكمل التصوير'
                    : 'اتبعت ✓ ${_when(receiptsSentAt!)} - اضغط للتعديل'),
                onTap: _editReceipts,
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  _editMark(busy ? null : _editReceipts),
                  IconButton(
                      tooltip: 'مسح',
                      icon: const Icon(Icons.delete_rounded, color: Colors.red),
                      onPressed: _trashDraft),
                ]),
              ),
            ),
          if (showPdf)
            Card(
      shape: kCardShape,
              child: ListTile(
                leading: const Icon(Icons.picture_as_pdf_rounded, size: 36, color: Colors.red),
                title: Text(pf.file.path.split('/').last,
                    maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: Text(receiptsSentAt != null
                    ? 'اتبعت ✓ ${_when(receiptsSentAt!)} - اضغط لفتحه'
                    : 'اضغط لفتحه'),
                onTap: _openPdf,
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  _editMark(busy ? null : _editCurrentPdf),
                  IconButton(
                      tooltip: 'إرسال', icon: const Icon(Icons.send_rounded), onPressed: _sendPdf),
                  IconButton(
                      tooltip: 'مسح',
                      icon: const Icon(Icons.delete_rounded, color: Colors.red),
                      onPressed: _trashPdf),
                ]),
              ),
            ),
          for (final e in shownSessions) _sessionCard(e.$1 ? savedB[e.$2] : savedR[e.$2], e.$1, e.$2),
          if (!searching && scanCount > 0)
            Card(
              shape: kCardShape,
              child: ListTile(
                leading: Icon(Icons.document_scanner_rounded, size: 36, color: kAccent),
                title: Text('سكانر ($scanCount ${scanCount == 1 ? 'مستند' : 'مستندات'})'),
                subtitle: const Text('اضغط للفتح'),
                onTap: () async {
                  await _open(ScanDocsScreen(session: widget.session));
                  if (mounted) _reload();
                },
                trailing: _editMark(busy
                    ? null
                    : () async {
                        await _open(ScanDocsScreen(session: widget.session));
                        if (mounted) _reload();
                      }),
              ),
            ),
          for (final d in shownScanDocs) _scanDocCard(d),
          for (final sp in shownSaved) _savedCard(sp),
          if (!searching && trashN > 0)
            Card(
              key: const ValueKey('trashCard'),
              shape: kCardShape,
              child: ListTile(
                leading: const Icon(Icons.delete_outline_rounded, size: 32),
                title: Text('سلة المحذوفات ($trashN)'),
                subtitle: const Text('اللي اتمسح بيفضل ٧ أيام وتقدر ترجّعه'),
                onTap: () async {
                  await _open(const TrashScreen());
                  if (mounted) _reload();
                },
              ),
            ),
        ],
        if (searching && shownCount == 0) ...[
          const SizedBox(height: 16),
          Card(
            shape: kCardShape,
            child: ListTile(
              leading: const Icon(Icons.search_off_rounded),
              title: const Text('مفيش ملفات مطابقة للبحث'),
              subtitle: const Text('جرّب اسم أو تاريخ تاني، أو امسح البحث'),
              trailing: TextButton(
                onPressed: () => setState(() {
                  _filesSearchCtrl.clear();
                  _filesQ = '';
                  _filesDay = null;
                }),
                child: const Text('مسح البحث'),
              ),
            ),
          ),
        ],
        const SizedBox(height: 24),
        Center(
            child: Text('v$kVersion',
                style: const TextStyle(fontSize: 11, color: Colors.grey))),
        ];
        // الجزء اللي فوق (لحد السكانر) ثابت و«ملفاتي» بس هي اللي بتتحرك (والجزء الثابت بيتضغط على الشاشات القصيرة).
        return Column(children: [
          Padding(
              padding: EdgeInsets.fromLTRB(14, compact ? 8 : 14, 14, 0),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: top)),
          Expanded(child: ListView(padding: const EdgeInsets.fromLTRB(14, 0, 14, 14), children: files)),
        ]);
      }),
    );
  }
}

// =====================================================================
//  شاشة الباتش
// =====================================================================

/// نموذج بيانات الباتش جوه شاشة الباتش نفسها (بدل شاشة منفصلة). نفس القراءة والتحقق القديمين.
class _BatchInfoPanel extends StatefulWidget {
  final BatchInfo init;
  final String img;
  final Session session;
  final ValueNotifier<bool> sysReady;
  /// صور الباتشات لوحدها لما يكون في أكتر من باتش (كل صورة بتتقرا لوحدها وبعدين بتتجمع). فاضية = باتش واحد.
  final List<String> parts;
  final void Function(List<BatchOcr?> reads)? onPartsRead;
  const _BatchInfoPanel(
      {super.key,
      required this.init,
      required this.img,
      required this.session,
      required this.sysReady,
      this.parts = const [],
      this.onPartsRead});
  @override
  State<_BatchInfoPanel> createState() => _BatchInfoPanelState();
}

final ButtonStyle kSysBtn = OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: const Size(0, 38), tapTargetSize: MaterialTapTargetSize.shrinkWrap, visualDensity: VisualDensity.compact);

class _BatchInfoPanelState extends State<_BatchInfoPanel> {
  late final c1 = TextEditingController(); // صورة جديدة: عمرنا ما نملّا عدد قديم
  late final c2 =
      TextEditingController(text: widget.init.piasters.isEmpty ? '0' : widget.init.piasters);
  late final c3 =
      TextEditingController(text: widget.init.collected.isEmpty ? '0' : widget.init.collected);
  late final c4 = TextEditingController(); // صورة جديدة: عمرنا ما نملّا إجمالي قديم
  String? err;
  bool reading = true, d1 = false, d4 = false, alertsOpen = false, sysWarnOpen = false;
  String? note;
  List<String> alerts = const [];
  String? sysImg;
  bool sysBusy = false;
  String? sysWarn;

  @override
  void initState() {
    super.initState();
    widget.sysReady.value = false;
    _restoreTyped().whenComplete(_ocr); // الأرقام المحفوظة الأول، وبعدها الـ OCR (مبيكتبش فوقها)
    Store.systemPhoto().then((s) {
      if (mounted && s != null) {
        setState(() => sysImg = s);
        widget.sysReady.value = true;
        _checkSysTid(s);
      }
    });
  }

  Future<void> _pickSystem(ImageSource src) async {
    if (sysBusy) return;
    setState(() => sysBusy = true);
    try {
      // B2: لو أندرويد قفل التطبيق في كاميرا النظام، الصورة بترجع كصورة سيستم (مش باتش جديد)
      await markPickTarget('system');
      final XFile? x;
      try {
        x = await ImagePicker().pickImage(source: src); // الأصل زي ما اتصور
      } finally {
        await clearPickTarget();
      }
      if (x == null || !mounted) return;
      final dest =
          '${(await Store.dir()).path}/system_${DateTime.now().microsecondsSinceEpoch}.jpg';
      await File(x.path).copy(dest);
      await Store.setSystemPhoto(dest);
      if (mounted) {
        setState(() {
          sysImg = dest;
          sysWarn = null;
          err = null;
        });
        widget.sysReady.value = true;
        _checkSysTid(dest);
      }
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) setState(() => sysBusy = false);
    }
  }

  Future<void> _checkSysTid(String path) async {
    try {
      final lines = await _ocrLinesOf(path).timeout(const Duration(seconds: 20));
      final tids = sysPhotoTids(lines.map((l) => l.text).join('\n'));
      if (!mounted || sysImg != path) return;
      final w = sysTidWarning(tids, widget.session.unit, AppData.units);
      AppLog.i('sys tid read=${tids.join(',')} unit=${widget.session.unit.tid} warn=${w != null}');
      if (w != null) HapticFeedback.vibrate();
      unawaited(Store.setSysTidWarn(path, w)); // B8: التنبيه بيتكرر تاني قبل الإرسال
      setState(() => sysWarn = w);
    } catch (e) {
      AppLog.i('sys tid ocr failed: $e');
      // M2/F9: الفحص مخلصش (مهلة/خطأ): ملاحظة بس، مش تنبيه ومبتوقفش الإرسال
      if (mounted && sysImg == path && sysWarn == null) {
        setState(() => sysWarn = kSysTidUnread);
      }
    }
  }

  void _previewSystem() {
    final s = sysImg;
    if (s == null) return;
    Navigator.push(context,
        MaterialPageRoute(builder: (_) => ZoomPage(child: Image.file(File(s)))));
  }

  bool _restored = false;
  Timer? _saveT;

  Future<void> _restoreTyped() async {
    try {
      final t = await loadTypedBatchInfo();
      if (!mounted) return;
      setState(() {
        if (t.count != null && t.count!.isNotEmpty) {
          c1.text = t.count!;
          d1 = true;
          _restored = true;
        }
        if (t.total != null && t.total!.isNotEmpty) {
          c4.text = t.total!;
          d4 = true;
          _restored = true;
        }
        if (t.pi != null) c2.text = t.pi!;
        if (t.col != null) c3.text = t.col!;
      });
    } catch (e, st) {
      AppLog.e('batch.restoreTyped', e, st);
    }
  }

  /// بعد تراجع/إعادة: الخانات وصورة السيستم يرجعوا للي في الإعدادات
  /// بالظبط (والحفظ المؤجل بيتلغي عشان ميكتبش فوق الحالة المرجوعة).
  Future<void> reloadFromPrefs() async {
    _saveT?.cancel();
    try {
      final t = await loadTypedBatchInfo();
      final sys = await Store.systemPhoto();
      if (!mounted) return;
      setState(() {
        c1.text = t.count ?? '';
        d1 = (t.count ?? '').isNotEmpty;
        c4.text = t.total ?? '';
        d4 = (t.total ?? '').isNotEmpty;
        c2.text = t.pi ?? '0';
        c3.text = t.col ?? '0';
        _restored = d1 || d4;
        sysImg = sys;
        if (sys == null) sysWarn = null;
      });
      widget.sysReady.value = sys != null;
    } catch (e, st) {
      AppLog.e('batch.reloadTyped', e, st);
    }
  }

  /// بيحفظ اللي الموظف كتبه بس (العدد والإجمالي لو كتبهم بإيده، والقروش والمجمعة).
  void _saveSoon() {
    _saveT?.cancel();
    _saveT = Timer(const Duration(milliseconds: 400), () {
      saveTypedBatchInfo(
          count: d1 ? c1.text : null, pi: c2.text, col: c3.text, total: d4 ? c4.text : null);
    });
  }

  /// قراءة كل صورة باتش متخزنة بالمسار (المسار بيتغيّر مع أي تعديل، فمفيش قراءة قديمة بتترجع غلط).
  static final Map<String, BatchOcr> _partReads = {};

  /// أكتر من باتش: كل صورة بتتقرا لوحدها بنفس قراءة الباتش العادية (لو فيها كذا ورقة بتتقسم وتتجمع جواها)،
  /// وبعدين المجموع. كله أو مفيش: أي باتش مش واضح ← العدد والإجمالي يفضلوا فاضيين.
  Future<void> _ocrParts() async {
    final parts = widget.parts;
    final rs = <BatchOcr?>[];
    for (final f in parts) {
      var r = _partReads[f];
      if (r == null) {
        try {
          r = await readBatchInfo(f).timeout(const Duration(seconds: 25));
          if (_partReads.length > 40) _partReads.remove(_partReads.keys.first);
          _partReads[f] = r;
        } catch (e) {
          AppLog.i('batch part ocr failed: $e');
        }
      }
      rs.add(r);
      if (!mounted) return;
    }
    final m = combineBatchPhotos(rs);
    final ws = <String>[
      ...groupPartWarnings([for (final r in rs) r == null ? const <String>[] : batchOcrWarnings(r, widget.session)]),
      ...batchMergeWarnings(rs),
    ];
    AppLog.i('batch parts ocr ${parts.length} photos ${m.slips} slips ${m.count} / ${m.total} unclear=${m.unclear}');
    if (ws.isNotEmpty) HapticFeedback.vibrate();
    widget.onPartsRead?.call(rs);
    setState(() {
      reading = false;
      alerts = ws;
      if (!d1) c1.text = m.count ?? '';
      if (!d4) c4.text = m.total ?? '';
      note = batchMergeNote(m);
      if (_restored) {
        note = 'الأرقام اللي كتبتها قبل كده اترجعت. راجعها قبل الإرسال'
            '${m.count != null ? ' (المجموع المقروء من الباتشات: ${m.count} معاملة - ${m.total})' : ''}';
      }
    });
  }

  Future<void> _ocr() async {
    if (widget.parts.length >= 2) return _ocrParts();
    BatchOcr? r;
    try {
      r = await readBatchInfo(widget.img).timeout(const Duration(seconds: 25));
    } catch (e) {
      AppLog.i('batch ocr failed: $e');
    }
    if (!mounted) return;
    final ws = r == null ? const <String>[] : batchOcrWarnings(r, widget.session);
    if (ws.isNotEmpty) HapticFeedback.vibrate();
    setState(() {
      reading = false;
      alerts = ws;
      if (!d1) c1.text = r?.count ?? ''; // قراءة فاشلة/ملتبسة تفضل فاضية
      if (!d4) c4.text = r?.total ?? '';
      if (r?.count == null && r?.total == null) {
        note = 'معرفتش أقرا الأرقام من الصورة، اكتبها بإيدك';
      } else if (r?.count == null || r?.total == null) {
        note = 'اتقرا جزء بس من الصورة، كمّل الباقي وراجع القيم';
      } else if ((r?.missing ?? 0) > 0) {
        note = 'في ورقة باتش مش واضحة في الصورة، الإجمالي والعدد ممكن يكونوا ناقصين. راجعهم من الصورة';
      } else if ((r?.parts ?? 1) > 1) {
        note = 'اتقرا ${r!.parts} أوراق باتش في الصورة واتجمعوا (${r!.detail}). راجع القيم قبل الإرسال';
      } else {
        note = 'اتقرا من الصورة، راجع القيم قبل الإرسال';
      }
      if (_restored) note = 'الأرقام اللي كتبتها قبل كده اترجعت. راجعها قبل الإرسال';
    });
  }

  @override
  void dispose() {
    c1.dispose();
    c2.dispose();
    c3.dispose();
    _saveT?.cancel();
    if (d1 || d4) {
      // آخر حاجة اتكتبت قبل ما الشاشة تتقفل
      saveTypedBatchInfo(count: d1 ? c1.text : null, pi: c2.text, col: c3.text, total: d4 ? c4.text : null);
    }
    c4.dispose();
    super.dispose();
  }

  /// نفس تحققات الشاشة القديمة بالظبط. بيرجّع null لو في خطأ (والرسالة بتظهر) أو المستخدم ما كملش.
  Future<BatchInfo?> submit() async {
    if (sysImg == null) {
      setState(() => err = 'صوّر أو اختار صورة السيستم الأول');
      return null;
    }
    final count = _digits(c1.text), pi = _digits(c2.text);
    final col = _digits(c3.text), tot = _digits(c4.text);
    bool isInt(String s) => RegExp(r'^\d+$').hasMatch(s);
    String? e;
    if (!isInt(count)) {
      e = 'اكتب عدد المعاملات (أرقام بس)';
    } else if (pi.isNotEmpty && !isInt(pi)) {
      e = 'عدد القروش الفاصلة لازم يكون رقم';
    } else if (col.isNotEmpty && !isInt(col)) {
      e = 'عدد المعاملات المجمعة لازم يكون رقم';
    }
    final t = double.tryParse(tot);
    if (e == null && (t == null || t < 0)) e = 'اكتب الإجمالي صح (مثال 28107.19)';
    if (e != null) {
      setState(() => err = e);
      snack(context, e);
      return null;
    }
    setState(() => err = null);
    if (alerts.isNotEmpty) {
      final go = await confirmWarnings(context, alerts, title: 'تنبيه في ورقة الباتش', go: 'متابعة برضه');
      if (!go || !mounted) return null;
    }
    return BatchInfo('${int.parse(count)}', pi.isEmpty ? '0' : '${int.parse(pi)}',
        col.isEmpty ? '0' : '${int.parse(col)}', t!.toStringAsFixed(2));
  }

  Widget _f(TextEditingController c, String label,
          {bool dec = false, bool selectAll = false, VoidCallback? onEdit}) =>
      Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: TextField(
            controller: c,
            onChanged: onEdit == null ? null : (_) => onEdit(),
            onTap: selectAll
                ? () => c.selection = TextSelection(baseOffset: 0, extentOffset: c.text.length)
                : null,
            keyboardType: TextInputType.numberWithOptions(decimal: dec),
            decoration: InputDecoration(labelText: label, isDense: true, border: kFieldBorder, contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9)),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 2),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (reading)
            const Padding(
              padding: EdgeInsets.only(bottom: 4),
              child: Row(children: [
                SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                SizedBox(width: 10),
                Expanded(child: Text('جاري قراءة الأرقام من صورة الباتش...')),
              ]),
            )
          else if (note != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(note!, style: const TextStyle(color: Colors.grey, fontSize: 12.5)),
            ),
          if (alerts.isNotEmpty)
            InkWell(
              onTap: () => setState(() => alertsOpen = !alertsOpen),
              child: Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.red.withAlpha(28),
                  border: Border.all(color: Colors.redAccent.withAlpha(170)),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 17),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      for (final a in (alertsOpen ? alerts : alerts.take(1)))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 3),
                          child: Text(a,
                              maxLines: alertsOpen ? null : 2,
                              overflow: alertsOpen ? null : TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                        ),
                    ]),
                  ),
                  if (alerts.length > 1) Text(alertsOpen ? '▴' : '${alerts.length} ▾', style: const TextStyle(fontSize: 12)),
                ]),
              ),
            ),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _f(c1, 'عدد المعاملات', onEdit: () {
                        d1 = true;
                        _saveSoon();
                      }),
            _f(c4, 'الإجمالي', dec: true, onEdit: () {
                        d4 = true;
                        _saveSoon();
                      }),
          ]),
          const SizedBox(height: 6),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _f(c2, 'القروش الفاصلة', selectAll: true, onEdit: _saveSoon),
            _f(c3, 'المعاملات المجمعة', selectAll: true, onEdit: _saveSoon),
          ]),
          // أزرار السيستم (صوّر / معرض / معاينة) بقت زرار واحد «السيستم» في الصف اللي تحت جنب «ضيف باتش»
          if (sysWarn != null)
            InkWell(
              onTap: () => setState(() => sysWarnOpen = !sysWarnOpen),
              child: Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 6),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.orange.withAlpha(30),
                  border: Border.all(color: Colors.orange.withAlpha(190)),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 17),
                  const SizedBox(width: 6),
                  Expanded(
                      child: Text(sysWarn!,
                          maxLines: sysWarnOpen ? null : 2,
                          overflow: sysWarnOpen ? null : TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600))),
                  Text(sysWarnOpen ? '▴' : '▾', style: const TextStyle(fontSize: 12)),
                ]),
              ),
            ),
          if (err != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(err!, style: const TextStyle(color: Colors.red)),
            ),
        ]),
      );
}

class BatchScreen extends StatefulWidget {
  final Session session;
  final bool fresh; // true = تصوير باتش جديد (من غير ما نفتح القديم)
  const BatchScreen({super.key, required this.session, this.fresh = false});
  @override
  State<BatchScreen> createState() => _BatchScreenState();
}

class _BatchScreenState extends State<BatchScreen> {
  String? img;
  Tag? tag;
  TagPos? pos;
  double? aspect;
  bool busy = false;
  bool noTag = false; // الصورة دي من غير ورقة بيانات
  bool kept = false; // الصورة دي محفوظة للأرشيف بعد الإرسال
  final _panelKey = GlobalKey<_BatchInfoPanelState>();
  bool _keepSys = false; // B7: الموظف اختار يعيد ورقة الباتش بس ويسيب صورة السيستم
  final _sysReady = ValueNotifier<bool>(false);
  final _viewTc = TransformationController(); // تكبير عرض الصورة بس (مش بيأثر على الملف المبعوت)
  BatchInfo? _binit;

  @override
  void initState() {
    super.initState();
    unawaited(_warmTags());
    unawaited(_loadBatchInit());
    _extStartWatch();
    unawaited(ExternalOrigin.load(true).then((o) {
      _ext = o;
      if (mounted && img != null) unawaited(_extBaselineIfNeeded());
    }));
    _init();
  }
  // --- حفظ ملف مفتوح من بره على نفس الملف أو ملف جديد ---
  ExternalOrigin? _ext;
  bool _extDirty = false;
  bool _extBusy = false;
  bool _extLeaving = false;
  Timer? _extTimer;

  String _extSnapshotLegacy() => ExternalSave.snapOf([if (img != null) img!, ...parts],
      'noTag=$noTag pos=${pos == null ? '' : '${pos!.cx.toStringAsFixed(4)},${pos!.cy.toStringAsFixed(4)},${pos!.s.toStringAsFixed(4)}'}');

  Future<String> _extSnapshot() => ExternalSave.snapOfAsync(
      [?img, ...parts],
      'noTag=$noTag pos=${pos == null ? '' : '${pos!.cx.toStringAsFixed(6)},${pos!.cy.toStringAsFixed(6)},${pos!.s.toStringAsFixed(6)}'} who=${widget.session.who}',
      const [
        'bi_count', 'bi_pi', 'bi_col', 'bi_total',
        'bt_count', 'bt_pi', 'bt_col', 'bt_total', 'bandScale2'
      ]);

  void _extStartWatch() {
    _extTimer?.cancel();
    _extTimer =
        Timer.periodic(const Duration(milliseconds: 900), (_) => unawaited(_extCheck()));
  }

  /// أول ما الشاشة تجهز: لو ده أول فتح للملف، الحالة الحالية هي الأساس
  /// (مش تعديل). أي اختلاف بعد كده = تعديل يظهر له اختيار الحفظ.
  Future<void> _extBaselineIfNeeded() async {
    final o = _ext;
    if (o == null) return;
    // أول فتح: الحالة الحالية هي الأساس. بصمة قديمة (قبل البصمة الشاملة)
    // ومفيش تعديل عليها: بتترقّى للجديدة بهدوء عشان الشريط ميظهرش على
    // الفاضي بعد التحديث، ولو عليها تعديل لسه متحفظش الشريط يفضل ظاهر
    if (o.snap.isEmpty ||
        (!o.snap.startsWith('v2:') && _extSnapshotLegacy() == o.snap)) {
      o.snap = await _extSnapshot();
      await _extPersist();
    }
    await _extCheck();
  }

  bool _extChecking = false;

  Future<void> _extCheck() async {
    unawaited(_undo.tick());
    final o = _ext;
    if (!mounted || o == null || o.snap.isEmpty || _extChecking) return;
    _extChecking = true;
    try {
      final dirty = await _extSnapshot() != o.snap;
      if (mounted && dirty != _extDirty) setState(() => _extDirty = dirty);
    } finally {
      _extChecking = false;
    }
  }

  Future<void> _extPersist() async {
    await ExternalOrigin.store(true, _ext);
  }

  Future<({Uint8List bytes, String ext})> _extOutput(bool same) async {
    final o = _ext!;
    final path = img;
    if (path == null) throw const ExternalSaveError('مفيش صورة باتش تحفظها');
    await _flushPos();
    final bytes = await composeBatch(path, widget.session);
    final ext = ExternalSave.extOf(o.name, o.mime, 'jpg');
    return (bytes: await ExternalSave.asFormat(bytes, ext), ext: ext);
  }

  /// حفظ التعديل: same = فوق الأصلي بنفس الـ URI في مكانه، وغير كده
  /// ملف جديد بمختار النظام. بيرجّع true لو اتحفظ فعلاً.
  Future<bool> _extDoSave(bool same) async {
    final o = _ext;
    if (o == null || _extBusy) return false;
    setState(() => _extBusy = true);
    File? tmp;
    try {
      final out = await _extOutput(same);
      tmp = File(
          '${(await Store.dir()).path}/extsave_${DateTime.now().microsecondsSinceEpoch}.${out.ext}');
      await tmp.writeAsBytes(out.bytes, flush: true);
      if (!mounted) return false;
      if (same) {
        // إذن الكتابة موجود: كتابة مباشرة. العنوان قراية بس (اتفتح من
        // تطبيق تاني): اختيار نفس الملف مرة واحدة من مختار النظام
        // بإذن كتابة ثابت، وبعدها الكتابة فوقه والحفظ الجاي مباشر
        final outcome = await ExternalSave.saveSameInteractive(context, o, tmp.path,
            persistOrigin: _extPersist);
        if (outcome == ExternalSameOutcome.wantNew && mounted) {
          setState(() => _extBusy = false);
          return await _extDoSave(false);
        }
        if (outcome != ExternalSameOutcome.saved) return false;
        o.snap = await _extSnapshot();
        await _extPersist();
        if (mounted) {
          setState(() => _extDirty = false);
          snack(context, 'اتحفظ على نفس الملف: ${o.name}');
        }
        return true;
      }
      final created = await ExternalSave.createFile(
          ExternalSave.suggestedName(o, out.ext), ExternalSave.mimeOfExt(out.ext));
      if (created == null || created.uri.isEmpty) return false; // لغى: مفيش حفظ صامت
      final w = await ExternalSave.writeUri(created.uri, tmp.path);
      if (w.error != null) {
        if (mounted) {
          snack(context, 'تعذر إنشاء الملف الجديد: ${w.error} (مفيش حاجة اتحفظت في مكان تاني)');
        }
        return false;
      }
      _ext = ExternalOrigin(
          uri: created.uri,
          name: created.name.isEmpty ? ExternalSave.suggestedName(o, out.ext) : created.name,
          mime: created.mime.isEmpty ? ExternalSave.mimeOfExt(out.ext) : created.mime,
          snap: await _extSnapshot());
      await _extPersist();
      if (mounted) {
        setState(() => _extDirty = false);
        snack(context, 'اتعمل ملف جديد: ${_ext!.name}');
      }
      return true;
    } on ExternalSaveError catch (e) {
      if (!mounted) return false;
      if (same && e.offerNew) {
        final wantNew =
            await askExternalNewInstead(context, 'مينفعش الحفظ على نفس الملف', e.message);
        if (wantNew && mounted) {
          setState(() => _extBusy = false);
          return await _extDoSave(false);
        }
        return false;
      }
      snack(context, e.message);
      return false;
    } catch (e, st) {
      AppLog.e('extSave.batch', e, st);
      if (mounted) snack(context, 'تعذر حفظ التعديل: ${errText(e)}');
      return false;
    } finally {
      if (tmp != null) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      if (mounted && _extBusy) setState(() => _extBusy = false);
    }
  }

  /// خروج وفي تعديل متحفظش على الأصل: نفس الاختيارين + خروج من غير حفظ.
  Future<void> _extAskExit() async {
    final o = _ext;
    if (o == null || _extBusy) return;
    final choice = await askExternalSave(context, o.name);
    if (!mounted || choice == null) return;
    if (choice == 'exit') {
      setState(() => _extLeaving = true);
      Navigator.pop(context);
      return;
    }
    if (await _extDoSave(choice == 'same') && mounted) Navigator.pop(context);
  }

  Widget _extBar() => _ext == null || !_extDirty
      ? const SizedBox.shrink()
      : externalSaveBar(
          name: _ext!.name,
          busy: _extBusy,
          onSame: () => unawaited(_extDoSave(true)),
          onNew: () => unawaited(_extDoSave(false)));

  // --- التراجع العام (تعديل/حذف/إضافة/ترتيب/ورقة ومكانها/بيانات) ---
  late final ScreenUndo _undo = ScreenUndo(
    fingerprint: () async {
      final p = await SharedPreferences.getInstance();
      final sys = p.getString('systemImg');
      return '${await _extSnapshot()}#sys=${sys == null ? '' : ExternalSave.fileSnap(sys)}'
          '#kept=$kept#whole=${p.getString('batchWholeEdit') ?? ''}';
    },
    capture: (fp) async {
      await _flushPos();
      final sys = (await SharedPreferences.getInstance()).getString('systemImg');
      return ScreenUndo.snap(
        fp,
        [?img, ...parts],
        [
          for (final k in SavedSlots.biKeys)
            if (k != 'extOriginBatch') k,
          'bandScale2', 'lastPos_b', 'lastBot_b', 'batchWholeEdit', 'kept',
        ],
        extraFiles: [?sys],
      );
    },
    restore: (snap) async {
      await ScreenUndo.applySnap(snap, cleanPaths: [?img, ...parts]);
      final ps = await Store.batchParts();
      parts = ps.length >= 2 ? ps : [];
      _partOcr = const [];
      final cur = await Store.batchImg();
      if (cur != null) {
        await _show(cur);
      } else if (mounted) {
        setState(() => img = null);
      }
      await _loadBatchInit();
      await _panelKey.currentState?.reloadFromPrefs();
      await _extCheck();
    },
    isBusy: () => busy || _extBusy || img == null || _binit == null,
    onChanged: () {
      if (mounted) setState(() {});
    },
    onError: (m) {
      if (mounted) snack(context, m);
    },
  );

  Future<void> _loadBatchInit() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() => _binit = BatchInfo(p.getString('bi_count') ?? '', p.getString('bi_pi') ?? '',
        p.getString('bi_col') ?? '', p.getString('bi_total') ?? ''));
  }

  Future<void> _toggleTag(bool hide) async {
    final path = img;
    if (path == null) return;
    setState(() => noTag = hide);
    // تبديل إظهار/إخفاء: القفل بعد الفتح بيرجّع الصورة زي ما كانت
    if (hide) {
      await Store.hideTag(path);
    } else {
      await Store.showTag(path);
    }
  }

  /// حفظ الباتش في الأرشيف بعد الإرسال (بدل المسح بعد ١٢ ساعة).
  Future<void> _toggleKeep() async {
    final path = img;
    if (path == null) return;
    final v = !kept;
    setState(() => kept = v);
    await Store.setKept(path, v);
    if (mounted) snack(context, v ? 'هيتحفظ في الأرشيف لما تمسحه من "ملفاتي"' : 'اتشال من المحفوظات');
  }

  Future<void> _init() async {
    // B2: صورة سيستم رجعت بعد ما أندرويد قفل التطبيق في الكاميرا: بتتحط صورة سيستم للباتش الحالي
    final lostSys = await takeLostPick('system');
    if (lostSys != null) {
      try {
        final dest = '${(await Store.dir()).path}/system_${DateTime.now().microsecondsSinceEpoch}.jpg';
        await File(lostSys).copy(dest);
        await Store.setSystemPhoto(dest);
        if (mounted) snack(context, 'صورة السيستم رجعت بعد ما التطبيق اتقفل');
      } catch (e, st) {
        AppLog.e('batch.lostSystem', e, st);
      }
    }
    final lost = await takeLostPick('batch');
    if (lost != null && mounted) {
      try {
        final path = await persistImage(
            lost, 'batch_${DateTime.now().microsecondsSinceEpoch}.jpg',
            filter: ScanFilter.adaptive, profile: ImageQualityProfile.batch);
        await Store.setBatchImg(path, fresh: true, keepSystem: _keepSys);
        await _show(path);
        _lastScanManual = true;
        if (mounted && img != null) await _edit(tab: 2);
        return;
      } catch (e) {
        if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
      }
    }
    final cur = await Store.batchImg();
    if (!mounted) return;
    if (cur != null && !widget.fresh) {
      final ps = await Store.batchParts();
      if (ps.length >= 2) {
        parts = ps;
        await _show(cur);
      } else {
        if (ps.isNotEmpty) await Store.setBatchParts(const []);
        await _show(cur);
      }
      // صورة «ضيف باتش» من المعرض رجعت بعد ما أندرويد قفل التطبيق
      final lostAdd = await takeLostPick('batchadd');
      if (lostAdd != null && mounted && img != null) {
        final saved = await _persistPart(lostAdd);
        if (saved != null && mounted) {
          _lastScanManual = true;
          final out = await _editPart(saved, tab: 2);
          if (out != null && out != kRetake && mounted) await _addPartPath(out);
        }
      }
    } else {
      _capture();
    }
  }

  /// بيجهّز رسم الورقة مرة واحدة في الخلفية (ميتكررش بعد كل تصوير).
  Future<void> _warmTags() async {
    try {
      tag ??= await receiptTag(1000, widget.session, batch: true);
    } catch (e, st) {
      AppLog.e('warmTags', e, st);
    }
  }

  Future<void> _show(String path) async {
    try {
      final t = tag ?? await receiptTag(1000, widget.session, batch: true);
      final a = await imageAspect(path);
      var p0 = await Store.pos(path);
      if (p0 == null) {
        final last = await Store.lastBatchPos(a);
        if (last != null) {
          p0 = last;
          await Store.setPosFor(path, last);
        } else {
          p0 = bottomTagPos(t, a); // أول مرة: أسفل الصورة بعرضها كله (من غير حفظ، بيتحسب مع كل صورة)
        }
      }
      final p = fitTagPos(p0, t, a);
      if (p.cx != p0.cx || p.cy != p0.cy) await Store.setPosFor(path, p);
      final nt = await Store.tagHidden(path); // صورة ملف مفتوح: زي ما هي من غير ورقة جديدة
      final kp = await Store.isKept(path);
      if (!mounted) return;
      _viewTc.value = Matrix4.identity();
      setState(() {
        noTag = nt;
        kept = kp;
        tag = t;
        img = path;
        aspect = a;
        pos = p;
      });
      unawaited(_extBaselineIfNeeded());
    } catch (e) {
      if (mounted) {
        snack(context, 'تعذر فتح الصورة: ${errText(e)}');
        Navigator.pop(context);
      }
    }
  }

  /// بيحفظ الصورة كباتش ويعرضها. بيرجّع true لو نجح.
  Future<bool> _ingest(String src) async {
    setState(() => busy = true);
    try {
      if (!await confirmImageNotDuplicate(
          context, src, [?img, ...parts],
          where: 'الباتش الحالي')) {
        return false;
      }
      final path = await persistImage(
          src, 'batch_${DateTime.now().microsecondsSinceEpoch}.jpg',
          filter: ScanFilter.adaptive, applyNow: false,
          profile: ImageQualityProfile.batch);
      await Store.setBatchImg(path, fresh: true, keepSystem: _keepSys);
      await _show(path);
      unawaited(qualityWarning(path).then((warn) {
        if (warn != null && mounted) snack(context, warn);
      }));
      return true;
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
      return false;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  /// نسخة سريعة للتصوير بالكاميرا: بتحفظ الصورة بس وترجّع مسارها، من غير تجهيز المعاينة
  /// ولا فحص الجودة قبل شاشة التعديل (دول بيتعملوا بعد ما الموظف يخلّص التعديل).
  Future<String?> _ingestQuick(String src, {bool keepOriginal = false}) async {
    try {
      if (!await confirmImageNotDuplicate(
          context, src, [?img, ...parts],
          where: 'الباتش الحالي')) {
        return null;
      }
      final path = await persistImage(
          src, 'batch_${DateTime.now().microsecondsSinceEpoch}.jpg',
          filter: ScanFilter.adaptive, applyNow: false, keepOriginal: keepOriginal,
          profile: ImageQualityProfile.batch);
      await Store.setBatchImg(path, fresh: true, keepSystem: _keepSys);
      return path;
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
      return null;
    }
  }

  /// لو الموظف خرج من شاشة التعديل بدون حفظ: بنطبّق فلتر الإيصال قبل العرض.
  Future<void> _ensureBatchFiltered(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) {
        final base0 = File(Store.baseOf(path));
        // لو الأصل محفوظ: الفلتر بيترسم منه (مرة تانية = نفس النتيجة، مش فلتر فوق فلتر)
        final raw = await base0.exists() ? await base0.readAsBytes() : await f.readAsBytes();
        // B1: الأصل الخام بيتحفظ كنسخة _base قبل ما الفلتر يترسم على الملف، فأي قص/فلتر بعد كده
        // بيترسم من الأصل مرة واحدة (مش فلتر فوق فلتر). الملف اللي بيتبعت نفس الناتج بالظبط زي الأول.
        final base = File(Store.baseOf(path));
        if (!await base.exists()) await base.writeAsBytes(raw, flush: true);
        await f.writeAsBytes(await applyFilter(raw,
          await resolveImageFilter(path),
          profile: await Store.qualityProfile(path)));
        await Store.setEditPending(path, false); // الفلتر اترسم خلاص
        await FileImage(f).evict();
      }
    } catch (e, st) {
      AppLog.e('batch.lateFilter', e, st);
    }
  }

  /// كاميرا التطبيق: صورة واحدة بس، بعدها شاشة التعديل علطول (من غير عداد).
  /// B7: لو فيه باتش وصورة سيستم ولسه متبعتش، نسأل: نصوّر الورقة بس ونسيب صورة السيستم؟
  Future<void> _retake(Future<void> Function() go) async {
    var keep = false;
    if (img != null && await Store.batchSentAt() == null && await Store.systemPhoto() != null) {
      if (!mounted) return;
      keep = await askYesNo(context, 'صورة السيستم',
          'تحتفظ بصورة السيستم الحالية وتعيد تصوير ورقة الباتش بس؟',
          yes: 'احتفظ بيها', no: 'صورة سيستم جديدة');
    }
    _keepSys = keep;
    if (!mounted) return;
    await go();
  }

  Future<void> _capture() async {
    final engine = await Store.scanEngine();
    final perf = await Store.perfMode();
    if (!mounted) return;
    // الباتش يفضل على ماسح جوجل الأساسي (قص بس) حتى لو الإيصالات على الوضع الكامل: صورة خام أنضف للـ OCR
    if (engine >= 1 && !_scannerFailed && perf != PerfMode.lite) {
      await _captureGoogle();
      // لو الماسح فشل دلوقتي (مش متاح) نكمل بكاميرا A2R تلقائياً
      if (_scannerFailed && mounted) await _captureA2R();
    } else {
      await _captureA2R();
    }
  }

  /// ماسح جوجل الذكي: صورة واحدة مقصوصة، وبعدها شاشة التعديل على الفلاتر.
  Future<void> _captureGoogle() async {
    final paths = await scanImages(context, 1, camFallback: true);
    if (paths.isEmpty || !mounted) {
      if (_scannerFailed) return; // الدالة اللي فوق هتفتح كاميرا A2R
      if (mounted && img == null) Navigator.pop(context);
      return;
    }
    final manual = _lastScanManual; // true لو الماسح فشل واتحوّلنا للمعرض
    final saved = await _ingestQuick(paths.first, keepOriginal: !manual);
    if (saved == null) {
      if (mounted && img == null) Navigator.pop(context);
      return;
    }
    _lastScanManual = manual;
    if (mounted && await _edit(tab: manual ? 0 : 2, fromCam: true, path: saved)) {
      await Store.retireBatchImg();
      if (mounted) setState(() => img = null);
      await _captureGoogle(); // إعادة أخذ
      return;
    }
    if (mounted && img == null) {
      final cur = await Store.batchImg();
      if (cur != null) {
        if (cur == saved) await _ensureBatchFiltered(cur);
        await _show(cur);
      }
    }
    final shown = img;
    if (shown != null) {
      unawaited(qualityWarning(shown).then((warn) {
        if (warn != null && mounted) snack(context, warn);
      }));
    }
    if (mounted && img == null) Navigator.pop(context);
  }

  Future<void> _captureA2R() async {
    if (!await ensureCamera(context)) {
      if (mounted && img == null) Navigator.pop(context);
      return;
    }
    if (!mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => A2RCameraScreen(
          title: 'الباتش',
          single: true,
          onShot: (p) async {
            _lastScanManual = true; // من غير قص: شاشة التعديل تحدد حدود الورقة تلقائياً
            final saved = await _ingestQuick(p);
            if (saved == null) return null;
            if (mounted && await _edit(tab: 2, fromCam: true, path: saved)) {
              // إعادة أخذ: نمسح الصورة دي والكاميرا تفضل مفتوحة
              await Store.retireBatchImg();
              if (mounted) setState(() => img = null);
              return null;
            }
            if (mounted && img == null) {
              // خرج من التعديل من غير حفظ: نطبّق فلتر الإيصال ونعرضها
              final cur = await Store.batchImg();
              if (cur != null) {
                if (cur == saved) await _ensureBatchFiltered(cur);
                await _show(cur);
              }
            }
            final shown = img;
            if (shown != null) {
              unawaited(qualityWarning(shown).then((warn) {
                if (warn != null && mounted) snack(context, warn);
              }));
            }
            return const A2RCamState(close: true);
          },
          onGallery: () async {
            final before = img;
            await _gallery();
            return img != before ? const A2RCamState(close: true) : null;
          },
        ),
      ),
    );
    if (mounted && img == null) Navigator.pop(context);
  }


  // =================== باتشات كتير في صورة واحدة ===================
  /// صور الباتشات لوحدها (بالترتيب) لما يكون في أكتر من باتش. فاضية = باتش واحد (الشاشة زي الأول بالظبط).
  List<String> parts = [];
  List<BatchOcr?> _partOcr = const [];

  double get _tagRatio {
    final t = tag;
    return t == null || t.w <= 0 ? 0.3 : t.h / t.w;
  }

  /// نتيجة قراءة كل باتش (من اللوحة): للكروت، وللترتيب التلقائي برقم الباتش.
  void _onPartsRead(List<BatchOcr?> rs) {
    if (!mounted || rs.length != parts.length) return;
    setState(() => _partOcr = rs);
    unawaited(() async {
      if (await Store.batchPartsManual() || busy || !mounted) return;
      final ord = batchMergeOrder(rs);
      if (ord == null) return;
      var same = true;
      for (var i = 0; i < ord.length; i++) {
        if (ord[i] != i) same = false;
      }
      if (same) return;
      final cur = List.of(parts);
      if (cur.length != ord.length) return;
      await _applyParts([for (final i in ord) cur[i]]);
    }());
  }

  /// بيحفظ القايمة: باتش واحد ← صورته هي صورة الباتش، أكتر ← صورة مجمّعة جديدة.
  Future<bool> _applyParts(List<String> list, {bool? manualOrder}) async {
    if (list.isEmpty) return false;
    setState(() => busy = true);
    Store.working++;
    try {
      await _flushPos();
      if (list.length < 2) {
        final one = list.single;
        await Store.setBatchParts(const []);
        await Store.setBatchComposite(one);
        parts = [];
        _partOcr = const [];
        await _show(one);
      } else {
        final sp = await SharedPreferences.getInstance();
        final hadWhole = img != null && sp.getString('batchWholeEdit') == img;
        final (comp, _) = await buildBatchComposite(list, tagRatio: _tagRatio);
        if (hadWhole) {
          await sp.remove('batchWholeEdit');
          if (mounted) snack(context, 'الصورة اتعملت من جديد بالباتشات — ظبط «اظبط الصورة» اتشال، اعمله تاني لو محتاج');
        }
        if (img != null && await Store.asIs(img!)) {
          await Store.setAsIs(comp, true); // تعديل/ترتيب ميضيفش الورقة لوحده
        } else if (noTag) {
          await Store.setNoTag(comp, true);
        }
        if (img != null) await Store.carryTagWas(img!, comp);
        await Store.setBatchParts(list, manualOrder: manualOrder);
        await Store.setBatchComposite(comp);
        parts = List.of(list);
        _partOcr = const [];
        await _show(comp);
      }
      return true;
    } catch (e) {
      if (mounted) snack(context, 'تعذر دمج الباتشات: ${errText(e)}');
      return false;
    } finally {
      Store.working--;
      if (mounted) setState(() => busy = false);
    }
  }

  /// صورة باتش جديدة (من الكاميرا أو المعرض) بتتحفظ بنفس إعدادات صورة الباتش (من غير ما تبقى صورة الباتش الحالية).
  Future<String?> _persistPart(String src, {bool keepOriginal = false}) async {
    try {
      return await persistImage(src, 'batch_${DateTime.now().microsecondsSinceEpoch}.jpg',
          filter: ScanFilter.adaptive, applyNow: false, keepOriginal: keepOriginal,
          profile: ImageQualityProfile.batch);
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
      return null;
    }
  }

  /// نفس شاشة التعديل (القص والفلتر) بتاعة صورة الباتش. بيرجّع الصورة بعد التعديل،
  /// أو kRetake، أو null لو الموظف خرج (صورة جديدة: بيتطبق عليها الفلتر وتتاخد زي ما هي).
  Future<String?> _editPart(String path, {int tab = 2, bool fromCam = false, bool isNew = true}) async {
    final out = await Navigator.push<String>(
      context,
      PageRouteBuilder<String>(
        transitionDuration: const Duration(milliseconds: 110),
        reverseTransitionDuration: const Duration(milliseconds: 100),
        pageBuilder: (_, _, _) =>
            EditorPage(path: path, prefix: 'batch_', initialTab: tab, canRetake: fromCam),
        transitionsBuilder: (_, a, _, child) => FadeTransition(opacity: a, child: child),
      ),
    );
    if (out == kRetake) return kRetake;
    if (out == null) {
      if (!isNew) return null;
      await _ensureBatchFiltered(path);
      return path;
    }
    if (out != path && await Store.asIs(path)) {
      await Store.setAsIs(out, true); // تعديل صورة ملف ميضيفش الورقة لوحده
    }
    if (out != path) await Store.carryTagWas(path, out);
    if (out != path && isNew) await Store.del(path); // نسخة مؤقتة لسه محدش شافها
    return out;
  }

  /// صورة باتش جديدة كاملة: تصوير/معرض ← القص والفلتر. null = اتلغى.
  Future<String?> _newPart(bool camera) async {
    while (mounted) {
      String? raw;
      var manual = true, keepOrig = false;
      if (camera) {
        final engine = await Store.scanEngine();
        final perf = await Store.perfMode();
        if (!mounted) return null;
        if (engine >= 1 && !_scannerFailed && perf != PerfMode.lite) {
          final paths = await scanImages(context, 1, camFallback: true);
          if (paths.isNotEmpty) {
            raw = paths.first;
            manual = _lastScanManual;
            keepOrig = !manual;
          } else if (!_scannerFailed) {
            return null;
          }
        }
        if (raw == null) {
          if (!mounted || !await ensureCamera(context) || !mounted) return null;
          String? shot;
          await Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => A2RCameraScreen(
                title: 'باتش تاني',
                single: true,
                onShot: (p) async {
                  if (!await confirmImageNotDuplicate(context, p,
                      parts.isNotEmpty ? parts : [?img],
                      where: 'الباتشات اللي في الصورة')) {
                    return null;
                  }
                  shot = await _persistPart(p);
                  return shot == null ? null : const A2RCamState(close: true);
                },
              ),
            ),
          );
          if (shot == null || !mounted) return null;
          _lastScanManual = true;
          final out = await _editPart(shot!, tab: 2, fromCam: true);
          if (out == kRetake) {
            await Store.del(shot!);
            continue;
          }
          return out;
        }
      } else {
        XFile? x;
        await markPickTarget('batchadd');
        try {
          x = await ImagePicker().pickImage(source: ImageSource.gallery);
        } catch (e, st) {
          AppLog.e('batch.addGallery', e, st);
          if (mounted) snack(context, 'تعذر فتح المعرض');
          return null;
        } finally {
          await clearPickTarget();
        }
        if (x == null || !mounted) return null;
        raw = x.path;
      }
      if (!mounted) return null;
      if (!await confirmImageNotDuplicate(
          context, raw, parts.isNotEmpty ? parts : [?img],
          where: 'الباتشات اللي في الصورة')) {
        return null;
      }
      final saved = await _persistPart(raw, keepOriginal: keepOrig);
      if (saved == null || !mounted) return null;
      _lastScanManual = manual;
      final out = await _editPart(saved, tab: camera && !manual ? 2 : (camera ? 0 : 2), fromCam: camera);
      if (out == kRetake) {
        await Store.del(saved);
        continue;
      }
      return out;
    }
    return null;
  }

  /// «ضيف باتش»: الباتش التاني بيعدي على القص والفلتر وبعدين بيظهر جنب الأول في نفس الصورة.
  Future<void> _addBatch(bool camera) async {
    if (img == null) {
      await _retake(camera ? _capture : _gallery); // لسه مفيش باتش: نفس التصوير العادي
      return;
    }
    final np = await _newPart(camera);
    if (np == null || !mounted) return;
    await _addPartPath(np);
  }

  Future<void> _addPartPath(String np) async {
    final base = parts.length >= 2 ? List.of(parts) : <String>[img!];
    final ok = await _applyParts([...base, np]);
    if (ok && mounted) {
      unawaited(qualityWarning(np).then((w) {
        if (w != null && mounted) snack(context, 'الباتش ${parts.length}: $w');
      }));
    } else if (!ok) {
      await Store.archivePath(np); // الصورة متضيعش
    }
  }

  /// باتش واحد: «صوّر تاني» بيبدّل الصورة زي زرار الكاميرا/المعرض القديم بالظبط.
  Future<void> _replaceSingle() async {
    final src = await _askSource('صوّر الباتش تاني');
    if (src == null || !mounted) return;
    await _retake(src ? _capture : _gallery);
  }

  Future<bool?> _askSource(String title) => showModalBottomSheet<bool>(
        context: context,
        showDragHandle: true,
        builder: (c) => Directionality(
          textDirection: TextDirection.rtl,
          child: SafeArea(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
              ListTile(
                  leading: const Icon(Icons.photo_camera_rounded),
                  title: const Text('الكاميرا'),
                  onTap: () => Navigator.pop(c, true)),
              ListTile(
                  leading: const Icon(Icons.photo_library_rounded),
                  title: const Text('المعرض'),
                  onTap: () => Navigator.pop(c, false)),
            ]),
          ),
        ),
      );

  String _partNo(int i) {
    final r = i < _partOcr.length ? _partOcr[i] : null;
    return r == null || r.batchNos.isEmpty ? '' : r.batchNos.join(' + ');
  }

  /// قايمة الباتش: صوّر تاني / بدّل من المعرض / تعديل / حرّك / شيل.
  Future<void> _partMenu(int i) async {
    final n = parts.length;
    final no = _partNo(i);
    final act = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (c) => Directionality(
        textDirection: TextDirection.rtl,
        child: SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('باتش ${i + 1}${no.isEmpty ? '' : ' • $no'}', style: const TextStyle(fontWeight: FontWeight.bold)),
            ListTile(leading: const Icon(Icons.photo_camera_rounded), title: const Text('صوّر تاني'), onTap: () => Navigator.pop(c, 'cam')),
            ListTile(leading: const Icon(Icons.photo_library_rounded), title: const Text('بدّل من المعرض'), onTap: () => Navigator.pop(c, 'gal')),
            ListTile(leading: const Icon(Icons.crop_rounded), title: const Text('تعديل (قص وفلتر)'), onTap: () => Navigator.pop(c, 'edit')),
            if (i > 0)
              ListTile(leading: const Icon(Icons.arrow_back_rounded), title: const Text('حرّكه قبل اللي قبله'), onTap: () => Navigator.pop(c, 'prev')),
            if (i < n - 1)
              ListTile(leading: const Icon(Icons.arrow_forward_rounded), title: const Text('حرّكه بعد اللي بعده'), onTap: () => Navigator.pop(c, 'next')),
            ListTile(
                leading: const Icon(Icons.close_rounded, color: Colors.redAccent),
                title: const Text('شيل الباتش ده', style: TextStyle(color: Colors.redAccent)),
                onTap: () => Navigator.pop(c, 'del')),
          ]),
        ),
      ),
    );
    if (act == null || !mounted || i >= parts.length) return;
    final cur = List.of(parts);
    switch (act) {
      case 'cam':
      case 'gal':
        final np = await _newPart(act == 'cam');
        if (np == null || !mounted) return;
        final old = cur[i];
        cur[i] = np;
        if (await _applyParts(cur)) {
          await Store.archivePath(old); // القديمة للأرشيف (المسح يدوي بس)
        } else {
          await Store.archivePath(np);
        }
      case 'edit':
        final old = cur[i];
        final out = await _editPart(old, tab: 0, isNew: false);
        if (out == null || out == kRetake || out == old || !mounted) return;
        cur[i] = out;
        if (await _applyParts(cur)) {
          await Store.del(old); // نفس اللي بيحصل في تعديل صورة الباتش العادية
        }
      case 'prev':
      case 'next':
        final j = act == 'prev' ? i - 1 : i + 1;
        final t = cur[i];
        cur[i] = cur[j];
        cur[j] = t;
        await _applyParts(cur, manualOrder: true);
      case 'del':
        final go = await askYesNo(context, 'شيل الباتش؟',
            'باتش ${i + 1}${no.isEmpty ? '' : ' (رقم $no)'} هيتشال من الصورة (صورته بتروح الأرشيف).',
            yes: 'شيله', no: 'لا');
        if (!go || !mounted) return;
        final old = cur.removeAt(i);
        if (await _applyParts(cur)) await Store.archivePath(old);
    }
  }

  /// شريط الباتشات تحت الصورة: بيظهر بس لما يبقى في أكتر من باتش.
  Widget _partsStrip() {
    final cs = Theme.of(context).colorScheme;
    Widget card(int i) {
      final r = i < _partOcr.length ? _partOcr[i] : null;
      final read = _partOcr.length == parts.length;
      final no = _partNo(i);
      final ok = r != null && r.count != null && r.total != null && r.missing == 0;
      return Padding(
        padding: const EdgeInsets.only(left: 8),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: busy ? null : () => _partMenu(i),
          child: Container(
            width: 118,
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              border: Border.all(color: cs.primary.withAlpha(170), width: 1.4),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: Image.file(File(parts[i]),
                    height: 46, width: 40, fit: BoxFit.cover, alignment: Alignment.topCenter, cacheWidth: 120,
                    errorBuilder: (_, _, _) => const SizedBox(height: 46, width: 40)),
              ),
              const SizedBox(height: 2),
              Text('باتش ${i + 1}${no.isEmpty ? '' : ' • $no'}',
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
              Text(
                  !read
                      ? 'بيقرا...'
                      : ok
                          ? '${r.count} • ${r.total} ✓'
                          : 'مش واضح',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: !read ? Colors.grey : (ok ? Colors.green : Colors.orange))),
            ]),
          ),
        ),
      );
    }

    return SizedBox(
      height: 92,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(4, 2, 12, 6),
        children: [
          for (var i = 0; i < parts.length; i++) card(i),
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: busy
                ? null
                : () async {
                    final src = await _askSource('ضيف باتش تاني');
                    if (src != null && mounted) await _addBatch(src);
                  },
            child: Container(
              width: 92,
              decoration: BoxDecoration(
                border: Border.all(color: cs.primary.withAlpha(150), width: 1.2, style: BorderStyle.solid),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(Icons.add_rounded, color: cs.primary),
                Text('باتش تاني', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: cs.primary)),
              ]),
            ),
          ),
        ],
      ),
    );
  }

  Timer? _saveT;

  void _set(TagPos p) {
    setState(() => pos = p);
    _saveT?.cancel();
    final path = img, a = aspect;
    if (path == null || a == null) return;
    _saveT = Timer(const Duration(milliseconds: 400), () {
      Store.saveBatchPos(path, p, a).catchError((Object e, StackTrace st) {
        AppLog.e('saveBatchPos', e, st);
      });
    });
  }

  Future<void> _flushPos() async {
    final t = _saveT;
    if (t != null && t.isActive) {
      t.cancel();
      final path = img, p = pos, a = aspect;
      if (path != null && p != null && a != null) await Store.saveBatchPos(path, p, a);
    }
  }

  @override
  void dispose() {
    _extTimer?.cancel();
    _undo.dispose();
    final t = _saveT;
    if (t != null && t.isActive) {
      t.cancel();
      final path = img, p = pos, a = aspect;
      if (path != null && p != null && a != null) Store.saveBatchPos(path, p, a);
    }
    _viewTc.dispose();
    _sysReady.dispose();
    super.dispose();
  }

  /// معرض: يختار صورة، وبعدين شاشة القص (تعديل) تفتح لوحدها.
  Future<void> _gallery() async {
    XFile? x;
    await markPickTarget('batch');
    try {
      x = await ImagePicker()
          .pickImage(source: ImageSource.gallery); // الأصل من غير تصغير
    } catch (e, st) {
      AppLog.e('_gallery', e, st);
      if (mounted) snack(context, 'تعذر فتح المعرض');
      return;
    } finally {
      await clearPickTarget();
    }
    if (x == null || !mounted) return;
    if (!await confirmImageNotDuplicate(
        context, x.path, [?img, ...parts],
        where: 'الباتش الحالي')) {
      if (mounted) snack(context, 'اتلغى الحفظ عشان الصورة مكررة');
      return;
    }
    setState(() => busy = true);
    try {
      final path = await persistImage(
          x.path, 'batch_${DateTime.now().microsecondsSinceEpoch}.jpg',
          filter: ScanFilter.adaptive, applyNow: false,
          profile: ImageQualityProfile.batch);
      await Store.setBatchImg(path, fresh: true, keepSystem: _keepSys);
      await _show(path);
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
    _lastScanManual = true; // صورة معرض من غير قص: القص التلقائي يشتغل
    final beforeEdit = img;
    if (mounted && beforeEdit != null) {
      await _edit(tab: 2);
      if (mounted && img == beforeEdit) {
        await _ensureBatchFiltered(beforeEdit);
        await _show(beforeEdit);
      }
    }
  }

  /// تعديل: قص بزوايا حرة وتدوير وفلاتر للصورة الحالية.
  Future<bool> _edit(
      {int tab = 0,
      bool fromCam = false,
      String? path,
      TagPos? keepPos,
      bool tagPv = false,
      List<String> scopes = const []}) async {
    final cur = path ?? img;
    if (cur == null) return false;
    final pv = tagPv && !noTag && tag != null && (path == null || path == img) ? tag : null;
    final out = await Navigator.push<String>(
      context,
      PageRouteBuilder<String>(
        transitionDuration: const Duration(milliseconds: 110),
        reverseTransitionDuration: const Duration(milliseconds: 100),
        pageBuilder: (_, __, ___) => EditorPage(
            path: cur,
            prefix: 'batch_',
            initialTab: tab,
            canRetake: fromCam,
            tagPreview: pv,
            tagKeep: keepPos,
            cropScopes: scopes),
        transitionsBuilder: (_, a, __, child) => FadeTransition(opacity: a, child: child),
      ),
    );
    if (out == kRetake) return true;
    if (out != null && out.startsWith(kCropScope)) {
      _scopeAsk = int.tryParse(out.substring(kCropScope.length));
      return false;
    }
    if (out == null || !mounted) return false;
    setState(() => busy = true);
    try {
      if (await Store.asIs(cur)) {
        await Store.setAsIs(out, true); // صورة ملف: التعديل ميضيفش الورقة لوحده
      } else if (noTag) {
        await Store.setNoTag(out, true); // الاختيار يفضل بعد التعديل
      }
      await Store.carryTagWas(cur, out);
      if (keepPos != null && await Store.pos(out) == null) await Store.setPosFor(out, keepPos); // الورقة تفضل مكانها
      await Store.setBatchImg(out); // بتمسح القديمة
      await _show(out);
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
    return false;
  }

  Future<void> _send() async {
    setState(() => busy = true);
    try {
      await _flushPos();
      if (!mounted) return;
      final info = await _panelKey.currentState?.submit();
      if (info == null || !mounted) return;
      if (!await preSendCheckBatch(context, widget.session, img!)) return;
      if (!mounted) return;
      final ok = await sendBatchFile(context, widget.session, img!, info: info);
      if (ok) HapticFeedback.mediumImpact();
      if (ok && mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  /// شريط حجم الورقة ظاهر دايماً تحت الصورة على طول (نفس تحكم شيت «الورقة»، والسحب/القرصة على الورقة شغالين).
  Widget _sizeRow() {
    final p = pos!;
    final pct = (p.s * 100).round();
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 4),
      child: Row(children: [
        const Text('الورقة', style: TextStyle(fontSize: 12.5)),
        Transform.scale(
          scale: 0.78,
          child: Switch(value: !noTag, onChanged: busy ? null : (v) => _toggleTag(!v)),
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(trackHeight: 3, overlayShape: const RoundSliderOverlayShape(overlayRadius: 14)),
            child: IgnorePointer(ignoring: noTag || busy, child: Opacity(opacity: noTag ? 0.38 : 1, child: Slider(
              value: p.s.clamp(kTagMinScale, 1.0).toDouble(),
              min: kTagMinScale,
              max: 1.0,
              onChanged: (v) {
                if (noTag || busy) return; // مش بنبدّل onChanged لـ null (التبديل بيكسر semantics السلايدر)، بس بنتجاهل التغيير
                _set(fitTagPos(p.copyWith(s: v), tag!, aspect!));
              },
            ))),
          ),
        ),
        SizedBox(width: 46, child: Text('$pct%', maxLines: 1, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12))),
        IconButton(
          tooltip: 'أسفل الصورة بعرضها كله',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
          icon: const Icon(Icons.restart_alt_rounded, size: 20),
          onPressed: noTag || busy ? null : () => _set(bottomTagPos(tag!, aspect!)),
        ),
      ]),
    );
  }

  /// شيت «الورقة»: إظهار/إخفاء + حجم + رجوع لأسفل الصورة. السحب والتكبير بإصبعين شغالين على الورقة نفسها.
  Future<void> _paperSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: StatefulBuilder(builder: (ctx, setSheet) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('الورقة', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('ورقة البيانات على الصورة دي'),
                  subtitle: const Text('اقفلها لو الصورة مش محتاجة ورقة (الصورة الجاية بتبدأ بالورقة)',
                      style: TextStyle(fontSize: 11)),
                  value: !noTag,
                  onChanged: busy
                      ? null
                      : (v) async {
                          await _toggleTag(!v);
                          setSheet(() {});
                        },
                ),
                const Text('حجم الورقة: من 5% إلى 100% من عرض الصورة', style: TextStyle(fontSize: 12)),
                Row(children: [
                  const Icon(Icons.format_size_rounded),
                  Expanded(
                    child: Slider(
                      value: pos!.s.clamp(kTagMinScale, 1.0).toDouble(),
                      min: kTagMinScale,
                      max: 1.0,
                      onChanged: noTag
                          ? null
                          : (v) {
                              _set(fitTagPos(pos!.copyWith(s: v), tag!, aspect!));
                              setSheet(() {});
                            },
                    ),
                  ),
                  IconButton(
                    tooltip: 'أسفل الصورة بعرضها كله',
                    icon: const Icon(Icons.restart_alt_rounded),
                    onPressed: noTag
                        ? null
                        : () {
                            _set(bottomTagPos(tag!, aspect!));
                            setSheet(() {});
                          },
                  ),
                ]),
                const Text(
                    'حرّك الورقة لمكان فاضي من الصورة وماتغطيش أي بيانات (خصوصًا العدد والإجمالي). '
                    'تقدر تسحب الورقة نفسها وتكبّرها وتصغّرها بإصبعين.',
                    style: TextStyle(fontSize: 11.5, color: Colors.orange)),
              ]),
            ),
          );
        }),
      ),
    );
  }

  /// الصف اللي فوق «إرسال»: «ضيف باتش» (مليان، مختلف) + «السيستم ▾» + «اظبط الصورة».
  Widget _actionsRow(bool sysOk) {
    Widget lbl(IconData i, String t) => Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(i, size: 22),
          const SizedBox(height: 2),
          FittedBox(fit: BoxFit.scaleDown, child: Text(t, maxLines: 1, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold))),
        ]);
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(14));
    const pad = EdgeInsets.symmetric(horizontal: 4, vertical: 6);
    return SizedBox(
      height: 62,
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(
            child: FilledButton(
          style: FilledButton.styleFrom(padding: pad, shape: shape),
          onPressed: busy ? null : _addBatchAsk,
          child: lbl(Icons.add_circle_rounded, 'ضيف باتش'),
        )),
        const SizedBox(width: 8),
        Expanded(
            child: OutlinedButton(
          style: OutlinedButton.styleFrom(padding: pad, shape: shape, side: BorderSide(color: Theme.of(context).colorScheme.primary, width: 1.4)),
          onPressed: busy ? null : _systemSheet,
          child: lbl(sysOk ? Icons.check_circle_rounded : Icons.photo_camera_rounded, sysOk ? 'السيستم ✓ ▾' : 'السيستم ▾'),
        )),
        const SizedBox(width: 8),
        Expanded(
            child: OutlinedButton(
          style: OutlinedButton.styleFrom(padding: pad, shape: shape, side: BorderSide(color: Theme.of(context).colorScheme.primary, width: 1.4)),
          onPressed: busy ? null : _adjustWhole,
          child: lbl(Icons.tune_rounded, 'اظبط الصورة'),
        )),
      ]),
    );
  }

  /// «ضيف باتش»: الكاميرا ولا المعرض، وبعدها نفس خطوات القص والفلتر.
  Future<void> _addBatchAsk() async {
    final src = await _askSource('ضيف باتش');
    if (src == null || !mounted) return;
    await _addBatch(src);
  }

  /// «السيستم»: زرار واحد فيه صوّر / معرض / معاينة (نفس شغل الأزرار القديمة بالظبط).
  Future<void> _systemSheet() async {
    final panel = _panelKey.currentState;
    if (panel == null) return;
    final has = panel.sysImg != null;
    final act = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (c) => Directionality(
        textDirection: TextDirection.rtl,
        child: SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('السيستم', style: TextStyle(fontWeight: FontWeight.bold)),
            ListTile(
                leading: const Icon(Icons.add_a_photo_rounded),
                title: Text(has ? 'صوّر السيستم تاني' : 'صوّر السيستم'),
                onTap: () => Navigator.pop(c, 'cam')),
            ListTile(
                leading: const Icon(Icons.photo_library_rounded),
                title: const Text('من المعرض'),
                onTap: () => Navigator.pop(c, 'gal')),
            ListTile(
                enabled: has,
                leading: const Icon(Icons.visibility_rounded),
                title: Text(has ? '✓ معاينة صورة السيستم' : 'معاينة صورة السيستم'),
                subtitle: has ? null : const Text('لسه مفيش صورة سيستم', style: TextStyle(fontSize: 11.5)),
                onTap: has ? () => Navigator.pop(c, 'view') : null),
          ]),
        ),
      ),
    );
    if (act == null || !mounted) return;
    final p = _panelKey.currentState;
    if (p == null) return;
    switch (act) {
      case 'cam':
        await p._pickSystem(ImageSource.camera);
      case 'gal':
        await p._pickSystem(ImageSource.gallery);
      case 'view':
        p._previewSystem();
    }
  }

  /// «اظبط الصورة»: شاشة التعديل (قص الأطراف، لف، فلتر، إضاءة/تباين/حدة، رجوع للأصل) على الصورة كلها.
  /// باتش واحد = نفس «تعديل». أكتر من باتش = على الصورة المجمّعة كلها مرة واحدة (فلتر واحد لكل الباتشات).
  Future<void> _adjustWhole() async {
    if (img == null) return;
    if (parts.length < 2) {
      await _edit(tab: 0, tagPv: true);
      return;
    }
    // «الكل» = الصورة المجمّعة كلها، «باتش N» = صورة الباتش ده لوحده (والصورة بتتعمل من جديد).
    var scope = 0;
    while (mounted && parts.length >= 2) {
      _scopeAsk = null;
      if (scope == 0) {
        await _adjustMerged();
      } else {
        await _adjustPart(scope - 1);
      }
      final next = _scopeAsk;
      _scopeAsk = null;
      if (next == null || next == scope || next < 0 || next > parts.length) return;
      scope = next;
    }
  }

  int? _scopeAsk; // شاشة التعديل طلبت تروح لـ «الكل» (0) أو «باتش N» (N)

  List<String> get _scopeLabels =>
      parts.length < 2 ? const [] : ['الكل', for (var i = 0; i < parts.length; i++) 'باتش ${i + 1}'];

  Future<void> _adjustMerged() async {
    final cur = img;
    if (cur == null) return;
    // الصورة المجمّعة متركّبة من صور متفلترة خلاص: بتبدأ من «أصلي» (من غير فلتر تلقائي فوق الفلتر)
    // ومن غير تحديد تلقائي للورقة (علشان القص مايمسكش باتش واحد بس).
    if (await Store.editOf(cur) == null) await Store.setEdit(cur, const EditParams());
    _lastScanManual = false;
    final keepPos = pos;
    if (!mounted) return;
    await _edit(tab: 0, keepPos: keepPos, tagPv: true, scopes: _scopeLabels);
    if (img != null && img != cur) {
      (await SharedPreferences.getInstance()).setString('batchWholeEdit', img!);
    }
  }

  /// قص/تعديل باتش واحد من «اظبط الصورة» (زي «تعديل» في قايمة الباتش): الباقي زي ما هو والصورة بتتعمل من جديد.
  Future<void> _adjustPart(int i) async {
    if (i < 0 || i >= parts.length) return;
    final old = parts[i];
    final out = await Navigator.push<String>(
      context,
      PageRouteBuilder<String>(
        transitionDuration: const Duration(milliseconds: 110),
        reverseTransitionDuration: const Duration(milliseconds: 100),
        pageBuilder: (_, _, _) => EditorPage(
            path: old, prefix: 'batch_', initialTab: 0, cropScopes: _scopeLabels, cropScope: i + 1),
        transitionsBuilder: (_, a, _, child) => FadeTransition(opacity: a, child: child),
      ),
    );
    if (out == null || out == kRetake || out == old || !mounted) return;
    if (out.startsWith(kCropScope)) {
      _scopeAsk = int.tryParse(out.substring(kCropScope.length));
      return;
    }
    final cur = List.of(parts);
    if (i >= cur.length || cur[i] != old) return;
    cur[i] = out;
    if (await _applyParts(cur)) {
      await Store.del(old); // نفس «تعديل» في قايمة الباتش
    }
  }

  Widget _pill(IconData i, String t, VoidCallback? f) => OutlinedButton.icon(
        onPressed: f,
        icon: Icon(i, size: 16),
        label: Text(t, style: const TextStyle(fontSize: 12)),
        style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 10), visualDensity: VisualDensity.compact),
      );

  @override
  Widget build(BuildContext context) {
    final ready = img != null && tag != null && pos != null && aspect != null && _binit != null;
    return PopScope(
      canPop: !_extDirty || _extLeaving,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _extDirty && !_extLeaving) unawaited(_extAskExit());
      },
      child: Scaffold(
      appBar: AppBar(title: const Text('الباتش'), toolbarHeight: 52, actions: [
        // «ضيف باتش» اتنقل للصف اللي تحت (جنب «السيستم» و«اظبط الصورة»)
        if (img != null)
          IconButton(
              tooltip: 'استخراج النص',
              icon: const Icon(Icons.text_snippet_outlined),
              onPressed: busy ? null : () => showOcrTextSheet(context, img!, title: 'نص الباتش')),
      ]),
      // الزر في bottomNavigationBar عشان رسائل الخطأ (snackbar) تظهر فوقه مش عليه
      bottomNavigationBar: !ready
          ? null
          : SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: ValueListenableBuilder<bool>(
              valueListenable: _sysReady,
              builder: (_, sysOk, __) => Column(mainAxisSize: MainAxisSize.min, children: [
                _extBar(),
                if (_extDirty) const SizedBox(height: 8),
                _actionsRow(sysOk),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  height: 50,
                  child: FilledButton.icon(
                    onPressed: busy || !sysOk ? null : _send,
                    icon: busy
                        ? const SizedBox(
                            width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.send_rounded),
                    label: const Text('إرسال'),
                  ),
                ),
              ]),
            ),
          ),
        ),
      body: !ready
          ? const Center(child: CircularProgressIndicator())
          : LayoutBuilder(builder: (ctx, cons) {
              // الصورة ثابتة فوق (سحب الورقة مش بيتحوّل لتمرير)، والتمرير للي تحتها بس. الزر ثابت تحت.
              // الصورة بتاخد اللي فاضل بعد ما اللوحة اللي تحتها (الخانات والتحذيرات والتحكم) تاخد مساحتها؛
              // اللوحة بتسكرول بس لو الصورة وصلت لأقل ارتفاع (110). تكبير العرض والتصدير مش متأثرين.
              const toolbarH = 46.0, minImg = 110.0, sizeRowH = 44.0;
              final total = cons.maxHeight;
              final imgCap = (total * 0.48).clamp(110.0, 420.0).toDouble();
              final panelMax = math.max(96.0, total - toolbarH - minImg - sizeRowH);
              return Column(children: [
                SizedBox(
                  height: toolbarH,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    children: [
                      _pill(Icons.undo_rounded, 'تراجع',
                          (busy || _undo.working || !_undo.canUndo) ? null : () => unawaited(_undo.undo())),
                      const SizedBox(width: 6),
                      _pill(Icons.redo_rounded, 'إعادة',
                          (busy || _undo.working || !_undo.canRedo) ? null : () => unawaited(_undo.redo())),
                      const SizedBox(width: 6),
                      if (parts.length < 2) ...[
                        _pill(Icons.crop_rounded, 'تعديل', busy ? null : () => _edit(tagPv: true)),
                        const SizedBox(width: 6),
                        _pill(Icons.camera_alt_rounded, 'صوّر تاني', busy ? null : _replaceSingle),
                        const SizedBox(width: 6),
                      ],
                      ListenableBuilder(
                        listenable: _viewTc,
                        builder: (_, __) {
                          final z = _viewTc.value.getMaxScaleOnAxis();
                          return _pill(Icons.zoom_in_rounded, 'عرض ×${z.toStringAsFixed(1)}  ↺',
                              z > 1.01 ? () => _viewTc.value = Matrix4.identity() : null);
                        },
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: LayoutBuilder(builder: (_, ic) => Align(
                    alignment: Alignment.topCenter,
                    child: SizedBox(
                  height: math.min(ic.maxHeight, imgCap),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
                    child: ClipRect(
                      child: InteractiveViewer(
                        transformationController: _viewTc,
                        minScale: 1,
                        maxScale: 6,
                        child: AnimatedBuilder(
                          animation: _viewTc,
                          builder: (_, __) => TaggedImage(
                              path: img!,
                              tag: tag!,
                              pos: pos!,
                              aspect: aspect,
                              showTag: !noTag,
                              zoom: _viewTc.value.getMaxScaleOnAxis(),
                              onChanged: noTag ? null : _set),
                        ),
                      ),
                    ),
                  ),
                )),
                )),
                // شريط «الورقة» (إظهار + الحجم + رجوع) تحت الصورة على طول
                SizedBox(height: sizeRowH, child: _sizeRow()),
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: panelMax),
                  child: SingleChildScrollView(
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    child: Column(children: [
                      if (parts.length >= 2) _partsStrip(),
                      KeyedSubtree(
                        key: ValueKey(img),
                        child: _BatchInfoPanel(
                            key: _panelKey,
                            init: _binit!,
                            img: img!,
                            session: widget.session,
                            sysReady: _sysReady,
                            parts: parts.length >= 2 ? List.of(parts) : const [],
                            onPartsRead: _onPartsRead),
                      ),
                      const SizedBox(height: 6),
                    ]),
                  ),
                ),
              ]);
            }),
      ),
    );
  }
}

// =====================================================================
//  شاشة التعديل: قص بزوايا حرة + تدوير + فلاتر (للباتش والإيصالات)
// =====================================================================

/// إعدادات التعديل المحفوظة لكل صورة (عشان إعادة التعديل تبدأ من الأصل).
/// «فلتر منطقة»: مستطيل واحد بإعداداته (تباين/إضاءة/حدة) بيطبق جواه بس بحواف ناعمة.
/// الإحداثيات نسب 0..1 من الصورة بعد التدوير (نفس فضاء quad)، فبيفضل مكانه بعد القص/المنظور.
class LocalAdjust {
  double l, t, r, b;
  double contrast; // -0.5 .. 1 (زي العام)
  double brightness; // -1 .. 1
  double sharp; // 0 .. 1
  LocalAdjust(this.l, this.t, this.r, this.b,
      {this.contrast = 0.35, this.brightness = 0.12, this.sharp = 0.5});
  LocalAdjust copy() =>
      LocalAdjust(l, t, r, b, contrast: contrast, brightness: brightness, sharp: sharp);
  List<double> encode() => [l, t, r, b, contrast, brightness, sharp];
  static LocalAdjust? decode(Object? v) {
    if (v is! List || v.length != 7) return null;
    final d = [for (final e in v) (e as num).toDouble()];
    if (d.any((x) => !x.isFinite)) return null;
    final l = d[0].clamp(0.0, 0.98).toDouble(), t = d[1].clamp(0.0, 0.98).toDouble();
    final r = d[2].clamp(l + 0.02, 1.0).toDouble(), b = d[3].clamp(t + 0.02, 1.0).toDouble();
    return LocalAdjust(l, t, r, b,
        contrast: d[4].clamp(-0.5, 1.0).toDouble(),
        brightness: d[5].clamp(-1.0, 1.0).toDouble(),
        sharp: d[6].clamp(0.0, 1.0).toDouble());
  }

  /// لف المستطيل مع لف الصورة ٩٠° (cw=true مع عقارب الساعة).
  LocalAdjust turned(bool cw) => cw
      ? LocalAdjust(1 - b, l, 1 - t, r,
          contrast: contrast, brightness: brightness, sharp: sharp)
      : LocalAdjust(t, 1 - r, b, 1 - l,
          contrast: contrast, brightness: brightness, sharp: sharp);
}


/// خط كتابة/توقيع بالقلم على الصفحة: نقاط كنسب 0..1 من الصورة بعد
/// التدوير (نفس فضاء quad و«فلتر منطقة»)، فبيفضل فوق نفس الكلام بعد
/// القص والمنظور واللف. السمك نسبة من أطول ضلع فمبيتغيّرش مع اللف.
/// الكتابة بتترسم على الناتج وقت الحفظ بس، والأصل (_base) مبيتلمسش،
/// فتقدر تمسحها أو تتراجع عنها في أي وقت زي أي تعديل.
class InkStroke {
  final int color;
  final double width;
  final List<Offset> points;
  const InkStroke(this.color, this.width, this.points);

  InkStroke copy() => InkStroke(color, width, List.of(points));

  /// لف الخط مع لف الصورة ٩٠° (cw=true مع عقارب الساعة).
  InkStroke turned(bool cw) => InkStroke(color, width, [
        for (final pt in points)
          cw ? Offset(1 - pt.dy, pt.dx) : Offset(pt.dy, 1 - pt.dx)
      ]);

  List<Object> encode() => [
        color,
        width,
        for (final pt in points) ...[pt.dx, pt.dy]
      ];

  static InkStroke? decode(Object? v) {
    if (v is! List || v.length < 4 || v.length.isOdd) return null;
    try {
      final color = (v[0] as num).toInt();
      final width = (v[1] as num).toDouble();
      if (!width.isFinite) return null;
      final pts = <Offset>[];
      for (var i = 2; i + 1 < v.length && pts.length < 2000; i += 2) {
        final x = (v[i] as num).toDouble(), y = (v[i + 1] as num).toDouble();
        if (!x.isFinite || !y.isFinite) return null;
        pts.add(Offset(
            x.clamp(0.0, 1.0).toDouble(), y.clamp(0.0, 1.0).toDouble()));
      }
      if (pts.isEmpty) return null;
      return InkStroke(color, width.clamp(0.001, 0.05).toDouble(), pts);
    } catch (_) {
      return null;
    }
  }
}

/// نقطة كتابة (نسب من الصورة بعد التدوير) -> مكانها كنسب من الصورة
/// الناتجة بعد القص/المنظور والتدوير الدقيق: عكس حساب _warpJob بالظبط
/// (لف عكسي حوالين النص + عكس الـ homography بتاع رباعي القص).
Offset inkMapToOutput(
    Offset pt, List<Offset> quad, double theta, double rw, double rh) {
  var x = pt.dx * rw, y = pt.dy * rh;
  final cx = rw / 2, cy = rh / 2;
  final cs = math.cos(theta), sn = math.sin(theta);
  final dx = x - cx, dy = y - cy;
  x = cx + cs * dx - sn * dy;
  y = cy + sn * dx + cs * dy;
  final h = _homography([for (final q in quad) Offset(q.dx * rw, q.dy * rh)]);
  final a = h[0] - h[6] * x, b = h[1] - h[7] * x, r1 = x - h[2];
  final c = h[3] - h[6] * y, d = h[4] - h[7] * y, r2 = y - h[5];
  final det = a * d - b * c;
  if (det.abs() < 1e-9) return pt;
  return Offset((r1 * d - b * r2) / det, (a * r2 - r1 * c) / det);
}

class EditParams {
  final List<Offset>? quad; // TL,TR,BR,BL كنسب من الصورة بعد التدوير
  final List<LocalAdjust> areas; // مناطق «فلتر منطقة» (فاضية = مفيش)
  final int turns; // لفّات 90 درجة مع عقارب الساعة
  final double angle; // تدوير دقيق بالدرجات
  final ScanFilter filter;
  final double contrast; // -0.5 .. 1
  final double brightness; // -1 .. 1
  final double sharp; // حدة 0 .. 1
  final List<double>? levels; // مستويات التحسين التلقائي
  final List<InkStroke> ink; // كتابة/توقيع بالقلم (فاضية = مفيش)
  const EditParams({
    this.quad,
    this.areas = const [],
    this.turns = 0,
    this.angle = 0,
    this.filter = ScanFilter.original,
    this.contrast = 0,
    this.brightness = 0,
    this.sharp = 0,
    this.levels,
    this.ink = const [],
  });

  String encode() => jsonEncode({
        if (quad != null)
          'q': [
            for (final p in quad!) ...[p.dx, p.dy]
          ],
        't': turns,
        'a': angle,
        'f': filter.index,
        'c': contrast,
        'b': brightness,
        if (sharp > 0) 's': sharp,
        if (levels != null) 'lv': levels,
        if (areas.isNotEmpty) 'la': [for (final a in areas) a.encode()],
        if (ink.isNotEmpty) 'ink': [for (final st in ink) st.encode()],
      });

  static EditParams? decode(String? s) {
    if (s == null) return null;
    try {
      final m = jsonDecode(s) as Map<String, dynamic>;
      List<Offset>? q;
      final raw = m['q'];
      if (raw is List && raw.length == 8) {
        final d = raw.map((e) => (e as num).toDouble()).toList();
        q = [for (var i = 0; i < 8; i += 2) Offset(d[i], d[i + 1])];
      }
      final fi = ((m['f'] as num?) ?? 0).toInt().clamp(0, ScanFilter.values.length - 1).toInt();
      return EditParams(
        quad: q,
        turns: ((m['t'] as num?) ?? 0).toInt() % 4,
        angle: ((m['a'] as num?) ?? 0).toDouble(),
        filter: ScanFilter.values[fi],
        contrast: ((m['c'] as num?) ?? 0).toDouble(),
        brightness: ((m['b'] as num?) ?? 0).toDouble(),
        sharp: ((m['s'] as num?) ?? 0).toDouble().clamp(0.0, 1.0).toDouble(),
        levels: (m['lv'] is List && (m['lv'] as List).length == 4)
            ? [for (final e in (m['lv'] as List)) (e as num).toDouble()]
            : null,
        areas: (m['la'] is List)
            ? [
                for (final e in (m['la'] as List).take(8))
                  if (LocalAdjust.decode(e) != null) LocalAdjust.decode(e)!
              ]
            : const [],
        ink: (m['ink'] is List)
            ? [
                for (final e in (m['ink'] as List).take(200))
                  if (InkStroke.decode(e) != null) InkStroke.decode(e)!
              ]
            : const [],
      );
    } catch (e, st) {
      AppLog.e('EditParams.decode', e, st);
      return null;
    }
  }
}

/// الرباعي لازم يكون محدّب وبنفس ترتيب TL,TR,BR,BL (من غير تقاطع أو قلب).
bool _quadConvex(List<Offset> q) {
  for (var i = 0; i < 4; i++) {
    final a = q[i], b = q[(i + 1) % 4], c = q[(i + 2) % 4];
    final cr = (b.dx - a.dx) * (c.dy - b.dy) - (b.dy - a.dy) * (c.dx - b.dx);
    if (cr <= 1e-6) return false;
  }
  return true;
}

List<Offset> _turnCw(List<Offset> q) {
  Offset m(Offset p) => Offset(1 - p.dy, p.dx);
  return [m(q[3]), m(q[0]), m(q[1]), m(q[2])];
}

List<Offset> _turnCcw(List<Offset> q) {
  Offset m(Offset p) => Offset(p.dy, 1 - p.dx);
  return [m(q[1]), m(q[2]), m(q[3]), m(q[0])];
}

/// تحويل المربع (0..1) إلى الرباعي (Homography) بدقة المنظور.
/// الناتج: [a, b, c, d, e, f, g, h] حيث x=(a*u+b*v+c)/(g*u+h*v+1).
List<double> _homography(List<Offset> p) {
  final x0 = p[0].dx, y0 = p[0].dy, x1 = p[1].dx, y1 = p[1].dy;
  final x2 = p[2].dx, y2 = p[2].dy, x3 = p[3].dx, y3 = p[3].dy;
  final dx1 = x1 - x2, dx2 = x3 - x2, dy1 = y1 - y2, dy2 = y3 - y2;
  final sx = x0 - x1 + x2 - x3, sy = y0 - y1 + y2 - y3;
  var g = 0.0, h = 0.0;
  if (sx.abs() > 1e-9 || sy.abs() > 1e-9) {
    final den = dx1 * dy2 - dx2 * dy1;
    g = (sx * dy2 - dx2 * sy) / den;
    h = (dx1 * sy - sx * dy1) / den;
  }
  return [x1 - x0 + g * x1, x3 - x0 + h * x3, x0, y1 - y0 + g * y1, y3 - y0 + h * y3, y0, g, h];
}

/// تدوير صورة 90 درجة (turns مرة مع عقارب الساعة). لو turns=0 بترجّع نفس الصورة.
Future<ui.Image> _rotateUi(ui.Image src, int turns) async {
  final t = turns % 4;
  if (t == 0) return src;
  final w = src.width, h = src.height;
  final bd = await src.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (bd == null) throw Exception('تعذر قراءة الصورة');
  final rgba = await compute(_rotateJob, <String, dynamic>{'src': _bytesOf(bd), 'w': w, 'h': h, 't': t});
  src.dispose();
  return _imageFromRgba(rgba, t.isOdd ? h : w, t.isOdd ? w : h);
}

/// الصورة بعد التدوير بدقة محدودة (kMaxSide) عشان الذاكرة.
Future<ui.Image> _rotatedImage(String path, int turns,
    {ImageQualityProfile? profile, int? maxDecodeSide}) async {
  final mode = await Store.perfMode();
  final maxSide = maxDecodeSide ?? getMaxSide(mode, profile: profile);
  final bytes = _takeHotBytes(path) ?? await File(path).readAsBytes();
  final sz = await imageSize(bytes);
  // Bound the decode by the longer side, including portrait sources.
  final longest = math.max(sz.w, sz.h);
  final decodeWidth = profile == null && maxDecodeSide == null
      ? (sz.w > maxSide ? maxSide : null)
      : (longest > maxSide ? math.max(1, (sz.w * maxSide / longest).round()) : null);
  final src = await decodeImage(bytes, maxWidth: decodeWidth);
  return _rotateUi(src, turns);
}

/// بيشتغل في Isolate: تحويل المنظور + التدوير الدقيق + الألوان، بيرجّع RGBA.
Uint8List _warpJob(Map<String, dynamic> a) {
  final src = a['src'] as Uint8List;
  final sw = a['sw'] as int, sh = a['sh'] as int;
  final ow = a['ow'] as int, oh = a['oh'] as int;
  final theta = a['theta'] as double;
  final hm = (a['h'] as List).cast<double>();
  final m = (a['m'] as List).cast<double>();
  final out = Uint8List(ow * oh * 4);
  final cx = sw / 2, cy = sh / 2;
  final cs = math.cos(theta), sn = math.sin(theta);
  final ha = hm[0], hb = hm[1], hc = hm[2], hd = hm[3], he = hm[4], hf = hm[5], hg = hm[6], hh = hm[7];
  double clamp255(double v) => v < 0 ? 0 : (v > 255 ? 255 : v);
  for (var j = 0; j < oh; j++) {
    final v = oh > 1 ? j / (oh - 1) : 0.0;
    for (var i = 0; i < ow; i++) {
      final u = ow > 1 ? i / (ow - 1) : 0.0;
      final den = hg * u + hh * v + 1;
      final X = (ha * u + hb * v + hc) / den;
      final Y = (hd * u + he * v + hf) / den;
      final dx = X - cx, dy = Y - cy;
      var sx = cx + cs * dx + sn * dy;
      var sy = cy - sn * dx + cs * dy;
      var r = 255.0, g = 255.0, b = 255.0;
      if (sx >= -1 && sy >= -1 && sx <= sw && sy <= sh) {
        if (sx < 0) sx = 0;
        if (sy < 0) sy = 0;
        if (sx > sw - 1) sx = sw - 1.0;
        if (sy > sh - 1) sy = sh - 1.0;
        final x0 = sx.floor(), y0 = sy.floor();
        final x1 = x0 + 1 < sw ? x0 + 1 : x0;
        final y1 = y0 + 1 < sh ? y0 + 1 : y0;
        final fx = sx - x0, fy = sy - y0;
        final i00 = (y0 * sw + x0) * 4, i10 = (y0 * sw + x1) * 4;
        final i01 = (y1 * sw + x0) * 4, i11 = (y1 * sw + x1) * 4;
        final w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy);
        final w01 = (1 - fx) * fy, w11 = fx * fy;
        r = src[i00] * w00 + src[i10] * w10 + src[i01] * w01 + src[i11] * w11;
        g = src[i00 + 1] * w00 + src[i10 + 1] * w10 + src[i01 + 1] * w01 + src[i11 + 1] * w11;
        b = src[i00 + 2] * w00 + src[i10 + 2] * w10 + src[i01 + 2] * w01 + src[i11 + 2] * w11;
      }
      final o = (j * ow + i) * 4;
      out[o] = clamp255(m[0] * r + m[1] * g + m[2] * b + m[4]).round();
      out[o + 1] = clamp255(m[5] * r + m[6] * g + m[7] * b + m[9]).round();
      out[o + 2] = clamp255(m[10] * r + m[11] * g + m[12] * b + m[14]).round();
      out[o + 3] = 255;
    }
  }
  return out;
}

/// كشف حدود الورقة: أول حاجة المحرك الأصلي (OpenCV) من حزمة document_scan، أوفلاين ومن غير Play Services،
/// ولو فشل أو رجّع null بنرجع للكشف البسيط تحت. بيرجّع TL,TR,BR,BL كنسب، أو null.
Future<List<Offset>?> detectDocQuad(String path) async {
  final swDet = Stopwatch()..start();
  try {
    final q = await _detectDocQuadImpl(path);
    if (q == null) return null;
    return _shapeQuad(q, await imageAspect(path));
  } finally {
    AppLog.i('t detect ${swDet.elapsedMilliseconds}ms');
  }
}

Future<List<Offset>?> _detectDocQuadImpl(String path) async {
  // تم إيقاف المحرك الأصلي (document_scan) لأنه كان بيسبب ClassNotFoundException (JNI) بعد التصوير.
  // بنستخدم الكشف البسيط (Dart) بس.
  return _detectDocQuadSimple(path);
}

double _quadArea(List<Offset> q) {
  var a = 0.0;
  for (var i = 0; i < 4; i++) {
    final p = q[i], n = q[(i + 1) % 4];
    a += p.dx * n.dy - n.dx * p.dy;
  }
  return a.abs() / 2;
}

/// أصغر مستطيل مستقيم (من غير ميلان) بيحتوي الرباعي: ده شكل القص التلقائي.
/// بيرجّع TL,TR,BR,BL كنسب.
List<Offset> _rectOf(List<Offset> q) {
  var l = 1.0, t = 1.0, r = 0.0, b = 0.0;
  for (final p in q) {
    l = math.min(l, p.dx);
    t = math.min(t, p.dy);
    r = math.max(r, p.dx);
    b = math.max(b, p.dy);
  }
  return [Offset(l, t), Offset(r, t), Offset(r, b), Offset(l, b)];
}

/// شكل القص التلقائي: 0 ذكي (الافتراضي)، 1 مستطيل دايماً، 2 منظور (4 أركان) دايماً.
int autoCropMode = 0;

/// بيقرر شكل الإطار التلقائي. aspect = ارتفاع/عرض الصورة.
/// الذكي: لو الأركان الأربعة شكلها مستطيل فعلاً (حتى لو ملفوف) بنحتفظ بيها عشان تتعدّل الورقة،
/// ولو الشكل مائل أو مشوّه (غالباً الكشف غلط أو منظور قوي) بنرجع لمستطيل مستقيم.
List<Offset> _shapeQuad(List<Offset> q, double aspect, [int? mode]) {
  final m = mode ?? autoCropMode;
  if (m == 2) return q;
  if (m == 1) return _rectOf(q);
  // A valid perspective quad is not made more accurate by its bounding box.
  // Only the explicit rectangle preference may expand it to background.
  return q;
}

Future<bool> _nativeDetectorAllowed() async {
  try {
    return !((await SharedPreferences.getInstance()).getBool('det_off') ?? false);
  } catch (_) {
    return true;
  }
}

/// نسخة مصغّرة (حوالي 720px) من الصورة للكشف بس: الإحداثيات نسب فمفيش فرق، والذاكرة أقل بكتير.
Future<File?> _smallCopy(String path) async {
  final b = await FlutterImageCompress.compressWithFile(path,
      minWidth: 720, minHeight: 720, quality: 80, format: CompressFormat.jpeg, keepExif: false);
  if (b == null) return null;
  final d = await getTemporaryDirectory();
  final f = File('${d.path}/det_${DateTime.now().microsecondsSinceEpoch}.jpg');
  await f.writeAsBytes(b, flush: true);
  return f;
}

/// كشف تقريبي بسيط: الورقة أفتح وأقل تشبعاً بالألوان من الخلفية (خشب/مكتب).
Future<List<Offset>?> _detectDocQuadSimple(String path) async {
  try {
    final img = await decodeImage(await File(path).readAsBytes(), maxWidth: 320);
    final w = img.width, h = img.height;
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    if (bd == null || w < 8 || h < 8) return null;
    final px = bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
    final n = w * h;
    final feat = Uint8List(n);
    for (var i = 0; i < n; i++) {
      final int r = px[i * 4], g = px[i * 4 + 1], b = px[i * 4 + 2];
      final int y = (r * 54 + g * 183 + b * 19) >> 8;
      // نغمّق الألوان الدافية بس (الخشب/المكتب)، ومنلمسش الأزرق الفاتح بتاع الورق الحراري
      final int warm = r > b ? (r - b) : 0;
      final int v = y - ((warm * 6) >> 3);
      feat[i] = v < 0 ? 0 : (v > 255 ? 255 : v);
    }
    return await compute(_stillQuadJob, <String, dynamic>{'feat': feat, 'w': w, 'h': h});
  } catch (e, st) {
    AppLog.e('_detectDocQuadSimple', e, st);
    return null;
  }
}

/// الجزء المشترك بين كشف الصورة المصوّرة والكشف الحي من الكاميرا.
/// feat: قيمة 0..255 لكل بكسل (الورقة غالباً أعلى من الخلفية). بيرجّع TL,TR,BR,BL كنسب.
List<Offset>? _stillQuadJob(Map<String, dynamic> a) =>
    _quadFromFeature(a['feat'] as Uint8List, a['w'] as int, a['h'] as int);

/// A crop needs a visible, continuous edge on every side. A frame edge is
/// not evidence of the paper edge. Return no crop rather than guess/cut text.
bool _supportedQuad(Uint16List mag, List<Offset> q, int w, int h) {
  for (var i = 0; i < 4; i++) {
    final a = q[i], b = q[(i + 1) % 4];
    if ((a.dx < 0.018 && b.dx < 0.018) ||
        (a.dx > 0.982 && b.dx > 0.982) ||
        (a.dy < 0.018 && b.dy < 0.018) ||
        (a.dy > 0.982 && b.dy > 0.982)) return false;
    var supported = 0;
    const steps = 28;
    for (var k = 0; k < steps; k++) {
      final t = 0.08 + 0.84 * k / (steps - 1);
      final x = ((a.dx + (b.dx - a.dx) * t) * w).round();
      final y = ((a.dy + (b.dy - a.dy) * t) * h).round();
      var best = 0;
      for (var yy = math.max(1, y - 1); yy <= math.min(h - 2, y + 1); yy++) {
        for (var xx = math.max(1, x - 1); xx <= math.min(w - 2, x + 1); xx++) {
          best = math.max(best, mag[yy * w + xx]);
        }
      }
      if (best >= 48) supported++;
    }
    if (supported < steps * 0.55) return false;
  }
  return true;
}

/// Low-cost focus proxy for automatic capture, not proof of hardware AF lock.
/// Measures sharp edge transitions on the already-sampled luminance feature.
bool _frameHasDetail(Uint8List feat, int w, int h) {
  var edgeCount = 0;
  for (var y = 1; y < h - 1; y++) {
    for (var x = 1; x < w - 1; x++) {
      final i = y * w + x;
      final lap = (4 * feat[i] - feat[i-1] - feat[i+1] - feat[i-w] - feat[i+w]).abs();
      if (lap >= 32) edgeCount++;
    }
  }
  return edgeCount >= w * h * 0.012;
}

/// نسبة البكسلات المحروقة (≥250) جوه الورقة في المعاينة الحية (شبكة صغيرة ~72 بكسل).
/// q: أركان الورقة كنسب. بنصغّر المستطيل 10% عشان حواف الورقة/الخلفية متتحسبش.
double _liveGlareFrac(Uint8List feat, int w, int h, List<Offset> q) {
  var l = 1.0, t = 1.0, r = 0.0, b = 0.0;
  for (final p in q) {
    l = math.min(l, p.dx);
    t = math.min(t, p.dy);
    r = math.max(r, p.dx);
    b = math.max(b, p.dy);
  }
  final iw = (r - l) * 0.1, ih = (b - t) * 0.1;
  final x0 = ((l + iw) * w).floor().clamp(0, w - 1), x1 = ((r - iw) * w).ceil().clamp(1, w);
  final y0 = ((t + ih) * h).floor().clamp(0, h - 1), y1 = ((b - ih) * h).ceil().clamp(1, h);
  var n = 0, sat = 0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      n++;
      if (feat[y * w + x] >= 250) sat++;
    }
  }
  if (n < 20) return 0;
  final f = sat / n;
  return f > 0.6 ? 0 : f; // الورقة كلها بيضا محروقة = تعريض عالي، مش بقعة لمعة
}

List<bool> _dilate4(List<bool> m, int w, int h) {
  final o = List<bool>.filled(w * h, false);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = y * w + x;
      o[i] = m[i] ||
          (x > 0 && m[i - 1]) ||
          (x < w - 1 && m[i + 1]) ||
          (y > 0 && m[i - w]) ||
          (y < h - 1 && m[i + w]);
    }
  }
  return o;
}

/// تآكل: بكسلات حدود الصورة بتتحسب "فاضية" فالتآكل بيبعد عن الحدود كمان.
List<bool> _erode4(List<bool> m, int w, int h) {
  final o = List<bool>.filled(w * h, false);
  for (var y = 1; y < h - 1; y++) {
    for (var x = 1; x < w - 1; x++) {
      final i = y * w + x;
      o[i] = m[i] && m[i - 1] && m[i + 1] && m[i - w] && m[i + w];
    }
  }
  return o;
}

/// الجزء المشترك بين كشف الصورة المصوّرة والكشف الحي من الكاميرا.
/// feat: قيمة 0..255 لكل بكسل (الورقة غالباً أعلى من الخلفية). بيرجّع TL,TR,BR,BL كنسب.
///
/// الفكرة: الورقة الفاتحة على خشب فاتح بتبقى متصلة بالخلفية من خلال فجوات رفيعة (ظل الحافة).
/// فبنقفل ثقوب الكتابة، وبعدين بنأكّل المنطقة بدرجات مختلفة عشان الورقة تنفصل عن الخلفية،
/// وبنختار أحسن مكوّن: مستطيلي الشكل (مليان)، مش ملزوق في الحدود، وقريب من نص الصورة.
/// كشف حدود الورقة الهجين: يدمج كشف Otsu (فرق السطوع واللون) مع كشف الحواف (Sobel Edge-Barrier)
/// عشان يقدر يمسك حدود الورقة البيضا حتى لو محطوطة على مكتب فاتح أو قريب من لونها.
/// حساب قوة الحواف (Sobel 3x3) على الصورة المصغرة مرة واحدة لتقييم كل المرشحين.
Uint16List _sobelMag(Uint8List feat, int w, int h) {
  final mag = Uint16List(w * h);
  for (var y = 1; y < h - 1; y++) {
    final row = y * w;
    for (var x = 1; x < w - 1; x++) {
      final i = row + x;
      final tl = feat[i - w - 1], t = feat[i - w], tr = feat[i - w + 1];
      final l = feat[i - 1], r = feat[i + 1];
      final bl = feat[i + w - 1], b = feat[i + w], br = feat[i + w + 1];
      final gx = -tl + tr - 2 * l + 2 * r - bl + br;
      final gy = -tl - 2 * t - tr + bl + 2 * b + br;
      mag[i] = gx.abs() + gy.abs();
    }
  }
  return mag;
}

/// قياس حدة الحافة الفعلية على طول الأضلاع الأربعة للرباعي (الضلع الوهمي على المكتب يأخذ درجة ضعيفة جداً).
double _edgeScoreQuad(Uint16List mag, List<Offset> pts, int w, int h) {
  var sumSide = 0.0;
  var minSide = 1e9;
  for (var i = 0; i < 4; i++) {
    final p0 = pts[i], p1 = pts[(i + 1) % 4];
    final dist = math.sqrt((p1.dx - p0.dx) * (p1.dx - p0.dx) + (p1.dy - p0.dy) * (p1.dy - p0.dy));
    final steps = math.max(8, dist.round());
    var acc = 0.0;
    var cnt = 0;
    for (var s = 1; s < steps; s++) {
      final t = s / steps;
      final cx = (p0.dx + (p1.dx - p0.dx) * t).round();
      final cy = (p0.dy + (p1.dy - p0.dy) * t).round();
      final x0 = math.max(0, cx - 1), x1 = math.min(w - 1, cx + 1);
      final y0 = math.max(0, cy - 1), y1 = math.min(h - 1, cy + 1);
      var mx = 0;
      for (var y = y0; y <= y1; y++) {
        final r = y * w;
        for (var x = x0; x <= x1; x++) {
          final v = mag[r + x];
          if (v > mx) mx = v;
        }
      }
      acc += mx;
      cnt++;
    }
    final avg = cnt == 0 ? 0.0 : acc / cnt;
    sumSide += avg;
    if (avg < minSide) minSide = avg;
  }
  return 0.5 * (sumSide / 4.0) + 0.5 * minSide;
}

int _otsuOf(List<int> hist, int totalN, int from, int to) {
  if (totalN <= 0) return (from + to) ~/ 2;
  var sum = 0.0;
  for (var t = from; t <= to; t++) {
    sum += t * hist[t];
  }
  var sumB = 0.0, wB = 0.0, bestV = -1.0;
  var thr = (from + to) ~/ 2;
  for (var t = from; t <= to; t++) {
    wB += hist[t];
    if (wB == 0) continue;
    final wF = totalN - wB;
    if (wF == 0) break;
    sumB += t * hist[t];
    final mB = sumB / wB, mF = (sum - sumB) / wF;
    final v = wB * wF * (mB - mF) * (mB - mF);
    if (v > bestV) {
      bestV = v;
      thr = t;
    }
  }
  return thr;
}

int _histPct(List<int> hist, int n, double p) {
  final target = (n * p).floor();
  var acc = 0;
  for (var t = 0; t < 256; t++) {
    acc += hist[t];
    if (acc >= target) return t;
  }
  return 255;
}

/// كشف حدود الورقة السريع والدقيق: عتبات متعددة + تقييم كل مرشح بحدة الحواف الفعلية (Sobel) على الأضلاع الأربعة.
List<Offset>? _quadFromFeature(Uint8List feat, int w, int h) {
  if (w < 12 || h < 12) return null;
  final n = w * h;
  final hist = List<int>.filled(256, 0);
  for (var i = 0; i < n; i++) {
    hist[feat[i]]++;
  }
  final mag = _sobelMag(feat, w, h);
  // تقدير مرجع الحواف (أقوى 5%) للتطبيع
  var sumM = 0;
  for (var i = 0; i < n; i++) {
    sumM += mag[i];
  }
  final magRef = math.max(40.0, (sumM / n) * 3.5);

  final tOtsu = _otsuOf(hist, n, 0, 255);
  var upperN = 0;
  for (var t = tOtsu + 1; t < 256; t++) {
    upperN += hist[t];
  }
  final tUpper = upperN > n * 0.08 ? _otsuOf(hist, upperN, tOtsu + 1, 255) : tOtsu;
  final med = _histPct(hist, n, 0.50);
  final p75 = _histPct(hist, n, 0.75);
  final p82 = _histPct(hist, n, 0.82);
  final p88 = _histPct(hist, n, 0.88);
  final thresholds = <int>{tOtsu, tUpper, (tOtsu + tUpper) ~/ 2, p75, p82, p88}.toList()..sort();

  final seen = List<bool>.filled(n, false);
  final queue = List<int>.filled(n, 0);
  List<Offset>? bestQ;
  var bestScore = 0.0;
  var bestThr = -1;
  var bestSeed = -1;

  for (final thr in thresholds) {
    final rawMask = List<bool>.generate(n, (i) => feat[i] > thr);
    final er = _erode4(_dilate4(rawMask, w, h), w, h);
    for (var i = 0; i < n; i++) {
      seen[i] = false;
    }
    for (var s0 = 0; s0 < n; s0++) {
      if (!er[s0] || seen[s0]) continue;
      var head = 0, tail = 0;
      queue[tail++] = s0;
      seen[s0] = true;
      var tl = s0, tr = s0, br = s0, bl = s0;
      var sx = 0, sy = 0, sFeat = 0;
      var minX = w, maxX = 0, minY = h, maxY = 0;
      while (head < tail) {
        final i = queue[head++];
        final x = i % w, y = i ~/ w;
        sx += x;
        sy += y;
        sFeat += feat[i];
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
        if (x + y < tl % w + tl ~/ w) tl = i;
        if (x + y > br % w + br ~/ w) br = i;
        if (x - y > tr % w - tr ~/ w) tr = i;
        if (x - y < bl % w - bl ~/ w) bl = i;
        if (x > 0 && er[i - 1] && !seen[i - 1]) {
          seen[i - 1] = true;
          queue[tail++] = i - 1;
        }
        if (x < w - 1 && er[i + 1] && !seen[i + 1]) {
          seen[i + 1] = true;
          queue[tail++] = i + 1;
        }
        if (y > 0 && er[i - w] && !seen[i - w]) {
          seen[i - w] = true;
          queue[tail++] = i - w;
        }
        if (y < h - 1 && er[i + w] && !seen[i + w]) {
          seen[i + w] = true;
          queue[tail++] = i + w;
        }
      }
      if (tail < n * 0.04) continue;
      final compMean = sFeat / tail;
      if (compMean < med + 6) continue;
      Offset raw(int i) => Offset((i % w).toDouble(), (i ~/ w).toDouble());
      final rq = [raw(tl), raw(tr), raw(br), raw(bl)];
      var a2 = 0.0;
      for (var i = 0; i < 4; i++) {
        final p = rq[i], q2 = rq[(i + 1) % 4];
        a2 += p.dx * q2.dy - q2.dx * p.dy;
      }
      final qaPx = a2.abs() / 2;
      if (qaPx < 4) continue;
      final fill = math.min(1.0, tail / qaPx);
      if (fill < 0.72) continue;
      final q = [
        Offset(((rq[0].dx + 0.5) / w).clamp(0.0, 1.0), ((rq[0].dy + 0.5) / h).clamp(0.0, 1.0)),
        Offset(((rq[1].dx + 0.5) / w).clamp(0.0, 1.0), ((rq[1].dy + 0.5) / h).clamp(0.0, 1.0)),
        Offset(((rq[2].dx + 0.5) / w).clamp(0.0, 1.0), ((rq[2].dy + 0.5) / h).clamp(0.0, 1.0)),
        Offset(((rq[3].dx + 0.5) / w).clamp(0.0, 1.0), ((rq[3].dy + 0.5) / h).clamp(0.0, 1.0)),
      ];
      if (!_quadConvex(q) || !_supportedQuad(mag, q, w, h)) continue;
      final area = _quadArea(q);
      if (area < 0.05 || area > 0.90) continue;
      var touch = 0;
      if (minX <= 2) touch++;
      if (maxX >= w - 3) touch++;
      if (minY <= 2) touch++;
      if (maxY >= h - 3) touch++;
      final borderPen = touch == 0 ? 1.0 : (touch == 1 ? 0.80 : (touch == 2 ? 0.20 : 0.05));
      final cx = sx / tail / w, cy = sy / tail / h;
      final cen = (cx - 0.5).abs() + (cy - 0.5).abs();
      final es = _edgeScoreQuad(mag, rq, w, h);
      final edgeFactor = math.min(1.8, (es / magRef) * 2.0 + 0.15);
      final contrastBoost = ((compMean - med) / 40.0 + 0.5).clamp(0.2, 1.5).toDouble();
      final score = math.pow(area, 0.30) *
          math.pow(fill, 3) *
          math.max(0.15, 1.0 - cen * 0.6) *
          borderPen *
          contrastBoost *
          math.pow(edgeFactor, 1.5);
      if (score > bestScore + 1e-9) {
        bestScore = score;
        bestQ = q;
        bestThr = thr;
        bestSeed = s0;
      }
    }
  }
  if (bestQ == null) return null;
  // تحسين الأركان: تركيب خط مستقيم على كل ضلع من بكسلات حدود المكوّن الفائز،
  // والركن هو تقاطع الخطوط (أدق بكتير من نقاط الحواف الخام خصوصاً مع الدوران والميل)
  final refined = _refineQuadLines(feat, w, h, bestThr, bestSeed, bestQ);
  // تحسين نهائي (Edge Snapping): تحريك كل ضلع ±2 بكسل نحو أقوى حافة فعلية (Sobel) ليلتصق بحدود الورقة بدقة
  final snapped = _snapQuadToSobel(mag, refined ?? bestQ, w, h);
  if (_supportedQuad(mag, snapped, w, h)) return snapped;
  return _supportedQuad(mag, bestQ, w, h) ? bestQ : null;
}

/// تركيب خط مستقيم على كل ضلع من أضلاع الرباعي الأولي باستخدام بكسلات حدود المكوّن الفائز،
/// وإرجاع الأركان الأربعة كتقاطعات الخطوط المتجاورة. بيرجّع null لو التحسين مش واثق (نرجع للرباعي الأصلي).
List<Offset>? _refineQuadLines(
    Uint8List feat, int w, int h, int thr, int seed, List<Offset> q0) {
  try {
    final n = w * h;
    if (seed < 0 || seed >= n) return null;
    final rawMask = List<bool>.generate(n, (i) => feat[i] > thr);
    final er = _erode4(_dilate4(rawMask, w, h), w, h);
    if (!er[seed]) return null;
    // تجميع المكوّن الفائز من البذرة
    final inComp = List<bool>.filled(n, false);
    final queue = List<int>.filled(n, 0);
    var head = 0, tail = 0, count = 0;
    queue[tail++] = seed;
    inComp[seed] = true;
    while (head < tail) {
      final i = queue[head++];
      count++;
      final x = i % w, y = i ~/ w;
      if (x > 0 && er[i - 1] && !inComp[i - 1]) {
        inComp[i - 1] = true;
        queue[tail++] = i - 1;
      }
      if (x < w - 1 && er[i + 1] && !inComp[i + 1]) {
        inComp[i + 1] = true;
        queue[tail++] = i + 1;
      }
      if (y > 0 && er[i - w] && !inComp[i - w]) {
        inComp[i - w] = true;
        queue[tail++] = i - w;
      }
      if (y < h - 1 && er[i + w] && !inComp[i + w]) {
        inComp[i + w] = true;
        queue[tail++] = i + w;
      }
    }
    if (count < n * 0.04) return null;
    // بكسلات الحدود: بكسل من المكوّن له جار خارجه (أو على حرف الصورة)
    final bx = <int>[], by = <int>[];
    for (var i = 0; i < n; i++) {
      if (!inComp[i]) continue;
      final x = i % w, y = i ~/ w;
      if (x == 0 ||
          y == 0 ||
          x == w - 1 ||
          y == h - 1 ||
          !inComp[i - 1] ||
          !inComp[i + 1] ||
          !inComp[i - w] ||
          !inComp[i + w]) {
        bx.add(x);
        by.add(y);
      }
    }
    if (bx.length < 16) return null;
    // نقاط الرباعي الأولي بالبكسل
    final pts = [for (final o in q0) Offset(o.dx * w - 0.5, o.dy * h - 0.5)];
    // خط ax + by = c لكل ضلع
    final lines = <List<double>>[];
    for (var e = 0; e < 4; e++) {
      final a = pts[e], b = pts[(e + 1) % 4];
      final dx = b.dx - a.dx, dy = b.dy - a.dy;
      final len = math.sqrt(dx * dx + dy * dy);
      if (len < 8) return null;
      final ux = dx / len, uy = dy / len; // اتجاه الضلع
      final nx = -uy, ny = ux; // العمودي عليه
      final margin = math.max(3.0, len * 0.06);
      final xs = <double>[], ys = <double>[];
      for (var i = 0; i < bx.length; i++) {
        final rx = bx[i] - a.dx, ry = by[i] - a.dy;
        final t = rx * ux + ry * uy;
        if (t < len * 0.08 || t > len * 0.92) continue; // نتجنب منطقة الأركان
        if ((rx * nx + ry * ny).abs() > margin) continue;
        xs.add(bx[i].toDouble());
        ys.add(by[i].toDouble());
      }
      final m = xs.length;
      if (m < 6) return null;
      // مربعات صغرى: الضلع الأفقي نركّب y على x، والرأسي x على y
      if (dx.abs() >= dy.abs()) {
        var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0;
        for (var i = 0; i < m; i++) {
          sx += xs[i];
          sy += ys[i];
          sxx += xs[i] * xs[i];
          sxy += xs[i] * ys[i];
        }
        final den = m * sxx - sx * sx;
        if (den.abs() < 1e-6) return null;
        final k = (m * sxy - sx * sy) / den;
        final c0 = (sy - k * sx) / m;
        // k*x - y + c0 = 0
        lines.add([k, -1.0, -c0]);
      } else {
        var sx = 0.0, sy = 0.0, syy = 0.0, sxy = 0.0;
        for (var i = 0; i < m; i++) {
          sx += xs[i];
          sy += ys[i];
          syy += ys[i] * ys[i];
          sxy += xs[i] * ys[i];
        }
        final den = m * syy - sy * sy;
        if (den.abs() < 1e-6) return null;
        final k = (m * sxy - sx * sy) / den;
        final c0 = (sx - k * sy) / m;
        // -x + k*y + c0 = 0
        lines.add([-1.0, k, -c0]);
      }
    }
    // الأركان = تقاطعات الخطوط المتجاورة
    final out = <Offset>[];
    for (var i = 0; i < 4; i++) {
      final l1 = lines[(i + 3) % 4], l2 = lines[i];
      final det = l1[0] * l2[1] - l2[0] * l1[1];
      if (det.abs() < 1e-9) return null;
      // حل النظام a1*x+b1*y=c1 ، a2*x+b2*y=c2
      final x = (l1[2] * l2[1] - l2[2] * l1[1]) / det;
      final y = (l1[0] * l2[2] - l2[0] * l1[2]) / det;
      out.add(Offset(x, y));
    }
    final norm = [
      for (final p in out)
        Offset(((p.dx + 0.5) / w).clamp(0.0, 1.0), ((p.dy + 0.5) / h).clamp(0.0, 1.0))
    ];
    if (!_quadConvex(norm)) return null;
    final ar = _quadArea(norm);
    if (ar < 0.04 || ar > 0.93) return null;
    // لو أي ركن اتحرك أكتر من 12% من أبعاد الصورة نعتبر التحسين غلط ونرجع للأصلي
    for (var i = 0; i < 4; i++) {
      if ((norm[i] - q0[i]).distance > 0.12) return null;
    }
    return norm;
  } catch (e, st) {
    AppLog.e('refineQuad', e, st);
    return null;
  }
}

List<Offset> _snapQuadToSobel(Uint16List mag, List<Offset> q, int w, int h) {
  final pts = [for (final o in q) Offset(o.dx * w - 0.5, o.dy * h - 0.5)];
  double sideAvg(Offset a, Offset b) {
    final dist = math.sqrt((b.dx - a.dx) * (b.dx - a.dx) + (b.dy - a.dy) * (b.dy - a.dy));
    final steps = math.max(8, dist.round());
    var acc = 0.0;
    for (var s = 1; s < steps; s++) {
      final t = s / steps;
      final cx = (a.dx + (b.dx - a.dx) * t).round().clamp(0, w - 1).toInt();
      final cy = (a.dy + (b.dy - a.dy) * t).round().clamp(0, h - 1).toInt();
      acc += mag[cy * w + cx];
    }
    return acc / (steps - 1);
  }

  for (var i = 0; i < 4; i++) {
    final j = (i + 1) % 4;
    final p0 = pts[i], p1 = pts[j];
    final dx = p1.dx - p0.dx, dy = p1.dy - p0.dy;
    final len = math.sqrt(dx * dx + dy * dy);
    if (len < 6) continue;
    final nx = -dy / len, ny = dx / len;
    var bestShift = 0.0;
    var bestVal = sideAvg(p0, p1);
    final step = math.min(1.0, math.min(w, h) * 0.01);
    for (final sh in [-2 * step, -step, step, 2 * step]) {
      final a = Offset(p0.dx + nx * sh, p0.dy + ny * sh);
      final b = Offset(p1.dx + nx * sh, p1.dy + ny * sh);
      final v = sideAvg(a, b);
      if (v > bestVal * 1.06) {
        bestVal = v;
        bestShift = sh;
      }
    }
    if (bestShift != 0) {
      pts[i] = Offset((p0.dx + nx * bestShift).clamp(0.0, w - 1.0), (p0.dy + ny * bestShift).clamp(0.0, h - 1.0));
      pts[j] = Offset((p1.dx + nx * bestShift).clamp(0.0, w - 1.0), (p1.dy + ny * bestShift).clamp(0.0, h - 1.0));
    }
  }
  final out = [
    for (final p in pts) Offset(((p.dx + 0.5) / w).clamp(0.0, 1.0), ((p.dy + 0.5) / h).clamp(0.0, 1.0))
  ];
  return _quadConvex(out) ? out : q;
}

/// استخراج شبكة مصغّرة (72px) + متوسط السطوع من إطار الكاميرا (سريع جداً < 1ms).
({Uint8List feat, int w, int h, double meanY})? _liveExtract(cam.CameraImage f, int rot) {
  if (f.planes.length < 3) return null;
  final W = f.width, H = f.height;
  final swap = rot == 90 || rot == 270;
  final upW = swap ? H : W, upH = swap ? W : H;
  const gw = 72;
  final gh = math.max(8, (gw * upH / upW).round());
  final yp = f.planes[0], up = f.planes[1], vp = f.planes[2];
  final ub = up.bytesPerPixel ?? 1, vb = vp.bytesPerPixel ?? 1;
  final feat = Uint8List(gw * gh);
  var sumY = 0;
  for (var gy = 0; gy < gh; gy++) {
    final int yu = math.min(upH - 1, math.max(0, ((gy + 0.5) * upH / gh).floor()));
    for (var gx = 0; gx < gw; gx++) {
      final int xu = math.min(upW - 1, math.max(0, ((gx + 0.5) * upW / gw).floor()));
      int sx, sy;
      switch (rot) {
        case 90:
          sx = yu;
          sy = H - 1 - xu;
          break;
        case 270:
          sx = W - 1 - yu;
          sy = xu;
          break;
        case 180:
          sx = W - 1 - xu;
          sy = H - 1 - yu;
          break;
        default:
          sx = xu;
          sy = yu;
      }
      final y = yp.bytes[sy * yp.bytesPerRow + sx];
      sumY += y;
      final cx = sx >> 1, cy = sy >> 1;
      final ci = cy * up.bytesPerRow + cx * ub;
      final vi = cy * vp.bytesPerRow + cx * vb;
      var warm = 0;
      if (ci < up.bytes.length && vi < vp.bytes.length) {
        final diff = ((vp.bytes[vi] - 128) * 14 - (up.bytes[ci] - 128) * 14) ~/ 10;
        if (diff > 0) warm = diff;
      }
      final int v = y - ((warm * 6) >> 3);
      feat[gy * gw + gx] = v < 0 ? 0 : (v > 255 ? 255 : v);
    }
  }
  return (feat: feat, w: gw, h: gh, meanY: sumY / (gw * gh));
}

/// عامل خلفي ثابت (Persistent Isolate) لكشف الحدود الحي بدون إعادة إنشاء Isolate كل فريم (أسرع 5x).
void _liveDetEntry(SendPort mainPort) {
  final port = ReceivePort();
  mainPort.send(port.sendPort);
  port.listen((msg) {
    if (msg is List && msg.length == 5) {
      final reply = msg[0] as SendPort;
      final feat = (msg[1] as TransferableTypedData).materialize().asUint8List();
      final w = msg[2] as int, h = msg[3] as int, mode = msg[4] as int;
      final q = _quadFromFeature(feat, w, h);
      if (q == null || _quadArea(q) > 0.97) {
        reply.send(null);
      } else {
        final shaped = _shapeQuad(q, h / w, mode);
        reply.send(<double>[
          for (final o in shaped) ...[o.dx, o.dy]
        ]);
      }
    }
  });
}

class _LiveDetWorker {
  Isolate? _iso;
  SendPort? _send;
  bool _starting = false;

  Future<void> start() async {
    if (_send != null || _starting) return;
    _starting = true;
    try {
      final rp = ReceivePort();
      _iso = await Isolate.spawn(_liveDetEntry, rp.sendPort);
      _send = await rp.first as SendPort;
      rp.close();
    } catch (e, st) {
      AppLog.e('liveWorker.start', e, st);
    } finally {
      _starting = false;
    }
  }

  Future<List<double>?> detect(Uint8List feat, int w, int h, int mode) async {
    final s = _send;
    if (s == null) return null;
    final rp = ReceivePort();
    s.send([rp.sendPort, TransferableTypedData.fromList([feat]), w, h, mode]);
    final res = await rp.first;
    rp.close();
    return res is List ? res.cast<double>() : null;
  }

  void dispose() {
    _iso?.kill(priority: Isolate.immediate);
    _iso = null;
    _send = null;
  }
}

/// ميزان استقامة حي في منتصف الشاشة: يتحول للأخضر لما الموبايل يكون موازي تماماً للمكتب.
class _TiltLevelPainter extends CustomPainter {
  final double ax, ay; // م/ث² من حساس التسارع
  final bool aligned;
  const _TiltLevelPainter(this.ax, this.ay, this.aligned);
  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final col = aligned ? Colors.greenAccent : Colors.white70;
    // الدائرة المرجعية الثابتة في المنتصف
    canvas.drawCircle(
        c,
        18,
        Paint()
          ..color = col.withValues(alpha: aligned ? 0.9 : 0.45)
          ..style = PaintingStyle.stroke
          ..strokeWidth = aligned ? 2.5 : 1.5);
    // علامة + صغيرة في المركز
    final cross = Paint()
      ..color = col.withValues(alpha: 0.6)
      ..strokeWidth = 1.2;
    canvas.drawLine(Offset(c.dx - 7, c.dy), Offset(c.dx + 7, c.dy), cross);
    canvas.drawLine(Offset(c.dx, c.dy - 7), Offset(c.dx, c.dy + 7), cross);
    // النقطة المتحركة حسب ميل الموبايل
    final dx = (-ax / 9.81).clamp(-1.0, 1.0) * 34.0;
    final dy = (ay / 9.81).clamp(-1.0, 1.0) * 34.0;
    final dot = Offset(c.dx + dx, c.dy + dy);
    canvas.drawCircle(dot, 6, Paint()..color = aligned ? Colors.greenAccent : kAccent);
    canvas.drawCircle(
        dot,
        6,
        Paint()
          ..color = Colors.black45
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
  }

  @override
  bool shouldRepaint(covariant _TiltLevelPainter old) =>
      (old.ax - ax).abs() > 0.05 || (old.ay - ay).abs() > 0.05 || old.aligned != aligned;
}

/// إطار إرشادي بنسبة ورقة A4 لتظبيط تصوير عدة إيصالات (حتى 15 إيصال) في صورة واحدة بدون قص الحواف.
class _A4GuidePainter extends CustomPainter {
  const _A4GuidePainter();
  @override
  void paint(Canvas canvas, Size size) {
    const a4Ratio = 1.0 / 1.4142; // عرض / ارتفاع
    final padX = size.width * 0.04;
    final padY = size.height * 0.04;
    final availW = size.width - padX * 2;
    final availH = size.height - padY * 2;
    var w = availW;
    var h = w / a4Ratio;
    if (h > availH) {
      h = availH;
      w = h * a4Ratio;
    }
    final rect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2),
      width: w,
      height: h,
    );
    // تظليل خفيف خارج إطار A4
    final outer = Path()..addRect(Offset.zero & size);
    final inner = Path()..addRect(rect);
    canvas.drawPath(
      Path.combine(PathOperation.difference, outer, inner),
      Paint()..color = Colors.black.withValues(alpha: 0.32),
    );
    // شبكة الشيت: ٣ أعمدة × ٥ صفوف (حتى ١٥ إيصال) بخطوط خفيفة لمحاذاة الصفوف والأعمدة،
    // وإطار داخلي صغير = هامش أمان، الإيصالات كلها تبقى جواه.
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.20)
      ..strokeWidth = 1;
    for (var i = 1; i < 3; i++) {
      final x = rect.left + rect.width * i / 3;
      canvas.drawLine(Offset(x, rect.top), Offset(x, rect.bottom), gridPaint);
    }
    for (var i = 1; i < 5; i++) {
      final y = rect.top + rect.height * i / 5;
      canvas.drawLine(Offset(rect.left, y), Offset(rect.right, y), gridPaint);
    }
    canvas.drawRect(
      rect.deflate(math.min(rect.width, rect.height) * 0.03),
      Paint()
        ..color = Colors.white.withValues(alpha: 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    // حدود الإطار
    canvas.drawRect(
      rect,
      Paint()
        ..color = Colors.white70
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
    // زوايا واضحة بلون التطبيق
    final corner = Paint()
      ..color = kAccent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;
    const cl = 22.0;
    // أعلى يسار
    canvas.drawLine(rect.topLeft, rect.topLeft + const Offset(cl, 0), corner);
    canvas.drawLine(rect.topLeft, rect.topLeft + const Offset(0, cl), corner);
    // أعلى يمين
    canvas.drawLine(rect.topRight, rect.topRight + const Offset(-cl, 0), corner);
    canvas.drawLine(rect.topRight, rect.topRight + const Offset(0, cl), corner);
    // أسفل يسار
    canvas.drawLine(rect.bottomLeft, rect.bottomLeft + const Offset(cl, 0), corner);
    canvas.drawLine(rect.bottomLeft, rect.bottomLeft + const Offset(0, -cl), corner);
    // أسفل يمين
    canvas.drawLine(rect.bottomRight, rect.bottomRight + const Offset(-cl, 0), corner);
    canvas.drawLine(rect.bottomRight, rect.bottomRight + const Offset(0, -cl), corner);
  }

  @override
  bool shouldRepaint(covariant _A4GuidePainter old) => false;
}

class _LiveQuadPainter extends CustomPainter {
  final List<Offset> q;
  final double lockProgress; // 0..1 تقدم الثبات في وضع التصوير التلقائي
  const _LiveQuadPainter(this.q, {this.lockProgress = 0});
  @override
  void paint(Canvas canvas, Size size) {
    final pts = [for (final o in q) Offset(o.dx * size.width, o.dy * size.height)];
    final path = Path()..addPolygon(pts, true);
    final col = lockProgress > 0
        ? Color.lerp(kAccent, Colors.greenAccent, lockProgress.clamp(0.0, 1.0))!
        : kAccent;
    canvas.drawPath(path, Paint()..color = col.withValues(alpha: 0.18 + 0.08 * lockProgress));
    canvas.drawPath(
        path,
        Paint()
          ..color = col
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3 + lockProgress * 1.5
          ..strokeJoin = StrokeJoin.round);
    for (final p in pts) {
      canvas.drawCircle(p, 6, Paint()..color = Colors.white);
      canvas.drawCircle(
          p,
          6,
          Paint()
            ..color = col
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2);
    }
  }

  @override
  bool shouldRepaint(covariant _LiveQuadPainter old) =>
      old.q != q || (old.lockProgress - lockProgress).abs() > 0.01;
}

/// بترجّع مسار الصورة الجديدة بعد التعديل، أو null لو الموظف رجع من غير تأكيد.
/// التعديل دايماً بيبدأ من النسخة الأصلية، فتقدر تكبّر القص أو ترجّع الفلتر في أي وقت.
const kRetake = '__retake__'; // EditorPage بترجّعه لما الموظف يدوس "إعادة أخذ"
const kCropScope = '__scope__:'; // EditorPage بترجّعه + الرقم لما الموظف يختار «الكل»/«باتش N» في القص (0 = الكل)

/// «قص الأبيض»: أصغر مستطيل فيه حاجة مش بيضا في الصورة (left, top, right, bottom كنسب 0..1)،
/// مع هامش صغير. null = مفيش حاجة تتقص (الصورة كلها بيضا، أو المحتوى واصل للحواف).
List<double>? whiteTrimRect(Uint8List px, int w, int h, {int thr = 190, double margin = 0.015}) {
  if (w < 8 || h < 8 || px.length < w * h * 4) return null;
  final minRow = math.max(2, (w * 0.004).round()), minCol = math.max(2, (h * 0.004).round());
  final colCnt = List<int>.filled(w, 0);
  var top = -1, bottom = -1;
  for (var y = 0; y < h; y++) {
    var cnt = 0;
    final row = y * w * 4;
    for (var x = 0; x < w; x++) {
      final i = row + x * 4;
      final lum = (px[i] * 299 + px[i + 1] * 587 + px[i + 2] * 114) ~/ 1000;
      if (lum < thr) {
        cnt++;
        colCnt[x]++;
      }
    }
    if (cnt >= minRow) {
      if (top < 0) top = y;
      bottom = y;
    }
  }
  if (top < 0) return null;
  var left = -1, right = -1;
  for (var x = 0; x < w; x++) {
    if (colCnt[x] >= minCol) {
      if (left < 0) left = x;
      right = x;
    }
  }
  if (left < 0) return null;
  final m = margin * math.min(w, h);
  final l = math.max(0.0, (left - m) / w), t = math.max(0.0, (top - m) / h);
  final r = math.min(1.0, (right + 1 + m) / w), b = math.min(1.0, (bottom + 1 + m) / h);
  if (l <= 0.005 && t <= 0.005 && r >= 0.995 && b >= 0.995) return null;
  if (r - l < 0.05 || b - t < 0.05) return null;
  return [l, t, r, b];
}

/// مكان ورقة البيانات في معاينة شاشة التعديل (نفس حساب شاشة الباتش بعد التعديل):
/// [keep] مكان محفوظ يفضل زي ما هو، وإلا آخر مكان من تحت [lastBot] (cx، المسافة من تحت، الحجم)، وإلا أسفل الصورة بعرضها.
TagPos editorTagPos(Tag t, double aspect, {TagPos? keep, List<double>? lastBot}) {
  TagPos p;
  if (keep != null) {
    p = keep;
  } else if (lastBot != null && lastBot.length == 3) {
    p = TagPos(lastBot[0].clamp(0.0, 1.0).toDouble(), aspect - lastBot[1],
        lastBot[2].clamp(kTagMinScale, 1.0).toDouble());
  } else {
    p = bottomTagPos(t, aspect);
  }
  return fitTagPos(p, t, aspect);
}
const kDelete = '__delete__'; // حذف الصفحة الحالية
const kAllPrefix = '__all__'; // __all__|<EditParams json>|<path>: حفظ الصفحة الحالية وتطبيق الفلتر على كل الصفحات
const kNavPrefix = '__nav__'; // __nav__|next|<path> أو __nav__|prev|<path>: انتقال لصفحة تانية بعد حفظ التعديل

/// تطبيق «فلتر منطقة» على صورة RGBA جاهزة (بعد الفلتر العام): كل منطقة بتعدّل
/// التباين/الإضاءة/الحدة جواها بس، بوزن ناعم (feather) حوالين الحواف فمفيش خط فاصل.
/// مكان المنطقة بيتحسب بإرجاع كل بكسل ناتج لإحداثيات الصورة الأصلية (نفس حساب _warpJob:
/// homography + تدوير دقيق)، فالمنطقة بتفضل فوق نفس الكلام حتى بعد قص منظور مايل.
/// للمعاينة: sw=ow و hm هوية و theta=0.
Uint8List localAdjustJob(Map<String, dynamic> a) {
  var src = a['src'] as Uint8List;
  final sw = a['sw'] as int, sh = a['sh'] as int;
  final ow = a['ow'] as int, oh = a['oh'] as int;
  final theta = (a['theta'] as num).toDouble();
  final hm = (a['h'] as List).cast<double>();
  final areas = (a['areas'] as List).map((e) => (e as List).cast<double>()).toList();
  if (areas.isEmpty || ow < 2 || oh < 2) return src;
  final cx = sw / 2, cy = sh / 2;
  final cs = math.cos(theta), sn = math.sin(theta);
  double smooth(double x) {
    final t = x.clamp(0.0, 1.0).toDouble();
    return t * t * (3 - 2 * t);
  }

  for (final ar in areas) {
    final l = ar[0], t = ar[1], r = ar[2], b = ar[3];
    final con = ar[4], bri = ar[5], shp = ar[6];
    if (con == 0 && bri == 0 && shp == 0) continue;
    final k = (shp * 0.8).clamp(0.0, 0.9).toDouble();
    // عرض التنعيم: ٢٪ من الصورة أو ربع أصغر ضلع في المنطقة، أيهما أصغر
    final feather = math.min(0.02, 0.25 * math.min(r - l, b - t));
    final base = Uint8List.fromList(src);
    final out = Uint8List.fromList(src);
    for (var j = 0; j < oh; j++) {
      final v = oh > 1 ? j / (oh - 1) : 0.0;
      for (var i = 0; i < ow; i++) {
        final u = ow > 1 ? i / (ow - 1) : 0.0;
        final den = hm[6] * u + hm[7] * v + 1;
        final X = (hm[0] * u + hm[1] * v + hm[2]) / den;
        final Y = (hm[3] * u + hm[4] * v + hm[5]) / den;
        final dx = X - cx, dy = Y - cy;
        final nx = (cx + cs * dx + sn * dy) / sw;
        final ny = (cy - sn * dx + cs * dy) / sh;
        // مسافة موقّعة من المستطيل (موجبة جواه)
        final ddx = math.min(nx - l, r - nx);
        final ddy = math.min(ny - t, b - ny);
        final d = (ddx < 0 || ddy < 0)
            ? -math.sqrt(math.pow(math.min(ddx, 0), 2) + math.pow(math.min(ddy, 0), 2))
            : math.min(ddx, ddy);
        if (d <= -feather) continue;
        final wgt = feather <= 0 ? 1.0 : smooth((d + feather) / (2 * feather));
        if (wgt <= 0) continue;
        final o = (j * ow + i) * 4;
        final row = ow * 4;
        for (var c = 0; c < 3; c++) {
          final idx = o + c;
          var val = (1 + con) * (base[idx] - 127.5) + 127.5 + bri * 100;
          if (k > 0 && i > 0 && i < ow - 1 && j > 0 && j < oh - 1) {
            val += k *
                (4 * base[idx] -
                    base[idx - 4] -
                    base[idx + 4] -
                    base[idx - row] -
                    base[idx + row]);
          }
          final adj = val < 0 ? 0.0 : (val > 255 ? 255.0 : val);
          out[idx] = (base[idx] * (1 - wgt) + adj * wgt).round().clamp(0, 255).toInt();
        }
      }
    }
    src = out;
  }
  return src;
}

/// دمج كل خطوات معالجة الصورة (منظور + فلتر إيصال + ألوان + حدة + قص هوامش) في Isolate واحد
/// بدل 4 Isolates منفصلة — أسرع بكتير واستهلاك رامات أقل بـ 50%.
Map<String, dynamic> _renderPipelineJob(Map<String, dynamic> a) {
  var rgba = a['src'] as Uint8List;
  final sw = a['sw'] as int, sh = a['sh'] as int;
  var w = a['ow'] as int, h = a['oh'] as int;
  final needWarp = a['needWarp'] as bool;
  final clean = a['clean'] as bool;
  final thermal = a['thermal'] as bool;
  final plain = (a['plain'] as bool?) ?? false;
  final postMatrix = a['postMatrix'] as List<double>?;
  final photocopy = (a['photocopy'] as bool?) ?? false;
  final sheet = (a['sheet'] as bool?) ?? false;
  final sk = (a['sk'] as num).toDouble();
  final doTrim = a['doTrim'] as bool;

  if (needWarp) {
    rgba = _warpJob(a);
  } else {
    final m = (a['m'] as List).cast<double>();
    final isIdentity = (m[0] - 1).abs() < 1e-6 &&
        m[1].abs() < 1e-6 &&
        m[2].abs() < 1e-6 &&
        m[4].abs() < 1e-6 &&
        m[5].abs() < 1e-6 &&
        (m[6] - 1).abs() < 1e-6 &&
        m[7].abs() < 1e-6 &&
        m[9].abs() < 1e-6 &&
        m[10].abs() < 1e-6 &&
        m[11].abs() < 1e-6 &&
        (m[12] - 1).abs() < 1e-6 &&
        m[14].abs() < 1e-6;
    if (!isIdentity) {
      rgba = _matrixJob(<String, dynamic>{'src': rgba, 'm': m});
    }
    w = sw;
    h = sh;
  }

  if (clean) {
    rgba = _cleanJob(<String, dynamic>{
      'src': rgba,
      'w': w,
      'h': h,
      'gray': false,
      'th': thermal,
      'plain': plain,
      'photocopy': photocopy,
      'sheet': sheet,
    });
    if (postMatrix != null) {
      rgba = _matrixJob(<String, dynamic>{'src': rgba, 'm': postMatrix});
    }
  }
  if (sk > 0) {
    rgba = _sharpenJob(<String, dynamic>{'src': rgba, 'w': w, 'h': h, 'k': sk});
  }
  final localAreas = (a['areas'] as List?) ?? const [];
  if (localAreas.isNotEmpty) {
    rgba = localAdjustJob(<String, dynamic>{
      'src': rgba,
      'sw': sw,
      'sh': sh,
      'ow': w,
      'oh': h,
      'theta': a['theta'],
      'h': a['h'],
      'areas': localAreas,
    });
  }
  if (clean && doTrim) {
    final tr = _trimJob(<String, dynamic>{'src': rgba, 'w': w, 'h': h});
    final tw = tr['w'] as int;
    if (tw > 0) {
      rgba = tr['out'] as Uint8List;
      w = tw;
      h = tr['h'] as int;
    }
  }
  return <String, dynamic>{'rgba': rgba, 'w': w, 'h': h};
}

/// بيرسم صفحة بعد التعديل (قص + تدوير + فلتر) من نسختها الأصلية وبيرجّع مسار الصورة الجديدة.
/// بيستخدمه المحرر (زر ✓) و"طبّق على كل الصفحات".
Future<String> renderEditedPage(String path, String prefix, EditParams e,
    {bool allowSafeReceiptOutput = false}) async {
  final sp = await SharedPreferences.getInstance();
  Store.working++;
  try {
    // علامة: لو التطبيق اتقفل جوه "تم"، في التشغيل الجاي بنشغّل وضع آمن بدقة أقل
    await sp.setBool('apply_guard', true);
    final baseF = File(Store.baseOf(path));
    final src = await baseF.exists() ? baseF.path : path;
    final turns = e.turns, angle = e.angle;
    final filter = e.filter == ScanFilter.adaptive ? await resolveImageFilter(src) : e.filter;
    final contrast = e.contrast, brightness = e.brightness, sharp = e.sharp;
    var levels = e.levels;
    final quad = (e.quad != null && _quadConvex(e.quad!))
        ? e.quad!
        : const [Offset(0, 0), Offset(1, 0), Offset(1, 1), Offset(0, 1)];
    AppLog.i('apply start turns=$turns angle=${angle.toStringAsFixed(1)} filter=${filter.name}');
    if (filter == ScanFilter.auto && levels == null) {
      levels = await autoLevelsOf(await File(src).readAsBytes());
    }
    final profile = await Store.qualityProfile(path);
    final safe = sp.getBool('apply_safe') ?? false;
    if (profile != null && safe && !allowSafeReceiptOutput) {
      throw Exception('حماية الذاكرة شغالة. افتح التعديل واختر الحفظ الآمن، أو أعد تشغيل التطبيق للمحاولة بالدقة العالية');
    }
    final decodeLimit = safe ? math.min(1400, getMaxSide(await Store.perfMode(), profile: profile)) : null;
    final swRender = Stopwatch()..start();
    final r = await _rotatedImage(src, turns, profile: profile, maxDecodeSide: decodeLimit);
    final rw = r.width, rh = r.height;
    AppLog.i('apply decoded ${rw}x$rh');
    final bd = await r.toByteData(format: ui.ImageByteFormat.rawRgba);
    r.dispose();
    if (bd == null) throw Exception('تعذر قراءة الصورة');
    final pts = [for (final q in quad) Offset(q.dx * rw, q.dy * rh)];
    final topW = (pts[1] - pts[0]).distance, botW = (pts[2] - pts[3]).distance;
    final leftH = (pts[3] - pts[0]).distance, rightH = (pts[2] - pts[1]).distance;
    var ow = math.max(topW, botW), oh = math.max(leftH, rightH);
    final mode = await Store.perfMode();
    final maxSide = safe ? math.min(1400, getMaxSide(mode, profile: profile)) : getMaxSide(mode, profile: profile);
    final k = math.min(1.0, maxSide / math.max(ow, oh));
    ow *= k;
    oh *= k;
    final w = math.max(8, ow.round()), h = math.max(8, oh.round());
    final fullQuad = (quad[0] - const Offset(0, 0)).distance < 0.002 &&
        (quad[1] - const Offset(1, 0)).distance < 0.002 &&
        (quad[2] - const Offset(1, 1)).distance < 0.002 &&
        (quad[3] - const Offset(0, 1)).distance < 0.002;
    final needWarp = !fullQuad || angle.abs() > 0.05 || w != rw || h != rh;
    final clean = isCleanFilter(filter);
    // قص الهوامش البيضا بيحرّك الصورة، فمع الكتابة بنسيبه عشان التوقيع
    // يفضل في مكانه وميتاكلش منه حتة على الحافة
    final doTrim = clean && e.ink.isEmpty && await Store.trimMargins();
    AppLog.i('apply pipeline ${w}x$h warp=$needWarp safe=$safe');
    final res = await compute(_renderPipelineJob, <String, dynamic>{
      'src': bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes),
      'sw': rw,
      'sh': rh,
      'ow': w,
      'oh': h,
      'theta': angle * math.pi / 180,
      'h': _homography(pts),
      'm': clean
          ? editMatrix(ScanFilter.original, 0, 0)
          : editMatrix(filter, contrast, brightness, levels),
      'needWarp': needWarp,
      'clean': clean,
      'thermal': usesThermalClean(filter),
      'photocopy': filter == ScanFilter.receiptBw,
      'sheet': filter == ScanFilter.sheetAuto,
      'plain': filter == ScanFilter.clean,
      'postMatrix': (clean && (contrast != 0 || brightness != 0))
          ? editMatrix(filter, contrast, brightness)
          : null,
      'sk': effSharpness(filter, sharp),
      'areas': [for (final ar in e.areas) ar.encode()],
      'doTrim': doTrim,
    });
    var rgba = res['rgba'] as Uint8List;
    final fw = res['w'] as int, fh = res['h'] as int;
    if (e.ink.isNotEmpty) {
      // الكتابة آخر خطوة فوق الناتج (بعد الفلتر) فاللون يفضل زي ما اترسم
      rgba = await _drawInk(rgba, fw, fh, e.ink, quad,
          angle * math.pi / 180, rw.toDouble(), rh.toDouble());
    }
    final comp = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, fw, fh, ui.PixelFormat.rgba8888, comp.complete);
    final outImg = await comp.future;
    final png = await outImg.toByteData(format: ui.ImageByteFormat.png);
    outImg.dispose();
    if (png == null) throw Exception('تعذر حفظ الصورة');
    AppLog.i('apply png ${png.lengthInBytes ~/ 1024}KB');
    final jpg = await FlutterImageCompress.compressWithList(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      minWidth: fw,
      minHeight: fh,
      quality: await Store.jpegQuality(profile: profile),
      format: CompressFormat.jpeg,
    );
    final dir = (await Store.dir()).path;
    final nf = File('$dir/$prefix${DateTime.now().microsecondsSinceEpoch}.jpg');
    await nf.writeAsBytes(jpg);
    await logImageQuality('edited', jpg, profile: profile);
    AppLog.i('t render ${swRender.elapsedMilliseconds}ms');
    if (profile != null) await Store.setQualityProfile(nf.path, profile);
    // النسخة الأصلية بتنتقل للصورة الجديدة (أو بتتعمل أول مرة من الصورة الحالية)
    final oldBase = File(Store.baseOf(path));
    final newBase = Store.baseOf(nf.path);
    if (await oldBase.exists()) {
      await oldBase.rename(newBase);
    } else {
      await File(path).copy(newBase);
    }
    await Store.setEdit(
        nf.path,
        EditParams(
            quad: quad,
            turns: turns,
            angle: angle,
            filter: filter,
            contrast: contrast,
            brightness: brightness,
            sharp: sharp,
            levels: levels,
            areas: e.areas,
            ink: e.ink));
    if (safe) await sp.setBool('apply_safe', false);
    AppLog.i('apply done');
    return nf.path;
  } finally {
    try {
      await sp.setBool('apply_guard', false);
    } catch (_) {}
    Store.working--;
  }
}


/// رسم خطوط الكتابة/التوقيع فوق صورة RGBA ناتجة، بمكانها الصح بعد
/// القص والمنظور والتدوير الدقيق.
Future<Uint8List> _drawInk(Uint8List rgba, int w, int h, List<InkStroke> ink,
    List<Offset> quad, double theta, double rw, double rh) async {
  final comp = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, comp.complete);
  final img = await comp.future;
  final rec = ui.PictureRecorder();
  final c = ui.Canvas(rec);
  c.drawImage(img, Offset.zero, ui.Paint());
  for (final st in ink) {
    final paint = ui.Paint()
      ..color = ui.Color(st.color)
      ..strokeWidth = st.width * math.max(w, h)
      ..strokeCap = ui.StrokeCap.round
      ..strokeJoin = ui.StrokeJoin.round
      ..style = ui.PaintingStyle.stroke;
    final path = ui.Path();
    for (var i = 0; i < st.points.length; i++) {
      final o = inkMapToOutput(st.points[i], quad, theta, rw, rh);
      final px = Offset(o.dx * w, o.dy * h);
      i == 0 ? path.moveTo(px.dx, px.dy) : path.lineTo(px.dx, px.dy);
    }
    if (st.points.length == 1) {
      final o = inkMapToOutput(st.points.first, quad, theta, rw, rh);
      path.lineTo(o.dx * w + 0.1, o.dy * h);
    }
    c.drawPath(path, paint);
  }
  final out = await rec.endRecording().toImage(w, h);
  img.dispose();
  final bd = await out.toByteData(format: ui.ImageByteFormat.rawRgba);
  out.dispose();
  return bd == null
      ? rgba
      : bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
}

/// لقطة من إعدادات المحرر (للتراجع والإعادة).
class _EditSnap {
  final List<Offset> quad;
  final int turns;
  final double angle;
  final ScanFilter filter;
  final double contrast, brightness, sharp;
  final List<LocalAdjust> areas;
  final List<InkStroke> ink;
  final String sig;
  _EditSnap(this.quad, this.turns, this.angle, this.filter, this.contrast, this.brightness,
      this.sharp, this.sig,
      [this.areas = const [], this.ink = const []]);
}

class _GridPainter extends CustomPainter {
  const _GridPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = Colors.white54
      ..strokeWidth = 1;
    for (var i = 1; i < 3; i++) {
      final x = size.width * i / 3, y = size.height * i / 3;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), p);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), p);
    }
  }

  @override
  bool shouldRepaint(_GridPainter o) => false;
}

bool _bytesEq(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// هل الملفين ليهم نفس المحتوى؟ (حجم + عينات من الأول والآخر — بتميّز نسختين كُتبوا من نفس البايتس)
Future<bool> _sameFileBytes(String a, String b) async {
  try {
    final fa = File(a), fb = File(b);
    final la = await fa.length(), lb = await fb.length();
    if (la != lb) return false;
    if (la == 0) return true;
    const n = 4096;
    final ra = await fa.open();
    final rb = await fb.open();
    try {
      if (!_bytesEq(await ra.read(n), await rb.read(n))) return false;
      if (la > n) {
        await ra.setPosition(math.max(0, la - n));
        await rb.setPosition(math.max(0, lb - n));
        if (!_bytesEq(await ra.read(n), await rb.read(n))) return false;
      }
      return true;
    } finally {
      await ra.close();
      await rb.close();
    }
  } catch (_) {
    return false;
  }
}

class EditorPage extends StatefulWidget {
  final bool canRetake; // بيظهر زر إعادة الأخذ لما الشاشة تتفتح من الكاميرا
  final int pageIndex; // ترتيب الصفحة (من 0)
  final int pageCount; // عدد الصفحات (0 = من غير تنقل، زي الباتش)
  final bool canDelete; // زر حذف الصفحة
  final String path;
  final String prefix; // 'batch_' أو 'r_'
  final int initialTab; // 0 قص، 1 تدوير، 2 ألوان/فلاتر
  /// الباتش: ورقة البيانات بتظهر في المعاينة بس زي ما هتتبعت (مش بتترسم في الملف). null = من غير ورقة.
  final Tag? tagPreview;
  final TagPos? tagKeep; // مكان الورقة لو هيفضل زي ما هو بعد التعديل
  /// أكتر من باتش: اختيارات القص «الكل» / «باتش 1» / ... (فاضية = مفيش)، و[cropScope] المختار دلوقتي.
  final List<String> cropScopes;
  final int cropScope;
  const EditorPage(
      {super.key,
      required this.path,
      this.prefix = 'r_',
      this.initialTab = 0,
      this.canRetake = false,
      this.pageIndex = 0,
      this.pageCount = 0,
      this.canDelete = false,
      this.tagPreview,
      this.tagKeep,
      this.cropScopes = const [],
      this.cropScope = 0});
  @override
  State<EditorPage> createState() => _EditorPageState();
}

class _EditorPageState extends State<EditorPage> {
  // الصورة كلها بالظبط (محاذية للحواف): مفيش هامش، فمفيش أي جزء بيتقص
  static const _full = [
    Offset(0, 0),
    Offset(1, 0),
    Offset(1, 1),
    Offset(0, 1),
  ];
  String? src; // النسخة الأصلية لو موجودة
  double? aspect; // ارتفاع/عرض الصورة الأصلية (قبل التدوير)
  int turns = 0;
  double angle = 0;
  List<Offset> quad = List.of(_full);
  ScanFilter filter = ScanFilter.original;
  double contrast = 0;
  double brightness = 0;
  late int tab = widget.initialTab; // 0 قص، 1 تدوير، 2 ألوان
  int drag = -1; // 0..3 زوايا، 4..7 حواف، 8 تحريك الكل
  // تكبير/تصغير منطقة القص: قرصة بإصبعين، أو نقرتين، وسحب بإصبع واحد لتحريك الصورة وهي مكبّرة
  double _zm = 1;
  Offset _pan = Offset.zero;
  final Map<int, Offset> _ptrs = {};
  double _pinchD0 = 0, _pinchZ0 = 1;
  Offset _pinchFocalImg = Offset.zero;
  Offset _lastPtr = Offset.zero;
  Offset _downPos = Offset.zero;
  bool _movedFar = false;
  bool _pinched = false;
  DateTime _downAt = DateTime(2000);
  DateTime _lastTapAt = DateTime(2000);
  Offset _lastTapPos = Offset.zero;
  static const _maxZoom = 6.0;
  bool _swipeOk = false;
  String _sig0 = '';
  // إعدادات تعديل متسجلة على الصورة بس لسه مش متنفذة على الملف نفسه (persistImage بتحفظ الفلتر من غير ما ترسمه).
  // لما تكون true: "تم" والتنقل لازم يرسموا حتى لو مفيش تغيير، وإلا الفلتر الظاهر في المعاينة مش بيتطبق.
  bool _seedUnbaked = false;
  bool busy = false;
  bool _quadTouched = false; // الموظف حدد الإطار بنفسه: القص التلقائي المتأخر ميلمسوش
  // القص الذكي مكانش متأكد من الحواف فساب الصورة كاملة: سطر تنبيه (مبيمنعش أي حاجة) لحد ما يعدّل بإيده
  bool _edgeUnsure = false;
  ui.Image? view; // نسخة خفيفة للعرض بس (بعد التدوير 90)
  int _viewGen = 0;
  bool _receiptQuality = false;
  bool _detailPreview = false;
  // معاينة ورقة البيانات (الباتش): للعرض بس — الإخفاء مش بيتحفظ ولا بيأثر على الصورة اللي هتتبعت
  ui.Image? _tagImg;
  bool _tagShown = true;
  List<double>? _lastBot;
  Timer? _detailTimer;
  ui.Image? cleaned; // نسخة منضّفة للمعاينة لما الفلتر من فلاتر الإيصال
  // النسخة المنضّفة المعروضة اتعملت بأي وضع تنضيف: 0 إيصال، 1 حراري باهت، 2 تنضيف بس
  int _cleanedMode = 0;
  int _cleanGen = 0;
  double sharp = 0; // حدة يدوية 0..1
  // «فلتر منطقة»: مناطق مستطيلة بإعداداتها، والمختارة دلوقتي (-1 = مفيش)
  List<LocalAdjust> areas = [];
  int _selArea = -1;
  int _areaDrag = -1; // 0..3 زوايا المنطقة، 4 تحريكها، 5 رسم منطقة جديدة
  Offset _areaAnchor = Offset.zero;
  ui.Image? _localImg; // معاينة بعد تطبيق المناطق على الصورة المعروضة
  ui.Image? _localBase;
  int _localGen = 0;
  Timer? _localTimer;
  // «كتابة»: خطوط قلم الإصبع (ملحوظة/توقيع) فوق الصفحة، والتراجع بيشملها
  List<InkStroke> ink = [];
  int _inkColor = 0xFF0A2A8A; // أزرق قلم
  double _inkWidth = 0.006;
  bool _inkDrawing = false;
  List<double>? levels; // مستويات التحسين التلقائي (بتتحسب مرة واحدة من نسخة مصغرة)
  ui.Image? sharpImg; // نسخة المعاينة بعد الحدة (بتتحدّث لما السلايدر يقف)
  ui.Image? _sharpBase; // الصورة اللي اتحسبت منها sharpImg
  int _sharpGen = 0;

  // تراجع/إعادة
  final List<_EditSnap> _hist = [];
  int _hi = -1;
  bool get _canUndo => _hi > 0;
  bool get _canRedo => _hi >= 0 && _hi < _hist.length - 1;
  bool _peek = false; // ضغط مطوّل على زر المقارنة = عرض الصورة الأصلية
  final Map<ScanFilter, List<double>> _favs = {};

  void _mark() {
    final sg = _sig();
    if (_hi >= 0 && _hist[_hi].sig == sg) return;
    _hist.removeRange(_hi + 1, _hist.length);
    _hist.add(_EditSnap(List.of(quad), turns, angle, filter, contrast, brightness, sharp, sg,
        [for (final a in areas) a.copy()], [for (final st in ink) st.copy()]));
    if (_hist.length > 40) _hist.removeAt(0);
    _hi = _hist.length - 1;
    if (mounted) setState(() {});
  }

  void _restore(_EditSnap s) {
    final turnsChanged = s.turns != turns;
    final filterChanged = s.filter != filter;
    setState(() {
      quad = List.of(s.quad);
      turns = s.turns;
      angle = s.angle;
      filter = s.filter;
      contrast = s.contrast;
      brightness = s.brightness;
      sharp = s.sharp;
      areas = [for (final a in s.areas) a.copy()];
      ink = [for (final st in s.ink) st.copy()];
      if (_selArea >= areas.length) _selArea = areas.length - 1;
    });
    _makeLocal();
    if (turnsChanged) {
      _loadView();
    } else if (filterChanged) {
      _afterFilter(s.filter);
    } else {
      _resharp();
    }
  }

  void _undo() {
    if (!_canUndo) return;
    _hi--;
    _restore(_hist[_hi]);
  }

  void _redo() {
    if (!_canRedo) return;
    _hi++;
    _restore(_hist[_hi]);
  }

  Future<void> _loadFavs() async {
    for (final f in ScanFilter.values) {
      final v = await Store.favOf(f);
      if (v != null) _favs[f] = v;
    }
  }

  Future<void> _toggleFav(bool isFav) async {
    final f = filter;
    if (isFav) {
      await Store.setFav(f, null);
      _favs.remove(f);
    } else {
      final v = [contrast, brightness, sharp];
      await Store.setFav(f, v);
      _favs[f] = v;
    }
    if (!mounted) return;
    setState(() {});
    snack(context, isFav ? 'اتمسح الإعداد المفضل' : 'اتحفظ الإعداد المفضل لفلتر ${kFilterLabels[f]}');
  }

  Widget _favBtn() {
    final fv = _favs[filter];
    final isFav = fv != null &&
        (fv[0] - contrast).abs() < 0.001 &&
        (fv[1] - brightness).abs() < 0.001 &&
        (fv[2] - sharp).abs() < 0.001;
    return IconButton(
      visualDensity: VisualDensity.compact,
      tooltip: isFav ? 'مسح الإعداد المفضل' : 'حفظ السطوع والتباين والحدة كإعداد مفضل للفلتر ده',
      icon: Icon(isFav ? Icons.star_rounded : Icons.star_border_rounded, size: 22),
      onPressed: busy ? null : () => _toggleFav(isFav),
    );
  }

  Widget _peekBtn() => Listener(
        onPointerDown: busy ? null : (_) => setState(() => _peek = true),
        onPointerUp: (_) {
          if (_peek) setState(() => _peek = false);
        },
        onPointerCancel: (_) {
          if (_peek) setState(() => _peek = false);
        },
        child: Tooltip(
          message: 'اضغط مطوّلاً لرؤية الأصل (قبل التحسين)',
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.compare_rounded, color: _peek ? kAccent : null),
              Text(_peek ? 'الأصل' : 'قبل/بعد',
                  style: TextStyle(fontSize: 9.5, color: _peek ? kAccent : null)),
            ]),
          ),
        ),
      );

  /// وضع التنضيف: 0 إيصال، 1 حراري، 2 تنضيف، 3 فوتوكوبي مستقل.
  static int _cleanModeOf(ScanFilter f) => f == ScanFilter.clean
      ? 2
      : (f == ScanFilter.receiptBw
          ? 3
          : (f == ScanFilter.sheetAuto ? 4 : (usesThermalClean(f) ? 1 : 0)));
  bool get _cleanReady =>
      isCleanFilter(filter) && cleaned != null && _cleanedMode == _cleanModeOf(filter);
  ui.Image get _base => _cleanReady ? cleaned! : view!;
  ui.Image get _shownNow => _peek ? view! : _shown;

  ui.Image get _shown {
    final b = _base;
    if (areas.isNotEmpty && _localImg != null && identical(_localBase, b)) return _localImg!;
    return (effSharpness(filter, sharp) > 0 && sharpImg != null && identical(_sharpBase, b))
        ? sharpImg!
        : b;
  }

  /// معاينة «فلتر منطقة» على الصورة المعروضة (بعد الفلتر العام) في Isolate.
  /// الأصل مبيتلمسش؛ الحفظ بيرسم من الأصل بنفس الوظيفة. قبل/بعد = زر المقارنة.
  void _makeLocal({bool debounce = false}) {
    _localTimer?.cancel();
    if (debounce) {
      _localTimer = Timer(const Duration(milliseconds: 140), () => _makeLocal());
      return;
    }
    final gen = ++_localGen;
    if (areas.isEmpty || view == null) {
      final old = _localImg;
      if (old != null && mounted) {
        setState(() {
          _localImg = null;
          _localBase = null;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
      return;
    }
    final b = _base;
    final snapshot = [for (final a in areas) a.encode()];
    () async {
      try {
        final bd = await b.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (bd == null || !mounted || gen != _localGen) return;
        final rgba = await compute(localAdjustJob, <String, dynamic>{
          'src': _bytesOf(bd),
          'sw': b.width,
          'sh': b.height,
          'ow': b.width,
          'oh': b.height,
          'theta': 0.0,
          'h': _homography([
            Offset.zero,
            Offset(b.width.toDouble(), 0),
            Offset(b.width.toDouble(), b.height.toDouble()),
            Offset(0, b.height.toDouble()),
          ]),
          'areas': snapshot,
        });
        final img = await _imageFromRgba(rgba, b.width, b.height);
        if (!mounted || gen != _localGen || !identical(b, _base)) {
          img.dispose();
          return;
        }
        final old = _localImg;
        setState(() {
          _localImg = img;
          _localBase = b;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
      } catch (e, st) {
        AppLog.e('editor.localPreview', e, st);
      }
    }();
  }

  @override
  void initState() {
    super.initState();
    _init();
    if (widget.tagPreview != null) unawaited(_loadTagPreview());
  }

  Future<void> _loadTagPreview() async {
    try {
      final v = (await SharedPreferences.getInstance()).getString('lastBot_b')?.split(',');
      if (v != null && v.length == 3) {
        final a = double.tryParse(v[0]), b = double.tryParse(v[1]), c = double.tryParse(v[2]);
        if (a != null && b != null && c != null && a.isFinite && b.isFinite && c.isFinite) _lastBot = [a, b, c];
      }
      final im = await decodeImage(widget.tagPreview!.png);
      if (!mounted) {
        im.dispose();
        return;
      }
      setState(() => _tagImg = im);
    } catch (e, st) {
      AppLog.e('editor.tagPreview', e, st);
    }
  }

  /// الورقة فوق الصورة في المعاينة: مكانها محسوب على مستطيل القص (تقريباً زي الصورة بعد التعديل).
  List<Widget> _tagOverlay(Size s, Offset pan) {
    final ti = _tagImg, t = widget.tagPreview;
    if (ti == null || t == null || !_tagShown) return const [];
    var l = double.infinity, tp = double.infinity, r = -double.infinity, b = -double.infinity;
    for (final p in quad) {
      final x = p.dx * s.width * _zm + pan.dx, y = p.dy * s.height * _zm + pan.dy;
      l = math.min(l, x);
      r = math.max(r, x);
      tp = math.min(tp, y);
      b = math.max(b, y);
    }
    final rw = r - l, rh = b - tp;
    if (rw < 8 || rh < 8) return const [];
    final pos = editorTagPos(t, rh / rw, keep: widget.tagKeep, lastBot: _lastBot);
    final tw = pos.s * rw, th = tw * t.h / t.w;
    return [Positioned(
      left: l + pos.cx * rw - tw / 2,
      top: tp + pos.cy * rw - th / 2,
      width: tw,
      height: th,
      child: IgnorePointer(child: RawImage(image: ti, fit: BoxFit.fill, filterQuality: FilterQuality.medium)),
    )];
  }

  /// زرار «الورقة ظاهرة / مخفية» (معاينة بس).
  Widget _tagChip() {
    final on = _tagShown;
    return Material(
      color: on ? Colors.black.withValues(alpha: 0.72) : kAccent,
      shape: StadiumBorder(side: BorderSide(color: kAccent, width: 1.5)),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: () {
          HapticFeedback.selectionClick();
          setState(() => _tagShown = !on);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(on ? Icons.visibility_rounded : Icons.visibility_off_rounded,
                size: 17, color: on ? kAccent : pal.onAccent),
            const SizedBox(width: 6),
            Text(on ? 'الورقة ظاهرة' : 'الورقة مخفية',
                style: TextStyle(
                    fontSize: 13, fontWeight: FontWeight.bold, color: on ? kAccent : pal.onAccent)),
          ]),
        ),
      ),
    );
  }

  /// سطر «مش متأكد من الحواف»: القص الذكي ساب الصورة كاملة. للتنبيه بس، ودوسة عليه تقفله.
  Widget _edgeHint() => Material(
        color: Colors.black.withValues(alpha: 0.78),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12), side: BorderSide(color: kAccent, width: 1.2)),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => setState(() => _edgeUnsure = false),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(children: [
              Icon(Icons.crop_free_rounded, size: 18, color: kAccent),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('مش متأكد من الحواف — سيبت الصورة كاملة، اظبطها بإيدك',
                    style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
              ),
              const Icon(Icons.close_rounded, size: 16, color: Colors.white70),
            ]),
          ),
        ),
      );

  /// «الكل» / «باتش N»: بيقفل الشاشة دي ويفتح القص على الاختيار التاني (بعد تأكيد لو فيه تعديل مش متحفظ).
  Future<void> _pickScope(int i) async {
    if (i == widget.cropScope || busy) return;
    if (_sig() != _sig0) {
      final go = await askYesNo(context, 'تسيب التعديل ده؟',
          'التعديل اللي عملته هنا لسه ماتحفظش وهيتلغي. علشان تحفظه دوس ✓ الأول.',
          yes: 'كمّل من غير حفظ', no: 'لا');
      if (!go || !mounted) return;
    }
    Navigator.pop(context, '$kCropScope$i');
  }

  /// «قص الأبيض»: الإطار بيتحط على الجزء اللي فيه كتابة/ورق ويشيل الأبيض الفاضي حواليه.
  Future<void> _trimWhite() async {
    final v = view;
    if (v == null || busy) return;
    setState(() => busy = true);
    try {
      final bd = await v.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null || !mounted) return;
      final r = whiteTrimRect(_bytesOf(bd), v.width, v.height);
      if (!mounted) return;
      if (r == null) {
        snack(context, 'مفيش أطراف بيضا فاضية تتقص');
        return;
      }
      HapticFeedback.selectionClick();
      setState(() {
        _quadTouched = true;
        angle = 0;
        quad = [Offset(r[0], r[1]), Offset(r[2], r[1]), Offset(r[2], r[3]), Offset(r[0], r[3])];
      });
      _mark();
    } catch (e, st) {
      AppLog.e('editor.trimWhite', e, st);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    _detailTimer?.cancel();
    _localTimer?.cancel();
    _localImg?.dispose();
    _tagImg?.dispose();
    view?.dispose();
    cleaned?.dispose();
    sharpImg?.dispose();
    super.dispose();
  }

  Future<void> _makeClean() async {
    final v = view;
    if (v == null) return;
    final gen = ++_cleanGen;
    final th = usesThermalClean(filter);
    try {
      final c = await cleanUiImage(v, thermal: th, plain: filter == ScanFilter.clean,
          photocopy: filter == ScanFilter.receiptBw, sheet: filter == ScanFilter.sheetAuto);
      if (!mounted || gen != _cleanGen || view != v) {
        c.dispose();
        return;
      }
      final old = cleaned;
      setState(() {
        cleaned = c;
        _cleanedMode = _cleanModeOf(filter);
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
      _resharp();
      _makeLocal();
    } catch (e, st) {
      AppLog.e('_makeClean', e, st);
    }
  }

  /// نسخة معاينة الحدة: بتتحسب على الصورة المعروضة في Isolate، ولما السلايدر يقف بس (مش مع كل حركة).
  Future<void> _resharp() async {
    final v = view;
    if (v == null) return;
    final k = effSharpness(filter, sharp);
    final gen = ++_sharpGen;
    if (k <= 0) {
      final old = sharpImg;
      if (old != null && mounted) {
        setState(() {
          sharpImg = null;
          _sharpBase = null;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
      return;
    }
    final b = _base;
    try {
      final bd = await b.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) return;
      final rgba = await compute(_sharpenJob,
          <String, dynamic>{'src': _bytesOf(bd), 'w': b.width, 'h': b.height, 'k': k});
      final img = await _imageFromRgba(rgba, b.width, b.height);
      if (!mounted || gen != _sharpGen || !identical(b, _base)) {
        img.dispose();
        return;
      }
      final old = sharpImg;
      setState(() {
        sharpImg = img;
        _sharpBase = b;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
    } catch (e, st) {
      AppLog.e('_resharp', e, st);
    }
  }

  /// مصفوفة المعاينة: لحد ما النسخة المنضّفة تجهز بنعرض الصورة من غير فلتر الإيصال (عشان مايظهرش أسود فجأة).
  List<double> _matrixNow() => (_peek || (isCleanFilter(filter) && !_cleanReady))
      ? editMatrix(ScanFilter.original, 0, 0)
      : editMatrix(filter, contrast, brightness, levels);

  Future<void> _makeLevels() async {
    final p = src;
    if (p == null) return;
    try {
      final lv = await autoLevelsOf(await File(p).readAsBytes());
      if (!mounted || lv == null) return;
      setState(() => levels = lv);
    } catch (e, st) {
      AppLog.e('_makeLevels', e, st);
    }
  }

  bool _automaticFilter = false;
  int _filterChoiceGen = 0;
  void _onFilter(ScanFilter f, {bool autoChosen = false}) {
    final gen = ++_filterChoiceGen;
    if (f == ScanFilter.adaptive) {
      final path = src;
      if (path == null) return;
      unawaited(resolveImageFilter(path).then((chosen) {
        if (!mounted || busy || gen != _filterChoiceGen) return;
        _onFilter(chosen, autoChosen: true);
        snack(context, 'اختيار تلقائي: ${kFilterLabels[chosen]}، تقدر تغيّره بإيدك');
      }));
      return;
    }
    setState(() {
      _automaticFilter = autoChosen;
      filter = f;
      final fv = _favs[f]; // الإعداد المفضل للفلتر (لو محفوظ)
      if (fv != null) {
        contrast = fv[0];
        brightness = fv[1];
        sharp = fv[2];
      }
      if (f == ScanFilter.sharpen && sharp < 0.7) sharp = 0.7;
    });
    _afterFilter(f);
    _mark();
  }

  void _afterFilter(ScanFilter f) {
    if (isCleanFilter(f)) {
      if (cleaned == null || _cleanedMode != _cleanModeOf(f)) {
        _makeClean();
      } else {
        _resharp();
      }
    } else {
      _resharp();
      if (f == ScanFilter.auto && levels == null) _makeLevels();
    }
  }

  // Do not decode a large preview on entry or on every pinch frame.
  // Upgrade only after a receipt zoom gesture finishes, at most once per editor.
  void _requestDetailPreview() {
    if (!_receiptQuality || _detailPreview || _zm < 1.4 || busy) return;
    _detailTimer?.cancel();
    _detailTimer = Timer(const Duration(milliseconds: 250), () {
      if (!mounted || busy || _zm < 1.4 || _detailPreview) return;
      _detailPreview = true;
      unawaited(_loadView());
    });
  }

  Future<void> _loadView({Uint8List? preloadedBytes}) async {
    final gen = ++_viewGen;
    try {
      final lite = await Store.perfMode() == PerfMode.lite;
      final raw = preloadedBytes ?? await File(src!).readAsBytes();
      int? previewWidth = lite ? 700 : 1200;
      if (_detailPreview && _receiptQuality) {
        final sz = await imageSize(raw);
        final limit = lite ? 1800 : 3200;
        final longest = math.max(sz.w, sz.h);
        previewWidth = longest > limit ? math.max(1, (sz.w * limit / longest).round()) : null;
      }
      final img = await decodeImage(raw, maxWidth: previewWidth);
      AppLog.i('preview detail=$_detailPreview ${img.width}x${img.height}');
      final baseAspect = img.height / img.width;
      final r = await _rotateUi(img, turns);
      if (!mounted || gen != _viewGen) {
        r.dispose();
        return;
      }
      final old = view;
      final oldClean = cleaned;
      setState(() {
        aspect ??= baseAspect;
        view = r;
        cleaned = null;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        old?.dispose();
        oldClean?.dispose();
      });
      if (isCleanFilter(filter)) {
        _makeClean();
      } else {
        _resharp();
      }
      _makeLocal();
      if (filter == ScanFilter.auto && levels == null) _makeLevels();
      _mark();
    } catch (e, st) {
      AppLog.e('_loadView', e, st);
      if (mounted) {
        snack(context, 'تعذر فتح الصورة');
        Navigator.pop(context);
      }
    }
  }

  Future<void> _init() async {
    try {
      AppLog.i('editor open');
      unawaited(_loadFavs()); // متوقفش فتح الصورة عشان قراءة المفضلة
      final hot = _takeHotBytes(widget.path);
      final base = File(Store.baseOf(widget.path));
      final s = await base.exists() ? base.path : widget.path;
      final e = await Store.editOf(widget.path);
      _receiptQuality = await Store.qualityProfile(widget.path) != null;
      if (!mounted) return;
      if (e != null) {
        // لو الصورة الحالية والنسخة الأصلية نفس البايتس: الفلتر متسجّل بس مش مرسوم على الملف لسه.
        final bf = File(Store.baseOf(widget.path));
        if (await Store.editPending(widget.path) ||
            (await bf.exists() && await _sameFileBytes(widget.path, bf.path))) {
          _seedUnbaked = true;
        }
        if (!mounted) return;
      }
      src = s;
      if (e == null && !await Store.enhanced(widget.path) &&
          await Store.filter() == ScanFilter.adaptive) {
        _automaticFilter = true;
        _seedUnbaked = true; // automatic preview must be baked even with no touch
        filter = await resolveImageFilter(s);
        if (!mounted) return;
      }
      if (e != null) {
        turns = e.turns;
        angle = e.angle;
        _automaticFilter = e.filter == ScanFilter.adaptive;
        filter = _automaticFilter ? await resolveImageFilter(s) : e.filter;
        contrast = e.contrast;
        brightness = e.brightness;
        sharp = e.sharp;
        levels = e.levels;
        areas = [for (final a in e.areas) a.copy()];
        ink = [for (final st in e.ink) st.copy()];
        _selArea = areas.isEmpty ? -1 : 0;
        if (e.quad != null && _quadConvex(e.quad!)) quad = List.of(e.quad!);
      }
      if ((e == null || e.quad == null) && _lastScanManual) {
        final live = widget.canRetake ? _shotQuad : null;
        _shotQuad = null;
        if (live != null && live.length == 4 && _quadConvex(live) && turns == 0) {
          quad = List.of(live); // اقتراح فوري جاهز من أول فريم
        }
      }
      await _loadView(preloadedBytes: hot);
      _sig0 = _sig();
      AppLog.i('editor view loaded');
      WidgetsBinding.instance.addPostFrameCallback((_) => AppLog.i('editor first frame'));
      if (mounted && (e == null || e.quad == null) && _lastScanManual) {
        if (!_quadFull()) {
          unawaited(_refineQuad());
        } else {
          unawaited(_auto(silent: true));
        }
      }
    } catch (e, st) {
      AppLog.e('_init', e, st);
      if (mounted) {
        snack(context, 'تعذر فتح الصورة');
        Navigator.pop(context);
      }
    }
  }

  // ---------- اللمس ----------

  String _sig() =>
      '${quad.map((o) => '${o.dx.toStringAsFixed(4)},${o.dy.toStringAsFixed(4)}').join(';')}|$turns|${angle.toStringAsFixed(2)}|${filter.name}|${contrast.toStringAsFixed(2)}|${brightness.toStringAsFixed(2)}|${sharp.toStringAsFixed(2)}|${areas.map((a) => a.encode().map((v) => v.toStringAsFixed(3)).join(',')).join(';')}|ink:${jsonEncode([for (final st in ink) st.encode()])}';

  bool _quadFull() {
    for (var i = 0; i < 4; i++) {
      if ((quad[i] - _full[i]).distance > 0.002) return false;
    }
    return true;
  }

  /// انتقال لصفحة تانية (dir: next / prev) مع حفظ التعديل الحالي لو اتغيّر.
  Future<void> _nav(String dir) async {
    if (busy || widget.pageCount <= 0 || aspect == null) return;
    if (dir == 'prev' && widget.pageIndex <= 0) return;
    if (_sig() == _sig0 && !_seedUnbaked) {
      Navigator.pop(context, '$kNavPrefix|$dir|${widget.path}');
      return;
    }
    await _apply(nav: dir);
  }

  Future<void> _confirmDelete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('حذف الصفحة؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('حذف')),
        ],
      ),
    );
    if (ok == true && mounted) Navigator.pop(context, kDelete);
  }

  Offset _clampPan(Offset p, Size s) => Offset(
        p.dx.clamp(s.width - s.width * _zm, 0.0).toDouble(),
        p.dy.clamp(s.height - s.height * _zm, 0.0).toDouble(),
      );

  /// p: إحداثيات على الشاشة (جوه منطقة العرض).
  void _down(Offset p, Size s) {
    final pan = _clampPan(_pan, s);
    final pts = [
      for (final q in quad) Offset(q.dx * s.width * _zm + pan.dx, q.dy * s.height * _zm + pan.dy)
    ];
    var best = -1;
    var bd = 44.0;
    for (var i = 0; i < 4; i++) {
      final d = (pts[i] - p).distance;
      if (d < bd) {
        bd = d;
        best = i;
      }
    }
    if (best == -1) {
      bd = 34.0;
      for (var i = 0; i < 4; i++) {
        final d = ((pts[i] + pts[(i + 1) % 4]) / 2 - p).distance;
        if (d < bd) {
          bd = d;
          best = 4 + i;
        }
      }
    }
    if (best == -1 && _inside(p, pts)) best = 8;
    if (best != -1) _quadTouched = true;
    setState(() => drag = best);
  }

  bool _inside(Offset p, List<Offset> v) {
    var c = false;
    for (var i = 0, j = v.length - 1; i < v.length; j = i++) {
      if (((v[i].dy > p.dy) != (v[j].dy > p.dy)) &&
          (p.dx < (v[j].dx - v[i].dx) * (p.dy - v[i].dy) / (v[j].dy - v[i].dy) + v[i].dx)) {
        c = !c;
      }
    }
    return c;
  }

  void _move(Offset delta, Size s) {
    if (drag < 0) return;
    final idx = drag < 4
        ? <int>[drag]
        : drag < 8
            ? <int>[drag - 4, (drag - 3) % 4]
            : <int>[0, 1, 2, 3];
    var dx = delta.dx / s.width, dy = delta.dy / s.height;
    for (final i in idx) {
      dx = dx.clamp(-quad[i].dx, 1 - quad[i].dx).toDouble();
      dy = dy.clamp(-quad[i].dy, 1 - quad[i].dy).toDouble();
    }
    final q = List.of(quad);
    for (final i in idx) {
      q[i] = q[i] + Offset(dx, dy);
    }
    setState(() => quad = q);
  }

  Offset _toImg(Offset p, Size s) {
    final pan = _clampPan(_pan, s);
    return Offset(((p.dx - pan.dx) / _zm / s.width).clamp(0.0, 1.0).toDouble(),
        ((p.dy - pan.dy) / _zm / s.height).clamp(0.0, 1.0).toDouble());
  }

  /// بداية لمس في تبويب «فلتر منطقة»: زاوية منطقة مختارة ← تحريكها ← اختيار منطقة
  /// تانية وتحريكها ← رسم منطقة جديدة بالسحب. مفيش حاجة بتتمنع، والتراجع موجود.
  void _areaDown(Offset p, Size s) {
    final n = _toImg(p, s);
    final pan = _clampPan(_pan, s);
    Offset px(double x, double y) => Offset(x * s.width * _zm + pan.dx, y * s.height * _zm + pan.dy);
    if (_selArea >= 0 && _selArea < areas.length) {
      final a = areas[_selArea];
      final corners = [px(a.l, a.t), px(a.r, a.t), px(a.r, a.b), px(a.l, a.b)];
      for (var i = 0; i < 4; i++) {
        if ((corners[i] - p).distance < 44) {
          setState(() => _areaDrag = i);
          return;
        }
      }
    }
    for (var i = areas.length - 1; i >= 0; i--) {
      final a = areas[i];
      if (n.dx >= a.l && n.dx <= a.r && n.dy >= a.t && n.dy <= a.b) {
        setState(() {
          _selArea = i;
          _areaDrag = 4;
        });
        return;
      }
    }
    if (areas.length >= 8) {
      snack(context, 'أقصى عدد مناطق ٨ — امسح منطقة الأول');
      setState(() => _areaDrag = -1);
      return;
    }
    setState(() {
      areas = [...areas, LocalAdjust(n.dx, n.dy, n.dx, n.dy)];
      _selArea = areas.length - 1;
      _areaAnchor = n;
      _areaDrag = 5;
    });
  }

  void _areaMove(Offset delta, Size s) {
    if (_areaDrag < 0 || _selArea < 0 || _selArea >= areas.length) return;
    final a = areas[_selArea];
    final dn = Offset(delta.dx / _zm / s.width, delta.dy / _zm / s.height);
    setState(() {
      if (_areaDrag == 5) {
        // رسم جديد: الركن التاني بيتبع الإصبع (بنحسبه من مكان اللمس الحالي في _ptrMove)
      } else if (_areaDrag == 4) {
        final w = a.r - a.l, h = a.b - a.t;
        a.l = (a.l + dn.dx).clamp(0.0, 1 - w).toDouble();
        a.t = (a.t + dn.dy).clamp(0.0, 1 - h).toDouble();
        a.r = a.l + w;
        a.b = a.t + h;
      } else {
        if (_areaDrag == 0 || _areaDrag == 3) {
          a.l = (a.l + dn.dx).clamp(0.0, a.r - 0.03).toDouble();
        } else {
          a.r = (a.r + dn.dx).clamp(a.l + 0.03, 1.0).toDouble();
        }
        if (_areaDrag < 2) {
          a.t = (a.t + dn.dy).clamp(0.0, a.b - 0.03).toDouble();
        } else {
          a.b = (a.b + dn.dy).clamp(a.t + 0.03, 1.0).toDouble();
        }
      }
    });
  }

  void _ptrDown(PointerDownEvent e, Offset origin, Size s) {
    final p = e.localPosition - origin;
    _ptrs[e.pointer] = p;
    if (_ptrs.length == 1) {
      _pinched = false;
      _movedFar = false;
      _downPos = p;
      _lastPtr = p;
      _downAt = DateTime.now();
      if (tab == 4 && !busy) {
        // قلم الإصبع: خط جديد من مكان اللمس
        _inkDrawing = true;
        _swipeOk = false;
        setState(() => ink = [...ink, InkStroke(_inkColor, _inkWidth, [_toImg(p, s)])]);
      } else if (tab == 3 && !busy) {
        _areaDown(p, s);
        _swipeOk = false;
      } else {
        _down(p, s);
        _swipeOk = widget.pageCount > 0 && !busy && _zm <= 1.001 && (drag == -1 || (drag == 8 && _quadFull()));
      }
    } else if (_ptrs.length == 2) {
      // إصبعين: تكبير/تصغير (وبنوقف سحب الزوايا والكتابة اللي بدأت)
      if (_inkDrawing) {
        _inkDrawing = false;
        setState(() => ink = ink.isEmpty ? ink : ink.sublist(0, ink.length - 1));
      }
      if (drag != -1) setState(() => drag = -1);
      if (_areaDrag != -1) setState(() => _areaDrag = -1);
      _pinched = true;
      final v = _ptrs.values.toList();
      _pinchD0 = math.max((v[0] - v[1]).distance, 1);
      _pinchZ0 = _zm;
      final mid = (v[0] + v[1]) / 2;
      final pan = _clampPan(_pan, s);
      _pinchFocalImg = Offset((mid.dx - pan.dx) / _zm, (mid.dy - pan.dy) / _zm);
    }
  }

  void _ptrMove(PointerMoveEvent e, Offset origin, Size s) {
    if (!_ptrs.containsKey(e.pointer)) return;
    final p = e.localPosition - origin;
    _ptrs[e.pointer] = p;
    if (_ptrs.length >= 2) {
      final v = _ptrs.values.toList();
      final mid = (v[0] + v[1]) / 2;
      final z = (_pinchZ0 * (v[0] - v[1]).distance / _pinchD0).clamp(1.0, _maxZoom).toDouble();
      setState(() {
        _zm = z;
        _pan = _clampPan(Offset(mid.dx - _pinchFocalImg.dx * z, mid.dy - _pinchFocalImg.dy * z), s);
      });
      return;
    }
    final delta = p - _lastPtr;
    _lastPtr = p;
    if ((p - _downPos).distance > 12) _movedFar = true;
    if (tab == 4 && _inkDrawing && ink.isNotEmpty) {
      final n = _toImg(p, s);
      final pts = ink.last.points;
      if (pts.isEmpty || (n - pts.last).distance > 0.0015) {
        setState(() => pts.add(n));
      }
      return;
    }
    if (_pinched) {
      // آخر إصبع بعد القرصة: بيحرك الصورة بس
      if (_zm > 1.001) setState(() => _pan = _clampPan(_pan + delta, s));
      return;
    }
    if (tab == 3 && _areaDrag >= 0) {
      if (_areaDrag == 5 && _selArea >= 0 && _selArea < areas.length) {
        final n = _toImg(p, s);
        setState(() {
          final a = areas[_selArea];
          a.l = math.min(_areaAnchor.dx, n.dx);
          a.r = math.max(_areaAnchor.dx, n.dx);
          a.t = math.min(_areaAnchor.dy, n.dy);
          a.b = math.max(_areaAnchor.dy, n.dy);
        });
      } else {
        _areaMove(delta, s);
      }
      _makeLocal(debounce: true);
    } else if (drag >= 0 && drag < 8) {
      _move(delta / _zm, s);
    } else if (_zm > 1.001) {
      setState(() => _pan = _clampPan(_pan + delta, s)); // سحب الصورة وهي مكبّرة
    } else if (drag == 8) {
      _move(delta / _zm, s);
    }
  }

  void _ptrUp(PointerEvent e, Size s, {bool cancel = false}) {
    final lastP = _ptrs.remove(e.pointer);
    if (lastP == null) return;
    if (_ptrs.isNotEmpty) {
      _lastPtr = _ptrs.values.first;
      return;
    }
    if (_inkDrawing) {
      _inkDrawing = false;
      if (!cancel) _mark(); // كل خط خطوة تراجع لوحده
      return;
    }
    final wasDrag = drag;
    if (drag != -1) setState(() => drag = -1);
    if (tab == 3 && _areaDrag != -1) {
      // منطقة صغيرة قوي من نقرة عابرة: تتمسح لوحدها بدل ما تفضل نقطة
      if (_selArea >= 0 && _selArea < areas.length) {
        final a = areas[_selArea];
        if (a.r - a.l < 0.03 || a.b - a.t < 0.03) {
          setState(() {
            areas = [...areas]..removeAt(_selArea);
            _selArea = areas.isEmpty ? -1 : areas.length - 1;
          });
        }
      }
      setState(() => _areaDrag = -1);
      if (!cancel) {
        _mark();
        _makeLocal();
      }
      return;
    }
    if (wasDrag != -1 && !cancel) _mark();
    if (!cancel) _requestDetailPreview();
    if (cancel || _pinched) return;
    if (_swipeOk) {
      // سويب أفقي: يمين = الصفحة اللي بعدها (أو إضافة صورة)، شمال = اللي قبلها
      final d = lastP - _downPos;
      if (d.dx.abs() > 80 &&
          d.dx.abs() > d.dy.abs() * 2 &&
          DateTime.now().difference(_downAt).inMilliseconds < 900) {
        _nav(d.dx > 0 ? 'next' : 'prev');
        return;
      }
    }
    if (_movedFar) return;
    // نقرة سريعة: نقرتين ورا بعض = تكبير/رجوع
    final now = DateTime.now();
    if (now.difference(_downAt).inMilliseconds > 300) return;
    final onHandle = wasDrag >= 0 && wasDrag < 8;
    if (onHandle) return;
    final pos = _downPos;
    if (now.difference(_lastTapAt).inMilliseconds < 350 && (pos - _lastTapPos).distance < 40) {
      _lastTapAt = DateTime(2000);
      setState(() {
        if (_zm > 1.05) {
          _zm = 1;
          _pan = Offset.zero;
        } else {
          final pan = _clampPan(_pan, s);
          final fi = Offset((pos.dx - pan.dx) / _zm, (pos.dy - pan.dy) / _zm);
          _zm = 2.5;
          _pan = _clampPan(Offset(pos.dx - fi.dx * _zm, pos.dy - fi.dy * _zm), s);
        }
      });
    } else {
      _lastTapAt = now;
      _lastTapPos = pos;
    }
    _requestDetailPreview();
  }

  Offset? _focus(Size s) {
    if (drag < 0 || drag > 7) return null;
    final n = drag < 4 ? quad[drag] : (quad[drag - 4] + quad[(drag - 3) % 4]) / 2;
    return Offset(n.dx * s.width, n.dy * s.height);
  }

  // ---------- العرض ----------

  Widget _img(double w, double h) => view == null
      ? SizedBox(width: w, height: h)
      : CustomPaint(
          size: Size(w, h),
          painter: _ViewPainter(_shownNow, Size(w, h), angle * math.pi / 180,
              _matrixNow()),
        );

  /// عدسة مكبّرة بتظهر فوق الإصبع وقت سحب الزاوية.
  Widget _loupe(Offset f, Size s) {
    const d = 112.0, z = 2.6;
    final fx = f.dx * _zm + _clampPan(_pan, s).dx;
    final left = fx < s.width / 2 ? s.width - d - 6 : 6.0;
    return Positioned(
      left: left,
      top: 6,
      width: d,
      height: d,
      child: IgnorePointer(
        child: Container(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 3),
            boxShadow: const [BoxShadow(blurRadius: 6, color: Colors.black45)],
          ),
          child: ClipOval(
            child: Stack(children: [
              if (view != null)
                CustomPaint(
                  size: const Size(d, d),
                  painter: _ViewPainter(_shownNow, s, angle * math.pi / 180,
                      _matrixNow(),
                      focus: f, zoom: z),
                ),
              const Center(child: Icon(Icons.add_rounded, size: 22, color: Colors.redAccent)),
            ]),
          ),
        ),
      ),
    );
  }

  /// تحسين هادي للإطار بعد ما الاقتراح الفوري ظهر: من غير مؤشر انتظار، ومبيلمسش لو الموظف عدّل بإيده.
  Future<void> _refineQuad() async {
    try {
      final q = await detectDocQuad(src!);
      if (!mounted || _quadTouched) return;
      if (q == null) {
        if (autoCropMode == 0 && _quadFull()) setState(() => _edgeUnsure = true);
        return;
      }
      var r = q;
      for (var i = 0; i < turns; i++) {
        r = _turnCw(r);
      }
      setState(() => quad = r);
      _mark();
    } catch (e, st) {
      AppLog.e('_refineQuad', e, st);
    }
  }

  Future<void> _auto({bool silent = false}) async {
    if (!silent) _quadTouched = false;
    if (!silent) setState(() => busy = true);
    try {
      final q = await detectDocQuad(src!);
      if (!mounted) return;
      if (silent && _quadTouched) return;
      if (q == null) {
        if (silent && autoCropMode == 0 && _quadFull()) {
          setState(() => _edgeUnsure = true);
        } else {
          snack(context, 'حدود الإيصال مش واضحة. قرّب الورقة وخلي خلفيتها مختلفة، أو حدد الأركان بإيدك');
        }
      } else {
        var r = q;
        for (var i = 0; i < turns; i++) {
          r = _turnCw(r);
        }
        setState(() {
          _edgeUnsure = false;
          quad = r;
          angle = 0;
        });
        _mark();
      }
    } finally {
      if (mounted && !silent) setState(() => busy = false);
    }
  }

  Future<void> _apply({String? nav, bool all = false}) async {
    if (!_quadConvex(quad)) {
      snack(context, 'حدود القص متداخلة، عدّل الزوايا');
      return;
    }
    // مفيش أي تغيير من فتح الصفحة والفلتر متنفذ على الملف أصلاً: نرجّع الملف زي ما هو (من غير إعادة رسم أو ضغط)
    if (_sig() == _sig0 && !_seedUnbaked) {
      if (all) {
        final style =
            EditParams(filter: _automaticFilter ? ScanFilter.adaptive : filter, contrast: contrast, brightness: brightness, sharp: sharp);
        Navigator.pop(context, '$kAllPrefix|${style.encode()}|${widget.path}');
      } else {
        Navigator.pop(context, nav == null ? widget.path : '$kNavPrefix|$nav|${widget.path}');
      }
      return;
    }
    setState(() => busy = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('apply_safe') == true &&
          await Store.qualityProfile(widget.path) != null) {
        if (!mounted) return;
        final proceed = await askYesNo(context, 'حماية الذاكرة',
            'آخر تعديل اتوقف. الحفظ الآمن هيقلل دقة النسخة إلى 1400 بكسل، والأصل هيفضل محفوظ. نكمل؟',
            yes: 'حفظ آمن', no: 'إلغاء');
        if (!proceed || !mounted) return;
      }
      final ep = EditParams(
          quad: quad,
          turns: turns,
          angle: angle,
          filter: filter,
          contrast: contrast,
          brightness: brightness,
          sharp: sharp,
          levels: levels,
          areas: [for (final a in areas) a.copy()],
          ink: [for (final st in ink) st.copy()]);
      final np = await renderEditedPage(widget.path, widget.prefix, ep,
          allowSafeReceiptOutput: prefs.getBool('apply_safe') == true);
      if (mounted) {
        final style =
            EditParams(filter: _automaticFilter ? ScanFilter.adaptive : filter, contrast: contrast, brightness: brightness, sharp: sharp);
        Navigator.pop(
            context,
            all
                ? '$kAllPrefix|${style.encode()}|$np'
                : (nav == null ? np : '$kNavPrefix|$nav|$np'));
      }
    } catch (e, st) {
      AppLog.e('editor._apply', e, st);
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _confirmApplyAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('تطبيق على كل الصفحات'),
        content: const Text(
            'هيتطبق الفلتر والسطوع والتباين والحدة على كل الصفحات. القص والتدوير ومناطق «فلتر منطقة» بتاعة كل صفحة هيفضلوا زي ما هما.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('طبّق')),
        ],
      ),
    );
    if (ok == true && mounted) await _apply(all: true);
  }

  // ---------- لوحات التحكم ----------

  Widget _panel() {
    switch (tab) {
      case 0:
        final scopes = widget.cropScopes;
        return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          if (scopes.length > 1)
            SizedBox(
              height: 40,
              child: ListView(scrollDirection: Axis.horizontal, children: [
                for (var i = 0; i < scopes.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: ChoiceChip(
                      label: Text(scopes[i]),
                      selected: i == widget.cropScope,
                      onSelected: busy ? null : (_) => _pickScope(i),
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ]),
            )
          else
            const Text('اسحب الزوايا أو منتصف الحواف، واسحب جوه الإطار لتحريكه',
                textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: Colors.grey)),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: busy ? null : _auto,
                icon: const Icon(Icons.auto_fix_high_rounded),
                label: const Text('تلقائي'),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: busy ? null : _trimWhite,
                icon: const Icon(Icons.content_cut_rounded),
                label: const Text('قص الأبيض'),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: busy
                    ? null
                    : () {
                        HapticFeedback.selectionClick();
                        setState(() {
                          _quadTouched = true;
                          angle = 0;
                          quad = List.of(_full);
                        });
                        _mark();
                      },
                icon: const Icon(Icons.crop_free_rounded),
                label: const Text('الصورة كلها'),
              ),
            ),
          ]),
        ]);
      case 1:
        return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            IconButton.filledTonal(
              tooltip: 'لفّ يسار',
              icon: const Icon(Icons.rotate_left_rounded),
              onPressed: busy
                  ? null
                  : () => setState(() {
                        turns = (turns + 3) % 4;
                        quad = _turnCcw(quad);
                        areas = [for (final a in areas) a.turned(false)];
                        ink = [for (final st in ink) st.turned(false)];
                        _loadView();
                      }),
            ),
            const SizedBox(width: 16),
            IconButton.filledTonal(
              tooltip: 'لفّ يمين',
              icon: const Icon(Icons.rotate_right_rounded),
              onPressed: busy
                  ? null
                  : () => setState(() {
                        turns = (turns + 1) % 4;
                        quad = _turnCw(quad);
                        areas = [for (final a in areas) a.turned(true)];
                        ink = [for (final st in ink) st.turned(true)];
                        _loadView();
                      }),
            ),
          ]),
          Row(children: [
            const Icon(Icons.straighten_rounded),
            Expanded(
              child: Slider(
                value: angle,
                min: -20,
                max: 20,
                divisions: 80,
                label: '${angle.toStringAsFixed(1)}°',
                onChanged: busy ? null : (v) => setState(() => angle = v),
                onChangeEnd: busy ? null : (_) => _mark(),
              ),
            ),
            TextButton(
              onPressed: (busy || angle == 0)
                  ? null
                  : () {
                      setState(() => angle = 0);
                      _mark();
                    },
              child: const Text('0°'),
            ),
          ]),
        ]);
      case 4:
        Widget colorDot(int c, String label) => InkWell(
              onTap: busy ? null : () => setState(() => _inkColor = c),
              borderRadius: BorderRadius.circular(20),
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: Color(c),
                  shape: BoxShape.circle,
                  border: Border.all(
                      color: _inkColor == c ? kAccent : Colors.grey,
                      width: _inkColor == c ? 3 : 1),
                ),
                child: _inkColor == c
                    ? const Icon(Icons.check_rounded, color: Colors.white, size: 18)
                    : null,
              ),
            );
        return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          const Text('اكتب أو وقّع بصباعك على الصفحة — التراجع بيشيل خط خط',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: Colors.grey)),
          const SizedBox(height: 8),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            colorDot(0xFF0A2A8A, 'أزرق'),
            const SizedBox(width: 12),
            colorDot(0xFF111111, 'أسود'),
            const SizedBox(width: 12),
            colorDot(0xFFC62828, 'أحمر'),
            const SizedBox(width: 20),
            OutlinedButton.icon(
              onPressed: (busy || ink.isEmpty)
                  ? null
                  : () {
                      setState(() => ink = []);
                      _mark();
                    },
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              label: const Text('مسح الكتابة'),
            ),
          ]),
          Row(children: [
            const Icon(Icons.draw_rounded, size: 20),
            Expanded(
              child: Slider(
                value: _inkWidth,
                min: 0.002,
                max: 0.016,
                onChanged: busy ? null : (v) => setState(() => _inkWidth = v),
              ),
            ),
            const Text('سمك القلم', style: TextStyle(fontSize: 12)),
          ]),
        ]);
      case 3:
        final sel = (_selArea >= 0 && _selArea < areas.length) ? areas[_selArea] : null;
        Widget slider(String label, IconData icon, double v, double mn, double mx,
                void Function(double) set) =>
            Row(children: [
              SizedBox(width: 52, child: Text(label, style: const TextStyle(fontSize: 12))),
              Icon(icon, size: 18),
              Expanded(
                child: Slider(
                  value: v.clamp(mn, mx).toDouble(),
                  min: mn,
                  max: mx,
                  onChanged: (busy || sel == null)
                      ? null
                      : (x) {
                          setState(() => set(x));
                          _makeLocal(debounce: true);
                        },
                  onChangeEnd: (busy || sel == null)
                      ? null
                      : (_) {
                          _mark();
                          _makeLocal();
                        },
                ),
              ),
            ]);
        return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Row(children: [
            _peekBtn(),
            Expanded(
              child: Text(
                  sel == null
                      ? 'اسحب على الصورة حوالين الجزء اللي عايز تظبطه'
                      : 'منطقة ${_selArea + 1} من ${areas.length} — اسحبها أو اسحب زواياها',
                  style: const TextStyle(fontSize: 12, color: Colors.grey)),
            ),
            IconButton(
              tooltip: 'منطقة جديدة',
              icon: const Icon(Icons.add_box_outlined),
              onPressed: busy
                  ? null
                  : () {
                      if (areas.length >= 8) {
                        snack(context, 'أقصى عدد مناطق ٨ — امسح منطقة الأول');
                        return;
                      }
                      setState(() {
                        areas = [...areas, LocalAdjust(0.28, 0.32, 0.72, 0.68)];
                        _selArea = areas.length - 1;
                      });
                      _mark();
                      _makeLocal();
                    },
            ),
            IconButton(
              tooltip: 'مسح المنطقة المختارة',
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: (busy || sel == null)
                  ? null
                  : () {
                      setState(() {
                        areas = [...areas]..removeAt(_selArea);
                        _selArea = areas.isEmpty ? -1 : math.min(_selArea, areas.length - 1);
                      });
                      _mark();
                      _makeLocal();
                    },
            ),
          ]),
          if (areas.length > 1)
            SizedBox(
              height: 34,
              child: ListView(scrollDirection: Axis.horizontal, children: [
                for (var i = 0; i < areas.length; i++)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 6),
                    child: ChoiceChip(
                      label: Text('منطقة ${i + 1}'),
                      selected: i == _selArea,
                      visualDensity: VisualDensity.compact,
                      onSelected: busy ? null : (_) => setState(() => _selArea = i),
                    ),
                  ),
              ]),
            ),
          slider('إضاءة', Icons.brightness_6_rounded, sel?.brightness ?? 0, -1, 1,
              (x) => sel!.brightness = x),
          slider('تباين', Icons.contrast_rounded, sel?.contrast ?? 0, -0.5, 1,
              (x) => sel!.contrast = x),
          slider('حدة', Icons.deblur_rounded, sel?.sharp ?? 0, 0, 1, (x) => sel!.sharp = x),
        ]);
      default:
        return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Row(children: [
            _peekBtn(),
            Expanded(child: FilterBar(selected: filter, automaticChoice: _automaticFilter ? filter : null, onChanged: busy ? null : _onFilter)),
          ]),
          Row(children: [
            const Icon(Icons.brightness_6_rounded, size: 20),
            Expanded(
              child: Slider(
                value: brightness,
                min: -1,
                max: 1,
                onChanged: busy ? null : (v) => setState(() => brightness = v),
                onChangeEnd: busy ? null : (_) => _mark(),
              ),
            ),
            const Icon(Icons.contrast_rounded, size: 20),
            Expanded(
              child: Slider(
                value: contrast,
                min: -0.5,
                max: 1,
                onChanged: busy ? null : (v) => setState(() => contrast = v),
                onChangeEnd: busy ? null : (_) => _mark(),
              ),
            ),
            IconButton(
              tooltip: 'إعادة ضبط',
              icon: const Icon(Icons.restart_alt_rounded),
              onPressed: busy
                  ? null
                  : () {
                      setState(() {
                        brightness = 0;
                        contrast = 0;
                        sharp = 0;
                      });
                      _resharp();
                      _mark();
                    },
            ),
          ]),
          Row(children: [
            const Icon(Icons.deblur_rounded, size: 20),
            Expanded(
              child: Slider(
                value: sharp,
                min: 0,
                max: 1,
                onChanged: busy ? null : (v) => setState(() => sharp = v),
                onChangeEnd: busy
                    ? null
                    : (_) {
                        _resharp();
                        _mark();
                      },
              ),
            ),
            ActionChip(
              visualDensity: VisualDensity.compact,
              label: Text(sharp >= 0.5 ? 'وضوح ✓' : 'وضوح نص', style: const TextStyle(fontSize: 11)),
              onPressed: busy
                  ? null
                  : () {
                      setState(() => sharp = sharp >= 0.5 ? 0.0 : 0.6);
                      _resharp();
                      _mark();
                    },
            ),
            _favBtn(),
          ]),
        ]);
    }
  }

  Widget _barBtn(IconData i, String label, bool on, VoidCallback? onTap) {
    final col = on ? kAccent : Theme.of(context).colorScheme.onSurface;
    // كل زرار بياخد حتة متساوية من عرض الشريط، فزرار الصح يفضل باين
    // مهما زادت الأدوات أو ضاقت الشاشة
    return Expanded(
        child: InkResponse(
      onTap: onTap,
      radius: 36,
      child: SizedBox(
        width: double.infinity,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(i, color: onTap == null ? Colors.grey : col, size: 27),
          const SizedBox(height: 3),
          Text(label,
              maxLines: 1,
              softWrap: false,
              style: TextStyle(fontSize: 11, color: onTap == null ? Colors.grey : col)),
        ]),
      ),
        ));
  }

  Widget _pagerBtn(IconData i, VoidCallback? onTap) => InkResponse(
        onTap: onTap,
        radius: 26,
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: onTap == null ? Colors.black12 : Colors.black26,
          ),
          child: Icon(i, size: 24, color: onTap == null ? Colors.grey : null),
        ),
      );

  /// عداد الصفحات (زي كام اسكنر): < 1/3 >. السهم اليمين في آخر صفحة = إضافة صورة.
  Widget _pager() {
    final last = widget.pageIndex >= widget.pageCount - 1;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          _pagerBtn(Icons.chevron_left_rounded, (busy || widget.pageIndex <= 0) ? null : () => _nav('prev')),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Text('${widget.pageIndex + 1}/${widget.pageCount}',
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
          ),
          _pagerBtn(last ? Icons.add_a_photo_rounded : Icons.chevron_right_rounded, busy ? null : () => _nav('next')),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.tagPreview != null || widget.cropScopes.isNotEmpty ? 'اظبط الصورة' : 'تعديل الصورة'),
        actions: [
          IconButton(
            tooltip: 'تراجع',
            icon: const Icon(Icons.undo_rounded),
            onPressed: (busy || !_canUndo) ? null : _undo,
          ),
          IconButton(
            tooltip: 'إعادة',
            icon: const Icon(Icons.redo_rounded),
            onPressed: (busy || !_canRedo) ? null : _redo,
          ),
          if (widget.pageCount > 1)
            PopupMenuButton<String>(
              tooltip: 'المزيد',
              enabled: !busy,
              onSelected: (_) => _confirmApplyAll(),
              itemBuilder: (_) => const [
                PopupMenuItem<String>(value: 'all', child: Text('طبّق الفلتر على كل الصفحات')),
              ],
            ),
          if (widget.canDelete)
            IconButton(
              tooltip: 'حذف الصفحة',
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: busy ? null : _confirmDelete,
            ),
        ],
      ),
      body: (aspect == null || view == null)
          ? const Center(child: CircularProgressIndicator())
          : Column(children: [
              Expanded(
                child: Stack(children: [
                 Positioned.fill(child: Padding(
                  padding: EdgeInsets.zero,
                  child: LayoutBuilder(builder: (ctx, cons) {
                    const pad = 14.0;
                    final asp = turns.isOdd ? 1 / aspect! : aspect!;
                    final maxW = cons.maxWidth - 2 * pad, maxH = cons.maxHeight - 2 * pad;
                    var w = maxW, h = w * asp;
                    if (h > maxH) {
                      h = maxH;
                      w = h / asp;
                    }
                    final size = Size(w, h);
                    final focus = _focus(size);
                    final pan = _clampPan(_pan, size);
                    final zoomed = _zm > 1.001;
                    const origin = Offset(pad, pad);
                    return Center(
                      child: SizedBox(
                        width: w + 2 * pad,
                        height: h + 2 * pad,
                        child: Listener(
                          behavior: HitTestBehavior.opaque,
                          onPointerDown: (e) => _ptrDown(e, origin, size),
                          onPointerMove: (e) => _ptrMove(e, origin, size),
                          onPointerUp: (e) => _ptrUp(e, size),
                          onPointerCancel: (e) => _ptrUp(e, size, cancel: true),
                          child: Padding(
                            padding: const EdgeInsets.all(pad),
                            child: ClipRect(
                              clipBehavior: zoomed ? Clip.hardEdge : Clip.none,
                              child: Stack(children: [
                              Transform(
                                transform: Matrix4.translationValues(pan.dx, pan.dy, 0) *
                                    Matrix4.diagonal3Values(_zm, _zm, 1),
                                child: RepaintBoundary(child: _img(w, h)),
                              ),
                              ..._tagOverlay(size, pan),
                              if (ink.isNotEmpty)
                                Positioned.fill(
                                    child: IgnorePointer(
                                        child: CustomPaint(
                                            painter: _InkPainter(
                                                ink, _zm, pan, angle * math.pi / 180)))),
                              if (tab != 3 && tab != 4)
                                Positioned.fill(child: CustomPaint(painter: _QuadPainter(quad, _zm, pan))),
                              if (tab == 3 && areas.isNotEmpty)
                                Positioned.fill(
                                    child: IgnorePointer(
                                        child: CustomPaint(
                                            painter: _AreasPainter(areas, _selArea, _zm, pan)))),
                              if (focus != null) _loupe(focus, size),
                              if (zoomed)
                                Positioned(
                                  left: 6,
                                  bottom: 6,
                                  child: GestureDetector(
                                    onTap: () => setState(() {
                                      _zm = 1;
                                      _pan = Offset.zero;
                                    }),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                      decoration: BoxDecoration(
                                          color: Colors.black54, borderRadius: BorderRadius.circular(16)),
                                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                                        const Icon(Icons.zoom_out_map_rounded, size: 16, color: Colors.white),
                                        const SizedBox(width: 4),
                                        Text('×${_zm.toStringAsFixed(1)}',
                                            style: const TextStyle(color: Colors.white, fontSize: 12)),
                                      ]),
                                    ),
                                  ),
                                ),
                            ])),
                          ),
                        ),
                      ),
                    );
                  }),
                 )),
                 if (_tagImg != null) Positioned(top: 6, left: 8, child: _tagChip()),
                 if (_edgeUnsure && !_quadTouched && tab == 0)
                   Positioned(top: _tagImg != null ? 48 : 6, left: 8, right: 8, child: _edgeHint()),
                ]),
              ),
              if (widget.pageCount > 0) _pager(),
              SizedBox(
                height: tab == 3
                    ? (areas.length > 1 ? 238 : 204)
                    : (tab == 4
                        ? 140
                        : ((tab == 2 || (tab == 0 && widget.cropScopes.length > 1)) ? 150 : 112)),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: _panel(),
                ),
              ),
              SafeArea(
                top: false,
                child: Container(
                  width: double.infinity,
                  color: Colors.black12,
                  padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
                  child: Row(children: [
                    if (widget.canRetake)
                      _barBtn(Icons.cameraswitch_rounded, 'إعادة أخذ', false,
                          busy ? null : () => Navigator.pop(context, kRetake)),
                    _barBtn(Icons.rotate_left_rounded, 'يسار', tab == 1, busy
                        ? null
                        : () => setState(() {
                              tab = 1;
                              turns = (turns + 3) % 4;
                              quad = _turnCcw(quad);
                              areas = [for (final a in areas) a.turned(false)];
                              ink = [for (final st in ink) st.turned(false)];
                              _loadView();
                            })),
                    _barBtn(Icons.auto_awesome_rounded, 'فلتر', tab == 2, () => setState(() => tab = 2)),
                    _barBtn(Icons.crop_square_rounded, 'فلتر منطقة', tab == 3,
                        () => setState(() => tab = 3)),
                    _barBtn(Icons.crop_rounded, 'قص', tab == 0, () => setState(() => tab = 0)),
                    _barBtn(Icons.draw_rounded, 'كتابة', tab == 4, () => setState(() => tab = 4)),
                    InkResponse(
                      onTap: (busy || aspect == null) ? null : _apply,
                      radius: 40,
                      child: Container(
                        width: 68,
                        height: 46,
                        decoration: BoxDecoration(
                          color: kAccent,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: busy
                            ? Center(
                                child: SizedBox(
                                    width: 22,
                                    height: 22,
                                    child: CircularProgressIndicator(strokeWidth: 2.5, color: pal.onAccent)))
                            : Icon(Icons.check_rounded, color: pal.onAccent, size: 30),
                      ),
                    ),
                  ]),
                ),
              ),
            ]),
    );
  }
}

/// بيرسم الصورة (تدوير دقيق + ألوان) من غير ColorFiltered ولا Image.file، فالذاكرة قليلة.
/// لو focus موجود بيرسم عدسة مكبّرة حوالين النقطة دي.
class _ViewPainter extends CustomPainter {
  final ui.Image img;
  final Size box;
  final double angle; // راديان
  final List<double> m;
  final Offset? focus;
  final double zoom;
  _ViewPainter(this.img, this.box, this.angle, this.m, {this.focus, this.zoom = 1});

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    if (focus != null) {
      canvas.translate(size.width / 2 - focus!.dx * zoom, size.height / 2 - focus!.dy * zoom);
      canvas.scale(zoom);
    }
    final r = Offset.zero & box;
    canvas.clipRect(r);
    canvas.drawRect(
        r,
        Paint()
          ..color = Colors.white
          ..colorFilter = ColorFilter.matrix(m));
    canvas.translate(box.width / 2, box.height / 2);
    canvas.rotate(angle);
    canvas.translate(-box.width / 2, -box.height / 2);
    canvas.drawImageRect(
        img,
        Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
        r,
        Paint()
          ..colorFilter = ColorFilter.matrix(m)
          ..filterQuality = FilterQuality.medium);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ViewPainter o) =>
      !identical(o.img, img) ||
      o.box != box ||
      o.angle != angle ||
      o.focus != focus ||
      o.zoom != zoom ||
      !listEquals(o.m, m);
}

/// رسم مناطق «فلتر منطقة»: المختارة بلون التطبيق وبزوايا كبيرة للمس، والباقي أبيض خفيف.
class _AreasPainter extends CustomPainter {
  final List<LocalAdjust> areas;
  final int sel;
  final double zm;
  final Offset pan;
  _AreasPainter(this.areas, this.sel, this.zm, this.pan);

  @override
  void paint(Canvas canvas, Size s) {
    for (var i = 0; i < areas.length; i++) {
      final a = areas[i];
      final rect = Rect.fromLTRB(a.l * s.width * zm + pan.dx, a.t * s.height * zm + pan.dy,
          a.r * s.width * zm + pan.dx, a.b * s.height * zm + pan.dy);
      final on = i == sel;
      canvas.drawRect(
          rect,
          Paint()
            ..color = (on ? kAccent : Colors.white).withValues(alpha: on ? 0.14 : 0.06));
      canvas.drawRect(
          rect,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = on ? 2.5 : 1.5
            ..color = on ? kAccent : Colors.white70);
      // رقم المنطقة
      final tp = TextPainter(
        text: TextSpan(
            text: '${i + 1}',
            style: TextStyle(
                color: on ? kAccent : Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.bold)),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, rect.topLeft + const Offset(5, 3));
      if (on) {
        for (final c in [rect.topLeft, rect.topRight, rect.bottomRight, rect.bottomLeft]) {
          canvas.drawCircle(c, 11, Paint()..color = Colors.white);
          canvas.drawCircle(
              c,
              11,
              Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = 2.5
                ..color = kAccent);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_AreasPainter o) =>
      o.sel != sel ||
      o.zm != zm ||
      o.pan != pan ||
      o.areas.length != areas.length ||
      o.areas.toString() != areas.toString();
}


/// رسم خطوط الكتابة في معاينة المحرر (نفس تحويل الصورة: تكبير/تحريك
/// وبعدين التدوير الدقيق حوالين النص).
class _InkPainter extends CustomPainter {
  final List<InkStroke> strokes;
  final double zm;
  final Offset pan;
  final double angle;
  _InkPainter(this.strokes, this.zm, this.pan, this.angle);

  @override
  void paint(Canvas canvas, Size s) {
    canvas.save();
    canvas.translate(pan.dx, pan.dy);
    canvas.scale(zm);
    canvas.translate(s.width / 2, s.height / 2);
    canvas.rotate(angle);
    canvas.translate(-s.width / 2, -s.height / 2);
    for (final st in strokes) {
      final paint = Paint()
        ..color = Color(st.color)
        ..strokeWidth = st.width * math.max(s.width, s.height)
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      final path = Path();
      for (var i = 0; i < st.points.length; i++) {
        final px = Offset(st.points[i].dx * s.width, st.points[i].dy * s.height);
        i == 0 ? path.moveTo(px.dx, px.dy) : path.lineTo(px.dx, px.dy);
      }
      if (st.points.length == 1) {
        path.lineTo(st.points.first.dx * s.width + 0.1,
            st.points.first.dy * s.height);
      }
      canvas.drawPath(path, paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_InkPainter o) =>
      o.strokes != strokes || o.zm != zm || o.pan != pan || o.angle != angle;
}

class _QuadPainter extends CustomPainter {
  final List<Offset> q;
  final double zm;
  final Offset pan;
  _QuadPainter(this.q, [this.zm = 1, this.pan = Offset.zero]);

  @override
  void paint(Canvas canvas, Size s) {
    final pts = [for (final p in q) Offset(p.dx * s.width * zm + pan.dx, p.dy * s.height * zm + pan.dy)];
    final poly = Path()..addPolygon(pts, true);
    canvas.drawPath(
        Path.combine(PathOperation.difference, Path()..addRect(Offset.zero & s), poly),
        Paint()..color = Colors.black54);
    canvas.drawPath(
        poly,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = Colors.white);
    final fill = Paint()..color = Colors.white;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = pal.mid;
    for (var i = 0; i < 4; i++) {
      final m = (pts[i] + pts[(i + 1) % 4]) / 2;
      canvas.drawCircle(m, 7, fill);
      canvas.drawCircle(m, 7, ring);
    }
    for (final p in pts) {
      canvas.drawCircle(p, 11, fill);
      canvas.drawCircle(p, 11, ring);
    }
  }

  @override
  bool shouldRepaint(_QuadPainter o) => o.q != q || o.zm != zm || o.pan != pan;
}

// =====================================================================
//  معاينة ملف الـ PDF بعد إنشائه (كل الصفحات) + مشاركة PDF / صور
// =====================================================================

class PdfResultScreen extends StatefulWidget {
  final Session session;
  final File pdf;
  final List<String> imgs; // نفس ترتيب صفحات الـ PDF
  const PdfResultScreen({super.key, required this.session, required this.pdf, required this.imgs});
  @override
  State<PdfResultScreen> createState() => _PdfResultScreenState();
}

class _PdfResultScreenState extends State<PdfResultScreen> {
  late File _pdf = widget.pdf;
  int? _pdfBytes;
  bool _compressed = false;
  Tag? tag;
  final Set<String> noTags = {};
  bool busy = false;
  bool shared = false; // اتبعت PDF أو الصور فعلاً
  String? progress;

  @override
  void initState() {
    super.initState();
    _load();
  }

  String _fmtBytes(int b) {
    if (b >= 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(2)} MB';
    return '${(b / 1024).round()} KB';
  }

  Future<void> _load() async {
    try {
      final t = await receiptTag(1000, widget.session);
      final nts = <String>{};
      for (final x in widget.imgs) {
        if (await Store.tagHidden(x)) nts.add(x);
      }
      final sz = await _pdf.exists() ? await _pdf.length() : null;
      final isComp = false;
      if (!mounted) return;
      setState(() {
        tag = t;
        _pdfBytes = sz;
        _compressed = isComp;
        noTags
          ..clear()
          ..addAll(nts);
      });
    } catch (e, st) {
      AppLog.e('PdfResultScreen._load', e, st);
      if (mounted) snack(context, 'تعذر تجهيز المعاينة');
    }
  }

  Future<void> _compressNow() async {
    if (busy) return;
    if (!await askYesNo(context, 'إنشاء نسخة أصغر؟',
        'الأصل العالي الجودة هيفضل محفوظ. النسخة الأصغر ممكن تقلل وضوح الأرقام الصغيرة.',
        yes: 'نسخة أصغر', no: 'إلغاء')) return;
    if (!mounted) return;
    final before = _pdfBytes ?? 0;
    setState(() {
      busy = true;
      progress = '0/${widget.imgs.length}';
    });
    try {
      final f = await buildReceiptsPdf(widget.session, widget.imgs, forceCompact: true,
          onProgress: (d, t) {
        if (mounted) setState(() => progress = '$d/$t');
      });
      final after = await f.length();
      if (!mounted) return;
      setState(() {
        _pdf = f;
        _pdfBytes = after;
        _compressed = true;
      });
      snack(context,
          before > 0 ? 'اتضغط الملف من ${_fmtBytes(before)} إلى ${_fmtBytes(after)}' : 'اتعملت نسخة أصغر والأصل محفوظ');
    } catch (e) {
      if (mounted) snack(context, 'تعذر الضغط: ${errText(e)}');
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          progress = null;
        });
      }
    }
  }

  Future<void> _useOriginalPdf() async {
    if (busy) return;
    final bytes = await widget.pdf.length();
    if (!mounted) return;
    setState(() {
      _pdf = widget.pdf;
      _pdfBytes = bytes;
      _compressed = false;
    });
  }

  void _markShared(String how) {
    HapticFeedback.mediumImpact();
    unawaited(Store.addLog(widget.session, 'receipts', '${widget.imgs.length} صفحة - $how'));
    // R5: الإرسال اتأكد: الإيصالات بتتعلّم «اتبعت» على طول، حتى لو الموظف رجع بزرار الرجوع من غير «تم»
    unawaited(Store.afterPdfSent());
    if (!mounted) return;
    setState(() => shared = true);
    snack(context, 'اتبعت ✓ اضغط "تم" لما تخلص');
  }

  Future<void> _sharePdf() async {
    if (busy) return;
    final ok = await shareFiles(context, [_pdf.path]);
    if (ok) _markShared('PDF');
  }

  Future<void> _shareImages() async {
    if (busy) return;
    final n = widget.imgs.length;
    setState(() {
      busy = true;
      progress = '0/$n';
    });
    final files = <String>[];
    try {
      final dir = await getTemporaryDirectory();
      for (var i = 0; i < n; i++) {
        final bytes = await composeReceiptImage(widget.imgs[i], widget.session,
            pageLabel: '${i + 1} / $n');
        final f = File('${dir.path}/${widget.session.pdfName}_${i + 1}.jpg');
        await f.writeAsBytes(bytes, flush: true);
        files.add(f.path);
        if (mounted) setState(() => progress = '${i + 1}/$n');
      }
    } catch (e, st) {
      AppLog.e('PdfResultScreen._shareImages', e, st);
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
      files.clear();
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          progress = null;
        });
      }
    }
    if (files.isEmpty || !mounted) return;
    final ok = await shareFiles(context, files);
    if (ok) _markShared('صور');
  }

  Future<void> _done() async {
    await Store.afterPdfSent();
    if (mounted) Navigator.pop(context, true);
  }

  Widget _page(int i) {
    final path = widget.imgs[i];
    final show = !noTags.contains(path);
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text('صفحة ${i + 1} من ${widget.imgs.length}',
              style: const TextStyle(color: Colors.grey, fontSize: 12)),
        ),
        GestureDetector(
          onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => ZoomPage(
                      initialIndex: i,
                      pages: [
                        for (final p in widget.imgs)
                          ReceiptPreview(path: p, tag: tag!, showTag: !noTags.contains(p))
                      ],
                      child: ReceiptPreview(path: path, tag: tag!, showTag: show)))),
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border.all(color: Colors.black26),
              boxShadow: const [BoxShadow(blurRadius: 4, color: Colors.black12)],
            ),
            child: ReceiptPreview(path: path, tag: tag!, cacheWidth: 900, showTag: show),
          ),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.imgs.length;
    final sz = _pdfBytes;
    return Scaffold(
      appBar: AppBar(
        title: Text('معاينة الملف ($n صفحة)'),
        actions: [
          if (shared)
            TextButton.icon(
              onPressed: busy ? null : _done,
              icon: const Icon(Icons.check_rounded),
              label: const Text('تم'),
            ),
        ],
      ),
      body: Column(children: [
        if (sz != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            child: Row(children: [
              const Icon(Icons.picture_as_pdf_rounded, size: 18, color: Colors.redAccent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'حجم الـ PDF: ${_fmtBytes(sz)}${n > 1 ? '  •  مرقّم تلقائياً (1 / $n)' : ''}',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                ),
              ),
              if (_compressed)
                TextButton(onPressed: busy ? null : _useOriginalPdf,
                    child: const Text('رجوع للأصل')),
              if (!_compressed && sz > 500 * 1024)
                TextButton.icon(
                  onPressed: busy ? null : _compressNow,
                  icon: const Icon(Icons.compress_rounded, size: 17),
                  label: const Text('نسخة أصغر'),
                ),
            ]),
          ),
        Expanded(
          child: tag == null
              ? const Center(child: CircularProgressIndicator())
              : ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: n,
                  itemBuilder: (_, i) => _page(i),
                ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            child: Row(children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: busy ? null : _sharePdf,
                  icon: const Icon(Icons.picture_as_pdf_rounded),
                  label: const Text('مشاركة PDF'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: busy ? null : _shareImages,
                  icon: busy
                      ? const SizedBox(
                          width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.image_rounded),
                  label: Text(progress != null ? 'تجهيز $progress' : 'مشاركة صور'),
                ),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}

// =====================================================================
//  شاشة إيصالات الدفع
// =====================================================================

// =====================================================================
//  كاميرا التطبيق (شكل كام اسكنر): كل الأدوات أيقونات تحت، وعداد الصور على المصغّرة
// =====================================================================

/// حالة الكاميرا بعد ما الشاشة اللي فوقها (تعديل / معرض) تخلص.
class A2RCamState {
  final int count; // عدد الصور المحفوظة لحد دلوقتي
  final String? thumb; // آخر صورة (للمصغّرة)
  final bool close; // اقفل الكاميرا (الباتش بعد أول صورة)
  final String? warning; // تنبيه جودة/اهتزاز فوري بعد اللقطة السريعة
  const A2RCamState({this.count = 0, this.thumb, this.close = false, this.warning});
}

class A2RCameraScreen extends StatefulWidget {
  final String title; // مكتوب تحت المعاينة (إيصالات / باتش)
  final bool receiptQuality;
  final bool single; // true: تقفل بعد أول صورة (الباتش)
  final int count;
  final String? thumb;
  final Future<A2RCamState?> Function(String path) onShot;
  /// للتصوير السريع المتتالي: بيقص ويحفظ الصورة مباشرة في الخلفية بدون فتح شاشة التعديل.
  final Future<A2RCamState?> Function(String path, List<Offset>? quad)? onFastShot;
  /// مسح آخر صورة اتلقطت من جوه الكاميرا مباشرة.
  final Future<A2RCamState?> Function()? onUndoLast;
  final Future<A2RCamState?> Function()? onGallery;
  /// السكانر بس: بيسجّل اتجاه الموبايل وقت اللقطة في [gShotTurns] عشان المستند العرضي يطلع معدول.
  /// الباتش والإيصالات مبيفعّلوهاش، فصورهم زي ما هي.
  final bool autoOrient;
  const A2RCameraScreen({
    super.key,
    required this.title,
    this.autoOrient = false,
    required this.onShot,
    this.onFastShot,
    this.onUndoLast,
    this.onGallery,
    this.receiptQuality = false,
    this.single = false,
    this.count = 0,
    this.thumb,
  });
  @override
  State<A2RCameraScreen> createState() => _A2RCameraScreenState();
}

List<cam.ResolutionPreset> cameraFallbackPresets(cam.ResolutionPreset requested) {
  const order = [cam.ResolutionPreset.max, cam.ResolutionPreset.ultraHigh,
      cam.ResolutionPreset.veryHigh, cam.ResolutionPreset.high];
  final index = order.indexOf(requested);
  return index < 0 ? [requested] : order.sublist(index);
}

int nextDetectionInterval(int current, int processingMs) {
  // Reduce preview analysis work, never saved-photo quality, on busy phones.
  if (processingMs > current) return math.min(300, math.max(current + 20, processingMs));
  return current;
}

class _A2RCameraScreenState extends State<A2RCameraScreen> with WidgetsBindingObserver {
  cam.CameraController? _c;
  String? _err;
  bool _ready = false;
  bool _starting = false; // يمنع تشغيل الكاميرا مرتين في نفس الوقت
  bool _shooting = false;
  bool _shutterFlash = false; // وميض أبيض سريع عند الالتقاط في الوضع السريع
  String? _lastShot; // أبعاد آخر صورة اتصوّرت فعلاً (للتأكد من الدقة)
  bool _detailedCapture = false; // Explicit per-session opt-in, never a slower default.
  int _flash = 0; // 0 مقفول، 1 تلقائي، 2 فلاش، 3 كشاف
  bool _grid = false; // شبكة الأثلاث للمحاذاة
  bool _a4Frame = false; // إطار إرشادي A4 لتصوير شيت الإيصالات (شغال افتراضياً في الإيصالات)
  String get _a4PrefKey => widget.receiptQuality ? 'camA4FrameR' : 'camA4Frame';
  bool _fastMode = false; // وضع التصوير السريع المتتالي (للإيصالات)
  bool _autoCap = false; // التصوير التلقائي عند ثبات الورقة
  String? _guideHint; // إرشاد تأطير الشيت الحي (بعد تثبيت كذا فريم عشان ميرعشش)
  String? _guideRaw;
  int _guideHits = 0;
  bool _lowLight = false; // تنبيه الإضاءة الضعيفة الحي
  bool _glare = false; // تنبيه اللمعة الحي (بقعة محروقة جوه الورقة)
  int _glareHits = 0;
  Offset? _meterAt; // آخر نقطة قياس إضاءة اتحطت على الورقة
  int _meterTs = 0;
  bool _aeAfLocked = false; // قفل الفوكس والإضاءة بالضغط المطوّل
  bool _warningCanUndo = true;
  String? _camWarning; // تنبيه الاهتزاز/الإضاءة الفوري بعد اللقطة السريعة
  Timer? _warnTimer;
  bool _showLevel = true; // ميزان الاستقامة (التوازي مع المكتب)
  bool _tiltFlat = false;
  double _tiltX = 0, _tiltY = 0;
  static const _hwChannel = MethodChannel('a2r/cam_hw');
  static const _tiltChannel = EventChannel('a2r/tilt');
  double _gx = 0, _gy = 9.8, _gz = 0; // آخر قراءة جاذبية (للسكانر بس: autoOrient)
  StreamSubscription<dynamic>? _tiltSub;
  late int _count = widget.count;
  String? _thumb;
  double _minZoom = 1, _maxZoom = 1, _zoom = 1, _zoom0 = 1;
  double _minExp = 0, _maxExp = 0, _exp = 0;
  bool _showExp = false;
  Offset? _focusAt;
  List<Offset>? _liveQuad; // التحديد التلقائي الحي فوق المعاينة
  List<Offset>? _stableRef; // مرجع الثبات للتصوير التلقائي
  int _stableHits = 0;
  int _lastAutoShot = 0;
  int _stableSince = 0;
  int _focusChangedAt = 0;
  int _liveEpoch = 0;
  bool _live = false, _liveBusy = false;
  final _LiveDetWorker _detWorker = _LiveDetWorker();
  int _lastLive = 0, _liveMiss = 0;
  int _liveIntervalMs = 85;
  bool _supportsFocusPoint = true;
  bool _supportsExposurePoint = true;
  Future<void> _saveQueue = Future.value();
  int _pendingCount = 0;

  bool get _canFast => widget.onFastShot != null && !widget.single;

  static const _flashIcons = [
    Icons.flash_off_rounded,
    Icons.flash_auto_rounded,
    Icons.flash_on_rounded,
    Icons.highlight_rounded
  ];
  static const _flashNames = ['الفلاش مقفول', 'فلاش تلقائي', 'فلاش', 'كشاف'];

  @override
  void initState() {
    super.initState();
    _thumb = widget.thumb;
    WidgetsBinding.instance.addObserver(this);
    SharedPreferences.getInstance().then((p) {
      _flash = p.getInt('camFlash') ?? 0;
      _grid = p.getBool('camGrid') ?? false;
      _a4Frame = p.getBool(_a4PrefKey) ?? widget.receiptQuality;
      _fastMode = _canFast && (p.getBool('camFastMode') ?? true);
      // التصوير التلقائي شغال افتراضيًا في كاميرا الباتش (لو الموظف قفله قبل كده بيفضل مقفول)
      _autoCap = p.getBool('camAutoCap') ?? widget.single;
      _showLevel = p.getBool('camLevel') ?? true;
      _setVolumeCapture(true);
      if (_showLevel || widget.autoOrient) _startTilt();
      _start();
    }).catchError((Object e, StackTrace st) {
      AppLog.e('cam.prefs', e, st);
      _start();
    });
  }

  Future<void> _setVolumeCapture(bool on) async {
    try {
      if (on) {
        _hwChannel.setMethodCallHandler((call) async {
          if (call.method == 'volumeShot' && mounted) unawaited(_shot());
        });
      } else {
        _hwChannel.setMethodCallHandler(null);
      }
      await _hwChannel.invokeMethod<void>('setVolumeCapture', on);
    } catch (_) {}
  }

  void _startTilt() {
    _tiltSub?.cancel();
    _tiltSub = null;
    try {
      _tiltSub = _tiltChannel.receiveBroadcastStream().listen((ev) {
        if (!mounted) return;
        if (widget.autoOrient && ev is List && ev.length >= 3) {
          _gx = (ev[0] as num).toDouble();
          _gy = (ev[1] as num).toDouble();
          _gz = (ev[2] as num).toDouble();
        }
        if (!_showLevel) return;
        if (ev is List && ev.length >= 3) {
          final ax = (ev[0] as num).toDouble();
          final ay = (ev[1] as num).toDouble();
          final az = (ev[2] as num).toDouble();
          final flat = az > 5.0; // الموبايل موجّه لتحت ناحية المكتب
          if (flat != _tiltFlat || (ax - _tiltX).abs() > 0.12 || (ay - _tiltY).abs() > 0.12) {
            setState(() {
              _tiltFlat = flat;
              _tiltX = ax;
              _tiltY = ay;
            });
          }
        }
      }, onError: (_) {});
    } catch (_) {}
  }

  void _stopTilt() {
    _tiltSub?.cancel();
    _tiltSub = null;
  }

  Future<void> _toggleLevel() async {
    HapticFeedback.selectionClick();
    setState(() {
      _showLevel = !_showLevel;
      if (!_showLevel) _tiltFlat = false;
    });
    if (_showLevel || widget.autoOrient) {
      _startTilt();
    } else {
      _stopTilt();
    }
    try {
      (await SharedPreferences.getInstance()).setBool('camLevel', _showLevel);
    } catch (_) {}
  }

  Future<void> _toggleDetailedCapture() async {
    if (_shooting || _starting) return;
    if (!_detailedCapture && !await askYesNo(context, 'جودة أعلى لكاميرا A2R',
        'تصوير بأقصى دقة وحفظ حتى 3200 بكسل بجودة 92. ممكن يكون أبطأ أو يحتاج ذاكرة أكتر. الوضع السريع يفضل زي ما هو لو مش مفعّله.',
        yes: 'تفعيل الجودة الأعلى', no: 'إلغاء')) return;
    if (!mounted) return;
    setState(() => _detailedCapture = !_detailedCapture);
    await _start();
  }

  Future<void> _toggleA4Frame() async {
    HapticFeedback.selectionClick();
    setState(() => _a4Frame = !_a4Frame);
    try {
      (await SharedPreferences.getInstance()).setBool(_a4PrefKey, _a4Frame);
    } catch (_) {}
  }

  void _showCamWarning(String msg, {bool canUndo = true}) {
    _warnTimer?.cancel();
    HapticFeedback.vibrate();
    if (!mounted) return;
    setState(() {
      _camWarning = msg;
      _warningCanUndo = canUndo;
    });
    _warnTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _camWarning = null);
    });
  }

  @override
  void dispose() {
    _warnTimer?.cancel();
    _detWorker.dispose();
    _setVolumeCapture(false);
    _stopTilt();
    WidgetsBinding.instance.removeObserver(this);
    _c?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _setVolumeCapture(true);
      if (_showLevel || widget.autoOrient) _startTilt();
      if (_c == null && !_starting) _start();
      return;
    }
    if (state == AppLifecycleState.inactive) {
      // C1: ستارة الإشعارات / نافذة إذن / المشاركة بتبعت inactive بس: الكاميرا تفضل شغالة
      // (الزوم وقفل الفوكس مايضيعوش). بنقفلها لما التطبيق يروح الخلفية فعلاً (paused/hidden).
      _setVolumeCapture(false);
      return;
    }
    final c = _c;
    if (c == null) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _setVolumeCapture(false);
      _stopTilt();
      _c = null;
      _live = false;
      _liveQuad = null;
      _aeAfLocked = false;
      _stableHits = 0;
      _stableRef = null;
      c.dispose();
      if (mounted) setState(() => _ready = false);
    }
  }

  Future<void> _start() async {
    if (_starting) return;
    _starting = true;
    try {
      final old = _c;
      _c = null;
      _live = false;
      _liveQuad = null;
      _aeAfLocked = false;
      _stableHits = 0;
      _stableRef = null;
      if (mounted) setState(() => _ready = false);
      await old?.dispose();
      final cams = await cam.availableCameras();
      if (cams.isEmpty) throw Exception('مفيش كاميرا على الجهاز');
      final back = cams.firstWhere((x) => x.lensDirection == cam.CameraLensDirection.back,
          orElse: () => cams.first);
      late final cam.ResolutionPreset preset;
      // أقصى دقة التقاط افتراضيًا لكل الكاميرات (إيصالات وباتش)؛ اختيار «دقة» من شاشة الكاميرا يكسب على الافتراضي.
      // الاسكنر والقص التلقائي شغالين على نفس الدقة دي في مسار الإيصالات أصلًا.
      if (gResLevel > 0) {
        preset = const [
          cam.ResolutionPreset.high,
          cam.ResolutionPreset.veryHigh,
          cam.ResolutionPreset.ultraHigh,
          cam.ResolutionPreset.max,
        ][(gResLevel - 1).clamp(0, 3)];
      } else {
        preset = cam.ResolutionPreset.max;
      }
      cam.CameraController? initialized;
      var actualPreset = preset;
      Object? lastStartError;
      for (final candidate in cameraFallbackPresets(preset)) {
        final trial = cam.CameraController(back, candidate,
            enableAudio: false,
            imageFormatGroup:
                Platform.isAndroid ? cam.ImageFormatGroup.yuv420 : cam.ImageFormatGroup.bgra8888);
        try {
          await trial.initialize();
          initialized = trial;
          actualPreset = candidate;
          break;
        } catch (e, st) {
          lastStartError = e;
          AppLog.e('cam.initialize.${candidate.name}', e, st);
          try { await trial.dispose(); } catch (_) {}
          // Permission failures cannot be fixed by trying another resolution.
          if (e is cam.CameraException && e.code.toLowerCase().contains('access')) rethrow;
        }
      }
      if (initialized == null) throw lastStartError ?? Exception('تعذر تشغيل الكاميرا');
      final c = initialized;
      _supportsFocusPoint = c.value.focusPointSupported;
      _meterAt = null;
      _meterTs = 0;
      _glare = false;
      _glareHits = 0;
      _supportsExposurePoint = c.value.exposurePointSupported;
      _liveIntervalMs = 85;
      if (actualPreset != preset) {
        AppLog.i('camera-adapt requested=${preset.name} actual=${actualPreset.name}');
        _showCamWarning('الموبايل مش قادر يشغّل الدقة المطلوبة. اشتغلنا بدقة أقل مدعومة، راجع الأرقام قبل الحفظ', canUndo: false);
      }
      _rememberDiagnostic('lastCameraDiagnostic', 'آخر تشغيل ناجح: مطلوب ${preset.name}، المستخدم ${actualPreset.name}\nمعاينة ${c.value.previewSize} (مش دقة الصورة المحفوظة)');
      AppLog.i('cam name=${back.name} lens=${back.lensDirection} sensor=${back.sensorOrientation} preset=$actualPreset requested=$preset preview=${c.value.previewSize} receipt=${widget.receiptQuality} detail=$_detailedCapture');
      try {
        await c.lockCaptureOrientation(DeviceOrientation.portraitUp);
      } catch (_) {}
      await _applyFlash(c);
      // A missing focus-point feature must not skip exposure or camera startup.
      try { await c.setFocusMode(cam.FocusMode.auto); } catch (_) {}
      try { await c.setExposureMode(cam.ExposureMode.auto); } catch (_) {}
      if (_supportsFocusPoint) {
        try { await c.setFocusPoint(const Offset(0.5, 0.5)); } catch (_) { _supportsFocusPoint = false; }
      }
      if (_supportsExposurePoint) {
        try { await c.setExposurePoint(const Offset(0.5, 0.5)); } catch (_) { _supportsExposurePoint = false; }
      }
      AppLog.i('camera-cap focusPoint=$_supportsFocusPoint exposurePoint=$_supportsExposurePoint');
      _focusChangedAt = DateTime.now().millisecondsSinceEpoch;
      try {
        _minZoom = await c.getMinZoomLevel();
        _maxZoom = math.max(_minZoom, math.min(await c.getMaxZoomLevel(), 6.0));
      } catch (_) {
        _minZoom = 1;
        _maxZoom = 1;
      }
      // C3: بعد إعادة التشغيل (رجوع من الخلفية) الزوم والإضاءة بيرجعوا زي ما كانوا
      _zoom = _zoom.clamp(_minZoom, _maxZoom).toDouble();
      try {
        await c.setZoomLevel(_zoom);
      } catch (_) {}
      try {
        _minExp = await c.getMinExposureOffset();
        _maxExp = await c.getMaxExposureOffset();
        _exp = _exp.clamp(_minExp, _maxExp).toDouble();
        if (_exp != 0) await c.setExposureOffset(_exp);
      } catch (_) {
        _minExp = 0;
        _maxExp = 0;
        _exp = 0;
      }
      if (!mounted) {
        await c.dispose();
        return;
      }
      setState(() {
        _c = c;
        _ready = true;
        _err = null;
      });
      unawaited(_startLive(c));
    } catch (e, st) {
      AppLog.e('cam.start', e, st);
      if (mounted) setState(() => _err = errText(e));
    } finally {
      _starting = false;
    }
  }

  Future<void> _startLive(cam.CameraController c) async {
    if (_live || !mounted || !c.value.isInitialized || c.value.isStreamingImages) return;
    try {
      if (await Store.perfMode() == PerfMode.lite) return;
      _liveMiss = 0;
      _stableHits = 0;
      _stableRef = null;
      await _detWorker.start();
      await c.startImageStream(_onFrame);
      _live = true;
    } catch (e, st) {
      AppLog.e('cam.live', e, st);
    }
  }

  Future<void> _stopLive() async {
    final c = _c;
    _live = false;
    _liveEpoch++;
    _liveQuad = null;
    _stableSince = 0;
    _stableHits = 0;
    _stableRef = null;
    if (c == null) return;
    try {
      if (c.value.isStreamingImages) await c.stopImageStream();
    } catch (_) {}
  }

  double _maxQuadDelta(List<Offset> a, List<Offset> b) {
    var mx = 0.0;
    for (var i = 0; i < 4; i++) {
      final d = (a[i] - b[i]).distance;
      if (d > mx) mx = d;
    }
    return mx;
  }

  void _onFrame(cam.CameraImage f) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!_live || _liveBusy || _shooting || now - _lastLive < _liveIntervalMs || !mounted) return;
    _liveBusy = true;
    _lastLive = now;
    final ex = _liveExtract(f, _c?.description.sensorOrientation ?? 90);
    if (ex == null) {
      _liveBusy = false;
      return;
    }
    final isLow = ex.meanY < 72 && _flash == 0;
    final hasDetail = _frameHasDetail(ex.feat, ex.w, ex.h);
    final epoch = _liveEpoch;
    final swLive = Stopwatch()..start();
    _detWorker.detect(ex.feat, ex.w, ex.h, autoCropMode).then((raw) {
      if (!mounted || !_live || epoch != _liveEpoch) return;
      List<Offset>? q;
      if (raw != null && raw.length == 8) {
        q = [for (var i = 0; i < 8; i += 2) Offset(raw[i], raw[i + 1])];
      }
      final prev = _liveQuad;
      var shouldAutoShoot = false;
      var glareNow = false;
      if (q == null) {
        _glareHits = 0;
        if (++_liveMiss >= 2) {
          _stableHits = 0;
          _stableRef = null;
        }
        _stableSince = 0;
      } else {
        _liveMiss = 0;
        // Test stability on raw corners, not a smoothed overlay that hides motion.
        final rawQ = List<Offset>.of(q);
        // لمعة: لازم تظهر في كذا فريم ورا بعض عشان التنبيه ميرعشش
        final g = _liveGlareFrac(ex.feat, ex.w, ex.h, rawQ) >= 0.015;
        _glareHits = g ? math.min(_glareHits + 1, 6) : math.max(_glareHits - 1, 0);
        glareNow = _glareHits >= 3 || (_glare && _glareHits > 0);
        _meterOnPaper(rawQ, now);
        if (_autoCap && !_shooting && hasDetail && !isLow && !glareNow &&
            now - _focusChangedAt >= 700) {
          final ts = DateTime.now().millisecondsSinceEpoch;
          if (ts - _lastAutoShot > 1100) {
            if (_stableRef != null && _maxQuadDelta(_stableRef!, rawQ) < 0.018) {
              _stableHits++;
              if (_stableHits >= 4 && ts - _stableSince >= 450) {
                _stableHits = 0;
                _stableRef = null;
                _lastAutoShot = ts;
                shouldAutoShoot = true;
              }
            } else {
              _stableRef = rawQ;
              _stableSince = ts;
              _stableHits = 1;
            }
          }
        } else {
          _stableHits = 0;
          _stableSince = 0;
          _stableRef = null;
        }
      }
      if (q != null && prev != null) {
        q = [for (var i = 0; i < 4; i++) Offset.lerp(prev[i], q[i], 0.65)!];
      }
      // إرشاد التأطير: لازم نفس الإرشاد يثبت ٣ فريمات قبل ما يظهر، ويختفي بعد فريمين تمام.
      final rawHint = _a4Frame ? sheetGuideHint(q) : null;
      if (rawHint == _guideRaw) {
        _guideHits++;
      } else {
        _guideRaw = rawHint;
        _guideHits = 1;
      }
      final guideNow = _guideHits >= 3 ? rawHint : (rawHint == null && _guideHits >= 2 ? null : _guideHint);
      setState(() {
        _liveQuad = q;
        _lowLight = isLow;
        _glare = glareNow;
        _guideHint = guideNow;
      });
      if (shouldAutoShoot) {
        unawaited(_shot());
      }
    }).catchError((Object e, StackTrace st) {
      AppLog.e('cam.liveFrame', e, st);
    }).whenComplete(() {
      _liveIntervalMs = nextDetectionInterval(_liveIntervalMs, swLive.elapsedMilliseconds);
      _liveBusy = false;
    });
  }

  /// قياس الإضاءة على الورقة نفسها مش نص الشاشة: الإيصال الأبيض على مكتب غامق كان بيتحرق
  /// والطباعة الحرارية الباهتة بتختفي. بنحرّك نقطة القياس لنص الورقة (مش الفوكس) بهدوء.
  void _meterOnPaper(List<Offset> q, int now) {
    final c = _c;
    if (c == null || _aeAfLocked || !_supportsExposurePoint || _shooting) return;
    if (now - _meterTs < 1500) return;
    var cx = 0.0, cy = 0.0;
    for (final o in q) {
      cx += o.dx / 4;
      cy += o.dy / 4;
    }
    final at = Offset(cx.clamp(0.05, 0.95).toDouble(), cy.clamp(0.05, 0.95).toDouble());
    final last = _meterAt ?? const Offset(0.5, 0.5);
    if ((at - last).distance < 0.08) return;
    _meterAt = at;
    _meterTs = now;
    unawaited(c.setExposurePoint(at).catchError((_) {}));
  }

  Future<void> _applyFlash(cam.CameraController c) async {
    try {
      await c.setFlashMode(const [
        cam.FlashMode.off,
        cam.FlashMode.auto,
        cam.FlashMode.always,
        cam.FlashMode.torch,
      ][_flash]);
    } catch (_) {}
  }

  Future<void> _toggleGrid() async {
    HapticFeedback.selectionClick();
    setState(() => _grid = !_grid);
    try {
      (await SharedPreferences.getInstance()).setBool('camGrid', _grid);
    } catch (_) {}
  }

  Future<void> _toggleFastMode() async {
    if (!_canFast) return;
    HapticFeedback.selectionClick();
    setState(() => _fastMode = !_fastMode);
    try {
      (await SharedPreferences.getInstance()).setBool('camFastMode', _fastMode);
    } catch (_) {}
    if (mounted) {
      snack(
          context,
          _fastMode
              ? 'التصوير السريع: يقص ويحفظ الإيصالات ورا بعض بدون توقف'
              : 'التعديل الفوري: يفتح التعديل بعد كل صورة');
    }
  }

  Future<void> _toggleAutoCap() async {
    HapticFeedback.selectionClick();
    setState(() {
      _autoCap = !_autoCap;
      _stableHits = 0;
      _stableRef = null;
    });
    try {
      (await SharedPreferences.getInstance()).setBool('camAutoCap', _autoCap);
    } catch (_) {}
    if (mounted) {
      snack(context,
          _autoCap ? 'التصوير التلقائي شغّال: ثبّت الموبايل على الورقة وهيصوّر لوحده' : 'التصوير التلقائي مقفول');
    }
  }

  Future<void> _setZoom(double z) async {
    final c = _c;
    if (c == null || !c.value.isInitialized) return;
    final clamped = z.clamp(_minZoom, _maxZoom).toDouble();
    HapticFeedback.selectionClick();
    _focusChangedAt = DateTime.now().millisecondsSinceEpoch;
    setState(() => _zoom = clamped);
    try {
      await c.setZoomLevel(clamped);
    } catch (_) {}
  }

  Future<void> _setExposure(double v) async {
    final c = _c;
    if (c == null || !c.value.isInitialized) return;
    final clamped = v.clamp(_minExp, _maxExp).toDouble();
    setState(() => _exp = clamped);
    try {
      await c.setExposureOffset(clamped);
    } catch (_) {}
  }

  Future<void> _cycleFlash() async {
    final c = _c;
    if (c == null) return;
    HapticFeedback.selectionClick();
    setState(() => _flash = (_flash + 1) % 4);
    await _applyFlash(c);
    try {
      (await SharedPreferences.getInstance()).setInt('camFlash', _flash);
    } catch (_) {}
    if (mounted) snack(context, _flashNames[_flash]);
  }

  Future<void> _pickRes() async {
    HapticFeedback.selectionClick();
    if (widget.receiptQuality) {
      snack(context,
          'إيصالات الدفع: تصوير بأقصى دقة وحفظ بجودة عالية${_lastShot == null ? '' : ' — آخر صورة $_lastShot بكسل'}. تصغير الملف من نسخة PDF أصغر فقط');
      return;
    }
    final cur = gResLevel;
    final v = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: const Color(0xFF111111),
      builder: (c) => Directionality(
        textDirection: TextDirection.rtl,
        child: SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('دقة التصوير',
                  style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
            ),
            if (_lastShot != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text('آخر صورة: $_lastShot بكسل',
                    style: const TextStyle(color: Colors.white54, fontSize: 12)),
              ),
            for (final o in _resOpts)
              ListTile(
                dense: true,
                leading: Icon(o.$1 == cur ? Icons.radio_button_checked : Icons.radio_button_off,
                    color: o.$1 == cur ? kAccent : Colors.white70),
                title: Text(o.$2, style: const TextStyle(color: Colors.white)),
                subtitle: Text(o.$3, style: const TextStyle(color: Colors.white54, fontSize: 11)),
                onTap: () => Navigator.pop(c, o.$1),
              ),
          ]),
        ),
      ),
    );
    if (v == null || v == cur) return;
    await Store.setResSetting(v);
    _detailedCapture = false; // Explicit resolution replaces the session detail mode.
    try {
      (await SharedPreferences.getInstance()).remove('camSlow');
    } catch (_) {}
    if (mounted) setState(() {});
    await _start();
  }

  Future<void> _finish() async {
    if (_shooting) return;
    if (_pendingCount > 0) {
      setState(() => _shooting = true);
      try {
        await _saveQueue;
      } finally {
        if (mounted) setState(() => _shooting = false);
      }
    }
    if (mounted) Navigator.pop(context);
  }

  Future<void> _undoLastShot() async {
    final fn = widget.onUndoLast;
    if (fn == null || _shooting || (_count <= 0 && _pendingCount <= 0)) return;
    HapticFeedback.mediumImpact();
    setState(() => _shooting = true);
    try {
      await _saveQueue;
      final st = await fn();
      if (!mounted) return;
      _warnTimer?.cancel();
      setState(() => _camWarning = null);
      _apply(st);
      snack(context, 'اتمسحت آخر صورة');
    } catch (e, st) {
      AppLog.e('cam.undoLast', e, st);
    } finally {
      if (mounted) setState(() => _shooting = false);
    }
  }

  void _apply(A2RCamState? s) {
    if (s == null || !mounted) return;
    if (s.close) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _count = s.count;
      _thumb = s.thumb;
    });
    if (s.warning != null && s.warning!.isNotEmpty) {
      _showCamWarning(s.warning!);
    }
  }

  Future<void> _shot() async {
    final c = _c;
    if (c == null || !c.value.isInitialized || _shooting) return;
    setState(() {
      _shooting = true;
      _stableHits = 0;
      _stableRef = null;
    });
    try {
      HapticFeedback.mediumImpact();
      final lq = _liveQuad;
      final quadCopy = lq == null ? null : List<Offset>.of(lq);
      _shotQuad = null; // Live preview/stream and JPEG can have different sensor crops.
      final swShot = Stopwatch()..start();
      // فوكس على نص الورقة قبل اللقطة (مش في التصوير السريع عشان السرعة، ومش لو الموظف قافل الفوكس
      // أو لسه عامل فوكس بإيده). ده بيمنع إن الصورة تتاخد والفوكس على المكتب.
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (quadCopy != null && !(_fastMode && _canFast) && !_aeAfLocked && _supportsFocusPoint &&
          nowMs - _focusChangedAt > 2500) {
        var cx = 0.0, cy = 0.0;
        for (final o in quadCopy) {
          cx += o.dx / 4;
          cy += o.dy / 4;
        }
        try {
          _focusChangedAt = nowMs;
          await c.setFocusPoint(Offset(cx.clamp(0.05, 0.95).toDouble(), cy.clamp(0.05, 0.95).toDouble()));
          await Future<void>.delayed(const Duration(milliseconds: 550));
        } catch (_) {}
        if (!mounted || !identical(_c, c)) return;
      }
      await _stopLive();
      final x = await c.takePicture();
      unawaited(_noteShotSize(x.path));
      if (widget.autoOrient) gShotTurns[x.path] = shotTurnsFromGravity(_gx, _gy, _gz);
      if (_detailedCapture && !widget.receiptQuality) {
        _rememberCaptureProfile(x.path, ImageQualityProfile.detailedCapture);
      }
      final shotMs = swShot.elapsedMilliseconds;
      AppLog.i('t takePicture ${shotMs}ms');
      if (shotMs > 2500) {
        unawaited(SharedPreferences.getInstance()
            .then((p) => p.setBool('camSlow', true))
            .catchError((_) => false));
      }
      // وضع التصوير السريع: وميض أبيض + قص وحفظ متسلسل في الخلفية بدون توقيف المعاينة
      if (_fastMode && _canFast) {
        if (mounted) {
          setState(() {
            _shutterFlash = true;
            _pendingCount++;
          });
        }
        Future.delayed(const Duration(milliseconds: 110), () {
          if (mounted) setState(() => _shutterFlash = false);
        });
        _saveQueue = _saveQueue.then((_) async {
          try {
            final st = await widget.onFastShot!(x.path, quadCopy);
            _apply(st);
          } catch (e, st) {
            AppLog.e('cam.fastShot', e, st);
            if (mounted) snack(context, 'تعذر حفظ الصورة: ${errText(e)}');
          } finally {
            if (mounted) setState(() => _pendingCount = math.max(0, _pendingCount - 1));
          }
        });
        return;
      }
      unawaited(c.pausePreview().catchError((_) {})); // من غير ما نوقف الانتقال لشاشة التعديل
      final s = await widget.onShot(x.path);
      AppLog.i('t shot+edit total ${swShot.elapsedMilliseconds}ms');
      if (!mounted) return;
      if (s?.close != true) {
        try {
          await c.resumePreview();
        } catch (_) {}
      }
      if (widget.single && s == null) return;
      _apply(s);
    } catch (e, st) {
      AppLog.e('cam.shot', e, st);
      if (mounted) snack(context, 'تعذر التصوير: ${errText(e)}');
    } finally {
      if (mounted) {
        setState(() => _shooting = false);
        final cc = _c;
        if (cc != null) unawaited(_startLive(cc));
      }
    }
  }

  /// أبعاد آخر لقطة من هيدر الملف بس (في الخلفية، مبيأخرش التصوير) عشان «دقة» تعرض الحقيقي
  /// ونتأكد إن الشيت اتصوّر بدقة كفاية. الفشل هنا صامت تماماً.
  Future<void> _noteShotSize(String path) async {
    try {
      final buf = <int>[];
      await for (final chunk in File(path).openRead(0, 262144)) {
        buf.addAll(chunk);
      }
      final sz = await imageSize(Uint8List.fromList(buf));
      if (sz.w > 0 && sz.h > 0) {
        AppLog.i('cam shotSize ${sz.w}x${sz.h} receipt=${widget.receiptQuality}');
        if (mounted) setState(() => _lastShot = '${sz.w}×${sz.h}');
      }
    } catch (_) {}
  }

  /// لو كاميرا التطبيق مش شغالة على الموبايل ده: كاميرا النظام بدالها.
  Future<void> _systemCamera() async {
    try {
      final x = await ImagePicker()
          .pickImage(source: ImageSource.camera); // الأصل من غير تصغير
      if (x == null || !mounted) return;
      if (_detailedCapture && !widget.receiptQuality) {
        _rememberCaptureProfile(x.path, ImageQualityProfile.detailedCapture);
      }
      _apply(await widget.onShot(x.path));
    } catch (e, st) {
      AppLog.e('cam.system', e, st);
      if (mounted) snack(context, 'تعذر فتح الكاميرا');
    }
  }

  Future<void> _gallery() async {
    final g = widget.onGallery;
    if (g == null) return;
    final c = _c;
    await _stopLive();
    try {
      await c?.pausePreview();
    } catch (_) {}
    final s = await g();
    if (!mounted) return;
    try {
      await c?.resumePreview();
    } catch (_) {}
    if (c != null && identical(c, _c)) unawaited(_startLive(c));
    _apply(s);
  }

  /// قفل الفوكس والإضاءة بالضغط المطوّل (ممتاز لتصوير كذا إيصال من نفس المسافة).
  Future<void> _lockFocus(LongPressStartDetails d, Rect pvRect) async {
    final c = _c;
    if (c == null || !c.value.isInitialized) return;
    if (!pvRect.contains(d.localPosition)) return;
    final dx = ((d.localPosition.dx - pvRect.left) / pvRect.width).clamp(0.0, 1.0).toDouble();
    final dy = ((d.localPosition.dy - pvRect.top) / pvRect.height).clamp(0.0, 1.0).toDouble();
    HapticFeedback.heavyImpact();
    setState(() {
      _focusAt = d.localPosition;
      _aeAfLocked = true;
    });
    try {
      _focusChangedAt = DateTime.now().millisecondsSinceEpoch;
      final stamp = _focusChangedAt;
      await c.setFocusMode(cam.FocusMode.auto);
      if (_supportsFocusPoint) await c.setFocusPoint(Offset(dx, dy));
      if (_supportsExposurePoint) await c.setExposurePoint(Offset(dx, dy));
      await Future<void>.delayed(const Duration(milliseconds: 450));
      if (!mounted || !_aeAfLocked || _focusChangedAt != stamp || !identical(_c, c)) return;
      await c.setFocusMode(cam.FocusMode.locked);
      await c.setExposureMode(cam.ExposureMode.locked);
    } catch (_) {}
  }

  Future<void> _unlockFocus() async {
    final c = _c;
    HapticFeedback.selectionClick();
    setState(() {
      _aeAfLocked = false;
      _focusAt = null;
    });
    if (c == null || !c.value.isInitialized) return;
    try {
      await c.setFocusMode(cam.FocusMode.auto);
      await c.setExposureMode(cam.ExposureMode.auto);
    } catch (_) {}
  }

  /// إصلاح حساب نقطة التركيز نسبةً لمستطيل المعاينة الفعلي مش الشاشة كلها.
  Future<void> _tapFocus(TapDownDetails d, Rect pvRect) async {
    final c = _c;
    if (c == null || !c.value.isInitialized) return;
    if (!pvRect.contains(d.localPosition)) return;
    final dx = ((d.localPosition.dx - pvRect.left) / pvRect.width).clamp(0.0, 1.0).toDouble();
    final dy = ((d.localPosition.dy - pvRect.top) / pvRect.height).clamp(0.0, 1.0).toDouble();
    _focusChangedAt = DateTime.now().millisecondsSinceEpoch;
    _meterAt = Offset(dx, dy); // الموظف اختار نقطة بإيده: منحرّكهاش لوحدنا لفترة
    _meterTs = _focusChangedAt + 3500;
    final wasLocked = _aeAfLocked;
    setState(() {
      _focusAt = d.localPosition;
      _aeAfLocked = false;
    });
    try {
      if (wasLocked) {
        await c.setFocusMode(cam.FocusMode.auto);
        await c.setExposureMode(cam.ExposureMode.auto);
      }
      if (_supportsFocusPoint) await c.setFocusPoint(Offset(dx, dy));
      if (_supportsExposurePoint) await c.setExposurePoint(Offset(dx, dy));
    } catch (_) {}
    Future.delayed(const Duration(milliseconds: 900), () {
      if (mounted && !_aeAfLocked) setState(() => _focusAt = null);
    });
  }

  Widget _pill(IconData icon, String label, bool on, VoidCallback onTap) => GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: on ? kAccent.withValues(alpha: 0.9) : Colors.black54,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: on ? kAccent : Colors.white30),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 15, color: on ? pal.onAccent : Colors.white),
            const SizedBox(width: 4),
            Text(label,
                style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: on ? pal.onAccent : Colors.white)),
          ]),
        ),
      );

  Widget _zoomBar() {
    final presets = <double>[
      if (_minZoom <= 1.0 && _maxZoom >= 1.0) 1.0,
      if (_minZoom <= 1.5 && _maxZoom >= 1.5) 1.5,
      if (_minZoom <= 2.0 && _maxZoom >= 2.0) 2.0,
    ];
    if (presets.length < 2) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        for (final z in presets)
          GestureDetector(
            onTap: () => _setZoom(z),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 2),
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: (_zoom - z).abs() < 0.15 ? kAccent : Colors.transparent,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                z == z.roundToDouble() ? '${z.toInt()}x' : '${z}x',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.bold,
                  color: (_zoom - z).abs() < 0.15 ? pal.onAccent : Colors.white,
                ),
              ),
            ),
          ),
      ]),
    );
  }

  Widget _icon(IconData i, String label, VoidCallback? onTap, {bool on = false}) {
    final col = on ? kAccent : Colors.white;
    return InkResponse(
      onTap: onTap,
      radius: 32,
      child: SizedBox(
        width: 64,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(i, color: col, size: 28),
          const SizedBox(height: 2),
          Text(label, style: TextStyle(color: col, fontSize: 11), maxLines: 1),
        ]),
      ),
    );
  }

  Widget _thumbBox() {
    final t = _thumb;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      GestureDetector(
        onTap: ((_count > 0 || _pendingCount > 0) && !_shooting) ? _finish : null,
        child: SizedBox(
          width: 60,
          height: 60,
          child: Stack(clipBehavior: Clip.none, children: [
            Positioned.fill(
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.white54, width: 1.5),
                  color: Colors.white10,
                ),
                clipBehavior: Clip.antiAlias,
                child: t != null
                    ? Image.file(File(t),
                        fit: BoxFit.cover, cacheWidth: 160, errorBuilder: (_, __, ___) => const SizedBox())
                    : const Icon(Icons.photo_library_rounded, color: Colors.white38),
              ),
            ),
            if (_pendingCount > 0)
              Positioned.fill(
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.black45,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  alignment: Alignment.center,
                  child: const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  ),
                ),
              ),
            if (_count > 0)
              Positioned(
                top: -8,
                left: -8,
                child: Container(
                  constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: const Color(0xFFFF6A4D),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.black, width: 1.5),
                  ),
                  child: Text('$_count',
                      style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                ),
              ),
          ]),
        ),
      ),
      if (_count > 0 && widget.onUndoLast != null)
        Padding(
          padding: const EdgeInsets.only(left: 8),
          child: Tooltip(
            message: 'مسح آخر لقطة',
            child: InkResponse(
              onTap: _shooting ? null : _undoLastShot,
              radius: 22,
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.red.withValues(alpha: 0.25),
                  border: Border.all(color: Colors.redAccent.withValues(alpha: 0.7)),
                ),
                child: const Icon(Icons.delete_outline_rounded, color: Colors.redAccent, size: 20),
              ),
            ),
          ),
        ),
    ]);
  }

  Widget _warningBanner() => Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: GestureDetector(
                      onTap: _warningCanUndo && widget.onUndoLast != null ? _undoLastShot : () => setState(() => _camWarning = null),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: Colors.redAccent.withValues(alpha: 0.92),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.warning_amber_rounded, size: 15, color: Colors.white),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              _warningCanUndo && widget.onUndoLast != null ? '$_camWarning — اضغط لمسح اللقطة' : _camWarning!,
                              style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                            ),
                          ),
                        ]),
                      ),
                    ),
                  );

  Widget _preview() {
    if (_err != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.no_photography_rounded, color: Colors.white54, size: 48),
            const SizedBox(height: 12),
            Text('كاميرا التطبيق مش شغالة على الموبايل ده\n$_err',
                textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 16),
            FilledButton(onPressed: _systemCamera, child: const Text('استخدم كاميرا النظام')),
            TextButton(onPressed: _start, child: const Text('حاول تاني')),
          ]),
        ),
      );
    }
    final c = _c;
    if (!_ready || c == null || !c.value.isInitialized) {
      return const Center(child: CircularProgressIndicator());
    }
    return LayoutBuilder(builder: (ctx, cons) {
      final box = Size(cons.maxWidth, cons.maxHeight);
      final ar = 1 / c.value.aspectRatio; // عرض/طول في الوضع الرأسي
      final pw0 = ar * 1000, ph0 = 1000.0;
      final sc = math.min(box.width / pw0, box.height / ph0);
      final pvW = pw0 * sc, pvH = ph0 * sc;
      final pvL = (box.width - pvW) / 2, pvT = (box.height - pvH) / 2;
      final pvRect = Rect.fromLTWH(pvL, pvT, pvW, pvH);
      return GestureDetector(
        onTapDown: (d) => _tapFocus(d, pvRect),
        onLongPressStart: (d) => _lockFocus(d, pvRect),
        onScaleStart: (_) => _zoom0 = _zoom,
        onScaleUpdate: (d) async {
          if (d.pointerCount < 2) return;
          final z = (_zoom0 * d.scale).clamp(_minZoom, _maxZoom).toDouble();
          if ((z - _zoom).abs() < 0.02) return;
          _focusChangedAt = DateTime.now().millisecondsSinceEpoch;
          setState(() => _zoom = z);
          try {
            await c.setZoomLevel(z);
          } catch (_) {}
        },
        child: Stack(alignment: Alignment.center, children: [
          ClipRect(
            child: FittedBox(
              fit: BoxFit.contain,
              child: SizedBox(width: ar * 1000, height: 1000, child: cam.CameraPreview(c)),
            ),
          ),
          if (_grid)
            Positioned(
              left: pvL,
              top: pvT,
              width: pvW,
              height: pvH,
              child: const IgnorePointer(child: CustomPaint(painter: _GridPainter())),
            ),
          if (_a4Frame)
            Positioned(
              left: pvL,
              top: pvT,
              width: pvW,
              height: pvH,
              child: const IgnorePointer(child: CustomPaint(painter: _A4GuidePainter())),
            ),
          if (_showLevel && _tiltFlat)
            Positioned(
              left: pvL,
              top: pvT,
              width: pvW,
              height: pvH,
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _TiltLevelPainter(
                    _tiltX,
                    _tiltY,
                    math.sqrt(_tiltX * _tiltX + _tiltY * _tiltY) < 0.85,
                  ),
                ),
              ),
            ),
          if (_liveQuad != null)
            Positioned(
              left: pvL,
              top: pvT,
              width: pvW,
              height: pvH,
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _LiveQuadPainter(_liveQuad!, lockProgress: _autoCap ? (_stableHits / 4.0).clamp(0.0, 1.0) : 0),
                ),
              ),
            ),
          if (_shutterFlash)
            Positioned.fill(
              child: IgnorePointer(child: Container(color: Colors.white.withValues(alpha: 0.75))),
            ),
          if (_focusAt != null)
            Positioned(
              left: _focusAt!.dx - 30,
              top: _focusAt!.dy - 30,
              child: IgnorePointer(
                child: Container(
                  width: 60,
                  height: 60,
                  alignment: Alignment.topRight,
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    border: Border.all(color: _aeAfLocked ? Colors.amber : kAccent, width: 2),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: _aeAfLocked
                      ? const Icon(Icons.lock_rounded, size: 14, color: Colors.amber)
                      : null,
                ),
              ),
            ),
          // شريط التحكم العلوي: التصوير السريع + التلقائي + الميزان + إطار A4 + الإضاءة
          Positioned(
            top: 10,
            left: 10,
            right: 10,
            child: Directionality(
              textDirection: TextDirection.rtl,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  alignment: WrapAlignment.center,
                  children: [
                    if (!widget.receiptQuality)
                      _pill(Icons.high_quality_rounded,
                          _detailedCapture ? 'جودة أعلى ✓' : 'جودة أعلى (ممكن أبطأ)',
                          _detailedCapture, _toggleDetailedCapture),
                    if (_canFast)
                      _pill(Icons.bolt_rounded, _fastMode ? 'تصوير سريع' : 'تعديل فوري', _fastMode, _toggleFastMode),
                    _pill(Icons.hdr_auto_rounded, 'تلقائي', _autoCap, _toggleAutoCap),
                    _pill(Icons.screen_rotation_alt_rounded, 'ميزان', _showLevel, _toggleLevel),
                    _pill(Icons.crop_portrait_rounded, 'إطار الشيت', _a4Frame, _toggleA4Frame),
                    if (_maxExp > _minExp)
                      _pill(Icons.wb_sunny_rounded, 'إضاءة', _showExp || _exp.abs() > 0.05,
                          () => setState(() => _showExp = !_showExp)),
                  ],
                ),
                if (_aeAfLocked)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: GestureDetector(
                      onTap: _unlockFocus,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.amber.withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: const Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.lock_rounded, size: 14, color: Colors.black),
                          SizedBox(width: 4),
                          Text('الفوكس والإضاءة مقفولين — اضغط للإلغاء',
                              style: TextStyle(color: Colors.black, fontSize: 11, fontWeight: FontWeight.bold)),
                        ]),
                      ),
                    ),
                  ),
                if (_camWarning != null)
                  _warningBanner(),
                if (_glare && !_lowLight && _camWarning == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: GestureDetector(
                      onTap: () async {
                        if (_c == null || _flash == 0) return;
                        setState(() => _flash = 0); // الكشاف/الفلاش أكتر سبب للمعة على الورق الحراري
                        await _applyFlash(_c!);
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.88),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.wb_sunny_rounded, size: 14, color: Colors.black),
                          const SizedBox(width: 4),
                          Text(_flash == 0 ? 'في لمعة على الورقة — ميّل الموبايل شوية' : 'في لمعة على الورقة — اضغط لقفل الكشاف',
                              style: const TextStyle(color: Colors.black, fontSize: 11, fontWeight: FontWeight.bold)),
                        ]),
                      ),
                    ),
                  ),
                if (_a4Frame && _camWarning == null && !_glare && !_lowLight)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: Colors.white30),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.crop_portrait_rounded, size: 14, color: Colors.white),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                              _guideHint ??
                                  'خلّي الشيت كله جوه الإطار، والموبايل موازي للمكتب',
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold)),
                        ),
                      ]),
                    ),
                  ),
                if (_lowLight && _camWarning == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: GestureDetector(
                      onTap: () async {
                        if (_c == null) return;
                        setState(() => _flash = 3); // تشغيل الكشاف مباشرة
                        await _applyFlash(_c!);
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.88),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: const Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.highlight_rounded, size: 14, color: Colors.black),
                          SizedBox(width: 4),
                          Text('إضاءة ضعيفة — اضغط لتشغيل الكشاف',
                              style: TextStyle(color: Colors.black, fontSize: 11, fontWeight: FontWeight.bold)),
                        ]),
                      ),
                    ),
                  ),
              ]),
            ),
          ),
          // سلايدر الإضاءة الرأسي
          if (_showExp && _maxExp > _minExp)
            Positioned(
              right: 8,
              top: 76,
              bottom: 56,
              child: Container(
                width: 40,
                padding: const EdgeInsets.symmetric(vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Column(children: [
                  const Icon(Icons.brightness_high_rounded, color: Colors.white, size: 16),
                  Expanded(
                    child: RotatedBox(
                      quarterTurns: 3,
                      child: Slider(
                        value: _exp.clamp(_minExp, _maxExp).toDouble(),
                        min: _minExp,
                        max: _maxExp,
                        activeColor: kAccent,
                        onChanged: _setExposure,
                      ),
                    ),
                  ),
                  GestureDetector(
                    onTap: () => _setExposure(0),
                    child: const Text('0', style: TextStyle(color: Colors.white70, fontSize: 11)),
                  ),
                ]),
              ),
            ),
          // أزرار الزوم السريعة 1x / 1.5x / 2x
          Positioned(
            bottom: 10,
            child: _zoomBar(),
          ),
        ]),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Column(children: [
            Expanded(child: _preview()),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _autoCap && _stableHits > 0
                    ? 'ثبّت إيدك... جاري الالتقاط'
                    : (widget.receiptQuality && !widget.single
                        ? '${widget.title} — الصفحة ${_count + _pendingCount + 1}'
                        : widget.title),
                style: TextStyle(
                    color: _autoCap && _stableHits > 0 ? Colors.greenAccent : kAccent,
                    fontSize: 15,
                    fontWeight: FontWeight.w600),
              ),
            ),
            // صف الأيقونات: إغلاق، فلاش، دقة، شبكة، معرض
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              child: Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
                _icon(Icons.close_rounded, 'إغلاق', _finish),
                _icon(_flashIcons[_flash], 'فلاش', _cycleFlash, on: _flash != 0),
                _icon(Icons.high_quality_rounded, widget.receiptQuality ? 'دقة: إيصالات عالية' : (_detailedCapture ? 'دقة: أعلى' : 'دقة: ${resShort(gResLevel)}'), _pickRes, on: widget.receiptQuality || gResLevel > 0),
                _icon(Icons.grid_3x3_rounded, 'شبكة', _toggleGrid, on: _grid),
                if (widget.onGallery != null) _icon(Icons.photo_library_rounded, 'معرض', _gallery),
              ]),
            ),
            // صف التصوير: المصغّرة (+ مسح آخر لقطة)، الزر في المنتصف بالظبط، تم
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
              child: Row(children: [
                Expanded(
                  child: Align(alignment: Alignment.centerLeft, child: _thumbBox()),
                ),
                GestureDetector(
                  onTap: _shot,
                  child: Container(
                    width: 78,
                    height: 78,
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: _autoCap && _stableHits > 0 ? Colors.greenAccent : kAccent, width: 4),
                    ),
                    child: Container(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _shooting ? Colors.white54 : Colors.white,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: (!widget.single && (_count > 0 || _pendingCount > 0))
                        ? InkResponse(
                            onTap: _shooting ? null : _finish,
                            radius: 36,
                            child: Container(
                              width: 64,
                              height: 48,
                              decoration: BoxDecoration(
                                  color: kAccent, borderRadius: BorderRadius.circular(10)),
                              child: Icon(Icons.check_rounded, color: pal.onAccent, size: 30),
                            ),
                          )
                        : const SizedBox(width: 64),
                  ),
                ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}



/// مكان الإيصال الجديد على الصفحة: بينزل الأول في مكان فاضي (خانة فاضية
/// ٣×٥)، ولو مفيش مكان الصفحة بتكبر على جنب وبييجي في العمود الجديد.
/// اسحبه بصباع للتحكم في مكانه، وكبّره/صغّره بصباعين أو بالشريط، وبعدين ✓.
class ReceiptPlaceScreen extends StatefulWidget {
  final String page;
  final String receipt;
  const ReceiptPlaceScreen({super.key, required this.page, required this.receipt});
  @override
  State<ReceiptPlaceScreen> createState() => _ReceiptPlaceScreenState();
}

class _ReceiptPlaceScreenState extends State<ReceiptPlaceScreen> {
  double? pageAspect; // عرض/طول الصفحة الأصلية
  double receiptAspect = 0.7;
  bool expanded = false;
  double cx = 0.5, cy = 0.5, rw = 0.3, _w0 = 0.3;
  bool ready = false;

  double get finalAspect => (pageAspect ?? 0.7) * (expanded ? 4 / 3 : 1);

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      final pBytes = await File(widget.page).readAsBytes();
      final pSize = await imageSize(pBytes);
      final rSize = await imageSize(await File(widget.receipt).readAsBytes());
      // نسخة صغيرة من الصفحة عشان نلاقي أول خانة فاضية بسرعة
      final small = await decodeImage(pBytes, maxWidth: 900);
      ({int col, int row})? cell;
      try {
        final bd = await small.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (bd != null) {
          cell = sheetFirstEmptyCell(_bytesOf(bd), small.width, small.height);
        }
      } finally {
        small.dispose();
      }
      if (!mounted) return;
      final pa = pSize.h <= 0 ? 0.7 : pSize.w / pSize.h;
      final ra = rSize.h <= 0 ? 0.7 : rSize.w / rSize.h;
      setState(() {
        pageAspect = pa;
        receiptAspect = ra;
        if (cell != null) {
          expanded = false;
          cx = (cell.col + 0.5) / kSheetCols;
          cy = (cell.row + 0.5) / kSheetRows;
          rw = math.min(1 / kSheetCols, (1 / kSheetRows) * ra / pa) * 0.94;
        } else {
          // مفيش مكان فاضي: الصفحة تكبر على جنب والإيصال ييجي في العمود الجديد
          expanded = true;
          cx = 0.125;
          cy = 0.5 / kSheetRows;
          rw = math.min(0.25, (1 / kSheetRows) * ra / (pa * 4 / 3)) * 0.94;
        }
        rw = rw.clamp(0.05, 1.0).toDouble();
        ready = true;
      });
    } catch (e, st) {
      AppLog.e('receiptPlace.init', e, st);
      if (mounted) {
        setState(() {
          pageAspect = 0.7;
          ready = true;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('مكان الإيصال'), actions: [
        IconButton(
            tooltip: 'تم',
            icon: const Icon(Icons.check_rounded),
            onPressed: ready
                ? () => Navigator.pop(
                    context, (cx: cx, cy: cy, w: rw, expanded: expanded))
                : null),
      ]),
      body: SafeArea(
        child: !ready
            ? const Center(child: CircularProgressIndicator())
            : Column(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                  child: Text(
                      expanded
                          ? 'الصورة مفيهاش مكان فاضي، فكبرت على جنب والإيصال جه في العمود الجديد. اسحبه وظبط مكانه وحجمه وبعدين ✓'
                          : 'الإيصال نزل في مكان فاضي. اسحبه وظبط مكانه وحجمه وبعدين ✓',
                      style: const TextStyle(fontSize: 13)),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: LayoutBuilder(builder: (_, box) {
                      var w = box.maxWidth, h = w / finalAspect;
                      if (h > box.maxHeight) {
                        h = box.maxHeight;
                        w = h * finalAspect;
                      }
                      final pageW = expanded ? w * 0.75 : w;
                      final rh = rw * w / receiptAspect;
                      return Center(
                        child: SizedBox(
                          width: w,
                          height: h,
                          child: GestureDetector(
                            onScaleStart: (_) => _w0 = rw,
                            onScaleUpdate: (d) => setState(() {
                              cx = (cx + d.focalPointDelta.dx / w)
                                  .clamp(0.0, 1.0)
                                  .toDouble();
                              cy = (cy + d.focalPointDelta.dy / h)
                                  .clamp(0.0, 1.0)
                                  .toDouble();
                              if (d.pointerCount > 1) {
                                rw = (_w0 * d.scale).clamp(0.05, 1.0).toDouble();
                              }
                            }),
                            child: Stack(children: [
                              Positioned.fill(
                                  child: Container(color: Colors.white)),
                              Positioned(
                                left: w - pageW,
                                top: 0,
                                width: pageW,
                                height: h,
                                child: Stack(fit: StackFit.expand, children: [
                                  Image.file(File(widget.page),
                                      fit: BoxFit.fill, cacheWidth: 1200),
                                  const CustomPaint(
                                      painter: _SheetGridPainter()),
                                ]),
                              ),
                              if (expanded)
                                Positioned(
                                  left: 0,
                                  top: 0,
                                  width: w - pageW,
                                  height: h,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                        border: Border.all(
                                            color: kAccent, width: 1.5)),
                                  ),
                                ),
                              Positioned(
                                left: cx * w - rw * w / 2,
                                top: cy * h - rh / 2,
                                width: rw * w,
                                height: rh,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                      color: Colors.white,
                                      border:
                                          Border.all(color: kAccent, width: 2)),
                                  child: Image.file(File(widget.receipt),
                                      fit: BoxFit.fill),
                                ),
                              ),
                            ]),
                          ),
                        ),
                      );
                    }),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(children: [
                    const Text('الحجم'),
                    Expanded(
                      child: Slider(
                          value: rw.clamp(0.05, 1.0).toDouble(),
                          min: 0.05,
                          max: 1,
                          onChanged: (v) => setState(() => rw = v)),
                    ),
                  ]),
                ),
              ]),
      ),
    );
  }
}

/// اختيار خانة من شيت ٣×٥ لمسح الإيصال اللي فيها من الصورة.
class SheetCellPickerPage extends StatelessWidget {
  final String path;
  const SheetCellPickerPage({super.key, required this.path});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('امسح إيصال من الصورة')),
      body: Column(children: [
        const Padding(
          padding: EdgeInsets.all(14),
          child: Text('اضغط على الإيصال اللي عايز تمسحه من الصورة (الخانة بتاعته في الشيت ٣×٥).',
              style: TextStyle(fontSize: 15)),
        ),
        Expanded(
          child: FutureBuilder<({int w, int h})>(
            future: File(path).readAsBytes().then(imageSize),
            builder: (ctx, snap) {
              if (!snap.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              final sz = snap.data!;
              final aspect = sz.h <= 0 ? 0.7 : sz.w / sz.h;
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: AspectRatio(
                    aspectRatio: aspect,
                    child: LayoutBuilder(builder: (ctx, bc) {
                      return GestureDetector(
                        onTapDown: (d) {
                          final col = (d.localPosition.dx / bc.maxWidth * kSheetCols)
                              .floor()
                              .clamp(0, kSheetCols - 1);
                          final row = (d.localPosition.dy / bc.maxHeight * kSheetRows)
                              .floor()
                              .clamp(0, kSheetRows - 1);
                          Navigator.pop(context, (col: col, row: row));
                        },
                        child: Stack(fit: StackFit.expand, children: [
                          Image.file(File(path), fit: BoxFit.fill),
                          const CustomPaint(painter: _SheetGridPainter()),
                        ]),
                      );
                    }),
                  ),
                ),
              );
            },
          ),
        ),
      ]),
    );
  }
}

class _SheetGridPainter extends CustomPainter {
  const _SheetGridPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.red.withValues(alpha: 0.75)
      ..strokeWidth = 2;
    for (var i = 1; i < kSheetCols; i++) {
      final x = size.width * i / kSheetCols;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (var i = 1; i < kSheetRows; i++) {
      final y = size.height * i / kSheetRows;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
    canvas.drawRect(Offset.zero & size, paint..style = PaintingStyle.stroke);
  }

  @override
  bool shouldRepaint(_SheetGridPainter old) => false;
}

class ReceiptsScreen extends StatefulWidget {
  final Session session;
  const ReceiptsScreen({super.key, required this.session});
  @override
  State<ReceiptsScreen> createState() => _ReceiptsScreenState();
}

class _ReceiptsScreenState extends State<ReceiptsScreen> {
  List<String> imgs = [];
  Tag? tag;
  File? built;
  bool busy = false;
  bool loaded = false;
  ScanFilter filter = ScanFilter.receipt;
  String? progress;
  final Set<String> noTags = {}; // إيصالات من غير ورقة
  final Set<String> kept = {}; // إيصالات متعلّم عليها "احتفظ بيها" (بتروح الأرشيف بعد الإرسال)
  final Map<String, String> _ocr = {}; // كاش نص الـ OCR في الجلسة (الدائم في Store)
  final _searchCtrl = TextEditingController();
  String _ocrProgress = '';
  bool _ocrRunning = false;
  String? _selected; // الصورة المحددة: الإيصال الجديد بيتحط جواها (خانة فاضية ٣×٥)
  final Set<String> _shareSel = {}; // تحديد أكتر من صورة للمشاركة (واحدة بس = تحديد الإضافة جواها)

  /// حالة الورقة/المحفوظ/التحديد بتتنقل للمسار الجديد بعد أي تعديل،
  /// فالورقة عمرها ما تظهر لوحدها على صفحة ملف اتعدّلت (تنضاف بس لما يضيفها بنفسه).
  void _carryPageState(String old, String neu) {
    if (noTags.remove(old)) noTags.add(neu);
    if (kept.remove(old)) kept.add(neu);
    if (_selected == old) _selected = neu;
    if (_shareSel.remove(old)) _shareSel.add(neu);
  }

  /// زرار ورقة البيانات تبديل إظهار/إخفاء بإيد الموظف بس: دوسة تظهرها
  /// ودوسة تانية تشيلها وترجّع الصفحة زي ما كانت بالظبط (صفحة الملف ترجع
  /// «زي ما هي» من غير ورقة جديدة ومن غير تحذير عند الإرسال).
  Future<void> _addTag(String path) async {
    final show = noTags.contains(path);
    if (show) {
      await Store.showTag(path);
    } else {
      await Store.hideTag(path);
    }
    if (built != null) await Store.clearPdf(); // الـ PDF القديم مبقاش مظبوط
    if (!mounted) return;
    setState(() {
      if (show) {
        noTags.remove(path);
      } else {
        noTags.add(path);
      }
      built = null;
    });
    snack(context,
        show ? 'اتضافت ورقة البيانات على الصفحة' : 'اتشالت ورقة البيانات من الصفحة');
  }


  /// تعليم إيصال "احتفظ بيها": بعد الإرسال وعدّي ١٢ ساعة يروح للأرشيف بدل ما يتمسح.
  Future<void> _toggleKeep(String path) async {
    final v = !kept.contains(path);
    await Store.setKept(path, v);
    if (!mounted) return;
    setState(() {
      if (v) {
        kept.add(path);
      } else {
        kept.remove(path);
      }
    });
    snack(context, v ? 'هتتحفظ في الأرشيف لما تمسحها من "ملفاتي"' : 'اتشالت من المحفوظات');
  }

  /// البحث في نص الإيصالات: بيقرأ OCR لأي إيصال متقريش (أول مرة بس) والنتايج بتظهر أول بأول.
  Future<void> _onSearchChanged() async {
    setState(() {});
    if (_searchCtrl.text.trim().isEmpty) {
      if (mounted) setState(() => _ocrProgress = '');
      return;
    }
    if (_ocrRunning) return;
    _ocrRunning = true;
    try {
      final all = List.of(imgs);
      var done = 0;
      for (final p in all) {
        if (!mounted || _searchCtrl.text.trim().isEmpty) return;
        if (_ocr.containsKey(p)) continue;
        final cached = await Store.ocrText(p);
        if (cached != null) {
          _ocr[p] = cached;
        } else {
          if (mounted) setState(() => _ocrProgress = 'بنقرأ نص الإيصالات… ${done + 1}/${all.length}');
          try {
            final t = (await readAllTextRows(p)).join('\n');
            _ocr[p] = t;
            await Store.setOcrText(p, t);
          } catch (e, st) {
            AppLog.e('receipts.ocr', e, st);
            _ocr[p] = '';
          }
        }
        done++;
        if (mounted) setState(() {});
      }
    } finally {
      _ocrRunning = false;
      if (mounted) setState(() => _ocrProgress = '');
    }
  }

  /// تصوير بطاقة: وش وضهر بالماسح، بيتركّبوا على ورقة واحدة وتتحفظ كإيصال عادي في القايمة.
  // زرار البطاقة اتشال من الإيصالات (البطاقة مكانها في الاسكنر) — الدالة متسابة لو رجعت
  // ignore: unused_element
  Future<void> _addIdCard() async {
    if (!await askYesNo(context, 'تصوير بطاقة',
        'هتصوّر وش البطاقة الأول، وبعدين ضهرها، وهيتركبوا في صفحة واحدة تتحفظ هنا.',
        yes: 'ابدأ', no: 'إلغاء')) {
      return;
    }
    final engine = await Store.scanEngineReceipts();
    final mode = engine == 2 ? ScannerMode.full : ScannerMode.base;
    if (!mounted) return;
    final tmpFaces = <String>[];
    final front = await _idFace(mode, tmpFaces);
    if (front.isEmpty || !mounted) return;
    if (!await askYesNo(context, 'اتصوّر الوش ✓', 'دلوقتي صوّر ضهر البطاقة.',
        yes: 'تصوير', no: 'إلغاء')) {
      return;
    }
    if (!mounted) return;
    final back = await _idFace(mode, tmpFaces);
    if (back.isEmpty || !mounted) {
      for (final t in tmpFaces) {
        await Store.del(t);
      }
      return;
    }
    setState(() => busy = true);
    String? tmp;
    try {
      final bytes = await composeIdCard(front.first, back.first);
      final d = await Store.dir();
      tmp = '${d.path}/idcard_${DateTime.now().microsecondsSinceEpoch}.png';
      await File(tmp).writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      if (!await confirmImageNotDuplicate(context, tmp, imgs,
          where: 'ملف الإيصالات ده')) {
        if (mounted) snack(context, 'اتلغى الحفظ عشان الصورة مكررة');
        return;
      }
      final saved = await persistImage(tmp, 'r_${DateTime.now().microsecondsSinceEpoch}.jpg',
          filter: ScanFilter.original, applyNow: false, profile: ImageQualityProfile.receipts);
      await Store.addToDraft(saved);
      // صفحة البطاقة جاهزة بخلفية بيضا: مفيش فلتر إيصال تلقائي عليها
      await Store.setEnhanced(saved, true);
      if (!mounted) return;
      setState(() {
        imgs.add(saved);
        built = null;
      });
      HapticFeedback.lightImpact();
      final idx = imgs.length - 1;
      final savedPath = imgs[idx];
      await _edit(idx, tab: 2);
      await _ensureReceiptFiltered(idx, savedPath); // هيتخطاها: البطاقة متعلّمة جاهزة
    } catch (e, st) {
      AppLog.e('receipts.idCard', e, st);
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (tmp != null) await Store.del(tmp);
      for (final t in tmpFaces) {
        await Store.del(t); // نسخ مؤقتة من كاميرا A2R (البطاقة نفسها اتحفظت كصفحة واحدة)
      }
      if (mounted) setState(() => busy = false);
    }
  }

  /// وش/ضهر البطاقة: ماسح جوجل زي الأول؛ ولو فشل دلوقتي (R3) كاميرا A2R تفتح فعلاً وبعدها القص.
  Future<List<String>> _idFace(ScannerMode mode, List<String> tmpFaces) async {
    final before = (await SharedPreferences.getInstance()).getInt('scannerFailedAt');
    if (!mounted) return const [];
    final r = await scanImages(context, 1, mode: mode, camFallback: true, profile: ImageQualityProfile.receipts);
    if (r.isNotEmpty || !mounted) return r;
    final after = (await SharedPreferences.getInstance()).getInt('scannerFailedAt');
    if (after == null || after == before || !mounted) return const []; // اتلغى
    if (!await ensureCamera(context) || !mounted) return const [];
    String? shot;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => A2RCameraScreen(
          title: 'بطاقة',
          receiptQuality: true,
          single: true,
          onShot: (p) async {
            shot = p;
            return const A2RCamState(close: true);
          },
        ),
      ),
    );
    final s0 = shot;
    if (s0 == null || !mounted) return const [];
    final saved = await persistImage(s0, 'idf_${DateTime.now().microsecondsSinceEpoch}.jpg',
        filter: ScanFilter.original, applyNow: false, profile: ImageQualityProfile.receipts);
    tmpFaces.add(saved);
    _lastScanManual = true; // القص التلقائي يشتغل
    if (!mounted) return const [];
    final out = await Navigator.push<String>(
        context, MaterialPageRoute(builder: (_) => EditorPage(path: saved, prefix: 'idf_', initialTab: 0)));
    if (out == null) return [saved];
    if (out == kRetake || out == kDelete) return const [];
    final path = parseEditorResult(out).path;
    if (path != saved) tmpFaces.add(path);
    return [File(path).existsSync() ? path : saved];
  }

  @override
  void initState() {
    super.initState();
    _extStartWatch();
    unawaited(ExternalOrigin.load(false).then((o) {
      _ext = o;
      if (mounted && loaded) unawaited(_extBaselineIfNeeded());
    }));
    _load();
  }

  // --- حفظ ملف مفتوح من بره على نفس الملف أو ملف جديد ---
  ExternalOrigin? _ext;
  bool _extDirty = false;
  bool _extBusy = false;
  bool _extLeaving = false;
  Timer? _extTimer;

  String _extSnapshotLegacy() =>
      ExternalSave.snapOf(imgs, 'noTags=${(noTags.toList()..sort()).join(',')}');

  Future<String> _extSnapshot() => ExternalSave.snapOfAsync(imgs,
      'noTags=${(noTags.toList()..sort()).join(',')} filter=${filter.name} who=${widget.session.who}');

  void _extStartWatch() {
    _extTimer?.cancel();
    _extTimer =
        Timer.periodic(const Duration(milliseconds: 900), (_) => unawaited(_extCheck()));
  }

  /// أول ما الشاشة تجهز: لو ده أول فتح للملف، الحالة الحالية هي الأساس
  /// (مش تعديل). أي اختلاف بعد كده = تعديل يظهر له اختيار الحفظ.
  Future<void> _extBaselineIfNeeded() async {
    final o = _ext;
    if (o == null) return;
    // أول فتح: الحالة الحالية هي الأساس. بصمة قديمة (قبل البصمة الشاملة)
    // ومفيش تعديل عليها: بتترقّى للجديدة بهدوء عشان الشريط ميظهرش على
    // الفاضي بعد التحديث، ولو عليها تعديل لسه متحفظش الشريط يفضل ظاهر
    if (o.snap.isEmpty ||
        (!o.snap.startsWith('v2:') && _extSnapshotLegacy() == o.snap)) {
      o.snap = await _extSnapshot();
      await _extPersist();
    }
    await _extCheck();
  }

  bool _extChecking = false;

  Future<void> _extCheck() async {
    unawaited(_undo.tick());
    final o = _ext;
    if (!mounted || o == null || o.snap.isEmpty || _extChecking) return;
    _extChecking = true;
    try {
      final dirty = await _extSnapshot() != o.snap;
      if (mounted && dirty != _extDirty) setState(() => _extDirty = dirty);
    } finally {
      _extChecking = false;
    }
  }

  Future<void> _extPersist() async {
    await ExternalOrigin.store(false, _ext);
  }

  Future<({Uint8List bytes, String ext})> _extOutput(bool same) async {
    final o = _ext!;
    if (imgs.isEmpty) {
      throw ExternalSaveError(
          'مفيش صفحات في «${o.name}» دلوقتي، فمش هنكتب ملف فاضي فوق الأصلي. ضيف صفحة أو اخرج من غير حفظ.');
    }
    final f = await buildReceiptsPdf(widget.session, List.of(imgs));
    return (bytes: await f.readAsBytes(), ext: 'pdf');
  }

  /// حفظ التعديل: same = فوق الأصلي بنفس الـ URI في مكانه، وغير كده
  /// ملف جديد بمختار النظام. بيرجّع true لو اتحفظ فعلاً.
  Future<bool> _extDoSave(bool same) async {
    final o = _ext;
    if (o == null || _extBusy) return false;
    setState(() => _extBusy = true);
    File? tmp;
    try {
      final out = await _extOutput(same);
      tmp = File(
          '${(await Store.dir()).path}/extsave_${DateTime.now().microsecondsSinceEpoch}.${out.ext}');
      await tmp.writeAsBytes(out.bytes, flush: true);
      if (!mounted) return false;
      if (same) {
        // إذن الكتابة موجود: كتابة مباشرة. العنوان قراية بس (اتفتح من
        // تطبيق تاني): اختيار نفس الملف مرة واحدة من مختار النظام
        // بإذن كتابة ثابت، وبعدها الكتابة فوقه والحفظ الجاي مباشر
        final outcome = await ExternalSave.saveSameInteractive(context, o, tmp.path,
            persistOrigin: _extPersist);
        if (outcome == ExternalSameOutcome.wantNew && mounted) {
          setState(() => _extBusy = false);
          return await _extDoSave(false);
        }
        if (outcome != ExternalSameOutcome.saved) return false;
        o.snap = await _extSnapshot();
        await _extPersist();
        if (mounted) {
          setState(() => _extDirty = false);
          snack(context, 'اتحفظ على نفس الملف: ${o.name}');
        }
        return true;
      }
      final created = await ExternalSave.createFile(
          ExternalSave.suggestedName(o, out.ext), ExternalSave.mimeOfExt(out.ext));
      if (created == null || created.uri.isEmpty) return false; // لغى: مفيش حفظ صامت
      final w = await ExternalSave.writeUri(created.uri, tmp.path);
      if (w.error != null) {
        if (mounted) {
          snack(context, 'تعذر إنشاء الملف الجديد: ${w.error} (مفيش حاجة اتحفظت في مكان تاني)');
        }
        return false;
      }
      _ext = ExternalOrigin(
          uri: created.uri,
          name: created.name.isEmpty ? ExternalSave.suggestedName(o, out.ext) : created.name,
          mime: created.mime.isEmpty ? ExternalSave.mimeOfExt(out.ext) : created.mime,
          snap: await _extSnapshot());
      await _extPersist();
      if (mounted) {
        setState(() => _extDirty = false);
        snack(context, 'اتعمل ملف جديد: ${_ext!.name}');
      }
      return true;
    } on ExternalSaveError catch (e) {
      if (!mounted) return false;
      if (same && e.offerNew) {
        final wantNew =
            await askExternalNewInstead(context, 'مينفعش الحفظ على نفس الملف', e.message);
        if (wantNew && mounted) {
          setState(() => _extBusy = false);
          return await _extDoSave(false);
        }
        return false;
      }
      snack(context, e.message);
      return false;
    } catch (e, st) {
      AppLog.e('extSave.receipts', e, st);
      if (mounted) snack(context, 'تعذر حفظ التعديل: ${errText(e)}');
      return false;
    } finally {
      if (tmp != null) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      if (mounted && _extBusy) setState(() => _extBusy = false);
    }
  }

  /// خروج وفي تعديل متحفظش على الأصل: نفس الاختيارين + خروج من غير حفظ.
  Future<void> _extAskExit() async {
    final o = _ext;
    if (o == null || _extBusy) return;
    final choice = await askExternalSave(context, o.name);
    if (!mounted || choice == null) return;
    if (choice == 'exit') {
      setState(() => _extLeaving = true);
      Navigator.pop(context);
      return;
    }
    if (await _extDoSave(choice == 'same') && mounted) Navigator.pop(context);
  }

  Widget _extBar() => _ext == null || !_extDirty
      ? const SizedBox.shrink()
      : externalSaveBar(
          name: _ext!.name,
          busy: _extBusy,
          onSame: () => unawaited(_extDoSave(true)),
          onNew: () => unawaited(_extDoSave(false)));

  // --- التراجع العام (تعديل/حذف/إضافة/ترتيب/ورقة/فلتر على الكل) ---
  late final ScreenUndo _undo = ScreenUndo(
    fingerprint: () async {
      final p = await SharedPreferences.getInstance();
      return '${await _extSnapshot()}#kept=${(kept.toList()..sort()).join(',')}'
          '#pdf=${p.getString('pdfPath') ?? ''}';
    },
    capture: (fp) async {
      final pdf = (await SharedPreferences.getInstance()).getString('pdfPath');
      return ScreenUndo.snap(
        fp,
        List.of(imgs),
        [
          for (final k in SavedSlots.rcKeys)
            if (k != 'extOriginReceipts') k,
          'filter', 'kept',
        ],
        extraFiles: [?pdf],
      );
    },
    restore: (snap) async {
      await ScreenUndo.applySnap(snap, cleanPaths: List.of(imgs));
      await _load(fromUndo: true);
      await _extCheck();
    },
    isBusy: () => busy || _extBusy || !loaded,
    onChanged: () {
      if (mounted) setState(() {});
    },
    onError: (m) {
      if (mounted) snack(context, m);
    },
  );

  @override
  void dispose() {
    _extTimer?.cancel();
    _undo.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load({bool fromUndo = false}) async {
    final d = await Store.draft();
    final t = await receiptTag(1000, widget.session);
    if (await Store.refreshPdfForAccount(widget.session) && mounted) {
      snack(context, 'ملف PDF الإيصالات اتعمل تاني بالبيانات الجديدة');
    }
    final f = await Store.pdf();
    final used = await Store.pdfImgs();
    final fl = await Store.filter();
    final nts = <String>{};
    final kp = <String>{};
    for (final x in d) {
      if (await Store.tagHidden(x)) nts.add(x);
      if (await Store.isKept(x)) kp.add(x);
    }
    File? b;
    if (f != null && d.isNotEmpty && used.length == d.length) {
      var same = true;
      for (var i = 0; i < d.length; i++) {
        if (d[i] != used[i]) same = false;
      }
      if (same) b = f.file;
    }
    if (!mounted) return;
    setState(() {
      noTags
        ..clear()
        ..addAll(nts);
      kept
        ..clear()
        ..addAll(kp);
      imgs = d;
      tag = t;
      built = b;
      filter = fl;
      loaded = true;
      _shareSel.removeWhere((p) => !d.contains(p));
      _selected = _shareSel.length == 1 ? _shareSel.first : null;
    });
    if (fromUndo) return;
    unawaited(_extBaselineIfNeeded());
    final lost = await takeLostPick('receipts');
    if (lost != null && mounted) {
      await _saveAll([lost]);
      _lastScanManual = true;
      if (mounted && imgs.isNotEmpty) await _edit(imgs.length - 1, tab: 2);
      return;
    }
    if (d.isEmpty && mounted) await _chooseSource();
  }

  /// أول ما تفتح إيصالات الدفع وهي فاضية: اختار ماسح جوجل ولا كاميرا A2R ولا معرض.
  Future<void> _chooseSource() async {
    if (!mounted) return;
    final c = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.add_a_photo_rounded),
            title: const Text('كاميرا'),
            onTap: () => Navigator.pop(ctx, 'google'),
          ),
          ListTile(
            leading: const Icon(Icons.camera_rounded),
            title: const Text('كاميرا A2R'),
            onTap: () => Navigator.pop(ctx, 'a2r'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library_rounded),
            title: const Text('معرض'),
            onTap: () => Navigator.pop(ctx, 'gallery'),
          ),
          ListTile(
            leading: const Icon(Icons.picture_as_pdf_rounded),
            title: const Text('ملف PDF'),
            subtitle: const Text('صفحاته تبقى صفحات ملف الإيصالات'),
            onTap: () => Navigator.pop(ctx, 'pdf'),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (!mounted) return;
    switch (c) {
      case 'google':
        await Store.setScanEngineReceipts(2);
        await _addGoogle();
        // لو ماسح جوجل مش شغال على الموبايل ده، نكمل بكاميرا A2R تلقائياً
        if (_scannerFailed && mounted && imgs.isEmpty) await _addA2R();
        break;
      case 'a2r':
        await Store.setScanEngineReceipts(0);
        await _addA2R();
        break;
      case 'gallery':
        await _addGallery();
        break;
      case 'pdf':
        await _openPdfIntoFile();
        break;
    }
  }

  A2RCamState _camState({bool close = false}) =>
      A2RCamState(count: imgs.length, thumb: imgs.isEmpty ? null : imgs.last, close: close);

  /// كاميرا التطبيق (شكل كام اسكنر): كل صورة بتتحفظ وتتفتح للتعديل، والكاميرا تفضل مفتوحة والعداد بيزيد.
  /// زرار "تصوير": بيلتزم بمحرك التصوير المختار (ماسح جوجل أو كاميرا A2R) من الإعدادات
  /// أو من اختيارك في أول مرة. ماسح جوجل بيصغّر الصورة الناتجة، فلو الأرقام الصغيرة بتضيع
  /// اختار كاميرا A2R.
  Future<void> _add() async {
    if (_selected != null) {
      await _addIntoSelected(gallery: false);
      return;
    }
    final engine = await Store.scanEngineReceipts();
    final perf = await Store.perfMode();
    if (!mounted) return;
    if (engine >= 1 && !_scannerFailed && perf != PerfMode.lite) {
      await _addGoogle(full: engine == 2);
      // لو الماسح فشل دلوقتي (مش متاح) نكمل بكاميرا A2R تلقائياً
      if (_scannerFailed && mounted) await _addA2R();
    } else {
      await _addA2R();
    }
  }

  /// لو الموظف خرج من شاشة التعديل بدون حفظ: بنطبّق الفلتر المختار على الصورة.
  Future<void> _ensureReceiptFiltered(int idx, String savedPath) async {
    if (!mounted || filter == ScanFilter.original || idx < 0 || idx >= imgs.length || imgs[idx] != savedPath) {
      return;
    }
    if (await Store.enhanced(savedPath)) return; // متحسّنة من ماسح جوجل الكامل: مفيش فلتر تاني
    try {
      final next = await renderEditedPage(savedPath, 'r_',
          await Store.editOf(savedPath) ?? EditParams(filter: filter));
      await Store.replaceInDraft(savedPath, next);
      if (mounted && idx < imgs.length && imgs[idx] == savedPath) {
        setState(() {
          imgs[idx] = next;
          _carryPageState(savedPath, next);
          built = null;
        });
      }
    } catch (e, st) {
      AppLog.e('receipts.lateFilter', e, st);
    }
  }

  /// ماسح جوجل الذكي: صورة واحدة مقصوصة جاهزة، بعدها شاشة التعديل، وبعدها نرجع لشاشة الإيصالات
  /// (لإنشاء الـ PDF أو إضافة صور تانية).
  Future<void> _addGoogle({bool full = false}) async {
    final paths = await scanImages(context, 1,
        mode: receiptScannerMode(filter,full), camFallback: true, profile: ImageQualityProfile.receipts);
    if (paths.isEmpty || !mounted) return;
    final manual = _lastScanManual;
    final enhanced = _lastScanEnhanced && !manual; // متحسّنة من جوجل: منطبّقش فلتر الإيصال عليها
    final start = imgs.length;
    await _saveAll(paths, quick: true, keepOriginal: !manual, preEnhanced: enhanced);
    _lastScanManual = manual;
    for (var i = start; i < imgs.length; i++) {
      if (!mounted) break;
      final savedPath = imgs[i];
      final retake = await _edit(i, tab: manual ? 0 : 2, fromCam: true);
      if (retake && mounted) {
        await _addGoogle(full: full); // إعادة أخذ
        break;
      }
      await _ensureReceiptFiltered(i, savedPath);
    }
  }

  /// كاميرا A2R: صورة واحدة، بعدها التعديل، ولما يخلص تقفل الكاميرا وترجع لشاشة الإيصالات
  /// (لإنشاء الـ PDF أو إضافة صور تانية).
  Future<void> _addA2R() async {
    if (!await ensureCamera(context)) return;
    if (!mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => A2RCameraScreen(
          title: 'إيصالات الدفع',
          receiptQuality: true,
          single: false,
          count: imgs.length,
          thumb: imgs.isEmpty ? null : imgs.last,
          onShot: (p) async {
            _lastScanManual = true; // من غير قص: شاشة التعديل تحدد حدود الورقة تلقائياً
            final before = imgs.length;
            await _saveAll([p], quick: true); // من غير فلتر على الصورة الكاملة: شاشة التعديل بتطبّقه
            if (mounted && imgs.length > before) {
              final idx = imgs.length - 1;
              final savedPath = imgs[idx];
              final retake = await _edit(idx, tab: 2, fromCam: true);
              if (retake && mounted) return _camState(); // إعادة أخذ: الصفحة اتمسحت والكاميرا مفتوحة
              await _ensureReceiptFiltered(idx, savedPath);
            }
            return _camState(close: imgs.length > before);
          },
          // التصوير السريع المتتالي: قص تلقائي بالإطار المكتشف + فلتر الإيصال في الخلفية من غير فتح المحرر
          onFastShot: (p, quad) => _fastSave(p, quad),
          onUndoLast: _undoLastShot,
          onGallery: () async {
            final before = imgs.length;
            await _addGallery();
            return _camState(close: imgs.length > before);
          },
        ),
      ),
    );
  }

  /// لقطة سريعة: بتحفظ الصورة مقصوصة ومفلترة جاهزة على طول. الموظف يقدر يفتحها في المحرر بعدين لو عايز يظبطها.
  Future<A2RCamState?> _fastSave(String src, List<Offset>? quad) async {
    String? saved;
    try {
      if (!await confirmImageNotDuplicate(context, src, imgs,
          where: 'ملف الإيصالات ده')) {
        return A2RCamState(
            count: imgs.length,
            thumb: imgs.isEmpty ? null : imgs.last,
            warning: 'الصورة مكررة، متتحفظتش');
      }
      saved = await persistImage(src, 'r_${DateTime.now().microsecondsSinceEpoch}.jpg',
          filter: ScanFilter.original, applyNow: false, profile: ImageQualityProfile.receipts);
      var path = saved;
      final stillQuad = await detectDocQuad(saved);
      if (stillQuad != null || filter != ScanFilter.original) {
        path = await renderEditedPage(saved, 'r_', EditParams(quad: stillQuad, filter: filter));
        await Store.del(saved);
        saved = null;
      }
      await Store.addToDraft(path);
      if (mounted) {
        setState(() {
          imgs.add(path);
          built = null;
        });
      }
      final warn = stillQuad == null
          ? 'حدود الإيصال مش واضحة. الصورة كاملة محفوظة، افتح القص وحدد الأركان بإيدك'
          : await qualityWarning(path, sheet: true);
      return A2RCamState(count: imgs.length, thumb: path, warning: warn);
    } catch (e, st) {
      AppLog.e('receipts.fastSave', e, st);
      if (saved != null) await Store.del(saved);
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
      return null;
    }
  }

  /// مسح آخر لقطة من جوه الكاميرا (في وضع التصوير السريع).
  Future<A2RCamState?> _undoLastShot() async {
    if (imgs.isEmpty) return _camState();
    final p = imgs.last;
    if (mounted) {
      setState(() {
        imgs.removeLast();
        built = null;
      });
    }
    await Store.unlistFromDraft(p);
    await Store.del(p);
    return _camState();
  }

  /// من المعرض: منتقي الصور بتاع النظام مباشرة وتقدر تحدد أكتر من صورة.
  /// كل صورة بتتحفظ الأول، وبعدين شاشة التعديل بتفتح لكل واحدة (ارجع لتتخطاها وتفضل محفوظة).
  Future<void> _addGallery() async {
    if (_selected != null) {
      await _addIntoSelected(gallery: true);
      return;
    }
    await markPickTarget('receipts');
    List<XFile> xs;
    try {
      xs = await ImagePicker().pickMultiImage(); // الأصل من غير تصغير أو إعادة ضغط
    } catch (e, st) {
      AppLog.e('_addGallery', e, st);
      if (mounted) snack(context, 'تعذر فتح المعرض');
      return;
    } finally {
      await clearPickTarget();
    }
    if (xs.isEmpty || !mounted) return;
    _lastScanManual = true; // صور من غير قص: شاشة التعديل تحدد حدود الورقة تلقائياً
    final start = imgs.length;
    await _saveAll(xs.map((e) => e.path).toList(), quick: true);
    for (var i = start; i < imgs.length; i++) {
      if (!mounted) break;
      final savedPath = imgs[i];
      await _edit(i, tab: 2);
      await _ensureReceiptFiltered(i, savedPath);
    }
  }


  void _toggleSelect(String path) {
    setState(() {
      if (!_shareSel.remove(path)) _shareSel.add(path);
      // صورة واحدة محددة = الإضافة جواها زي ما كانت، وأكتر من واحدة = تحديد للمشاركة بس
      _selected = _shareSel.length == 1 ? _shareSel.first : null;
    });
    if (_shareSel.length == 1) {
      snack(context, 'الصورة دي محددة: الإيصال الجديد هينزل في مكان فاضي جواها وتقدر تتحكم في مكانه وحجمه، وزر المشاركة هيشاركها هي');
    } else if (_shareSel.length > 1) {
      snack(context, 'محدد ${_shareSel.length} صورة — زر المشاركة هيشارك المحدد بس');
    }
  }

  /// مشاركة صورة واحدة (أو المحدد كله لو في تحديد): يختار صورة ولا PDF.
  /// نفس الصفحة النهائية بالورقة، ومبيعلّمش الملف إنه اتبعت.
  Future<void> _sharePage(String path, BuildContext ctx) async {
    final targets = _shareSel.isNotEmpty
        ? [for (final p in imgs) if (_shareSel.contains(p)) p]
        : [path];
    if (targets.isEmpty) return;
    final n = targets.length;
    final c = await showModalBottomSheet<String>(
      context: ctx,
      showDragHandle: true,
      builder: (bctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.image_rounded),
            title: Text(n > 1 ? 'مشاركة $n صورة' : 'مشاركة صورة'),
            onTap: () => Navigator.pop(bctx, 'img'),
          ),
          ListTile(
            leading: const Icon(Icons.picture_as_pdf_rounded),
            title: Text(n > 1 ? 'مشاركة PDF فيه $n صفحة' : 'مشاركة PDF'),
            onTap: () => Navigator.pop(bctx, 'pdf'),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (c == null || !mounted) return;
    setState(() {
      busy = true;
      progress = '0/$n';
    });
    final files = <String>[];
    try {
      if (c == 'pdf') {
        final f = await buildReceiptsPdf(widget.session, targets,
            onProgress: (d, t) {
          if (mounted) setState(() => progress = '$d/$t');
        });
        files.add(f.path);
      } else {
        final dir = Directory(
            '${(await getTemporaryDirectory()).path}/share_${DateTime.now().microsecondsSinceEpoch}');
        await dir.create(recursive: true);
        for (var i = 0; i < n; i++) {
          final bytes = await composeReceiptImage(targets[i], widget.session,
              pageLabel: '${i + 1} / $n');
          final f = File('${dir.path}/${widget.session.pdfName}_${i + 1}.jpg');
          await f.writeAsBytes(bytes, flush: true);
          files.add(f.path);
          if (mounted) setState(() => progress = '${i + 1}/$n');
        }
      }
    } catch (e, st) {
      AppLog.e('receipts.sharePage', e, st);
      if (mounted) snack(context, 'تعذر تجهيز المشاركة: ${errText(e)}');
      files.clear();
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          progress = null;
        });
      }
    }
    if (files.isEmpty || !ctx.mounted) return;
    await shareFiles(ctx, files);
  }

  /// إيصال واحد جديد (كاميرا/ماسح/معرض) جاهز يتحط جوه الصورة المحددة.
  /// بيرجّع مساره بعد القص والفلتر، أو null لو اتلغى.
  Future<String?> _captureOneReceipt({required bool gallery}) async {
    String? raw;
    var enhanced = false;
    if (gallery) {
      await markPickTarget('receipts');
      try {
        final x = await ImagePicker().pickImage(source: ImageSource.gallery);
        raw = x?.path;
      } catch (e, st) {
        AppLog.e('receipts.oneGallery', e, st);
        if (mounted) snack(context, 'تعذر فتح المعرض');
        return null;
      } finally {
        await clearPickTarget();
      }
      _lastScanManual = true;
    } else {
      final engine = await Store.scanEngineReceipts();
      final perf = await Store.perfMode();
      if (!mounted) return null;
      if (engine >= 1 && !_scannerFailed && perf != PerfMode.lite) {
        final paths = await scanImages(context, 1,
            mode: receiptScannerMode(filter, engine == 2),
            camFallback: true,
            profile: ImageQualityProfile.receipts);
        if (paths.isNotEmpty) {
          raw = paths.first;
          enhanced = _lastScanEnhanced && !_lastScanManual;
        } else if (!_scannerFailed) {
          return null;
        }
      }
      if (raw == null) {
        if (!mounted || !await ensureCamera(context) || !mounted) return null;
        String? shot;
        await Navigator.push<void>(
          context,
          MaterialPageRoute(
            builder: (_) => A2RCameraScreen(
              title: 'إيصال جديد',
              receiptQuality: true,
              single: true,
              onShot: (p) async {
                shot = p;
                return const A2RCamState(close: true);
              },
            ),
          ),
        );
        raw = shot;
        _lastScanManual = true;
      }
    }
    if (raw == null || !mounted) return null;
    if (!await confirmImageNotDuplicate(context, raw, imgs,
        where: 'ملف الإيصالات ده')) {
      return null;
    }
    final saved = await persistImage(
        raw, 'r_${DateTime.now().microsecondsSinceEpoch}.jpg',
        filter: enhanced ? ScanFilter.original : filter,
        applyNow: false,
        keepOriginal: enhanced,
        profile: ImageQualityProfile.receipts);
    if (enhanced) await Store.setEnhanced(saved, true);
    if (!mounted) {
      await Store.archivePath(saved);
      return null;
    }
    // نفس شاشة القص والفلتر بتاعة أي إيصال جديد، وبعدها يتركب جوه الشيت.
    final out = await Navigator.push<String>(
      context,
      MaterialPageRoute(
          builder: (_) => EditorPage(path: saved, prefix: 'r_', initialTab: 2)),
    );
    if (out == kDelete || out == kRetake) {
      await Store.archivePath(saved); // الموظف لغى: الصورة في «ملفاتي» مش بتتمسح
      return null;
    }
    var path = out ?? saved;
    if (out == null && !enhanced && filter != ScanFilter.original) {
      try {
        path = await renderEditedPage(
            saved, 'r_', await Store.editOf(saved) ?? EditParams(filter: filter));
      } catch (e, st) {
        AppLog.e('receipts.oneFilter', e, st);
        path = saved;
      }
    }
    return path;
  }

  /// إضافة إيصال جوه الصورة المحددة: بينزل الأول في مكان فاضي، والموظف
  /// يتحكم في مكانه وحجمه بالسحب؛ ولو مفيش مكان الصفحة بتكبر على جنب
  /// وبييجي في العمود الجديد. النسخة اللي قبل الإضافة بتفضل في «ملفاتي».
  Future<void> _addIntoSelected({required bool gallery}) async {
    final target = _selected;
    if (target == null || !imgs.contains(target)) return;
    final receipt = await _captureOneReceipt(gallery: gallery);
    if (receipt == null || !mounted) return;
    final place =
        await Navigator.push<({double cx, double cy, double w, bool expanded})>(
            context,
            MaterialPageRoute(
                builder: (_) =>
                    ReceiptPlaceScreen(page: target, receipt: receipt)));
    if (!mounted) return;
    if (place == null) {
      await Store.archivePath(receipt);
      if (mounted) snack(context, 'اتلغى، والإيصال اتحفظ في «ملفاتي»');
      return;
    }
    setState(() => busy = true);
    try {
      final neu = await addReceiptAtPlacement(target, receipt,
          cx: place.cx, cy: place.cy, w: place.w, expanded: place.expanded);
      if (!mounted) return;
      await Store.replaceInDraftArchiving(target, neu);
      await Store.archivePath(receipt); // الإيصال لوحده يفضل في «ملفاتي» برضه
      if (!mounted) return;
      setState(() {
        final i = imgs.indexOf(target);
        if (i >= 0) imgs[i] = neu;
        _carryPageState(target, neu); // الورقة متتنضافش لوحدها بعد الإضافة جوه الصورة
        _selected = neu; // التحديد يفضل على نفس الصورة لو هيضيف تاني
        built = null;
      });
      HapticFeedback.lightImpact();
      snack(context,
          place.expanded
              ? 'الصفحة كبرت على جنب والإيصال اتضاف فيها، والنسخة اللي قبلها في «ملفاتي»'
              : 'الإيصال اتضاف جوه الصورة، والنسخة اللي قبلها في «ملفاتي»');
    } catch (e, st) {
      AppLog.e('receipts.addInto', e, st);
      await Store.archivePath(receipt);
      if (mounted) snack(context, 'تعذر إضافة الإيصال جوه الصورة: ${errText(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  /// فتح ملف PDF من جوه البرنامج وإضافة صفحاته على ملف الإيصالات الموجود
  /// (مش بيبدّله: الصفحات بتتزود في الآخر).
  Future<void> _openPdfIntoFile() async {
    String? pdf;
    try {
      pdf = (await OpenedFiles.pickFile(pdfOnly: true))?.path;
    } catch (e, st) {
      AppLog.e('receipts.pickPdf', e, st);
      if (mounted) snack(context, 'تعذر فتح اختيار ملف PDF');
      return;
    }
    if (pdf == null || !mounted) return;
    setState(() => busy = true);
    try {
      final pages = await OpenedFiles.pdfPagesToReceiptImages([pdf]);
      final accepted = <String>[];
      var skippedDup = 0;
      for (final pg in pages) {
        if (!mounted) break;
        if (!await confirmImageNotDuplicate(
            context, pg, [...imgs, ...accepted],
            where: 'ملف الإيصالات ده')) {
          skippedDup++;
          await Store.archivePath(pg); // المكررة متضيعش: في "ملفاتي"
          continue;
        }
        await Store.addToDraft(pg);
        accepted.add(pg);
      }
      if (!mounted) return;
      setState(() {
        imgs.addAll(accepted);
        noTags.addAll(accepted); // صفحات الملف زي ما هي: من غير ورقة لحد ما يضيفها بنفسه
        built = null;
      });
      snack(
          context,
          skippedDup > 0
              ? 'اتضافت ${accepted.length} صفحة، واتلغى حفظ $skippedDup صفحة مكررة (في "ملفاتي")'
              : 'اتضافت ${accepted.length} صفحة من ملف PDF على الملف ده');
    } catch (e) {
      if (mounted) snack(context, 'تعذر فتح ملف PDF: ${errText(e)} (الملف في «ملفاتي»)');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _saveAll(List<String> r,
      {bool quick = false, bool keepOriginal = false, bool preEnhanced = false}) async {
    setState(() => busy = true);
    var added = 0;
    var skippedDup = 0;
    try {
      for (final p in r) {
        if (!await confirmImageNotDuplicate(context, p, imgs,
            where: 'ملف الإيصالات ده')) {
          skippedDup++;
          continue;
        }
        final saved = await persistImage(
            p, 'r_${DateTime.now().microsecondsSinceEpoch}.jpg',
            filter: preEnhanced ? ScanFilter.original : filter,
            applyNow: !quick,
            keepOriginal: keepOriginal, profile: ImageQualityProfile.receipts);
        await Store.addToDraft(saved);
        if (preEnhanced) await Store.setEnhanced(saved, true);
        imgs.add(saved);
        added++;
      }
      built = null;
      HapticFeedback.lightImpact();
      if (!quick && imgs.isNotEmpty) {
        unawaited(qualityWarning(imgs.last).then((warn) {
          if (warn != null && mounted) snack(context, warn);
        }));
      }
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (skippedDup > 0 && mounted) {
      snack(context, 'اتلغى حفظ $skippedDup صورة مكررة');
    } else if (added > 0 && mounted && r.length > 1) {
      snack(context, 'اتضاف $added إيصال');
    }
  }

  /// مسح مع "تراجع": الملف بيتمسح فعلاً بعد ما الرسالة تختفي من غير ما تضغط تراجع.
  Future<void> _remove(int i, {VoidCallback? onChanged}) async {
    if (i < 0 || i >= imgs.length) return;
    final path = imgs[i];
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    await Store.unlistFromDraft(path);
    if (!mounted) {
      await Store.del(path);
      return;
    }
    setState(() {
      imgs.remove(path);
      noTags.remove(path);
      kept.remove(path);
      _shareSel.remove(path);
      _selected = _shareSel.length == 1 ? _shareSel.first : null;
      built = null;
    });
    onChanged?.call(); // المعاينة المفتوحة تتحدّث/تتقفل على طول، مش بعد رسالة التراجع
    final ctrl = messenger.showSnackBar(SnackBar(
      content: const Text('اتمسح الإيصال'),
      duration: const Duration(seconds: 6),
      persist: false, // يختفي لوحده بعد مدته، ميفضلش ثابت
      action: SnackBarAction(
        label: 'تراجع',
        onPressed: () async {
          await Store.relistInDraft(path, i);
          if (!mounted) return;
          setState(() {
            if (!imgs.contains(path)) imgs.insert(i.clamp(0, imgs.length), path);
            built = null;
          });
          onChanged?.call();
        },
      ),
    ));
    final reason = await ctrl.closed;
    if (reason != SnackBarClosedReason.action) await Store.del(path);
  }

  Future<void> _reorder(int oldI, int newI) async {
    if (newI > oldI) newI -= 1;
    setState(() {
      final x = imgs.removeAt(oldI);
      imgs.insert(newI, x);
      built = null;
    });
    await Store.setDraft(imgs);
  }

  Future<void> _create() async {
    setState(() {
      busy = true;
      progress = '0/${imgs.length}';
    });
    try {
      final f = await buildReceiptsPdf(widget.session, imgs, onProgress: (d, t) {
        if (mounted) setState(() => progress = '$d/$t');
      });
      await Store.setPdf(f, List.of(imgs), widget.session.who);
      HapticFeedback.mediumImpact();
      if (mounted) setState(() => built = f);
    } catch (e) {
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          progress = null;
        });
      }
    }
  }

  /// ضغطة واحدة: يجهّز الـ PDF وبعدها يفتح شاشة المعاينة (مشاركة PDF / مشاركة صور).
  Future<void> _createAndSend() async {
    if (!await preSendCheckReceipts(context, widget.session, imgs)) return;
    if (!mounted) return;
    await _create();
    if (!mounted || built == null) return;
    await _send(check: false);
  }

  Future<void> _send({bool check = true}) async {
    final f = built;
    if (f == null) return;
    if (check && !await preSendCheckReceipts(context, widget.session, imgs)) return;
    if (!mounted) return;
    final done = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
            builder: (_) =>
                PdfResultScreen(session: widget.session, pdf: f, imgs: List.of(imgs))));
    if (done == true && mounted) Navigator.pop(context);
  }

  /// تطبيق الفلتر والسطوع والتباين والحدة على كل الصفحات (القص والتدوير بتاع كل صفحة زي ما هما).
  /// keepManual (زرار «تطبيق فلتر … على كل الصور» تحت، R4): بيغيّر الفلتر بس، ويسيب تباين/إضاءة/حدة كل صفحة
  /// زي ما اتظبطت بالإيد، ومبيحطش فلتر إيصال على صفحات ماسح جوجل الكامل أو البطاقة (متحسّنة جاهزة).
  Future<void> _applyToAll(EditParams style, String exceptPath, {bool keepManual = false}) async {
    if (!mounted) return;
    setState(() {
      busy = true;
      progress = '0/${imgs.length}';
    });
    var failed = 0;
    var applied = 0;
    var skipped = 0;
    try {
      for (var i = 0; i < imgs.length; i++) {
        final p = imgs[i];
        if (p == exceptPath) continue;
        if (mounted) setState(() => progress = '${i + 1}/${imgs.length}');
        try {
          // صفحات ملف اتفتح من بره متعلّمة «متحسّنة/زي ما هي» عشان ميتحطش
          // عليها فلتر تلقائي، بس الفلتر اللي الموظف بيطبّقه بإيده على
          // الكل لازم يتطبق عليها فعلاً، وإلا التعديل يضيع من غير ما يبان
          if (keepManual && _ext == null && await Store.enhanced(p)) {
            skipped++;
            continue;
          }
          final old = await Store.editOf(p);
          final ep = EditParams(
            quad: old?.quad,
            turns: old?.turns ?? 0,
            angle: old?.angle ?? 0,
            filter: style.filter,
            contrast: keepManual ? (old?.contrast ?? 0) : style.contrast,
            brightness: keepManual ? (old?.brightness ?? 0) : style.brightness,
            sharp: keepManual ? (old?.sharp ?? 0) : style.sharp,
            levels: keepManual && old?.filter == style.filter ? old?.levels : null,
            areas: old?.areas ?? const [],
            ink: old?.ink ?? const [],
          );
          final np = await renderEditedPage(p, 'r_', ep);
          applied++;
          await Store.replaceInDraft(p, np);
          if (mounted) {
            setState(() {
              imgs[i] = np;
              _carryPageState(p, np); // تطبيق فلتر على الكل ميضيفش الورقة لوحده
              built = null;
            });
          }
        } catch (e, st) {
          failed++;
          AppLog.e('applyToAll', e, st);
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          progress = null;
        });
      }
    }
    if (mounted) {
      snack(
          context,
          applied == 0 && skipped > 0
              ? 'الفلتر متطبقش على أي صفحة: الصفحات متحسّنة جاهزة واتسابت زي ما هي'
              : failed > 0
                  ? 'اتطبق على $applied صفحة، و$failed صفحة فشلت${skipped > 0 ? '، و$skipped صفحة متحسّنة اتسابت زي ما هي' : ''}'
                  : skipped > 0
                      ? 'اتطبق على $applied صفحة، و$skipped صفحة متحسّنة اتسابت زي ما هي'
                      : 'اتطبق على كل الصفحات');
      unawaited(_extCheck());
    }
  }

  /// تعديل إيصال بعد التصوير (قص، تدوير، فلتر) من النسخة الأصلية، مع التنقل بين الصفحات
  /// (أسهم / سويب)، والحذف، وإضافة صورة. بترجّع true لو الموظف داس "إعادة أخذ".
  Future<bool> _edit(int i, {int tab = 0, bool fromCam = false}) async {
    var idx = i;
    while (mounted && imgs.isNotEmpty) {
      idx = idx.clamp(0, imgs.length - 1);
      final old = imgs[idx];
      final out = await Navigator.push<String>(
        context,
        PageRouteBuilder<String>(
          transitionDuration: const Duration(milliseconds: 160),
          reverseTransitionDuration: const Duration(milliseconds: 120),
          pageBuilder: (_, __, ___) => EditorPage(
              path: old,
              prefix: 'r_',
              initialTab: tab,
              canRetake: fromCam,
              pageIndex: idx,
              pageCount: imgs.length,
              canDelete: true),
          transitionsBuilder: (_, a, __, child) => FadeTransition(opacity: a, child: child),
        ),
      );
      tab = 0; // الصفحات اللي بننتقل ليها بتفتح على القص
      if (!mounted || out == null) return false;
      if (out == kRetake || out == kDelete) {
        await Store.unlistFromDraft(old);
        if (out == kRetake) {
          await Store.archivePath(old); // cam: إعادة أخذ مبتمسحش الصورة، بتروح للأرشيف
        } else {
          await Store.del(old);
        }
        if (mounted) {
          setState(() {
            imgs.remove(old);
            built = null;
          });
        }
        if (out == kRetake) return true;
        continue; // بعد الحذف: يفضل في التعديل على الصفحة اللي جنبها
      }
      var path = out;
      String? dir;
      EditParams? allStyle;
      if (out.startsWith('$kAllPrefix|')) {
        final parts = out.split('|');
        allStyle = EditParams.decode(parts[1]);
        path = parts.sublist(2).join('|');
      }
      if (out.startsWith('$kNavPrefix|')) {
        final parts = out.split('|');
        dir = parts[1];
        path = parts.sublist(2).join('|');
      }
      if (path != old) {
        try {
          await Store.replaceInDraft(old, path);
          if (!mounted) return false;
          setState(() {
            imgs[idx] = path;
            _carryPageState(old, path); // تعديل الصورة ميضيفش الورقة لوحده
            built = null;
          });
        } catch (e) {
          if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
          return false;
        }
      }
      if (allStyle != null) {
        await _applyToAll(allStyle, path);
        return false;
      }
      if (dir == null) return false; // ✓ تم
      if (dir == 'prev') {
        idx -= 1;
        continue;
      }
      idx += 1;
      if (idx >= imgs.length) {
        // آخر صفحة + "التالي": إضافة صورة جديدة
        if (fromCam) return false; // الكاميرا تحت: نرجعلها
        if (mounted) await _add();
        return false;
      }
    }
    return false;
  }

  /// أدوات كارت الصفحة: نفسها بره على الكارت وجوه الصفحة المفتوحة.
  /// زرار واحد بس لورقة البيانات بيبدّل إظهار/إخفاء.
  /// [refresh] بتاع المعاينة المفتوحة: يعيد بناءها بعد أي تغيير.
  Widget _pageTools(String path, int i,
      {bool dark = false, VoidCallback? refresh, BuildContext? sheetContext}) {
    final cs = Theme.of(context).colorScheme;
    final selected = _shareSel.contains(path);
    final base = dark ? Colors.white : null;
    final accent = dark ? kAccent : cs.primary;
    return Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
      IconButton(
          tooltip: selected ? 'إلغاء تحديد الصورة' : 'تحديد الصورة للإضافة جواها',
          icon: Icon(selected
              ? Icons.check_circle_rounded
              : Icons.radio_button_unchecked_rounded),
          color: selected ? accent : base,
          onPressed: busy
              ? null
              : () {
                  _toggleSelect(path);
                  refresh?.call();
                }),
      IconButton(
          tooltip: noTags.contains(path)
              ? 'إضافة ورقة البيانات'
              : 'إزالة ورقة البيانات',
          icon: Icon(Icons.label_rounded,
              color: noTags.contains(path)
                  ? accent
                  : (dark
                      ? Colors.white.withAlpha(110)
                      : cs.onSurfaceVariant.withAlpha(110))),
          onPressed: busy
              ? null
              : () async {
                  await _addTag(path);
                  refresh?.call();
                }),
      IconButton(
          tooltip: 'استخراج النص',
          icon: Icon(Icons.text_snippet_outlined, color: base),
          onPressed:
              busy ? null : () => showOcrTextSheet(sheetContext ?? context, path)),
      IconButton(
          tooltip: 'تعديل',
          icon: Icon(Icons.tune_rounded, color: base),
          onPressed: busy
              ? null
              : () async {
                  await _edit(i);
                  refresh?.call();
                }),
      IconButton(
          tooltip: _shareSel.length > 1
              ? 'مشاركة المحدد (${_shareSel.length})'
              : 'مشاركة',
          icon: Icon(Icons.share_rounded, color: base),
          onPressed: busy
              ? null
              : () => unawaited(_sharePage(path, sheetContext ?? context))),
      IconButton(
          tooltip: 'مسح',
          icon: const Icon(Icons.delete_outline_rounded, color: Colors.red),
          onPressed: (busy && progress != null)
              ? null
              : () => unawaited(_remove(i, onChanged: refresh))), // cam: المسح مش بيتعطل بسبب حفظ صورة جديدة
    ]);
  }

  /// فتح الصفحة: نفس خيارات كارت الصفحة ظاهرة جوه، والسحب بين الصفحات
  /// بيبدّل الأدوات للصفحة اللي وصلتلها.
  void _openPreview(int i) {
    Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => ZoomPage(
                initialIndex: i,
                livePageCount: () => imgs.length,
                pageBuilder: (idx) {
                  final p = imgs[idx.clamp(0, imgs.length - 1)];
                  return ReceiptPreview(
                      path: p, tag: tag!, showTag: !noTags.contains(p));
                },
                bottomBarBuilder: (ctx, idx, refresh) {
                  final p = imgs[idx.clamp(0, imgs.length - 1)];
                  return _pageTools(p, idx,
                      dark: true, refresh: refresh, sheetContext: ctx);
                },
                child: ReceiptPreview(
                    path: imgs[i],
                    tag: tag!,
                    showTag: !noTags.contains(imgs[i])))));
  }

  Widget _item(int i) => _card(imgs[i], i, false);

  Widget _card(String path, int i, bool searching) {
    final cs = Theme.of(context).colorScheme;
    final selected = _shareSel.contains(path);
    return Card(
      shape: selected
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(color: cs.primary, width: 2.5))
          : kCardShape,
      color: selected ? cs.primaryContainer : null,
      key: ValueKey(path),
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _openPreview(i),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
          child: Column(children: [
            Row(children: [
              CircleAvatar(
                  radius: 14,
                  backgroundColor: cs.primary,
                  child: Text('${i + 1}', style: TextStyle(color: cs.onPrimary, fontSize: 13))),
              const SizedBox(width: 10),
              // المصغّرة = الناتج النهائي: شريط أبيض بعرض الصورة والورقة في منتصفه فوق الإيصال
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  width: 96,
                  height: 128,
                  decoration: BoxDecoration(border: Border.all(color: Colors.black12)),
                  child: FittedBox(
                    fit: BoxFit.cover,
                    alignment: Alignment.topCenter,
                    clipBehavior: Clip.hardEdge,
                    child: SizedBox(
                        width: 300,
                        child: ReceiptPreview(
                            path: path,
                            tag: tag!,
                            cacheWidth: 300,
                            showTag: !noTags.contains(path))),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('صفحة ${i + 1} من ${imgs.length}${selected ? ' • محددة' : ''}',
                      style: const TextStyle(fontWeight: FontWeight.bold)),
                  Text(
                      selected && _shareSel.length > 1
                          ? 'محددة للمشاركة (${_shareSel.length} صورة)'
                          : selected
                              ? 'الإيصال الجديد هيتحط جوه الصورة دي'
                              : 'اضغط للمعاينة، وحدّدها لو هتضيف إيصال جواها أو هتشاركها',
                      style: const TextStyle(color: Colors.grey)),
                ]),
              ),
              if (!searching)
                ReorderableDragStartListener(
                    index: i,
                    child: const Padding(
                        padding: EdgeInsets.all(8), child: Icon(Icons.drag_handle_rounded))),
            ]),
            _pageTools(path, i),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_extDirty || _extLeaving,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _extDirty && !_extLeaving) unawaited(_extAskExit());
      },
      child: Scaffold(
      appBar: AppBar(
          title: Text(imgs.isEmpty
              ? 'إيصالات الدفع'
              : 'إيصالات الدفع (${imgs.length} صفحة)'),
          actions: undoRedoButtons(_undo, busy: busy)),
      body: Column(children: [
        Expanded(
          child: !loaded
              ? const Center(child: CircularProgressIndicator())
              : imgs.isEmpty
                  ? Center(
                      child: busy
                          ? const CircularProgressIndicator()
                          : const Text('لسه مفيش صور', style: TextStyle(fontSize: 16)))
                  : Column(children: [
                      if (_shareSel.length > 1)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                          child: Card(
                            color: Theme.of(context).colorScheme.primaryContainer,
                            child: ListTile(
                              dense: true,
                              leading: const Icon(Icons.check_circle_rounded),
                              title: Text(
                                  'محدد ${_shareSel.length} صورة — دوس زر المشاركة على أي صورة وهيشارك المحدد بس (صورة أو PDF)'),
                              trailing: TextButton(
                                onPressed: () => setState(() {
                                  _shareSel.clear();
                                  _selected = null;
                                }),
                                child: const Text('إلغاء التحديد'),
                              ),
                            ),
                          ),
                        ),
                      if (_selected != null && imgs.contains(_selected))
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                          child: Card(
                            color: Theme.of(context).colorScheme.primaryContainer,
                            child: ListTile(
                              dense: true,
                              leading: const Icon(Icons.check_circle_rounded),
                              title: Text(
                                  'محدد صورة ${imgs.indexOf(_selected!) + 1}: «تصوير» أو «من المعرض» هيضيف الإيصال جواها في مكان فاضي وتتحكم في مكانه وحجمه، ولو مفيش مكان الصفحة هتكبر على جنب'),
                              trailing: TextButton(
                                onPressed: () => setState(() {
                                  _shareSel.clear();
                                  _selected = null;
                                }),
                                child: const Text('إلغاء التحديد'),
                              ),
                            ),
                          ),
                        ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                        child: TextField(
                          controller: _searchCtrl,
                          decoration: InputDecoration(
                            isDense: true,
                            prefixIcon: const Icon(Icons.search_rounded),
                            hintText: 'ابحث في نص الإيصالات (رقم، اسم، مبلغ)',
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                            suffixIcon: _searchCtrl.text.isEmpty
                                ? null
                                : IconButton(
                                    icon: const Icon(Icons.close_rounded),
                                    onPressed: () {
                                      _searchCtrl.clear();
                                      setState(() => _ocrProgress = '');
                                    }),
                          ),
                          onChanged: (_) => _onSearchChanged(),
                        ),
                      ),
                      if (_ocrProgress.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                          child: Row(children: [
                            const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2)),
                            const SizedBox(width: 8),
                            Expanded(
                                child:
                                    Text(_ocrProgress, style: const TextStyle(fontSize: 12))),
                          ]),
                        ),
                      Expanded(
                        child: _searchCtrl.text.trim().isEmpty
                            ? ReorderableListView.builder(
                                padding: const EdgeInsets.all(12),
                                buildDefaultDragHandles: false,
                                itemCount: imgs.length,
                                onReorder: _reorder,
                                itemBuilder: (_, i) => _item(i),
                              )
                            : Builder(builder: (_) {
                                final q = _searchCtrl.text.trim().toLowerCase();
                                final shown = [
                                  for (final p in imgs)
                                    if ((_ocr[p] ?? '').toLowerCase().contains(q)) p
                                ];
                                if (shown.isEmpty) {
                                  return const Center(
                                      child: Text('مفيش إيصال فيه النص ده',
                                          style:
                                              TextStyle(fontSize: 15, color: Colors.grey)));
                                }
                                return ListView.builder(
                                  padding: const EdgeInsets.all(12),
                                  itemCount: shown.length,
                                  itemBuilder: (_, i) =>
                                      _card(shown[i], imgs.indexOf(shown[i]), true),
                                );
                              }),
                      ),
                    ]),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              _extBar(),
              if (_extDirty) const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: FilterBar(
                  selected: filter,
                  onChanged: busy
                      ? null
                      : (f) {
                          setState(() => filter = f);
                          Store.setFilter(f);
                        },
                ),
              ),
              if (imgs.isNotEmpty) ...[
                const SizedBox(height: 6),
                SizedBox(
                  width: double.infinity,
                  height: 42,
                  child: OutlinedButton.icon(
                    onPressed: busy
                        ? null
                        : () => _applyToAll(EditParams(filter: filter), '', keepManual: true),
                    icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                    label: Text(
                        'تطبيق فلتر "${kFilterLabels[filter] ?? filter.name}" على كل الصور (${imgs.length})'),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed: busy ? null : _add,
                    icon: const Icon(Icons.add_a_photo_rounded),
                    label: const Text('تصوير'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: busy ? null : _addGallery,
                    icon: const Icon(Icons.photo_library_rounded),
                    label: const Text('من المعرض'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: busy ? null : _openPdfIntoFile,
                    icon: const Icon(Icons.picture_as_pdf_rounded),
                    label: const Text('افتح PDF'),
                  ),
                ),
              ]),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: FilledButton.icon(
                  onPressed: (busy || imgs.isEmpty) ? null : (built == null ? _createAndSend : _send),
                  icon: busy
                      ? const SizedBox(
                          width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : Icon(built == null ? Icons.picture_as_pdf_rounded : Icons.visibility_rounded),
                  label: Text(progress != null
                      ? 'جارى التجهيز $progress'
                      : (built == null ? 'إنشاء ومعاينة PDF' : 'معاينة ومشاركة')),
                ),
              ),
            ]),
          ),
        ),
      ]),
      ),
    );
  }
}


// =====================================================================
//  سجل الإرسال
// =====================================================================

// =====================================================================
//  الأرشيف (الصور المحفوظة من المسح التلقائي)
// =====================================================================

class ArchiveScreen extends StatefulWidget {
  const ArchiveScreen({super.key});
  @override
  State<ArchiveScreen> createState() => _ArchiveScreenState();
}

class _ArchiveScreenState extends State<ArchiveScreen> {
  List<String> imgs = [];
  bool loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final l = await Store.archive();
    // الأحدث الأول (بتاريخ تعديل الملف)
    l.sort((a, b) {
      try {
        return File(b).lastModifiedSync().compareTo(File(a).lastModifiedSync());
      } catch (_) {
        return 0;
      }
    });
    if (!mounted) return;
    setState(() {
      imgs = l;
      loaded = true;
    });
  }

  Future<void> _remove(String path) async {
    if (!await askYesNo(context, 'مسح من الأرشيف؟', 'الصورة هتتمسح نهائياً من التطبيق.',
        yes: 'امسح', no: 'إلغاء')) {
      return;
    }
    await Store.unarchive(path);
    if (!mounted) return;
    setState(() => imgs.remove(path));
  }

  String _dateOf(String path) {
    try {
      final t = File(path).lastModifiedSync();
      final m = t.month.toString().padLeft(2, '0'), d = t.day.toString().padLeft(2, '0');
      return '${t.year}-$m-$d';
    } catch (_) {
      return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('الأرشيف (${imgs.length})')),
      body: !loaded
          ? const Center(child: CircularProgressIndicator())
          : imgs.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                        'مفيش حاجة محفوظة لسه.\nالصور والملفات اللي بتتبدّل أو بتتبعت بتتحفظ هنا، وبتتمسح بإيدك بس.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 15)),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: imgs.length,
                  itemBuilder: (_, i) {
                    final path = imgs[i];
                    return Card(
                      shape: kCardShape,
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      child: ListTile(
                        leading: path.toLowerCase().endsWith('.pdf')
                            ? const SizedBox(
                                width: 48, height: 64, child: Icon(Icons.picture_as_pdf_rounded, size: 34))
                            : ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.file(File(path),
                                    width: 48, height: 64, fit: BoxFit.cover, cacheWidth: 150),
                              ),
                        title: Text(path.toLowerCase().endsWith('.pdf')
                            ? (path.split('/').last.startsWith('sent_')
                                ? 'ملف PDF متبعت\n${_dateOf(path)}'
                                : 'ملف PDF\n${_dateOf(path)}')
                            : 'محفوظ\n${_dateOf(path)}'),
                        subtitle: const Text('اضغط للمعاينة'),
                        onTap: () => path.toLowerCase().endsWith('.pdf')
                            ? OpenFilex.open(path)
                            : Navigator.push(context, MaterialPageRoute(builder: (_) {
                                final pics = [
                                  for (final x in imgs)
                                    if (!x.toLowerCase().endsWith('.pdf')) x
                                ];
                                return ZoomPage(
                                    initialIndex: pics.indexOf(path),
                                    pages: [for (final x in pics) Image.file(File(x))],
                                    child: Image.file(File(path)));
                              })),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (!path.toLowerCase().endsWith('.pdf'))
                            IconButton(
                                tooltip: 'استخراج النص',
                                icon: const Icon(Icons.text_snippet_outlined),
                                onPressed: () => showOcrTextSheet(context, path)),
                          IconButton(
                              tooltip: 'مشاركة',
                              icon: const Icon(Icons.share_rounded),
                              onPressed: () => shareFiles(context, [path])),
                          IconButton(
                              tooltip: 'مسح',
                              icon: const Icon(Icons.delete_outline_rounded, color: Colors.red),
                              onPressed: () => _remove(path)),
                        ]),
                      ),
                    );
                  },
                ),
    );
  }
}

class SendLogEntry {
  final DateTime time;
  final String kind; // batch | receipts
  final String name, unit, detail;
  final String? building;
  const SendLogEntry({
    required this.time,
    required this.kind,
    required this.name,
    required this.unit,
    required this.detail,
    this.building,
  });

  Map<String, dynamic> toJson() => {
        't': time.millisecondsSinceEpoch,
        'k': kind,
        'n': name,
        'u': unit,
        'b': building,
        'd': detail,
      };

  factory SendLogEntry.fromJson(Map<String, dynamic> j) => SendLogEntry(
        time: DateTime.fromMillisecondsSinceEpoch((j['t'] as num).toInt()),
        kind: j['k'] as String,
        name: j['n'] as String,
        unit: j['u'] as String,
        building: j['b'] as String?,
        detail: (j['d'] as String?) ?? '',
      );
}

class SendLogScreen extends StatefulWidget {
  const SendLogScreen({super.key});
  @override
  State<SendLogScreen> createState() => _SendLogScreenState();
}

class _SendLogScreenState extends State<SendLogScreen> {
  List<SendLogEntry>? log;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final l = await Store.readLog();
    if (!mounted) return;
    setState(() => log = l);
  }

  Future<void> _clear() async {
    if (!await askYesNo(context, 'مسح السجل؟',
        'سجل الإرسال كله هيتمسح (الملفات نفسها مش هتتأثر).',
        yes: 'امسح', no: 'إلغاء')) {
      return;
    }
    await Store.clearLog();
    await _load();
  }

  String _time(DateTime t) {
    final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
    return '$h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'ص' : 'م'}';
  }

  String _day(DateTime t) {
    final n = DateTime.now();
    final diff = DateTime(n.year, n.month, n.day).difference(DateTime(t.year, t.month, t.day)).inDays;
    if (diff == 0) return 'النهارده';
    if (diff == 1) return 'امبارح';
    return '${t.day.toString().padLeft(2, '0')}/${t.month.toString().padLeft(2, '0')}/${t.year}';
  }

  @override
  Widget build(BuildContext context) {
    final l = log;
    final cs = Theme.of(context).colorScheme;
    Widget body;
    if (l == null) {
      body = const Center(child: CircularProgressIndicator());
    } else if (l.isEmpty) {
      body = const Center(child: Text('لسه مفيش حاجة اتبعتت', style: TextStyle(fontSize: 16)));
    } else {
      final counts = <String, List<int>>{};
      for (final e in l) {
        counts.putIfAbsent(_day(e.time), () => [0, 0, 0])[
            e.kind == 'batch' ? 0 : (e.kind == 'scan' ? 2 : 1)]++;
      }
      final rows = <Object>[];
      String? last;
      for (final e in l) {
        final d = _day(e.time);
        if (d != last) {
          last = d;
          rows.add(d);
        }
        rows.add(e);
      }
      body = ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: rows.length,
        itemBuilder: (_, i) {
          final r = rows[i];
          if (r is String) {
            final c = counts[r]!;
            return Padding(
              padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
              child: Text('$r  -  ${c[0]} باتش  -  ${c[1]} إرسال إيصالات${c[2] > 0 ? '  -  ${c[2]} سكانر' : ''}',
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
            );
          }
          final e = r as SendLogEntry;
          final isBatch = e.kind == 'batch';
          final isScan = e.kind == 'scan'; // مستند من السكانر
          return Card(
            shape: kCardShape,
            margin: const EdgeInsets.symmetric(vertical: 4),
            child: ListTile(
              isThreeLine: true,
              leading: CircleAvatar(
                backgroundColor: cs.primary.withAlpha(40),
                child: Icon(
                    isBatch
                        ? Icons.receipt_long_rounded
                        : (isScan ? Icons.document_scanner_rounded : Icons.payments_rounded),
                    color: cs.primary),
              ),
              title: Text(isBatch ? 'الباتش' : (isScan ? 'سكانر' : 'إيصالات الدفع'),
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              subtitle: Text(
                  '${e.unit}${e.building == null ? '' : ' - ${e.building}'}\n${e.name}${e.detail.isEmpty ? '' : '\n${e.detail}'}'),
              trailing: Text(_time(e.time), style: const TextStyle(fontSize: 12, color: Colors.grey)),
            ),
          );
        },
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('سجل الإرسال'),
        actions: [
          if (l != null && l.isNotEmpty)
            IconButton(
                tooltip: 'مسح السجل',
                icon: const Icon(Icons.delete_sweep_rounded),
                onPressed: _clear),
        ],
      ),
      body: body,
    );
  }
}

// ===================== سكانر مستقل (فرع cam) =====================
// مستندات السكانر: كل مستند (اسم + تاريخ + صفحات) بيتحفظ لوحده في «ملفاتي»، ومفيش مسح تلقائي خالص:
// المستند والـ PDF بتوعه بيفضلوا لحد ما تمسحهم بإيدك. ضغطة «سكانر» من الرئيسية = مستند جديد فاضي.

const kScanMaxPages = 24;

/// اتجاه الموبايل وقت لقطة كاميرا A2R (السكانر بس، autoOrient): مسار اللقطة → عدد لفّات 90° مع عقارب الساعة.
final Map<String, int> gShotTurns = {};

/// من قراءة الجاذبية (a2r/tilt: x,y,z) بنعرف الموبايل كان عرضي ولا طولي.
/// x موجب = الحافة اليمين للموبايل لفوق (اتلف عكس عقارب الساعة) → الصورة محتاجة ٣ لفّات.
/// x سالب = الحافة الشمال لفوق → لفّة واحدة. الموبايل نايم على الترابيزة (z كبيرة) = مش معروف → من غير لف.
int shotTurnsFromGravity(double ax, double ay, double az) {
  if (az.abs() > 8.0) return 0;
  if (ax.abs() < 4.0 || ax.abs() < ay.abs() * 1.5) {
    return ay < -4.0 && ay.abs() > ax.abs() * 1.5 ? 2 : 0;
  }
  return ax > 0 ? 3 : 1;
}

/// لف حدود القص (TL,TR,BR,BL كنسب) مع الصورة [turns] لفّة مع عقارب الساعة.
List<Offset> rotateQuadCw(List<Offset> q, int turns) {
  var r = List<Offset>.of(q);
  for (var i = 0; i < ((turns % 4) + 4) % 4; i++) {
    final p = [for (final o in r) Offset(1 - o.dy, o.dx)];
    // بعد اللف: الركن اللي كان تحت شمال بقى فوق شمال
    r = [p[3], p[0], p[1], p[2]];
  }
  return r;
}

String _two(int v) => v.toString().padLeft(2, '0');
String scanDefaultName(DateTime t, {bool card = false}) =>
    '${card ? 'بطاقة' : 'مستند'} ${_two(t.day)}-${_two(t.month)} ${_two(t.hour)}:${_two(t.minute)}';

/// اسم ملف آمن للمشاركة (الواتساب بيعرض الاسم ده).
String scanSafeName(String s) {
  var n = s.trim().replaceAll(RegExp(r'[\\/:*?"<>|\n\r\t]'), '-');
  if (n.isEmpty) n = 'مستند';
  return n.length > 60 ? n.substring(0, 60) : n;
}

/// توقيع/ختم فوق صفحة: صورة PNG في مجلد المستند + مكانه كنسب من الصفحة (المركز والعرض).
/// بيترسم كطبقة منفصلة وقت التصدير بس: صورة الصفحة نفسها مبتتعدلش ولا بيتعاد ضغطها.
class ScanMark {
  final String png;
  final double cx, cy, w; // w = عرض العلامة كنسبة من عرض الصفحة
  const ScanMark(this.png, this.cx, this.cy, this.w);
  Map<String, dynamic> toJson() => {'p': png, 'x': cx, 'y': cy, 'w': w};
  static ScanMark? fromJson(Object? j) {
    if (j is! Map) return null;
    final p = j['p'];
    if (p is! String) return null;
    double d(Object? v, double def) => v is num ? v.toDouble() : def;
    return ScanMark(p, d(j['x'], .5), d(j['y'], .8), d(j['w'], .3).clamp(.03, 1.0).toDouble());
  }

  ScanMark copy({double? cx, double? cy, double? w}) => ScanMark(png, cx ?? this.cx, cy ?? this.cy, w ?? this.w);
}

class ScanPage {
  String path;
  List<ScanMark> marks;
  ScanPage(this.path, [List<ScanMark>? m]) : marks = m ?? [];
  Map<String, dynamic> toJson() => {'p': path, if (marks.isNotEmpty) 'm': [for (final m in marks) m.toJson()]};
  static ScanPage? fromJson(Object? j) {
    if (j is String) return ScanPage(j);
    if (j is! Map || j['p'] is! String) return null;
    final ms = <ScanMark>[];
    final mm = j['m'];
    if (mm is List) {
      for (final x in mm) {
        final m = ScanMark.fromJson(x);
        if (m != null) ms.add(m);
      }
    }
    return ScanPage(j['p'] as String, ms);
  }
}

class ScanDoc {
  final String id;
  String name;
  final int created;
  int updated;
  String kind; // doc | card
  // أصل المستند لو اتفتح من بره (واتساب/مختار النظام): الحفظ يرجع عليه
  String extUri = '';
  String extName = '';
  String extMime = '';
  String extSnap = '';
  final List<ScanPage> pages;
  final List<String> pdfs; // كل PDF اتعمل للمستند (محفوظ في «ملفاتي»)
  ScanDoc({
    required this.id,
    required this.name,
    required this.created,
    required this.updated,
    this.kind = 'doc',
    List<ScanPage>? pages,
    List<String>? pdfs,
  })  : pages = pages ?? [],
        pdfs = pdfs ?? [];

  bool get isCard => kind == 'card';

  factory ScanDoc.fresh({bool card = false}) {
    final now = DateTime.now();
    return ScanDoc(
        id: '${now.microsecondsSinceEpoch}',
        name: scanDefaultName(now, card: card),
        created: now.millisecondsSinceEpoch,
        updated: now.millisecondsSinceEpoch,
        kind: card ? 'card' : 'doc');
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'n': name,
        'c': created,
        'u': updated,
        'k': kind,
        'pg': [for (final p in pages) p.toJson()],
        if (extUri.isNotEmpty || extName.isNotEmpty)
          'ext': [extUri, extName, extMime, extSnap],
        if (pdfs.isNotEmpty) 'pdf': pdfs,
      };

  static ScanDoc? fromJson(Object? j) {
    if (j is! Map || j['id'] is! String) return null;
    final pg = <ScanPage>[];
    final l = j['pg'];
    if (l is List) {
      for (final x in l) {
        final p = ScanPage.fromJson(x);
        if (p != null) pg.add(p);
      }
    }
    int n(Object? v) => v is num ? v.toInt() : 0;
    final doc = ScanDoc(
      id: j['id'] as String,
      name: (j['n'] is String && (j['n'] as String).trim().isNotEmpty) ? j['n'] as String : 'مستند',
      created: n(j['c']),
      updated: n(j['u']),
      kind: j['k'] == 'card' ? 'card' : 'doc',
      pages: pg,
      pdfs: [
        if (j['pdf'] is List)
          for (final x in j['pdf'] as List)
            if (x is String) x
      ],
    );
    final ext = j['ext'];
    if (ext is List && ext.isNotEmpty && ext.first is String) {
      doc.extUri = ext[0] as String;
      if (ext.length > 1 && ext[1] is String) doc.extName = ext[1] as String;
      if (ext.length > 2 && ext[2] is String) doc.extMime = ext[2] as String;
      if (ext.length > 3 && ext[3] is String) doc.extSnap = ext[3] as String;
    }
    return doc;
  }
}

/// تخزين مستندات السكانر (SharedPreferences: scanDocs = JSON). المسح يدوي بس.
class ScanDocs {
  static const key = 'scanDocs';
  static const _migKey = 'scanDocsMig1';
  static const _legacyKey = 'scanPages';

  /// صفحات اتمسحت ولسه رسالة «تراجع» ظاهرة: التنضيف ميقربلهاش.
  static final Set<String> hold = {};

  static List<ScanDoc> decodeList(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final j = jsonDecode(raw);
      if (j is! List) return [];
      return [
        for (final x in j) ?ScanDoc.fromJson(x),
      ];
    } catch (e, st) {
      AppLog.e('scanDocs.decode', e, st);
      return [];
    }
  }

  static String encodeList(List<ScanDoc> l) => jsonEncode([for (final d in l) d.toJson()]);

  /// مرة واحدة: صفحات السكانر القديمة (scanPages) بتتجمع في مستند واحد. الملفات زي ما هي.
  static Future<void> _migrate(SharedPreferences p) async {
    if (p.getBool(_migKey) == true) return;
    final old = (p.getStringList(_legacyKey) ?? []).where((e) => File(e).existsSync()).toList();
    if (old.isNotEmpty) {
      final l = decodeList(p.getString(key));
      var t = DateTime.now();
      try {
        t = File(old.first).lastModifiedSync();
      } catch (_) {}
      l.add(ScanDoc(
          id: 'old${t.microsecondsSinceEpoch}',
          name: 'مستند قديم ${_two(t.day)}-${_two(t.month)}',
          created: t.millisecondsSinceEpoch,
          updated: t.millisecondsSinceEpoch,
          pages: [for (final x in old) ScanPage(x)]));
      await p.setString(key, encodeList(l));
    }
    await p.setBool(_migKey, true); // قايمة scanPages القديمة بتفضل زي ما هي (التنضيف لسه بيحافظ عليها)
  }

  static Future<List<ScanDoc>> all() async {
    final p = await SharedPreferences.getInstance();
    await _migrate(p);
    final l = decodeList(p.getString(key));
    l.sort((a, b) => b.updated.compareTo(a.updated));
    return l;
  }

  static Future<ScanDoc?> byId(String id) async {
    for (final d in await all()) {
      if (d.id == id) return d;
    }
    return null;
  }

  /// حفظ/تحديث مستند. مستند من غير صفحات ولا PDF مبيتحفظش (عشان «ملفاتي» متتملاش فاضي).
  static Future<void> put(ScanDoc d) async {
    final p = await SharedPreferences.getInstance();
    await _migrate(p);
    final l = decodeList(p.getString(key));
    final i = l.indexWhere((e) => e.id == d.id);
    final empty = d.pages.isEmpty && d.pdfs.isEmpty;
    if (i >= 0) {
      if (empty) {
        l.removeAt(i);
      } else {
        l[i] = d;
      }
    } else if (!empty) {
      l.add(d);
    }
    await p.setString(key, encodeList(l));
  }

  /// مسح مستند بإيدك (بعد تأكيد): صفحاته وعلاماته والـ PDF بتاعه.
  static Future<void> remove(ScanDoc d) async {
    final p = await SharedPreferences.getInstance();
    final l = decodeList(p.getString(key))..removeWhere((e) => e.id == d.id);
    await p.setString(key, encodeList(l));
    for (final pg in d.pages) {
      await Store.del(pg.path);
    }
    try {
      final f = await folder(d.id, create: false);
      if (await f.exists()) await f.delete(recursive: true);
    } catch (e, st) {
      AppLog.e('scanDocs.remove', e, st);
    }
  }

  static Future<Directory> folder(String id, {bool create = true}) async {
    final d = Directory('${(await Store.dir()).path}/scandocs/$id');
    if (create && !await d.exists()) await d.create(recursive: true);
    return d;
  }

  /// كل الملفات اللي التنضيف التلقائي لازم يسيبها.
  static List<String> filesOf(Iterable<ScanDoc> l) => [
        for (final d in l) ...[
          for (final p in d.pages) ...[p.path, for (final m in p.marks) m.png],
          ...d.pdfs,
        ],
      ];

  static Future<List<String>> files() async {
    try {
      final p = await SharedPreferences.getInstance();
      return [...filesOf(decodeList(p.getString(key))), ...hold];
    } catch (e, st) {
      AppLog.e('scanDocs.files', e, st);
      return [...hold];
    }
  }
}

/// مصدر التصوير في السكانر (بيتفتكر): 0 كاميرا A2R، 1 ماسح جوجل، 2 جوجل + تنضيف (الكامل)، 3 المعرض.
/// أول مرة بيمشي على «محرك التصوير» من الإعدادات.
const kScanSources = <(int, String, IconData)>[
  (1, 'ماسح جوجل', Icons.document_scanner_rounded),
  (2, 'جوجل + تنضيف', Icons.auto_fix_high_rounded),
  (0, 'كاميرا A2R', Icons.photo_camera_rounded),
  (3, 'المعرض', Icons.photo_library_rounded),
];

Future<int> scanDocSource() async {
  final p = await SharedPreferences.getInstance();
  final v = p.getInt('scanDocSource');
  if (v != null && v >= 0 && v <= 3) return v;
  return (await Store.scanEngine()).clamp(0, 2);
}

/// ترتيب فلاتر المستندات (كلها موجودة في الكود أصلاً).
const kDocFilterOrder = <ScanFilter>[
  ScanFilter.original,
  ScanFilter.gentle,
  ScanFilter.magic,
  ScanFilter.gray,
  ScanFilter.bw,
  ScanFilter.lighten,
  ScanFilter.clean,
  ScanFilter.document,
  ScanFilter.enhance,
];

/// الدخول للسكانر: startNew = مستند جديد فاضي، غير كده رئيسية السكانر (زي CamScanner).
class ScannerHome extends StatelessWidget {
  final bool startNew;
  final Session? session;
  const ScannerHome({super.key, this.startNew = false, this.session});
  @override
  Widget build(BuildContext context) =>
      startNew ? ScanDocScreen(session: session, autoStart: true) : ScanHomeScreen(session: session);
}

// ---------------------------------------------------------------------
//  رئيسية السكانر (شكل CamScanner): بحث + أدوات + «الأخيرة» + زرار كاميرا
// ---------------------------------------------------------------------

/// تطبيع للبحث: من غير مسافات زيادة، والهمزات/التاء المربوطة/الألف المقصورة واحد، والإنجليزي صغير.
String scanSearchNorm(String s) => s
    .toLowerCase()
    .replaceAll(RegExp('[أإآ]'), 'ا')
    .replaceAll('ة', 'ه')
    .replaceAll('ى', 'ي')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// الأحدث الأول (آخر تعديل، وبعده تاريخ الإنشاء).
List<ScanDoc> scanHomeSorted(Iterable<ScanDoc> l) {
  final r = l.toList();
  r.sort((a, b) {
    final c = b.updated.compareTo(a.updated);
    return c != 0 ? c : b.created.compareTo(a.created);
  });
  return r;
}

/// البحث بالاسم (كل كلمة لازم تكون موجودة). بحث فاضي = الكل. النتيجة الأحدث الأول.
List<ScanDoc> scanHomeFilter(Iterable<ScanDoc> l, String q) {
  final words = scanSearchNorm(q).split(' ').where((w) => w.isNotEmpty).toList();
  final r = words.isEmpty ? l : l.where((d) {
    final n = scanSearchNorm(d.name);
    return words.every(n.contains);
  });
  return scanHomeSorted(r);
}

/// التعليم (اختيار أكتر من مستند): ids بس، ومستند اتمسح بيطلع من التعليم لوحده.
class ScanSelection {
  final Set<String> ids = {};
  bool get active => ids.isNotEmpty;
  int get count => ids.length;
  bool has(ScanDoc d) => ids.contains(d.id);
  void toggle(ScanDoc d) => ids.contains(d.id) ? ids.remove(d.id) : ids.add(d.id);
  void clear() => ids.clear();
  void selectAll(Iterable<ScanDoc> l) => ids.addAll(l.map((e) => e.id));
  void keepOnly(Iterable<ScanDoc> l) {
    final ok = l.map((e) => e.id).toSet();
    ids.removeWhere((e) => !ok.contains(e));
  }

  List<ScanDoc> of(Iterable<ScanDoc> l) => [for (final d in l) if (ids.contains(d.id)) d];
}

/// عدد المستندات اللي بتظهر في «الأخيرة».
const kScanRecentCount = 10;

class ScanHomeScreen extends StatefulWidget {
  final Session? session;
  final bool showAll; // «الكل» / «عرض الكل»: كل المستندات من غير الأدوات
  const ScanHomeScreen({super.key, this.session, this.showAll = false});
  @override
  State<ScanHomeScreen> createState() => _ScanHomeScreenState();
}

class _ScanHomeScreenState extends State<ScanHomeScreen> {
  List<ScanDoc>? docs;
  String q = '';
  final sel = ScanSelection();
  final search = TextEditingController();
  bool busy = false;
  String? progress;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final l = await ScanDocs.all();
    if (!mounted) return;
    setState(() {
      docs = scanHomeSorted(l);
      sel.keepOnly(docs!);
    });
  }

  String _date(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${_two(t.day)}/${_two(t.month)}/${t.year}  ${_two(t.hour)}:${_two(t.minute)}';
  }

  Future<void> _go(Widget w) async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => w));
    await _load();
  }

  /// مستند جديد: source = مصدر أول تصوير (null = المصدر المحفوظ)، card = بطاقة، ocr = يفتح النص بعد التصوير.
  Future<void> _new({int? source, bool card = false, bool ocr = false}) => _go(ScanDocScreen(
      session: widget.session, autoStart: true, startCard: card, startSource: source, startOcr: ocr));

  Future<void> _open(ScanDoc d) => _go(ScanDocScreen(docId: d.id, session: widget.session));

  /// «افتح ملف أو صورة» زي فولدر «ملفاتي»: مختار النظام بيظهر كل تطبيقات
  /// الجهاز (متصفحات وصور وملفات)، والملف بيفتح مستند سكانر زي ما هو
  /// (PDF بصفحاته، وصورة صفحة واحدة) ويتعدّل من جوه السكانر.
  Future<void> _openFile() async {
    if (busy) return;
    OpenedFile? pickedFile;
    try {
      pickedFile = await OpenedFiles.pickFile();
    } catch (e, st) {
      AppLog.e('scanHome.pickFile', e, st);
      if (mounted) snack(context, 'تعذر فتح اختيار الملف');
      return;
    }
    if (pickedFile == null || !mounted) return;
    final picked = pickedFile.path;
    final base = (pickedFile.name.isEmpty ? picked.split('/').last : pickedFile.name)
        .replaceAll(RegExp(r'\.[^.]+$'), '');
    setState(() {
      busy = true;
      progress = 'بنفتح الملف في السكانر…';
    });
    try {
      var pages = await OpenedFiles.fileToScanPages(picked);
      if (!mounted) return;
      var extra = 0;
      if (pages.length > kScanMaxPages) {
        extra = pages.length - kScanMaxPages;
        for (final x in pages.sublist(kScanMaxPages)) {
          await Store.archivePath(x); // الزيادة في «ملفاتي» مش بتتمسح
        }
        pages = pages.sublist(0, kScanMaxPages);
      }
      final d = ScanDoc.fresh();
      if (base.trim().isNotEmpty) d.name = base.trim();
      // ملف اتفتح من بره: أصله بيتسجل حتى لو عنوانه موصلش، عشان أي
      // تعديل يظهر له حفظ على نفس الملف أو إنشاء ملف جديد
      d.extUri = pickedFile.uri;
      d.extName =
          pickedFile.name.isEmpty ? picked.split('/').last : pickedFile.name;
      d.extMime = pickedFile.mime;
      d.pages.addAll([for (final x in pages) ScanPage(x)]);
      await ScanDocs.put(d);
      if (!mounted) return;
      setState(() {
        busy = false;
        progress = null;
      });
      if (extra > 0) {
        snack(context, 'الملف اتفتح بأول $kScanMaxPages صفحة، والباقي ($extra) في «ملفاتي»');
      }
      await _open(d);
    } catch (e) {
      if (mounted) snack(context, 'تعذر فتح الملف في السكانر: ${errText(e)} (الملف في «ملفاتي»)');
    } finally {
      if (mounted && busy) {
        setState(() {
          busy = false;
          progress = null;
        });
      }
    }
  }

  Future<void> _all() => _go(ScanHomeScreen(session: widget.session, showAll: true));

  /// «أدوات PDF»: تختار مستند وتفتح شاشة التصدير بتاعته (PDF أو صور، متوازن/الأصل، الاسم).
  Future<void> _pdfTools() async {
    final l = (docs ?? const <ScanDoc>[]).where((d) => d.pages.isNotEmpty).toList();
    if (l.isEmpty) {
      snack(context, 'لسه مفيش مستندات — صوّر مستند الأول');
      return;
    }
    final d = await showModalBottomSheet<ScanDoc>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(c).size.height * .7),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('اختار المستند اللي هتعمله PDF أو صور',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            Flexible(
              child: ListView(shrinkWrap: true, children: [
                for (final x in l)
                  ListTile(
                    leading: _thumb(x, 40, 50),
                    title: Text(x.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text('${x.pages.length} صفحة · ${_date(x.updated)}'),
                    onTap: () => Navigator.pop(c, x),
                  ),
              ]),
            ),
          ]),
        ),
      ),
    );
    if (d == null || !mounted) return;
    await _go(ScanDocScreen(docId: d.id, session: widget.session, startExport: true));
  }

  void _toggle(ScanDoc d) => setState(() => sel.toggle(d));

  Future<void> _renameSel() async {
    final l = sel.of(docs ?? const []);
    if (l.length != 1) return;
    final d = l.first;
    final n = await askScanName(context, d.name);
    if (n == null) return;
    d.name = n;
    d.updated = DateTime.now().millisecondsSinceEpoch;
    await ScanDocs.put(d);
    sel.clear();
    await _load();
  }

  /// مشاركة المتعلّم: كل مستند PDF (متوازن) زي «تصدير» بالظبط، والـ PDF بيتحفظ مع المستند.
  Future<void> _shareSel() async {
    final l = sel.of(docs ?? const []).where((d) => d.pages.isNotEmpty).toList();
    if (l.isEmpty || busy) return;
    setState(() {
      busy = true;
      progress = 'بنعمل الـ PDF...';
    });
    final out = <String>[];
    try {
      for (var i = 0; i < l.length; i++) {
        final d = l[i];
        if (mounted) setState(() => progress = 'بنعمل الـ PDF ${i + 1}/${l.length}');
        final f = await buildScanPdf(d, balanced: true, realCardSize: true);
        if (!d.pdfs.contains(f.path)) {
          d.pdfs.add(f.path);
          await ScanDocs.put(d);
        }
        out.add(f.path);
      }
    } catch (e, st) {
      AppLog.e('scanHome.share', e, st);
      if (mounted) snack(context, errText(e));
    }
    if (mounted) {
      setState(() {
        busy = false;
        progress = null;
      });
    }
    if (out.isEmpty || !mounted) return;
    final sent = await shareFiles(context, out);
    final s = widget.session;
    if (sent && s != null) {
      for (final d in l) {
        await Store.addLog(s, 'scan', '${d.name} · ${d.pages.length} صفحة · PDF');
      }
    }
  }

  /// مسح المتعلّم بعد تأكيد (مفيش مسح تلقائي خالص).
  Future<void> _deleteSel() async {
    final l = sel.of(docs ?? const []);
    if (l.isEmpty) return;
    final ok = await askYesNo(
        context,
        l.length == 1 ? 'مسح المستند؟' : 'مسح ${l.length} مستندات؟',
        l.length == 1
            ? '«${l.first.name}» (${l.first.pages.length} صفحة${l.first.pdfs.isEmpty ? '' : ' + الـ PDF'}) هيتمسح نهائي.'
            : '${l.map((e) => '«${e.name}»').join('، ')}\nهيتمسحوا نهائي بصفحاتهم والـ PDF بتاعهم.',
        yes: 'امسح',
        no: 'لا');
    if (!ok) return;
    for (final d in l) {
      await ScanDocs.remove(d);
    }
    sel.clear();
    await _load();
  }

  Widget _thumb(ScanDoc d, double w, double h) {
    final cs = Theme.of(context).colorScheme;
    final first = d.pages.isEmpty ? null : d.pages.first.path;
    return SizedBox(
      width: w,
      height: h,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: first != null && File(first).existsSync()
            ? Image.file(File(first), fit: BoxFit.cover, cacheWidth: 200, gaplessPlayback: true)
            : ColoredBox(
                color: cs.surfaceContainerHighest,
                child: Icon(d.isCard ? Icons.badge_rounded : Icons.description_rounded,
                    color: cs.onSurfaceVariant)),
      ),
    );
  }

  Widget _tile(IconData ic, String t, VoidCallback onTap) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: busy ? null : onTap,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 58,
            height: 58,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: cs.surfaceContainerHighest,
              border: Border.all(color: kAccent.withAlpha(70)),
            ),
            child: Icon(ic, color: kAccent, size: 28),
          ),
          const SizedBox(height: 6),
          FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(t, maxLines: 1, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
        ]),
      ),
    );
  }

  Widget _tools() {
    final tiles = <Widget>[
      _tile(Icons.document_scanner_rounded, 'المسح الضوئي', () => _new()),
      _tile(Icons.photo_library_rounded, 'استيراد صور', () => _new(source: 3)),
      _tile(Icons.picture_as_pdf_rounded, 'أدوات PDF', _pdfTools),
      _tile(Icons.badge_rounded, 'بطاقة ID', () => _new(card: true)),
      _tile(Icons.text_snippet_rounded, 'استخراج النص', () => _new(ocr: true)),
      _tile(Icons.folder_open_rounded, 'افتح ملف أو صورة', _openFile),
      _tile(Icons.grid_view_rounded, 'الكل', _all),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: Column(children: [
        for (var r = 0; r < tiles.length; r += 3)
          Row(children: [
            for (var i = r; i < r + 3; i++) Expanded(child: i < tiles.length ? tiles[i] : const SizedBox()),
          ]),
      ]),
    );
  }

  Widget _row(ScanDoc d) {
    final cs = Theme.of(context).colorScheme;
    final on = sel.has(d);
    return Material(
      color: on ? kAccent.withAlpha(40) : Colors.transparent,
      child: InkWell(
        onTap: busy ? null : () => sel.active ? _toggle(d) : _open(d),
        onLongPress: busy ? null : () => _toggle(d),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
          child: Row(children: [
            DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: cs.outlineVariant),
              ),
              child: Padding(padding: const EdgeInsets.all(1), child: _thumb(d, 62, 78)),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(d.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                const SizedBox(height: 6),
                Row(children: [
                  if (d.isCard) ...[
                    Icon(Icons.badge_rounded, size: 15, color: kAccent),
                    const SizedBox(width: 4),
                  ],
                  Text('${d.pages.length}', style: TextStyle(color: cs.onSurfaceVariant)),
                  const SizedBox(width: 3),
                  Icon(Icons.filter_none_rounded, size: 14, color: cs.onSurfaceVariant),
                  if (d.pdfs.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text('PDF', style: TextStyle(fontSize: 11, color: kAccent, fontWeight: FontWeight.bold)),
                  ],
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text('|', style: TextStyle(color: cs.outlineVariant)),
                  ),
                  Flexible(
                    child: Text(_date(d.updated),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textDirection: TextDirection.ltr,
                        style: TextStyle(color: cs.onSurfaceVariant)),
                  ),
                ]),
              ]),
            ),
            Checkbox(
              value: on,
              activeColor: kAccent,
              checkColor: Colors.black,
              onChanged: busy ? null : (_) => _toggle(d),
            ),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final all = docs;
    final searching = q.trim().isNotEmpty;
    final list = all == null
        ? null
        : searching
            ? scanHomeFilter(all, q)
            : (widget.showAll ? all : all.take(kScanRecentCount).toList());
    final selecting = sel.active;
    return PopScope(
      canPop: !selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && selecting) setState(sel.clear);
      },
      child: Scaffold(
        appBar: selecting
            ? AppBar(
                leading: IconButton(
                    tooltip: 'إلغاء التعليم',
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => setState(sel.clear)),
                title: Text('${sel.count} متعلّم'),
                actions: [
                  IconButton(
                      tooltip: 'علّم الكل',
                      icon: const Icon(Icons.select_all_rounded),
                      onPressed: list == null ? null : () => setState(() => sel.selectAll(list))),
                  if (sel.count == 1)
                    IconButton(
                        tooltip: 'تغيير الاسم',
                        icon: const Icon(Icons.edit_rounded),
                        onPressed: busy ? null : _renameSel),
                  IconButton(
                      tooltip: 'مشاركة PDF',
                      icon: const Icon(Icons.ios_share_rounded),
                      onPressed: busy ? null : _shareSel),
                  IconButton(
                      tooltip: 'مسح',
                      icon: Icon(Icons.delete_rounded, color: cs.error),
                      onPressed: busy ? null : _deleteSel),
                ],
              )
            : AppBar(title: Text(widget.showAll ? 'كل المستندات' : 'سكانر'), actions: [
                IconButton(
                  tooltip: 'افتح ملف أو صورة',
                  icon: const Icon(Icons.folder_open_rounded),
                  onPressed: busy ? null : _openFile,
                ),
              ]),
        floatingActionButton: selecting
            ? null
            : FloatingActionButton.large(
                tooltip: 'مستند جديد بالكاميرا',
                shape: const CircleBorder(),
                backgroundColor: kAccent,
                foregroundColor: Colors.black,
                onPressed: busy ? null : () => _new(),
                child: const Icon(Icons.photo_camera_rounded, size: 40),
              ),
        body: SafeArea(
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
              child: TextField(
                controller: search,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'بحث',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: searching
                      ? IconButton(
                          tooltip: 'مسح البحث',
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () => setState(() {
                                search.clear();
                                q = '';
                              }))
                      : null,
                  filled: true,
                  fillColor: cs.surfaceContainerHighest,
                  isDense: true,
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none),
                ),
                onChanged: (v) => setState(() => q = v),
              ),
            ),
            if (busy)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Column(children: [
                  if (progress != null) Text(progress!, style: const TextStyle(fontSize: 12)),
                  const LinearProgressIndicator(),
                ]),
              ),
            Expanded(
              child: list == null
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(
                      padding: const EdgeInsets.only(bottom: 120),
                      children: [
                        if (!widget.showAll && !searching) _tools(),
                        if (!widget.showAll && !searching) const SizedBox(height: 4),
                        Container(
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerLow,
                            borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
                          ),
                          padding: const EdgeInsets.only(top: 6),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 6, 8, 4),
                              child: Row(children: [
                                Expanded(
                                  child: Text(
                                      searching
                                          ? 'نتايج البحث (${list.length})'
                                          : (widget.showAll ? 'كل المستندات (${all!.length})' : 'الأخيرة'),
                                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                                ),
                                if (!widget.showAll && !searching && all!.isNotEmpty)
                                  TextButton(
                                    onPressed: busy ? null : _all,
                                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                                      Text('عرض الكل (${all.length})'),
                                      const Icon(Icons.chevron_left_rounded),
                                    ]),
                                  ),
                              ]),
                            ),
                            if (list.isEmpty)
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 40),
                                child: Center(
                                  child: Text(
                                      searching
                                          ? 'مفيش نتايج'
                                          : 'لسه مفيش مستندات — دوس الكاميرا أو «المسح الضوئي»',
                                      style: TextStyle(color: cs.onSurfaceVariant)),
                                ),
                              )
                            else
                              for (final d in list) _row(d),
                          ]),
                        ),
                      ],
                    ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// المظهر بتاع التطبيق (للاختبارات واللقطات).
ThemeData appThemeFor(Brightness b) => _theme(b);

// ---------------------------------------------------------------------
//  قايمة المستندات
// ---------------------------------------------------------------------
class ScanDocsScreen extends StatefulWidget {
  final Session? session;
  const ScanDocsScreen({super.key, this.session});
  @override
  State<ScanDocsScreen> createState() => _ScanDocsScreenState();
}

class _ScanDocsScreenState extends State<ScanDocsScreen> {
  List<ScanDoc>? docs;
  String q = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final l = await ScanDocs.all();
    if (mounted) setState(() => docs = l);
  }

  String _date(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${_two(t.day)}/${_two(t.month)}/${t.year}  ${_two(t.hour)}:${_two(t.minute)}';
  }

  Future<void> _open({ScanDoc? d, bool card = false}) async {
    await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => ScanDocScreen(
                docId: d?.id, session: widget.session, autoStart: d == null, startCard: card)));
    await _load();
  }

  Future<void> _rename(ScanDoc d) async {
    final n = await askScanName(context, d.name);
    if (n == null) return;
    d.name = n;
    d.updated = DateTime.now().millisecondsSinceEpoch;
    await ScanDocs.put(d);
    await _load();
  }

  Future<void> _delete(ScanDoc d) async {
    final ok = await askYesNo(context, 'مسح المستند؟',
        '«${d.name}» (${d.pages.length} صفحة${d.pdfs.isEmpty ? '' : ' + الـ PDF'}) هيتمسح نهائي.',
        yes: 'امسح', no: 'لا');
    if (!ok) return;
    await ScanDocs.remove(d);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final all = docs;
    final l = all == null
        ? null
        : (q.trim().isEmpty ? all : all.where((d) => d.name.contains(q.trim())).toList());
    return Scaffold(
      appBar: AppBar(title: const Text('مستندات السكانر')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _open(),
        icon: const Icon(Icons.add_rounded),
        label: const Text('مستند جديد'),
      ),
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: TextField(
              decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search_rounded), hintText: 'دوّر بالاسم', isDense: true),
              onChanged: (v) => setState(() => q = v),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                  onPressed: () => _open(card: true),
                  icon: const Icon(Icons.badge_rounded),
                  label: const Text('بطاقة جديدة (وش وضهر)')),
            ),
          ),
          Expanded(
            child: l == null
                ? const Center(child: CircularProgressIndicator())
                : l.isEmpty
                    ? Center(
                        child: Text(all!.isEmpty ? 'لسه مفيش مستندات' : 'مفيش نتايج',
                            style: TextStyle(color: cs.onSurfaceVariant)))
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 90),
                        itemCount: l.length,
                        itemBuilder: (_, i) {
                          final d = l[i];
                          final first = d.pages.isEmpty ? null : d.pages.first.path;
                          return Card(
                            shape: kCardShape,
                            margin: const EdgeInsets.symmetric(vertical: 4),
                            child: ListTile(
                              onTap: () => _open(d: d),
                              leading: SizedBox(
                                width: 46,
                                height: 58,
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(6),
                                  child: first != null && File(first).existsSync()
                                      ? Image.file(File(first), fit: BoxFit.cover, cacheWidth: 140)
                                      : ColoredBox(
                                          color: cs.surfaceContainerHighest,
                                          child: Icon(d.isCard ? Icons.badge_rounded : Icons.description_rounded)),
                                ),
                              ),
                              title: Text(d.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: Text(
                                  '${d.isCard ? 'بطاقة · ' : ''}${d.pages.length} صفحة${d.pdfs.isEmpty ? '' : ' · PDF'}\n${_date(d.updated)}'),
                              isThreeLine: true,
                              trailing: PopupMenuButton<String>(
                                onSelected: (v) => v == 'r' ? _rename(d) : _delete(d),
                                itemBuilder: (_) => const [
                                  PopupMenuItem(value: 'r', child: Text('تغيير الاسم')),
                                  PopupMenuItem(value: 'd', child: Text('مسح')),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ]),
      ),
    );
  }
}

Future<String?> askScanName(BuildContext context, String current, {String title = 'اسم المستند'}) async {
  final c = TextEditingController(text: current);
  final r = await showDialog<String>(
    context: context,
    builder: (d) => Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: Text(title),
        content: TextField(
            controller: c,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (v) => Navigator.pop(d, v)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(d, c.text), child: const Text('حفظ')),
        ],
      ),
    ),
  );
  c.dispose();
  final n = r?.trim();
  return (n == null || n.isEmpty) ? null : n;
}

// ---------------------------------------------------------------------
//  شاشة المستند
// ---------------------------------------------------------------------
class ScanDocScreen extends StatefulWidget {
  final String? docId; // null = مستند جديد فاضي
  final Session? session;
  final bool autoStart; // يفتح التصوير على طول (مستند جديد)
  final bool startCard; // مستند جديد = بطاقة (وش وضهر)
  final int? startSource; // أول تصوير بمصدر معيّن (3 = المعرض) من غير ما يغيّر المصدر المحفوظ
  final bool startOcr; // بعد أول تصوير يفتح «النص» على طول (أداة «استخراج النص»)
  final bool startExport; // مستند موجود: يفتح شاشة التصدير على طول (أداة «أدوات PDF»)
  const ScanDocScreen(
      {super.key,
      this.docId,
      this.session,
      this.autoStart = false,
      this.startCard = false,
      this.startSource,
      this.startOcr = false,
      this.startExport = false});
  @override
  State<ScanDocScreen> createState() => _ScanDocScreenState();
}

class _ScanDocScreenState extends State<ScanDocScreen> {
  static const _prefKey = 'scanDefaultFilter';
  ScanDoc? doc;
  ScanFilter sel = ScanFilter.original; // فلتر الصفحات الجديدة
  ScanFilter? saved; // ⭐
  int source = 1;
  bool busy = false;
  String? progress;
  int cur = 0;
  String? _selectedPath; // الصورة المحددة: الإضافة الجديدة بتتحط جواها (خانة فاضية ٣×٥)
  final pager = PageController();
  final Map<String, double> _aspect = {}; // عرض/طول كل صفحة (للعلامات)

  List<ScanPage> get pages => doc?.pages ?? const [];

  @override
  void initState() {
    super.initState();
    _extStartWatch();
    _init();
  }

  // --- حفظ ملف مفتوح من بره على نفس الملف أو ملف جديد ---
  ExternalOrigin? _ext;
  bool _extDirty = false;
  bool _extBusy = false;
  bool _extLeaving = false;
  Timer? _extTimer;

  String _extSnapshotLegacy() => ExternalSave.snapOf([for (final pg in pages) pg.path],
      [for (final pg in pages) for (final m in pg.marks) '${m.png}:${m.cx}:${m.cy}:${m.w}'].join(','));

  Future<String> _extSnapshot() => ExternalSave.snapOfAsync(
      [for (final pg in pages) pg.path],
      'name=${doc?.name ?? ''} card=${doc?.isCard ?? false} marks=${[for (final pg in pages) for (final m in pg.marks) '${m.png}:${m.cx.toStringAsFixed(6)}:${m.cy.toStringAsFixed(6)}:${m.w.toStringAsFixed(6)}'].join(',')}');

  void _extStartWatch() {
    _extTimer?.cancel();
    _extTimer =
        Timer.periodic(const Duration(milliseconds: 900), (_) => unawaited(_extCheck()));
  }

  /// أول ما الشاشة تجهز: لو ده أول فتح للملف، الحالة الحالية هي الأساس
  /// (مش تعديل). أي اختلاف بعد كده = تعديل يظهر له اختيار الحفظ.
  Future<void> _extBaselineIfNeeded() async {
    final o = _ext;
    if (o == null) return;
    // أول فتح: الحالة الحالية هي الأساس. بصمة قديمة (قبل البصمة الشاملة)
    // ومفيش تعديل عليها: بتترقّى للجديدة بهدوء عشان الشريط ميظهرش على
    // الفاضي بعد التحديث، ولو عليها تعديل لسه متحفظش الشريط يفضل ظاهر
    if (o.snap.isEmpty ||
        (!o.snap.startsWith('v2:') && _extSnapshotLegacy() == o.snap)) {
      o.snap = await _extSnapshot();
      await _extPersist();
    }
    await _extCheck();
  }

  bool _extChecking = false;

  Future<void> _extCheck() async {
    unawaited(_undo.tick());
    final o = _ext;
    if (!mounted || o == null || o.snap.isEmpty || _extChecking) return;
    _extChecking = true;
    try {
      final dirty = await _extSnapshot() != o.snap;
      if (mounted && dirty != _extDirty) setState(() => _extDirty = dirty);
    } finally {
      _extChecking = false;
    }
  }

  Future<void> _extPersist() async {
    final d = doc; if (d != null) { d.extUri = _ext?.uri ?? ''; d.extName = _ext?.name ?? ''; d.extMime = _ext?.mime ?? ''; d.extSnap = _ext?.snap ?? ''; await ScanDocs.put(d); }
  }

  Future<({Uint8List bytes, String ext})> _extOutput(bool same) async {
    final o = _ext!;
    if (pages.isEmpty) {
      throw const ExternalSaveError(
          'مفيش صفحات في المستند دلوقتي، فمش هنكتب ملف فاضي فوق الأصلي. ضيف صفحة أو اخرج من غير حفظ.');
    }
    if (o.isPdf || pages.length > 1) {
      if (same && !o.isPdf) {
        throw const ExternalSaveError(
            'الملف الأصلي صورة واحدة والمستند بقى أكتر من صفحة، فمينفعش يتحفظ عليه. اعمل ملف PDF جديد.',
            offerNew: true);
      }
      final pageBytes = <Uint8List>[
        for (final pg in pages)
          pg.marks.isEmpty ? await File(pg.path).readAsBytes() : await _withMarks(pg)
      ];
      return (bytes: await ExternalSave.plainPdf(pageBytes), ext: 'pdf');
    }
    final pg = pages.single;
    final raw = pg.marks.isEmpty ? await File(pg.path).readAsBytes() : await _withMarks(pg);
    final ext = ExternalSave.extOf(o.name, o.mime, 'jpg');
    return (bytes: await ExternalSave.asFormat(raw, ext), ext: ext);
  }

  /// حفظ التعديل: same = فوق الأصلي بنفس الـ URI في مكانه، وغير كده
  /// ملف جديد بمختار النظام. بيرجّع true لو اتحفظ فعلاً.
  Future<bool> _extDoSave(bool same) async {
    final o = _ext;
    if (o == null || _extBusy) return false;
    setState(() => _extBusy = true);
    File? tmp;
    try {
      final out = await _extOutput(same);
      tmp = File(
          '${(await Store.dir()).path}/extsave_${DateTime.now().microsecondsSinceEpoch}.${out.ext}');
      await tmp.writeAsBytes(out.bytes, flush: true);
      if (!mounted) return false;
      if (same) {
        // إذن الكتابة موجود: كتابة مباشرة. العنوان قراية بس (اتفتح من
        // تطبيق تاني): اختيار نفس الملف مرة واحدة من مختار النظام
        // بإذن كتابة ثابت، وبعدها الكتابة فوقه والحفظ الجاي مباشر
        final outcome = await ExternalSave.saveSameInteractive(context, o, tmp.path,
            persistOrigin: _extPersist);
        if (outcome == ExternalSameOutcome.wantNew && mounted) {
          setState(() => _extBusy = false);
          return await _extDoSave(false);
        }
        if (outcome != ExternalSameOutcome.saved) return false;
        o.snap = await _extSnapshot();
        await _extPersist();
        if (mounted) {
          setState(() => _extDirty = false);
          snack(context, 'اتحفظ على نفس الملف: ${o.name}');
        }
        return true;
      }
      final created = await ExternalSave.createFile(
          ExternalSave.suggestedName(o, out.ext), ExternalSave.mimeOfExt(out.ext));
      if (created == null || created.uri.isEmpty) return false; // لغى: مفيش حفظ صامت
      final w = await ExternalSave.writeUri(created.uri, tmp.path);
      if (w.error != null) {
        if (mounted) {
          snack(context, 'تعذر إنشاء الملف الجديد: ${w.error} (مفيش حاجة اتحفظت في مكان تاني)');
        }
        return false;
      }
      _ext = ExternalOrigin(
          uri: created.uri,
          name: created.name.isEmpty ? ExternalSave.suggestedName(o, out.ext) : created.name,
          mime: created.mime.isEmpty ? ExternalSave.mimeOfExt(out.ext) : created.mime,
          snap: await _extSnapshot());
      await _extPersist();
      if (mounted) {
        setState(() => _extDirty = false);
        snack(context, 'اتعمل ملف جديد: ${_ext!.name}');
      }
      return true;
    } on ExternalSaveError catch (e) {
      if (!mounted) return false;
      if (same && e.offerNew) {
        final wantNew =
            await askExternalNewInstead(context, 'مينفعش الحفظ على نفس الملف', e.message);
        if (wantNew && mounted) {
          setState(() => _extBusy = false);
          return await _extDoSave(false);
        }
        return false;
      }
      snack(context, e.message);
      return false;
    } catch (e, st) {
      AppLog.e('extSave.scan', e, st);
      if (mounted) snack(context, 'تعذر حفظ التعديل: ${errText(e)}');
      return false;
    } finally {
      if (tmp != null) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      if (mounted && _extBusy) setState(() => _extBusy = false);
    }
  }

  /// خروج وفي تعديل متحفظش على الأصل: نفس الاختيارين + خروج من غير حفظ.
  Future<void> _extAskExit() async {
    final o = _ext;
    if (o == null || _extBusy) return;
    final choice = await askExternalSave(context, o.name);
    if (!mounted || choice == null) return;
    if (choice == 'exit') {
      setState(() => _extLeaving = true);
      Navigator.pop(context);
      return;
    }
    if (await _extDoSave(choice == 'same') && mounted) Navigator.pop(context);
  }

  Widget _extBar() => _ext == null || !_extDirty
      ? const SizedBox.shrink()
      : externalSaveBar(
          name: _ext!.name,
          busy: _extBusy,
          onSame: () => unawaited(_extDoSave(true)),
          onNew: () => unawaited(_extDoSave(false)));

  // --- التراجع العام (تعديل/حذف/إضافة/ترتيب/توقيع/اسم المستند) ---
  late final ScreenUndo _undo = ScreenUndo(
    fingerprint: () async =>
        '${await _extSnapshot()}#doc=${doc?.id ?? ''}#pdfs=${doc?.pdfs.join(',') ?? ''}',
    capture: (fp) async {
      final d = doc!;
      final j = Map<String, dynamic>.from(d.toJson())
        ..remove('ext') // أصل الملف الخارجي مش بيتراجع
        ..remove('u');
      return ScreenUndo.snap(
        fp,
        [for (final pg in d.pages) pg.path],
        const [],
        extraFiles: [
          for (final pg in d.pages)
            for (final m in pg.marks) m.png,
          ...d.pdfs,
        ],
        extra: {'doc': jsonEncode(j)},
      );
    },
    restore: (snap) async {
      await ScreenUndo.applySnap(snap,
          cleanPaths: [for (final pg in pages) pg.path]);
      final restored = ScanDoc.fromJson(jsonDecode(snap.extra['doc'] ?? '{}'));
      if (restored == null) throw Exception('تعذر قراءة حالة التراجع');
      // أصل الملف الخارجي الحالي يفضل زي ما هو
      restored.extUri = doc?.extUri ?? '';
      restored.extName = doc?.extName ?? '';
      restored.extMime = doc?.extMime ?? '';
      restored.extSnap = doc?.extSnap ?? '';
      restored.updated = DateTime.now().millisecondsSinceEpoch;
      final p = await SharedPreferences.getInstance();
      final list = ScanDocs.decodeList(p.getString(ScanDocs.key));
      list.removeWhere((e) => e.id == restored.id);
      if (restored.pages.isNotEmpty || restored.pdfs.isNotEmpty) {
        list.add(restored);
      }
      await p.setString(ScanDocs.key, ScanDocs.encodeList(list));
      if (!mounted) return;
      setState(() {
        doc = restored;
        cur = pages.isEmpty ? 0 : cur.clamp(0, pages.length - 1);
        if (_selectedPath != null &&
            !pages.any((e) => e.path == _selectedPath)) {
          _selectedPath = null;
        }
      });
      if (pages.isNotEmpty && pager.hasClients) pager.jumpToPage(cur);
      await _extCheck();
    },
    isBusy: () => busy || _extBusy || doc == null,
    onChanged: () {
      if (mounted) setState(() {});
    },
    onError: (m) {
      if (mounted) snack(context, m);
    },
  );

  @override
  void dispose() {
    _extTimer?.cancel();
    _undo.dispose();
    pager.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    try {
      final p = await SharedPreferences.getInstance();
      final i = p.getInt(_prefKey);
      if (i != null && i >= 0 && i < ScanFilter.values.length) {
        saved = ScanFilter.values[i];
        sel = saved!;
      }
      source = await scanDocSource();
      ScanDoc? d;
      if (widget.docId != null) d = await ScanDocs.byId(widget.docId!);
      d ??= ScanDoc.fresh(card: widget.startCard);
      d.pages.removeWhere((e) => !File(e.path).existsSync());
      if (!mounted) return;
      setState(() => doc = d);
      if (d.extUri.isNotEmpty || d.extName.isNotEmpty) {
        _ext = ExternalOrigin(
            uri: d.extUri, name: d.extName, mime: d.extMime, snap: d.extSnap);
        unawaited(_extBaselineIfNeeded());
      }
      // صورة رجعت بعد ما أندرويد قفل التطبيق وهو في المعرض/الكاميرا
      final lost = await takeLostPick('scanner');
      if (lost != null && mounted) {
        await _addFiles([lost], manual: true);
      } else if (widget.autoStart && mounted) {
        if (d.isCard) {
          await _captureCard();
        } else {
          await _capture(forceSource: widget.startSource);
          if (widget.startOcr && mounted && pages.isNotEmpty) await _ocr();
        }
      } else if (widget.startExport && mounted && d.pages.isNotEmpty) {
        await _export();
      }
    } catch (e, st) {
      AppLog.e('scanner.init', e, st);
      if (mounted) setState(() => doc ??= ScanDoc.fresh());
    }
  }

  Future<void> _persist() async {
    final d = doc;
    if (d == null) return;
    d.updated = DateTime.now().millisecondsSinceEpoch;
    try {
      await ScanDocs.put(d);
    } catch (e, st) {
      AppLog.e('scanner.persist', e, st);
    }
  }

  void _setBusy(bool v, [String? text]) {
    if (!mounted) return;
    setState(() {
      busy = v;
      progress = v ? text : null;
    });
  }

  Future<void> _toggleDefault() async {
    final p = await SharedPreferences.getInstance();
    if (saved == sel) {
      await p.remove(_prefKey);
      saved = null;
    } else {
      await p.setInt(_prefKey, sel.index);
      saved = sel;
    }
    if (mounted) setState(() {});
  }

  void _goto(int i) {
    if (pages.isEmpty) return;
    cur = i.clamp(0, pages.length - 1);
    if (pager.hasClients) pager.jumpToPage(cur);
    setState(() {});
  }

  // ---------- التصوير ----------

  int get _room => kScanMaxPages - pages.length;

  /// «افتح ملف أو صورة» زي فولدر «ملفاتي»: مختار النظام بكل تطبيقات الجهاز،
  /// والصفحات بتتزود على المستند ده زي ما هي (PDF بصفحاته، صورة صفحة واحدة).
  Future<void> _openFileIntoDoc() async {
    if (busy || doc == null) return;
    if (_room <= 0) {
      snack(context, 'وصلت للحد: $kScanMaxPages صفحة في المستند');
      return;
    }
    String? picked;
    try {
      picked = (await OpenedFiles.pickFile())?.path;
    } catch (e, st) {
      AppLog.e('scanner.pickFile', e, st);
      if (mounted) snack(context, 'تعذر فتح اختيار الملف');
      return;
    }
    if (picked == null || !mounted) return;
    _setBusy(true, 'بنفتح الملف…');
    try {
      var got = await OpenedFiles.fileToScanPages(picked);
      if (!mounted) return;
      var extra = 0;
      if (got.length > _room) {
        extra = got.length - _room;
        for (final x in got.sublist(_room)) {
          await Store.archivePath(x); // الزيادة في «ملفاتي» مش بتتمسح
        }
        got = got.sublist(0, _room);
      }
      final start = pages.length;
      var addedPages = 0;
      var skippedDup = 0;
      for (final x in got) {
        if (!mounted) break;
        if (!await confirmImageNotDuplicate(
            context, x, [for (final pg in doc!.pages) pg.path],
            where: 'المستند ده', exactOnly: doc!.isCard)) {
          skippedDup++;
          await Store.archivePath(x); // المكررة متضيعش: في "ملفاتي"
          continue;
        }
        doc!.pages.add(ScanPage(x));
        addedPages++;
      }
      await _persist();
      if (!mounted) return;
      setState(() {});
      _goto(start);
      snack(
          context,
          skippedDup > 0
              ? 'اتضافت $addedPages صفحة، واتلغى حفظ $skippedDup صفحة مكررة (في "ملفاتي")'
              : extra > 0
                  ? 'اتضافت $addedPages صفحة، والباقي ($extra) في «ملفاتي» (الحد $kScanMaxPages)'
                  : 'اتضافت $addedPages صفحة من الملف');
    } catch (e) {
      if (mounted) snack(context, 'تعذر فتح الملف: ${errText(e)} (الملف في «ملفاتي»)');
    } finally {
      _setBusy(false);
    }
  }

  Future<void> _pickSource() async {
    final v = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Padding(
              padding: EdgeInsets.only(bottom: 6),
              child: Text('التصوير بـ', style: TextStyle(fontWeight: FontWeight.bold))),
          for (final (v, t, ic) in kScanSources)
            ListTile(
              leading: Icon(ic),
              title: Text(t),
              subtitle: v == 1
                  ? const Text('قص تلقائي، صورة أصغر شوية')
                  : v == 2
                      ? const Text('قص + تنضيف من جوجل نفسها')
                      : v == 0
                          ? const Text('أعلى دقة: حدود حيّة وتصوير تلقائي وسريع')
                          : const Text('صور من الموبايل وبعدها القص'),
              trailing: v == source ? Icon(Icons.check_rounded, color: kAccent) : null,
              onTap: () => Navigator.pop(c, v),
            ),
        ]),
      ),
    );
    if (v == null) return;
    (await SharedPreferences.getInstance()).setInt('scanDocSource', v);
    if (mounted) setState(() => source = v);
  }

  /// ماسح جوجل فشل في آخر ١٠ دقايق؟ (للسكانر بس: نروح لكاميرا A2R على طول من غير ما نستنى الخطأ تاني)
  Future<bool> _googleRecentlyFailed() async {
    final t = (await SharedPreferences.getInstance()).getInt('scanDocGoogleFailAt') ?? 0;
    return DateTime.now().millisecondsSinceEpoch - t < 10 * 60 * 1000;
  }

  /// تصوير صفحات جديدة (أو صفحة واحدة مكان [replaceAt] = إعادة تصوير).
  Future<void> _capture({int? replaceAt, int? forceSource}) async {
    if (busy || doc == null) return;
    if (replaceAt == null && _room <= 0) {
      snack(context, 'وصلت للحد: $kScanMaxPages صفحة في المستند');
      return;
    }
    final limit = replaceAt != null ? 1 : (doc!.isCard ? 1 : _room);
    final src = forceSource ?? source;
    try {
      if (src == 3) {
        await _addGallery(replaceAt: replaceAt, limit: limit);
      } else if (src == 0) {
        await _captureA2R(replaceAt: replaceAt, limit: limit);
      } else {
        if (await _googleRecentlyFailed()) {
          await _captureA2R(replaceAt: replaceAt, limit: limit);
          return;
        }
        final before = (await SharedPreferences.getInstance()).getInt('scannerFailedAt');
        if (!mounted) return;
        final got = await scanImages(context, limit,
            mode: src == 2 ? ScannerMode.full : ScannerMode.base,
            camFallback: true,
            profile: ImageQualityProfile.receipts,
            retryFailed: true);
        final manual = _lastScanManual;
        final enhanced = _lastScanEnhanced && !manual;
        if (!mounted) return;
        if (got.isEmpty) {
          final after = (await SharedPreferences.getInstance()).getInt('scannerFailedAt');
          if (after != null && after != before) {
            // B4: ماسح جوجل فشل دلوقتي → كاميرا A2R تفتح فعلاً
            await (await SharedPreferences.getInstance())
                .setInt('scanDocGoogleFailAt', DateTime.now().millisecondsSinceEpoch);
            if (mounted) await _captureA2R(replaceAt: replaceAt, limit: limit);
          }
          return;
        }
        await _addFiles(got, manual: manual, enhanced: enhanced, replaceAt: replaceAt);
      }
    } catch (e, st) {
      AppLog.e('scanner.capture', e, st);
      if (mounted) snack(context, errText(e));
    }
  }

  /// بيحفظ صورة في مجلد التطبيق بأصلها (من غير تصغير ولا إعادة ضغط).
  Future<String> _persistShot(String src) => persistImage(src, 'scan_${DateTime.now().microsecondsSinceEpoch}.jpg',
      filter: ScanFilter.original, applyNow: false, keepOriginal: true, profile: ImageQualityProfile.receipts);

  void _insert(String path, {int? replaceAt}) {
    final d = doc!;
    if (replaceAt != null && replaceAt <= d.pages.length) {
      d.pages.insert(replaceAt, ScanPage(path));
      cur = replaceAt;
    } else {
      d.pages.add(ScanPage(path));
      cur = d.pages.length - 1;
    }
  }

  /// صور جت من ماسح جوجل أو المعرض أو الكاميرا العادية.
  /// manual (مش مقصوصة) → شاشة القص لكل صورة (B6/B18). من جوجل → فلتر المستند الافتراضي مرة واحدة من الأصل.
  Future<void> _addFiles(List<String> got,
      {bool manual = false, bool enhanced = false, int? replaceAt}) async {
    final start = replaceAt ?? pages.length;
    var n = 0;
    var skippedDup = 0;
    final replacePath =
        (replaceAt != null && replaceAt < pages.length) ? pages[replaceAt].path : null;
    _setBusy(true, 'بنحفظ الصفحات...');
    try {
      for (final g in got) {
        if (replaceAt == null && _room <= 0) break;
        if (!await confirmImageNotDuplicate(
            context,
            g,
            [for (final pg in pages) if (pg.path != replacePath) pg.path],
            where: 'المستند ده',
            exactOnly: doc!.isCard)) {
          skippedDup++;
          continue;
        }
        final saved = await _persistShot(g);
        if (enhanced) await Store.setEnhanced(saved, true);
        if (!manual && !enhanced && sel != ScanFilter.original) {
          await Store.setEdit(saved, EditParams(filter: sel));
          await Store.setEditPending(saved, true);
        }
        _insert(saved, replaceAt: replaceAt == null ? null : replaceAt + n);
        n++;
      }
      await _persist();
    } finally {
      _setBusy(false);
    }
    if (!mounted) return;
    if (skippedDup > 0) {
      snack(context, 'اتلغى حفظ $skippedDup صفحة مكررة');
    }
    if (n == 0) return;
    setState(() {});
    if (got.length > n + skippedDup) {
      snack(context, 'اتضاف $n بس: الحد $kScanMaxPages صفحة');
    }
    _goto(start);
    if (manual) {
      for (var i = start; i < start + n && i < pages.length; i++) {
        if (!mounted) break;
        _lastScanManual = true; // القص التلقائي يشتغل في شاشة التعديل
        final r = await _edit(i, tab: 0, fromCapture: true);
        if (r == _EditEnd.retake || r == _EditEnd.stop) break;
      }
    } else {
      for (var i = start; i < start + n && i < pages.length; i++) {
        await _bakePending(i);
      }
    }
  }

  /// لو الصفحة عليها تعديل متسجّل ومش مرسوم (فلتر/اتجاه): بنرسمه مرة واحدة من الأصل.
  Future<void> _bakePending(int i) async {
    if (i < 0 || i >= pages.length) return;
    final p = pages[i].path;
    if (!await Store.editPending(p)) return;
    final e = await Store.editOf(p);
    if (e == null) return;
    try {
      _setBusy(true, 'بنطبّق الفلتر...');
      final np = await renderEditedPage(p, 'scan_', e);
      if (i < pages.length && pages[i].path == p) {
        pages[i].path = np;
        await _persist();
      }
    } catch (e, st) {
      AppLog.e('scanner.bake', e, st);
    } finally {
      _setBusy(false);
    }
  }

  A2RCamState _camState({bool close = false}) => A2RCamState(
      count: pages.length, thumb: pages.isEmpty ? null : pages.last.path, close: close);

  /// كاميرا A2R (أعلى دقة): كل لقطة بتتحفظ بأصلها، وبعدها شاشة القص. التصوير السريع بيقص في الخلفية.
  /// autoOrient: لو الموبايل كان عرضي، الصفحة بتتلف لوحدها (C2، السكانر بس).
  Future<void> _captureA2R({int? replaceAt, int limit = kScanMaxPages}) async {
    if (!await ensureCamera(context)) return;
    if (!mounted) return;
    final single = replaceAt != null || limit <= 1;
    var added = 0;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => A2RCameraScreen(
          title: doc!.isCard ? 'بطاقة' : 'سكانر',
          receiptQuality: true,
          single: single,
          autoOrient: true,
          count: pages.length,
          thumb: pages.isEmpty ? null : pages.last.path,
          onShot: (p) async {
            final at = replaceAt == null ? null : replaceAt + added;
            final i = await _saveShot(p, replaceAt: at);
            if (i == null) return _camState();
            added++;
            _lastScanManual = true;
            final r = await _edit(i, tab: 0, fromCapture: true);
            if (r == _EditEnd.retake) {
              added--;
              return _camState(); // الصفحة القديمة راحت الأرشيف والكاميرا مفتوحة
            }
            return _camState(close: single || _room <= 0);
          },
          onFastShot: single ? null : (p, quad) => _fastShot(p),
          onUndoLast: single ? null : _undoLast,
          onGallery: () async {
            final before = pages.length;
            await _addGallery(replaceAt: replaceAt, limit: limit);
            return _camState(close: pages.length > before);
          },
        ),
      ),
    );
  }

  Future<int?> _saveShot(String p, {int? replaceAt}) async {
    if (replaceAt == null && _room <= 0) {
      if (mounted) snack(context, 'وصلت للحد: $kScanMaxPages صفحة');
      return null;
    }
    try {
      if (!await confirmImageNotDuplicate(
          context,
          p,
          [
            for (var i = 0; i < pages.length; i++)
              if (i != replaceAt) pages[i].path
          ],
          where: 'المستند ده',
          exactOnly: doc!.isCard)) {
        return null;
      }
      final turns = gShotTurns.remove(p) ?? 0;
      final saved = await _persistShot(p);
      if (turns != 0 || sel != ScanFilter.original) {
        await Store.setEdit(saved, EditParams(turns: turns, filter: sel));
        await Store.setEditPending(saved, true);
      }
      _insert(saved, replaceAt: replaceAt);
      await _persist();
      if (mounted) setState(() {});
      return cur;
    } catch (e, st) {
      AppLog.e('scanner.saveShot', e, st);
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
      return null;
    }
  }

  /// لقطة سريعة: قص تلقائي + اتجاه + فلتر في رسمة واحدة من الأصل، من غير فتح المحرر.
  Future<A2RCamState?> _fastShot(String src) async {
    if (_room <= 0) {
      return A2RCamState(count: pages.length, thumb: pages.last.path, warning: 'وصلت للحد: $kScanMaxPages صفحة');
    }
    String? saved;
    try {
      if (!await confirmImageNotDuplicate(
          context, src, [for (final pg in pages) pg.path],
          where: 'المستند ده', exactOnly: doc!.isCard)) {
        return A2RCamState(
            count: pages.length,
            thumb: pages.isEmpty ? null : pages.last.path,
            warning: 'الصورة مكررة، متتحفظتش');
      }
      final turns = gShotTurns.remove(src) ?? 0;
      saved = await _persistShot(src);
      var path = saved;
      final q = await detectDocQuad(saved); // على الصورة قبل اللف
      if (q != null || turns != 0 || sel != ScanFilter.original) {
        path = await renderEditedPage(
            saved, 'scan_', EditParams(quad: q == null ? null : rotateQuadCw(q, turns), turns: turns, filter: sel));
        await Store.del(saved);
        saved = null;
      }
      _insert(path);
      await _persist();
      if (mounted) setState(() {});
      final warn = q == null
          ? 'حدود الورقة مش واضحة. الصورة كاملة محفوظة، افتح القص وحدد الأركان بإيدك'
          : await qualityWarning(path);
      return A2RCamState(count: pages.length, thumb: path, warning: warn);
    } catch (e, st) {
      AppLog.e('scanner.fastShot', e, st);
      if (saved != null) await Store.del(saved);
      if (mounted) snack(context, 'حصل خطأ: ${errText(e)}');
      return null;
    }
  }

  Future<A2RCamState?> _undoLast() async {
    if (pages.isEmpty) return _camState();
    final p = pages.removeLast();
    cur = math.max(0, pages.length - 1);
    await _persist();
    if (mounted) setState(() {});
    await Store.del(p.path); // لقطة لسه متصوّرة حالاً واتلغت من جوه الكاميرا
    return _camState();
  }

  Future<void> _addGallery({int? replaceAt, int limit = kScanMaxPages}) async {
    await markPickTarget('scanner');
    List<XFile> xs;
    try {
      if (limit <= 1) {
        final x = await ImagePicker().pickImage(source: ImageSource.gallery);
        xs = [?x];
      } else {
        xs = await ImagePicker().pickMultiImage(); // الزيادة عن الحد بتتشال في _addFiles
      }
    } catch (e, st) {
      AppLog.e('scanner.gallery', e, st);
      if (mounted) snack(context, 'تعذر فتح المعرض');
      return;
    } finally {
      await clearPickTarget();
    }
    if (xs.isEmpty || !mounted) return;
    await _addFiles([for (final x in xs) x.path], manual: true, replaceAt: replaceAt);
  }

  // ---------- بطاقة ----------

  Future<bool> _bigPrompt(String title, String body, IconData icon) async {
    final r = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (c) => Scaffold(
          appBar: AppBar(title: const Text('بطاقة')),
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(icon, size: 120, color: kAccent),
                const SizedBox(height: 20),
                Text(title,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold)),
                const SizedBox(height: 10),
                Text(body, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16)),
                const SizedBox(height: 30),
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: FilledButton.icon(
                      onPressed: () => Navigator.pop(c, true),
                      icon: const Icon(Icons.photo_camera_rounded),
                      label: const Text('صوّر', style: TextStyle(fontSize: 18))),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
    return r == true;
  }

  /// بطاقة: الوش والضهر صفحتين في نفس المستند (مفيش نسخ سايبة في الأرشيف).
  Future<void> _captureCard() async {
    final d = doc;
    if (d == null || busy) return;
    if (!d.isCard) {
      if (d.pages.isNotEmpty) {
        // البطاقة مستند لوحدها: القديم بيفضل محفوظ في «ملفاتي»
        await _persist();
        if (!mounted) return;
        await Navigator.pushReplacement(context,
            MaterialPageRoute(builder: (_) => ScanDocScreen(session: widget.session, autoStart: true, startCard: true)));
        return;
      }
      setState(() {
        d.kind = 'card';
        d.name = scanDefaultName(DateTime.fromMillisecondsSinceEpoch(d.created), card: true);
      });
    }
    if (d.pages.isEmpty) {
      if (!await _bigPrompt('وش البطاقة', 'حط البطاقة على حاجة غامقة وصوّر الوش', Icons.badge_rounded)) return;
      if (!mounted) return;
      await _capture();
      if (!mounted || d.pages.isEmpty) return;
    }
    if (d.pages.length == 1) {
      if (!await _bigPrompt('اقلب البطاقة', 'دلوقتي صوّر الضهر', Icons.flip_rounded)) return;
      if (!mounted) return;
      await _capture();
    }
  }

  // ---------- التعديل ----------

  /// شاشة التعديل (قص/تدوير/فلتر) مع التنقل بين الصفحات والحذف وإعادة التصوير.
  /// B1: الأوامر اللي بترجع من المحرر (‹ › / طبّق على الكل) بتتفك صح ومبتتحفظش كمسار صفحة.
  Future<_EditEnd> _edit(int i, {int tab = 0, bool fromCapture = false}) async {
    var idx = i;
    while (mounted && pages.isNotEmpty) {
      idx = idx.clamp(0, pages.length - 1);
      final page = pages[idx];
      final old = page.path;
      if (!mounted) break;
      final nav = Navigator.of(context);
      final out = await nav.push<String>(
        PageRouteBuilder<String>(
          transitionDuration: const Duration(milliseconds: 160),
          reverseTransitionDuration: const Duration(milliseconds: 120),
          pageBuilder: (_, _, _) => EditorPage(
              path: old,
              prefix: 'scan_',
              initialTab: tab,
              canRetake: true,
              pageIndex: idx,
              pageCount: pages.length,
              canDelete: true),
          transitionsBuilder: (_, a, _, child) => FadeTransition(opacity: a, child: child),
        ),
      );
      tab = 0;
      if (!mounted) return _EditEnd.stop;
      if (out == null) {
        await _bakePending(pages.indexOf(page)); // رجوع من غير ✓: الاتجاه/الفلتر المتسجل بيترسم
        _goto(pages.indexOf(page));
        return _EditEnd.done;
      }
      if (out == kRetake) {
        final at = pages.indexOf(page);
        pages.remove(page);
        await Store.archivePath(old); // إعادة التصوير مبتمسحش: القديمة للأرشيف
        await _persist();
        if (mounted) setState(() {});
        if (fromCapture && source == 0) return _EditEnd.retake; // الكاميرا لسه مفتوحة تحت
        await _capture(replaceAt: at.clamp(0, pages.length));
        return _EditEnd.retake;
      }
      if (out == kDelete) {
        await _removePage(page, ask: false);
        continue;
      }
      final (:path, :dir, :allStyle) = parseEditorResult(out);
      if (path != old && File(path).existsSync()) {
        page.path = path;
        await _persist();
        if (mounted) setState(() {});
      }
      if (allStyle != null) {
        await _applyStyleToAll(allStyle, except: page);
        return _EditEnd.done;
      }
      if (dir == null) {
        _goto(pages.indexOf(page));
        return _EditEnd.done;
      }
      if (dir == 'prev') {
        idx = pages.indexOf(page) - 1;
        continue;
      }
      idx = pages.indexOf(page) + 1;
      if (idx >= pages.length) {
        // آخر صفحة + «التالي»: صفحة جديدة
        if (fromCapture && source == 0) return _EditEnd.done; // الكاميرا مفتوحة تحت
        await _capture();
        return _EditEnd.done;
      }
    }
    return _EditEnd.done;
  }

  /// فلتر/تباين/إضاءة/حدة على كل الصفحات مع الحفاظ على قص وتدوير كل صفحة (رسمة واحدة من الأصل لكل صفحة).
  Future<void> _applyStyleToAll(EditParams? style, {ScanPage? except, ScanFilter? filter}) async {
    final list = [for (final p in pages) if (p != except) p];
    if (list.isEmpty) return;
    var done = 0, failed = 0;
    _setBusy(true, 'بنطبّق على الكل 0/${list.length}');
    try {
      for (final pg in list) {
        if (!mounted) break;
        try {
          final prev = await Store.editOf(pg.path);
          final f = filter ?? style?.filter ?? prev?.filter ?? ScanFilter.original;
          final np = await renderEditedPage(
              pg.path,
              'scan_',
              EditParams(
                quad: prev?.quad,
                turns: prev?.turns ?? 0,
                angle: prev?.angle ?? 0,
                filter: f,
                contrast: style?.contrast ?? prev?.contrast ?? 0,
                brightness: style?.brightness ?? prev?.brightness ?? 0,
                sharp: style?.sharp ?? prev?.sharp ?? 0,
                levels: f == prev?.filter ? prev?.levels : null,
                areas: prev?.areas ?? const [],
                ink: prev?.ink ?? const [],
              ));
          pg.path = np;
          await _persist();
        } catch (e, st) {
          failed++;
          AppLog.e('scanner.applyAll', e, st);
        }
        done++;
        if (mounted) setState(() => progress = 'بنطبّق على الكل $done/${list.length}');
      }
    } finally {
      _setBusy(false);
    }
    if (mounted) snack(context, failed == 0 ? 'اتطبق على كل الصفحات' : 'اتطبق، و$failed صفحة فشلت');
  }

  /// تدوير سريع ٩٠° (من الأصل، رسمة واحدة) مع لف حدود القص ومكان العلامات.
  Future<void> _rotate(int i) async {
    if (busy || i < 0 || i >= pages.length) return;
    final pg = pages[i];
    _setBusy(true, 'بنلف الصفحة...');
    try {
      final e = await Store.editOf(pg.path) ?? const EditParams();
      final np = await renderEditedPage(
          pg.path,
          'scan_',
          EditParams(
              quad: e.quad == null ? null : rotateQuadCw(e.quad!, 1),
              turns: (e.turns + 1) % 4,
              angle: e.angle,
              filter: e.filter,
              contrast: e.contrast,
              brightness: e.brightness,
              sharp: e.sharp,
              levels: e.levels,
              areas: [for (final ar in e.areas) ar.turned(true)],
              ink: [for (final st in e.ink) st.turned(true)]));
      final a = _aspect[pg.path];
      pg.marks = [
        for (final m in pg.marks) m.copy(cx: 1 - m.cy, cy: m.cx, w: a == null ? m.w : (m.w * a).clamp(.03, 1.0).toDouble())
      ];
      pg.path = np;
      await _persist();
    } catch (e, st) {
      AppLog.e('scanner.rotate', e, st);
      if (mounted) snack(context, errText(e));
    } finally {
      _setBusy(false);
    }
  }

  /// حذف صفحة (بتأكيد) مع «تراجع». الملف بيتمسح بعد ما الرسالة تختفي.
  Future<void> _removePage(ScanPage pg, {bool ask = true}) async {
    if (ask) {
      final ok = await askYesNo(context, 'حذف الصفحة؟', 'الصفحة ${pages.indexOf(pg) + 1} هتتشال من المستند.',
          yes: 'احذف', no: 'لا');
      if (!ok || !mounted) return;
    }
    final at = pages.indexOf(pg);
    if (at < 0) return;
    pages.removeAt(at);
    if (_selectedPath == pg.path) _selectedPath = null;
    ScanDocs.hold.add(pg.path);
    cur = cur.clamp(0, math.max(0, pages.length - 1));
    await _persist();
    if (!mounted) return;
    setState(() {});
    var undone = false;
    final m = ScaffoldMessenger.of(context);
    m.hideCurrentSnackBar();
    final ctl = m.showSnackBar(SnackBar(
      content: const Text('الصفحة اتحذفت'),
      duration: const Duration(seconds: 5),
      persist: false, // يختفي لوحده بعد مدته، ميفضلش ثابت
      action: SnackBarAction(
          label: 'تراجع',
          onPressed: () async {
            undone = true;
            ScanDocs.hold.remove(pg.path);
            if (!mounted || doc == null) return;
            doc!.pages.insert(at.clamp(0, doc!.pages.length), pg);
            await _persist();
            if (mounted) _goto(at);
          }),
    ));
    unawaited(ctl.closed.then((_) async {
      if (undone) return;
      ScanDocs.hold.remove(pg.path);
      final still = (await ScanDocs.files()).contains(pg.path);
      if (!still) {
        await Store.del(pg.path);
        for (final mk in pg.marks) {
          try {
            await File(mk.png).delete();
          } catch (_) {}
        }
      }
    }));
  }

  Future<void> _reorder(int a, int b) async {
    // onReorderItem: b متظبط خلاص بعد شيل العنصر
    final p = pages.removeAt(a);
    pages.insert(b, p);
    cur = b;
    await _persist();
    if (mounted) _goto(b);
  }


  // ---------- تعديل جوه الصورة (زي ملف الإيصالات) ----------

  void _toggleSelectPage(ScanPage pg) {
    setState(() => _selectedPath = _selectedPath == pg.path ? null : pg.path);
    if (_selectedPath != null) {
      snack(context, 'الصورة دي محددة: الإضافة الجديدة هتنزل في مكان فاضي جواها وتقدر تتحكم في مكانها وحجمها');
    }
  }

  /// صورة واحدة جديدة بمصدر التصوير المختار، جاهزة تتحط جوه الصورة المحددة.
  Future<String?> _captureOneScanImage() async {
    String? raw;
    var enhanced = false;
    if (source == 3) {
      await markPickTarget('scanner');
      try {
        final x = await ImagePicker().pickImage(source: ImageSource.gallery);
        raw = x?.path;
      } catch (e, st) {
        AppLog.e('scanner.oneGallery', e, st);
        if (mounted) snack(context, 'تعذر فتح المعرض');
        return null;
      } finally {
        await clearPickTarget();
      }
      _lastScanManual = true;
    } else if (source == 0 || await _googleRecentlyFailed()) {
      if (!mounted || !await ensureCamera(context) || !mounted) return null;
      String? shot;
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => A2RCameraScreen(
            title: 'سكانر',
            receiptQuality: true,
            single: true,
            autoOrient: true,
            onShot: (p) async {
              shot = p;
              return const A2RCamState(close: true);
            },
          ),
        ),
      );
      raw = shot;
      _lastScanManual = true;
    } else {
      final got = await scanImages(context, 1,
          mode: source == 2 ? ScannerMode.full : ScannerMode.base,
          camFallback: true,
          profile: ImageQualityProfile.receipts,
          retryFailed: true);
      if (got.isEmpty) return null;
      raw = got.first;
      enhanced = _lastScanEnhanced && !_lastScanManual;
    }
    if (raw == null || !mounted) return null;
    if (!await confirmImageNotDuplicate(
        context, raw, [for (final pg in pages) pg.path],
        where: 'المستند ده', exactOnly: doc!.isCard)) {
      return null;
    }
    final saved = await _persistShot(raw);
    if (enhanced) await Store.setEnhanced(saved, true);
    if (!mounted) {
      await Store.archivePath(saved);
      return null;
    }
    final out = await Navigator.push<String>(
      context,
      MaterialPageRoute(
          builder: (_) => EditorPage(path: saved, prefix: 'scan_', initialTab: 2)),
    );
    if (out == kDelete || out == kRetake) {
      await Store.archivePath(saved);
      return null;
    }
    var path = out ?? saved;
    if (out == null && !enhanced && sel != ScanFilter.original) {
      try {
        path = await renderEditedPage(saved, 'scan_', EditParams(filter: sel));
      } catch (e, st) {
        AppLog.e('scanner.oneFilter', e, st);
        path = saved;
      }
    }
    return path;
  }

  /// زرار + في السكانر: لو في صورة محددة الإضافة بتتحط جواها،
  /// ولو مفيش تحديد تبقى صفحة جديدة زي الأول بالظبط.
  Future<void> _addPageOrIntoSelected() async {
    final target = _selectedPath;
    if (target == null || !pages.any((e) => e.path == target)) {
      if (doc!.isCard) {
        await _captureCard();
      } else {
        await _capture();
      }
      return;
    }
    final added = await _captureOneScanImage();
    if (added == null || !mounted) return;
    final place =
        await Navigator.push<({double cx, double cy, double w, bool expanded})>(
            context,
            MaterialPageRoute(
                builder: (_) =>
                    ReceiptPlaceScreen(page: target, receipt: added)));
    if (!mounted) return;
    if (place == null) {
      await Store.archivePath(added);
      if (mounted) snack(context, 'اتلغى، والصورة اتحفظت في «ملفاتي»');
      return;
    }
    _setBusy(true, 'بنضيف جوه الصورة...');
    try {
      final neu = await addReceiptAtPlacement(target, added,
          cx: place.cx,
          cy: place.cy,
          w: place.w,
          expanded: place.expanded,
          prefix: 'scan_');
      if (!mounted) return;
      final pg = pages.firstWhere((e) => e.path == target);
      pg.path = neu;
      _selectedPath = neu;
      await _persist();
      await Store.archivePath(target); // النسخة اللي قبل الإضافة في «ملفاتي»
      await Store.archivePath(added);
      if (mounted) {
        setState(() {});
        _goto(pages.indexOf(pg));
        snack(
            context,
            place.expanded
                ? 'الصفحة كبرت على جنب واتضافت فيها، والنسخة اللي قبلها في «ملفاتي»'
                : 'اتضافت جوه الصورة، والنسخة اللي قبلها في «ملفاتي»');
      }
    } catch (e, st) {
      AppLog.e('scanner.addInto', e, st);
      await Store.archivePath(added);
      if (mounted) snack(context, 'تعذر الإضافة جوه الصورة: ${errText(e)}');
    } finally {
      _setBusy(false);
    }
  }

  /// مسح جزء من صورة في السكانر: اختيار خانة من شبكة ٣×٥ وتبييضها،
  /// والنسخة اللي قبل المسح بتفضل في «ملفاتي».
  Future<void> _deleteFromScanImage() async {
    if (pages.isEmpty || busy) return;
    final pg = pages[cur.clamp(0, pages.length - 1)];
    final target = pg.path;
    final cell = await Navigator.push<({int col, int row})>(
      context,
      MaterialPageRoute(builder: (_) => SheetCellPickerPage(path: target)),
    );
    if (cell == null || !mounted || !pages.contains(pg)) return;
    final go = await askYesNo(context, 'مسح من الصورة؟',
        'اللي في الخانة دي هيتمسح من الصورة. النسخة اللي قبل المسح هتفضل في «ملفاتي».',
        yes: 'امسح', no: 'إلغاء');
    if (!go || !mounted) return;
    _setBusy(true, 'بنمسح من الصورة...');
    try {
      final neu = await clearSheetCell(target, cell.col, cell.row, prefix: 'scan_');
      pg.path = neu;
      if (_selectedPath == target) _selectedPath = neu;
      await _persist();
      await Store.archivePath(target);
      if (mounted) {
        setState(() {});
        snack(context, 'اتمسح من الصورة، والنسخة اللي قبلها في «ملفاتي»');
      }
    } catch (e, st) {
      AppLog.e('scanner.deleteCell', e, st);
      if (mounted) snack(context, 'تعذر المسح من الصورة: ${errText(e)}');
    } finally {
      _setBusy(false);
    }
  }

  // ---------- الفلتر ----------

  Future<void> _filterSheet() async {
    if (pages.isEmpty || busy) return;
    final pg = pages[cur.clamp(0, pages.length - 1)];
    final e = await Store.editOf(pg.path);
    if (!mounted) return;
    final res = await showModalBottomSheet<(ScanFilter, bool)>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _DocFilterSheet(
        path: pg.path,
        current: e?.filter ?? ScanFilter.original,
        isDefault: (f) => saved == f,
        onStar: (f) async {
          sel = f;
          await _toggleDefault();
        },
        multi: pages.length > 1,
      ),
    );
    if (res == null || !mounted) return;
    final (f, all) = res;
    sel = f;
    if (all) {
      await _applyStyleToAll(null, filter: f);
      return;
    }
    _setBusy(true, 'بنطبّق الفلتر...');
    try {
      final prev = await Store.editOf(pg.path);
      final np = await renderEditedPage(
          pg.path,
          'scan_',
          EditParams(
              quad: prev?.quad,
              turns: prev?.turns ?? 0,
              angle: prev?.angle ?? 0,
              filter: f,
              contrast: prev?.contrast ?? 0,
              brightness: prev?.brightness ?? 0,
              sharp: prev?.sharp ?? 0,
              areas: prev?.areas ?? const [],
              ink: prev?.ink ?? const []));
      pg.path = np;
      await _persist();
    } catch (e, st) {
      AppLog.e('scanner.filter', e, st);
      if (mounted) snack(context, errText(e));
    } finally {
      _setBusy(false);
    }
  }

  // ---------- النص والتوقيع ----------

  Future<void> _ocr() async {
    if (pages.isEmpty) return;
    await showOcrTextSheet(context, pages[cur.clamp(0, pages.length - 1)].path,
        title: 'النص (إنجليزي وأرقام بس، العربي مش مدعوم)');
  }

  Future<void> _sign() async {
    if (pages.isEmpty || busy || doc == null) return;
    final pg = pages[cur.clamp(0, pages.length - 1)];
    final png = await Navigator.push<String>(
        context, MaterialPageRoute(builder: (_) => SignMarkPicker(docId: doc!.id)));
    if (png == null || !mounted) return;
    // نسخة خاصة بالصفحة دي جوه فولدر المستند: مسح التوقيع المحفوظ أو مسح صفحة تانية ميأثرش عليها
    String own = png;
    try {
      final dir = await ScanDocs.folder(doc!.id);
      own = '${dir.path}/mark_${DateTime.now().microsecondsSinceEpoch}.png';
      await File(png).copy(own);
    } catch (e, st) {
      AppLog.e('scan.markCopy', e, st);
      own = png;
    }
    if (!mounted) return;
    final placed = await Navigator.push<ScanMark>(
        context, MaterialPageRoute(builder: (_) => MarkPlaceScreen(page: pg.path, mark: ScanMark(own, .7, .85, .3))));
    if (placed == null && own != png) await Store.del(own);
    if (placed == null || !mounted) return;
    setState(() => pg.marks.add(placed));
    await _persist();
  }

  Future<void> _editMark(ScanPage pg, int mi) async {
    final r = await Navigator.push<ScanMark>(context,
        MaterialPageRoute(builder: (_) => MarkPlaceScreen(page: pg.path, mark: pg.marks[mi], canRemove: true)));
    if (r == null || !mounted) return;
    setState(() {
      if (r.w <= 0) {
        pg.marks.removeAt(mi);
      } else {
        pg.marks[mi] = r;
      }
    });
    await _persist();
  }

  // ---------- التصدير ----------

  Future<void> _rename() async {
    final d = doc;
    if (d == null) return;
    final n = await askScanName(context, d.name);
    if (n == null || !mounted) return;
    setState(() => d.name = n);
    await _persist();
  }

  Future<void> _export() async {
    final d = doc;
    if (d == null || pages.isEmpty || busy) return;
    final opt = await showModalBottomSheet<ScanExportOptions>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _ExportSheet(name: d.name, pages: pages.length, card: d.isCard && pages.length == 2),
    );
    if (opt == null || !mounted) return;
    if (opt.name != d.name) {
      d.name = opt.name;
      await _persist();
    }
    _setBusy(true, opt.pdf ? 'بنعمل الـ PDF...' : 'بنجهّز الصور...');
    List<String> out;
    try {
      if (opt.pdf) {
        final f = await buildScanPdf(d, balanced: opt.balanced, realCardSize: opt.realCard,
            cutLines: opt.cutLines,
            onProgress: (a, b) {
          if (mounted) setState(() => progress = 'بنعمل الـ PDF $a/$b');
        });
        if (!d.pdfs.contains(f.path)) d.pdfs.add(f.path);
        await _persist();
        out = [f.path];
      } else {
        out = await buildScanJpgs(d, balanced: opt.balanced);
      }
    } catch (e, st) {
      AppLog.e('scanner.export', e, st);
      if (mounted) snack(context, errText(e));
      _setBusy(false);
      return;
    }
    _setBusy(false);
    if (!mounted) return;
    final sent = await shareFiles(context, out);
    final s = widget.session;
    if (sent && s != null) {
      await Store.addLog(s, 'scan', '${d.name} · ${pages.length} صفحة · ${opt.pdf ? 'PDF' : 'JPG'}');
    }
  }

  // ---------- الشكل ----------

  Widget _pageView(ScanPage pg) {
    return LayoutBuilder(builder: (c, box) {
      return FutureBuilder<double>(
        future: _aspect.containsKey(pg.path)
            ? Future.value(_aspect[pg.path])
            : imageAspect(pg.path).then((h) {
                final a = h > 0 ? 1 / h : 1.0; // imageAspect = طول/عرض
                _aspect[pg.path] = a;
                return a;
              }),
        builder: (_, snap) {
          final a = snap.data;
          if (a == null) return const Center(child: CircularProgressIndicator());
          var w = box.maxWidth, h = w / a;
          if (h > box.maxHeight) {
            h = box.maxHeight;
            w = h * a;
          }
          return Center(
            child: SizedBox(
              width: w,
              height: h,
              child: Stack(clipBehavior: Clip.none, children: [
                Positioned.fill(
                  child: Material(
                    elevation: 3,
                    child: Image.file(File(pg.path), fit: BoxFit.fill, cacheWidth: 1200, gaplessPlayback: true),
                  ),
                ),
                for (var mi = 0; mi < pg.marks.length; mi++)
                  Positioned(
                    left: pg.marks[mi].cx * w - pg.marks[mi].w * w / 2,
                    top: pg.marks[mi].cy * h - pg.marks[mi].w * w / 4,
                    width: pg.marks[mi].w * w,
                    child: GestureDetector(
                      onTap: () => _editMark(pg, mi),
                      child: Image.file(File(pg.marks[mi].png), fit: BoxFit.contain),
                    ),
                  ),
              ]),
            ),
          );
        },
      );
    });
  }

  Widget _tool(IconData ic, String t, VoidCallback? onTap, {Color? color}) => Expanded(
        child: InkWell(
          onTap: busy ? null : onTap,
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(ic, color: color),
              const SizedBox(height: 2),
              FittedBox(fit: BoxFit.scaleDown, child: Text(t, style: TextStyle(fontSize: 11, color: color))),
            ]),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final d = doc;
    final srcLabel = kScanSources.firstWhere((e) => e.$1 == source, orElse: () => kScanSources.first);
    return PopScope(
      canPop: !_extDirty || _extLeaving,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _extDirty && !_extLeaving) unawaited(_extAskExit());
      },
      child: Scaffold(
      appBar: AppBar(
        title: InkWell(
          onTap: d == null ? null : _rename,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(child: Text(d?.name ?? 'سكانر', overflow: TextOverflow.ellipsis)),
            const SizedBox(width: 4),
            const Icon(Icons.edit_rounded, size: 16),
          ]),
        ),
        actions: [
          ...undoRedoButtons(_undo, busy: busy),
          IconButton(
            tooltip: 'افتح ملف أو صورة',
            icon: const Icon(Icons.folder_open_rounded),
            onPressed: busy ? null : _openFileIntoDoc,
          ),
          IconButton(
            tooltip: 'مستنداتي',
            icon: const Icon(Icons.folder_copy_rounded),
            onPressed: busy
                ? null
                : () async {
                    await _persist();
                    if (!context.mounted) return;
                    await Navigator.push(
                        context, MaterialPageRoute(builder: (_) => ScanDocsScreen(session: widget.session)));
                  },
          ),
        ],
      ),
      body: SafeArea(
        child: d == null
            ? const Center(child: CircularProgressIndicator())
            : Column(children: [
                Expanded(
                  child: pages.isEmpty
                      ? _empty(cs, d)
                      : Stack(children: [
                          PageView.builder(
                            controller: pager,
                            itemCount: pages.length,
                            onPageChanged: (i) => setState(() => cur = i),
                            itemBuilder: (_, i) => Padding(
                              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                              child: GestureDetector(
                                  onTap: () => _edit(i), child: _pageView(pages[i])),
                            ),
                          ),
                          PositionedDirectional(
                            top: 16,
                            start: 22,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                  color: Colors.black.withAlpha(150), borderRadius: BorderRadius.circular(20)),
                              child: Text('${cur + 1} / ${pages.length}',
                                  textDirection: TextDirection.ltr,
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                            ),
                          ),
                          if (d.isCard && pages.length < 2)
                            PositionedDirectional(
                              bottom: 12,
                              start: 0,
                              end: 0,
                              child: Center(
                                child: FilledButton.icon(
                                    onPressed: busy ? null : _captureCard,
                                    icon: const Icon(Icons.flip_rounded),
                                    label: const Text('صوّر ضهر البطاقة')),
                              ),
                            ),
                        ]),
                ),
                if (busy)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: Column(children: [
                      if (progress != null) Text(progress!, style: const TextStyle(fontSize: 12)),
                      const LinearProgressIndicator(),
                    ]),
                  ),
                if (_selectedPath != null && pages.any((e) => e.path == _selectedPath))
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                    child: Card(
                      color: cs.primaryContainer,
                      child: ListTile(
                        dense: true,
                        leading: const Icon(Icons.check_circle_rounded),
                        title: Text(
                            'محدد صورة ${pages.indexWhere((e) => e.path == _selectedPath) + 1}: زرار + هيضيف جواها في مكان فاضي وتتحكم في مكانه وحجمه، ولو مفيش مكان الصفحة هتكبر على جنب'),
                        trailing: TextButton(
                          onPressed: () => setState(() => _selectedPath = null),
                          child: const Text('إلغاء التحديد'),
                        ),
                      ),
                    ),
                  ),
                _extBar(),
                if (pages.isNotEmpty) _strip(cs, d),
                if (pages.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 2, 4, 0),
                    child: Row(children: [
                      _tool(Icons.crop_rounded, 'قص', () => _edit(cur, tab: 0)),
                      _tool(Icons.rotate_right_rounded, 'تدوير', () => _rotate(cur)),
                      _tool(Icons.auto_awesome_rounded, 'فلتر', _filterSheet),
                      _tool(Icons.camera_alt_rounded, 'إعادة تصوير', () async {
                        final pg = pages[cur];
                        final ok = await askYesNo(context, 'إعادة تصوير؟',
                            'الصفحة ${cur + 1} القديمة هتتنقل للأرشيف (مش هتتمسح) وتتصوّر مكانها.',
                            yes: 'صوّر', no: 'لا');
                        if (!ok || !mounted) return;
                        final at = pages.indexOf(pg);
                        pages.remove(pg);
                        await Store.archivePath(pg.path);
                        await _persist();
                        if (mounted) setState(() {});
                        await _capture(replaceAt: at);
                      }),
                      _tool(Icons.text_snippet_rounded, 'النص', _ocr),
                      _tool(Icons.draw_rounded, 'توقيع', _sign),
                      _tool(
                          _selectedPath == pages[cur].path
                              ? Icons.check_circle_rounded
                              : Icons.radio_button_unchecked_rounded,
                          'تحديد',
                          () => _toggleSelectPage(pages[cur])),
                      _tool(Icons.grid_off_rounded, 'مسح من الصورة', _deleteFromScanImage),
                      _tool(Icons.delete_outline_rounded, 'حذف', () => _removePage(pages[cur]), color: cs.error),
                    ]),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                  child: Row(children: [
                    OutlinedButton.icon(
                      onPressed: busy ? null : _pickSource,
                      icon: Icon(srcLabel.$3, size: 18),
                      label: Text(srcLabel.$2),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SizedBox(
                        height: 48,
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(backgroundColor: kAccent, foregroundColor: Colors.black),
                          onPressed: busy || pages.isEmpty ? null : _export,
                          icon: const Icon(Icons.ios_share_rounded),
                          label: const Text('تصدير', style: TextStyle(fontWeight: FontWeight.bold)),
                        ),
                      ),
                    ),
                  ]),
                ),
              ]),
      ),
      ),
    );
  }

  Widget _empty(ColorScheme cs, ScanDoc d) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(d.isCard ? Icons.badge_rounded : Icons.document_scanner_rounded, size: 72, color: kAccent),
            const SizedBox(height: 12),
            Text(d.isCard ? 'صوّر وش البطاقة وبعدين الضهر' : 'مستند جديد: صوّر صفحة أو أكتر (لحد $kScanMaxPages)',
                textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
            const SizedBox(height: 18),
            SizedBox(
              width: 240,
              height: 50,
              child: FilledButton.icon(
                  onPressed: busy ? null : (d.isCard ? _captureCard : () => _capture()),
                  icon: const Icon(Icons.photo_camera_rounded),
                  label: const Text('صوّر')),
            ),
            if (!d.isCard) ...[
              const SizedBox(height: 10),
              SizedBox(
                width: 240,
                child: OutlinedButton.icon(
                    onPressed: busy ? null : _captureCard,
                    icon: const Icon(Icons.badge_rounded),
                    label: const Text('بطاقة (وش وضهر)')),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: 240,
                child: OutlinedButton.icon(
                    onPressed: busy ? null : _openFileIntoDoc,
                    icon: const Icon(Icons.folder_open_rounded),
                    label: const Text('افتح ملف أو صورة')),
              ),
            ],
          ]),
        ),
      );

  Widget _strip(ColorScheme cs, ScanDoc d) => SizedBox(
        height: 84,
        child: Row(children: [
          Expanded(
            child: ReorderableListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              buildDefaultDragHandles: false,
              itemCount: pages.length,
              onReorderItem: busy ? (a, b) {} : _reorder,
              itemBuilder: (_, i) => ReorderableDelayedDragStartListener(
                key: ValueKey('${pages[i].path}#$i'),
                index: i,
                child: GestureDetector(
                  onTap: () => _goto(i),
                  onLongPress: busy ? null : () => _toggleSelectPage(pages[i]),
                  child: Container(
                    width: 56,
                    margin: const EdgeInsets.symmetric(horizontal: 3, vertical: 6),
                    decoration: BoxDecoration(
                      border: Border.all(color: i == cur ? kAccent : cs.outlineVariant, width: i == cur ? 2.5 : 1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: Stack(fit: StackFit.expand, children: [
                        Image.file(File(pages[i].path), fit: BoxFit.contain, cacheWidth: 160, gaplessPlayback: true),
                        PositionedDirectional(
                          bottom: 0,
                          end: 0,
                          child: Container(
                            color: Colors.black54,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Text('${i + 1}', style: const TextStyle(color: Colors.white, fontSize: 11)),
                          ),
                        ),
                        if (_selectedPath == pages[i].path)
                          const PositionedDirectional(
                            top: 0,
                            start: 0,
                            child: Icon(Icons.check_circle_rounded, color: Colors.green, size: 20),
                          ),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (!(d.isCard && pages.length >= 2))
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: InkWell(
                onTap: busy ? null : _addPageOrIntoSelected,
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  width: 56,
                  height: 72,
                  decoration: BoxDecoration(
                      border: Border.all(color: kAccent, width: 1.5), borderRadius: BorderRadius.circular(8)),
                  child: Icon(Icons.add_rounded, color: kAccent, size: 30),
                ),
              ),
            ),
        ]),
      );
}

enum _EditEnd { done, retake, stop }

/// B1: نتيجة المحرر ممكن تكون مسار، أو «__nav__|next|مسار»، أو «__all__|ستايل|مسار».
/// بنفصل المسار الحقيقي عن الأمر عشان الأمر ميتحفظش أبداً كمسار صفحة.
({String path, String? dir, EditParams? allStyle}) parseEditorResult(String out) {
  if (out.startsWith('$kAllPrefix|')) {
    final parts = out.split('|');
    return (path: parts.sublist(2).join('|'), dir: null, allStyle: EditParams.decode(parts[1]));
  }
  if (out.startsWith('$kNavPrefix|')) {
    final parts = out.split('|');
    return (path: parts.sublist(2).join('|'), dir: parts[1], allStyle: null);
  }
  return (path: out, dir: null, allStyle: null);
}

// ---------------------------------------------------------------------
//  شيت الفلاتر (معاينة حيّة)
// ---------------------------------------------------------------------
class _DocFilterSheet extends StatefulWidget {
  final String path;
  final ScanFilter current;
  final bool Function(ScanFilter) isDefault;
  final Future<void> Function(ScanFilter) onStar;
  final bool multi;
  const _DocFilterSheet(
      {required this.path, required this.current, required this.isDefault, required this.onStar, required this.multi});
  @override
  State<_DocFilterSheet> createState() => _DocFilterSheetState();
}

class _DocFilterSheetState extends State<_DocFilterSheet> {
  late ScanFilter f = widget.current;
  ui.Image? base; // معاينة مصغّرة من أصل الصفحة (قبل أي فلتر)
  final Map<ScanFilter, ui.Image> clean = {};
  bool loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    base?.dispose();
    for (final i in clean.values) {
      i.dispose();
    }
    super.dispose();
  }

  /// المعاينة من الصفحة الحالية لو مفيش فلتر مرسوم عليها؛ لو فيه، من نسخة الأصل (قبل القص).
  Future<void> _load() async {
    try {
      final e = await Store.editOf(widget.path);
      final bf = File(Store.baseOf(widget.path));
      final useBase = e != null && e.filter != ScanFilter.original && await bf.exists();
      final bytes = await File(useBase ? bf.path : widget.path).readAsBytes();
      final img = await decodeImage(bytes, maxWidth: 700);
      if (!mounted) {
        img.dispose();
        return;
      }
      setState(() {
        base = img;
        loading = false;
      });
      await _prep(f);
    } catch (e, st) {
      AppLog.e('scanner.filterPreview', e, st);
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _prep(ScanFilter x) async {
    final b = base;
    if (b == null || !isCleanFilter(x) || clean.containsKey(x)) return;
    setState(() => loading = true);
    try {
      final r = await cleanUiImage(b,
          thermal: usesThermalClean(x), plain: x == ScanFilter.clean, photocopy: x == ScanFilter.receiptBw);
      if (mounted) {
        clean[x] = r;
      } else {
        r.dispose();
      }
    } catch (e, st) {
      AppLog.e('scanner.filterClean', e, st);
    }
    if (mounted) setState(() => loading = false);
  }

  Widget _preview() {
    final b = base;
    if (b == null) return const SizedBox(height: 280, child: Center(child: CircularProgressIndicator()));
    final img = isCleanFilter(f) ? clean[f] : b;
    Widget w = img == null
        ? const Center(child: CircularProgressIndicator())
        : RawImage(image: img, fit: BoxFit.contain);
    if (img != null && !isCleanFilter(f) && f != ScanFilter.original) {
      w = ColorFiltered(colorFilter: ColorFilter.matrix(editMatrix(f, 0, 0)), child: w);
    }
    return SizedBox(height: 300, child: w);
  }

  @override
  Widget build(BuildContext context) {
    final star = widget.isDefault(f);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _preview(),
          if (loading) const LinearProgressIndicator(minHeight: 2),
          const SizedBox(height: 8),
          SizedBox(
            height: 44,
            child: ListView(scrollDirection: Axis.horizontal, children: [
              for (final x in kDocFilterOrder)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 6),
                  child: ChoiceChip(
                    label: Text(kFilterLabels[x] ?? x.name),
                    selected: x == f,
                    onSelected: (_) {
                      setState(() => f = x);
                      _prep(x);
                    },
                  ),
                ),
            ]),
          ),
          const SizedBox(height: 8),
          Row(children: [
            IconButton(
              tooltip: 'الفلتر الافتراضي للسكانر (الصفحات الجديدة)',
              icon: Icon(star ? Icons.star_rounded : Icons.star_border_rounded, color: kAccent),
              onPressed: () async {
                await widget.onStar(f);
                if (mounted) setState(() {});
              },
            ),
            const Expanded(
                child: Text('⭐ = افتراضي للسكانر بس', style: TextStyle(fontSize: 11), overflow: TextOverflow.ellipsis)),
            if (widget.multi)
              TextButton(onPressed: () => Navigator.pop(context, (f, true)), child: const Text('على الكل')),
            const SizedBox(width: 4),
            FilledButton(onPressed: () => Navigator.pop(context, (f, false)), child: const Text('طبّق')),
          ]),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------
//  شيت التصدير
// ---------------------------------------------------------------------
class ScanExportOptions {
  final String name;
  final bool pdf, balanced, realCard, cutLines;
  const ScanExportOptions(this.name,
      {this.pdf = true, this.balanced = true, this.realCard = true, this.cutLines = false});
}

class _ExportSheet extends StatefulWidget {
  final String name;
  final int pages;
  final bool card;
  const _ExportSheet({required this.name, required this.pages, required this.card});
  @override
  State<_ExportSheet> createState() => _ExportSheetState();
}

class _ExportSheetState extends State<_ExportSheet> {
  late final name = TextEditingController(text: widget.name);
  bool pdf = true, balanced = true, realCard = true, cutLines = false;

  @override
  void initState() {
    super.initState();
    cardCutLinesSetting().then((v) {
      if (mounted) setState(() => cutLines = v);
    });
  }

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  Widget _seg<T>(String title, T v, List<(T, String)> opts, ValueChanged<T> on) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Row(children: [
          SizedBox(width: 64, child: Text(title, style: const TextStyle(fontWeight: FontWeight.bold))),
          Expanded(
            child: SegmentedButton<T>(
              showSelectedIcon: false,
              segments: [for (final (k, t) in opts) ButtonSegment(value: k, label: Text(t))],
              selected: {v},
              onSelectionChanged: (s) => setState(() => on(s.first)),
            ),
          ),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('تصدير ${widget.pages} صفحة', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم الملف', isDense: true)),
            _seg<bool>('النوع', pdf, const [(true, 'PDF'), (false, 'صور JPG')], (v) => pdf = v),
            _seg<bool>('الحجم', balanced, const [(true, 'متوازن'), (false, 'الأصل')], (v) => balanced = v),
            if (widget.card && pdf)
              _seg<bool>('البطاقة', realCard, const [(true, 'مقاسها الحقيقي'), (false, 'ملء الصفحة')],
                  (v) => realCard = v),
            if (widget.card && pdf && realCard)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('خطوط القص', style: TextStyle(fontWeight: FontWeight.bold)),
                subtitle: const Text('خط متقطع حوالين الوش والضهر على المقاس الحقيقي بالظبط علشان القص'),
                value: cutLines,
                onChanged: (v) {
                  setState(() => cutLines = v);
                  setCardCutLinesSetting(v);
                },
              ),
            const SizedBox(height: 6),
            Text(
                balanced
                    ? 'متوازن: نفس وضوح الصور بحجم أقل (زي PDF الإيصالات)'
                    : 'الأصل: الصور بحجمها الكامل (ملف أكبر)',
                style: const TextStyle(fontSize: 12)),
            if (pdf)
              Text(widget.card ? 'صفحة A4 فيها الوش والضهر' : 'صفحات A4، كل صفحة طولي أو عرضي حسب الصورة',
                  style: const TextStyle(fontSize: 12)),
            const SizedBox(height: 14),
            SizedBox(
              height: 50,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: kAccent, foregroundColor: Colors.black),
                onPressed: () => Navigator.pop(
                    context,
                    ScanExportOptions(scanSafeName(name.text),
                        pdf: pdf, balanced: balanced, realCard: realCard, cutLines: cutLines)),
                icon: const Icon(Icons.ios_share_rounded),
                label: const Text('مشاركة', style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------
//  بناء الـ PDF / JPG
// ---------------------------------------------------------------------
const kIdCardLongMm = 85.6, kIdCardShortMm = 53.98;
double _mm(double v) => v * 72 / 25.4;

/// «خطوط القص» في PDF البطاقة (مقاسها الحقيقي): اختيار محفوظ، الافتراضي مقفول.
Future<bool> cardCutLinesSetting() async {
  try {
    return (await SharedPreferences.getInstance()).getBool('cardCutLines') ?? false;
  } catch (_) {
    return false;
  }
}

Future<void> setCardCutLinesSetting(bool v) async {
  try {
    await (await SharedPreferences.getInstance()).setBool('cardCutLines', v);
  } catch (_) {}
}

/// خط قص متقطع على حدود الوش بالظبط (فوق الصورة، رفيع) — القص عليه بيطلع المقاس الحقيقي.
pw.Widget _pdfCutFrame(pw.Widget child, double w, double h) => pw.SizedBox(
      width: w,
      height: h,
      child: pw.Stack(children: [
        pw.Positioned.fill(child: child),
        pw.Positioned.fill(
          child: pw.Container(
            decoration: pw.BoxDecoration(
              border: pw.Border.all(color: PdfColors.grey700, width: 0.6, style: pw.BorderStyle.dashed),
            ),
          ),
        ),
      ]),
    );

/// مقاس صورة داخل صفحة PDF: [contain] جوه المساحة المتاحة.
({double w, double h}) scanFit(double iw, double ih, double bw, double bh) {
  final k = math.min(bw / iw, bh / ih);
  return (w: iw * k, h: ih * k);
}

/// مقاس وش البطاقة الحقيقي (ID-1): الضلع الطويل 85.6 مم.
({double w, double h}) idCardSize(double iw, double ih) {
  final long = _mm(kIdCardLongMm);
  return iw >= ih ? (w: long, h: long * ih / iw) : (w: long * iw / ih, h: long);
}

pw.Widget _pdfMarked(pw.ImageProvider img, double w, double h, List<(pw.ImageProvider, ScanMark)> marks) =>
    pw.SizedBox(
      width: w,
      height: h,
      child: pw.Stack(children: [
        pw.Positioned.fill(child: pw.Image(img, fit: pw.BoxFit.fill)),
        for (final (mi, m) in marks)
          pw.Positioned(
            left: m.cx * w - m.w * w / 2,
            top: m.cy * h - m.w * w / 4,
            child: pw.SizedBox(width: m.w * w, child: pw.Image(mi, fit: pw.BoxFit.contain)),
          ),
      ]),
    );

/// PDF المستند: كل صفحة A4 (طولي أو عرضي حسب الصورة). «متوازن» = pdfPageJpeg (نفس الإيصالات).
/// بطاقة (صفحتين): صفحة A4 واحدة فيها الوش والضهر بنفس المقاس (حقيقي 85.6 مم أو ملء الصفحة).
/// العلامات (توقيع/ختم) بتترسم طبقة فوق الصورة في الـ PDF بس. الملف بيتحفظ في مجلد المستند.
Future<File> buildScanPdf(ScanDoc d,
    {bool balanced = true,
    bool realCardSize = true,
    bool? cutLines,
    void Function(int, int)? onProgress}) async {
  final doc = pw.Document(title: d.name);
  Future<Uint8List> pageBytes(String p) async {
    final b = await File(p).readAsBytes();
    return balanced ? await pdfPageJpeg(b) : b;
  }

  Future<List<(pw.ImageProvider, ScanMark)>> marksOf(ScanPage pg) async => [
        for (final m in pg.marks)
          if (File(m.png).existsSync()) (pw.MemoryImage(await File(m.png).readAsBytes()), m)
      ];

  const margin = 18.0;
  final total = d.pages.length;
  if (d.isCard && total == 2) {
    final faces = <(pw.ImageProvider, double, double, List<(pw.ImageProvider, ScanMark)>)>[];
    for (final pg in d.pages) {
      final b = await pageBytes(pg.path);
      final sz = await imageSize(b);
      faces.add((pw.MemoryImage(b), sz.w.toDouble(), sz.h.toDouble(), await marksOf(pg)));
      onProgress?.call(faces.length, total);
    }
    const fmt = PdfPageFormat.a4;
    final gap = _mm(12);
    final availW = fmt.width - 2 * _mm(15), availH = (fmt.height - 2 * _mm(15) - gap) / 2;
    // الاتنين بنفس المقاس: الضلع الطويل لكل وش متساوي
    final sizes = [
      for (final f in faces)
        realCardSize ? idCardSize(f.$2, f.$3) : scanFit(f.$2, f.$3, availW, availH),
    ];
    if (!realCardSize) {
      final long = math.min(math.max(sizes[0].w, sizes[0].h), math.max(sizes[1].w, sizes[1].h));
      for (var i = 0; i < 2; i++) {
        final f = faces[i];
        sizes[i] = f.$2 >= f.$3 ? (w: long, h: long * f.$3 / f.$2) : (w: long * f.$2 / f.$3, h: long);
      }
    }
    final cut = realCardSize && (cutLines ?? await cardCutLinesSetting());
    pw.Widget face(int i) {
      final m = _pdfMarked(faces[i].$1, sizes[i].w, sizes[i].h, faces[i].$4);
      return cut ? _pdfCutFrame(m, sizes[i].w, sizes[i].h) : m;
    }

    doc.addPage(pw.Page(
      pageFormat: fmt,
      margin: pw.EdgeInsets.all(_mm(15)),
      build: (_) => pw.Column(
        mainAxisAlignment: realCardSize ? pw.MainAxisAlignment.start : pw.MainAxisAlignment.spaceEvenly,
        children: [
          if (realCardSize) pw.SizedBox(height: _mm(20)),
          pw.Center(child: face(0)),
          pw.SizedBox(height: gap),
          pw.Center(child: face(1)),
        ],
      ),
    ));
  } else {
    var n = 0;
    for (final pg in d.pages) {
      final b = await pageBytes(pg.path);
      final sz = await imageSize(b);
      final land = sz.w > sz.h;
      final fmt = land ? PdfPageFormat.a4.landscape : PdfPageFormat.a4;
      final fit = scanFit(sz.w.toDouble(), sz.h.toDouble(), fmt.width - 2 * margin, fmt.height - 2 * margin);
      final img = pw.MemoryImage(b);
      final ms = await marksOf(pg);
      doc.addPage(pw.Page(
        pageFormat: fmt,
        margin: const pw.EdgeInsets.all(margin),
        build: (_) => pw.Center(child: _pdfMarked(img, fit.w, fit.h, ms)),
      ));
      onProgress?.call(++n, total);
    }
  }
  final dir = await ScanDocs.folder(d.id);
  final f = File('${dir.path}/${scanSafeName(d.name)}.pdf');
  await f.writeAsBytes(await doc.save(), flush: true);
  return f;
}

/// JPG للمشاركة (ملفات مؤقتة باسم المستند، مش في «ملفاتي»).
/// بطاقة: صورة واحدة فيها الوش فوق والضهر تحت بنفس العرض. صفحة عليها توقيع: نسخة مؤقتة بالتوقيع.
/// الصفحات من غير علامات وفي «الأصل»: الملف نفسه من غير أي إعادة ضغط.
Future<List<String>> buildScanJpgs(ScanDoc d, {bool balanced = true}) async {
  final tmp = Directory('${(await getTemporaryDirectory()).path}/scan_share_${DateTime.now().millisecondsSinceEpoch}');
  await tmp.create(recursive: true);
  final name = scanSafeName(d.name);
  if (d.isCard && d.pages.length == 2) {
    final out = File('${tmp.path}/$name.jpg');
    await out.writeAsBytes(await composeCardJpeg(d.pages, balanced: balanced), flush: true);
    return [out.path];
  }
  final res = <String>[];
  for (var i = 0; i < d.pages.length; i++) {
    final pg = d.pages[i];
    var b = pg.marks.isEmpty ? await File(pg.path).readAsBytes() : await _withMarks(pg);
    if (balanced) b = await pdfPageJpeg(b);
    final out = File('${tmp.path}/$name${d.pages.length > 1 ? '_${i + 1}' : ''}.jpg');
    await out.writeAsBytes(b, flush: true);
    res.add(out.path);
  }
  return res;
}

/// نسخة من الصفحة عليها التوقيع/الختم (للمشاركة كـ JPG بس). جودة JPEG بتاعة السكانر (الأصل).
Future<Uint8List> _withMarks(ScanPage pg) async {
  final img = await decodeImage(await File(pg.path).readAsBytes());
  try {
    final w = img.width.toDouble(), h = img.height.toDouble();
    final rec = ui.PictureRecorder();
    final c = ui.Canvas(rec);
    c.drawImage(img, ui.Offset.zero, ui.Paint());
    for (final m in pg.marks) {
      if (!File(m.png).existsSync()) continue;
      final mi = await decodeImage(await File(m.png).readAsBytes());
      final mw = m.w * w, mh = mw * mi.height / mi.width;
      c.drawImageRect(mi, ui.Rect.fromLTWH(0, 0, mi.width.toDouble(), mi.height.toDouble()),
          ui.Rect.fromLTWH(m.cx * w - mw / 2, m.cy * h - mw / 4, mw, mh), ui.Paint()..filterQuality = ui.FilterQuality.high);
      mi.dispose();
    }
    final out = await rec.endRecording().toImage(img.width, img.height);
    final bd = await out.toByteData(format: ui.ImageByteFormat.png);
    out.dispose();
    if (bd == null) throw Exception('تعذر رسم التوقيع');
    return await FlutterImageCompress.compressWithList(bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes),
        minWidth: img.width,
        minHeight: img.height,
        quality: await Store.jpegQuality(profile: ImageQualityProfile.receipts),
        format: CompressFormat.jpeg);
  } finally {
    img.dispose();
  }
}

/// وش وضهر البطاقة في صورة واحدة: الاتنين بنفس العرض (الأصغر فيهم، من غير تكبير)، على خلفية بيضا.
/// بيتعمل للمشاركة بس (مؤقت)، والصفحات الأصلية زي ما هي.
Future<Uint8List> composeCardJpeg(List<ScanPage> faces, {bool balanced = true}) async {
  final imgs = <ui.Image>[];
  try {
    for (final f in faces) {
      imgs.add(await decodeImage(f.marks.isEmpty ? await File(f.path).readAsBytes() : await _withMarks(f)));
    }
    final inner = imgs.map((e) => e.width).reduce(math.min).toDouble();
    final m = (inner * 0.04).roundToDouble(), gap = (inner * 0.04).roundToDouble();
    final hs = [for (final i in imgs) (i.height * inner / i.width).roundToDouble()];
    final w = inner + 2 * m, h = hs.fold<double>(0, (a, b) => a + b) + 2 * m + gap;
    final rec = ui.PictureRecorder();
    final c = ui.Canvas(rec);
    c.drawRect(ui.Rect.fromLTWH(0, 0, w, h), ui.Paint()..color = const ui.Color(0xFFFFFFFF));
    var y = m;
    for (var i = 0; i < imgs.length; i++) {
      final im = imgs[i];
      c.drawImageRect(im, ui.Rect.fromLTWH(0, 0, im.width.toDouble(), im.height.toDouble()),
          ui.Rect.fromLTWH(m, y, inner, hs[i]), ui.Paint()..filterQuality = ui.FilterQuality.high);
      y += hs[i] + gap;
    }
    final out = await rec.endRecording().toImage(w.toInt(), h.toInt());
    // صورة واحدة بالعرض الأصغر (من غير تكبير)، وبعدين JPEG مرة واحدة
    final bd = await out.toByteData(format: ui.ImageByteFormat.png);
    out.dispose();
    if (bd == null) throw Exception('تعذر دمج الوش والضهر');
    final q = balanced ? kPdfJpegQuality : await Store.jpegQuality(profile: ImageQualityProfile.receipts);
    return await FlutterImageCompress.compressWithList(bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes),
        minWidth: w.toInt(), minHeight: h.toInt(), quality: q, format: CompressFormat.jpeg);
  } finally {
    for (final i in imgs) {
      i.dispose();
    }
  }
}

// ---------------------------------------------------------------------
//  توقيع / ختم
// ---------------------------------------------------------------------
/// اختيار توقيع: ترسمه بصباعك، أو ختم/توقيع من صورة (الأبيض بيبقى شفاف). التوقيعات المحفوظة بتترجع تاني.
class SignMarkPicker extends StatefulWidget {
  final String docId;
  const SignMarkPicker({super.key, required this.docId});
  @override
  State<SignMarkPicker> createState() => _SignMarkPickerState();
}

class _SignMarkPickerState extends State<SignMarkPicker> {
  List<String> savedMarks = [];
  final strokes = <List<Offset>>[];
  Size pad = Size.zero;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<Directory> _marksDir() async {
    final d = Directory('${(await Store.dir()).path}/scandocs/_marks');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  Future<void> _load() async {
    try {
      final d = await _marksDir();
      final l = [
        await for (final e in d.list())
          if (e is File && e.path.endsWith('.png')) e.path
      ]..sort((a, b) => b.compareTo(a));
      if (mounted) setState(() => savedMarks = l);
    } catch (e, st) {
      AppLog.e('sign.load', e, st);
    }
  }

  Future<String> _save(Uint8List png) async {
    final d = await _marksDir();
    final f = File('${d.path}/m_${DateTime.now().microsecondsSinceEpoch}.png');
    await f.writeAsBytes(png, flush: true);
    return f.path;
  }

  Future<void> _fromDrawing() async {
    if (strokes.isEmpty || pad.isEmpty) return;
    setState(() => busy = true);
    try {
      const k = 3.0;
      final rec = ui.PictureRecorder();
      final c = ui.Canvas(rec);
      final p = ui.Paint()
        ..color = const ui.Color(0xFF0A2A8A)
        ..strokeWidth = 3.2 * k
        ..strokeCap = ui.StrokeCap.round
        ..strokeJoin = ui.StrokeJoin.round
        ..style = ui.PaintingStyle.stroke;
      var minX = double.infinity, minY = double.infinity, maxX = 0.0, maxY = 0.0;
      for (final s in strokes) {
        for (final o in s) {
          minX = math.min(minX, o.dx);
          minY = math.min(minY, o.dy);
          maxX = math.max(maxX, o.dx);
          maxY = math.max(maxY, o.dy);
        }
      }
      const pd = 8.0;
      final ox = minX - pd, oy = minY - pd;
      final w = ((maxX - minX + 2 * pd) * k).ceil(), h = ((maxY - minY + 2 * pd) * k).ceil();
      for (final s in strokes) {
        final path = ui.Path();
        for (var i = 0; i < s.length; i++) {
          final o = Offset((s[i].dx - ox) * k, (s[i].dy - oy) * k);
          i == 0 ? path.moveTo(o.dx, o.dy) : path.lineTo(o.dx, o.dy);
        }
        if (s.length == 1) path.lineTo((s[0].dx - ox) * k + .1, (s[0].dy - oy) * k);
        c.drawPath(path, p);
      }
      final img = await rec.endRecording().toImage(math.max(w, 8), math.max(h, 8));
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      if (bd == null) throw Exception('تعذر حفظ التوقيع');
      final path = await _save(bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes));
      if (mounted) Navigator.pop(context, path);
    } catch (e, st) {
      AppLog.e('sign.draw', e, st);
      if (mounted) snack(context, errText(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  /// ختم من صورة: بنصغّرها لـ 900 بكسل ونخلّي الأبيض شفاف.
  Future<void> _fromPhoto() async {
    XFile? x;
    try {
      x = await ImagePicker().pickImage(source: ImageSource.gallery);
    } catch (e, st) {
      AppLog.e('sign.pick', e, st);
    }
    if (x == null || !mounted) return;
    setState(() => busy = true);
    try {
      final img = await decodeImage(await File(x.path).readAsBytes(), maxWidth: 900);
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      final w = img.width, h = img.height;
      img.dispose();
      if (bd == null) throw Exception('تعذر قراءة الصورة');
      final px = bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
      stampWhiteToAlpha(px);
      final comp = Completer<ui.Image>();
      ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, comp.complete);
      final o = await comp.future;
      final png = await o.toByteData(format: ui.ImageByteFormat.png);
      o.dispose();
      if (png == null) throw Exception('تعذر حفظ الختم');
      final path = await _save(png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes));
      if (mounted) Navigator.pop(context, path);
    } catch (e, st) {
      AppLog.e('sign.photo', e, st);
      if (mounted) snack(context, errText(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('توقيع أو ختم')),
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.all(12), children: [
          const Text('ارسم توقيعك هنا:', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          LayoutBuilder(builder: (_, b) {
            pad = Size(b.maxWidth, 200);
            return Container(
              height: 200,
              decoration: BoxDecoration(
                  color: Colors.white, border: Border.all(color: cs.outline), borderRadius: BorderRadius.circular(12)),
              child: GestureDetector(
                onPanStart: (d) => setState(() => strokes.add([d.localPosition])),
                onPanUpdate: (d) => setState(() => strokes.last.add(d.localPosition)),
                child: CustomPaint(painter: _StrokePainter(strokes), size: Size.infinite),
              ),
            );
          }),
          Row(children: [
            TextButton(onPressed: busy ? null : () => setState(strokes.clear), child: const Text('امسح')),
            const Spacer(),
            FilledButton(
                onPressed: busy || strokes.isEmpty ? null : _fromDrawing, child: const Text('استخدم التوقيع')),
          ]),
          const Divider(height: 24),
          OutlinedButton.icon(
              onPressed: busy ? null : _fromPhoto,
              icon: const Icon(Icons.approval_rounded),
              label: const Text('ختم أو توقيع من صورة')),
          if (savedMarks.isNotEmpty) ...[
            const SizedBox(height: 16),
            const Text('محفوظين قبل كده:', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final m in savedMarks)
                InkWell(
                  onTap: () => Navigator.pop(context, m),
                  onLongPress: () async {
                    final ok = await askYesNo(context, 'مسح التوقيع المحفوظ؟', 'هيتشال من القايمة دي بس.',
                        yes: 'امسح', no: 'لا');
                    if (!ok) return;
                    // الصفحات اللي عليها التوقيع ده بتفضل زي ما هي (لها نسخة في مجلد المستند)
                    try {
                      await File(m).delete();
                    } catch (_) {}
                    await _load();
                  },
                  child: Container(
                    width: 110,
                    height: 60,
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                        color: Colors.white, border: Border.all(color: cs.outlineVariant), borderRadius: BorderRadius.circular(8)),
                    child: Image.file(File(m), fit: BoxFit.contain),
                  ),
                ),
            ]),
          ],
          const SizedBox(height: 10),
          Text('التوقيع بيترسم فوق الصفحة وقت التصدير بس، وصورة الصفحة نفسها مبتتغيرش.',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ]),
      ),
    );
  }
}

/// الأبيض/الفاتح جداً بيبقى شفاف، والباقي بيتدرّج (عشان حواف الختم تبقى ناعمة).
void stampWhiteToAlpha(Uint8List px) {
  for (var i = 0; i + 3 < px.length; i += 4) {
    final l = (px[i] * 299 + px[i + 1] * 587 + px[i + 2] * 114) ~/ 1000;
    if (l >= 225) {
      px[i + 3] = 0;
    } else if (l > 170) {
      px[i + 3] = (px[i + 3] * (225 - l) ~/ 55);
    }
  }
}

class _StrokePainter extends CustomPainter {
  final List<List<Offset>> s;
  _StrokePainter(this.s);
  @override
  void paint(Canvas c, Size size) {
    final p = Paint()
      ..color = const Color(0xFF0A2A8A)
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    for (final st in s) {
      final path = Path();
      for (var i = 0; i < st.length; i++) {
        i == 0 ? path.moveTo(st[i].dx, st[i].dy) : path.lineTo(st[i].dx, st[i].dy);
      }
      c.drawPath(path, p);
    }
  }

  @override
  bool shouldRepaint(_StrokePainter o) => true;
}

/// مكان التوقيع على الصفحة: اسحبه بصباع، وكبّره/صغّره بصباعين أو بالشريط.
class MarkPlaceScreen extends StatefulWidget {
  final String page;
  final ScanMark mark;
  final bool canRemove;
  const MarkPlaceScreen({super.key, required this.page, required this.mark, this.canRemove = false});
  @override
  State<MarkPlaceScreen> createState() => _MarkPlaceScreenState();
}

class _MarkPlaceScreenState extends State<MarkPlaceScreen> {
  late ScanMark m = widget.mark;
  double? aspect; // عرض/طول الصفحة
  double _w0 = .3;

  @override
  void initState() {
    super.initState();
    imageAspect(widget.page).then((h) {
      if (mounted) setState(() => aspect = h > 0 ? 1 / h : 1);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('مكان التوقيع'), actions: [
        if (widget.canRemove)
          IconButton(
              tooltip: 'شيل التوقيع',
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: () => Navigator.pop(context, m.copy(w: 0))),
        IconButton(
            tooltip: 'تم', icon: const Icon(Icons.check_rounded), onPressed: () => Navigator.pop(context, m)),
      ]),
      body: SafeArea(
        child: aspect == null
            ? const Center(child: CircularProgressIndicator())
            : Column(children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: LayoutBuilder(builder: (_, box) {
                      var w = box.maxWidth, h = w / aspect!;
                      if (h > box.maxHeight) {
                        h = box.maxHeight;
                        w = h * aspect!;
                      }
                      return Center(
                        child: SizedBox(
                          width: w,
                          height: h,
                          child: GestureDetector(
                            onScaleStart: (_) => _w0 = m.w,
                            onScaleUpdate: (d) => setState(() {
                              m = m.copy(
                                cx: (m.cx + d.focalPointDelta.dx / w).clamp(0.0, 1.0).toDouble(),
                                cy: (m.cy + d.focalPointDelta.dy / h).clamp(0.0, 1.0).toDouble(),
                                w: d.pointerCount > 1 ? (_w0 * d.scale).clamp(.05, 1.0).toDouble() : m.w,
                              );
                            }),
                            child: Stack(children: [
                              Positioned.fill(child: Image.file(File(widget.page), fit: BoxFit.fill, cacheWidth: 1200)),
                              Positioned(
                                left: m.cx * w - m.w * w / 2,
                                top: m.cy * h - m.w * w / 4,
                                width: m.w * w,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(border: Border.all(color: kAccent, width: 1.5)),
                                  child: Image.file(File(m.png), fit: BoxFit.contain),
                                ),
                              ),
                            ]),
                          ),
                        ),
                      );
                    }),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(children: [
                    const Text('الحجم'),
                    Expanded(
                      child: Slider(
                          value: m.w.clamp(.05, 1.0).toDouble(),
                          min: .05,
                          max: 1,
                          onChanged: (v) => setState(() => m = m.copy(w: v))),
                    ),
                  ]),
                ),
              ]),
      ),
    );
  }
}
