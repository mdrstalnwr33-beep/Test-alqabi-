import 'dart:typed_data';
import 'dart:io';
import 'dart:isolate';
import 'package:tesseract_ocr/tesseract_ocr.dart';
import 'package:tesseract_ocr/ocr_engine_config.dart';
import 'package:image/image.dart' as imglib;
import '../models/exam.dart';
import 'omr_sheet_service.dart';
class ScanPoint { const ScanPoint(this.x, this.y); final double x, y; }
class OmrReadout {
  const OmrReadout({required this.answers, required this.ambiguousQuestions, required this.blankQuestions, this.studentName = '', this.seatNumber = '', this.variantCode = '', this.questionNumbers = const [], this.optionDisplayIndex = const [], this.questionOrder = const [], this.variantAnswerKey = const [], this.warpedImageBytes, this.displayedMarkedOptions = const []});
  final List<int?> answers;
  final List<int> ambiguousQuestions, blankQuestions;
  final String studentName, seatNumber, variantCode;
  final List<int> questionNumbers;
  final List<List<int>> optionDisplayIndex;
  final List<int> questionOrder;
  final List<int?> variantAnswerKey;
  final Uint8List? warpedImageBytes;
  final List<List<int>> displayedMarkedOptions;
  bool get isAbsent => answers.every((answer) => answer == null) && ambiguousQuestions.isEmpty;
}
class OmrScannerService {
  OmrScannerService({Future<String> Function(imglib.Image)? variantCodeReader, Future<(String, String)> Function(imglib.Image)? identityReader}) : _variantCodeReader = variantCodeReader, _identityReader = identityReader;
  final Future<String> Function(imglib.Image)? _variantCodeReader;
  final Future<(String, String)> Function(imglib.Image)? _identityReader;

  static String cleanStudentName(String raw) {
    var value = raw.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    value = value.replaceFirst(RegExp(r'^(?:(?:اسم\s*(?:الطالب|التلميذ))|(?:student\s*name)|(?:رقم\s*الجلوس)|(?:الجلوس))\s*[:：\-]?\s*', caseSensitive: false), '');
    value = value.replaceAll(RegExp(r'[^ء-يA-Za-z\s]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (!RegExp(r'[ء-يA-Za-z]').hasMatch(value)) return '';
    return value;
  }

  static bool isLikelyStudentName(String value) {
    final cleaned = cleanStudentName(value);
    final letters = RegExp(r'[ء-يA-Za-z]').allMatches(cleaned).length;
    final words = cleaned.split(RegExp(r'\s+')).where((word) => word.isNotEmpty).toList();
    if (letters < 4 || words.length < 2 || words.length > 6) return false;
    if (words.any((word) => word.length < 2)) return false;
    if (RegExp(r'(.)\1\1').hasMatch(cleaned)) return false;
    final forbidden = RegExp(r'^(اسم|الطالب|التلميذ|رقم|الجلوس|student|name)$', caseSensitive: false);
    if (words.any(forbidden.hasMatch)) return false;
    return true;
  }

  static const outputWidth = 1190, outputHeight = 1684;

  Future<List<ScanPoint>> detectCorners(Uint8List imageBytes) async {
    final coordinates = await Isolate.run(() => _detectCornerCoordinates(imageBytes));
    return coordinates.map((p) => ScanPoint(p[0], p[1])).toList(growable: false);
  }

  List<ScanPoint> _detectCornersSync(Uint8List imageBytes) {
    final decoded = imglib.decodeImage(imageBytes);
    if (decoded == null) throw StateError('تعذر قراءة الصورة.');
    final scale = decoded.width > 1200 ? 1200 / decoded.width : 1.0;
    final small = scale < 1 ? imglib.copyResize(decoded, width: 1200) : decoded;
    final w = small.width, h = small.height;
    final seen = Uint8List(w * h);
    final queue = <int>[];
    final candidates = <ScanPoint>[];
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final start = y * w + x;
        if (seen[start] != 0) continue;
        final p = small.getPixel(x, y);
        final gray = 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
        if (gray > 90) { seen[start] = 1; continue; }
        queue..clear()..add(start);
        seen[start] = 1;
        var head = 0, minX = x, maxX = x, minY = y, maxY = y;
        while (head < queue.length) {
          final index = queue[head++], px = index % w, py = index ~/ w;
          if (px < minX) minX = px;
          if (px > maxX) maxX = px;
          if (py < minY) minY = py;
          if (py > maxY) maxY = py;
          for (var dy = -1; dy <= 1; dy++) {
            for (var dx = -1; dx <= 1; dx++) {
              final nx = px + dx, ny = py + dy;
              if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
              final ni = ny * w + nx;
              if (seen[ni] != 0) continue;
              seen[ni] = 1;
              final np = small.getPixel(nx, ny);
              final ng = 0.299 * np.r + 0.587 * np.g + 0.114 * np.b;
              if (ng <= 90) queue.add(ni);
            }
          }
        }
        final bw = maxX - minX + 1, bh = maxY - minY + 1;
        final ratio = bw / bh;
        final area = bw * bh;
        if (bw >= 7 && bh >= 7 && bw <= w * 0.045 && bh <= w * 0.045 && ratio >= 0.68 && ratio <= 1.45 && queue.length >= area * 0.42) {
          candidates.add(ScanPoint((minX + maxX) / 2, (minY + maxY) / 2));
        }
      }
    }
    if (candidates.length < 4) throw StateError('لم أتمكن من اكتشاف المربعات السوداء الأربعة. صوّر الورقة كاملة بإضاءة جيدة ومن دون قص الأطراف.');

    final targets = <ScanPoint>[ScanPoint(w * 0.15, h * 0.15), ScanPoint(w * 0.85, h * 0.15), ScanPoint(w * 0.85, h * 0.85), ScanPoint(w * 0.15, h * 0.85)];
    final selected = <ScanPoint>[];
    final used = <int>{};
    for (final target in targets) {
      var best = -1;
      var bestScore = double.infinity;
      for (var i = 0; i < candidates.length; i++) {
        if (used.contains(i)) continue;
        final p = candidates[i];
        final inExpectedCorner = switch (selected.length) {
          0 => p.x < w * 0.32 && p.y < h * 0.32,
          1 => p.x > w * 0.68 && p.y < h * 0.32,
          2 => p.x > w * 0.68 && p.y > h * 0.68,
          _ => p.x < w * 0.32 && p.y > h * 0.68,
        };
        if (!inExpectedCorner) continue;
        final dx = (p.x - target.x) / w, dy = (p.y - target.y) / h;
        final score = dx * dx + dy * dy;
        if (score < bestScore) { bestScore = score; best = i; }
      }
      if (best < 0 || bestScore > 0.16) throw StateError('تعذر تحديد أحد مربعات المعايرة. تأكد من ظهور الورقة كاملة داخل الصورة.');
      used.add(best);
      selected.add(ScanPoint(candidates[best].x / scale, candidates[best].y / scale));
    }
    return selected;
  }

  Future<OmrReadout> scan({required List<int> imageBytes, List<ScanPoint>? corners, required Exam exam, String? variantCodeOverride}) async {
    final bytes = Uint8List.fromList(imageBytes);
    final source = imglib.decodeImage(bytes);
    if (source == null) throw StateError('تعذر قراءة الصورة.');
    final detectedCorners = corners ?? await detectCorners(bytes);
    if (detectedCorners.length != 4) throw ArgumentError('تعذر تحديد زوايا الورقة تلقائياً.');
    _validateCorners(detectedCorners, source.width, source.height);
    final coordinates = detectedCorners.map((p) => [p.x, p.y]).toList(growable: false);
    final warpedBytes = await Isolate.run(() => _warpPageInBackground(bytes, coordinates));
    final warped = imglib.decodeImage(warpedBytes);
    if (warped == null) throw StateError('تعذر تجهيز صورة الورقة بعد ضبط المنظور.');
    return _readWarped(warped, exam, variantCodeOverride: variantCodeOverride);
  }

  Future<OmrReadout> _readWarped(imglib.Image warped, Exam exam, {String? variantCodeOverride}) async {
    final identity = await (_identityReader?.call(warped) ?? _readStudentIdentity(warped));
    var variantCode = variantCodeOverride?.trim().toUpperCase();
    if (variantCode == null || variantCode.isEmpty) variantCode = await (_variantCodeReader?.call(warped) ?? _readVariantCode(warped));
    ExamVariant? variant;
    if (variantCode == 'BASE') {
      variant = null;
    } else if (exam.variants.isNotEmpty) {
      if (variantCode.isEmpty) throw StateError('تعذر قراءة كود النموذج؛ أعد تصوير الورقة بوضوح. لم يتم التصحيح.');
      for (final candidate in exam.variants) {
        if (candidate.code == variantCode) { variant = candidate; break; }
      }
      if (variant == null && variantCode.length > 1) {
        final shortened = variantCode.substring(0, variantCode.length - 1);
        for (final candidate in exam.variants) {
          if (candidate.code == shortened) { variant = candidate; break; }
        }
      }
      if (variant == null) throw StateError('كود النموذج غير مسجل في هذا الاختبار: $variantCode. أوقف التصحيح لحماية النتيجة.');
      variantCode = variant.code;
    } else if (variantCode.isNotEmpty) {
      throw StateError('كود الورقة لا يطابق الاختبار المحدد.');
    } else {
      variantCode = 'BASE';
    }

    final layoutExam = variant == null ? exam : Exam(id: exam.id, title: exam.title, subject: exam.subject, questionCount: exam.questionCount, optionCount: exam.optionCount, answerKey: exam.answerKey, questionTypes: variant.questionOrder.map((i) => exam.questionTypes[i]).toList(), schoolName: exam.schoolName, teacherName: exam.teacherName);
    final displayedAnswers = <int?>[], ambiguous = <int>[], blanks = <int>[];
    final displayedMarkedOptions = <List<int>>[];
    final warpedForWorker = Uint8List.fromList(imglib.encodeJpg(warped, quality: 90));
    final normalizedGray = await Isolate.run(() => _normalizeEncodedPageInBackground(warpedForWorker));

    for (var q = 0; q < layoutExam.questionCount; q++) {
      final scores = <double>[];
      for (var option = 0; option < layoutExam.optionsFor(q); option++) {
        final p = OmrSheetService.positionFor(layoutExam, q, option);
        scores.add(_darkRatio(normalizedGray, warped.width, warped.height, (p.x * outputWidth).round(), (p.y * outputHeight).round()));
      }
      final ranked = List<int>.generate(scores.length, (i) => i)..sort((a, b) => scores[b].compareTo(scores[a]));
      final best = scores[ranked.first], second = ranked.length > 1 ? scores[ranked[1]] : 0.0;

      // Widen the central disk to tolerate broad camera marks and slight warp shifts.
      const weakMarkThreshold = 0.12;
      const markThreshold = 0.38;
      const minimumWinnerScore = 0.42;
      const minimumWinnerGap = 0.10;
      final markedIndexes = <int>[for (var i = 0; i < scores.length; i++) if (scores[i] >= markThreshold) i];
      final possibleMarkedIndexes = <int>[for (var i = 0; i < scores.length; i++) if (scores[i] >= weakMarkThreshold) i];
      displayedMarkedOptions.add(markedIndexes);

      if (possibleMarkedIndexes.isEmpty) {
        displayedAnswers.add(null);
        blanks.add(OmrSheetService.visualQuestionNumber(layoutExam, q));
      } else if (markedIndexes.length > 1 || possibleMarkedIndexes.length > 1 || best < minimumWinnerScore || best - second < minimumWinnerGap) {
        displayedAnswers.add(null);
        ambiguous.add(OmrSheetService.visualQuestionNumber(layoutExam, q));
      } else {
        displayedAnswers.add(ranked.first);
      }
    }

    final answers = variant == null ? displayedAnswers : variant.mapDisplayedAnswersToOriginal(displayedAnswers);
    final questionNumbers = List<int>.generate(exam.questionCount, (q) => variant == null ? OmrSheetService.visualQuestionNumber(exam, q) : variant.questionOrder.indexOf(q) + 1);
    final optionDisplayIndex = List<List<int>>.generate(exam.questionCount, (q) {
      final optionCount = exam.optionsFor(q);
      if (variant == null) return List<int>.generate(optionCount, (j) => j);
      final displayedOrder = variant.optionOrder[q];
      return List<int>.generate(optionCount, (j) => displayedOrder.indexOf(j));
    });

    return OmrReadout(answers: answers, ambiguousQuestions: ambiguous, blankQuestions: blanks, studentName: identity.$1, seatNumber: identity.$2, variantCode: variantCode, questionNumbers: questionNumbers, optionDisplayIndex: optionDisplayIndex, questionOrder: variant == null ? List<int>.generate(exam.questionCount, (q) => q) : List<int>.from(variant.questionOrder), variantAnswerKey: variant == null ? List<int?>.from(exam.answerKey) : variant.getAnswerKey(exam.answerKey), warpedImageBytes: Uint8List.fromList(imglib.encodeJpg(warped, quality: 92)), displayedMarkedOptions: displayedMarkedOptions);
  }

  Future<String> _readVariantCode(imglib.Image warped) async {
    const left = 24, top = 1545, width = 570, height = 115;
    if (warped.width < left + width || warped.height < top + height) return '';
    final crop = imglib.grayscale(imglib.copyCrop(warped, x: left, y: top, width: width, height: height));
    imglib.contrast(crop, contrast: 155);
    final enlarged = imglib.copyResize(crop, width: width * 3, height: height * 3, interpolation: imglib.Interpolation.linear);
    final dir = await Directory.systemTemp.createTemp('alqadi_variant_');
    final file = File('${dir.path}/variant_code.png');
    try {
      await file.writeAsBytes(imglib.encodePng(enlarged), flush: true);
      for (final pageMode in ['7', '6', '11']) {
        final raw = await TesseractOcr.extractText(file.path, config: OCRConfig(language: 'eng', engine: OCREngine.tesseract, options: {'tessedit_pageseg_mode': pageMode, 'tessedit_char_whitelist': 'QABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-:'}));
        final normalized = raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9-]'), '');
        if (normalized.contains('BASE')) return 'BASE';
        final match = RegExp(r'Q[A-Z0-9]{4}-[0-9]{2,3}').firstMatch(normalized);
        if (match != null) return match.group(0)!;
      }
      return '';
    } finally {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  Future<(String, String)> _readStudentIdentity(imglib.Image warped) async {
    Future<String> recognize({required int top, required String fileName, required String language, required bool isName, int left = 606, int width = 528, int height = 52}) async {
      if (warped.width < left + width) return '';
      final safeTop = top.clamp(0, warped.height - height).toInt();
      final crop = imglib.grayscale(imglib.copyCrop(warped, x: left, y: safeTop, width: width, height: height));
      imglib.contrast(crop, contrast: 145);
      final enlarged = imglib.copyResize(crop, width: width * 3, height: height * 3, interpolation: imglib.Interpolation.linear);
      final dir = await Directory.systemTemp.createTemp('alqadi_identity_');
      final file = File('${dir.path}/$fileName.png');
      try {
        await file.writeAsBytes(imglib.encodePng(enlarged), flush: true);
        return await TesseractOcr.extractText(file.path, config: OCRConfig(language: language, engine: OCREngine.tesseract, options: {'tessedit_pageseg_mode': '7', 'preserve_interword_spaces': '1', 'user_defined_dpi': '240'}));
      } finally {
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    }

    try {
      final rawName = await recognize(top: 350, fileName: 'student_name_current_band', language: 'ara+eng', isName: true, left: 65, width: 1060, height: 90);
      final cleanedName = cleanStudentName(rawName);
      final name = isLikelyStudentName(cleanedName) ? cleanedName : '';
      final rawSeat = await recognize(top: 334, fileName: 'seat_number', language: 'ara+eng', isName: false);
      final normalizedDigits = rawSeat.replaceAll('٠', '0').replaceAll('١', '1').replaceAll('٢', '2').replaceAll('٣', '3').replaceAll('٤', '4').replaceAll('٥', '5').replaceAll('٦', '6').replaceAll('٧', '7').replaceAll('٨', '8').replaceAll('٩', '9');
      return (isLikelyStudentName(name) ? name : '', RegExp(r'\d+').firstMatch(normalizedDigits)?.group(0) ?? '');
    } catch (_) {
      return ('', '');
    }
  }

  imglib.Image _warp(imglib.Image source, List<ScanPoint> corners) {
    final dst = <ScanPoint>[ScanPoint(22 / OmrSheetService.pageWidth * outputWidth, 24 / OmrSheetService.pageHeight * outputHeight), ScanPoint(573 / OmrSheetService.pageWidth * outputWidth, 24 / OmrSheetService.pageHeight * outputHeight), ScanPoint(573 / OmrSheetService.pageWidth * outputWidth, 803 / OmrSheetService.pageHeight * outputHeight), ScanPoint(22 / OmrSheetService.pageWidth * outputWidth, 803 / OmrSheetService.pageHeight * outputHeight)];
    final h = _homography(dst, corners);
    final out = imglib.Image(width: outputWidth, height: outputHeight, numChannels: 3);
    for (var y = 0; y < outputHeight; y++) {
      for (var x = 0; x < outputWidth; x++) {
        final den = h[6] * x + h[7] * y + 1;
        if (den.abs() < 1e-10) { out.setPixelRgb(x, y, 255, 255, 255); continue; }
        final sx = (h[0] * x + h[1] * y + h[2]) / den, sy = (h[3] * x + h[4] * y + h[5]) / den;
        if (sx >= 0 && sy >= 0 && sx < source.width - 1 && sy < source.height - 1) {
          final px = source.getPixel(sx.round(), sy.round());
          out.setPixelRgb(x, y, px.r.toInt(), px.g.toInt(), px.b.toInt());
        } else {
          out.setPixelRgb(x, y, 255, 255, 255);
        }
      }
    }
    return out;
  }

  void _validateCorners(List<ScanPoint> points, int width, int height) {
    for (final p in points) {
      if (!p.x.isFinite || !p.y.isFinite || p.x < 0 || p.y < 0 || p.x >= width || p.y >= height) throw ArgumentError('إحدى الزوايا خارج حدود الصورة. أعد تحديد مراكز المربعات السوداء.');
    }
    var sign = 0;
    var twiceArea = 0.0;
    for (var i = 0; i < 4; i++) {
      final a = points[i], b = points[(i + 1) % 4], c = points[(i + 2) % 4];
      final cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x);
      if (cross.abs() < 1) throw ArgumentError('الزوايا متقاربة أو على خط واحد. أعد تحديدها بالترتيب.');
      final currentSign = cross > 0 ? 1 : -1;
      if (sign != 0 && currentSign != sign) throw ArgumentError('ترتيب الزوايا غير صحيح. ابدأ بأعلى اليسار ثم أعلى اليمين ثم أسفل اليمين ثم أسفل اليسار.');
      sign = currentSign;
      twiceArea += a.x * b.y - b.x * a.y;
    }
    if (twiceArea.abs() < 2000) throw ArgumentError('المساحة المحددة صغيرة جداً. تأكد من تحديد المربعات الأربعة حول الورقة.');
  }

  List<double> _homography(List<ScanPoint> from, List<ScanPoint> to) {
    final m = <List<double>>[];
    for (var i = 0; i < 4; i++) {
      final x = from[i].x, y = from[i].y, u = to[i].x, v = to[i].y;
      m.add([x, y, 1, 0, 0, 0, -u*x, -u*y, u]);
      m.add([0, 0, 0, x, y, 1, -v*x, -v*y, v]);
    }
    for (var c = 0; c < 8; c++) {
      var pivot = c;
      for (var r = c + 1; r < 8; r++) { if (m[r][c].abs() > m[pivot][c].abs()) pivot = r; }
      final temp = m[c]; m[c] = m[pivot]; m[pivot] = temp;
      final divisor = m[c][c];
      if (divisor.abs() < 1e-10) throw StateError('تعذر ضبط منظور الصورة. أعد تحديد الزوايا.');
      for (var j = c; j < 9; j++) m[c][j] /= divisor;
      for (var r = 0; r < 8; r++) {
        if (r == c) continue;
        final factor = m[r][c];
        for (var j = c; j < 9; j++) m[r][j] -= factor * m[c][j];
      }
    }
    return List<double>.generate(8, (i) => m[i][8]);
  }

  Uint8List _normalizeForLighting(imglib.Image image) {
    final width = image.width, height = image.height;
    final stride = width + 1;
    final integral = Int64List((width + 1) * (height + 1));
    final gray = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      var rowSum = 0;
      for (var x = 0; x < width; x++) {
        final pixel = image.getPixel(x, y);
        final value = (0.299 * pixel.r + 0.587 * pixel.g + 0.114 * pixel.b).round().clamp(0, 255).toInt();
        gray[y * width + x] = value;
        rowSum += value;
        integral[(y + 1) * stride + x + 1] = integral[y * stride + x + 1] + rowSum;
      }
    }
    const backgroundRadius = 20;
    final normalized = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      final y0 = (y - backgroundRadius).clamp(0, height - 1).toInt();
      final y1 = (y + backgroundRadius + 1).clamp(0, height).toInt();
      for (var x = 0; x < width; x++) {
        final x0 = (x - backgroundRadius).clamp(0, width - 1).toInt();
        final x1 = (x + backgroundRadius + 1).clamp(0, width).toInt();
        final sum = integral[y1 * stride + x1] - integral[y0 * stride + x1] - integral[y1 * stride + x0] + integral[y0 * stride + x0];
        final area = (x1 - x0) * (y1 - y0);
        final background = area == 0 ? 255.0 : sum / area;
        final value = (gray[y * width + x] * 255.0 / (background < 1 ? 1 : background)).round().clamp(0, 255).toInt();
        normalized[y * width + x] = value;
      }
    }
    return normalized;
  }

  double _darkRatio(Uint8List gray, int width, int height, int cx, int cy) {
    const radius = 5;
    var dark = 0, total = 0;
    for (var y = -radius; y <= radius; y++) {
      for (var x = -radius; x <= radius; x++) {
        if (x * x + y * y > radius * radius) continue;
        final pxX = cx + x, pxY = cy + y;
        if (pxX < 0 || pxY < 0 || pxX >= width || pxY >= height) continue;
        if (gray[pxY * width + pxX] < 165) dark++;
        total++;
      }
    }
    return total == 0 ? 0.0 : dark / total;
  }
}

List<List<double>> _detectCornerCoordinates(Uint8List bytes) {
  return OmrScannerService()._detectCornersSync(bytes).map((p) => <double>[p.x, p.y]).toList(growable: false);
}

Uint8List _warpPageInBackground(Uint8List bytes, List<List<double>> rawCorners) {
  var source = imglib.decodeImage(bytes);
  if (source == null) throw StateError('تعذر قراءة الصورة.');
  var corners = rawCorners.map((p) => ScanPoint(p[0], p[1])).toList(growable: false);
  if (source.width > 1600) {
    final scale = 1600 / source.width;
    source = imglib.copyResize(source, width: 1600);
    corners = corners.map((p) => ScanPoint(p.x * scale, p.y * scale)).toList(growable: false);
  }
  final warped = OmrScannerService()._warp(source, corners);
  return Uint8List.fromList(imglib.encodeJpg(warped, quality: 92));
}

Uint8List _normalizeEncodedPageInBackground(Uint8List bytes) {
  final image = imglib.decodeImage(bytes);
  if (image == null) throw StateError('تعذر تجهيز صورة الورقة للتصحيح.');
  return OmrScannerService()._normalizeForLighting(image);
}
